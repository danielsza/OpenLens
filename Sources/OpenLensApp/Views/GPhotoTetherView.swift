import SwiftUI
import AppKit
import OpenLensKit

/// The tether panel when the libgphoto2 camera-helper ships in the bundle:
/// camera list, remote shutter, live view, and the camera's own settings
/// (mode/ISO/shutter/aperture/EV/WB with exactly the values the body offers).
/// Every file a capture produces (RAW included) imports into the current
/// project.
struct GPhotoTetherView: View {
    @ObservedObject var store: LibraryStore
    @Binding var isPresented: Bool

    @StateObject private var backend = GPhotoBackend()
    @State private var logLines: [String] = []
    @State private var diagnostics: [String] = []

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Tethered Shooting").font(.headline)
                Text(destinationLabel).font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { isPresented = false }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()

            if backend.opened == nil {
                picker
            } else {
                session
            }

            Divider()
            logView
        }
        .frame(minWidth: 640, minHeight: 440)
        .onAppear {
            backend.onLog = { line in log(line) }
            backend.onPhotoFiles = { files in
                for url in files { store.importTetheredFile(url) }
            }
            backend.start()
        }
        .onDisappear { backend.stop() }
    }

    private var destinationLabel: String {
        let id = store.selectedProjectID ?? store.projects.first?.id
        let name = store.projects.first(where: { $0.id == id })?.name ?? "—"
        return "→ \(name)"
    }

    private func log(_ line: String) {
        logLines.append(line)
        if logLines.count > 8 { logLines.removeFirst() }
        diagnostics.append(line)
        if diagnostics.count > 800 { diagnostics.removeFirst(100) }
    }

    // MARK: - Camera picker

    private var picker: some View {
        VStack(spacing: 12) {
            if backend.cameras.isEmpty {
                Image(systemName: "camera")
                    .font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Connect a camera via USB").font(.headline)
                Text("Turn the camera on and quit Photos, Image Capture and the maker's "
                     + "own utility — only one app can hold the camera at a time.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 400)
                Button("Look Again") { backend.refreshCameras() }
            } else {
                Text("Choose a camera").font(.headline)
                ForEach(backend.cameras) { camera in
                    Button {
                        backend.open(camera)
                    } label: {
                        Label(camera.name, systemImage: "camera")
                            .frame(minWidth: 240)
                    }
                    .controlSize(.large)
                }
                Button("Look Again") { backend.refreshCameras() }
                    .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    // MARK: - Open session

    private var session: some View {
        VStack(spacing: 12) {
            Text(backend.opened?.name ?? "Camera")
                .font(.title3.weight(.semibold))

            if backend.liveViewOn {
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
                    if let frame = backend.liveViewImage {
                        Image(nsImage: frame)
                            .resizable().scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(maxWidth: 580)
                .frame(height: 330)
            }

            HStack(spacing: 10) {
                Button {
                    backend.shoot()
                } label: {
                    Label(backend.busy ? "Capturing…" : "Capture",
                          systemImage: "circle.inset.filled")
                        .font(.title3)
                        .frame(minWidth: 170, minHeight: 34)
                }
                .keyboardShortcut("t", modifiers: [.command])
                .buttonStyle(.borderedProminent)
                .disabled(backend.busy)
                .help("Fire the shutter (⌘T)")

                Button("Focus") { backend.focus() }
                    .help("Drive autofocus once without shooting")

                Toggle("Live View", isOn: Binding(
                    get: { backend.liveViewOn },
                    set: { backend.setLive($0) }
                ))
                .toggleStyle(.switch)
            }

            propsRows
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(16)
    }

    private var propsRows: some View {
        let items = backend.props
        return VStack(spacing: 8) {
            if items.isEmpty {
                Text("Reading the camera's settings…")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack(spacing: 14) {
                    ForEach(items.prefix(3)) { propPicker($0) }
                }
                if items.count > 3 {
                    HStack(spacing: 14) {
                        ForEach(items.dropFirst(3)) { propPicker($0) }
                    }
                }
            }
        }
    }

    private func propPicker(_ prop: GPhotoBackend.Prop) -> some View {
        HStack(spacing: 4) {
            Text(label(for: prop.key)).font(.caption).foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { prop.value },
                set: { backend.set(prop.key, index: $0) }
            )) {
                ForEach(Array(prop.options.enumerated()), id: \.offset) { index, option in
                    Text(option).tag(index)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: prop.key == "mode" ? 150 : 100)
            .disabled(!prop.writable)
            .help(prop.writable ? "Values come from the camera itself."
                                : "The camera's mode dial decides this setting.")
        }
    }

    private func label(for key: String) -> String {
        switch key {
        case "mode": return "Mode"
        case "iso": return "ISO"
        case "shutter": return "Shutter"
        case "aperture": return "Aperture"
        case "ev": return "EV"
        case "wb": return "WB"
        default: return key
        }
    }

    // MARK: - Log

    private var logView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Session log").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(diagnostics.joined(separator: "\n"),
                                                   forType: .string)
                }
                .controlSize(.mini)
                .help("Copies the full session log — paste it to Claude when something misbehaves.")
            }
            ForEach(Array(logLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(height: 130, alignment: .topLeading)
    }
}
