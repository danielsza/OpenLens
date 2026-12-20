import Foundation
import AppKit
import ImageCaptureCore

/// Tethered shooting via ImageCaptureCore (PTP over USB), Aperture-style:
/// discover connected cameras, open a session, fire the shutter remotely,
/// and auto-download every NEW shot (whether triggered from OpenLens or the
/// camera's own shutter button) into a temp folder, handing each file to
/// `onDownloadedFile` for library import.
///
/// Threading: ImageCaptureCore calls delegates on its own queue, so all
/// published state is hopped onto the main queue; UI calls in (open/capture)
/// already arrive on main.
final class CameraTetherController: NSObject, ObservableObject,
    ICDeviceBrowserDelegate, ICCameraDeviceDelegate, ICCameraDeviceDownloadDelegate {

    @Published var cameras: [ICCameraDevice] = []
    @Published var openCamera: ICCameraDevice?
    /// Session open and the camera's content catalog fully enumerated —
    /// from here on, any added item is a new shot.
    @Published var sessionReady = false
    @Published var autoImport = true
    @Published var statusLines: [String] = []
    @Published var downloadsPending = 0
    @Published var shotsImported = 0

    /// Owner imports the downloaded file into the library (and may delete it).
    var onDownloadedFile: ((URL) -> Void)?

    private var browser: ICDeviceBrowser?
    private var catalogReady = false
    private let downloadDir: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLensTether-\(ProcessInfo.processInfo.processIdentifier)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // MARK: - Lifecycle

    func startBrowsing() {
        guard browser == nil else { return }
        let b = ICDeviceBrowser()
        b.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue
            | ICDeviceLocationTypeMask.local.rawValue
        b.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: mask) ?? .camera
        b.start()
        browser = b
        log("Looking for cameras — connect via USB (PTP/\"PC connect\" mode)…")
    }

    /// Ends the session and discovery (sheet closed).
    func stopAll() {
        if let cam = openCamera {
            cam.requestCloseSession()
        }
        browser?.stop()
        browser = nil
        openCamera = nil
        sessionReady = false
        catalogReady = false
        cameras = []
    }

    func open(_ camera: ICCameraDevice) {
        if let old = openCamera, old !== camera { old.requestCloseSession() }
        catalogReady = false
        sessionReady = false
        openCamera = camera
        camera.delegate = self
        camera.requestOpenSession()
        log("Opening session on \(camera.name ?? "camera")…")
    }

    // MARK: - Actions

    func takePicture() {
        guard let cam = openCamera else { return }
        cam.requestTakePicture()
        log("Shutter requested…")
    }

    /// Downloads EVERY image file currently on the camera (simple card
    /// import — no picking UI yet).
    func downloadAll() {
        guard let cam = openCamera else { return }
        let files = (cam.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        guard !files.isEmpty else { log("No files on the camera."); return }
        log("Downloading all \(files.count) file(s)…")
        onMain { self.downloadsPending += files.count }
        for file in files { download(file) }
    }

    var cameraFileCount: Int {
        (openCamera?.mediaFiles ?? []).count
    }

    private func download(_ file: ICCameraFile) {
        guard let cam = openCamera else { return }
        cam.requestDownloadFile(
            file,
            options: [ICDownloadOption.downloadsDirectoryURL: downloadDir as NSURL,
                      ICDownloadOption.overwrite: true],
            downloadDelegate: self,
            didDownloadSelector: #selector(didDownloadFile(_:error:options:contextInfo:)),
            contextInfo: nil)
    }

    private func log(_ line: String) {
        onMain {
            self.statusLines.append(line)
            if self.statusLines.count > 8 { self.statusLines.removeFirst() }
        }
    }

    private func onMain(_ body: @escaping () -> Void) {
        if Thread.isMainThread { body() } else { DispatchQueue.main.async(execute: body) }
    }

    // MARK: - ICDeviceBrowserDelegate

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let cam = device as? ICCameraDevice else { return }
        onMain {
            if !self.cameras.contains(where: { $0 === cam }) { self.cameras.append(cam) }
        }
        log("Found \(device.name ?? "camera").")
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        onMain {
            self.cameras.removeAll { $0 === device }
            if self.openCamera === device {
                self.openCamera = nil
                self.sessionReady = false
                self.catalogReady = false
            }
        }
        log("\(device.name ?? "Camera") disconnected.")
    }

    // MARK: - ICDeviceDelegate

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        if let error {
            log("Couldn't open session: \(error.localizedDescription)")
            onMain { self.openCamera = nil }
        } else {
            log("Session open — enumerating camera contents…")
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        onMain {
            if self.openCamera === device {
                self.openCamera = nil
                self.sessionReady = false
                self.catalogReady = false
            }
        }
    }

    func didRemove(_ device: ICDevice) {
        onMain {
            self.cameras.removeAll { $0 === device }
            if self.openCamera === device {
                self.openCamera = nil
                self.sessionReady = false
            }
        }
    }

    // MARK: - ICCameraDeviceDelegate

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        catalogReady = true
        onMain { self.sessionReady = true }
        let n = ((device.mediaFiles ?? []) as [ICCameraItem]).count
        log("Ready. \(n) file(s) on the camera. New shots will "
            + (autoImport ? "import automatically." : "be listed here."))
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        // Items streamed during initial enumeration are the card's existing
        // contents; only items added after the catalog completed are shots.
        guard catalogReady else { return }
        let files = items.compactMap { $0 as? ICCameraFile }
        guard !files.isEmpty else { return }
        for file in files {
            log("New shot: \(file.name ?? "file")")
            if autoImport {
                onMain { self.downloadsPending += 1 }
                download(file)
            }
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didCompleteDeleteFilesWithError error: Error?) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDevice(_ camera: ICCameraDevice,
                      didReceiveThumbnail thumbnail: CGImage?,
                      for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice,
                      didReceiveMetadata metadata: [AnyHashable: Any]?,
                      for item: ICCameraItem, error: Error?) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        log("The camera is locked by another app — quit Photos/Image Capture/EOS Utility.")
    }

    // MARK: - Download callback

    @objc func didDownloadFile(_ file: ICCameraFile, error: Error?,
                               options: [String: Any], contextInfo: UnsafeMutableRawPointer?) {
        onMain { self.downloadsPending = max(0, self.downloadsPending - 1) }
        if let error {
            log("Download failed for \(file.name ?? "file"): \(error.localizedDescription)")
            return
        }
        // The actual on-disk name is echoed back (may differ on collision).
        let savedName = (options[ICDownloadOption.savedFilename.rawValue] as? String)
            ?? file.name ?? "shot"
        let url = downloadDir.appendingPathComponent(savedName)
        log("Downloaded \(savedName).")
        onMain {
            self.shotsImported += 1
            self.onDownloadedFile?(url)
        }
    }
}
