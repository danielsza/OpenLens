import Foundation
import AppKit

/// Client for camera-helper, OpenLens's tethering process built on libgphoto2
/// (camera-helper/main.cpp). The helper runs the camera in a process of its
/// own, so a hang inside camera I/O can never freeze OpenLens — and
/// libgphoto2 brings tested remote control (shutter, settings, live view)
/// for Canon, Nikon, Sony and hundreds of other bodies.
///
/// Protocol (see main.cpp): commands "<id> <op> [arg]" on stdin; stdout is
/// framed as 4-byte big-endian length + kind byte (0 JSON, 1 live-view JPEG)
/// + payload. The helper ships at Contents/Helpers/camera-helper; plain dev
/// builds without it fall back to the ImageCaptureCore tether panel.
@MainActor
final class GPhotoBackend: ObservableObject {

    struct CameraInfo: Identifiable, Equatable {
        let id: String      // "gphoto:<model>"
        let name: String
    }

    struct Prop: Identifiable, Equatable {
        let key: String     // mode, iso, shutter, aperture, ev, wb
        let options: [String]
        let value: Int
        let writable: Bool
        var id: String { key }
    }

    @Published var running = false
    @Published var cameras: [CameraInfo] = []
    @Published var opened: CameraInfo?
    @Published var props: [Prop] = []
    @Published var liveViewOn = false
    @Published var liveViewImage: NSImage?
    @Published var busy = false          // a shoot is in flight

    var onLog: ((String) -> Void)?
    var onPhotoFiles: (([URL]) -> Void)?

    static var helperURL: URL? {
        let url = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers/camera-helper")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }
    static var available: Bool { helperURL != nil }

    private var process: Process?
    private var commandPipe: Pipe?
    private var nextID = 1
    private var handlers: [Int: ([String: Any]) -> Void] = [:]
    private var buffer = Data()
    private let photosDir: URL = {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("OpenLensGphoto-\(ProcessInfo.processInfo.processIdentifier)",
                                    isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    // MARK: - Process lifecycle

    func start() {
        guard process == nil, let helper = Self.helperURL else { return }
        let p = Process()
        p.executableURL = helper
        p.arguments = ["--dir", photosDir.path]
        let inPipe = Pipe(), outPipe = Pipe(), errPipe = Pipe()
        p.standardInput = inPipe
        p.standardOutput = outPipe
        p.standardError = errPipe
        outPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            Task { @MainActor in self?.consume(data) }
        }
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty,
                  let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in
                for line in text.split(separator: "\n") where !line.isEmpty {
                    self?.onLog?("helper: \(line)")
                }
            }
        }
        p.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                self?.onLog?("Camera helper exited.")
                self?.cleanup()
            }
        }
        do {
            try p.run()
        } catch {
            onLog?("Couldn't start the camera helper: \(error.localizedDescription)")
            return
        }
        process = p
        commandPipe = inPipe
        running = true
        onLog?("Camera helper started (libgphoto2).")
        refreshCameras()
    }

    func stop() {
        guard let p = process else { return }
        request("close") { _ in }
        // Closing stdin is the helper's signal to end the session and exit.
        try? commandPipe?.fileHandleForWriting.close()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
            if p.isRunning { p.terminate() }
        }
        cleanup()
    }

    private func cleanup() {
        process = nil
        commandPipe = nil
        running = false
        opened = nil
        props = []
        liveViewOn = false
        liveViewImage = nil
        busy = false
        handlers = [:]
        buffer = Data()
    }

    // MARK: - Commands

    func refreshCameras() {
        request("list") { [weak self] reply in
            let cams = (reply["cameras"] as? [[String: Any]]) ?? []
            self?.cameras = cams.compactMap { c in
                guard let id = c["id"] as? String, let name = c["name"] as? String else { return nil }
                return CameraInfo(id: id, name: name)
            }
        }
    }

    func open(_ camera: CameraInfo) {
        onLog?("Opening \(camera.name)…")
        request("open \(camera.id)") { [weak self] reply in
            guard let self else { return }
            if self.ok(reply, "open") {
                self.opened = camera
                self.onLog?("Session open.")
                self.refreshProps()
            }
        }
    }

    func closeCamera() {
        request("close") { [weak self] _ in
            self?.opened = nil
            self?.props = []
            self?.liveViewOn = false
            self?.liveViewImage = nil
        }
    }

    func refreshProps() {
        request("props") { [weak self] reply in
            guard let self, self.ok(reply, "props") else { return }
            let raw = (reply["props"] as? [[String: Any]]) ?? []
            self.props = raw.compactMap { p in
                guard let key = p["key"] as? String,
                      let options = p["options"] as? [String],
                      let value = p["value"] as? Int else { return nil }
                return Prop(key: key, options: options, value: value,
                            writable: (p["writable"] as? Bool) ?? false)
            }
        }
    }

    func set(_ key: String, index: Int) {
        request("set \(key) \(index)") { [weak self] reply in
            guard let self else { return }
            _ = self.ok(reply, "set \(key)")
            self.refreshProps()
        }
    }

    func setLive(_ on: Bool) {
        liveViewOn = on
        if !on { liveViewImage = nil }
        request("live \(on ? 1 : 0)") { [weak self] reply in _ = self?.ok(reply, "live view") }
    }

    func focus() {
        request("focus") { [weak self] reply in _ = self?.ok(reply, "focus") }
    }

    func shoot() {
        guard !busy else { return }
        busy = true
        request("shoot") { [weak self] reply in
            guard let self else { return }
            self.busy = false
            guard self.ok(reply, "shoot") else { return }
            let files = ((reply["files"] as? [String]) ?? []).map { URL(fileURLWithPath: $0) }
            if files.isEmpty {
                self.onLog?("The camera reported no files.")
            } else {
                self.onLog?("Shot: \(files.map(\.lastPathComponent).joined(separator: ", "))")
                self.onPhotoFiles?(files)
            }
        }
    }

    /// Logs the error of a failed reply; true when the reply is ok.
    private func ok(_ reply: [String: Any], _ what: String) -> Bool {
        if (reply["ok"] as? Bool) == true { return true }
        let message = (reply["message"] as? String) ?? "failed"
        onLog?("\(what): \(message)")
        return false
    }

    private func request(_ command: String, completion: @escaping ([String: Any]) -> Void) {
        guard let pipe = commandPipe else { return }
        let id = nextID
        nextID += 1
        handlers[id] = completion
        let line = "\(id) \(command)\n"
        pipe.fileHandleForWriting.write(Data(line.utf8))
    }

    // MARK: - Framing (4-byte big-endian length, kind byte, payload)

    private func consume(_ data: Data) {
        buffer.append(data)
        while buffer.count >= 5 {
            let n = Int(buffer[buffer.startIndex]) << 24
                | Int(buffer[buffer.startIndex + 1]) << 16
                | Int(buffer[buffer.startIndex + 2]) << 8
                | Int(buffer[buffer.startIndex + 3])
            let kind = buffer[buffer.startIndex + 4]
            guard n >= 0, buffer.count >= 5 + n else { return }
            let payload = buffer.subdata(in: (buffer.startIndex + 5)..<(buffer.startIndex + 5 + n))
            buffer.removeFirst(5 + n)
            switch kind {
            case 0: handleJSON(payload)
            case 1:
                if liveViewOn, let image = NSImage(data: payload) {
                    liveViewImage = image
                }
            default:
                break
            }
        }
    }

    private func handleJSON(_ payload: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: payload),
              let reply = object as? [String: Any] else { return }
        if let id = reply["id"] as? Int, let handler = handlers.removeValue(forKey: id) {
            handler(reply)
        } else if let event = reply["event"] as? String {
            if event == "lost" {
                onLog?("The camera went away.")
                opened = nil
                props = []
                liveViewOn = false
                liveViewImage = nil
            }
        }
    }
}
