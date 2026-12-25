import AppKit
import SwiftUI

struct EditingTimeline: View {
    @ObservedObject var editor: EditorModel
    @Environment(\.displayScale) private var displayScale
    @AppStorage("showClipTitles") private var showClipTitles = false
    private let rulerHeight = 22.0
    private let videoHeight = 56.0
    private let recordingHeight = 26.0
    private let musicHeight = 32.0
    private let trackSpacing = 4.0
    private let trackLabelWidth = 22.0
    private let inset = 7.0
    private let space = "Cut.timeline"
    private var magnification = State(initialValue: 1.0)
    @GestureState private var videoDrag: VideoDrag?
    private var viewport = State(initialValue: TimelineViewport())
    private var trackDrag = State(initialValue: TrackDragModel())
    private var voiceFiles = State<[URL]>(initialValue: [])

    private struct VideoDrag {
        let id: UUID
        let title: String
        let duration: Double
        let location: CGPoint
    }

    private var videoTop: Double { rulerHeight + trackSpacing + (editor.podcast == nil ? 0 : musicHeight + trackSpacing) }

    private var recordingRows: [[EditorModel.RecordedClip]] {
        var rows: [[EditorModel.RecordedClip]] = []
        for clip in editor.stagedRecordings.sorted(by: { $0.start < $1.start }) {
            if let row = rows.firstIndex(where: { ($0.last?.end ?? 0) <= clip.start }) {
                rows[row].append(clip)
            } else {
                rows.append([clip])
            }
        }
        return rows
    }

    var body: some View {
        let isPodcast = editor.podcast != nil
        let showRecordings = editor.source != nil && (!isPodcast || !editor.stagedRecordings.isEmpty)
        let rows = recordingRows
        let visibleRows = min(3, max(1, rows.count))
        let recordingsHeight = Double(visibleRows) * recordingHeight + Double(visibleRows - 1) * trackSpacing
        let lanesHeight = rulerHeight + videoHeight + musicHeight + 2 * trackSpacing
            + (showRecordings ? recordingsHeight + trackSpacing : 0)
            + (isPodcast ? 2 * (musicHeight + trackSpacing) : 0)
        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: trackSpacing) {
                let separate = editor.prefersSeparateClips
                let command: CutCommand = separate ? .separateClips : .combineClips
                Button(action: separate ? editor.separateClips : editor.combineClips) {
                    Image(systemName: separate ? "arrow.left.and.line.vertical.and.arrow.right"
                          : "arrow.right.and.line.vertical.and.arrow.left")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: trackLabelWidth, height: rulerHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(command.title)
                .commandHelp(command)
                .disabled(separate ? !editor.canSeparateClips : !editor.canCombineClips)
                if isPodcast {
                    Button(action: editor.choosePicture) {
                        trackLabel("Choose a background picture", systemImage: "photo", height: musicHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(editor.busy)
                }
                Menu {
                    if isPodcast {
                        voiceChoices
                        Divider()
                    }
                    Toggle("Show Clip Titles", isOn: $showClipTitles)
                } label: {
                    trackLabel(isPodcast ? "Choose a voice" : "Video Track 1", systemImage: "film", height: videoHeight)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .frame(height: videoHeight)
                .help(isPodcast ? "Choose a voice" : "Video Track 1")
                .accessibilityLabel("Video Track Options")
                if showRecordings {
                    Image(systemName: "rectangle.stack")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .frame(width: trackLabelWidth, height: recordingsHeight, alignment: .top)
                        .padding(.top, 7)
                        .frame(height: recordingsHeight, alignment: .top)
                        .help("Video Track 2")
                        .accessibilityLabel("Video Track 2")
                }
                if isPodcast {
                    voiceMenu {
                        trackLabel("Choose a voice", systemImage: "waveform", height: musicHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Choose a Voice")
                }
                Button(action: editor.openMusicLibrary) {
                    trackLabel("Open the music library", systemImage: "music.note", height: musicHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .frame(width: trackLabelWidth)
            .onHover { if $0 { loadVoiceFiles() } }

            GeometryReader { proxy in
                timelineScroller(viewportWidth: proxy.size.width, lanesHeight: lanesHeight,
                                 rows: rows, recordingsHeight: recordingsHeight,
                                 isPodcast: isPodcast, showRecordings: showRecordings)
            }
        }
        .padding([.top, .horizontal], 9)
        .padding(.bottom, 12)
        .frame(height: lanesHeight + 21)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: loadVoiceFiles)
    }

    private func timelineScroller(viewportWidth: Double, lanesHeight: Double,
                                  rows: [[EditorModel.RecordedClip]], recordingsHeight: Double,
                                  isPodcast: Bool, showRecordings: Bool) -> some View {
        let zoom = EditorModel.limitedTimelineZoom(editor.timelineZoom * magnification.wrappedValue)
        let width = max(1, viewportWidth - 2 * inset) * zoom
        let scale = width / max(0.01, editor.timelineExtent)
        let size = CGSize(width: width + 2 * inset, height: lanesHeight)
        let viewport = viewport.wrappedValue
        let stagedDrag = videoDrag
        return TimelineScroller(viewport: viewport, size: size, zoomed: zoom > 1, magnify: setMagnification) {
            ZStack(alignment: .topLeading) {
                VStack(spacing: trackSpacing) {
                    ruler(width: width, scale: scale)
                    if isPodcast { pictureLane(width: width, scale: scale) }
                    videoLane(width: width, scale: scale)
                    if showRecordings {
                        recordingLane(rows: rows, width: width, scale: scale, height: recordingsHeight,
                                      dragging: stagedDrag?.id)
                    }
                    if isPodcast { voiceLane(width: width, scale: scale) }
                    musicLane(width: width, scale: scale)
                }
                .padding(.horizontal, inset)

                if editor.timelineExtent > 0 {
                    TimelinePlayhead(clock: editor.playbackClock, editor: editor, viewport: viewport,
                                     scale: scale, inset: inset, height: lanesHeight, scrub: scrubGesture(width: width))
                }
                TrackDragOverlay(model: trackDrag.wrappedValue) { drag in
                    dragPreview(title: drag.title, duration: drag.block.duration, location: CGPoint(
                        x: inset + drag.location.x, y: videoTop + drag.location.y), position: drag.target, scale: scale)
                }
                if let drag = stagedDrag {
                    dragPreview(title: drag.title, duration: drag.duration, location: drag.location,
                                position: videoTarget(at: drag.location, scale: scale), scale: scale)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .coordinateSpace(name: space)
        }
        .onChange(of: editor.captionSeek) {
            viewport.reveal(inset + editor.currentTime * scale)
        }
    }

    private func setMagnification(_ factor: Double, ended: Bool) {
        magnification.wrappedValue = ended ? 1 : factor
        if ended { editor.setTimelineZoom(editor.timelineZoom * factor) }
    }

    private func loadVoiceFiles() { voiceFiles.wrappedValue = Array(VoiceStore.local.readings().prefix(20)) }

    @ViewBuilder private var voiceChoices: some View {
        Section(editor.hasVoice ? "Replace the voice with" : "Add a voice") {
            ForEach(voiceFiles.wrappedValue, id: \.self) { file in
                Button(file.lastPathComponent) { editor.replaceVoice(with: file) }
            }
            Button("Choose File…", action: editor.chooseVoice)
        }
        .disabled(editor.busy)
    }

    private func voiceMenu(@ViewBuilder label: () -> some View) -> some View {
        Menu { voiceChoices } label: { label() }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .help("Choose a voice from a list")
    }

    private func trackLabel(_ label: String, systemImage: String, height: Double) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: trackLabelWidth, height: height)
            .help(label)
            .accessibilityLabel(label)
    }

    private func ruler(width: Double, scale: Double) -> some View {
        TimelineStrip(viewport: viewport.wrappedValue, width: width, height: rulerHeight, inset: inset, scale: scale,
                      content: .ruler(duration: editor.timelineExtent))
            .frame(width: width, height: rulerHeight)
            .overlay { Color.clear.contentShape(Rectangle()).gesture(scrubGesture(width: width)) }
            .accessibilityHidden(true)
    }

    private func videoLane(width: Double, scale: Double) -> some View {
        TimelineStrip(viewport: viewport.wrappedValue, width: width, height: videoHeight, inset: inset, scale: scale,
            content: .video(.init(timeline: editor.timeline,
                title: editor.source?.url.deletingPathExtension().lastPathComponent ?? "Video",
                recordingTitles: editor.recordingTitles, pictures: editor.thumbnails,
                recordingPictures: editor.recordingThumbnails, selection: editor.selection, showTitles: showClipTitles,
                busy: editor.busy, canCombine: editor.canCombineClips,
                select: { editor.select(.video($0)) }, move: { editor.moveVideo($0, near: $1) },
                combine: editor.combineClips, separate: {
                    editor.select(.video($0))
                    editor.separateClips()
                }, drag: { trackDrag.wrappedValue.drag = $0 })))
            .frame(width: width, height: videoHeight)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Video Track 1")
    }

    @ViewBuilder private func recordingLane(rows: [[EditorModel.RecordedClip]], width: Double, scale: Double,
                                           height: Double, dragging: UUID?) -> some View {
        let lanes = VStack(spacing: trackSpacing) {
            ForEach(rows.indices, id: \.self) { index in
                ZStack(alignment: .leading) {
                    Color.clear
                    ForEach(rows[index]) { clip in
                        recordingTile(clip, scale: scale, dragging: dragging == clip.id)
                            .offset(x: clip.start * scale)
                    }
                }
                .frame(width: width, height: recordingHeight)
            }
        }
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045))
            if rows.count > 3 {
                ScrollView(.vertical) { lanes }
            } else {
                lanes
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Video Track 2")
    }

    private func recordingTile(_ clip: EditorModel.RecordedClip, scale: Double, dragging: Bool) -> some View {
        let selected = editor.selection == .recording(clip.id)
        let width = max(1, clip.source.bounds.duration * scale - 1)
        return Button { editor.select(.recording(clip.id)) } label: {
            recordingLabel(clip.title, width: width, selected: selected)
        }
        .buttonStyle(.plain)
        .opacity(dragging ? 0.35 : 1)
        .accessibilityLabel("\(clip.title) on Video Track 2, from \(cutClock(clip.start))")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("Insert at Playhead")) {
            editor.insertRecording(clip.id, at: editor.currentTime)
        }
        .help("Drag onto Video Track 1 to insert")
        .simultaneousGesture(clipDrag(clip.id, title: clip.title,
                                     duration: clip.source.bounds.duration, scale: scale))
        .disabled(editor.busy)
    }

    private func recordingLabel(_ title: String, width: Double, selected: Bool) -> some View {
        Label(title, systemImage: "film")
            .font(.system(size: 10, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 6)
            .frame(width: width, height: recordingHeight, alignment: .leading)
            .foregroundStyle(.white)
            .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(Color(white: selected ? 0.60 : 0.36), lineWidth: 1 / displayScale)
            }
            .clipped()
            .contentShape(Rectangle())
    }

    private func clipDrag(_ id: UUID, title: String, duration: Double, scale: Double) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(space))
            .updating($videoDrag) { value, state, _ in
                state = VideoDrag(id: id, title: title, duration: duration, location: value.location)
            }
            .onEnded { value in
                guard let target = videoTarget(at: value.location, scale: scale) else { return }
                editor.insertRecording(id, at: target)
            }
    }

    private func dragPreview(title: String, duration: Double, location: CGPoint, position: Double?, scale: Double) -> some View {
        let top = videoTop
        let width = max(34, min(160, duration * scale))
        return ZStack(alignment: .topLeading) {
            if let position {
                Rectangle().fill(.tint).frame(width: 2, height: videoHeight)
                    .offset(x: inset + position * scale - 1, y: top)
            }
            recordingLabel(title, width: width, selected: position != nil)
                .offset(x: max(inset, location.x - 12), y: max(0, location.y + 6))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func videoTarget(at location: CGPoint, scale: Double) -> Double? {
        let top = videoTop
        let right = inset + editor.timelineExtent * scale
        guard (top...(top + videoHeight)).contains(location.y), (inset...right).contains(location.x),
              let timeline = editor.timeline else { return nil }
        return timeline.insertionPosition(near: (location.x - inset) / scale, snapDistance: 14 / scale)
    }

    private func emptyLane(_ title: String) -> some View {
        Label(title, systemImage: "plus")
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
    }

    private func pictureLane(width: Double, scale: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045))
            if let picture = editor.podcastPicture {
                podcastTile(.picture, width: editor.duration > 0 ? editor.duration * scale : width, help: "Click to select, then press D or Delete to remove") {
                    Image(decorative: picture.image, scale: 1).resizable().scaledToFill()
                        .frame(width: musicHeight * 1.5, height: musicHeight).clipped()
                    Text(picture.title)
                }
                .contextMenu {
                    Button("Choose Another Picture…", action: editor.choosePicture)
                    Button("Delete") { editor.select(.picture); editor.deleteSelection() }
                }
            } else {
                Button(action: editor.choosePicture) { emptyLane("Add a background picture") }
                    .buttonStyle(.plain)
                    .help("Click to choose, or drop a picture here")
            }
        }
        .frame(width: width, height: musicHeight)
        .clipped()
        .onDrop(of: [.fileURL], isTargeted: nil) { drop($0, use: editor.setPicture) }
        .disabled(editor.busy)
    }

    private func voiceLane(width: Double, scale: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045))
            if editor.hasVoice {
                ForEach(voiceSpans, id: \.start) { span in
                    podcastTile(.voice, width: span.duration * scale, help: "Click to select, then press D or Delete to remove") {
                        Image(systemName: "waveform").padding(.leading, 6)
                        Text(editor.podcast?.voice ?? "")
                    }
                    .offset(x: span.start * scale)
                }
                .contextMenu {
                    voiceChoices
                    Button("Delete") { editor.select(.voice); editor.deleteSelection() }
                }
            } else {
                voiceMenu { emptyLane("Add a voice") }
                    .onHover { if $0 { loadVoiceFiles() } }
                    .help("Click to choose, or drop an audio file here")
            }
        }
        .frame(width: width, height: musicHeight)
        .clipped()
        .onDrop(of: [.fileURL], isTargeted: nil) { drop($0, use: editor.replaceVoice) }
        .disabled(editor.busy)
    }

    /// Cuts inside the voice are shown on the video track, so pieces that touch are one here.
    private var voiceSpans: [Span] {
        (editor.timeline?.clips ?? []).filter { $0.recordingID == nil }.reduce(into: []) { spans, clip in
            if let last = spans.last, abs(last.end - clip.start) < 0.001 {
                spans[spans.count - 1] = Span(start: last.start, end: clip.end)
            } else {
                spans.append(Span(start: clip.start, end: clip.end))
            }
        }
    }

    private func podcastTile(_ item: EditorModel.TimelineSelection, width: Double, help: String,
                             @ViewBuilder content: () -> some View) -> some View {
        let selected = editor.selection == item
        return Button { editor.select(item) } label: {
            HStack(spacing: 6, content: content)
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .frame(width: max(1, width - 1), height: musicHeight, alignment: .leading)
                .foregroundStyle(.white)
                .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 5))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5)
                        .strokeBorder(Color(white: selected ? 0.60 : 0.36), lineWidth: 1 / displayScale)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(help)
    }

    private func drop(_ providers: [NSItemProvider], use: @escaping @MainActor (URL) -> Void) -> Bool {
        guard let provider = providers.first else { return false }
        _ = provider.loadObject(ofClass: URL.self) { url, _ in
            if let url, url.isFileURL { Task { @MainActor in use(url) } }
        }
        return true
    }

    private func musicLane(width: Double, scale: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045))
            if editor.musicClips.isEmpty && editor.duration > 0 {
                Button(action: editor.openMusicLibrary) { emptyLane("Add music") }
                    .buttonStyle(.plain)
                    .help("Open the music library")
            }
            ForEach(editor.musicClips) { clip in
                MusicLaneClip(editor: editor, clip: clip, scale: scale, height: musicHeight, coordinateSpace: space)
            }
        }
        .frame(width: width, height: musicHeight)
        .clipped()
    }

    private func scrubGesture(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
            .onChanged { value in editor.scrub(to: (value.location.x - inset) / width * editor.timelineExtent) }
            .onEnded { value in editor.finishScrubbing(at: (value.location.x - inset) / width * editor.timelineExtent) }
    }
}

@MainActor
private final class TrackDragModel: ObservableObject {
    @Published var drag: TrackDrag?
}

private struct TrackDragOverlay<Content: View>: View {
    @ObservedObject var model: TrackDragModel
    @ViewBuilder let content: (TrackDrag) -> Content

    var body: some View {
        if let drag = model.drag { content(drag) }
    }
}

private struct TimelinePlayhead<Scrub: Gesture>: View {
    @ObservedObject var clock: PlaybackClock
    let editor: EditorModel
    let viewport: TimelineViewport
    let scale: Double
    let inset: Double
    let height: Double
    let scrub: Scrub

    var body: some View {
        let color = Color(red: 0.24, green: 0.36, blue: 0.90)
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2).fill(color).frame(width: 10, height: 8)
            Rectangle().fill(color).frame(width: 1.5)
        }
        .frame(width: 18, height: height)
        .contentShape(Rectangle())
        .gesture(scrub)
        .accessibilityLabel("Playhead")
        .accessibilityValue(cutClock(clock.time))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: editor.seekOnTimeline(to: clock.time + 1)
            case .decrement: editor.seekOnTimeline(to: clock.time - 1)
            @unknown default: break
            }
        }
        .offset(x: inset + clock.time * scale - 9)
        .onChange(of: clock.time) {
            if editor.isPlaying && (editor.inspectorTab == .captions || editor.isPreviewingRecording) {
                viewport.reveal(inset + clock.time * scale)
            }
        }
    }
}

private struct MusicLaneClip: View {
    @ObservedObject var editor: EditorModel
    @Environment(\.displayScale) private var displayScale
    let clip: MusicClip
    let scale: Double
    let height: Double
    let coordinateSpace: String
    @GestureState private var translation: CGFloat?

    var body: some View {
        let moving = translation != nil
        let position = clip.start + Double(translation ?? 0) / scale
        let current = moving ? editor.previewMusicMove(clip, near: position) : clip
        let span = current.visible(in: editor.duration)
        let isSelected = moving || editor.selection == .music(clip.id)

        Button { editor.select(.music(clip.id)) } label: {
            Label(clip.music.song.title, systemImage: "music.note")
                .font(.system(size: 10, weight: .medium))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .frame(width: max(1, (span?.duration ?? 0) * scale - 1), height: height, alignment: .leading)
                .foregroundStyle(.white)
                .background(Color(red: 0.30, green: 0.29, blue: 0.57), in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(Color(white: isSelected ? 0.60 : 0.40),
                                                                   lineWidth: 1 / displayScale)
                }
                .clipped()
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Music \(clip.music.song.title), from \(cutClock(current.start))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("Drag to move this music clip")
        .simultaneousGesture(
            DragGesture(minimumDistance: 4, coordinateSpace: .named(coordinateSpace))
                .updating($translation) { value, state, _ in state = value.translation.width }
                .onEnded { value in
                    editor.moveMusic(clip.id, near: clip.start + Double(value.translation.width) / scale)
                }
        )
        .offset(x: current.start * scale)
        .zIndex(moving ? 1 : 0)
        .disabled(editor.busy)
    }
}

@MainActor
struct EditingShortcuts: NSViewRepresentable {
    let editor: EditorModel

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        context.coordinator.install(view: view, editor: editor)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) { coordinator.remove() }

    final class Coordinator {
        private var monitor: Any?

        func install(view: NSView, editor: EditorModel) {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak view, weak editor] event in
                let handled = MainActor.assumeIsolated { () -> Bool in
                    guard let editor, let window = view?.window, event.window === window,
                          window.attachedSheet == nil, editor.error == nil,
                          !(window.firstResponder is NSTextView) else { return false }

                    let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift, .function])
                    let character = event.charactersIgnoringModifiers?.lowercased()
                    let shortcuts = ShortcutStore.shared
                    if modifiers.isEmpty && event.keyCode == 53 && editor.exportProgress != nil {
                        if !event.isARepeat { editor.cancelExport() }
                    } else if modifiers.isEmpty && event.keyCode == 53, case .video = editor.selection {
                        editor.deselectVideo()
                    } else if shortcuts.matches(.split, event) && editor.canSplit {
                        if !event.isARepeat { editor.split() }
                    } else if shortcuts.matches(.delete, event) && editor.canDelete {
                        if !event.isARepeat { editor.deleteSelection() }
                    } else if modifiers.isEmpty && (event.keyCode == 51 || event.keyCode == 117) && editor.canDeleteTranscript {
                        if !event.isARepeat { editor.deleteSelectedCaptions() }
                    } else if modifiers.subtracting(.function).isEmpty && (event.keyCode == 51 || event.keyCode == 117) && editor.canDelete {
                        if !event.isARepeat { editor.deleteSelection() }
                    } else if shortcuts.matches(.play, event) && editor.canPlay {
                        if !event.isARepeat { editor.togglePlayback() }
                    } else if modifiers == .command && character == "z" && editor.canUndo {
                        if !event.isARepeat { editor.undo() }
                    } else if modifiers == [.command, .shift] && character == "z" && editor.canRedo {
                        if !event.isARepeat { editor.redo() }
                    } else {
                        return false
                    }
                    return true
                }
                return handled ? nil : event
            }
        }

        func remove() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }
}
