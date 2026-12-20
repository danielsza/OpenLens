import SwiftUI
import AppKit
import ImageCaptureCore
import OpenLensKit

/// Aperture's Tethered Shooting: connect a camera over USB, fire the shutter
/// from OpenLens, and every new shot imports straight into the current project
/// (shots taken with the camera's own shutter import too).
struct TetherView: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var tether: CameraTetherController
    @Binding var isPresented: Bool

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

            if tether.openCamera == nil {
                cameraPicker
            } else {
                sessionPanel
            }

            Divider()
            statusLog
        }
        .frame(minWidth: 620, minHeight: 420)
        .onAppear {
            let store = self.store
            // The controller always invokes this on the main queue.
            tether.onDownloadedFile = { url in
                MainActor.assumeIsolated { store.importTetheredFile(url) }
            }
            tether.startBrowsing()
        }
        .onDisappear { tether.stopAll() }
    }

    private var destinationLabel: String {
        let id = store.selectedProjectID ?? store.projects.first?.id
        let name = store.projects.first(where: { $0.id == id })?.name ?? "—"
        return "→ \(name)"
    }

    private var cameraPicker: some View {
        VStack(spacing: 12) {
            if tether.cameras.isEmpty {
                Image(systemName: "camera")
                    .font(.system(size: 40)).foregroundStyle(.secondary)
                Text("Connect a camera via USB").font(.headline)
                Text("Set the camera to PTP / \"PC connection\" mode if it has the option, "
                     + "and quit Photos, Image Capture and EOS Utility — only one app can "
                     + "hold the camera at a time.")
                    .font(.caption).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            } else {
                Text("Choose a camera").font(.headline)
                ForEach(Array(tether.cameras.enumerated()), id: \.offset) { _, camera in
                    Button {
                        tether.open(camera)
                    } label: {
                        Label(camera.name ?? "Camera", systemImage: "camera")
                            .frame(minWidth: 220)
                    }
                    .controlSize(.large)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private var sessionPanel: some View {
        VStack(spacing: 14) {
            Text(tether.openCamera?.name ?? "Camera")
                .font(.title3.weight(.semibold))

            if !tether.sessionReady {
                ProgressView().controlSize(.small)
                Text("Opening session…").font(.caption).foregroundStyle(.secondary)
            } else {
                if tether.liveViewOn {
                    liveViewPanel
                }

                Button {
                    tether.takePicture()
                } label: {
                    Label("Capture", systemImage: "circle.inset.filled")
                        .font(.title3)
                        .frame(minWidth: 180, minHeight: 36)
                }
                .keyboardShortcut("t", modifiers: [.command])
                .buttonStyle(.borderedProminent)
                .help("Fire the shutter (⌘T). If nothing happens, the lens may be "
                      + "hunting for focus — switch to manual focus.")

                if tether.eosActive {
                    eosControls
                }

                Toggle("Import new shots automatically", isOn: $tether.autoImport)
                    .toggleStyle(.checkbox)

                HStack(spacing: 10) {
                    Button("Download All From Camera (\(tether.cameraFileCount))") {
                        tether.downloadAll()
                    }
                    .disabled(tether.eosActive)
                    .help(tether.eosActive
                          ? "Unavailable during Canon remote control — new shots import "
                            + "automatically; use a card reader for existing card contents."
                          : "Imports every file currently on the camera.")
                    if tether.downloadsPending > 0 {
                        ProgressView().controlSize(.small)
                        Text("\(tether.downloadsPending) downloading…")
                            .font(.caption).foregroundStyle(.secondary)
                    } else if tether.shotsImported > 0 {
                        Text("\(tether.shotsImported) imported")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(20)
    }

    private var liveViewPanel: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.85))
            if let frame = tether.liveViewImage {
                Image(nsImage: frame)
                    .resizable().scaledToFit()
                    .clipShape(RoundedRectangle(cornerRadius: 6))
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: 560)
        .frame(height: 320)
    }

    /// ISO / aperture / shutter pickers + Live View — Canon remote only.
    private var eosControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 14) {
                eosPicker("ISO", prop: .iso, label: EOSLabel.iso)
                eosPicker("Aperture", prop: .aperture, label: EOSLabel.aperture)
                eosPicker("Shutter", prop: .shutter, label: EOSLabel.shutter)
            }
            Toggle("Live View", isOn: Binding(
                get: { tether.liveViewOn },
                set: { _ in tether.toggleLiveView() }
            ))
            .toggleStyle(.switch)
            .help("Streams the camera's EVF to this panel (DSLR mirror flips up). "
                  + "Not available on bodies without live view.")
        }
        .padding(.top, 2)
    }

    private func eosPicker(_ title: String, prop: EOSPTPRemote.Prop,
                           label: @escaping (UInt32) -> String) -> some View {
        let codes = tether.eosChoices[prop.rawValue] ?? []
        let cur = tether.eosCurrent[prop.rawValue]
        var items = codes
        if let cur, !items.contains(cur) { items.insert(cur, at: 0) }
        return HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Picker("", selection: Binding(
                get: { cur ?? items.first ?? 0 },
                set: { tether.setEOSProp(prop, to: $0) }
            )) {
                ForEach(items, id: \.self) { code in
                    Text(label(code)).tag(code)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .frame(width: 96)
            .disabled(items.isEmpty)
            .help(items.isEmpty
                  ? "Waiting for the camera to report its values — if this stays empty, "
                    + "the mode dial may not allow changing it (e.g. full Auto)."
                  : "Values come from the camera itself.")
        }
    }

    private var statusLog: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text("Session log").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button("Copy Diagnostics") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(tether.diagnosticsText, forType: .string)
                }
                .controlSize(.mini)
                .help("Copies the full session log — paste it to Claude when something misbehaves.")
            }
            ForEach(Array(tether.statusLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(height: 130, alignment: .topLeading)
    }
}
