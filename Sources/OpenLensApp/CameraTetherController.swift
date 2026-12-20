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

    // Canon EOS remote (PTP pass-through) state, mirrored for SwiftUI.
    @Published var eosActive = false
    @Published var liveViewOn = false
    @Published var liveViewImage: NSImage?
    @Published var eosCurrent: [UInt32: UInt32] = [:]
    @Published var eosChoices: [UInt32: [UInt32]] = [:]
    private var eos: EOSPTPRemote?

    /// Cached at session-ready. NEVER read camera.mediaFiles from a SwiftUI
    /// render path: with the EOS panel re-rendering on every event tick, the
    /// repeated ICC device access during transfers stalled the main thread
    /// (Daniel's beachball).
    @Published var cameraFileCount = 0

    /// Full session log (the visible log keeps only the last lines).
    private(set) var diagnostics: [String] = []
    var diagnosticsText: String { diagnostics.joined(separator: "\n") }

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
        teardownEOS()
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

    // MARK: - Canon EOS remote

    /// Canon DSLRs ignore standard PTP capture, so once the session is ready
    /// we drive Canon's own protocol through ICC's PTP pass-through.
    private func setupEOSIfCanon(_ camera: ICCameraDevice) {
        let name = (camera.name ?? "").lowercased()
        guard name.contains("canon") || name.contains("eos") else { return }
        let remote = EOSPTPRemote(camera: camera, downloadDir: downloadDir)
        remote.onLog = { [weak self] line in self?.log(line) }
        remote.onFileDownloaded = { [weak self] url in
            guard let self else { return }
            self.shotsImported += 1
            self.onDownloadedFile?(url)
        }
        remote.onPropsChanged = { [weak self] in
            guard let self, let eos = self.eos else { return }
            self.eosCurrent = eos.current
            self.eosChoices = eos.choices
        }
        remote.onLiveViewFrame = { [weak self] image in
            self?.liveViewImage = image
        }
        eos = remote
        eosActive = true
        remote.begin()
    }

    private func teardownEOS() {
        eos?.end()
        eos = nil
        eosActive = false
        liveViewOn = false
        liveViewImage = nil
        eosCurrent = [:]
        eosChoices = [:]
    }

    func toggleLiveView() {
        guard let eos else { return }
        if eos.liveViewOn {
            eos.stopLiveView()
            liveViewOn = false
            liveViewImage = nil
        } else {
            eos.startLiveView()
            liveViewOn = true
        }
    }

    func setEOSProp(_ prop: EOSPTPRemote.Prop, to code: UInt32) {
        eos?.set(prop, to: code)
        // Optimistic: the event stream confirms (or corrects) shortly.
        eosCurrent[prop.rawValue] = code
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
        if let eos, eos.active {
            eos.capture()
            return
        }
        guard let cam = openCamera else { return }
        cam.requestTakePicture()
        log("Shutter requested…")
    }

    /// Downloads EVERY image file currently on the camera (simple card
    /// import — no picking UI yet). Unavailable while Canon remote control
    /// is active: remote mode switches the camera to EOS eventing and ICC's
    /// file handles stop answering.
    func downloadAll() {
        guard !eosActive else {
            log("Card import is unavailable during Canon remote control — "
                + "new shots import automatically. For the card's existing "
                + "contents, use a card reader or Import Photos.")
            return
        }
        guard let cam = openCamera else { return }
        let files = (cam.mediaFiles ?? []).compactMap { $0 as? ICCameraFile }
        guard !files.isEmpty else { log("No files on the camera."); return }
        log("Downloading all \(files.count) file(s)…")
        onMain { self.downloadsPending += files.count }
        for file in files { download(file) }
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
            self.diagnostics.append(line)
            if self.diagnostics.count > 800 { self.diagnostics.removeFirst(100) }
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
                self.teardownEOS()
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
                self.teardownEOS()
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
                self.teardownEOS()
                self.openCamera = nil
                self.sessionReady = false
            }
        }
    }

    // MARK: - ICCameraDeviceDelegate

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        catalogReady = true
        let n = (device.mediaFiles ?? []).count
        log("Ready. \(n) file(s) on the camera. New shots will "
            + (autoImport ? "import automatically." : "be listed here."))
        onMain {
            self.sessionReady = true
            self.cameraFileCount = n
            self.setupEOSIfCanon(device)
        }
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
