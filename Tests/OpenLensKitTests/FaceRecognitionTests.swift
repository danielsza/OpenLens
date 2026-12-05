import XCTest
import CoreGraphics
@testable import OpenLensKit

final class FaceRecognitionTests: XCTestCase {

    private func makeStore() throws -> (FaceRecognitionStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("faces-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (try FaceRecognitionStore(libraryURL: dir), dir)
    }

    func testClusteringGroupsSimilarEmbeddings() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two "people": vectors near A=(1,0,0...) and near B=(0,1,0...).
        func vector(_ base: Int, noise: Float) -> [Float] {
            var v = [Float](repeating: 0, count: 16)
            v[base] = 1
            v[(base + 2) % 16] = noise
            return v
        }
        let a1 = try store.addFace(versionUuid: "v1", masterUuid: "m1", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(0, noise: 0.05))
        let a2 = try store.addFace(versionUuid: "v2", masterUuid: "m2", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(0, noise: 0.1))
        let b1 = try store.addFace(versionUuid: "v3", masterUuid: "m3", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(5, noise: 0.08))

        XCTAssertEqual(a1, a2, "similar faces should join the same person")
        XCTAssertNotEqual(a1, b1, "distant faces should mint a new person")

        let people = store.persons()
        XCTAssertEqual(people.count, 2)
        XCTAssertEqual(people.first?.faceCount, 2)

        // Naming + search map.
        try store.setName("Alicia", forPerson: a1)
        let names = store.namesByMaster()
        XCTAssertEqual(names["m1"], ["Alicia"])
        XCTAssertEqual(names["m2"], ["Alicia"])
        XCTAssertNil(names["m3"])

        // Person → version uuids.
        XCTAssertEqual(store.versionUuids(ofPerson: a1), ["v1", "v2"])

        // Indexed bookkeeping.
        XCTAssertFalse(store.isIndexed("v1"))
        try store.markIndexed("v1")
        XCTAssertTrue(store.isIndexed("v1"))
        XCTAssertEqual(store.indexedCount, 1)
    }

    func testSamePhotoFacesNeverMerge() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Two faces in ONE photo with identical embeddings: still two people
        // (two faces in a photo are by definition different people).
        var e = [Float](repeating: 0, count: 16); e[0] = 1
        let p1 = try store.addFace(versionUuid: "v1", masterUuid: "m1", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: e)
        let p2 = try store.addFace(versionUuid: "v1", masterUuid: "m1", faceIndex: 1,
                                   rect: (0.6, 0.1, 0.2, 0.2), embedding: e)
        XCTAssertNotEqual(p1, p2, "same-photo faces must not share a person")

        // The same embedding in a DIFFERENT photo may join one of them.
        let p3 = try store.addFace(versionUuid: "v2", masterUuid: "m2", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: e)
        XCTAssertTrue(p3 == p1 || p3 == p2)
    }

    func testReclusterRebuildsGroupsAndCarriesNames() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        func vector(_ base: Int, noise: Float) -> [Float] {
            var v = [Float](repeating: 0, count: 16)
            v[base] = 1
            v[(base + 2) % 16] = noise
            return v
        }
        let alicia = try store.addFace(versionUuid: "v1", masterUuid: "m1", faceIndex: 0,
                                       rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(0, noise: 0.05))
        _ = try store.addFace(versionUuid: "v2", masterUuid: "m2", faceIndex: 0,
                              rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(0, noise: 0.1))
        _ = try store.addFace(versionUuid: "v3", masterUuid: "m3", faceIndex: 0,
                              rect: (0.1, 0.1, 0.2, 0.2), embedding: vector(5, noise: 0.08))
        try store.setName("Alicia", forPerson: alicia)

        // A freshly written store is already on the current algorithm.
        XCTAssertFalse(store.needsRecluster())

        let groups = try store.recluster()
        XCTAssertEqual(groups, 2)
        let people = store.persons()
        XCTAssertEqual(people.count, 2)
        XCTAssertEqual(people.first?.faceCount, 2)
        XCTAssertTrue(people.contains { $0.name == "Alicia" && $0.faceCount == 2 },
                      "the name must follow the group holding its faces")
        XCTAssertFalse(store.needsRecluster())
    }

    func testMergePersons() throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }

        var a = [Float](repeating: 0, count: 16); a[0] = 1
        var b = [Float](repeating: 0, count: 16); b[5] = 1
        let p1 = try store.addFace(versionUuid: "v1", masterUuid: "m1", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: a)
        let p2 = try store.addFace(versionUuid: "v2", masterUuid: "m2", faceIndex: 0,
                                   rect: (0.1, 0.1, 0.2, 0.2), embedding: b)
        XCTAssertNotEqual(p1, p2)
        try store.setName("Jermery", forPerson: p2)

        try store.mergePersons(p2, into: p1)
        let people = store.persons()
        XCTAssertEqual(people.count, 1)
        XCTAssertEqual(people.first?.faceCount, 2)
        XCTAssertEqual(people.first?.name, "Jermery", "unnamed target adopts the source's name")
        XCTAssertEqual(store.versionUuids(ofPerson: p1), ["v1", "v2"])
    }

    func testEmbeddingCodecAndDistance() {
        let values: [Float] = [0.25, -1.5, 3.75, 0]
        let decoded = FaceRecognitionStore.decode(FaceRecognitionStore.encode(values))
        XCTAssertEqual(decoded, values)
        XCTAssertEqual(FaceRecognitionStore.distance([0, 0], [3, 4]), 5, accuracy: 0.0001)
        XCTAssertEqual(FaceRecognitionStore.distance(values, values), 0, accuracy: 0.0001)
    }

    func testScannerOnBlankImageFindsNothing() {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 320, height: 240, bitsPerComponent: 8,
                            bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.5, green: 0.6, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 320, height: 240))
        let faces = FaceScanner.scan(ctx.makeImage()!)
        XCTAssertTrue(faces.isEmpty)
    }
}
