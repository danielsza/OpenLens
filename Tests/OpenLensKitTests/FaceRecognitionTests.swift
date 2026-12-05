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
