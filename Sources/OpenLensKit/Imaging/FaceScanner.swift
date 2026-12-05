import Foundation
import CoreGraphics
import Vision

/// Detects faces and computes an embedding per face using Apple's Vision
/// framework (VNDetectFaceRectanglesRequest + VNGenerateImageFeaturePrintRequest
/// on each face crop). Embeddings are compared with Euclidean distance for
/// person clustering.
public enum FaceScanner {

    public struct ScannedFace {
        /// Normalized rect, bottom-left origin (Vision convention).
        public let rect: CGRect
        public let embedding: [Float]
    }

    /// Scans a decoded image for faces. `cg` should be a reasonably sized
    /// render (≈1024 px) — bigger wastes time, smaller hurts detection.
    public static func scan(_ cg: CGImage) -> [ScannedFace] {
        let detect = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cg, options: [:])
        guard (try? handler.perform([detect])) != nil,
              let observations = detect.results, !observations.isEmpty else { return [] }

        var faces: [ScannedFace] = []
        for observation in observations {
            let box = observation.boundingBox   // normalized, bottom-left
            // Crop with margin so hair/chin context helps the feature print.
            let margin = 0.35
            let px = Int((box.origin.x - box.width * margin) * CGFloat(cg.width))
            let py = Int((1 - box.origin.y - box.height * (1 + margin)) * CGFloat(cg.height))
            let pw = Int(box.width * (1 + 2 * margin) * CGFloat(cg.width))
            let ph = Int(box.height * (1 + 2 * margin) * CGFloat(cg.height))
            let cropRect = CGRect(x: max(0, px), y: max(0, py),
                                  width: min(cg.width - max(0, px), pw),
                                  height: min(cg.height - max(0, py), ph))
            guard cropRect.width > 16, cropRect.height > 16,
                  let crop = cg.cropping(to: cropRect) else { continue }

            let printRequest = VNGenerateImageFeaturePrintRequest()
            let cropHandler = VNImageRequestHandler(cgImage: crop, options: [:])
            guard (try? cropHandler.perform([printRequest])) != nil,
                  let featurePrint = printRequest.results?.first as? VNFeaturePrintObservation,
                  featurePrint.elementType == .float else { continue }

            let count = featurePrint.elementCount
            var values = [Float](repeating: 0, count: count)
            featurePrint.data.withUnsafeBytes { raw in
                let floats = raw.bindMemory(to: Float.self)
                for i in 0..<min(count, floats.count) { values[i] = floats[i] }
            }
            faces.append(ScannedFace(rect: box, embedding: values))
        }
        return faces
    }
}
