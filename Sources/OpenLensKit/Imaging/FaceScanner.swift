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
            let margin: Double = 0.35
            let imageW = Double(cg.width)
            let imageH = Double(cg.height)
            let boxX = Double(box.origin.x)
            let boxY = Double(box.origin.y)
            let boxW = Double(box.width)
            let boxH = Double(box.height)
            let left: Double = (boxX - boxW * margin) * imageW
            let topNorm: Double = 1.0 - boxY - boxH * (1.0 + margin)
            let top: Double = topNorm * imageH
            let cropW: Double = boxW * (1.0 + 2.0 * margin) * imageW
            let cropH: Double = boxH * (1.0 + 2.0 * margin) * imageH
            let originX = max(0.0, left)
            let originY = max(0.0, top)
            let boundedW = min(imageW - originX, cropW)
            let boundedH = min(imageH - originY, cropH)
            let cropRect = CGRect(x: originX, y: originY, width: boundedW, height: boundedH)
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
