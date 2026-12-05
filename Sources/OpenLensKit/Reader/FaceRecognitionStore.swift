import Foundation

/// A face found by the OpenLens scanner (Vision), with its embedding.
public struct IndexedFace: Identifiable, Equatable {
    public let id: Int
    public let versionUuid: String
    public let masterUuid: String
    /// Normalized rect in the scanned image, bottom-left origin (Vision's).
    public let x: Double, y: Double, width: Double, height: Double
    public let personId: Int

    public init(id: Int, versionUuid: String, masterUuid: String,
                x: Double, y: Double, width: Double, height: Double, personId: Int) {
        self.id = id
        self.versionUuid = versionUuid
        self.masterUuid = masterUuid
        self.x = x; self.y = y; self.width = width; self.height = height
        self.personId = personId
    }
}

public struct RecognizedPerson: Identifiable, Equatable {
    public let id: Int
    public var name: String?
    public var faceCount: Int
}

/// OpenLens's face-recognition index: a standalone SQLite file inside the
/// library package (`OpenLensFaces.db`). Aperture's own files are untouched.
public final class FaceRecognitionStore {

    private let db: SQLiteDatabase
    public let url: URL

    /// Greedy-clustering distance threshold for Vision feature prints of
    /// face crops (Euclidean on the float vectors). Tuned conservatively:
    /// lower = more, purer clusters.
    public static let clusterThreshold: Double = 0.85

    public init(libraryURL: URL) throws {
        url = libraryURL.appendingPathComponent("OpenLensFaces.db")
        db = try SQLiteDatabase(path: url.path, readOnly: false, create: true)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS persons(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                name TEXT,
                centroid BLOB,
                faceCount INTEGER NOT NULL DEFAULT 0)
            """)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS faces(
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                versionUuid TEXT NOT NULL,
                masterUuid TEXT NOT NULL,
                faceIndex INTEGER NOT NULL,
                x REAL, y REAL, w REAL, h REAL,
                embedding BLOB NOT NULL,
                personId INTEGER NOT NULL,
                UNIQUE(versionUuid, faceIndex))
            """)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS indexedVersions(
                versionUuid TEXT PRIMARY KEY)
            """)
    }

    // MARK: - Indexing

    public func isIndexed(_ versionUuid: String) -> Bool {
        let rows = (try? db.query("SELECT 1 FROM indexedVersions WHERE versionUuid = ?",
                                  [.text(versionUuid)])) ?? []
        return !rows.isEmpty
    }

    public func markIndexed(_ versionUuid: String) throws {
        try db.execute("INSERT OR IGNORE INTO indexedVersions(versionUuid) VALUES (?)",
                       [.text(versionUuid)])
    }

    public var indexedCount: Int {
        (try? db.query("SELECT COUNT(*) AS n FROM indexedVersions")
            .first?["n"]?.intValue) ?? 0
    }

    /// Adds a face, assigning it to the nearest existing person within the
    /// threshold or minting a new (unnamed) person. Returns the person id.
    @discardableResult
    public func addFace(versionUuid: String, masterUuid: String, faceIndex: Int,
                        rect: (x: Double, y: Double, w: Double, h: Double),
                        embedding: [Float]) throws -> Int {
        let personId = try nearestPerson(for: embedding, within: Self.clusterThreshold)
            ?? makePerson(with: embedding)
        try db.execute("""
            INSERT OR REPLACE INTO faces(versionUuid, masterUuid, faceIndex,
                x, y, w, h, embedding, personId)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [.text(versionUuid), .text(masterUuid), .integer(Int64(faceIndex)),
                  .real(rect.x), .real(rect.y), .real(rect.w), .real(rect.h),
                  .blob(Self.encode(embedding)), .integer(Int64(personId))])
        try updateCentroid(personId: personId)
        return personId
    }

    // MARK: - People

    public func persons(minFaces: Int = 1) -> [RecognizedPerson] {
        let rows = (try? db.query("""
            SELECT p.id AS id, p.name AS name, COUNT(f.id) AS n
            FROM persons p JOIN faces f ON f.personId = p.id
            GROUP BY p.id HAVING n >= ? ORDER BY n DESC
            """, [.integer(Int64(minFaces))])) ?? []
        return rows.compactMap { row in
            guard let id = row["id"]?.intValue, let n = row["n"]?.intValue else { return nil }
            return RecognizedPerson(id: id, name: row["name"]?.stringValue, faceCount: n)
        }
    }

    public func setName(_ name: String?, forPerson id: Int) throws {
        try db.execute("UPDATE persons SET name = ? WHERE id = ?",
                       [name.map { .text($0) } ?? .null, .integer(Int64(id))])
    }

    public func faces(ofPerson id: Int, limit: Int = 0) -> [IndexedFace] {
        let sql = "SELECT * FROM faces WHERE personId = ? ORDER BY id"
            + (limit > 0 ? " LIMIT \(limit)" : "")
        let rows = (try? db.query(sql, [.integer(Int64(id))])) ?? []
        return rows.compactMap(Self.face(from:))
    }

    /// Version uuids containing a given person.
    public func versionUuids(ofPerson id: Int) -> Set<String> {
        let rows = (try? db.query("SELECT DISTINCT versionUuid FROM faces WHERE personId = ?",
                                  [.integer(Int64(id))])) ?? []
        return Set(rows.compactMap { $0["versionUuid"]?.stringValue })
    }

    /// Named people per master uuid (for merging into search).
    public func namesByMaster() -> [String: [String]] {
        let rows = (try? db.query("""
            SELECT DISTINCT f.masterUuid AS m, p.name AS name
            FROM faces f JOIN persons p ON p.id = f.personId
            WHERE p.name IS NOT NULL AND p.name != ''
            """)) ?? []
        var map: [String: [String]] = [:]
        for row in rows {
            if let m = row["m"]?.stringValue, let n = row["name"]?.stringValue {
                map[m, default: []].append(n)
            }
        }
        return map
    }

    /// Reassigns a single face to a different (or new) person.
    public func reassign(faceId: Int, toPerson personId: Int) throws {
        try db.execute("UPDATE faces SET personId = ? WHERE id = ?",
                       [.integer(Int64(personId)), .integer(Int64(faceId))])
        try updateCentroid(personId: personId)
    }

    // MARK: - Embedding math

    static func encode(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    static func decode(_ data: Data) -> [Float] {
        data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    public static func distance(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return .infinity }
        var sum = 0.0
        for i in 0..<a.count {
            let d = Double(a[i]) - Double(b[i])
            sum += d * d
        }
        return sum.squareRoot()
    }

    private func nearestPerson(for embedding: [Float], within threshold: Double) throws -> Int? {
        let rows = try db.query("SELECT id, centroid FROM persons WHERE centroid IS NOT NULL")
        var best: (id: Int, dist: Double)?
        for row in rows {
            guard let id = row["id"]?.intValue, let blob = row["centroid"]?.dataValue else { continue }
            let dist = Self.distance(embedding, Self.decode(blob))
            if dist < threshold, dist < (best?.dist ?? .infinity) {
                best = (id, dist)
            }
        }
        return best?.id
    }

    private func makePerson(with embedding: [Float]) throws -> Int {
        try db.execute("INSERT INTO persons(name, centroid, faceCount) VALUES (NULL, ?, 0)",
                       [.blob(Self.encode(embedding))])
        let id = try db.query("SELECT last_insert_rowid() AS id").first?["id"]?.intValue ?? 0
        return id
    }

    private func updateCentroid(personId: Int) throws {
        let rows = try db.query("SELECT embedding FROM faces WHERE personId = ?",
                                [.integer(Int64(personId))])
        var sum: [Double] = []
        var count = 0
        for row in rows {
            guard let blob = row["embedding"]?.dataValue else { continue }
            let values = Self.decode(blob)
            if sum.isEmpty { sum = [Double](repeating: 0, count: values.count) }
            guard values.count == sum.count else { continue }
            for i in 0..<values.count { sum[i] += Double(values[i]) }
            count += 1
        }
        guard count > 0 else { return }
        let centroid = sum.map { Float($0 / Double(count)) }
        try db.execute("UPDATE persons SET centroid = ?, faceCount = ? WHERE id = ?",
                       [.blob(Self.encode(centroid)), .integer(Int64(count)),
                        .integer(Int64(personId))])
    }

    private static func face(from row: [String: SQLiteDatabase.Value]) -> IndexedFace? {
        guard let id = row["id"]?.intValue,
              let version = row["versionUuid"]?.stringValue,
              let master = row["masterUuid"]?.stringValue,
              let personId = row["personId"]?.intValue else { return nil }
        return IndexedFace(id: id, versionUuid: version, masterUuid: master,
                           x: row["x"]?.doubleValue ?? 0, y: row["y"]?.doubleValue ?? 0,
                           width: row["w"]?.doubleValue ?? 0, height: row["h"]?.doubleValue ?? 0,
                           personId: personId)
    }
}
