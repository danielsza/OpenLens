import AppKit
import AVFoundation
import CoreGraphics
import OpenLensKit

/// A simple in-memory image cache so scrolling a large library doesn't redecode
/// the same thumbnails repeatedly. Keyed by photo id + requested pixel size.
final class ImageCache {
    static let shared = ImageCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 800
        return c
    }()

    private func key(_ id: String, _ maxPixel: Int) -> NSString {
        "\(id)@\(maxPixel)" as NSString
    }

    /// Resolved display-file URLs (post fast-path + self-heal) so scrolling
    /// back through a big album skips the filesystem hunt entirely.
    private let urlCache = NSCache<NSString, NSURL>()

    /// Drops all cached renders — called after catalog mutations so edits,
    /// rotations, and regenerated thumbnails always show fresh.
    func removeAll() {
        cache.removeAllObjects()
        baseCache.removeAllObjects()
        urlCache.removeAllObjects()
    }

    /// Decoded pre-adjustment viewer images (big; keep only a few) so live
    /// slider changes skip the disk decode and just re-run Core Image.
    private let baseCache: NSCache<NSString, CGImage> = {
        let c = NSCache<NSString, CGImage>()
        c.countLimit = 6
        return c
    }()

    /// A representative frame from a video file (~1s in).
    static func videoFrame(url: URL, maxPixel: Int) -> CGImage? {
        let asset = AVURLAsset(url: url)
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        let t = CMTime(seconds: 1, preferredTimescale: 600)
        return (try? gen.copyCGImage(at: t, actualTime: nil))
            ?? (try? gen.copyCGImage(at: .zero, actualTime: nil))
    }

    /// Returns a decoded, downsampled image for a photo, caching the result.
    /// Photos with saved OpenLens adjustments render live from the master so
    /// thumbnails always reflect crops/edits (cached thumbnail files can lag).
    /// `adjustments`: pass the store's preloaded value to avoid a per-photo
    /// catalog query while scrolling (nil + hasAdjustments falls back to a query).
    func image(for photo: Photo, in library: ApertureLibrary, maxPixel: Int,
               adjustments: OLAdjustments?? = nil) async -> NSImage? {
        let rotation = photo.version.rotation
        let params: OLAdjustments?
        if let supplied = adjustments {
            params = supplied
        } else {
            params = photo.version.hasAdjustments ? library.olAdjustments(for: photo) : nil
        }
        let k = key("\(photo.id)#\(rotation)#\(params?.cacheKey ?? "-")", maxPixel)
        if let hit = cache.object(forKey: k) { return hit }
        let isVideo = photo.master.isVideo
        let masterURL = library.masterFileURL(for: photo.master)
        let urlKey = "url|\(photo.id)#\(rotation)#\(params?.cacheKey ?? "-")" as NSString
        var url: URL
        if let memo = urlCache.object(forKey: urlKey) {
            url = memo as URL
        } else {
            if params != nil, !isVideo, FileManager.default.fileExists(atPath: masterURL.path) {
                url = masterURL
            } else {
                url = library.displayImageURL(for: photo)
            }
            // Self-heal stale thumb files: an unedited, unrotated photo whose
            // cached thumb aspect can't match the master is showing an outdated
            // render (e.g. a copied crop) — use the master instead.
            if params == nil, rotation == 0, !isVideo, url != masterURL,
               let mw = photo.version.masterWidth, let mh = photo.version.masterHeight,
               mw > 0, mh > 0,
               let thumbSize = ImageLoader.pixelSize(at: url), thumbSize.height > 0 {
                let expected = Double(mw) / Double(mh)
                let actual = thumbSize.width / thumbSize.height
                if abs(actual - expected) / expected > 0.12,
                   FileManager.default.fileExists(atPath: masterURL.path) {
                    url = masterURL
                }
            }
            urlCache.setObject(url as NSURL, forKey: urlKey)
        }
        // Aperture's cached thumbnails/previews are ALREADY rotated; only the
        // raw master needs the version's rotation applied.
        let resolvedURL = url
        let applyRotation = (resolvedURL == masterURL) ? rotation : 0
        let masterSize: CGSize? = {
            guard let w = photo.version.masterWidth, let h = photo.version.masterHeight,
                  w > 0, h > 0 else { return nil }
            return CGSize(width: w, height: h)
        }()
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            var base: CGImage?
            if isVideo {
                // Cached thumb if Aperture made one, else grab a video frame.
                base = ImageLoader.cgImage(at: resolvedURL, maxPixelSize: maxPixel)
                    ?? Self.videoFrame(url: masterURL, maxPixel: maxPixel)
            } else {
                base = ImageLoader.cgImage(at: resolvedURL, maxPixelSize: maxPixel)
            }
            guard var image = base else { return nil }
            if let params {
                // For downsampled decodes crop coords scale by rendered/master.
                image = AdjustmentRenderer.apply(params, to: image,
                                                 masterPixelSize: masterSize)
            }
            return ImageLoader.rotate(image, degrees: applyRotation)
        }.value
        guard let cg else { return nil }
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: k)
        return image
    }

    /// Full-resolution decode for the viewer (cached at a high-size key).
    func fullImage(for photo: Photo, in library: ApertureLibrary,
                   adjustments: OLAdjustments? = nil,
                   layersOverride: [OLLocalAdjustment]? = nil) async -> NSImage? {
        let rotation = photo.version.rotation
        // Live override wins; else any saved OpenLens adjustments.
        let params = adjustments ?? library.olAdjustments(for: photo)
        let layers = layersOverride ?? library.olLocalAdjustments(for: photo)
        let layersKey = (try? OLLocalAdjustment.encodeList(layers))?.hashValue ?? 0
        let k = key("\(photo.id)#\(rotation)#\(params?.cacheKey ?? "-")#L\(layersKey)", 0)
        if let hit = cache.object(forKey: k) { return hit }
        // With OpenLens adjustments active, render from the MASTER so our
        // params fully define the look (applying them over Aperture's baked
        // preview would double-apply edits). Also use the master when the
        // photo is rotated but has no Aperture edits — the preview's baked
        // rotation goes stale once WE rotate (viewer showed no change).
        let apertureEdited = rotation != 0
            ? !library.decodedApertureAdjustments(for: photo).isEmpty
            : false
        let url: URL
        if params != nil || !layers.isEmpty || (rotation != 0 && !apertureEdited) {
            let master = library.masterFileURL(for: photo.master)
            url = FileManager.default.fileExists(atPath: master.path)
                ? master
                : library.viewerImageURL(for: photo)
        } else {
            url = library.viewerImageURL(for: photo)
        }
        // Previews/thumbnails are already rotated by Aperture; only rotate masters.
        let applyRotation = (url == library.masterFileURL(for: photo.master)) ? rotation : 0
        let masterSize: CGSize? = {
            guard let w = photo.version.masterWidth, let h = photo.version.masterHeight,
                  w > 0, h > 0 else { return nil }
            return CGSize(width: w, height: h)
        }()
        // When adjusting a RAW master, develop it through CIRAWFilter with
        // Aperture's original Raw Fine Tuning (boost/sharpen) for fidelity.
        let rawTuning: RawFineTuning? = {
            guard params != nil, RawRenderer.isRawFile(url) else { return nil }
            let rawOp = library.decodedApertureAdjustments(for: photo)
                .first { $0.identifier == "RKRawDecodeOperation" }
            return rawOp.flatMap(RawFineTuning.init(from:)) ?? RawFineTuning()
        }()
        // Cache the decoded PRE-adjustment base so slider drags only re-run
        // the Core Image filters (fast) instead of re-decoding from disk.
        let baseKey = ("base|\(photo.id)|\(url.path)|" +
                       (rawTuning.map { "r\($0.boost)-\($0.sharpness ?? -1)" } ?? "std")) as NSString
        let cachedBase = baseCache.object(forKey: baseKey)
        let result = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGImage)? in
            var base: CGImage? = cachedBase
            if base == nil, let rawTuning {
                base = RawRenderer.render(at: url, tuning: rawTuning, maxPixelSize: 2400)
            }
            base = base ?? ImageLoader.cgImage(at: url, maxPixelSize: 2400)
            guard let decoded = base else { return nil }
            var image = decoded
            if params != nil || !layers.isEmpty {
                image = AdjustmentRenderer.applyStack(global: params ?? OLAdjustments(),
                                                      layers: layers, to: image,
                                                      masterPixelSize: masterSize)
            }
            return (decoded, ImageLoader.rotate(image, degrees: applyRotation))
        }.value
        guard let (decodedBase, cg) = result else { return nil }
        baseCache.setObject(decodedBase, forKey: baseKey)
        let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        cache.setObject(image, forKey: k)
        return image
    }
}
