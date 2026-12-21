import Foundation
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import OpenLensKit

/// Observable wrapper around an open Aperture library, driving the UI.
@MainActor
final class LibraryStore: ObservableObject {
    @Published var library: ApertureLibrary?
    @Published var projects: [Project] = []
    @Published var projectTree: [FolderNode] = []
    @Published var userAlbums: [Album] = []
    @Published var photos: [Photo] = []
    @Published var selectedProjectID: String?
    @Published var selectedAlbumID: String?
    @Published var selectedSource: LibrarySource?
    @Published var selectedPhotoID: String?          // primary/anchor selection
    @Published var selectedPhotoIDs: Set<String> = [] // full multi-selection
    @Published var errorMessage: String?

    /// Precomputed album membership (album uuid -> photos).
    private var albumPhotos: [String: [Photo]] = [:]
    /// Photos currently in the trash.
    private(set) var trashed: [Photo] = []

    /// Aperture-style smart sources in the Library tab.
    enum LibrarySource: String, CaseIterable, Identifiable {
        case allPhotos = "Photos"
        case flagged = "Flagged"
        case rejected = "Rejected"
        case trash = "Trash"
        var id: String { rawValue }
        var systemImage: String {
            switch self {
            case .allPhotos: return "photo.on.rectangle"
            case .flagged: return "flag"
            case .rejected: return "xmark.circle"
            case .trash: return "trash"
            }
        }
    }

    /// When true, rating edits are written back to the library on disk.
    /// Default off — browsing is non-destructive until the user opts in.
    @Published var writesEnabled = false

    /// Current browser layout and thumbnail size (Aperture-style).
    @Published var viewMode: ViewMode = .split
    @Published var thumbnailSize: Double = 150

    /// The filmstrip follows the size slider too, remapped so the slider's
    /// FULL travel (90…320) spans the strip's sane sizes (64…170). The old
    /// clamp(0.7×) left ~25% of the travel dead at each extreme — dragging
    /// did nothing until the value crossed back into the clamp window.
    var filmstripThumbSize: CGFloat {
        let t = min(max((thumbnailSize - 90) / (320 - 90), 0), 1)
        return CGFloat(64 + t * (170 - 64))
    }

    /// When the user clicks the big viewer image it becomes "focused": the
    /// size slider then zooms the image instead of resizing thumbnails.
    @Published var viewerFocused = false
    /// Viewer zoom: 1 = fit, up to 8×.
    @Published var viewerZoom = 1.0

    // MARK: - Brush (local adjustments)

    /// Brush mode: dragging on the viewer paints a mask for a local layer.
    @Published var brushMode = false
    /// Brush radius in MASTER pixels.
    @Published var brushRadius: Double = 80
    @Published var brushSoftness: Double = 0.5
    @Published var brushErase = false
    /// The local layer's effect (geometry fields ignored for layers).
    @Published var brushParams: OLAdjustments = {
        var p = OLAdjustments(); p.exposure = 0.5; return p
    }()
    /// Layers being edited in this brush session (nil = none; falls back to
    /// the saved layers in the catalog).
    @Published var liveLayers: [OLLocalAdjustment]?

    /// Crop mode: drag a rectangle on the viewer to crop (C).
    @Published var cropMode = false

    func toggleCropMode() {
        cropMode.toggle()
        if cropMode {
            brushMode = false
            if viewMode == .grid { viewMode = .split }
        }
    }

    func toggleBrushMode() {
        brushMode.toggle()
        if brushMode {
            cropMode = false
            // Painting happens on the big viewer — make sure it's visible.
            if viewMode == .grid { viewMode = .split }
            if liveLayers == nil, let photo = selectedPhoto, let lib = library {
                liveLayers = lib.olLocalAdjustments(for: photo)
                if let params = liveLayers?.first?.params { brushParams = params }
            }
        }
    }

    func toggleAdjustmentsHUD() {
        showAdjustmentsHUD.toggle()
        if showAdjustmentsHUD, viewMode == .grid { viewMode = .split }
    }

    /// Appends a finished stroke to the working layer and re-renders.
    func addBrushStroke(_ stroke: OLBrushStroke) {
        var layers = liveLayers ?? []
        if layers.isEmpty {
            layers = [OLLocalAdjustment(name: "Brush", params: brushParams)]
        }
        layers[0].params = brushParams
        layers[0].mask.strokes.append(stroke)
        liveLayers = layers
        adjustmentsRevision += 1
    }

    /// Re-renders after the layer effect sliders change.
    func brushParamsChanged() {
        if var layers = liveLayers, !layers.isEmpty {
            layers[0].params = brushParams
            liveLayers = layers
        }
        adjustmentsRevision += 1
    }

    func clearBrushLayers() {
        liveLayers = []
        adjustmentsRevision += 1
    }

    func saveBrushLayers() {
        guard let photo = selectedPhoto, let layers = liveLayers,
              let w = makeWriter() else { return }
        do {
            try w.setOLLocalAdjustments(layers.filter { !$0.mask.isEmpty }, forVersion: photo.version.id)
            reload()
            selectedPhotoID = photo.id
            selectedPhotoIDs = [photo.id]
            adjustmentsRevision += 1
        } catch { errorMessage = "Couldn't save brush layers: \(error)" }
    }

    @Published var filter = PhotoFilter()
    @Published var sort: PhotoSort = .date
    @Published var sortAscending = true
    /// Filter-bar search: matches photo name, keywords, OR Aperture face names.
    @Published var searchText = ""
    /// Preloaded keyword assignments (version modelId -> names) for fast search.
    private var keywordMap: [Int: [String]] = [:]
    /// Preloaded Aperture face names (master uuid -> person names).
    private var faceNameMap: [String: [String]] = [:]

    /// Geographic bounds filter set from the Places map ("search by location").
    struct GeoRegionFilter: Equatable {
        var minLat: Double, maxLat: Double, minLon: Double, maxLon: Double
        func contains(_ lat: Double, _ lon: Double) -> Bool {
            lat >= minLat && lat <= maxLat && lon >= minLon && lon <= maxLon
        }
    }
    @Published var geoFilter: GeoRegionFilter?

    /// Aperture person names on a photo (for Info display and search),
    /// merged with names from OpenLens's own face recognition.
    func faceNames(for photo: Photo) -> [String] {
        var names = faceNameMap[photo.master.id] ?? []
        for n in olFaceNamesByMaster[photo.master.id] ?? [] where !names.contains(n) {
            names.append(n)
        }
        return names
    }

    // MARK: - People (OpenLens face recognition, Vision-based)

    /// Bumped whenever the face index changes so People UI refreshes.
    @Published var peopleRevision = 0
    /// Names from OUR recognizer (master uuid → names), merged into search.
    private var olFaceNamesByMaster: [String: [String]] = [:]

    struct PersonFilter: Equatable {
        var personId: Int
        var displayName: String
        var versionIds: Set<String>
    }
    /// Browser filter: only photos containing this recognized person.
    @Published var personFilter: PersonFilter?

    private var faceStoreCache: FaceRecognitionStore?

    func faceRecognitionStore() -> FaceRecognitionStore? {
        if let faceStoreCache { return faceStoreCache }
        guard let lib = library else { return nil }
        faceStoreCache = try? FaceRecognitionStore(libraryURL: lib.url)
        return faceStoreCache
    }

    func refreshOLFaceNames() {
        olFaceNamesByMaster = faceRecognitionStore()?.namesByMaster() ?? [:]
    }

    /// Scans photos for faces with Vision, building the person index.
    /// Incremental: already-indexed versions are skipped. Cancellable.
    /// EVERYTHING beyond snapshotting the photo list runs off the main
    /// thread — the skip-filter alone beachballed when done per-photo on main.
    func indexFaces(entireLibrary: Bool) {
        guard let lib = library else { return }
        let candidates = (entireLibrary ? photos : visiblePhotos)
            .filter { !$0.master.isVideo }
        guard !candidates.isEmpty else { return }
        importProgress = "Preparing face scan…"
        progressFraction = nil
        let libURL = lib.url
        progressTask = Task.detached(priority: .utility) {
            guard let indexStore = try? FaceRecognitionStore(libraryURL: libURL) else {
                await MainActor.run {
                    self.importProgress = nil; self.progressFraction = nil; self.progressTask = nil
                    self.errorMessage = "Couldn't open the face index."
                }
                return
            }
            // Older algorithm's groups? Rebuild them from stored embeddings
            // first so new faces cluster against clean people.
            if indexStore.needsRecluster() {
                await MainActor.run { self.importProgress = "Regrouping known faces…" }
                _ = try? indexStore.recluster()
            }
            // Bulk skip-filter: one query, in-memory set.
            let indexed = indexStore.indexedVersionSet()
            let pending = candidates.filter { !indexed.contains($0.version.id) }
            let total = pending.count
            guard total > 0 else {
                await MainActor.run {
                    self.importProgress = nil; self.progressFraction = nil; self.progressTask = nil
                    self.errorMessage = "All \(candidates.count) photo(s) here are already scanned."
                }
                return
            }
            await MainActor.run {
                self.progressFraction = 0
                self.importProgress = "Scanning faces 1 of \(total)…"
            }
            var done = 0
            var facesFound = 0
            for photo in pending {
                if Task.isCancelled { break }
                autoreleasepool {
                    let url = lib.displayImageURL(for: photo)
                    if let cg = ImageLoader.cgImage(at: url, maxPixelSize: 1024) {
                        let scanned = FaceScanner.scan(cg)
                        for (index, face) in scanned.enumerated() {
                            _ = try? indexStore.addFace(
                                versionUuid: photo.version.id,
                                masterUuid: photo.master.id,
                                faceIndex: index,
                                rect: (Double(face.rect.origin.x), Double(face.rect.origin.y),
                                       Double(face.rect.width), Double(face.rect.height)),
                                embedding: face.embedding)
                            facesFound += 1
                        }
                    }
                    try? indexStore.markIndexed(photo.version.id)
                }
                done += 1
                let d = done, f = facesFound
                await MainActor.run {
                    self.progressFraction = Double(d) / Double(total)
                    if d < total {
                        self.importProgress = "Scanning faces \(d + 1) of \(total) — \(f) found…"
                    }
                }
            }
            await MainActor.run {
                self.importProgress = nil
                self.progressFraction = nil
                self.progressTask = nil
                self.peopleRevision += 1
                self.refreshOLFaceNames()
            }
        }
    }

    func renamePerson(_ id: Int, to name: String) {
        try? faceRecognitionStore()?.setName(name.isEmpty ? nil : name, forPerson: id)
        peopleRevision += 1
        refreshOLFaceNames()
    }

    /// User says two groups are the same person.
    func mergePersons(_ source: Int, into target: Int) {
        try? faceRecognitionStore()?.mergePersons(source, into: target)
        peopleRevision += 1
        refreshOLFaceNames()
    }

    /// Rebuilds all person groups from stored embeddings (current threshold
    /// + cannot-link). Runs in the background with HUD progress.
    func rebuildPeople() {
        guard let lib = library, progressTask == nil else { return }
        importProgress = "Regrouping faces…"
        progressFraction = nil
        let libURL = lib.url
        progressTask = Task.detached(priority: .utility) {
            let store = try? FaceRecognitionStore(libraryURL: libURL)
            _ = try? store?.recluster { done, total in
                Task { @MainActor in
                    guard total > 0 else { return }
                    self.progressFraction = Double(done) / Double(total)
                    self.importProgress = "Regrouping faces \(done) of \(total)…"
                }
            }
            await MainActor.run {
                self.importProgress = nil
                self.progressFraction = nil
                self.progressTask = nil
                self.faceStoreCache = nil
                self.peopleRevision += 1
                self.refreshOLFaceNames()
            }
        }
    }

    /// Imports one tethered shot (temp download) into the current project,
    /// removing the temp copy once it's in the library's Masters. The
    /// post-import reload is COALESCED: a burst of shots (or Download All)
    /// must not trigger a full catalog reload per file.
    func importTetheredFile(_ url: URL) {
        guard let lib = library else { return }
        guard let projectUuid = selectedProjectID ?? projects.first?.id else {
            errorMessage = "Create or select a project first."
            return
        }
        // Off main (SMB libraries hang otherwise) and CHAINED so files land in
        // shooting order without two writers interleaving on the database.
        let libURL = lib.url
        let previous = tetherImportChain
        tetherImportChain = Task.detached(priority: .userInitiated) {
            await previous?.value
            let writer = ApertureLibraryWriter(libraryURL: libURL, allowWrites: true)
            do {
                _ = try writer.importImage(at: url, intoProject: projectUuid, referenced: false)
                try? FileManager.default.removeItem(at: url)
                await MainActor.run { self.scheduleTetherReload(projectUuid) }
            } catch {
                await MainActor.run { self.errorMessage = "Tethered import failed: \(error)" }
            }
        }
    }

    private var tetherImportChain: Task<Void, Never>?
    private var tetherReloadWork: DispatchWorkItem?

    private func scheduleTetherReload(_ projectUuid: String) {
        tetherReloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.reload()
            self.selectProject(projectUuid)
        }
        tetherReloadWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    /// Quietly upgrades stale groupings when the People view opens.
    func reclusterPeopleIfNeeded() {
        guard progressTask == nil,
              let store = faceRecognitionStore(), store.needsRecluster() else { return }
        rebuildPeople()
    }

    func filterToPerson(_ person: RecognizedPerson) {
        guard let faceStore = faceRecognitionStore() else { return }
        personFilter = PersonFilter(
            personId: person.id,
            displayName: person.name ?? "Unnamed person",
            versionIds: faceStore.versionUuids(ofPerson: person.id))
    }

    /// OpenLens-native smart album: a named saved filter.
    struct SmartAlbum: Identifiable, Codable, Hashable {
        var id = UUID().uuidString
        var name: String
        var filter: PhotoFilter
    }
    @Published var savedSmartAlbums: [SmartAlbum] = [] { didSet { persistSmartAlbums() } }
    @Published var selectedSmartAlbumID: String?

    private let smartAlbumsKey = "OpenLens.smartAlbums"

    func loadSmartAlbums() {
        if let data = UserDefaults.standard.data(forKey: smartAlbumsKey),
           let decoded = try? JSONDecoder().decode([SmartAlbum].self, from: data) {
            savedSmartAlbums = decoded
        }
    }
    private func persistSmartAlbums() {
        if let data = try? JSONEncoder().encode(savedSmartAlbums) {
            UserDefaults.standard.set(data, forKey: smartAlbumsKey)
        }
    }
    func addSmartAlbum(named name: String) {
        savedSmartAlbums.append(SmartAlbum(name: name, filter: filter))
    }
    func deleteSmartAlbum(_ id: String) {
        savedSmartAlbums.removeAll { $0.id == id }
        if selectedSmartAlbumID == id { selectedSmartAlbumID = nil }
    }
    func applySmartAlbum(_ id: String) {
        guard let sa = savedSmartAlbums.first(where: { $0.id == id }) else { return }
        selectedProjectID = nil
        selectedAlbumID = nil
        selectedSource = nil
        selectedSmartAlbumID = id
        filter = sa.filter
        clearSelection()
    }

    var visiblePhotos: [Photo] {
        let base: [Photo]
        if let source = selectedSource {
            switch source {
            case .allPhotos: base = photos
            case .flagged: base = photos.filter { $0.version.isFlagged }
            case .rejected: base = photos.filter { $0.version.rating < 0 }
            case .trash: base = trashed
            }
        } else if let aid = selectedAlbumID {
            base = albumPhotos[aid] ?? []
        } else if let pid = selectedProjectID {
            base = photos.filter { $0.version.projectUuid == pid }
        } else {
            base = photos
        }
        var result = filter.apply(to: base)
        if let person = personFilter {
            result = result.filter { person.versionIds.contains($0.id) }
        }
        if let geo = geoFilter {
            result = result.filter { photo in
                guard let lat = photo.version.latitude,
                      let lon = photo.version.longitude else { return false }
                return geo.contains(lat, lon)
            }
        }
        let q = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty {
            result = result.filter { photo in
                photo.version.name.lowercased().contains(q)
                    || (keywordMap[photo.version.modelId] ?? [])
                        .contains { $0.lowercased().contains(q) }
                    || (faceNameMap[photo.master.id] ?? [])
                        .contains { $0.lowercased().contains(q) }
            }
        }
        return result.sorted(by: sort, ascending: sortAscending)
    }

    func selectProject(_ id: String?) {
        selectedSource = nil
        selectedAlbumID = nil
        selectedSmartAlbumID = nil
        selectedProjectID = id
        clearSelection()
    }

    func selectAlbum(_ id: String?) {
        selectedSource = nil
        selectedProjectID = nil
        selectedSmartAlbumID = nil
        selectedAlbumID = id
        clearSelection()
    }

    func selectSource(_ source: LibrarySource?) {
        selectedProjectID = nil
        selectedAlbumID = nil
        selectedSmartAlbumID = nil
        selectedSource = source
        clearSelection()
    }

    private func clearSelection() {
        selectedPhotoID = nil
        selectedPhotoIDs = []
        liveAdjustments = nil
    }

    private func clearSmartAlbumSelection() { selectedSmartAlbumID = nil }

    // MARK: - Multi-selection

    /// True if a photo should appear selected (in the multi-set, or the lone
    /// primary when the set is empty).
    func isSelected(_ id: String) -> Bool {
        selectedPhotoIDs.contains(id) || (selectedPhotoIDs.isEmpty && id == selectedPhotoID)
    }

    /// Selects every photo in the current view (⌘A).
    func selectAllVisible() {
        let photos = visiblePhotos
        guard !photos.isEmpty else { return }
        selectedPhotoIDs = Set(photos.map(\.id))
        if selectedPhotoID == nil || !selectedPhotoIDs.contains(selectedPhotoID!) {
            selectedPhotoID = photos.first?.id
        }
        syncEditParams()
    }

    /// Clears the selection (⇧⌘A).
    func deselectAll() {
        selectedPhotoIDs = []
        selectedPhotoID = nil
        liveAdjustments = nil
        liveLayers = nil
        brushMode = false
        cropMode = false
        syncEditParams()
    }

    /// Handles a thumbnail click with optional Command (toggle) / Shift (range).
    func handleTap(_ photo: Photo, command: Bool, shift: Bool) {
        viewerFocused = false          // thumbnail interaction: slider sizes thumbs
        let changed = photo.id != selectedPhotoID
        if changed { liveAdjustments = nil; viewerZoom = 1; liveLayers = nil; brushMode = false }
        defer { if changed { syncEditParams() } }
        if command {
            if selectedPhotoIDs.contains(photo.id) { selectedPhotoIDs.remove(photo.id) }
            else { selectedPhotoIDs.insert(photo.id) }
            selectedPhotoID = photo.id
        } else if shift, let anchor = selectedPhotoID,
                  let ai = visiblePhotos.firstIndex(where: { $0.id == anchor }),
                  let ti = visiblePhotos.firstIndex(where: { $0.id == photo.id }) {
            let range = ai <= ti ? ai...ti : ti...ai
            selectedPhotoIDs = Set(visiblePhotos[range].map { $0.id })
            selectedPhotoID = photo.id
        } else {
            selectedPhotoID = photo.id
            selectedPhotoIDs = [photo.id]
        }
    }

    /// Arrow-key navigation: moves the primary selection to the neighbouring
    /// photo in the visible order (⇧ extends the range, Aperture-style).
    /// Routed through handleTap so edit state/zoom reset exactly like a click.
    func selectAdjacent(forward: Bool, extend: Bool) {
        let list = visiblePhotos
        guard !list.isEmpty else { return }
        guard let currentID = selectedPhotoID,
              let idx = list.firstIndex(where: { $0.id == currentID }) else {
            handleTap(forward ? list[0] : list[list.count - 1], command: false, shift: false)
            return
        }
        let target = forward ? idx + 1 : idx - 1
        guard list.indices.contains(target) else { return }
        handleTap(list[target], command: false, shift: extend)
    }

    private var keyMonitor: Any?

    /// ←/→ move the selection in every layout; ↑/↓ too in split/viewer (the
    /// strip is horizontal; in grid they still scroll). ⇧ extends the range.
    /// A local event monitor rather than menu key-equivalents so text fields,
    /// sheets, popovers and other windows keep their own arrow handling.
    func installKeyMonitorIfNeeded() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, self.library != nil,
                      let window = event.window, window.isKeyWindow,
                      !window.isSheet, window.attachedSheet == nil,
                      window.level == .normal,
                      !(window.firstResponder is NSTextView) else { return event }
                guard event.modifierFlags
                    .intersection([.command, .option, .control]).isEmpty else { return event }
                let extend = event.modifierFlags.contains(.shift)
                switch event.keyCode {
                case 123:   // ←
                    self.selectAdjacent(forward: false, extend: extend); return nil
                case 124:   // →
                    self.selectAdjacent(forward: true, extend: extend); return nil
                case 126 where self.viewMode != .grid:   // ↑
                    self.selectAdjacent(forward: false, extend: extend); return nil
                case 125 where self.viewMode != .grid:   // ↓
                    self.selectAdjacent(forward: true, extend: extend); return nil
                default:
                    return event
                }
            }
        }
    }

    /// The photos a batch action should affect (the multi-set, else the primary).
    private func selectionPhotos() -> [Photo] {
        let ids = selectedPhotoIDs.isEmpty
            ? Set([selectedPhotoID].compactMap { $0 })
            : selectedPhotoIDs
        return photos.filter { ids.contains($0.id) }
    }

    func setRatingForSelection(_ rating: Int) {
        selectionPhotos().forEach { setRating(rating, for: $0) }
    }
    func setFlagForSelection(_ flagged: Bool) {
        selectionPhotos().forEach { if $0.version.isFlagged != flagged { toggleFlag(for: $0) } }
    }
    func setColorLabelForSelection(_ label: Int) {
        selectionPhotos().forEach { setColorLabel(label, for: $0) }
    }
    // MARK: - Live adjustments (OpenLens-native)

    /// Unsaved slider values being previewed in the viewer (nil = none).
    @Published var liveAdjustments: OLAdjustments?
    /// Bumped on every live change so the viewer re-renders.
    @Published var adjustmentsRevision = 0
    /// The floating Adjustments HUD over the viewer (Aperture-style).
    @Published var showAdjustmentsHUD = false
    /// Full-screen editing mode: hides the left panel and chrome (F key).
    @Published var fullScreenMode = false
    /// Non-nil while a long import runs; shown as a progress HUD.
    @Published var importProgress: String?
    /// 0…1 for determinate work (exports); nil = indeterminate spinner.
    @Published var progressFraction: Double?
    /// The cancellable background job behind the progress HUD, if any.
    @Published var progressTask: Task<Void, Never>?

    func cancelProgressTask() {
        progressTask?.cancel()
    }

    /// The values currently being edited (shared by the inspector tab and the
    /// HUD so they stay in sync) and their last-saved baseline.
    @Published var editParams = OLAdjustments()
    @Published var savedEditParams = OLAdjustments()
    var adjustmentsDirty: Bool { editParams != savedEditParams }

    /// Reloads edit params from the selected photo's saved adjustments.
    func syncEditParams() {
        if let photo = selectedPhoto, let lib = library {
            savedEditParams = lib.olAdjustments(for: photo) ?? OLAdjustments()
        } else {
            savedEditParams = OLAdjustments()
        }
        editParams = savedEditParams
    }

    func previewAdjustments(_ params: OLAdjustments) {
        liveAdjustments = params
        adjustmentsRevision += 1
    }

    func saveAdjustments(_ params: OLAdjustments, for photo: Photo) {
        guard let w = makeWriter() else { return }
        do {
            try w.setOLAdjustments(params, forVersion: photo.version.id)
            liveAdjustments = nil
            reload()
            selectedPhotoID = photo.id
            selectedPhotoIDs = [photo.id]
            savedEditParams = params
            editParams = params
        } catch { errorMessage = "Couldn't save adjustments: \(error)" }
    }

    func discardLiveAdjustments() {
        liveAdjustments = nil
        adjustmentsRevision += 1
    }

    /// Auto-stacks the visible photos by capture-time proximity.
    func autoStack(gapSeconds: TimeInterval = 8) {
        guard let w = makeWriter() else { return }
        let groups = visiblePhotos.autoStackGroups(gapSeconds: gapSeconds).filter { $0.count > 1 }
        guard !groups.isEmpty else { errorMessage = "No photos close enough in time to stack."; return }
        do {
            for g in groups { try w.createStack(versionUuids: g.map { $0.id }, pick: g.first?.id) }
            reload()
        } catch { errorMessage = "Couldn't auto-stack: \(error)" }
    }

    func rotateSelection(clockwise: Bool) {
        guard let w = makeWriter() else { return }
        do {
            for p in selectionPhotos() {
                try w.rotate(p.version.id, clockwise: clockwise, currentRotation: p.version.rotation)
            }
            reload()
        } catch { errorMessage = "Couldn't rotate: \(error)" }
    }

    var selectedPhoto: Photo? {
        guard let id = selectedPhotoID else { return nil }
        // Search live photos AND the trash, so selecting in the Trash view
        // still drives the viewer/inspector/control bar.
        return photos.first { $0.id == id } ?? trashed.first { $0.id == id }
    }

    private let lastLibraryKey = "OpenLens.lastLibraryPath"

    /// The most recently opened library path, if any.
    var lastLibraryURL: URL? {
        UserDefaults.standard.string(forKey: lastLibraryKey).map { URL(fileURLWithPath: $0) }
    }

    /// Opens the last-used library if it still exists. Returns false if there is
    /// none or it's missing (caller should then show the open dialog).
    @discardableResult
    func openLastIfAvailable() -> Bool {
        guard let url = lastLibraryURL,
              FileManager.default.fileExists(atPath: url.path) else { return false }
        openAsync(url: url)
        return true
    }

    /// Closes the current library without quitting the app (returns to the
    /// "no library open" state so the user can open or switch).
    /// Reloads the current library from disk (after a structural change).
    /// Runs off the main thread — on a 68k-photo catalog a synchronous reload
    /// beachballed for seconds after every save.
    func reload() {
        ImageCache.shared.removeAll()   // never show pre-edit cached renders
        if let url = library?.url { openAsync(url: url) }
    }

    private func makeWriter() -> ApertureLibraryWriter? {
        guard let lib = library else { return nil }
        return ApertureLibraryWriter(libraryURL: lib.url, allowWrites: true)
    }

    func moveToTrash(_ photo: Photo) {
        guard let w = makeWriter() else { return }
        do { try w.moveToTrash(versionUuid: photo.version.id); reload() }
        catch { errorMessage = "Couldn't move to trash: \(error)" }
    }

    /// Moves the whole current selection to the trash.
    func moveSelectionToTrash() {
        let ids = selectedPhotoIDs.isEmpty ? [selectedPhotoID].compactMap { $0 } : Array(selectedPhotoIDs)
        guard !ids.isEmpty, let w = makeWriter() else { return }
        do { for id in ids { try w.moveToTrash(versionUuid: id) }; reload() }
        catch { errorMessage = "Couldn't move to trash: \(error)" }
    }

    func restoreFromTrash(_ photo: Photo) {
        guard let w = makeWriter() else { return }
        do { try w.restoreFromTrash(versionUuid: photo.version.id); reload() }
        catch { errorMessage = "Couldn't restore: \(error)" }
    }

    func duplicate(_ photo: Photo) {
        guard let w = makeWriter() else { return }
        do {
            let newUuid = try w.duplicateVersion(photo.version.id)
            reload()
            selectedPhotoID = newUuid
            selectedPhotoIDs = [newUuid]
        } catch { errorMessage = "Couldn't duplicate: \(error)" }
    }

    func openInExternalEditor(_ photo: Photo) {
        guard let lib = library else { return }
        NSWorkspace.shared.open(lib.masterFileURL(for: photo.master))
    }

    func showInFinder(_ photo: Photo) {
        guard let lib = library else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lib.masterFileURL(for: photo.master)])
    }

    func renameProject(_ uuid: String, to name: String) {
        guard let w = makeWriter() else { return }
        do { try w.renameProject(uuid, to: name); reload() }
        catch { errorMessage = "Couldn't rename project: \(error)" }
    }

    func renameAlbum(_ uuid: String, to name: String) {
        guard let w = makeWriter() else { return }
        do { try w.renameAlbum(uuid, to: name); reload() }
        catch { errorMessage = "Couldn't rename album: \(error)" }
    }

    func setIPTC(_ photo: Photo, caption: String? = nil, title: String? = nil,
                 byline: String? = nil, copyright: String? = nil) {
        guard let w = makeWriter() else { return }
        do {
            try w.setIPTC(versionUuid: photo.version.id, caption: caption,
                          title: title, byline: byline, copyright: copyright)
        } catch { errorMessage = "Couldn't save metadata: \(error)" }
    }

    @discardableResult
    func addKeyword(_ name: String, to photo: Photo) -> Bool {
        guard let w = makeWriter() else { return false }
        do { try w.addKeyword(name, toVersion: photo.version.id); return true }
        catch { errorMessage = "Couldn't add keyword: \(error)"; return false }
    }

    func removeKeyword(_ name: String, from photo: Photo) {
        guard let w = makeWriter() else { return }
        do { try w.removeKeyword(name, fromVersion: photo.version.id) }
        catch { errorMessage = "Couldn't remove keyword: \(error)" }
    }

    func emptyTrash() {
        guard let w = makeWriter() else { return }
        do { _ = try w.emptyTrash(); reload() }
        catch { errorMessage = "Couldn't empty trash: \(error)" }
    }

    func closeLibrary() {
        library = nil
        projects = []
        projectTree = []
        userAlbums = []
        photos = []
        albumPhotos = [:]
        trashed = []
        selectedProjectID = nil
        selectedAlbumID = nil
        selectedSource = nil
        selectedPhotoID = nil
        errorMessage = nil
    }

    /// Loaded off the main thread; applied on it. All fields are value types.
    private struct LoadedCatalog {
        var projects: [Project] = []
        var projectTree: [FolderNode] = []
        var photos: [Photo] = []
        var userAlbums: [Album] = []
        var albumPhotos: [String: [Photo]] = [:]
        var trashed: [Photo] = []
        var keywordMap: [Int: [String]] = [:]
        var adjustmentsMap: [String: OLAdjustments] = [:]
        var faceNameMap: [String: [String]] = [:]
    }

    /// Preloaded OpenLens adjustments (versionUuid → params) so the browser
    /// never runs a catalog query per thumbnail.
    private var adjustmentsMap: [String: OLAdjustments] = [:]

    /// The saved OpenLens adjustments for a photo, from the preloaded map.
    func savedOLAdjustments(for photo: Photo) -> OLAdjustments? {
        guard photo.version.hasAdjustments else { return nil }
        return adjustmentsMap[photo.version.id]
    }

    private nonisolated static func loadCatalog(
        from lib: ApertureLibrary,
        progress: @escaping @Sendable (String) -> Void = { _ in }
    ) throws -> LoadedCatalog {
        var c = LoadedCatalog()
        progress("projects")
        c.projects = try lib.projects()
        c.projectTree = (try? lib.projectNavigator()) ?? []
        progress("photos")
        c.photos = try lib.photos()
        progress("\(c.photos.count) photos — albums")
        c.userAlbums = (try? lib.userAlbums()) ?? []
        for album in c.userAlbums {
            c.albumPhotos[album.id] = (try? lib.photos(inAlbum: album)) ?? []
        }
        progress("\(c.photos.count) photos — trash")
        c.trashed = (try? lib.trashedPhotos()) ?? []
        progress("\(c.photos.count) photos — keywords")
        c.keywordMap = (try? lib.keywordsByVersion()) ?? [:]
        c.adjustmentsMap = lib.olAdjustmentsByVersion()
        c.faceNameMap = lib.faceNamesByMaster()
        return c
    }

    private func apply(_ lib: ApertureLibrary, _ c: LoadedCatalog, url: URL,
                       keepSelection: Bool) {
        let previousSelection = selectedPhotoID
        library = lib
        projects = c.projects
        projectTree = c.projectTree
        photos = c.photos
        userAlbums = c.userAlbums
        albumPhotos = c.albumPhotos
        trashed = c.trashed
        keywordMap = c.keywordMap
        adjustmentsMap = c.adjustmentsMap
        if !c.faceNameMap.isEmpty || !keepSelection { faceNameMap = c.faceNameMap }
        faceStoreCache = nil
        if !keepSelection { personFilter = nil; geoFilter = nil }
        refreshOLFaceNames()
        if keepSelection, let prev = previousSelection,
           c.photos.contains(where: { $0.id == prev }) || c.trashed.contains(where: { $0.id == prev }) {
            selectedPhotoID = prev
        } else if !keepSelection {
            selectedProjectID = c.projects.first?.id
            selectedAlbumID = nil
            selectedSource = nil
        }
        errorMessage = nil
        UserDefaults.standard.set(url.path, forKey: lastLibraryKey)
        rememberLibrary(url)
    }

    /// Synchronous open — used by reload() on small operations; large
    /// libraries should come in through openAsync (panels/menus use it).
    func open(url: URL) {
        do {
            let lib = try ApertureLibrary(url: url)
            let catalog = try Self.loadCatalog(from: lib)
            apply(lib, catalog, url: url, keepSelection: library?.url.path == url.path)
        } catch {
            self.errorMessage = "\(error)"
        }
    }

    /// Opens without blocking the main thread; shows a progress capsule.
    /// Two-phase: photos appear as soon as the version list is read; albums,
    /// trash, and the keyword index stream in afterwards.
    func openAsync(url: URL) {
        let name = url.deletingPathExtension().lastPathComponent
        importProgress = "Opening \(name)…"
        let keepSelection = library?.url.path == url.path
        Task.detached(priority: .userInitiated) {
            do {
                let lib = try ApertureLibrary(url: url)
                await MainActor.run { self.importProgress = "Opening \(name) — photos…" }
                let projects = try lib.projects()
                let tree = (try? lib.projectNavigator()) ?? []
                let photos = try lib.photos()
                let adjustments = lib.olAdjustmentsByVersion()
                await MainActor.run {
                    var core = LoadedCatalog()
                    core.projects = projects
                    core.projectTree = tree
                    core.photos = photos
                    core.adjustmentsMap = adjustments
                    // Keep any albums/keywords from a previous open of the
                    // same library until the fresh ones stream in.
                    core.userAlbums = keepSelection ? self.userAlbums : []
                    core.albumPhotos = keepSelection ? self.albumPhotos : [:]
                    core.trashed = keepSelection ? self.trashed : []
                    core.keywordMap = keepSelection ? self.keywordMap : [:]
                    self.apply(lib, core, url: url, keepSelection: keepSelection)
                    self.importProgress = "\(name): \(photos.count) photos — loading albums & keywords…"
                }
                let albums = (try? lib.userAlbums()) ?? []
                let map: [String: [Photo]] = {
                    var m: [String: [Photo]] = [:]
                    for album in albums {
                        m[album.id] = (try? lib.photos(inAlbum: album)) ?? []
                    }
                    return m
                }()
                let trashed = (try? lib.trashedPhotos()) ?? []
                let keywords = (try? lib.keywordsByVersion()) ?? [:]
                let faces = lib.faceNamesByMaster()
                await MainActor.run {
                    self.userAlbums = albums
                    self.albumPhotos = map
                    self.trashed = trashed
                    self.setKeywordMap(keywords)
                    self.faceNameMap = faces
                    self.importProgress = nil
                }
            } catch {
                await MainActor.run {
                    self.importProgress = nil
                    self.errorMessage = "\(error)"
                }
            }
        }
    }

    /// keywordMap is private; phase-2 loading assigns it through this.
    private func setKeywordMap(_ map: [Int: [String]]) {
        keywordMap = map
    }

    // MARK: - Known libraries (Aperture-style library list)

    private let knownLibrariesKey = "OpenLens.knownLibraryPaths"

    /// Presents the Aperture/Photos-style "Choose Library" dialog (⌥⌘O).
    @Published var showLibraryChooser = false

    /// Recently used libraries (most recent first), pruned of missing files.
    /// Loaded lazily on first access so the Switch-to-Library menu is
    /// populated even before any window has appeared.
    @Published var knownLibraries: [URL] = []
    private var loadedKnownLibraries = false

    func loadKnownLibraries() {
        guard !loadedKnownLibraries else { return }
        loadedKnownLibraries = true
        let paths = UserDefaults.standard.stringArray(forKey: knownLibrariesKey) ?? []
        knownLibraries = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private func rememberLibrary(_ url: URL) {
        loadKnownLibraries()   // don't clobber saved history on first open
        var list = knownLibraries.filter { $0.path != url.path }
        list.insert(url, at: 0)
        if list.count > 12 { list = Array(list.prefix(12)) }
        knownLibraries = list
        UserDefaults.standard.set(list.map(\.path), forKey: knownLibrariesKey)
    }

    /// Shows the open panel and opens the chosen library. Safe to call with
    /// no window open (used directly by the File menu).
    func openLibraryPanel() {
        let panel = NSOpenPanel()
        // .aplibrary is a package: declare it as the only choosable type so
        // plain folders stay navigable. canChooseDirectories=true made every
        // folder selectable-but-not-enterable, which blocked browsing.
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        if let libraryType = UTType(filenameExtension: "aplibrary", conformingTo: .package) {
            panel.allowedContentTypes = [libraryType]
        }
        panel.allowsMultipleSelection = false
        panel.message = "Choose an Aperture library (.aplibrary)"
        if panel.runModal() == .OK, let url = panel.url {
            openAsync(url: url)
        }
    }

    /// Shows the save panel and creates + opens a new library.
    func newLibraryPanel() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "Untitled.aplibrary"
        panel.message = "Choose where to create the new library"
        panel.prompt = "Create"
        guard panel.runModal() == .OK, var url = panel.url else { return }
        if url.pathExtension != "aplibrary" {
            url.deletePathExtension()
            url.appendPathExtension("aplibrary")
        }
        do {
            _ = try ApertureLibraryCreator.createLibrary(at: url, firstProjectNamed: "Untitled Project")
            open(url: url)
        } catch {
            errorMessage = "Couldn't create library: \(error)"
        }
    }

    func setRating(_ rating: Int, for photo: Photo) {
        updateLocal(photo) { $0.rating = rating }
        guard writesEnabled, let lib = library else { return }
        do {
            let writer = ApertureLibraryWriter(libraryURL: lib.url, allowWrites: true)
            try writer.setRating(rating, forVersion: photo.version.id)
        } catch {
            errorMessage = "Failed to save rating: \(error)"
        }
    }

    func setColorLabel(_ label: Int, for photo: Photo) {
        updateLocal(photo) { $0.colorLabel = label }
        guard writesEnabled, let lib = library else { return }
        do {
            let writer = ApertureLibraryWriter(libraryURL: lib.url, allowWrites: true)
            try writer.setColorLabel(label, forVersion: photo.version.id)
        } catch {
            errorMessage = "Failed to save color label: \(error)"
        }
    }

    /// Selects the next/previous photo in the visible set (arrow-key nav).
    func selectOffset(_ delta: Int) {
        let photos = visiblePhotos
        guard !photos.isEmpty else { return }
        let idx = photos.firstIndex { $0.id == selectedPhotoID } ?? 0
        let next = max(0, min(photos.count - 1, idx + delta))
        if photos[next].id != selectedPhotoID {
            liveAdjustments = nil; liveLayers = nil; brushMode = false
        }
        selectedPhotoID = photos[next].id
        selectedPhotoIDs = [photos[next].id]
        syncEditParams()
    }

    func toggleFlag(for photo: Photo) {
        let newValue = !photo.version.isFlagged
        updateLocal(photo) { $0.isFlagged = newValue }
        guard writesEnabled, let lib = library else { return }
        do {
            let writer = ApertureLibraryWriter(libraryURL: lib.url, allowWrites: true)
            try writer.setFlagged(newValue, forVersion: photo.version.id)
        } catch {
            errorMessage = "Failed to save flag: \(error)"
        }
    }

    /// Updates the in-memory copy so the UI reflects edits immediately.
    private func updateLocal(_ photo: Photo, _ mutate: (inout PhotoVersion) -> Void) {
        guard let idx = photos.firstIndex(where: { $0.id == photo.id }) else { return }
        var version = photos[idx].version
        mutate(&version)
        photos[idx] = Photo(version: version, master: photos[idx].master)
    }
}
