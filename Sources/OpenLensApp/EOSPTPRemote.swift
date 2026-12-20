import Foundation
import AppKit
import ImageCaptureCore

/// Canon EOS remote control over ImageCaptureCore's raw PTP pass-through.
///
/// ImageCaptureCore's `requestTakePicture` only speaks STANDARD PTP
/// InitiateCapture, which Canon DSLRs don't implement — Canon uses vendor
/// opcodes (the same protocol gphoto2 and Canon's EDSDK speak). This class
/// drives those directly: remote mode, shutter release, ISO/aperture/shutter
/// read+write, EVF live view, and — crucially — its OWN download pipeline:
/// in remote mode the camera announces new shots only on the EOS event
/// stream (ICC never sees them), so we fetch each object ourselves with
/// chunked EOS GetPartialObject + TransferComplete.
///
/// All entry points must be called on the main thread; ICC callbacks are
/// hopped back onto main before any state changes.
final class EOSPTPRemote: NSObject {

    // Canon EOS PTP opcodes (as catalogued by gphoto2's ptp.h).
    private enum Op {
        static let setRemoteMode: UInt16 = 0x9114
        static let setEventMode: UInt16 = 0x9115
        static let getEvent: UInt16 = 0x9116
        static let remoteRelease: UInt16 = 0x910F
        static let remoteReleaseOn: UInt16 = 0x9128
        static let remoteReleaseOff: UInt16 = 0x9129
        static let setPropValue: UInt16 = 0x9110
        static let getViewFinderData: UInt16 = 0x9153
        static let getPartialObject: UInt16 = 0x9107
        static let transferComplete: UInt16 = 0x9117
    }

    /// EOS property codes OpenLens exposes.
    enum Prop: UInt32 {
        case aperture = 0xD101
        case shutter = 0xD102
        case iso = 0xD103
        case evfOutputDevice = 0xD1B0
        case evfMode = 0xD1B3
    }

    private enum PTPEvent {
        static let propValueChanged: UInt32 = 0xC189
        static let availListChanged: UInt32 = 0xC18A
        static let objectAddedEx: UInt32 = 0xC181
        static let objectAddedEx64: UInt32 = 0xC1A7
    }

    private let okResponse: UInt16 = 0x2001

    weak var camera: ICCameraDevice?
    var onLog: ((String) -> Void)?
    /// Current values or allowed lists changed — read `current`/`choices`.
    var onPropsChanged: (() -> Void)?
    var onLiveViewFrame: ((NSImage) -> Void)?
    /// A new shot was fetched off the camera into `downloadDir`.
    var onFileDownloaded: ((URL) -> Void)?

    private(set) var current: [UInt32: UInt32] = [:]     // propCode → value
    private(set) var choices: [UInt32: [UInt32]] = [:]   // propCode → allowed values
    private(set) var active = false
    private(set) var liveViewOn = false

    private let downloadDir: URL
    private var eventTimer: Timer?
    private var lvTimer: Timer?
    private var eventInFlight = false
    private var lvInFlight = false
    private var usedReleaseFallback = false
    private var emptyPollsLogged = 0
    private var parsesLogged = 0
    private var loggedRCs = Set<String>()

    // One object download at a time, chunked.
    private struct Download {
        let oid: UInt32
        let size: UInt64
        let name: String
        var bytes: Data
    }
    private var downloadQueue: [Download] = []
    private var activeDownload: Download?
    private let chunkSize: UInt32 = 1 << 20   // 1 MB per GetPartialObject

    init(camera: ICCameraDevice, downloadDir: URL) {
        self.camera = camera
        self.downloadDir = downloadDir
        super.init()
    }

    // MARK: - Session

    func begin() {
        guard !active else { return }
        active = true
        send(Op.setRemoteMode, params: [1])
        send(Op.setEventMode, params: [1])
        eventTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.pollEvents()
        }
        onLog?("Canon remote control starting…")
    }

    func end() {
        if liveViewOn { stopLiveView() }
        eventTimer?.invalidate(); eventTimer = nil
        lvTimer?.invalidate(); lvTimer = nil
        if active, camera != nil { send(Op.setRemoteMode, params: [0]) }
        active = false
    }

    // MARK: - Actions

    func capture() {
        usedReleaseFallback = false
        send(Op.remoteRelease, params: [])
    }

    func set(_ prop: Prop, to value: UInt32) {
        var payload = Data()
        payload.appendU32(0x0C)
        payload.appendU32(prop.rawValue)
        payload.appendU32(value)
        send(Op.setPropValue, params: [], data: payload)
    }

    func startLiveView() {
        guard !liveViewOn else { return }
        liveViewOn = true
        set(.evfMode, to: 1)
        set(.evfOutputDevice, to: 2)        // 2 = computer
        lvTimer = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: true) { [weak self] _ in
            self?.pollLiveView()
        }
        onLog?("Live view starting (the mirror flips up)…")
    }

    func stopLiveView() {
        guard liveViewOn || lvTimer != nil else { return }
        liveViewOn = false
        lvTimer?.invalidate(); lvTimer = nil
        lvInFlight = false
        set(.evfOutputDevice, to: 0)
        set(.evfMode, to: 0)
        onLog?("Live view stopped.")
    }

    // MARK: - Polling

    private func pollEvents() {
        guard active, !eventInFlight else { return }
        eventInFlight = true
        send(Op.getEvent, params: [])
    }

    private func pollLiveView() {
        guard liveViewOn, !lvInFlight else { return }
        lvInFlight = true
        send(Op.getViewFinderData, params: [0x0010_0000])
    }

    // MARK: - PTP plumbing

    /// Builds a PTP command container (12-byte header + u32 params) and sends
    /// it through ImageCaptureCore, which owns transport + transaction ids.
    private func send(_ opcode: UInt16, params: [UInt32], data: Data? = nil) {
        guard let camera else { return }
        var cmd = Data()
        cmd.appendU32(UInt32(12 + 4 * params.count))
        cmd.appendU16(1)                        // container type: command
        cmd.appendU16(opcode)
        cmd.appendU32(0)                        // transaction id (ICC fills it)
        for p in params { cmd.appendU32(p) }
        camera.requestSendPTPCommand(
            cmd, outData: data, sendCommandDelegate: self,
            didSendCommand: #selector(cameraDevice(_:didSendPTPCommand:inData:response:error:contextInfo:)),
            contextInfo: nil)
    }

    @objc func cameraDevice(_ camera: ICCameraDevice, didSendPTPCommand command: Data,
                            inData data: Data?, response: Data?, error: Error?,
                            contextInfo: UnsafeMutableRawPointer?) {
        let opcode = command.u16(at: 6) ?? 0
        let rc = response?.u16(at: 6) ?? 0
        DispatchQueue.main.async { [weak self] in
            self?.handle(opcode: opcode, rc: rc, data: data, error: error)
        }
    }

    private func handle(opcode: UInt16, rc: UInt16, data: Data?, error: Error?) {
        if let error {
            logOnce("PTP 0x\(hex16(opcode)) error: \(error.localizedDescription)")
            if opcode == Op.getEvent { eventInFlight = false }
            if opcode == Op.getViewFinderData { lvInFlight = false }
            if opcode == Op.getPartialObject { failActiveDownload("transport error") }
            return
        }
        switch opcode {
        case Op.setRemoteMode:
            onLog?(rc == okResponse ? "Remote mode OK."
                   : "Remote mode refused (0x\(hex16(rc))).")
        case Op.setEventMode:
            onLog?(rc == okResponse ? "Event mode OK."
                   : "Event mode refused (0x\(hex16(rc))).")
        case Op.remoteRelease:
            if rc == okResponse {
                onLog?("Shutter released.")
            } else {
                onLog?("Shutter response 0x\(hex16(rc)).")
                if !usedReleaseFallback {
                    usedReleaseFallback = true
                    onLog?("Trying press/release sequence…")
                    send(Op.remoteReleaseOn, params: [2, 0])    // full press
                    send(Op.remoteReleaseOff, params: [2, 0])
                }
            }
        case Op.remoteReleaseOn, Op.remoteReleaseOff:
            if rc != okResponse {
                onLog?("Press/release response 0x\(hex16(rc)) — lens may be "
                       + "hunting for focus (try manual focus).")
            }
        case Op.setPropValue:
            onLog?(rc == okResponse ? "Setting applied."
                   : "Setting refused (0x\(hex16(rc))) — check the mode dial "
                     + "(ISO needs P/Tv/Av/M; aperture needs Av/M; shutter needs Tv/M).")
        case Op.getEvent:
            eventInFlight = false
            if rc == okResponse {
                let bytes = data ?? Data()
                if bytes.count > 8 {
                    parseEvents(bytes)
                } else if emptyPollsLogged < 2 {
                    emptyPollsLogged += 1
                    onLog?("Event poll: empty (\(bytes.count) bytes).")
                }
            } else {
                logOnce("GetEvent response 0x\(hex16(rc)).")
            }
        case Op.getViewFinderData:
            lvInFlight = false
            if rc == okResponse, let data {
                if let image = extractLiveViewJPEG(data) {
                    onLiveViewFrame?(image)
                } else {
                    logOnce("Live view data \(data.count) bytes but no JPEG block.")
                }
            } else if rc == 0xA102 {
                logOnce("Live view warming up (0xA102)…")
            } else {
                logOnce("Live view response 0x\(hex16(rc)).")
            }
        case Op.getPartialObject:
            handleChunk(rc: rc, data: data)
        case Op.transferComplete:
            if rc != okResponse { logOnce("TransferComplete response 0x\(hex16(rc)).") }
        default:
            break
        }
    }

    // MARK: - EOS event stream

    /// The event payload is a sequence of records: u32 length, u32 type,
    /// then type-specific fields (layouts per gphoto2's ptp-pack).
    private func parseEvents(_ data: Data) {
        var off = 0
        var props = 0, lists = 0, objects = 0
        var unknown = Set<UInt32>()
        var changed = false
        while off + 8 <= data.count {
            guard let lenRaw = data.u32(at: off), let type = data.u32(at: off + 4),
                  lenRaw >= 8, off + Int(lenRaw) <= data.count else { break }
            let len = Int(lenRaw)
            switch type {
            case PTPEvent.propValueChanged where len >= 16:
                if let prop = data.u32(at: off + 8), let value = data.u32(at: off + 12),
                   isExposureProp(prop) {
                    props += 1
                    if current[prop] != value { current[prop] = value; changed = true }
                }
            case PTPEvent.availListChanged where len >= 20:
                if let prop = data.u32(at: off + 8), let countRaw = data.u32(at: off + 16),
                   isExposureProp(prop) {
                    let count = Int(countRaw)
                    if count >= 0, count <= 512, len >= 20 + 4 * count {
                        var list: [UInt32] = []
                        list.reserveCapacity(count)
                        for i in 0..<count {
                            if let v = data.u32(at: off + 20 + 4 * i) { list.append(v) }
                        }
                        lists += 1
                        if choices[prop] != list { choices[prop] = list; changed = true }
                    }
                }
            case PTPEvent.objectAddedEx where len >= 0x21:
                objects += 1
                let oid = data.u32(at: off + 8) ?? 0
                let format = data.u16(at: off + 0x10) ?? 0
                let size = UInt64(data.u32(at: off + 0x1C) ?? 0)
                let name = data.cString(at: off + 0x20, limit: len - 0x20) ?? "IMG_\(oid)"
                if format != 0x3001 {   // skip folders
                    queueDownload(oid: oid, size: size, name: name)
                }
            case PTPEvent.objectAddedEx64 where len >= 0x25:
                objects += 1
                let oid = data.u32(at: off + 8) ?? 0
                let format = data.u16(at: off + 0x10) ?? 0
                let size = data.u64(at: off + 0x1C) ?? 0
                let name = data.cString(at: off + 0x24, limit: len - 0x24) ?? "IMG_\(oid)"
                if format != 0x3001 {
                    queueDownload(oid: oid, size: size, name: name)
                }
            case 0: // terminator
                off = data.count
                continue
            default:
                if type > 0xC000 { unknown.insert(type) }
            }
            off += len
        }
        if changed { onPropsChanged?() }
        if parsesLogged < 6 || objects > 0 {
            parsesLogged += 1
            let extra = unknown.isEmpty ? ""
                : " other:[\(unknown.prefix(5).map { "0x" + String($0, radix: 16) }.joined(separator: " "))]"
            onLog?("EOS events \(data.count)B — props:\(props) lists:\(lists) "
                   + "newObjects:\(objects)\(extra)")
        }
    }

    private func isExposureProp(_ prop: UInt32) -> Bool {
        prop == Prop.aperture.rawValue || prop == Prop.shutter.rawValue
            || prop == Prop.iso.rawValue
    }

    // MARK: - Object download (remote-mode shots never reach ICC)

    private func queueDownload(oid: UInt32, size: UInt64, name: String) {
        guard size > 0, size < 500_000_000 else {
            onLog?("New object \(name) has size \(size) — skipped.")
            return
        }
        onLog?("New shot \(name) (\(size / 1024) KB) — downloading…")
        downloadQueue.append(Download(oid: oid, size: size, name: name, bytes: Data()))
        startNextDownloadIfIdle()
    }

    private func startNextDownloadIfIdle() {
        guard activeDownload == nil, let next = downloadQueue.first else { return }
        downloadQueue.removeFirst()
        activeDownload = next
        requestNextChunk()
    }

    private func requestNextChunk() {
        guard let dl = activeDownload else { return }
        let remaining = dl.size - UInt64(dl.bytes.count)
        let chunk = UInt32(min(UInt64(chunkSize), remaining))
        send(Op.getPartialObject, params: [dl.oid, UInt32(truncatingIfNeeded: dl.bytes.count), chunk])
    }

    private func handleChunk(rc: UInt16, data: Data?) {
        guard var dl = activeDownload else { return }
        guard rc == okResponse else {
            failActiveDownload("response 0x\(hex16(rc))")
            return
        }
        let chunk = data ?? Data()
        dl.bytes.append(chunk)
        if UInt64(dl.bytes.count) >= dl.size || chunk.isEmpty {
            send(Op.transferComplete, params: [dl.oid])
            let url = downloadDir.appendingPathComponent(dl.name)
            do {
                try dl.bytes.write(to: url)
                onLog?("Downloaded \(dl.name) (\(dl.bytes.count / 1024) KB).")
                onFileDownloaded?(url)
            } catch {
                onLog?("Couldn't save \(dl.name): \(error.localizedDescription)")
            }
            activeDownload = nil
            startNextDownloadIfIdle()
        } else {
            activeDownload = dl
            requestNextChunk()
        }
    }

    private func failActiveDownload(_ reason: String) {
        if let dl = activeDownload {
            onLog?("Download of \(dl.name) failed (\(reason)).")
            send(Op.transferComplete, params: [dl.oid])
        }
        activeDownload = nil
        startNextDownloadIfIdle()
    }

    // MARK: - Live view frames

    /// Live view data is also block-framed: u32 length, u32 type; type 1
    /// carries a complete JPEG frame.
    private func extractLiveViewJPEG(_ data: Data) -> NSImage? {
        var off = 0
        while off + 8 <= data.count {
            guard let lenRaw = data.u32(at: off), let type = data.u32(at: off + 4),
                  lenRaw >= 8, off + Int(lenRaw) <= data.count else { break }
            let len = Int(lenRaw)
            if type == 1, len > 8 {
                let start = data.startIndex + off + 8
                let end = data.startIndex + off + len
                return NSImage(data: data.subdata(in: start..<end))
            }
            off += len
        }
        return nil
    }

    // MARK: - Log helpers

    private func logOnce(_ line: String) {
        guard !loggedRCs.contains(line) else { return }
        loggedRCs.insert(line)
        onLog?(line)
    }

    private func hex16(_ v: UInt16) -> String {
        String(format: "%04X", v)
    }
}

// MARK: - EOS value labels (gphoto2's tables; unknown codes show as hex)

enum EOSLabel {
    static func iso(_ code: UInt32) -> String {
        if code == 0 { return "Auto" }
        if let v = isoTable[code] { return "\(v)" }
        return String(format: "0x%02X", code)
    }

    static func aperture(_ code: UInt32) -> String {
        if let v = apertureTable[code] { return "ƒ\(v)" }
        return String(format: "0x%02X", code)
    }

    static func shutter(_ code: UInt32) -> String {
        if let v = shutterTable[code] { return v }
        return String(format: "0x%02X", code)
    }

    private static let isoTable: [UInt32: Int] = [
        0x40: 50, 0x48: 100, 0x4b: 125, 0x4d: 160, 0x50: 200, 0x53: 250,
        0x55: 320, 0x58: 400, 0x5b: 500, 0x5d: 640, 0x60: 800, 0x63: 1000,
        0x65: 1250, 0x68: 1600, 0x6b: 2000, 0x6d: 2500, 0x70: 3200,
        0x73: 4000, 0x75: 5000, 0x78: 6400, 0x7b: 8000, 0x7d: 10000,
        0x80: 12800, 0x83: 16000, 0x85: 20000, 0x88: 25600, 0x90: 51200,
        0x98: 102400,
    ]

    private static let apertureTable: [UInt32: String] = [
        0x08: "1.0", 0x0B: "1.1", 0x0C: "1.2", 0x0D: "1.2", 0x10: "1.4",
        0x13: "1.6", 0x14: "1.8", 0x15: "1.8", 0x18: "2.0", 0x1B: "2.2",
        0x1C: "2.5", 0x1D: "2.5", 0x20: "2.8", 0x23: "3.2", 0x24: "3.5",
        0x25: "3.5", 0x28: "4.0", 0x2B: "4.5", 0x2C: "4.5", 0x2D: "5.0",
        0x30: "5.6", 0x33: "6.3", 0x34: "6.7", 0x35: "7.1", 0x38: "8.0",
        0x3B: "9.0", 0x3C: "9.5", 0x3D: "10", 0x40: "11", 0x43: "13",
        0x44: "13", 0x45: "14", 0x48: "16", 0x4B: "18", 0x4C: "19",
        0x4D: "20", 0x50: "22", 0x53: "25", 0x55: "29", 0x58: "32",
    ]

    private static let shutterTable: [UInt32: String] = [
        0x0C: "Bulb", 0x10: "30\"", 0x13: "25\"", 0x14: "20\"", 0x15: "20\"",
        0x18: "15\"", 0x1B: "13\"", 0x1C: "10\"", 0x1D: "10\"", 0x20: "8\"",
        0x23: "6\"", 0x24: "6\"", 0x25: "5\"", 0x28: "4\"", 0x2B: "3\"2",
        0x2C: "3\"", 0x2D: "2\"5", 0x30: "2\"", 0x33: "1\"6", 0x34: "1\"5",
        0x35: "1\"3", 0x38: "1\"", 0x3B: "0\"8", 0x3C: "0\"7", 0x3D: "0\"6",
        0x40: "0\"5", 0x43: "0\"4", 0x44: "0\"3", 0x45: "0\"3", 0x48: "1/4",
        0x4B: "1/5", 0x4C: "1/6", 0x4D: "1/6", 0x50: "1/8", 0x53: "1/10",
        0x54: "1/10", 0x55: "1/13", 0x58: "1/15", 0x5B: "1/20", 0x5C: "1/20",
        0x5D: "1/25", 0x60: "1/30", 0x63: "1/40", 0x64: "1/45", 0x65: "1/50",
        0x68: "1/60", 0x6B: "1/80", 0x6C: "1/90", 0x6D: "1/100", 0x70: "1/125",
        0x73: "1/160", 0x74: "1/180", 0x75: "1/200", 0x78: "1/250",
        0x7B: "1/320", 0x7C: "1/350", 0x7D: "1/400", 0x80: "1/500",
        0x83: "1/640", 0x84: "1/750", 0x85: "1/800", 0x88: "1/1000",
        0x8B: "1/1250", 0x8C: "1/1500", 0x8D: "1/1600", 0x90: "1/2000",
        0x93: "1/2500", 0x94: "1/3000", 0x95: "1/3200", 0x98: "1/4000",
        0x9B: "1/5000", 0x9C: "1/6000", 0x9D: "1/6400", 0xA0: "1/8000",
    ]
}

// MARK: - Little-endian Data helpers

private extension Data {
    mutating func appendU16(_ value: UInt16) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
    }

    mutating func appendU32(_ value: UInt32) {
        append(UInt8(value & 0xFF))
        append(UInt8((value >> 8) & 0xFF))
        append(UInt8((value >> 16) & 0xFF))
        append(UInt8((value >> 24) & 0xFF))
    }

    func u16(at offset: Int) -> UInt16? {
        guard count >= offset + 2 else { return nil }
        let i = startIndex + offset
        return UInt16(self[i]) | (UInt16(self[i + 1]) << 8)
    }

    func u32(at offset: Int) -> UInt32? {
        guard count >= offset + 4 else { return nil }
        let i = startIndex + offset
        return UInt32(self[i]) | (UInt32(self[i + 1]) << 8)
            | (UInt32(self[i + 2]) << 16) | (UInt32(self[i + 3]) << 24)
    }

    func u64(at offset: Int) -> UInt64? {
        guard let lo = u32(at: offset), let hi = u32(at: offset + 4) else { return nil }
        return UInt64(lo) | (UInt64(hi) << 32)
    }

    /// NUL-terminated ASCII/UTF-8 string at offset, at most `limit` bytes.
    func cString(at offset: Int, limit: Int) -> String? {
        guard limit > 0, count >= offset + 1 else { return nil }
        let start = startIndex + offset
        let end = Swift.min(start + limit, endIndex)
        let slice = self[start..<end]
        let terminated = slice.prefix(while: { $0 != 0 })
        guard !terminated.isEmpty else { return nil }
        return String(data: Data(terminated), encoding: .utf8)
    }
}
