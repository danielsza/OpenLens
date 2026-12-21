# OpenLens — Developer Notes & Decision Log

A living memory of how OpenLens is built and *why*. Append to the log at the
bottom as work continues. New contributors (or a future session) should read
this top-to-bottom before making changes.

## Project goal
A modern, native macOS replacement for Apple Aperture that reads and **writes
real `.aplibrary` catalogs in place** — preserving projects, versions, ratings,
metadata, keywords, stacks, and (eventually) adjustments. See `README.md` and
`ROADMAP.md`.

## Architecture
- **`OpenLensKit`** — the core, **UI-free** (Foundation + SQLite3 + ImageIO +
  CoreGraphics only; no AppKit/SwiftUI). Everything testable lives here.
  - `Database/SQLiteDatabase.swift` — minimal SQLite wrapper.
  - `Models/` — `Project`, `PhotoMaster`, `PhotoVersion`, `Photo`, `Album`,
    `Keyword`, `Stack`, `Adjustment`, `ColorLabel`.
  - `Reader/` — `ApertureLibrary` (open + projects/masters/versions),
    `VersionMetadata` (EXIF/IPTC/thumbnails), `AlbumsKeywords`, `Stacks`,
    `Adjustments`, `PhotoFilter`.
  - `Writer/ApertureLibraryWriter.swift` — ratings/flags/labels + keywords,
    catalog backup.
  - `Imaging/ImageLoader.swift` — ImageIO decode (RAW-aware, oriented,
    downsampled) + full-res decode.
  - `Export/Exporter.swift` — originals + rendered JPEG.
- **`openlens-cli`** — inspection tool; proves the Kit on real libraries.
- **`OpenLensApp`** — SwiftUI app (SPM executable target for now; promote to a
  real Xcode app target later — see `docs/building.md`).
- **`OpenLensKitTests`** — runs against the committed synthetic fixture
  (`Tests/Fixtures/Mini.aplibrary`) via `OPENLENS_TEST_LIBRARY`.

## Conventions
- Keep `OpenLensKit` free of UI frameworks so it stays testable and reusable.
- Every new reader/writer feature gets tests that run against the fixture.
- Writes are **opt-in** (`allowWrites: true`) and must keep the SQLite catalog
  and the per-image `.apversion` plist in sync where both store the value.
- Tests that mutate **always operate on a temp copy** of the library.

## At-scale decoder validation (2026-07-24, run remotely on the Mac Mini)
Python mirror of `ApertureAdjustmentDecoder` run over the ENTIRE real library:
**18,719 / 18,719 blobs decoded, zero failures.** Correction to the earlier
sample: 16,981 `RKRawDecodeOperation` rows DO carry Raw Fine Tuning params —
keys: `inputBoostAmount` / `inputBoostPreserveHueAmount` (≈ CIRAWFilter
`boostAmount` / `boostShadowAmount`), `inputSharpenIntensity` /
`inputSharpenEdgeIntensity`, `inputChromaBlur*` (incl. moiré), `inputMethodVersion`.
→ Next feature: map these onto `CIRAWFilter` for real Raw Fine Tuning.
Remote access: `ssh -i ~/.ssh/openlens_key macserver@192.168.0.129`, library at
`/Volumes/8TB/imac 09.2024/apeture/Aperture Library.aplibrary` (sqlite via
`file:…?immutable=1`; remote /usr/bin/python3 3.9 available for validation runs).

- **2026-07-24** Crop + straighten support: OLAdjustments gains
  straighten/cropX/Y/W/H (custom tolerant `init(from:)` so old JSON decodes;
  ANY future field additions must use decodeIfPresent there). Renderer applies
  geometry FIRST (rotate about centre, crop, re-origin); crop coords are
  MASTER-space bottom-left (CI convention, believed to match Aperture —
  visually verify on a real cropped photo) and scale by renderedWidth/master
  Width via new `masterPixelSize` param (passed by viewer/export/thumbnails).
  Import maps RKCropOperation + RKStraightenCropOperation (inputRotation °).

- **2026-07-24** **Raw Fine Tuning v1** (CIRAWFilter): `RawRenderer.render`
  develops RAW files with `RawFineTuning` (boost ← inputBoostAmount,
  sharpness ← inputSharpenIntensity when inputSharpenEnabled). Viewer path:
  when adjusting a RAW master, ImageCache develops via CIRAWFilter using the
  photo's own Aperture raw params (default tuning if none) before OL color
  adjustments. CI proves it on the committed CR2 (boost 0 vs 1 differ in mean
  luminance). Unverified blind spots: CIRAWFilter orientation handling on
  rotated shots; chroma-blur/moire keys not yet mapped.

- **2026-07-24** **Mask infrastructure (Kit layer)**: OLBrushPoint/Stroke/
  OLMask (master-space coords) + OLLocalAdjustment layers stored in row
  "OLLocalAdjustmentsV1"; MaskRasterizer (soft radial stamps, interpolated
  polylines, lighten-additive, erase paints black); AdjustmentRenderer.
  applyStack(global:layers:) — layers colour-only via CIBlendWithMask BEFORE
  global geometry/colour; viewer renders saved layers (cache key includes
  them). NO BRUSH UI YET — next step is viewer brush mode writing strokes via
  writer.setOLLocalAdjustments. Histogram v3: Apple-Photos style (0.35 additive
  fills + 1.2pt contour line per channel).

- **2026-07-24** **Brush UI shipped** (dodge/burn/local edits): P key or
  control-bar paintbrush toggles brush mode → transparent paint layer over the
  fitted image captures drags (view-local top-left → master bottom-left
  coords), cursor circle previews radius (red when erasing), stroke preview
  while dragging, commit on release into store.liveLayers[0]. Brush HUD:
  radius/softness/erase + effect (exposure/saturation/sharpness), Clear/Save
  (writer.setOLLocalAdjustments). Viewer honours liveLayers override; session
  resets on photo change.

- **2026-07-24** **Library lifecycle fixed + Aperture-style library list**:
  BUG — File menu library actions were NotificationCenter → ContentView, so
  with all windows closed (⌘W) nothing listened. Fix: LibraryStore lifted to
  the App (@StateObject in OpenLensApp, passed to ContentView as
  @ObservedObject); `LibraryCommands: Commands` struct calls the store
  directly and uses @Environment(\.openWindow) + WindowGroup(id:"main") to
  reopen the window (`ensureWindow()`). Known-libraries list (UserDefaults
  "OpenLens.knownLibraryPaths", 12 max, pruned, lazily loaded — remember()
  loads first so it never clobbers history): File ▸ Switch to Library
  submenu (✓ marks current) + placeholder is now a full chooser (list +
  Other/New). Launch: auto-opens last library; Option at launch lands on the
  chooser (no more forced panel).

- **2026-07-24** Choose Library dialog rebuilt to match the real Photos/
  Aperture one (Daniel's screenshot): app icon + blurb, bordered accent-
  rimmed selectable list with "(Last Opened)"/"(Open)" annotations and
  alternating rows, selected path readout, Other Library… / Create New… /
  Choose Library buttons. Same view embedded (empty window) and as sheet.
  ⌘O = Open LAST library; ⌥⌘O = chooser (matches Aperture's Option-launch).

- **2026-07-24** Live sliders: viewer no longer blanks between renders (image
  cleared only on PHOTO change) + ImageCache keeps a pre-adjustment BASE
  CGImage cache so slider ticks only re-run CI filters, no disk re-decode.
  Save-edits notice → readable orange callout with an Enable button. Slider
  value column widened (was wrapping "-66.18"). Histogram v4: NORMAL-blend
  fills 0.22 (additive fills went khaki) + solid contour lines.

- **2026-07-24** Discoverability: control-bar icon buttons now show an INLINE
  hover hint text (macOS .help tooltips weren't appearing for Daniel);
  toggling HUD/brush from Grid auto-switches to Split so the effect is
  visible; View menu gains "Adjustments HUD" (H) + "Brush Local Adjustments"
  (P). ImageViewer 'h'/'p' hidden shortcuts still work.

- **2026-07-24** Daniel's test sweep: Compare panes now centre images (frame
  the fitted image to the pane; GeometryReader was top-anchoring); Print
  prints ALL selected photos one-per-page (tall container view + automatic
  vertical pagination; single photo keeps auto-orientation); F now ALSO
  toggles real NSWindow fullScreen (and Esc exits both). Note: Compare is a
  modal sheet, so the adjustments panel is intentionally disabled while it's
  open (close with Done).

- **2026-07-24** **Interactive crop** (C key / crop icon / View menu):
  drag-rect overlay on the viewer (dim outside via even-odd fill, thirds
  grid, Apply/Cancel capsule); Apply converts view-local top-left rect →
  master-space bottom-left crop into editParams + live preview; Save persists
  as usual; Geometry brick's Clear removes. Crop/brush modes are mutually
  exclusive. File menu gained Import items (⇧⌘I / referenced / folder).

- **2026-08-21** Daniel's deep test sweep (CR2 confirmed UPRIGHT through
  CIRAWFilter ✓): FIXES — locateVersionPlist returns nil instead of throwing
  (duplicates have no plist; edits degrade to DB-only); duplicateVersion now
  authors a Version-N.apversion copy (uuid/versionNumber updated); viewer
  prefers MASTER when rotation set and no Aperture edits (our rotate left the
  baked preview stale → "rotate does nothing"); EXPORT now applies
  version.rotation (was silently dropped — rotate AFTER adjustments, coords
  are master-space); export gains Aperture-style "Custom Name 001" renaming
  (ExportSettings.customName + sequenceIndex). Export dest panel already had
  canCreateDirectories.

- **2026-08-21** Export subfolders (Aperture's "Subfolder Format"): None /
  Project Name (per-photo project → sanitized folder) / Custom. Photos grouped
  per folder; Custom-Name sequence numbering restarts per folder.

- **2026-08-21** Crop v2: aspect presets (Freeform/Original/Square/2:3/3:2/
  4:5/5:4/16:9 — snapping existing box on change), adjustable box: corner
  handles resize (opposite-corner anchor), drag inside moves (clamped), drag
  outside redraws; constrainedRect re-applies aspect after bounds clamping.

- **2026-08-21** Duplicate/crop confusion ROOT-CAUSED by inspecting babcia's
  catalog directly: crop WAS saved correctly (master-space, valid) on the
  ORIGINAL; both versions shared the IDENTICAL name (→ wrong one exported) and
  both thumb files were byte-identical (refreshThumbnail silently didn't
  take). Fixes: grid thumbnails now render saved OL adjustments LIVE from the
  master (no dependency on regenerated thumb files; key includes cacheKey);
  duplicates named "<name> - Version N".

- **2026-08-23** Thumb-staleness ENDGAME (verified via PIL on babcia: the
  original's thumb file IS the 431×190 crop — refresh worked; the DUPLICATE's
  copy carried the source's crop). Fixes: refreshThumbnail deletes stale file
  BEFORE regenerating (overwrite failures now fail SAFE to master);
  duplicateVersion regenerates the dup's own thumbs (no inherited edits);
  ImageCache.image self-heals aspect-impossible thumbs (unedited, unrotated,
  >12% aspect mismatch → master); ImageCache.removeAll() on store.reload()
  (in-memory NSCache kept pre-edit renders alive across saves).

- **2026-08-23** **Universal binaries (Apple Silicon + Intel)**: all release
  builds use `--arch arm64 --arch x86_64` (build_app.sh, ci.yml package,
  release.yml — note multi-arch products land in .build/apple/Products, so
  always use `--show-bin-path` WITH the same arch flags; the old
  `.build/release/openlens-cli` upload path was replaced). Min macOS stays
  14.0 (covers 2018+ Intel Macs). lipo -info echoed in release logs.
  Tests still run natively (ARM) only.

- **2026-08-25** BIG-LIBRARY SCALE (Daniel opened the 68k-photo catalog on an
  Intel Mac → minutes of beachball): (1) Filmstrip HStack → **LazyHStack**
  (plain HStack instantiates all 68k thumbnail views!), (2) catalog reads
  moved OFF the main thread — `openAsync(url:)` (progress capsule, value-type
  LoadedCatalog built in Task.detached, applied on main; keepSelection when
  same url) now used by ALL entry points incl. reload() (sync reload after
  every save also beachballed). Force-quit during open is safe (immutable).

- **2026-08-25** Two-phase open: photos apply as soon as read (grid paints);
  albums/trash/keywords stream in after (capsule shows counts). Empty-window
  state shows a LOADING panel instead of the Choose Library dialog while
  importProgress non-nil (chooser was appearing mid-load).

- **2026-11-01** Select All Photos ⌘A / Deselect All ⇧⌘A (Edit menu; ⌘A
  forwards to NSText.selectAll when a text field has focus so search typing
  keeps native behaviour). Export "Scale %": Size picker gains 75/50/25%
  (tags < -1 encode percent; ExportSettings.scalePercent overrides pixel cap
  per photo via master pixel size) + test.

- **2026-11-01** Progress HUD v2: moved to TOP of window (Daniel missed it at
  the bottom), linear determinate bar via store.progressFraction, and a Stop
  button via store.progressTask (Task.isCancelled checked per photo in export;
  cancel reports "stopped — N of M exported"). ⌘A fix note: the SYSTEM Edit ▸
  Select All item shadows same-key custom items — must replace(.pasteboard)
  and re-provide Cut/Copy/Paste as responder-chain sendAction forwards.

- **2026-12-03** Album-scroll perf (per-thumb cost was: dir listing + 1–3
  plist parses + DB query for edited photos + pixelSize probe): (1)
  `derivedThumbnailURL` — thumb path derived from catalog fields
  (Thumbnails/<datePath>/<versionUuid>/thumb_<masterStem>_1024.jpg, tiny dir
  scan fallback, plist path as last resort); (2) `olAdjustmentsByVersion()`
  preloaded into store.adjustmentsMap (phase-1 of openAsync) —
  ImageCache.image takes caller-supplied adjustments (double-optional: nil =
  query, .some(nil) = known none); (3) resolved display URLs memoized in
  ImageCache.urlCache (cleared in removeAll). Grid/viewer still read
  Aperture's EXISTING thumbs/previews — never regenerated for display.

- **2026-12-20** **Import beachball — SPINDUMP-CONFIRMED** (Daniel's crash.rtf,
  a 122s hang report on v0.2.30): main thread stuck 12/12 samples in
  ContentView.importPhotos → ApertureLibraryWriter.importImage → copyfile
  write — with smbfs_vnop_lookup in-frame: HIS LIBRARY SITS ON AN SMB SHARE,
  so every copy, mkdir, lstat and EXIF read (writeImportDerivatives →
  CGImageSourceCreateWithURL) crosses the network, and importPhotos (unlike
  importFolderTree) still ran on MAIN. Fixes: importPhotos → Task.detached
  with determinate progress HUD + Stop (per-file Task.isCancelled);
  importTetheredFile → detached AND CHAINED on tetherImportChain (shots land
  in order; no two writers interleaving on the DB). RULE: ApertureLibraryWriter
  work is network-priced — NEVER on the main thread. Other writer paths
  (duplicate, rotate, plist edits) are small writes but same risk on SMB —
  candidates for the same treatment if reported.
- **2026-12-20** **Tether v4 — libgphoto2 backend** (Daniel pointed at
  github.com/robert-schmidt/open-photo-booth, MIT): their architecture adopted
  wholesale instead of iterating blind EOS PTP. (1) `scripts/build_gphoto.sh`
  (ported from their build-gphoto.mjs): libtool 2.6.2 + libusb 1.0.30 +
  libgphoto2 2.5.34, sha256-pinned, built arm64+x86_64 and lipo'd, ONLY the
  ptp2 camlib + usb1 iolib, install-to-DESTDIR so no machine paths leak,
  dylib ids/refs rewritten to @rpath + ad-hoc codesign (arm64 loads nothing
  unsigned); vusb kept in test-iolibs, NEVER shipped. All LGPL → separate
  dylibs + LICENSES/ ship in the bundle. (2) `camera-helper/main.cpp` (ours,
  gphoto-only): stdin "<id> op arg", stdout framed 4B-BE-len + kind (0 JSON,
  1 LV JPEG); ops list/open/close/live/focus/props/set/shoot; capturetarget→
  RAM when offered; gp_camera_capture + wait_for_event collects RAW+JPEG,
  fetches EVERY file (OpenLens wants the RAW, unlike a booth); killall
  ptpcamerad retry on GP_ERROR_IO_USB_CLAIM (macOS's camera daemon holds every
  camera — gphoto-documented approach); `camera-helper probe` = plain-text
  self-test Daniel can run in Terminal. (3) `GPhotoBackend.swift`: Process +
  pipes client, framing parser, id-routed replies, @Published cameras/props/
  liveViewImage; helper at Contents/Helpers/camera-helper (GPhotoTetherView
  used when present; dev builds without it fall back to the ICC panel).
  Props are generic key/options/value/writable — pickers show EXACTLY what
  the body offers (mode/iso/shutter/aperture/ev/wb). (4) CI+release build the
  helper with actions/cache keyed on build_gphoto.sh hash (~6 min cold, sec
  warm); release copies camera-helper/build/out → Contents/Helpers before the
  deep ad-hoc codesign. Helper-in-own-process also ends the camera-hang-
  freezes-app class of bugs. EOSPTPRemote kept as fallback only.
- **2026-12-20** **Tether v3** (Daniel on v2: shutter WORKS; props/LV dead;
  remote capture didn't import; Download All dead; beachball "after trying the
  import"): (1) remote-mode captures are announced ONLY on the EOS event
  stream — ICC never fires didAdd — so EOSPTPRemote now parses ObjectAddedEx
  0xC181 (oid@8, OFC u16@0x10 [0x3001=folder→skip], size u32@0x1C,
  cstring name@0x20) + ObjectAddedEx64 0xC1A7 (size u64@0x1C, name@0x24) and
  downloads each object itself: EOS GetPartialObject 0x9107 (oid, offset,
  1MB chunks) → TransferComplete 0x9117 → temp file → importTetheredFile.
  One download at a time, queued. (2) BEACHBALL root cause (likely): the
  Download All button LABEL read camera.mediaFiles in the SwiftUI render path;
  EOS event ticks re-render the panel ~2×/s → repeated ICC device access
  during transfers stalls main. Now cached @Published cameraFileCount set once
  at ready. NEVER touch ICC device objects from render paths. (3) tether
  imports coalesce reload()s (1.2s DispatchWorkItem debounce) — one reload per
  burst, not per file. (4) Download All disabled while EOS remote active (ICC
  handles stop answering in remote mode; card contents via card reader).
  (5) Telemetry: success/refusal logged for every EOS command w/ hex response
  codes, event-stream summaries (bytes, props/lists/newObjects counts, unknown
  type codes), logOnce de-dup; full session log kept (800 lines) + "Copy
  Diagnostics" button → Daniel pastes the log when something misbehaves.
- **2026-12-20** **Canon EOS remote (tether v2)** — Daniel's v1 test: import
  worked, but no remote shutter/live view/settings. Root cause: Canon DSLRs
  don't implement STANDARD PTP InitiateCapture (ICC requestTakePicture is a
  no-op); all remote control is Canon vendor PTP (what gphoto2/EDSDK speak).
  `EOSPTPRemote` drives it through ICC's requestSendPTPCommand pass-through
  (12-byte LE command container, type=1, transaction id 0 — ICC owns transport
  and tx ids; response code at offset 6 of the response container; 0x2001=OK):
  SetRemoteMode 0x9114(1) + SetEventMode 0x9115(1) on ready; shutter =
  RemoteRelease 0x910F (fallback once: 0x9128/0x9129 press+release [2,0]);
  props via SetDevicePropValueEx 0x9110 w/ data {u32 12, prop, value} — ISO
  0xD103, Aperture 0xD101, Shutter 0xD102; GetEvent 0x9116 polled 0.7s, parses
  records {u32 len, u32 type}: 0xC189 PropValueChanged (prop@8, val@12),
  0xC18A AvailListChanged (prop@8, count@16, u32s@20) → pickers list EXACTLY
  what the body/lens allows; live view = EVF mode 0xD1B3=1 + output 0xD1B0=2
  (0=off), GetViewFinderData 0x9153 param 0x00100000 polled 120ms, frames
  block-framed {len,type}, type 1 = JPEG. Value→label tables from gphoto2
  (unknown codes show hex). Detection: device name contains canon/eos.
  Threading: all EOSPTPRemote entry points main-thread; ICC callback hops to
  main; timers created/invalidated on main. UNTESTED on hardware yet —
  expected gotchas: settings refused in full-Auto mode dial, LV absent on
  pre-2008 bodies, AF hunt swallows release (use MF). File download still
  rides ICC's own didAdd (confirmed working by Daniel).
- **2026-12-20** **Tethered shooting v1** (File ▸ Tethered Shooting…, ⌥⌘T;
  Daniel has a Canon DSLR to test): `CameraTetherController` (App target,
  NSObject, NOT @MainActor — ImageCaptureCore calls delegates on its own
  queue, so every @Published mutation hops through onMain). ICDeviceBrowser
  mask = camera|local (NB: ICDeviceTypeMask imports as an ENUM with failable
  init — combine rawValues, the `?? .camera` fallback never fires). Flow:
  open(camera) → requestOpenSession →
  deviceDidBecomeReady(withCompleteContentCatalog:) sets catalogReady — items
  added BEFORE that are the card's existing contents, items in
  cameraDevice(_:didAdd:) AFTER it are new shots → requestDownloadFile into a
  per-PID temp dir (ICDownloadsDirectoryURL/ICOverwrite are GLOBAL constants,
  not members; saved name read from options[ICSavedFilename.rawValue]) →
  @objc didDownloadFile → onDownloadedFile → store.importTetheredFile
  (importImage into selected project, delete temp, reload). Remote shutter =
  requestTakePicture() — works on most Canon/Nikon over PTP; errors just log.
  Capture button ⌘T in the sheet; Download All = plain card import (no picking
  UI yet). TetherView warns: quit Photos/Image Capture/EOS Utility (single
  PTP claimant), AF hunt can swallow the shutter (use MF). Untested on real
  hardware until Daniel plugs in the Canon — CI only proves it compiles.
- **2026-12-07** Arrow-key navigation (Daniel: strip viewer had none — there
  was NO arrow handling anywhere): ←/→ previous/next in all layouts, ↑/↓ too
  in split/viewer (grid keeps them for scrolling), ⇧+arrow extends the range.
  Implemented as an NSEvent LOCAL MONITOR installed once from
  photoEventHandlers.onAppear — NOT menu key-equivalents, which would steal
  arrows from text fields. Monitor guards: key window only, not a sheet
  (window.isSheet), no attachedSheet, window.level == .normal (skips
  popovers), firstResponder not NSTextView (field editors), no ⌘⌥⌃. Routed
  through handleTap so zoom/edit-state reset matches a click; ⇧ reuses
  handleTap's anchor-range logic. Monitor closure wraps body in
  MainActor.assumeIsolated (events arrive on main; store is @MainActor).
  GridBrowser got ScrollViewReader + .id(photo.id) + onChange(selectedPhotoID)
  scrollTo so keyboard moves stay in view (Filmstrip already followed).
- **2026-12-05** Size-slider dead zones (Daniel: "move it and nothing happens,
  move it more and it moves"): filmstripThumbSize was clamp(0.7×slider, 64, 170)
  while the slider runs 90–320 → the top ~25% of travel (243–320) and the
  bottom edge changed nothing in split view. Now the FULL slider travel remaps
  linearly onto 64–170. Strip container height follows filmstripThumbSize, so
  it tracks too. Grid cells were never affected (fixed-size frames).
- **2026-12-05** **Face clustering v2 — calibrated on REAL data** (Daniel: 7-photo
  album → "2 people out of 4"; pulled that library's `OpenLensFaces.db` over SSH
  and analyzed the 10 stored embeddings): Vision feature prints are UNIT vectors
  (norm 1.0, 768 floats), so Euclidean lives in 0…2 — the old 0.85 threshold
  merged nearly everything (2 mega-groups, and 3 of 4 two-face photos had BOTH
  faces in one "person"). Measured: same person 0.22–0.58, different people
  0.57+ (overlapping!). Fixes: (1) threshold → **0.60**; (2) **cannot-link** —
  a face never joins a person already holding a face from the same versionUuid
  (two faces in one photo = two people; also the free calibration signal);
  (3) `recluster()` — rebuilds all groups from stored embeddings (greedy
  centroid by face id, cannot-link, single transaction), carrying names to the
  group with most of that person's old faces; `meta.clusterVersion` stamp
  (`v2-t0.60-cannotlink`) auto-triggers it on next scan / People open, so old
  DBs self-heal; (4) **Merge Into** menu per person card + Rebuild Groups menu
  item; (5) PeopleView caches scanned-count in @State (live SQLite COUNT per
  render stuttered). Verified: new algorithm simulated in python on Daniel's
  real embeddings → exactly the eyeballed structure (couple split correctly,
  0 same-photo violations, names carried). Splitting > wrong merges: splits are
  one Merge click, bad merges poison centroids. Recluster is O(faces×persons)
  distance checks — fine to ~100k faces; revisit with vDSP if ever slow.
- **2026-12-05** Face scan off-main + open panel: the per-photo `isIndexed`
  skip-filter ran on MAIN before the detached task (beachballed big albums) →
  `indexedVersionSet()` bulk set, filtering inside the task. Library open
  panel: `canChooseDirectories=true` made FOLDERS selectable-not-navigable →
  `allowedContentTypes=[UTType(filenameExtension:"aplibrary", conformingTo:
  .package)]` + canChooseDirectories=false (folders navigate, only libraries
  choosable).
- **2026-12-05** **Face recognition (batch B)**: Kit `FaceScanner` (Vision:
  VNDetectFaceRectangles → crop(+35% margin) → VNGenerateImageFeaturePrint;
  embeddings = float vectors, Euclidean distance) + `FaceRecognitionStore`
  (OWN SQLite `OpenLensFaces.db` in the package — Aperture files untouched;
  greedy centroid clustering, threshold 0.85 — TUNE against real results).
  Store: indexFaces(entireLibrary:) cancellable background scan w/ progress;
  People view (⌥⌘F): person cards w/ face crops, Name…, Show Photos (person
  chip filter); names merge into search + Info People row. Note: scan uses
  displayImageURL (pre-rotated thumbs) so stored rects match that render.
- **2026-12-05** Geo + face-name search (batch A): `faceNamesByMaster()` bulk
  map from Faces.db (RKFaceName × RKDetectedFace) preloaded into store —
  searchText now matches PERSON NAMES; People row in Info. GeoRegionFilter:
  Places map "Show Photos in Map Area" filters browser to visible region;
  clearable "Map area" chip in filter bar. Batch B (next): Vision-based face
  clustering (VNDetectFaceRectangles + feature prints, own side DB, People
  view, name clusters) — design in this entry's conversation.

## Hard-won crash lesson (2026-07-24, v0.1.5 SIGSEGV in the wild)
A shared `sqlite3*` connection used concurrently from the main thread (UI
reads) and background image loaders (`ImageCache.fullImage → olAdjustments`)
corrupted SQLite's heap. Fix: **open every connection with
`SQLITE_OPEN_FULLMUTEX`** (serialized mode) + cache `tableExists`. A
`concurrentPerform` regression test hammers a shared connection in CI.

- **2026-07-24** Polish pass from Daniel's screenshot: dark saturated RGB
  histogram (screen blend on near-black, hairline border), mini/small control
  sizes across filter bar + control bar + sliders, filmstrip pane height
  matched to content (kills grey banding), control-bar group dividers.

- **2026-07-24** From Daniel's feedback: blue divider line was the macOS focus
  ring on the focusable center column → min platform bumped to **macOS 14**
  and `.focusEffectDisabled()` applied. Control bar redesigned Aperture-style:
  centered, larger rating/flag/label cluster; in Split view it now sits
  directly UNDER THE VIEWER above the filmstrip. Thumbnail-size slider now
  resizes the filmstrip too (pane height follows). Rating/Sort pickers had
  collapsed under fixedSize+small — explicit widths restored.

- **2026-07-24** Filmstrip: breathing room at the bottom (padding 18) and an
  Aperture-style **hover scrubber** — a mini slider fades in over the strip on
  hover for jumping anywhere (only when >8 photos).

- **2026-07-24** Histogram fixed properly: blend mode must be applied **per
  channel** (container blendMode just alpha-stacks → pastel patchwork). Pure
  primaries + plusLighter on black = Aperture look. **Viewer focus + zoom**:
  clicking the canvas image focuses it (accent frame) and the control-bar
  slider becomes a 1–8× zoom (drag to pan, double-click resets); clicking any
  thumbnail returns the slider to thumbnail-size mode.

- **2026-07-24** **LEGACY ADJUSTMENTS DECODED** (the long-blocked feature):
  SSH'd to the Mac Mini (fresh sandbox keypair, `~/.ssh/openlens_key`;
  authorize its .pub on targets) and read the real 68k-master library in place
  (`/Volumes/8TB/imac 09.2024/apeture/Aperture Library.aplibrary`). Blob format:
  NSKeyedArchiver → root dict {DGOperationIdentifier, DGOperationDisplayName,
  enabled, inputKeys{inputEV, inputTemperature/Tint, crop X/Y/W/H, …}}.
  ~18k RKRawDecodeOperation rows are EMPTY defaults (one per RAW import) —
  filtered out; ~750 real user edits. Swift `ApertureAdjustmentDecoder` uses
  NSKeyedUnarchiver + class-substitution stub (no AppKit needed for NSColor).
  Real blobs embedded as test fixtures. Inspector shows decoded params.
  Also: real CR2 fixture committed (Tests/Fixtures/raw) + RAW decode CI test;
  full 244MB catalog copying to /tmp/biglib.apdb for at-scale validation.

- **2026-07-24** **Re-editing legacy edits shipped**:
  `OLAdjustments(approximating:)` maps decoded Aperture ops → our sliders
  (EV direct; Kelvin→slider (6500−K)/30; tint direct; contrast −1…1 → 0.5…1.5;
  H&S 0…100 → 0…1; crop/retouch skipped). "Re-edit in OpenLens" button loads
  them; when OL params are active the viewer renders from the MASTER (not the
  baked preview) to avoid double-applying. Mapping tested against real blobs.

## Hard-won format lessons (see also docs/aperture-format.md)
1. **Dates** are seconds since 2001-01-01 (NSDate epoch), not Unix.
2. **Ratings/flags/labels live in two places**: `RKVersion` *and* the
   `.apversion` plist (`mainRating`, `iptcProperties.StarRating`). Keep synced.
3. **Open read-only with the `immutable=1` URI.** A plain read-only `SELECT`
   can fail with "attempt to write a readonly database" on some platforms.
4. **Never let `-journal`/`-wal`/`-shm` travel with a catalog.** A stray hot
   journal makes a read-**write** open roll the DB back to empty ("no such
   table"). Gitignored; the push helper also refuses to commit them.
5. `RKAlbumVersion`/`RKKeywordForVersion`/`RKStackContent` link by **`modelId`**
   (or version uuid for stacks), not always by uuid — check per table.
6. Thumbnails: `Thumbnails/<date>/<uuid>/thumb_<name>_1024.jpg`, paths recorded
   in `imageProxyState` of `Version-1.apversion`. `Previews/` may be empty.
7. Adjustments: one `RKImageAdjustment` row per edit; `name` is the class
   (`RKExposureAdjustment`…), `data` is usually an `NSKeyedArchiver` blob. We
   read names/enabled/order today; full parameter decode + Core Image rendering
   is the big Phase 3 task.
8. **Previews** (real-library verified): `Previews/<master date path>/
   <version uuid>/<version name>.jpg` — they are Aperture's *rendered output*,
   edits baked in, so preview-backed photos display correctly without decoding
   adjustments. Cached thumbs/previews are **already rotated** — apply
   `RKVersion.rotation` only when displaying the raw master (double-rotation
   bug otherwise); OpenLens rotations regenerate thumbnails.
9. **Faces** (`Database/apdb/Faces.db`): `RKDetectedFace` stores four corner
   points, normalized, bottom-left origin; corners can be swapped on rotated
   photos — take min/max of all four corners. Names in `RKFaceName.faceKey`.
10. **Keywords in plists** (real-library verified): top-level `keywords` =
    array of tab-joined leaf→ancestor paths; `iptcProperties.Keywords` =
    comma-joined flat string. Writer syncs DB + both plist forms.
11. `RKMaster.imageHash` is empty in real libraries — duplicate detection
    hashes file content (size-group → SHA-256). `RKNote` holds focus-point
    blobs, not user notes. GPS lives on `RKVersion.exifLatitude/Longitude`.

## Dev workflow used in these sessions (important!)
- The local git repo lives in the user's mounted folder; the sandbox **cannot
  delete files** there (FUSE restriction), so it can't run local `git commit`
  cleanly. **Commits are made via the GitHub REST API** (Git Data API: blobs →
  tree → commit → update ref) from a helper script. Binary files are
  base64-encoded; `-journal`/`-wal`/`-shm`/`.DS_Store`/`*.SECRET.txt` are
  never pushed.
- **Tokens**: the original all-scopes PAT was exposed and rotated (2026-07-23);
  Daniel then supplied a fresh PAT mid-session. When the sandbox has no valid
  token, the fallback workflow is: Claude edits files locally, Daniel runs
  `git add -A && git commit && git push`. When a token exists, Claude pushes
  via the API helper and can also manage repo secrets (sealed-box PUT).
  If Daniel's local HEAD goes stale vs API pushes: `git fetch origin &&
  git reset origin/main` (keeps working tree), then commit/push.
- **CI is the compiler/test oracle.** The sandbox has no Swift toolchain, so we
  push and let GitHub Actions (`.github/workflows/ci.yml`, macOS runner, Xcode
  15.x) build + run the suite. Always wait for green before moving on. CI also
  uploads a runnable OpenLens.app artifact; `release.yml` publishes GitHub
  Releases (+ Sparkle appcast) on `v*` tags.
- Local builds: `bash scripts/build_app.sh` → `build/OpenLens.app` + Desktop
  copy (bundles Sparkle.framework, portable rpath).
- The fixture is generated by a script (kept outside the repo in the session);
  if you change the schema the reader queries, **regenerate the fixture** to add
  the new columns/rows or CI will fail with "no such column".
- Real validation library: `../babcia.aplibrary` (676MB, expendable copy) —
  use it (via Python mirrors of the Swift queries) to verify format assumptions
  before coding. `../test.aplibrary` is the small expendable one.
- **Sparkle keys (2026-07-23)**: public key committed at
  `scripts/sparkle_public_key.txt`; private key = base64 Ed25519 seed, local at
  `scripts/sparkle_private_key.SECRET.txt` (gitignored) AND stored as the
  `SPARKLE_PRIVATE_KEY` GitHub Actions secret. Release workflow signs update
  zips with PyNaCl (plain Ed25519 over archive bytes — Sparkle-compatible).

## Testing locally (for the user)
```bash
sudo xcode-select -s /Applications/Xcode.app/Contents/Developer   # need full Xcode, not CLT
OPENLENS_TEST_LIBRARY=Tests/Fixtures/Mini.aplibrary swift test
```
`swift test` needs full Xcode (XCTest); Command Line Tools alone give
"no such module 'XCTest'".

## Decision log
- **2026-06-17** Chose native macOS / Swift + SwiftUI (best RAW/Core Image,
  external-editor handoff, native feel). Mac-only is acceptable for an Aperture
  replacement.
- **2026-06-17** Zero third-party dependencies in the core (system SQLite3 +
  Foundation + ImageIO). Keeps builds simple and the data layer auditable.
- **2026-06-17** SwiftUI app is an SPM executable target for now (one
  `swift run`); promote to a real `.app` target in Phase 6 for bundle/icon/
  entitlements/sandbox.
- **2026-06-17** Read with `immutable=1`; never commit SQLite side-files (both
  after debugging the readonly-write and empty-catalog failures).
- **2026-06-17** Committed a *synthetic* fixture (no personal photos) so CI runs
  real read/write paths; tests are env-gated and skip without it.
- **2026-06-17** Keyword writes are catalog-only for now (that's what we read);
  mirroring keywords into the `.apversion` plist is a TODO.
  *(Superseded 2026-07-23: format decoded from the real library; keyword writes
  now sync DB + plist `keywords` array + `iptcProperties.Keywords`.)*
- **2026-07-23** Auto-updates: Sparkle 2 via SPM (app target only). Release
  signing uses plain Ed25519 (PyNaCl) in CI instead of Sparkle's CLI tools —
  same signature Sparkle verifies, but no dependence on their key-file format.
- **2026-07-23** Aperture's rendered Previews are the display path for edited
  photos; adjustment *decoding* is only needed for re-editing (still awaiting
  an edited sample library).

## Running progress log
- **2026-06-17** Phase 0 scaffold; repo + CI; reader (projects/masters/
  versions); CLI; SwiftUI shell; guarded writer; README/ROADMAP/format docs.
- **2026-06-17** Phase 1: EXIF/IPTC + thumbnail resolution; ImageIO/RAW decode
  wired into grid + inspector; albums/smart-albums + keywords; synthetic
  fixture + real CI coverage; export (originals + rendered JPEG); filter bar.
- **2026-06-17** Phase 2: writer hardened + tested (ratings/flags/labels keep
  DB + plist in sync; `backupCatalog()`); keyword add/remove/set with tests.
- **2026-06-17** Phase 1: stacks reading (`RKStackContent`/`RKStackState`).
- **2026-06-17** Phase 3 groundwork: read adjustments (type/enabled/order +
  best-effort numeric params); shown in the inspector. Rendering still TODO.
- **2026-06-17** Added `LibraryStatistics` (counts + rating histogram) + CLI
  stats output.
- **2026-06-17** Added free-text `search()` across name + keywords + camera/lens
  (AND semantics).
- **2026-06-17** Added folder/project tree (`folderHierarchy()` /
  `projectNavigator()`) and a nested sidebar via `OutlineGroup`.
- **2026-06-17** Trash: reversible `moveToTrash`/`restoreFromTrash` (DB + plist)
  and `trashedPhotos()` reader. Permanent delete intentionally not implemented
  yet. Suite at 45.
- **2026-06-17** Added in-app name filter field and CLI `--search`.

- **2026-06-17** CI now builds release binaries + a runnable `OpenLens.app` and
  uploads them as artifacts (see docs/building.md). Added date grouping
  (`[Photo].grouped(by:)`).
- **BLOCKED:** decoding real adjustment *parameters* needs a library with actual
  edits — the test library is an unedited import (0 `RKImageAdjustment` rows), so
  the `NSKeyedArchiver` blob format can't be reverse-engineered yet. Ask Daniel
  for an edited `.aplibrary` (a copy) to proceed with adjustment rendering.

- **2026-06-17** Verified the writer's operations (rating + plist/IPTC, keyword
  create/assign, trash) against a COPY of the *real* `test.aplibrary` via a
  Python replay — confirms our SQL + binary-plist edits work on genuine data,
  not just the synthetic fixture.
- **2026-06-17** Added guarded permanent delete: `permanentlyDelete(versionUuid:)`
  and `emptyTrash()` (removes catalog rows; deletes master row + file + version
  plist folder when no version references the master). Irreversible.

- **2026-06-19** Aperture-style **dark UI**: charcoal `Theme`, toolbar
  Grid/Split/Viewer toggle, Split = viewer + filmstrip, big `ImageViewer`,
  bottom `ControlBar` (rating/flag/colour labels/thumbnail-size), shared
  `PhotoThumbnail`, `ImageCache` (NSCache) for scroll perf, dark sidebar +
  inspector with Info/Adjustments tabs, arrow-key photo navigation. UI is
  compile-checked via CI only — Daniel reviews the look and sends screenshots
  to refine greys/spacing.

- **2026-06-19** Matched Aperture's reference screenshot: light-grey chrome +
  dark photo area palette; merged the left panel into a single **tabbed
  inspector** (Library / Info / Adjustments) like Aperture (two-pane layout);
  moved the Grid/Split/Viewer switcher to the top-right.

- **2026-06-19** Library session behavior like Aperture: remember last library
  (UserDefaults) and auto-open on launch; hold **Option** at launch for the
  chooser; **Open / Switch Library…** (⌘O) and **Close Library** (⇧⌘W) menu
  commands; Close returns to the chooser without quitting. (New-library
  creation still TODO — we can't author an `.aplibrary` from scratch yet.)

- **2026-06-19** Sidebar **Library** section (Photos/Flagged/Rejected/Trash smart
  sources) like Aperture. Reject now supported (rating -1; writer clamp -1...5,
  `9` key, control-bar reject button); populates the Rejected source.

- **2026-06-19** New-library creation: `ApertureLibraryCreator.createLibrary`
  authors a fresh `.aplibrary` (package + Info.plist + `Library.apdb` with the
  RK* tables OpenLens reads + system folders/smart albums). Wired to **New
  Library…** (⌘N). `SQLiteDatabase` gained a `create` mode. Note: authors the
  tables OpenLens uses, not all ~33 of Aperture's — fine for OpenLens; full
  Aperture-authoring is a later refinement.

- **2026-06-19** Structure writes: `createProject`, `createAlbum`,
  `addVersion(_:toAlbumUuid:)` on the writer (+ tests on a created library).
  Wired to a toolbar "+" menu (New Project / New Album) with a name prompt.

- **2026-06-19** Import: `importImage(at:intoProject:)` copies a file into
  `Masters/<date>/<stamp>/` and authors `RKMaster`/`RKVersion` (managed master).
  Wired to "+" menu → Import Photos…. Thumbnail/EXIF-plist generation on import
  is still TODO (reader falls back to decoding the master). Tested end-to-end on
  a created library.

- **2026-06-19** Import now also generates a **cached JPEG thumbnail** and a
  minimal **Version-1.apversion** (real EXIF via `ImageLoader.exifSummary` +
  proxy paths), so imported photos browse fast and show metadata. Reader's
  `parseMetadata` now prefers a direct `FNumber` (how we write imports) over the
  APEX `ApertureValue` (how Aperture stored it).

- **2026-06-19** GPS/location: read `RKVersion.exifLatitude/exifLongitude`
  (`PhotoVersion.latitude/longitude`), shown in the Info tab; extracted from
  EXIF on import; added the columns to the fixture + creator schema.

- **2026-06-19** Duplicate Version: `duplicateVersion` writer method (new version
  row sharing the master) + Photo ▸ Duplicate Version (⌘D); tested.

- **2026-06-19** CLI authoring: `--create`, `--new-project`, `--import`,
  `--duplicate`. App trash actions: Photo ▸ Move to Trash (⌘⌫) / Put Back /
  Empty Trash… (with confirm).

- **2026-06-19** Resilience: optional readers (stacks/albums/keywords/
  adjustments) guard on `tableExists` so libraries from other Aperture builds
  (missing a table) degrade to empty instead of crashing. + test.

- **2026-06-19** Browser sort (Date/Name/Rating/File Name, asc/desc) —
  `[Photo].sorted(by:)` + filter-bar control. + test.

- **2026-06-19** Multi-selection: Cmd/Shift click, batch rating/flag/label/reject
  (control bar + keyboard apply to the whole selection), batch move-to-trash,
  selection count in the status bar.

- **2026-06-19** Export presets (Aperture-style): `ExportSettings` (format
  JPEG/PNG/TIFF/originals, max long-edge, quality, DPI) + `Watermark` (text or
  image, position, opacity) rendered via CoreGraphics/CoreText; `Exporter`
  settings API + tests; an Export sheet (File ▸ Export…, ⇧⌘E) for selection or
  all-shown.

- **2026-06-19** Export sheet gains a **logo/image watermark** picker (choose
  image + scale slider) alongside text; watermark default position Bottom Center.

- **2026-06-19** Export dialog now persists settings (@AppStorage) across
  launches and adds a Custom long-edge size field.

- **2026-06-19** Keyword editing in the Info inspector: removable keyword chips
  + add-keyword field (store.addKeyword/removeKeyword on the tested writer).

- **2026-06-19** Rename project/album: writer methods + tests + sidebar
  right-click ▸ Rename… . Window title shows the open library name.

- **2026-06-19** Structure/stack writers: createStack/breakStack/setStackPick,
  moveVersion(toProject), deleteAlbum, deleteProject (versions→trash). + tests.

- **2026-06-19** Slideshow (auto-advance, play/pause, interval, nav) and Light
  Table (freeform drag canvas, resize, auto-arrange) — View menu (⌥⌘S / ⌥⌘L).

- **2026-06-19** IPTC metadata editing: read+write caption/title/byline/
  copyright (`setIPTC` patches the `.apversion` plist); editable fields in the
  Info inspector. + test.

- **2026-06-19** Histogram: `ImageLoader.histogram` (RGB + luminance) + a
  luminance histogram in the Adjustments inspector. + test.

- **2026-06-19** Rotate: writer setRotation/rotate + Photo ▸ Rotate Left/Right
  (⌘[ / ⌘]); ImageCache bakes `RKVersion.rotation` into displayed images
  (cache keyed by rotation). + test.

- **2026-06-19** Native smart albums: save the current filter as a named smart
  album (File ▸ Save Filter as Smart Album…), persisted (UserDefaults/Codable),
  listed in the sidebar; PhotoFilter is now Codable.

- **2026-06-19** Auto-stack by time: `[Photo].autoStackGroups(gapSeconds:)` +
  Photo ▸ Auto-Stack by Time (stacks runs of close-in-time photos). + test.
  This completes the "buildable without input" Aperture parity list.

- **2026-06-20** Consistency checker (`checkConsistency`) + **repair** (delete
  dangling rows, regenerate thumbnails/plists, mark missing masters, trash
  orphans) + CLI `--verify [--repair]`; viewer prefetches neighbour images.
  NOTE: GitHub PAT was rotated — sandbox can no longer push. Workflow now:
  Claude writes locally, Daniel commits/pushes (`git reset origin/main` first
  if HEAD is stale, then add/commit/push).

- **2026-06-20** Loupe magnifier in the viewer (` key toggles; 2.5× circular
  magnifier follows the cursor). Export now **preserves EXIF/TIFF/IPTC/GPS
  metadata** in rendered files (toggle in Export dialog, on by default) + test.

- **2026-07-23** Validated the whole reader against a REAL library
  (babcia.aplibrary, 676MB, 263 masters, 2006–2019, iPhoto-migrated): all
  versions join, 30/30 plists matched, 30/30 thumbnails, zero dangling rows.
  It has ratings/keywords/previews but **no adjustments** (still need an edited
  library for that).
- **2026-07-23** **Previews support**: layout verified as
  `Previews/<master date path>/<version uuid>/<version name>.jpg` (27/27 real
  previews resolve). New `previewURL(for:)` + `viewerImageURL(for:)`; the big
  viewer now prefers previews. **KEY INSIGHT: previews are Aperture's rendered
  output, so edited photos display with their edits applied even before we can
  decode adjustments.** + test.

- **2026-07-23** Inspector shows what the viewer displays (preview vs master);
  statistics/CLI count previews; grid shows a wrench badge on edited photos.

- **2026-07-23** App icon (programmatically drawn aperture blades →
  .icns in CI bundle) and a **Release workflow**: pushing a tag `v*` runs
  tests, builds OpenLens.app, and publishes a GitHub Release with the zip +
  CLI attached. To cut v0.1.0: `git tag v0.1.0 && git push origin v0.1.0`.

- **2026-07-23** Duplicate detection (`findDuplicates`: size-group → SHA-256,
  one representative per master; Aperture's imageHash is empty in real
  libraries) + CLI `--duplicates` + test. **Places map** (MapKit) of geotagged
  photos with clickable pins — View ▸ Places (⌥⌘P).

- **2026-07-23** Folder-tree import: `importFolderTree(at:)` — every folder with
  images becomes a project; recursive; skips dotfolders/.aplibrary; "+" menu ▸
  Import Folder as Projects… and CLI `--import-tree`. + test.
- **2026-07-23** Duplicates UI: View ▸ Find Duplicates — thumbnail groups with
  per-copy "Trash this copy" buttons; rescans after each trash.

- **2026-07-23** **Faces**: read `Faces.db` (`RKDetectedFace` + `RKFaceName`) —
  595 real detections validated 587/587 after normalizing via min/max of all
  four corners (rotated photos store swapped corners; bottom-left-origin →
  top-left). Viewer overlays face boxes + names, toggled with **F**. + tests.

- **2026-07-23** Video support: `PhotoMaster.isVideo`; viewer plays VIDT
  masters via AVKit; grid shows a play badge + AVAssetImageGenerator frame
  thumbnails; import detects video extensions (type VIDT); folder import
  accepts videos. Docs (CHANGELOG/README/STATUS) refreshed.

- **2026-07-23** Fixes from Daniel's first real-library screenshots:
  (1) `selectedPhoto` now also searches the trash — selecting in the Trash view
  drives viewer/inspector/control bar; (2) filter bar compacted (icon toggles,
  fixedSize pickers, non-wrapping status) so nothing truncates at narrow
  widths; (3) **double-rotation fixed** — Aperture's cached thumbs/previews are
  already rotated, so version rotation is applied only when displaying the raw
  master. Rotating in OpenLens now regenerates the cached thumbnails with the
  rotation baked in (`refreshThumbnail`), so browsing reflects it immediately.
  Remaining edge: full-size *previews* of rotated photos aren't regenerated
  (we can't re-render edits), so the viewer may show the old orientation for
  the few preview-backed photos rotated in OpenLens.

- **2026-07-23** Keyword plist mirroring: decoded Aperture's real format from
  babcia (top-level `keywords` = tab-joined leaf→ancestor paths;
  `iptcProperties.Keywords` = comma-joined flat list) and keyword writes now
  sync DB + plist + IPTC. Notes table turned out to be focus-point blobs only —
  no user-notes feature needed. + test.

- **2026-07-23** **Auto-updates via Sparkle 2**: SPM dependency (app target
  only), `Check for Updates…` menu, Sparkle.framework bundled by build script +
  CI + release workflow (portable rpath), `SUFeedURL` points at
  releases/latest/download/appcast.xml, release workflow signs the zip with the
  `SPARKLE_PRIVATE_KEY` secret and publishes the appcast. Daniel's one-time key
  setup in docs/updates.md. Updates install without Gatekeeper nags (only the
  first browser-downloaded install needs right-click ▸ Open).

- **2026-07-23** **ADJUSTMENT EDITING SHIPPED (OpenLens-native)**: realized we
  don't need Aperture's blob format for *new* edits — defined `OLAdjustments`
  (exposure/contrast/saturation/temp/tint/highlights/shadows/sharpness), stored
  as JSON in an `RKImageAdjustment` row named `OLAdjustmentsV1`; rendered with
  Core Image (`AdjustmentRenderer`); live-preview sliders in the Adjustments
  tab with Save/Reset; viewer + export + regenerated thumbnails all apply the
  look; hasAdjustments synced DB+plist. Aperture's own edits still display via
  previews and are listed read-only. Decoding Aperture's blobs (for re-editing
  old edits) remains blocked on an edited sample library. + tests (render
  brightness delta, save/load/clear round-trip).

- **2026-07-23** UI matched to Daniel's Aperture 3 reference (Wikipedia shot):
  **RGB histogram** (additive channel overlay), **adjustment bricks** (White
  Balance/Exposure/Enhance/Highlights & Shadows/Sharpen) shared between the
  inspector tab and a new **floating Adjustments HUD** over the viewer (H key
  or control-bar button; ultraThinMaterial dark panel); viewer image gets a
  shadow + hairline frame bookend; filmstrip gets edge fades + top hairline.
  Edit state centralized in the store (`editParams`/`savedEditParams`).

- **2026-07-23** Missing-features push: **Compare view** (two-up, synced
  zoom/pan, ⌥⌘C), **Loupe zoom levels** 50%–1600% (= / - keys, % badge),
  **Print** (⌘P, aspect-fit, auto orientation). **Version convention (per
  Daniel, pitcrew-style): ALWAYS BUMP** — dev builds stamp `tag.commitsSince`
  (e.g. 0.1.2.5) and every feature batch gets a new release tag (Claude tags
  via API). Scoped out (do NOT build): books, web galleries, FTP publishing.
  Deferred pending real hardware/data: tethering, Raw Fine Tuning (CIRAWFilter),
  referenced-master alias resolution (needs a referenced sample library).

- **2026-07-23** Batch for v0.1.3: **full-screen editing mode** (F toggles,
  Esc exits; hides left panel + filter bar; face boxes moved to **B**),
  **thumbnail context menus** (rating/flag/label/duplicate/rotate/editor/
  Finder/trash-or-put-back), **filter-bar search matches keywords** too
  (preloaded keywordsByVersion map — no per-photo queries). + test.

- **2026-07-23** **Referenced imports** ("keep files in place"): OpenLens
  references store the ABSOLUTE path in `imagePath` + fileIsReference=1; reader
  resolves absolute-path references (legacy Aperture alias blobs still not
  decoded — those are skipped by the checker rather than flagged). "+" menu ▸
  Import as Referenced…, CLI `--import ... --referenced`. **Vault backups**:
  `createVault(in:)` copies the package + verifies the copy; File ▸ Back Up
  Library…, CLI `--vault <dir>`. + tests for both.

- **2026-07-24** v0.1.5 batch: folder-import runs in the background with a
  progress HUD (capsule overlay); **HEIC export** (quality slider applies).

### Current state (as of 2026-07-23)
- ~95 tests, green in CI; near-complete Aperture parity for viewing/organizing,
  validated against a real 676MB library (babcia). Daniel is actively testing
  local builds and reporting via screenshots (that loop caught & fixed trash
  selection, filter-bar truncation, and double-rotation).
- Features: see docs/STATUS.md — browse (Grid/Split/Viewer, filmstrip, Loupe,
  faces overlay, histogram), organize (everything incl. stacks/smart albums/
  multi-select), Faces, Places, video playback, import (files/folder-trees),
  duplicates, export (full presets + watermarks + metadata), consistency
  verify/repair, new-library authoring, Slideshow, Light Table, CLI for all.
- Distribution: CI artifact app + `scripts/build_app.sh` local builds +
  Release workflow on `v*` tags with **Sparkle auto-updates** (keys installed;
  `SPARKLE_PRIVATE_KEY` secret set 2026-07-23).

### Next up
1. **Tag v0.1.0** — first auto-updatable release (everything is in place).
2. **Adjustment decoding** — STILL BLOCKED on an edited sample library
   (docs/APERTURE-TEST-CHECKLIST.md). Display already works via Previews.
3. UI polish from Daniel's screenshots as he uses the app.
4. Later: Developer ID signing/notarization (kills first-install Gatekeeper
   warning); promote app to a real Xcode target; full Aperture-schema
   authoring; referenced-master alias resolution.
