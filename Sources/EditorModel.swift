import AppKit
import AVFoundation
import Combine
import CoreImage
import UniformTypeIdentifiers

@MainActor
final class PlaybackClock: ObservableObject {
    @Published var time = 0.0
}

@MainActor
final class EditorModel: ObservableObject {
    @Published private(set) var showsProjects: Bool
    @Published private(set) var projects: [ProjectSummary] = []
    @Published private(set) var source: SourceVideo?
    @Published private(set) var captions: [Caption] = []
    @Published private(set) var selectedCaptionIDs: Set<UUID> = []
    @Published private(set) var timeline: CutTimeline?
    @Published private(set) var status = ""
    @Published private(set) var busy = false
    @Published private(set) var exportProgress: Double?
    @Published private(set) var exportedFiles: [URL] = []
    /// The covers of the last exported podcast, in the Downloads folder.
    @Published private(set) var exportedCovers: PodcastCovers?
    /// The tests use another folder.
    var coverFolder = URL.downloadsDirectory
    private(set) var lastExportFolder: URL?
    let playbackClock = PlaybackClock()
    private(set) var currentTime: Double {
        get { playbackClock.time }
        set { if playbackClock.time != newValue { playbackClock.time = newValue } }
    }
    @Published private(set) var captionSeek = 0
    @Published private(set) var isPlaying = false
    @Published private var previewedRecording: RecordedClip?
    @Published private(set) var selection: TimelineSelection?
    @Published private(set) var thumbnails: [TimelineThumbnail] = []
    @Published private(set) var recordingThumbnails: [UUID: [TimelineThumbnail]] = [:]
    @Published private(set) var automaticTimeline: CutTimeline?
    @Published var inspectorTab = InspectorTab.video
    @Published private(set) var timelineZoom = 1.0
    @Published var hoveringDrop = false
    @Published var error: String?
    @Published private(set) var projectSaveFailed = false
    @Published var size: OutputSize = .fullHD { didSet { refreshProjectOptions() } }
    @Published var framing: Framing = .fill { didSet { refreshProjectOptions() } }
    @Published var minimumPause = 0.65 {
        didSet {
            guard !settingPresetOptions else { return }
            scheduleProjectSave()
            if minimumPause != oldValue, edits.pauseThreshold != nil || requestedPauseThreshold != nil {
                requestedPauseThreshold = minimumPause
                applyRequestedPauseCut()
            }
        }
    }
    @Published private(set) var requestedPauseThreshold: Double?
    @Published private(set) var pauseCutError: String?
    @Published var captionStyle = SubtitleStyle.outline {
        didSet {
            guard !settingPresetOptions else { return }
            if captionsApplied { refresh() }
            scheduleProjectSave()
        }
    }
    @Published private(set) var captionsApplied = false
    @Published private(set) var captionPreparation = CaptionPreparation.idle
    @Published private(set) var recordingCaptionPreparation = CaptionPreparation.idle
    @Published private(set) var presets: [CutPreset] = UserDefaults.standard.data(forKey: "editingPresets")
        .flatMap { try? JSONDecoder().decode([CutPreset].self, from: $0) } ?? []

    let player = AVPlayer()
    private var timelineItem: AVPlayerItem?
    private var observer: Any?
    private var endObserver: AnyCancellable?
    private var proofreader: VietnameseProofreader?
    private var captionTask: Task<Void, Never>?
    private var recordingCaptionTask: Task<Void, Never>?
    private var transcribedRecordings: Set<UUID> = []
    private var captionJobID = UUID()
    private var detectedSpeech: [Span]?
    private var waitingForSpeech: CheckedContinuation<Void, Error>?
    private var previewRefresh: Task<Void, Never>?
    private var pendingExportID: UUID?
    private var exportTask: Task<Void, Never>?
    private var thumbnailTask: Task<Void, Never>?
    private var projectThumbnailTask: Task<Void, Never>?
    private var recordingTasks: [UUID: Task<Void, Never>] = [:]
    private var musicPlayback: AVAudioMix?
    private var scrubbing = false
    private var resumeAfterScrub = false
    private var captionTimes: [UUID: Double] = [:]
    private var captionAnchor: UUID?
    private var openedOriginalRecording = false
    @Published private var edits = EditState()
    @Published private(set) var podcast: PodcastScene?
    private var captionsAligned = false
    @Published private(set) var templatePictures: [PodcastTemplate: CGImage] = [:]
    /// Where the avatar goes while it is dragged or resized.
    @Published var movingLayout: PodcastLayout?
    @Published private var soundtrackPreview: SoundtrackPreview?
    private var undoStack: [UndoEntry] = []
    private var redoStack: [UndoEntry] = []
    private var continuousEdit: ContinuousEdit?
    private var beforeContinuousEdit: EditState?
    private var settingPresetOptions = false
    private let projectStore: ProjectStore?
    private var managedProject: ManagedProject?
    private var projectMusic: [URL: ProjectMedia] = [:]
    private var projectSaveTask: Task<Void, Never>?
    private var projectDirty = false
    private var duplicatingProject: UUID?
    private var savedPodcastThumbnail: (layout: PodcastLayout, size: CGSize, picture: UUID?, primary: UUID)?

    private struct ManagedProject {
        let id: UUID
        let name: String
        var primary: ProjectMedia
        let sourceDirectory: URL
        var customName: String?
        var exports: [ProjectExport]?
    }

    enum InspectorTab: CaseIterable, Hashable {
        case video, audio, captions, filters, presets

        var label: String {
            switch self {
            case .video: "Video"
            case .audio: "Audio"
            case .captions: "Captions"
            case .filters: "Filters"
            case .presets: "Presets"
            }
        }
    }

    enum CaptionPreparation {
        case idle, finding(String), ready, unavailable(String), failed(String)

        var message: String? {
            switch self {
            case .finding(let message), .unavailable(let message), .failed(let message): message
            case .idle, .ready: nil
            }
        }

        var isFinding: Bool {
            if case .finding = self { return true }
            return false
        }
    }

    enum ContinuousEdit { case musicVolume, podcastEpisode, podcastTitle }

    enum TimelineSelection: Equatable {
        case video(VideoSegment)
        case recording(UUID)
        case music(UUID)
        case voice, picture
    }

    struct RecordingPlacement {
        let project: UUID
        let time: Double
    }

    struct RecordedClip: Identifiable {
        var id = UUID()
        let source: SourceVideo
        let start: Double
        var projectMedia: ProjectMedia?
        var edits = VideoEdits()

        var end: Double { start + source.bounds.duration }
        var title: String { source.url.deletingPathExtension().lastPathComponent }
    }

    private struct EditState {
        var picture: PodcastPicture?
        var layout = PodcastLayout()
        var video = VideoEdits()
        var placements: [VideoPlacement] = []
        var trackLayout: VideoTrackLayout?
        var recordings: [RecordedClip] = []
        var music: [MusicClip] = []
        var pauseThreshold: Double?
        var filter = VideoFilter.original

        var insertedRecordingIDs: Set<UUID> { Set(placements.compactMap(\.insertedRecordingID)) }
    }

    private struct SoundtrackPreview {
        let songID: URL
        let audition: MusicSource?
    }

    private struct UndoEntry {
        let edits: EditState
        let settings: PresetSettings?
        var presentationOnly = false
    }

    var projectID: UUID { captionJobID }
    var exportSourceDirectory: URL? { managedProject?.sourceDirectory ?? source?.url.deletingLastPathComponent() }
    var duration: Double { timeline?.duration ?? 0 }
    var stagedRecordings: [RecordedClip] {
        let inserted = edits.insertedRecordingIDs
        return edits.recordings.filter { !inserted.contains($0.id) }
    }
    var timelineExtent: Double { max(duration, stagedRecordings.map(\.end).max() ?? 0) }
    var isPreviewingRecording: Bool { previewedRecording != nil }
    var playbackEnd: Double { previewedRecording?.end ?? duration }
    var canPlay: Bool { !busy && (duration > 0 || !stagedRecordings.isEmpty) }
    var outputSizes: [OutputSize] {
        let standard = OutputSize.allCases.filter { $0 != .original }
        return openedOriginalRecording || size == .original ? [.original] + standard : standard
    }
    var outputDimensions: CGSize { size.dimensions(for: source?.originalOutputDimensions) }
    var previewDimensions: CGSize { previewedRecording?.source.originalOutputDimensions ?? outputDimensions }
    var visibleCaptions: [Caption] {
        captions.compactMap { caption in captionTimes[caption.id].map { (caption, $0) } }
            .sorted { $0.1 < $1.1 }.map { $0.0 }
    }
    var videoFilter: VideoFilter { edits.filter }
    var musicPreviewID: URL? { soundtrackPreview?.songID }
    var pauseCutMessage: String? {
        if requestedPauseThreshold != nil { return "Finding pauses…" }
        if let pauseCutError { return pauseCutError }
        guard edits.pauseThreshold != nil, let automaticTimeline else { return nil }
        return removedPausesMessage(automaticTimeline.shortenedBy)
    }
    var canDeleteTranscript: Bool { !busy && inspectorTab == .captions && !selectedCaptionIDs.isEmpty }
    var canApplyCaptions: Bool { !busy && !captionsApplied && !visibleCaptions.isEmpty }
    var canGenerateCaptions: Bool { !busy && !isFindingCaptions && (canAnalyzePrimary || !recordingsNeedingCaptions.isEmpty) }
    var isFindingCaptions: Bool { captionPreparation.isFinding || recordingCaptionPreparation.isFinding }
    var captionMessage: String? {
        if recordingCaptionPreparation.isFinding { return recordingCaptionPreparation.message }
        if captionPreparation.isFinding { return captionPreparation.message }
        if case .failed(let message) = captionPreparation { return message }
        if canGenerateCaptions { return nil }
        return recordingCaptionPreparation.message ?? captionPreparation.message
    }
    private var canAnalyzePrimary: Bool {
        switch captionPreparation {
        case .idle, .failed: return source?.audio != nil
        default: return false
        }
    }
    private var recordingsNeedingCaptions: [RecordedClip] {
        let insertedIDs = Set(timeline?.clips.compactMap(\.recordingID) ?? [])
        return edits.recordings.filter {
            insertedIDs.contains($0.id) && $0.source.audio != nil && !transcribedRecordings.contains($0.id)
        }
    }
    var podcastPicture: PodcastPicture? { edits.picture }
    var podcastLayout: PodcastLayout { edits.layout }
    var podcastSentenceLayout: SentenceLayout? {
        captionsApplied && captionStyle == .sentence ? SentenceLayout(size: outputDimensions) : nil
    }

    private static let podcastDragContext = CIContext(options: [.cacheIntermediates: false])

    func podcastDragImage(width: CGFloat) -> CGImage? {
        guard let layout = movingLayout, let podcast, podcastSentenceLayout != nil,
              let clip = timeline?.clip(at: currentTime), clip.recordingID == nil, width >= 2 else { return nil }
        let full = outputDimensions
        let width = min(640, width.rounded()), height = (width * full.height / full.width).rounded()
        let size = CGSize(width: width, height: height), sentence = SentenceLayout(size: size)
        let art = try? PodcastArt(size: size, avatar: podcast.avatar, background: edits.picture?.image, layout: layout, sentence: sentence)
        let bars = podcast.wave.bars(at: PodcastWave.frame(at: clip.source.start + currentTime - clip.start))
        guard let image = art?.image(bars: bars) else { return nil }
        if edits.filter == .original { return image }
        return Self.podcastDragContext.createCGImage(edits.filter.apply(to: CIImage(cgImage: image)), from: CGRect(origin: .zero, size: size))
    }

    var windowTitle: String {
        if showsProjects { return "Cut" }
        if let name = managedProject?.customName { return name }
        if let podcast { return edits.layout.projectTitle ?? podcast.voice }
        return source?.url.lastPathComponent ?? "Cut"
    }
    var defaultExportName: String {
        let automatic = podcastTitle ?? podcast?.voice ?? source?.url.deletingPathExtension().lastPathComponent
        let name = Self.fileName(managedProject?.customName) ?? Self.fileName(automatic) ?? "Video"
        return name + "-Cut"
    }
    /// "Episode 1: Title", for publishing.
    var podcastTitle: String? {
        let parts = [edits.layout.episode, edits.layout.title]
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }.filter { !$0.isEmpty }
        return podcast == nil || parts.isEmpty ? nil : parts.joined(separator: ": ")
    }
    var musicClips: [MusicClip] { edits.music.filter { $0.visible(in: duration) != nil } }
    var selectedMusicClip: MusicClip? {
        guard case .music(let id) = selection else { return nil }
        return musicClips.first { $0.id == id }
    }
    var canExport: Bool { !busy && duration > 0 && requestedPauseThreshold == nil }
    var canSplit: Bool {
        guard !busy, !isPreviewingRecording, let timeline else { return false }
        return edits.trackLayout == nil ? timeline.splitPoint(at: currentTime) != nil
            : timeline.blockSplitTime(at: currentTime) != nil
    }
    var canCombineClips: Bool { !busy && (timeline?.blocks.count ?? 0) > 1 }
    var prefersSeparateClips: Bool {
        guard let blocks = timeline?.blocks else { return false }
        if blocks.count == 1 { return blocks[0].isCombined }
        guard case .video(let segment) = selection else { return false }
        return blocks.contains { $0.segment == segment && $0.isCombined }
    }
    var canSeparateClips: Bool {
        !busy && (prefersSeparateClips || (selection == nil && timeline?.blocks.contains(where: \.isCombined) == true))
    }
    var canTrimPauses: Bool { !busy && duration > 0 && requestedPauseThreshold == nil }
    var canDelete: Bool { !busy && selection != nil }
    var canUndo: Bool { !busy && (hasContinuousChange || !undoStack.isEmpty) }
    var canRedo: Bool { !busy && !hasContinuousChange && !redoStack.isEmpty }

    init(projectStore: ProjectStore? = nil) {
        self.projectStore = projectStore
        showsProjects = projectStore != nil
        player.appliesMediaSelectionCriteriaAutomatically = false
        observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 30), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, !self.scrubbing, time.seconds.isFinite else { return }
                if let clip = self.previewedRecording {
                    self.currentTime = min(clip.end, max(clip.start, clip.start + time.seconds - clip.source.bounds.start))
                } else {
                    self.currentTime = max(0, time.seconds)
                }
            }
        }
        endObserver = NotificationCenter.default.publisher(for: .AVPlayerItemDidPlayToEndTime)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                    self.playbackEnded()
                }
            }
    }

    deinit {
        projectSaveTask?.cancel()
        projectThumbnailTask?.cancel()
        captionTask?.cancel()
        recordingCaptionTask?.cancel()
        recordingTasks.values.forEach { $0.cancel() }
        if let observer { player.removeTimeObserver(observer) }
    }

    func choose() {
        guard !busy else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie]
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Video"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    @discardableResult
    func open(_ url: URL, size: OutputSize? = nil, framing: Framing? = nil, autoCaptions: Bool = true,
              podcast draft: PodcastDraft? = nil) -> Bool {
        guard !busy, flushProject(force: !showsProjects), let resources = Bundle.main.resourceURL else { return false }
        busy = true
        error = nil
        status = "Opening video…"
        Task { [self] in
            do {
                let (video, project) = try await prepareProjectVideo(url, folder: draft == nil ? nil : .moviesDirectory)
                let scene = try await preparePodcast(draft, video: video, project: project)
                guard flushProject() else {
                    busy = false
                    status = ""
                    return
                }
                resetProjectEditor()
                managedProject = project
                source = video
                podcast = scene?.0
                edits.picture = scene?.1
                if scene != nil { edits.layout = .last }
                settingPresetOptions = true
                captionStyle = scene == nil ? .outline : .sentence
                let requestedSize = size ?? (RecordingFiles.isScreenRecording(url) ? .original : nil)
                openedOriginalRecording = requestedSize == .original
                if let requestedSize {
                    self.size = requestedSize
                } else if self.size == .original {
                    self.size = .fullHD
                }
                if let framing { self.framing = framing }
                settingPresetOptions = false
                inspectorTab = .captions
                refresh(resetPosition: true)
                showsProjects = false
                projectDirty = project != nil
                flushProject()
                preparePrimaryThumbnails(video)
                captionPreparation = autoCaptions ? .finding("Preparing captions…") : .idle
                status = ""
                busy = false
                if autoCaptions { findCaptions(for: video, resources: resources, job: captionJobID) }
            } catch {
                self.error = error.localizedDescription
                status = ""
                busy = false
                applyRequestedPauseCut()
            }
        }
        return true
    }

    func recordingPlacement() -> RecordingPlacement {
        pause()
        return RecordingPlacement(project: projectID, time: currentTime)
    }

    func importRecording(_ recording: RecordingResult, at placement: RecordingPlacement?) {
        guard !busy else { return }
        if let placement, placement.project != projectID {
            error = "The recording belongs to another project. It was saved as \(recording.url.lastPathComponent)."
            NSWorkspace.shared.activateFileViewerSelecting([recording.url])
            return
        }
        guard source != nil else {
            open(recording.url, size: recording.size ?? .original, framing: recording.size == nil ? .fit : .fill,
                 autoCaptions: false)
            return
        }
        let position = placement?.time ?? currentTime
        let job = projectID
        busy = true
        status = "Adding recording…"
        Task { [self] in
            defer {
                busy = false
                applyRequestedPauseCut()
            }
            do {
                let input = try await SourceVideo(url: recording.url)
                var video = input
                var media: ProjectMedia?
                if let projectStore, let managedProject {
                    let imported = try await projectStore.importVideo(recording.url, into: managedProject.id)
                    video = try await SourceVideo(url: projectStore.mediaURL(imported, in: managedProject.id))
                    media = imported
                }
                let clip = RecordedClip(source: video, start: min(timelineExtent, max(0, position)), projectMedia: media)
                var next = edits
                next.recordings.append(clip)
                guard commit(next) else { status = ""; return }
                select(.recording(clip.id))
                prepareRecordingThumbnails(clip, project: job)
            } catch {
                self.error = error.localizedDescription
                status = ""
            }
        }
    }

    private func prepareRecordingThumbnails(_ clip: RecordedClip, project: UUID) {
        recordingTasks[clip.id] = Task(priority: .utility) { [weak self] in
            let thumbnails = await clip.source.makeThumbnails()
            guard !Task.isCancelled, self?.projectID == project else { return }
            self?.recordingThumbnails[clip.id] = thumbnails
            self?.recordingTasks[clip.id] = nil
        }
    }

    var recordingTitles: [UUID: String] {
        Dictionary(uniqueKeysWithValues: edits.recordings.map { ($0.id, $0.title) })
    }

    func insertRecording(_ id: UUID, at position: Double) {
        guard !busy, position.isFinite, let timeline,
              let recording = stagedRecordings.first(where: { $0.id == id }) else { return }
        var next = edits
        next.placements.append(.insert(id, at: timeline.insertionPoint(at: position)))
        if let (material, track) = editableTrack() {
            var groups = material
            let time = track.insertionPosition(near: position)
            let group = VideoTrackLayout.Group(parts: [VideoSegment(source: recording.source.bounds, recordingID: id)], joined: false)
            if let (index, point) = track.materialPosition(at: time, in: groups) {
                VideoTrackLayout.Group.placing(group, in: &groups, at: index, point: point)
            } else {
                groups.append(group)
            }
            next.trackLayout = .arranged(groups)
        }
        guard commit(next), let inserted = self.timeline?.blocks.first(where: { $0.recordingID == id }) else { return }
        select(.video(inserted.segment))
        seek(to: inserted.start)
        captionSeek &+= 1
    }

    func moveVideo(_ segment: VideoSegment, near position: Double) {
        guard !busy, let timeline, let target = timeline.movePosition(for: segment, near: position) else { return }
        var next = edits
        if let (material, track) = editableTrack() {
            var groups = material
            guard let automaticTimeline, let range = track.blocks.first(where: { $0.segment == segment })?.material else { return }
            let parts = groups[range.group].partition(range)
            groups.replaceSubrange(range.group...range.group, with: [parts.before, parts.after].filter { !$0.parts.isEmpty })
            if let destination = timeline.block(at: target) {
                guard let point = automaticTimeline.projecting(groups).blocks.first(where: {
                    $0.segment == destination.segment
                })?.material else { return }
                VideoTrackLayout.Group.placing(parts.inside, in: &groups, at: point.group, point: point.start)
            } else {
                groups.append(parts.inside)
            }
            next.trackLayout = .arranged(groups)
        } else {
            next.placements.append(.move(segment, to: timeline.insertionPoint(at: target)))
        }
        guard commit(next), let moved = self.timeline?.blocks.first(where: { $0.segment == segment }) else { return }
        select(.video(moved.segment))
        seek(to: moved.start)
        captionSeek &+= 1
    }

    private func editableTrack() -> (groups: [VideoTrackLayout.Group], timeline: CutTimeline)? {
        guard let timeline, let automaticTimeline, let layout = edits.trackLayout else { return nil }
        if case .arranged(let groups) = layout { return (groups, timeline) }
        let original = CutTimeline(source: timeline.source, speech: [], minimumPause: nil)
        let parts = replayLegacyTrack(original, state: edits).clips.map(\.segment)
        let groups = [VideoTrackLayout.Group(parts: parts, joined: true)]
        return (groups, automaticTimeline.projecting(groups))
    }

    func generateCaptions() {
        guard canGenerateCaptions, let resources = Bundle.main.resourceURL else { return }
        let clips = recordingsNeedingCaptions
        if canAnalyzePrimary, let source { startPrimaryCaptions(for: source, resources: resources) }
        guard !clips.isEmpty else { return }
        let primaryTask = captionTask
        let project = captionJobID
        recordingCaptionPreparation = .finding("Preparing captions…")
        recordingCaptionTask = Task(priority: .utility) { [weak self] in
            await primaryTask?.value
            guard !Task.isCancelled, self?.projectID == project else { return }
            var failed = false
            for clip in clips {
                do {
                    let result = try await Analyzer.run(clip.source, resources: resources) { [weak self] message in
                        await self?.reportRecordingCaptionPreparation(message, project: project)
                    }
                    guard !Task.isCancelled, let self, projectID == project else { return }
                    transcribedRecordings.insert(clip.id)
                    if proofreader == nil { proofreader = result.proofreader }
                    captions += result.captions.map { word in
                        var caption = word
                        caption.recordingID = clip.id
                        return caption
                    }
                } catch {
                    guard !Task.isCancelled, self?.projectID == project else { return }
                    failed = true
                }
            }
            guard !Task.isCancelled, let self, projectID == project else { return }
            recordingCaptionTask = nil
            recordingCaptionPreparation = failed ? .unavailable("Could not generate captions for all clips.") : .ready
            updateTranscription()
            if captionsApplied { refresh() }
            scheduleProjectSave()
        }
    }

    private func reportRecordingCaptionPreparation(_ message: String, project: UUID) {
        guard project == projectID else { return }
        recordingCaptionPreparation = .finding(message)
    }

    private func startPrimaryCaptions(for source: SourceVideo, resources: URL) {
        captionPreparation = .finding("Preparing captions…")
        findCaptions(for: source, resources: resources, job: captionJobID)
    }

    private func findCaptions(for video: SourceVideo, resources: URL, job: UUID) {
        captionTask = Task(priority: .utility) { [weak self] in
            do {
                let result = try await Analyzer.run(video, resources: resources, speechReady: { [weak self] speech in
                    await self?.receiveSpeech(speech, job: job)
                }) { [weak self] message in
                    await self?.reportCaptionPreparation(message, job: job)
                }
                guard !Task.isCancelled, let self, captionJobID == job else { return }
                captionTask = nil
                proofreader = result.proofreader
                captions = result.captions + captions.filter { $0.recordingID != nil }
                captionsAligned = true
                updateTranscription()
                if captionsApplied { refresh() }
                captionPreparation =
                    result.speech.isEmpty ? .unavailable("No speech detected.")
                    : result.captions.isEmpty ? .unavailable("No captions were generated.") : .ready
                scheduleProjectSave()
            } catch {
                guard !Task.isCancelled, let self, captionJobID == job else { return }
                captionTask = nil
                captionPreparation = .failed("Could not generate captions. \(error.localizedDescription)")
                waitingForSpeech?.resume(throwing: error)
                waitingForSpeech = nil
                if requestedPauseThreshold != nil {
                    requestedPauseThreshold = nil
                    pauseCutError = "Could not detect pauses."
                }
            }
        }
    }

    /// Projects from earlier versions show words too early or too late. Text and edits stay as they are.
    private func alignSavedCaptions() {
        guard !captionsAligned, edits.video.deletions.isEmpty, let source, source.audio != nil,
              captions.contains(where: { $0.recordingID == nil }), let resources = Bundle.main.resourceURL else { return }
        let job = captionJobID
        captionTask = Task(priority: .utility) { [weak self] in
            let result = try? await Analyzer.run(source, resources: resources) { _ in }
            guard !Task.isCancelled, let self, captionJobID == job else { return }
            captionTask = nil
            // Words that were deleted in the meantime were cut at their old times.
            guard let result, !busy, edits.video.deletions.isEmpty,
                  let timed = Analyzer.retime(captions.filter { $0.recordingID == nil }, from: result.captions) else { return }
            captions = timed + captions.filter { $0.recordingID != nil }
            captionsAligned = true
            updateTranscription()
            if captionsApplied { refresh() }
            scheduleProjectSave()
        }
    }

    private func reportCaptionPreparation(_ message: String, job: UUID) {
        guard captionJobID == job else { return }
        captionPreparation = .finding(message)
    }

    private func receiveSpeech(_ speech: [Span], job: UUID) {
        guard captionJobID == job else { return }
        detectedSpeech = speech
        waitingForSpeech?.resume()
        waitingForSpeech = nil
        applyRequestedPauseCut()
        scheduleProjectSave()
    }

    func cutPauses() {
        cutPauses(resources: Bundle.main.resourceURL)
    }

    func cutPauses(resources: URL?) {
        guard canTrimPauses else { return }
        pauseCutError = nil
        if detectedSpeech == nil, canAnalyzePrimary, !recordingCaptionPreparation.isFinding, let source, let resources {
            startPrimaryCaptions(for: source, resources: resources)
        }
        guard detectedSpeech != nil || captionPreparation.isFinding else {
            pauseCutError = "Could not detect pauses."
            return
        }
        requestedPauseThreshold = minimumPause
        applyRequestedPauseCut()
    }

    private func applyRequestedPauseCut() {
        guard detectedSpeech != nil, let threshold = requestedPauseThreshold, !busy, !scrubbing else { return }
        requestedPauseThreshold = nil
        var next = edits
        applyPauseTrim(threshold, to: &next)
        if case .arranged(let current) = edits.trackLayout, case .arranged(let trimmed) = next.trackLayout,
           current == trimmed, edits.pauseThreshold == threshold { return }
        pauseCutError = commit(next) ? nil : "Could not trim pauses."
    }

    private func applyPauseTrim(_ threshold: Double?, to state: inout EditState) {
        state.pauseThreshold = threshold
        guard threshold != nil, let source else { return }
        let groups: [VideoTrackLayout.Group]
        if case .arranged(let arranged) = state.trackLayout {
            groups = arranged
        } else {
            let original = CutTimeline(source: source.bounds, speech: [], minimumPause: nil)
            groups = replayLegacyTrack(original, state: state).clips.map { .init(parts: [$0.segment], joined: false) }
        }
        state.trackLayout = .arranged(groups.flatMap { group in
            group.parts.map { .init(parts: [$0], joined: $0.recordingID == nil) }
        })
    }

    func applyCaptions() {
        guard canApplyCaptions else { return }
        captionsApplied = true
        if !refresh() { captionsApplied = false }
        scheduleProjectSave()
    }

    /// Takes the captions off the video. The words stay in the list, ready to be applied again.
    func removeCaptions() {
        guard !busy, captionsApplied else { return }
        captionsApplied = false
        if !refresh() { captionsApplied = true }
        scheduleProjectSave()
    }

    func setVideoFilter(_ filter: VideoFilter) {
        guard !busy, duration > 0, filter != edits.filter else { return }
        var next = edits
        next.filter = filter
        _ = commit(next, pausingPlayback: false)
    }

    private var presetSettings: PresetSettings {
        PresetSettings(size: size, framing: framing, captionStyle: captionStyle, captionsApplied: captionsApplied,
                       filter: edits.filter, minimumPause: minimumPause,
                       pauseThreshold: requestedPauseThreshold ?? edits.pauseThreshold)
    }

    func savePreset(named name: String) -> Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, duration > 0, !title.isEmpty else { return false }
        guard !presets.contains(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) else {
            error = "A preset with this name already exists."
            return false
        }
        let preset = CutPreset(name: title, settings: presetSettings, music: PresetMusic(musicClips, duration: duration))
        let updated = [preset] + presets
        do {
            UserDefaults.standard.set(try JSONEncoder().encode(updated), forKey: "editingPresets")
            presets = updated
            return true
        } catch {
            self.error = "Could not save the preset. \(error.localizedDescription)"
            return false
        }
    }

    func applyPreset(_ preset: CutPreset, resources: URL? = Bundle.main.resourceURL) {
        guard !busy, !scrubbing, duration > 0, let source else { return }
        stopMusicPreview()
        pause()
        busy = true
        status = "Applying preset…"
        Task {
            defer {
                status = ""
                busy = false
                applyRequestedPauseCut()
            }
            do {
                let settings = preset.settings
                if settings.pauseThreshold != nil, detectedSpeech == nil, source.audio != nil {
                    if canAnalyzePrimary, let resources { startPrimaryCaptions(for: source, resources: resources) }
                    guard captionPreparation.isFinding else { throw CutError.message("Could not detect pauses.") }
                    try await withCheckedThrowingContinuation { waitingForSpeech = $0 }
                }
                var next = edits
                applyPauseTrim(detectedSpeech == nil ? nil : settings.pauseThreshold, to: &next)
                let target = editedTimeline(CutTimeline(source: source.bounds, speech: detectedSpeech ?? [],
                                                       minimumPause: next.pauseThreshold), state: next)
                let music = try await preset.music.loadClips(duration: target.duration)
                let previous = presetSettings
                next.music = music
                next.filter = settings.filter
                setPresetOptions(settings)
                if commit(next, previousSettings: previous) {
                    requestedPauseThreshold = nil
                    pauseCutError = nil
                } else {
                    setPresetOptions(previous)
                }
            } catch {
                self.error = "Could not apply the preset. \(error.localizedDescription)"
            }
        }
    }

    private func setPresetOptions(_ settings: PresetSettings) {
        settingPresetOptions = true
        defer { settingPresetOptions = false }
        size = settings.size
        framing = settings.framing
        minimumPause = settings.minimumPause
        captionStyle = settings.captionStyle
        captionsApplied = settings.captionsApplied
    }

    @discardableResult
    private func refresh(resetPosition: Bool = false, applying candidate: EditState? = nil) -> Bool {
        guard let source else { return false }
        let state = candidate ?? edits
        let automatic = CutTimeline(source: source.bounds, speech: detectedSpeech ?? [],
                                    minimumPause: state.pauseThreshold)
        let updated = editedTimeline(automatic, state: state)
        let oldTime = currentTime
        let mapped = timeline?.clip(at: oldTime).flatMap { clip in
            updated.outputTime(for: clip.source.start + oldTime - clip.start, recordingID: clip.recordingID)
        }
        do {
            let audition = soundtrackPreview?.audition
            let edit = updated.duration > 0
                ? try makeEdit(source: source, timeline: updated, state: state, audition: audition) : nil
            if candidate != nil { edits = state }
            let wasPlaying = isPlaying
            timelineItem = edit?.playerItem()
            musicPlayback = edit?.audioMix
            automaticTimeline = automatic
            timeline = updated
            updateTranscription()
            if case .video(let segment) = selection, !updated.blocks.contains(where: { $0.segment == segment }) { selection = nil }
            if case .recording(let id) = selection, !stagedRecordings.contains(where: { $0.id == id }) { selection = nil }
            if case .music(let id) = selection, !musicClips.contains(where: { $0.id == id }) { selection = nil }
            if selection == .picture, edits.picture == nil { selection = nil }
            if selection == .voice, !hasVoice { selection = nil }
            if !resetPosition, let clip = previewedRecording, stagedRecordings.contains(where: { $0.id == clip.id }) {
                return true
            }
            previewedRecording = nil
            player.replaceCurrentItem(with: timelineItem)
            if edit == nil {
                currentTime = 0
                pause()
            } else {
                seek(to: resetPosition ? 0 : mapped ?? oldTime)
                if wasPlaying { player.play() }
            }
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    private func editedTimeline(_ automatic: CutTimeline, state: EditState) -> CutTimeline {
        switch state.trackLayout {
        case .none: replayLegacyTrack(automatic, state: state)
        case .combined: replayLegacyTrack(automatic, state: state).combined()
        case .arranged(let groups): automatic.projecting(groups)
        }
    }

    private func replayLegacyTrack(_ automatic: CutTimeline, state: EditState) -> CutTimeline {
        guard !state.placements.isEmpty else { return automatic.applying(state.video) }
        let recordings = Dictionary(uniqueKeysWithValues: state.recordings.map { ($0.id, $0) })
        // Keep deleted segments available as anchors while replaying placements.
        let placed = state.placements.reduce(automatic.applying(VideoEdits(splits: state.video.splits))) { timeline, placement in
            switch placement {
            case .insert(let id, let point):
                guard let clip = recordings[id] else { return timeline }
                let recording = CutTimeline(source: clip.source.bounds, speech: [], minimumPause: nil)
                    .applying(VideoEdits(splits: clip.edits.splits))
                return timeline.inserting(recording, id: id, at: point)
            case .move(let segment, let point):
                return timeline.moving(segment, to: point)
            }
        }
        return state.recordings.reduce(placed.deleting(state.video.deletions)) { timeline, clip in
            timeline.deleting(clip.edits.deletions, recordingID: clip.id)
        }
    }

    private func recordingSources(_ state: EditState) -> [UUID: SourceVideo] {
        let inserted = state.insertedRecordingIDs
        return Dictionary(uniqueKeysWithValues: state.recordings.filter { inserted.contains($0.id) }.map { ($0.id, $0.source) })
    }

    private func makeEdit(source: SourceVideo, timeline: CutTimeline, state: EditState,
                          audition: MusicSource? = nil) throws -> VideoEdit {
        let music = audition.map { MusicClip.fill($0, duration: timeline.duration) } ?? state.music
        return try VideoEdit(source: source, timeline: timeline, captions: captionsApplied ? captions : [],
                             size: size, framing: framing, music: music,
                             captionStyle: captionStyle, captionsApplied: captionsApplied, filter: state.filter, recordings: recordingSources(state),
                             podcast: podcast, picture: state.picture, layout: state.layout)
    }

    func setSelectedMusicVolume(_ volume: Double) {
        guard !busy, let selectedMusicClip, volume.isFinite,
              let index = edits.music.firstIndex(where: { $0.id == selectedMusicClip.id }) else { return }
        let volume = min(1, max(0, volume))
        guard edits.music[index].volume != volume else { return }
        recordChange(.musicVolume)
        edits.music[index].volume = volume
        exportedFiles = []
        scheduleProjectSave()
        guard soundtrackPreview?.audition == nil,
              let mix = musicPlayback?.mutableCopy() as? AVMutableAudioMix,
              let trackID = mix.inputParameters.first?.trackID else { return }
        mix.inputParameters[0] = VideoEdit.musicLevels(trackID: trackID, music: edits.music, duration: duration)
        musicPlayback = mix
        timelineItem?.audioMix = mix
    }

    func setTimelineZoom(_ factor: Double) {
        timelineZoom = Self.limitedTimelineZoom(factor)
        scheduleProjectSave()
    }

    static func limitedTimelineZoom(_ factor: Double) -> Double {
        min(16, max(1, factor))
    }

    func seek(to time: Double) {
        if isPreviewingRecording {
            pause()
            previewedRecording = nil
            player.replaceCurrentItem(with: timelineItem)
        }
        seekInPreview(to: time)
    }

    func seekOnTimeline(to time: Double) {
        if let clip = previewedRecording, (clip.start...clip.end).contains(time) {
            seekInPreview(to: time)
        } else if time >= duration,
                  let clip = stagedRecordings.last(where: { ($0.start...$0.end).contains(time) }) {
            previewRecording(clip, at: time)
        } else {
            seek(to: time)
        }
    }

    private func seekInPreview(to time: Double) {
        guard player.currentItem != nil else {
            currentTime = 0
            return
        }
        let clip = previewedRecording
        let start = clip?.start ?? 0
        let position = min(max(start, time), max(start, playbackEnd - 0.001))
        currentTime = position
        let mediaTime = position - start + (clip?.source.bounds.start ?? 0)
        player.seek(to: CMTime(seconds: mediaTime, preferredTimescale: 60_000),
                    toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func previewRecording(_ clip: RecordedClip, at time: Double) {
        if previewedRecording?.id != clip.id {
            pause()
            let item = AVPlayerItem(asset: clip.source.asset)
            item.forwardPlaybackEndTime = clip.source.bounds.timeRange.end
            previewedRecording = clip
            player.replaceCurrentItem(with: item)
        }
        seekInPreview(to: time)
    }

    func scrub(to time: Double) {
        guard timelineExtent > 0 else { return }
        if !scrubbing {
            leaveCaptionField()
            resumeAfterScrub = isPlaying
            pause()
            scrubbing = true
        }
        seekOnTimeline(to: time)
    }

    func finishScrubbing(at time: Double) {
        guard scrubbing else { return }
        seekOnTimeline(to: time)
        scrubbing = false
        if resumeAfterScrub && currentTime < playbackEnd - 0.05 { play() }
        resumeAfterScrub = false
        applyRequestedPauseCut()
    }

    private func updateTranscription() {
        captionTimes = timeline?.captionPositions(captions) ?? [:]
        let kept = Set(selectedCaptionIDs.filter { captionTimes[$0] != nil })
        if kept != selectedCaptionIDs { selectedCaptionIDs = kept }
        if let captionAnchor, captionTimes[captionAnchor] == nil { self.captionAnchor = nil }
    }

    func selectCaption(_ caption: Caption, extending: Bool) {
        guard let time = captionTimes[caption.id] else { return }
        leaveCaptionField()
        selection = nil
        let rows = extending ? visibleCaptions : []
        if let anchor = rows.firstIndex(where: { $0.id == captionAnchor }),
           let end = rows.firstIndex(where: { $0.id == caption.id }) {
            selectedCaptionIDs = Set(rows[min(anchor, end)...max(anchor, end)].map(\.id))
        } else {
            captionAnchor = caption.id
            selectedCaptionIDs = [caption.id]
        }
        pause()
        seek(to: time)
        captionSeek &+= 1
    }

    func deleteSelectedCaptions() {
        guard canDeleteTranscript else { return }
        deleteCaptions(selectedCaptionIDs)
    }

    func deleteCaptions(_ identifiers: Set<UUID>) {
        guard !busy, let timeline else { return }
        let rows = visibleCaptions
        guard let last = rows.lastIndex(where: { identifiers.contains($0.id) }) else { return }
        let affected = Set(rows.filter { identifiers.contains($0.id) }.map(\.recordingID))
        let ranges = timeline.deletionSpans(for: identifiers, in: captions)
        var next = edits
        next.video.deletions.append(contentsOf: ranges)
        if case .arranged(let groups) = next.trackLayout, !ranges.isEmpty {
            next.trackLayout = .arranged(groups.map { $0.deleting(ranges, recordingID: nil) }.filter { !$0.parts.isEmpty })
        }
        for index in next.recordings.indices where affected.contains(next.recordings[index].id) {
            let id = next.recordings[index].id
            let ranges = timeline.deletionSpans(for: identifiers, in: captions, recordingID: id)
            next.recordings[index].edits.deletions.append(contentsOf: ranges)
            if case .arranged(let groups) = next.trackLayout, !ranges.isEmpty {
                next.trackLayout = .arranged(groups.map { $0.deleting(ranges, recordingID: id) }.filter { !$0.parts.isEmpty })
            }
        }
        guard commit(next) else { return }
        if let nextCaption = rows.dropFirst(last + 1).first(where: { captionTimes[$0.id] != nil }) {
            selectCaption(nextCaption, extending: false)
        } else {
            leaveCaptionField()
            selectedCaptionIDs.removeAll()
            captionAnchor = nil
        }
    }

    func captionTime(_ caption: Caption) -> Double {
        captionTimes[caption.id] ?? caption.span.start
    }

    func select(_ selection: TimelineSelection) {
        leaveCaptionField()
        self.selection = selection
        selectedCaptionIDs.removeAll()
        captionAnchor = nil
        if case .recording(let id) = selection, let clip = stagedRecordings.first(where: { $0.id == id }) {
            pause()
            previewRecording(clip, at: clip.start)
            captionSeek &+= 1
        } else if isPreviewingRecording {
            seek(to: currentTime)
        }
        if case .music = selection { inspectorTab = .audio }
    }

    func deselectVideo() {
        if case .video = selection { selection = nil }
    }

    private func leaveCaptionField() {
        if let window = NSApp?.keyWindow, window.firstResponder is NSTextView {
            window.makeFirstResponder(nil)
        }
    }

    func split() {
        guard canSplit else { return }
        if let (material, track) = editableTrack() {
            var groups = material
            guard let time = track.blockSplitTime(at: currentTime),
                  let (index, point) = track.materialPosition(at: time, in: groups) else { return }
            let group = groups[index]
            groups.replaceSubrange(index...index, with: [group.slice(from: .init(part: 0), to: point),
                group.slice(from: point, to: .init(part: group.parts.count))])
            var next = edits
            next.trackLayout = .arranged(groups)
            if commit(next), let right = timeline?.block(at: time + 0.000001) {
                selection = .video(right.segment)
                seek(to: right.start)
            }
            return
        }
        guard let target = timeline?.splitTarget(at: currentTime) else { return }
        var next = edits
        if let id = target.clip.recordingID {
            guard let index = next.recordings.firstIndex(where: { $0.id == id }) else { return }
            next.recordings[index].edits.splits.append(target.time)
        } else {
            next.video.splits.append(target.time)
        }
        guard commit(next) else { return }
        if let clip = timeline?.clips.first(where: {
            $0.recordingID == target.clip.recordingID && abs($0.source.start - target.time) < 0.000001
        }) {
            selection = .video(clip.segment)
            seek(to: clip.start)
        }
    }

    func combineClips() {
        guard canCombineClips else { return }
        var next = edits
        if case .arranged(let groups) = edits.trackLayout {
            next.trackLayout = .arranged([.init(parts: groups.flatMap(\.parts), joined: true)])
        } else {
            next.trackLayout = .combined
        }
        if commitPresentation(next), let block = timeline?.blocks.first {
            select(.video(block.segment))
        }
    }

    func separateClips() {
        guard canSeparateClips, let timeline else { return }
        var next = edits
        switch edits.trackLayout {
        case .arranged(var groups):
            let selected: VideoSegment?
            if case .video(let segment) = selection, timeline.blocks.count > 1 { selected = segment }
            else { selected = nil }
            for block in timeline.blocks where block.isCombined && (selected == nil || selected == block.segment) {
                if let group = block.material?.group { groups[group].joined = false }
            }
            next.trackLayout = .arranged(groups)
        case .combined: next.trackLayout = nil
        case .none: return
        }
        if commitPresentation(next), case .video = selection { selection = nil }
    }

    private func applyPresentation(_ state: EditState) -> Bool {
        guard let timeline, let automaticTimeline else { return false }
        let updated: CutTimeline
        switch state.trackLayout {
        case .none: updated = timeline.separated()
        case .combined: updated = timeline.combined()
        case .arranged(let groups): updated = automaticTimeline.projecting(groups)
        }
        edits = state
        self.timeline = updated
        return true
    }

    private func commitPresentation(_ next: EditState) -> Bool {
        finishContinuousEdit()
        let previous = edits
        guard applyPresentation(next) else { return false }
        undoStack.append(UndoEntry(edits: previous, settings: nil, presentationOnly: true))
        redoStack.removeAll()
        scheduleProjectSave()
        return true
    }

    func deleteSelection() {
        guard !busy, let selection else { return }
        var next = edits
        switch selection {
        case .video(let segment):
            if case .combined = edits.trackLayout {
                next.trackLayout = .arranged([])
            } else if let (material, track) = editableTrack() {
                var groups = material
                guard let range = track.blocks.first(where: { $0.segment == segment })?.material else { return }
                let parts = groups[range.group].partition(range)
                groups.replaceSubrange(range.group...range.group, with: [parts.before, parts.after].filter { !$0.parts.isEmpty })
                next.trackLayout = .arranged(groups)
            } else if let id = segment.recordingID {
                guard let index = next.recordings.firstIndex(where: { $0.id == id }) else { return }
                next.recordings[index].edits.deletions.append(segment.source)
            } else {
                next.video.deletions.append(segment.source)
            }
        case .recording(let id):
            guard !next.insertedRecordingIDs.contains(id) else { return }
            next.recordings.removeAll { $0.id == id }
        case .music(let id):
            next.music.removeAll { $0.id == id }
        case .voice:
            guard let source else { return }
            next.video.deletions.append(source.bounds)
            if case .arranged(let groups) = next.trackLayout {
                next.trackLayout = .arranged(groups.map { $0.deleting([source.bounds], recordingID: nil) }
                    .filter { !$0.parts.isEmpty })
            }
        case .picture:
            next.picture = nil
        }
        if commit(next) { self.selection = nil }
    }

    func undo() {
        finishContinuousEdit()
        guard canUndo, let previous = undoStack.last else { return }
        let current = UndoEntry(edits: edits, settings: previous.settings == nil ? nil : presetSettings,
                                presentationOnly: previous.presentationOnly)
        guard restore(previous) else { return }
        undoStack.removeLast()
        redoStack.append(current)
        selection = nil
        scheduleProjectSave()
    }

    func redo() {
        finishContinuousEdit()
        guard canRedo, let next = redoStack.last else { return }
        let current = UndoEntry(edits: edits, settings: next.settings == nil ? nil : presetSettings,
                                presentationOnly: next.presentationOnly)
        guard restore(next) else { return }
        redoStack.removeLast()
        undoStack.append(current)
        selection = nil
        scheduleProjectSave()
    }

    private func restore(_ entry: UndoEntry) -> Bool {
        if entry.presentationOnly { return applyPresentation(entry.edits) }
        guard let settings = entry.settings else {
            let thresholdChanged = edits.pauseThreshold != entry.edits.pauseThreshold
            guard refresh(applying: entry.edits) else { return false }
            if thresholdChanged, let threshold = entry.edits.pauseThreshold {
                settingPresetOptions = true
                minimumPause = threshold
                settingPresetOptions = false
            }
            return true
        }
        let previous = presetSettings
        var target = entry.edits
        target.pauseThreshold = detectedSpeech == nil ? nil : settings.pauseThreshold
        setPresetOptions(settings)
        if refresh(applying: target) {
            requestedPauseThreshold = detectedSpeech == nil && captionPreparation.isFinding ? settings.pauseThreshold : nil
            pauseCutError = nil
            return true
        }
        setPresetOptions(previous)
        return false
    }

    func openMusicLibrary() {
        inspectorTab = .audio
    }

    func pauseForMusicAudition() { pause() }

    func addMusic(_ song: LibrarySong, to project: UUID) async throws {
        let unavailable = "The timeline changed. Try adding the track again."
        guard !busy, projectID == project, duration > 0 else { throw CutError.message(unavailable) }
        let music = try await MusicSource(song: song, preserveForEditing: true)
        guard !busy, projectID == project, duration > 0 else { throw CutError.message(unavailable) }
        var next = edits
        next.music = MusicClip.fill(music, duration: duration)
        guard let first = next.music.first, commit(next) else {
            let reason = error ?? "Could not add the track to the timeline."
            error = nil
            throw CutError.message(reason)
        }
        select(.music(first.id))
    }

    /// Puts a voice recording on the music track, in the free space closest to the playhead.
    func addVoice(_ file: URL) async throws {
        let project = projectID
        guard !busy, duration > 0 else { return }
        let song = LibrarySong(title: file.deletingPathExtension().lastPathComponent, artist: "", style: "Voice",
                               source: nil, license: nil, url: file)
        let voice = try await MusicSource(song: song, preserveForEditing: true)
        guard !busy, projectID == project, duration > 0 else { return }
        let clip = MusicClip(music: voice, start: currentTime, length: voice.duration, volume: 1)
        guard let placed = clip.moved(near: currentTime, in: duration, on: edits.music) else {
            throw CutError.message("There is no free space on the music track. Move or delete some music, then try again.")
        }
        var next = edits
        next.music.append(placed)
        guard commit(next) else {
            let reason = error ?? "Could not add the voice to the timeline."
            error = nil
            throw CutError.message(reason)
        }
        select(.music(placed.id))
    }

    /// The voice of a podcast is the sound of its main video.
    var hasVoice: Bool { podcast != nil && timeline?.clips.contains { $0.recordingID == nil } == true }

    func choosePicture() {
        guard !busy, podcast != nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.prompt = "Add Picture"
        if panel.runModal() == .OK, let file = panel.url { setPicture(file) }
    }

    /// Puts a picture behind the avatar for the whole podcast.
    func setPicture(_ file: URL) {
        guard !busy, podcast != nil else { return }
        do {
            var next = edits
            next.picture = try makePicture(file, project: managedProject)
            if commit(next, pausingPlayback: false) { selection = .picture }
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func makePicture(_ file: URL, project: ManagedProject?) throws -> PodcastPicture {
        guard let image = PodcastArt.load(file) else { throw CutError.message("Cut could not open this picture.") }
        let media = try project.flatMap { project in try projectStore?.copyMedia(file, into: project.id) }
        return PodcastPicture(title: file.deletingPathExtension().lastPathComponent, image: image, media: media)
    }

    /// Moves or resizes the avatar, or changes the template.
    func setPodcastLayout(_ layout: PodcastLayout) {
        movingLayout = nil
        guard !busy, podcast != nil, layout != edits.layout else { return }
        var next = edits
        next.layout = layout
        if commit(next, pausingPlayback: false) { PodcastLayout.last = layout }
    }

    func setPodcastText(episode: String? = nil, title: String? = nil) {
        guard !busy, podcast != nil else { return }
        var layout = edits.layout
        if let episode { layout.episode = episode }
        if let title { layout.title = title }
        guard layout != edits.layout else { return }
        recordChange(title == nil ? .podcastEpisode : .podcastTitle)
        edits.layout = layout
        PodcastLayout.last = edits.layout
        exportedFiles = []
        schedulePreview()
        scheduleProjectSave()
    }

    func chooseVoice() {
        guard !busy, podcast != nil else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.audio]
        panel.prompt = "Use Voice"
        panel.directoryURL = VoiceStore.local.output
        if panel.runModal() == .OK, let file = panel.url { replaceVoice(with: file) }
    }

    /// Starts again with another recording. The avatar, picture, music and settings stay.
    func replaceVoice(with file: URL) {
        guard !busy, let old = podcast, let resources = Bundle.main.resourceURL else { return }
        finishContinuousEdit()
        stopMusicPreview()
        pause()
        busy = true
        status = "Preparing voice…"
        Task { [self] in
            defer {
                status = ""
                busy = false
            }
            do {
                let recorded = try await PodcastDraft.makeVideo(audio: file, size: size) { _ in }
                let video: SourceVideo
                if let projectStore, let project = managedProject {
                    defer { try? FileManager.default.removeItem(at: recorded.deletingLastPathComponent()) }
                    let media = try await projectStore.importVideo(recorded, into: project.id)
                    video = try await SourceVideo(url: projectStore.mediaURL(media, in: project.id))
                    managedProject?.primary = media
                } else {
                    video = try await SourceVideo(url: recorded)
                }
                let wave = try await Task.detached { try await PodcastWave(audio: video.url) }.value
                captionTask?.cancel()
                recordingCaptionTask?.cancel()
                thumbnailTask?.cancel()
                projectThumbnailTask?.cancel()
                recordingCaptionPreparation = .idle
                captionJobID = UUID()
                podcast = PodcastScene(voice: file.deletingPathExtension().lastPathComponent, avatar: old.avatar,
                                       avatarMedia: old.avatarMedia, wave: wave)
                source = video
                edits.video = VideoEdits()
                edits.placements = []
                edits.trackLayout = nil
                edits.pauseThreshold = nil
                undoStack = []
                redoStack = []
                exportedFiles = []
                selection = nil
                detectedSpeech = nil
                requestedPauseThreshold = nil
                pauseCutError = nil
                captions.removeAll { $0.recordingID == nil }
                refresh(resetPosition: true)
                scheduleProjectSave()
                preparePrimaryThumbnails(video)
                startPrimaryCaptions(for: video, resources: resources)
            } catch {
                self.error = "Could not use this voice. \(error.localizedDescription)"
            }
        }
    }

    private func preparePodcast(_ draft: PodcastDraft?, video: SourceVideo,
                                project: ManagedProject?) async throws -> (PodcastScene, PodcastPicture?)? {
        guard let draft else { return nil }
        let wave = try await Task.detached { try await PodcastWave(audio: video.url) }.value
        let media = try project.flatMap { project in
            try draft.avatar.flatMap { try projectStore?.copyMedia($0, into: project.id) }
        }
        let picture = try draft.picture.map { try makePicture($0, project: project) }
        if project != nil { try? FileManager.default.removeItem(at: draft.video.deletingLastPathComponent()) }
        return (PodcastScene(voice: draft.voice, avatar: draft.avatar.flatMap(PodcastArt.loadAvatar), avatarMedia: media, wave: wave), picture)
    }

    func previewMusicMove(_ clip: MusicClip, near position: Double) -> MusicClip {
        clip.moved(near: position, in: duration, on: edits.music) ?? clip
    }

    func moveMusic(_ id: UUID, near position: Double) {
        guard !busy, let index = edits.music.firstIndex(where: { $0.id == id }) else { return }
        let original = edits.music[index]
        let clip = previewMusicMove(original, near: position)
        guard abs(original.start - clip.start) > 0.000001 else {
            select(.music(id))
            return
        }
        var next = edits
        next.music[index] = clip
        if commit(next) { select(.music(id)) }
    }

    private func commit(_ next: EditState, pausingPlayback: Bool = true, previousSettings: PresetSettings? = nil) -> Bool {
        finishContinuousEdit()
        if pausingPlayback { pause() }
        let previous = edits
        guard refresh(applying: next) else { return false }
        undoStack.append(UndoEntry(edits: previous, settings: previousSettings))
        redoStack = []
        exportedFiles = []
        status = ""
        scheduleProjectSave()
        return true
    }

    func setContinuousEdit(_ field: ContinuousEdit, editing: Bool) {
        if editing {
            guard continuousEdit != field else { return }
            finishContinuousEdit()
            continuousEdit = field
        } else if continuousEdit == field {
            finishContinuousEdit()
            continuousEdit = nil
        }
    }

    private func recordChange(_ field: ContinuousEdit) {
        if continuousEdit == field {
            if beforeContinuousEdit == nil { beforeContinuousEdit = edits }
        } else {
            finishContinuousEdit()
            undoStack.append(UndoEntry(edits: edits, settings: nil))
            redoStack.removeAll()
        }
    }

    private var hasContinuousChange: Bool {
        guard let beforeContinuousEdit else { return false }
        return beforeContinuousEdit.layout != edits.layout
            || !beforeContinuousEdit.music.map(\.volume).elementsEqual(edits.music.map(\.volume))
    }

    private func finishContinuousEdit() {
        if let beforeContinuousEdit, hasContinuousChange {
            undoStack.append(UndoEntry(edits: beforeContinuousEdit, settings: nil))
            redoStack.removeAll()
        }
        beforeContinuousEdit = nil
    }

    func listenToMusicInVideo(_ music: MusicSource) {
        guard !busy, duration > 0 else { return }
        if isPreviewingRecording { seek(to: currentTime) }
        let songID = music.song.id
        let placed = musicClips.filter { $0.music.song.id == songID }
        let selected = selectedMusicClip.flatMap { $0.music.song.id == songID ? $0 : nil }
        let clip = selected ?? placed.first(where: { $0.start <= currentTime && currentTime < $0.end }) ?? placed.first
        let previous = soundtrackPreview
        soundtrackPreview = SoundtrackPreview(songID: songID, audition: clip == nil ? music : nil)
        if (clip == nil || previous?.audition != nil) && !refresh() {
            soundtrackPreview = previous
            return
        }
        if let span = clip?.visible(in: duration) {
            let remaining = min(0.05, span.duration / 4)
            if currentTime < span.start || currentTime >= span.end - remaining { seek(to: span.start) }
        }
        if !isPlaying { togglePlayback() }
    }

    func stopMusicPreview() {
        guard let preview = soundtrackPreview else { return }
        pause()
        soundtrackPreview = nil
        if preview.audition != nil { refresh() }
    }

    func togglePlayback() {
        guard canPlay else { return }
        if isPlaying { pause(); return }
        if let clip = previewedRecording {
            if currentTime >= clip.end - min(0.05, clip.source.bounds.duration / 2) {
                seekInPreview(to: clip.start)
            }
        } else if currentTime >= duration - 0.05 {
            if let clip = recordingAfterTimeline {
                previewRecording(clip, at: clip.start)
                captionSeek &+= 1
            } else if duration > 0 {
                seek(to: 0)
            } else if let clip = stagedRecordings.last {
                previewRecording(clip, at: clip.start)
                captionSeek &+= 1
            }
        }
        play()
    }

    private var recordingAfterTimeline: RecordedClip? {
        stagedRecordings.last { abs($0.start - duration) < 0.05 && $0.end > duration }
    }

    private func playbackEnded() {
        if let clip = previewedRecording {
            currentTime = clip.end
        } else if isPlaying, let clip = recordingAfterTimeline {
            previewRecording(clip, at: clip.start)
            captionSeek &+= 1
            play()
            return
        }
        isPlaying = false
    }

    private func play() {
        guard player.currentItem != nil else { return }
        player.play()
        isPlaying = true
    }

    private func pause() {
        player.pause()
        isPlaying = false
    }

    func updateText(_ text: String, of id: UUID) {
        guard let index = captions.firstIndex(where: { $0.id == id }), let proofreader else { return }
        var caption = captions[index]
        let normalized = text.precomposedStringWithCanonicalMapping
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        let punctuation = Caption.trailingMarks(in: trimmed)
        caption.text = punctuation.isEmpty ? normalized : String(trimmed.dropLast(punctuation.count))
        if !punctuation.isEmpty { caption.trailingPunctuation = punctuation }
        let checked = proofreader.review(caption, considerConfidence: false)
        let correction = checked.text != caption.text.trimmingCharacters(in: .whitespacesAndNewlines)
        caption.needsReview = checked.needsReview || correction
        caption.suggestions = checked.suggestions
        if correction { caption.suggestions.insert(checked.text, at: 0) }
        captions[index] = caption
        updateTranscription()
        schedulePreview()
        scheduleProjectSave()
    }

    func finishEditing(_ id: UUID) {
        guard let index = captions.firstIndex(where: { $0.id == id }), let proofreader else { return }
        captions[index] = proofreader.review(captions[index], considerConfidence: false)
        updateTranscription()
        schedulePreview()
        scheduleProjectSave()
    }

    private func schedulePreview() {
        previewRefresh?.cancel()
        previewRefresh = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            refresh()
        }
    }

    func export(_ jobs: [VideoExportJob], onComplete: (([URL]) -> Void)? = nil) {
        guard canExport, !jobs.isEmpty, let source, let timeline else { return }
        let originals = Set(([source] + edits.recordings.map(\.source)).map { $0.url.standardizedFileURL.resolvingSymlinksInPath() })
        guard jobs.allSatisfy({ !originals.contains($0.url.standardizedFileURL.resolvingSymlinksInPath()) }) else {
            error = "Choose a different filename to keep the original video."
            return
        }
        let state = edits
        let exportHasCaptions = captionsApplied
        let exportCaptions = exportHasCaptions ? captions : []
        let exportStyle = captionStyle
        let exportFraming = framing
        pause()
        busy = true
        exportProgress = 0
        exportedFiles = []
        exportedCovers = nil
        let exportID = UUID()
        pendingExportID = exportID
        let scene = podcast, folder = coverFolder, project = projectID
        exportTask = Task { [self] in
            var completed: [URL] = []
            var failures: [String] = []
            var tagFailures: [String] = []
            for (index, job) in jobs.enumerated() {
                guard !Task.isCancelled else { break }
                status = jobs.count == 1 ? "Exporting video…" : "Exporting \(index + 1) of \(jobs.count)…"
                do {
                    let edit = try VideoEdit(source: source, timeline: timeline, captions: exportCaptions,
                                             size: job.size, framing: exportFraming, music: state.music,
                                             captionStyle: exportStyle, captionsApplied: exportHasCaptions, filter: state.filter, recordings: recordingSources(state),
                                             podcast: podcast, picture: state.picture, layout: state.layout)
                    try await edit.export(to: job.url, replaceExisting: false) { [weak self] fraction in
                        let progress = (Double(index) + fraction) / Double(jobs.count)
                        await self?.reportExport(progress, for: exportID)
                    }
                    completed.append(job.url)
                    do { try job.saveFinderTags() }
                    catch { tagFailures.append(job.url.lastPathComponent) }
                    if completed.count == 1 { lastExportFolder = job.url.deletingLastPathComponent() }
                    recordProjectExports([job.url].compactMap(ProjectExport.init), for: project)
                } catch {
                    if Task.isCancelled { break }
                    failures.append("\(job.size.menuLabel(for: source.originalOutputDimensions)) — \(error.localizedDescription)")
                }
                reportExport(Double(index + 1) / Double(jobs.count), for: exportID)
            }
            var coverFailure: String?
            if !Task.isCancelled, let scene, let first = completed.first {
                let name = Self.fileName(managedProject?.customName ?? podcastTitle) ?? first.deletingPathExtension().lastPathComponent
                let (covers, exports) = await Task.detached {
                    var exports: [ProjectExport] = []
                    let covers = Result {
                        try PodcastCovers.save(scene, picture: state.picture?.image, layout: state.layout, name: name, in: folder) {
                            if let file = ProjectExport($0) { exports.append(file) }
                        }
                    }
                    return (covers, exports)
                }.value
                recordProjectExports(exports, for: project)
                switch covers {
                case .success(let saved): exportedCovers = saved
                case .failure(let error): coverFailure = "Could not save the podcast covers in Downloads. \(error.localizedDescription)"
                }
            }
            exportTask = nil
            pendingExportID = nil
            exportProgress = nil
            busy = false
            applyRequestedPauseCut()
            exportedFiles = completed
            if Task.isCancelled {
                status = "Export canceled."
                return
            }
            status = completed.isEmpty ? "" : completed.count == 1 ? "Video exported." : "\(completed.count) videos exported."
            if exportedCovers != nil { status += " Covers are in Downloads." }
            if !failures.isEmpty {
                let message = jobs.count == 1 ? "Export failed." : "Could not export all sizes."
                let note = "\(message)\n\(failures.joined(separator: "\n"))"
                error = error.map { $0 + "\n" + note } ?? note
            }
            if !tagFailures.isEmpty {
                let note = "Could not save Finder tags for \(tagFailures.joined(separator: ", "))."
                error = error.map { $0 + "\n" + note } ?? note
            }
            if let coverFailure { error = error.map { $0 + "\n" + coverFailure } ?? coverFailure }
            if let onComplete { onComplete(completed) }
            else { revealExport() }
        }
    }

    func cancelExport() { exportTask?.cancel() }

    var hasBackgroundWork: Bool { exportTask != nil || captionTask != nil || recordingCaptionTask != nil }

    /// Ends the export and the speech recognition, and waits until their temporary files are gone.
    func stopBackgroundWork() async {
        let tasks = [exportTask, captionTask, recordingCaptionTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        for task in tasks { await task.value }
    }

    func recordProjectExports(_ exports: [ProjectExport], for project: UUID) {
        guard projectID == project, let managedProject, !exports.isEmpty else { return }
        let paths = Set(exports.map(\.url))
        self.managedProject?.exports = (managedProject.exports ?? []).filter { !paths.contains($0.url) } + exports
        projectDirty = true
        flushProject()
    }

    private func reportExport(_ fraction: Double, for id: UUID) {
        guard pendingExportID == id, fraction.isFinite else { return }
        exportProgress = max(exportProgress ?? 0, min(1, fraction))
    }

    /// A title without the characters that a file name cannot have.
    private static func fileName(_ title: String?) -> String? {
        let words = (title ?? "").components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: " ").split(separator: " ").joined(separator: " ")
        let name = String(words.prefix(80)).trimmingCharacters(in: CharacterSet(charactersIn: " ."))
        return name.isEmpty ? nil : name
    }

    func revealExport() {
        if !exportedFiles.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(exportedFiles) }
    }
}

extension EditorModel {
    func reloadProjects() {
        guard let projectStore else { return }
        do { projects = try projectStore.list() }
        catch { self.error = "Could not load projects. \(error.localizedDescription)" }
    }

    func renameProject(_ id: UUID, to name: String) {
        guard showsProjects, !busy, let projectStore else { return }
        do {
            let customName = try projectStore.rename(id, to: name)
            if managedProject?.id == id { managedProject?.customName = customName }
            reloadProjects()
        } catch { self.error = "Could not rename the project. \(error.localizedDescription)" }
    }

    func duplicateProject(_ id: UUID) async -> UUID? {
        guard showsProjects, !busy, let projectStore else { return nil }
        busy = true
        status = "Duplicating project…"
        defer {
            duplicatingProject = nil
            busy = false
            status = ""
            applyRequestedPauseCut()
            if projectDirty, !projectSaveFailed { scheduleProjectSave() }
        }
        if managedProject?.id == id {
            await projectThumbnailTask?.value
            guard flushProject() else { return nil }
        }
        duplicatingProject = id
        do {
            let copy = try await Task.detached(priority: .utility) { try projectStore.duplicate(id) }.value
            reloadProjects()
            return copy
        } catch {
            self.error = "Could not duplicate the project. \(error.localizedDescription)"
            return nil
        }
    }

    func projectDeletion(_ id: UUID) -> ProjectDeletion? {
        guard showsProjects, !busy, let projectStore else { return nil }
        do { return try projectStore.deletion(for: id) }
        catch {
            self.error = "Could not prepare the project for Trash. \(error.localizedDescription)"
            return nil
        }
    }

    func deleteProject(_ deletion: ProjectDeletion) {
        guard showsProjects, !busy, let projectStore else { return }
        if managedProject?.id == deletion.id { resetProjectEditor() }
        do { try projectStore.delete(deletion) }
        catch { self.error = "Could not move everything to the Trash.\n\(error.localizedDescription)" }
        reloadProjects()
    }

    func showProjectBrowser() {
        guard projectStore != nil, !busy else { return }
        pause()
        stopMusicPreview()
        guard flushProject(force: !showsProjects) else { return }
        showsProjects = true
        reloadProjects()
    }

    @discardableResult
    func newProject() -> Bool {
        guard !busy, flushProject(force: !showsProjects) else { return false }
        resetProjectEditor()
        inspectorTab = .video
        showsProjects = false
        return true
    }

    func openProject(_ id: UUID) {
        guard !busy, let projectStore, flushProject(force: !showsProjects) else { return }
        if managedProject?.id == id {
            showsProjects = false
            return
        }
        busy = true
        status = "Opening project…"
        Task { [self] in
            defer {
                status = ""
                busy = false
                applyRequestedPauseCut()
            }
            do {
                let snapshot = try projectStore.load(id)
                let video = try await SourceVideo(url: projectStore.mediaURL(snapshot.primary, in: id))
                var recordings: [RecordedClip] = []
                for saved in snapshot.recordings {
                    let clip = try await SourceVideo(url: projectStore.mediaURL(saved.media, in: id))
                    recordings.append(RecordedClip(id: saved.id, source: clip, start: saved.start,
                                                   projectMedia: saved.media, edits: saved.edits))
                }
                var audioSources: [UUID: MusicSource] = [:]
                var audioMedia: [URL: ProjectMedia] = [:]
                var music: [MusicClip] = []
                for saved in snapshot.music {
                    let audio: MusicSource
                    if let previous = audioSources[saved.media.id] {
                        audio = previous
                    } else {
                        let file = try projectStore.mediaURL(saved.media, in: id)
                        audio = try await MusicSource(song: saved.song, file: file)
                        audioSources[saved.media.id] = audio
                        audioMedia[file] = saved.media
                    }
                    music.append(MusicClip(id: saved.id, music: audio, start: saved.start,
                                           length: saved.length, volume: saved.volume))
                }
                var scene: PodcastScene?
                var picture: PodcastPicture?
                if let saved = snapshot.podcast {
                    let wave = try await Task.detached { try await PodcastWave(audio: video.url) }.value
                    let avatar = try saved.avatar.flatMap { PodcastArt.loadAvatar(try projectStore.mediaURL($0, in: id)) }
                    scene = PodcastScene(voice: saved.voice, avatar: avatar, avatarMedia: saved.avatar, wave: wave)
                    picture = try saved.picture.flatMap { media in
                        PodcastArt.load(try projectStore.mediaURL(media, in: id)).map {
                            PodcastPicture(title: saved.pictureTitle ?? "Picture", image: $0, media: media)
                        }
                    }
                }
                guard flushProject() else { return }
                resetProjectEditor()
                podcast = scene
                managedProject = ManagedProject(id: id, name: snapshot.name, primary: snapshot.primary,
                                                sourceDirectory: snapshot.sourceDirectory, customName: snapshot.customName,
                                                exports: snapshot.exports)
                projectMusic = audioMedia
                source = video
                setPresetOptions(snapshot.settings)
                openedOriginalRecording = snapshot.originalRecording
                detectedSpeech = snapshot.speech
                captions = snapshot.captions
                captionsAligned = snapshot.captionsAligned ?? false
                transcribedRecordings = snapshot.transcribedRecordings
                if !captions.isEmpty, let dictionary = Bundle.main.resourceURL?.appendingPathComponent("vi.dic") {
                    proofreader = try? VietnameseProofreader(dictionary: dictionary)
                }
                if snapshot.primaryCaptionReady {
                    captionPreparation = captions.contains { $0.recordingID == nil }
                        ? .ready : .unavailable("No captions were generated.")
                }
                timelineZoom = Self.limitedTimelineZoom(snapshot.timelineZoom)
                lastExportFolder = snapshot.exportFolder
                inspectorTab = .video
                edits = EditState(picture: picture, layout: snapshot.podcast?.layout ?? PodcastLayout(), video: snapshot.video,
                                  placements: snapshot.placements, trackLayout: snapshot.trackLayout, recordings: recordings,
                                  music: music, pauseThreshold: snapshot.appliedPauseThreshold,
                                  filter: snapshot.settings.filter)
                guard refresh(resetPosition: true) else { return }
                seekOnTimeline(to: snapshot.playhead)
                showsProjects = false
                alignSavedCaptions()
                preparePrimaryThumbnails(video)
                for clip in recordings { prepareRecordingThumbnails(clip, project: projectID) }
            } catch {
                self.error = "Could not open the project. \(error.localizedDescription)"
            }
        }
    }

    private func resetProjectEditor() {
        pause()
        previewRefresh?.cancel()
        thumbnailTask?.cancel()
        projectThumbnailTask?.cancel()
        recordingTasks.values.forEach { $0.cancel() }
        recordingTasks.removeAll()
        captionTask?.cancel()
        captionTask = nil
        recordingCaptionTask?.cancel()
        recordingCaptionTask = nil
        captionJobID = UUID()
        projectSaveTask?.cancel()
        projectSaveTask = nil
        projectDirty = false
        projectSaveFailed = false
        managedProject = nil
        savedPodcastThumbnail = nil
        projectMusic.removeAll()
        player.replaceCurrentItem(with: nil)
        source = nil
        podcast = nil
        captionsAligned = false
        movingLayout = nil
        continuousEdit = nil
        beforeContinuousEdit = nil
        timelineItem = nil
        musicPlayback = nil
        previewedRecording = nil
        soundtrackPreview = nil
        scrubbing = false
        resumeAfterScrub = false
        timeline = nil
        automaticTimeline = nil
        edits = EditState()
        undoStack.removeAll()
        redoStack.removeAll()
        selection = nil
        thumbnails.removeAll()
        recordingThumbnails.removeAll()
        proofreader = nil
        detectedSpeech = nil
        requestedPauseThreshold = nil
        pauseCutError = nil
        captions.removeAll()
        captionTimes.removeAll()
        selectedCaptionIDs.removeAll()
        captionAnchor = nil
        captionPreparation = .idle
        recordingCaptionPreparation = .idle
        transcribedRecordings.removeAll()
        captionsApplied = false
        currentTime = 0
        timelineZoom = 1
        exportedFiles.removeAll()
        exportedCovers = nil
        lastExportFolder = nil
        status = ""
    }

    private func prepareProjectVideo(_ url: URL, folder: URL? = nil) async throws -> (SourceVideo, ManagedProject?) {
        let input = try await SourceVideo(url: url)
        guard let projectStore else { return (input, nil) }
        let id = UUID()
        let primary = try await projectStore.importVideo(url, into: id)
        let project = ManagedProject(id: id, name: url.deletingPathExtension().lastPathComponent, primary: primary,
                                     sourceDirectory: folder ?? url.deletingLastPathComponent())
        return (try await SourceVideo(url: projectStore.mediaURL(primary, in: id)), project)
    }

    private func preparePrimaryThumbnails(_ video: SourceVideo) {
        if let podcast {
            updatePodcastThumbnail()
            thumbnailTask = Task(priority: .utility) { [weak self] in
                let (images, templates) = await Task.detached { (podcast.thumbnails(), podcast.templatePictures()) }.value
                guard !Task.isCancelled, let self else { return }
                templatePictures = templates
                thumbnails = images
            }
            return
        }
        if let project = managedProject?.id, let projectStore, !projectStore.hasThumbnail(for: project) {
            projectThumbnailTask = Task(priority: .utility) { [weak self] in
                guard let image = await video.makeProjectThumbnail(), !Task.isCancelled,
                      self?.managedProject?.id == project else { return }
                projectStore.writeThumbnail(image, for: project)
                if self?.showsProjects == true { self?.reloadProjects() }
            }
        }
        thumbnailTask = Task(priority: .utility) { [weak self] in
            let images = await video.makeThumbnails()
            guard !Task.isCancelled else { return }
            self?.thumbnails = images
        }
    }

    private func updatePodcastThumbnail() {
        guard let podcast, let projectStore, let project = managedProject else { return }
        let shape = outputDimensions
        let size = CGSize(width: 480, height: (480 * shape.height / shape.width).rounded())
        let key = (edits.layout, size, edits.picture?.media?.id, project.primary.id)
        if let savedPodcastThumbnail, savedPodcastThumbnail == key { return }
        let art = try? PodcastArt(size: size, avatar: podcast.avatar, background: edits.picture?.image, layout: edits.layout)
        let bars = podcast.wave.bars(at: PodcastWave.frame(at: min(5, podcast.wave.duration / 2)))
        if let image = art?.image(bars: bars), projectStore.writeThumbnail(image, for: project.id, replacing: true) {
            savedPodcastThumbnail = key
        }
    }

    private func refreshProjectOptions() {
        guard !settingPresetOptions else { return }
        refresh()
        scheduleProjectSave()
    }

    private func scheduleProjectSave() {
        guard let project = managedProject else { return }
        projectDirty = true
        // A recursive clone must see a stable directory until the new project is published.
        guard project.id != duplicatingProject else { return }
        projectSaveTask?.cancel()
        projectSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            guard !Task.isCancelled else { return }
            self?.flushProject()
        }
    }

    @discardableResult
    func flushProject(force: Bool = false) -> Bool {
        projectSaveTask?.cancel()
        projectSaveTask = nil
        guard let projectStore, let project = managedProject, projectDirty || force else { return true }
        do {
            let recordings = try edits.recordings.map { clip in
                guard let media = clip.projectMedia else { throw CutError.message("A recording is missing.") }
                return ProjectSnapshot.Recording(id: clip.id, media: media, start: clip.start, edits: clip.edits)
            }
            let music = try edits.music.map { clip in
                let url = clip.music.asset.url
                let media = try projectMusic[url] ?? projectStore.copyMedia(url, into: project.id)
                projectMusic[url] = media
                return ProjectSnapshot.Audio(id: clip.id, media: media, song: clip.music.song, start: clip.start,
                                             length: clip.length, volume: clip.volume)
            }
            let primaryReady: Bool
            switch captionPreparation {
            case .ready: primaryReady = true
            case .unavailable: primaryReady = detectedSpeech?.isEmpty == true
            case .idle, .finding, .failed: primaryReady = false
            }
            try projectStore.save(ProjectSnapshot(
                id: project.id, name: project.name, primary: project.primary, sourceDirectory: project.sourceDirectory,
                video: edits.video, placements: edits.placements, recordings: recordings, music: music,
                settings: presetSettings, appliedPauseThreshold: edits.pauseThreshold, speech: detectedSpeech,
                captions: captions, primaryCaptionReady: primaryReady, transcribedRecordings: transcribedRecordings,
                originalRecording: openedOriginalRecording,
                timelineZoom: timelineZoom, playhead: currentTime, exportFolder: lastExportFolder,
                podcast: podcast.map { .init(voice: $0.voice, avatar: $0.avatarMedia, picture: edits.picture?.media,
                                             pictureTitle: edits.picture?.title, layout: edits.layout) },
                captionsAligned: captionsAligned, customName: project.customName, exports: project.exports,
                trackLayout: edits.trackLayout
            ))
            projectDirty = false
            projectSaveFailed = false
            if force { updatePodcastThumbnail() }
            return true
        } catch {
            projectSaveFailed = true
            self.error = "Could not save the project. \(error.localizedDescription)"
            return false
        }
    }
}
