import SwiftUI
import AppKit
import OpenLensKit

/// Aperture's "Faces", powered by Apple's Vision framework: scanned faces are
/// clustered into people; name a person and they become searchable everywhere.
struct PeopleView: View {
    @ObservedObject var store: LibraryStore
    @Binding var isPresented: Bool

    @State private var people: [RecognizedPerson] = []
    @State private var samples: [Int: NSImage] = [:]
    /// Cached — reading it live from SQLite on every render stuttered during scans.
    @State private var scannedCount = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("People").font(.headline)
                Text(peopleSummary)
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Menu("Scan Faces") {
                    Button("Scan Current View (\(store.visiblePhotos.count))") {
                        store.indexFaces(entireLibrary: false)
                    }
                    Button("Scan Entire Library (\(store.photos.count))") {
                        store.indexFaces(entireLibrary: true)
                    }
                    Divider()
                    Button("Rebuild Groups") { store.rebuildPeople() }
                        .help("Regroups every scanned face from scratch. Use after merging or if groups look wrong.")
                }
                .fixedSize()
                Button("Done") { isPresented = false }.keyboardShortcut(.cancelAction)
            }
            .padding(10)
            Divider()

            if people.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "person.crop.square.badge.magnifyingglass")
                        .font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("No faces indexed yet.").font(.headline)
                    Text("Use “Scan Faces” to detect and group people with Apple's Vision framework. Scanning runs in the background and can be stopped anytime.")
                        .font(.caption).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 400)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 14)],
                              spacing: 14) {
                        ForEach(people) { person in
                            personCard(person)
                        }
                    }
                    .padding(14)
                }
            }
        }
        .frame(minWidth: 820, minHeight: 540)
        .onAppear {
            reload()
            // Groups built by an older threshold/algorithm? Rebuild quietly.
            store.reclusterPeopleIfNeeded()
        }
        .onChange(of: store.peopleRevision) { _, _ in reload() }
    }

    private var peopleSummary: String {
        let named = people.filter { $0.name != nil }.count
        return "\(people.count) group(s), \(named) named · \(scannedCount) photo(s) scanned"
    }

    @ViewBuilder
    private func personCard(_ person: RecognizedPerson) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.15))
                if let image = samples[person.id] {
                    Image(nsImage: image)
                        .resizable().scaledToFill()
                        .frame(width: 120, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: "person.crop.square")
                        .font(.system(size: 36)).foregroundStyle(.secondary)
                }
            }
            .frame(width: 120, height: 120)

            Text(person.name ?? "Unnamed")
                .font(.callout.weight(person.name == nil ? .regular : .semibold))
                .foregroundStyle(person.name == nil ? .secondary : .primary)
            Text("\(person.faceCount) face(s)").font(.caption2).foregroundStyle(.secondary)

            HStack(spacing: 6) {
                Button("Name…") { rename(person) }.controlSize(.small)
                Button("Show Photos") {
                    store.filterToPerson(person)
                    isPresented = false
                }
                .controlSize(.small)
                if people.count > 1 {
                    Menu {
                        Menu("Merge Into") {
                            ForEach(people.filter { $0.id != person.id }) { other in
                                Button(mergeLabel(other)) {
                                    store.mergePersons(person.id, into: other.id)
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .controlSize(.small)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help("Merge this group into another person")
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
        .task(id: "\(person.id)-\(store.peopleRevision)") { await loadSample(person) }
    }

    private func rename(_ person: RecognizedPerson) {
        let alert = NSAlert()
        alert.messageText = "Name this person"
        alert.informativeText = "The name becomes searchable across all albums."
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.stringValue = person.name ?? ""
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            store.renamePerson(person.id,
                               to: field.stringValue.trimmingCharacters(in: .whitespaces))
        }
    }

    private func mergeLabel(_ person: RecognizedPerson) -> String {
        person.name ?? "Unnamed (\(person.faceCount) face\(person.faceCount == 1 ? "" : "s"))"
    }

    private func reload() {
        let faceStore = store.faceRecognitionStore()
        people = faceStore?.persons(minFaces: 1) ?? []
        scannedCount = faceStore?.indexedCount ?? 0
        // Person ids are reissued by recluster/merge; drop stale crops.
        samples = [:]
    }

    /// Loads a cropped face thumbnail for the person's card.
    private func loadSample(_ person: RecognizedPerson) async {
        guard samples[person.id] == nil,
              let lib = store.library,
              let face = store.faceRecognitionStore()?.faces(ofPerson: person.id, limit: 1).first,
              let photo = store.photos.first(where: { $0.id == face.versionUuid })
        else { return }
        let url = lib.displayImageURL(for: photo)
        let rect = face
        let cg = await Task.detached(priority: .utility) { () -> CGImage? in
            guard let full = ImageLoader.cgImage(at: url, maxPixelSize: 1024) else { return nil }
            // Stored rects are Vision-normalized (bottom-left origin).
            let margin = 0.3
            let px = (rect.x - rect.width * margin) * Double(full.width)
            let py = (1 - rect.y - rect.height * (1 + margin)) * Double(full.height)
            let pw = rect.width * (1 + 2 * margin) * Double(full.width)
            let ph = rect.height * (1 + 2 * margin) * Double(full.height)
            let crop = CGRect(x: max(0, px), y: max(0, py), width: pw, height: ph)
                .intersection(CGRect(x: 0, y: 0, width: full.width, height: full.height))
            return crop.isEmpty ? full : full.cropping(to: crop)
        }.value
        if let cg {
            samples[person.id] = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }
}
