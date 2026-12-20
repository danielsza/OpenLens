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
        .frame(minWidth: 560, minHeight: 380)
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

                Toggle("Import new shots automatically", isOn: $tether.autoImport)
                    .toggleStyle(.checkbox)

                HStack(spacing: 10) {
                    Button("Download All From Camera (\(tether.cameraFileCount))") {
                        tether.downloadAll()
                    }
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

    private var statusLog: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(tether.statusLines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(height: 110, alignment: .topLeading)
    }
}
