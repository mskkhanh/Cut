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
    @GestureState private var magnification = 1.0
    @GestureState private var videoDrag: VideoDrag?
    private var scrollPosition = State<ScrollPosition>(initialValue: ScrollPosition())
    private var visibleStart = State<Double>(initialValue: 0)
    private var voiceFiles = State<[URL]>(initialValue: [])

    private enum DraggedVideo: Equatable {
        case main(VideoSegment)
        case recording(UUID)
    }

    private struct VideoDrag {
        let video: DraggedVideo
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
                Spacer().frame(height: rulerHeight)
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
                let zoom = EditorModel.limitedTimelineZoom(editor.timelineZoom * magnification)
                let viewport = proxy.size.width
                let width = max(1, viewport - 2 * inset) * zoom
                ScrollView(.horizontal) {
                    let scale = width / max(0.01, editor.timelineExtent)
                    ZStack(alignment: .topLeading) {
                        VStack(spacing: trackSpacing) {
                            ruler(width: width, scale: scale)
                            if isPodcast { pictureLane(width: width, scale: scale) }
                            videoLane(width: width, scale: scale)
                            if showRecordings {
                                recordingLane(rows: rows, width: width, scale: scale, height: recordingsHeight)
                            }
                            if isPodcast { voiceLane(width: width, scale: scale) }
                            musicLane(width: width, scale: scale)
                        }
                        .padding(.horizontal, inset)

                        if editor.timelineExtent > 0 {
                            playhead(width: width, height: lanesHeight)
                                .offset(x: inset + editor.currentTime * scale - 9)
                        }
                        if let drag = videoDrag {
                            videoDragPreview(drag, scale: scale)
                        }
                    }
                    .coordinateSpace(name: space)
                }
                .scrollIndicators(zoom > 1 ? .automatic : .hidden)
                .scrollPosition(scrollPosition.projectedValue)
                .onScrollGeometryChange(for: Double.self) { Double($0.visibleRect.minX) } action: { _, x in
                    visibleStart.wrappedValue = x
                }
                .onChange(of: editor.captionSeek) {
                    revealPlayhead(trackWidth: width, viewport: viewport)
                }
                .onChange(of: editor.currentTime) {
                    if editor.isPlaying && (editor.inspectorTab == .captions || editor.isPreviewingRecording) {
                        revealPlayhead(trackWidth: width, viewport: viewport)
                    }
                }
                .simultaneousGesture(
                    MagnifyGesture()
                        .updating($magnification) { value, state, _ in state = Double(value.magnification) }
                        .onEnded { value in
                            editor.setTimelineZoom(editor.timelineZoom * Double(value.magnification))
                        }
                )
            }
        }
        .padding([.top, .horizontal], 9)
        .padding(.bottom, 12)
        .frame(height: lanesHeight + 21)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: loadVoiceFiles)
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

    private func revealPlayhead(trackWidth: Double, viewport: Double) {
        let maxOffset = trackWidth + 2 * inset - viewport
        guard editor.timelineExtent > 0, maxOffset > 0 else { return }
        let marker = inset + editor.currentTime / editor.timelineExtent * trackWidth
        let start = visibleStart.wrappedValue
        guard marker < start + 5 || marker > start + viewport - 5 else { return }
        scrollPosition.wrappedValue.scrollTo(x: min(maxOffset, max(0, marker - viewport / 2)))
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
        let intervals: [Double] = [1, 2, 5, 10, 15, 30, 60, 120, 300, 600, 1_800, 3_600]
        let major = intervals.first { $0 * scale >= 70 } ?? max(3_600, editor.duration / 6)
        let step = major / 5
        let count = editor.timelineExtent > 0 ? Int(editor.timelineExtent / step) + 1 : 0
        return Canvas { context, size in
            var path = Path()
            path.move(to: CGPoint(x: 0, y: size.height - 1))
            path.addLine(to: CGPoint(x: size.width, y: size.height - 1))
            for tick in 0..<count {
                let time = Double(tick) * step
                let x = time * scale
                let isMajor = tick.isMultiple(of: 5)
                path.move(to: CGPoint(x: x, y: size.height - (isMajor ? 8 : 4)))
                path.addLine(to: CGPoint(x: x, y: size.height))
                if isMajor && x + 32 < size.width {
                    let label = Text(cutClock(time))
                        .font(.system(size: 9, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                    context.draw(label, at: CGPoint(x: x + 3, y: 0), anchor: .topLeading)
                }
            }
            context.stroke(path, with: .color(.secondary.opacity(0.5)), lineWidth: 1)
        }
        .frame(width: width, height: rulerHeight)
        .contentShape(Rectangle())
        .gesture(scrubGesture(width: width))
        .accessibilityHidden(true)
    }

    private func videoLane(width: Double, scale: Double) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.045))
            ForEach(editor.timeline?.clips ?? []) { clip in
                videoClip(clip, scale: scale)
                    .offset(x: clip.start * scale)
            }
        }
        .frame(width: width, height: videoHeight)
        .clipped()
    }

    private func videoClip(_ clip: TimelineClip, scale: Double) -> some View {
        let width = max(1, clip.source.duration * scale - 1)
        let isSelected = editor.selection == .video(clip.segment)
        let showsTitle = showClipTitles && width >= 39
        let count = max(1, Int(ceil(width / 61)))
        let recording = clip.recordingID.flatMap { editor.recordedClip($0) }
        let title = recording?.title ?? editor.source?.url.deletingPathExtension().lastPathComponent ?? "Video"
        let pictures = clip.recordingID.map { editor.recordingThumbnails[$0, default: []] } ?? editor.thumbnails
        return Button { editor.select(.video(clip.segment)) } label: {
            VStack(alignment: .leading, spacing: 0) {
                if showsTitle {
                    Text(title)
                        .font(.system(size: 9, weight: .semibold))
                        .lineLimit(1)
                        .padding(.horizontal, 5)
                        .frame(height: 16)
                }
                HStack(spacing: 0) {
                    ForEach(0..<count, id: \.self) { index in
                        let time = clip.source.start + (Double(index) + 0.5) / Double(count) * clip.source.duration
                        let picture = pictures.min { abs($0.time - time) < abs($1.time - time) }
                        if let picture {
                            Image(decorative: picture.image, scale: 1)
                                .resizable()
                                .scaledToFill()
                                .frame(width: width / Double(count), height: showsTitle ? videoHeight - 16 : videoHeight)
                                .clipped()
                        } else {
                            Color.white.opacity(0.07)
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            .frame(width: width, height: videoHeight, alignment: .topLeading)
            .foregroundStyle(.white)
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 5))
            .overlay {
                RoundedRectangle(cornerRadius: 5).strokeBorder(Color(white: isSelected ? 0.60 : 0.36),
                                                              lineWidth: 1 / displayScale)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(videoDrag?.video == .main(clip.segment) ? 0.35 : 1)
        .accessibilityLabel("\(recording == nil ? "Video clip" : title) from \(cutClock(clip.start)) to \(cutClock(clip.end))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("Drag to reorder on Video Track 1")
        .simultaneousGesture(clipDrag(.main(clip.segment), title: title, duration: clip.source.duration, scale: scale))
        .disabled(editor.busy)
    }

    @ViewBuilder private func recordingLane(rows: [[EditorModel.RecordedClip]], width: Double, scale: Double,
                                           height: Double) -> some View {
        let lanes = VStack(spacing: trackSpacing) {
            ForEach(rows.indices, id: \.self) { index in
                ZStack(alignment: .leading) {
                    Color.clear
                    ForEach(rows[index]) { clip in
                        recordingTile(clip, scale: scale)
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

    private func recordingTile(_ clip: EditorModel.RecordedClip, scale: Double) -> some View {
        let selected = editor.selection == .recording(clip.id)
        let width = max(1, clip.source.bounds.duration * scale - 1)
        return Button { editor.select(.recording(clip.id)) } label: {
            recordingLabel(clip.title, width: width, selected: selected)
        }
        .buttonStyle(.plain)
        .opacity(videoDrag?.video == .recording(clip.id) ? 0.35 : 1)
        .accessibilityLabel("\(clip.title) on Video Track 2, from \(cutClock(clip.start))")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityAction(named: Text("Insert at Playhead")) {
            editor.insertRecording(clip.id, at: editor.currentTime)
        }
        .help("Drag onto Video Track 1 to insert")
        .simultaneousGesture(clipDrag(.recording(clip.id), title: clip.title,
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

    private func clipDrag(_ video: DraggedVideo, title: String, duration: Double, scale: Double) -> some Gesture {
        DragGesture(minimumDistance: 5, coordinateSpace: .named(space))
            .updating($videoDrag) { value, state, _ in
                state = VideoDrag(video: video, title: title, duration: duration, location: value.location)
            }
            .onEnded { value in
                guard let target = videoTarget(for: video, at: value.location, scale: scale) else { return }
                switch video {
                case .main(let segment): editor.moveVideo(segment, near: target)
                case .recording(let id): editor.insertRecording(id, at: target)
                }
            }
    }

    private func videoDragPreview(_ drag: VideoDrag, scale: Double) -> some View {
        let top = videoTop
        let position = videoTarget(for: drag.video, at: drag.location, scale: scale)
        let width = max(34, min(160, drag.duration * scale))
        return ZStack(alignment: .topLeading) {
            if let position {
                Rectangle().fill(.tint).frame(width: 2, height: videoHeight)
                    .offset(x: inset + position * scale - 1, y: top)
            }
            recordingLabel(drag.title, width: width, selected: position != nil)
                .offset(x: max(inset, drag.location.x - 12), y: max(0, drag.location.y + 6))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func videoTarget(for video: DraggedVideo, at location: CGPoint, scale: Double) -> Double? {
        let top = videoTop
        let right = inset + editor.timelineExtent * scale
        guard (top...(top + videoHeight)).contains(location.y), (inset...right).contains(location.x),
              let timeline = editor.timeline else { return nil }
        let time = (location.x - inset) / scale
        switch video {
        case .main(let segment): return timeline.movePosition(for: segment, near: time)
        case .recording: return timeline.insertionPosition(near: time, snapDistance: 14 / scale)
        }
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

    private func playhead(width: Double, height: Double) -> some View {
        VStack(spacing: 0) {
            RoundedRectangle(cornerRadius: 2).fill(.tint).frame(width: 10, height: 8)
            Rectangle().fill(.tint).frame(width: 1.5)
        }
        .frame(width: 18, height: height)
        .contentShape(Rectangle())
        .gesture(scrubGesture(width: width))
        .accessibilityLabel("Playhead")
        .accessibilityValue(cutClock(editor.currentTime))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: editor.seekOnTimeline(to: editor.currentTime + 1)
            case .decrement: editor.seekOnTimeline(to: editor.currentTime - 1)
            @unknown default: break
            }
        }
    }

    private func scrubGesture(width: Double) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named(space))
            .onChanged { value in editor.scrub(to: (value.location.x - inset) / width * editor.timelineExtent) }
            .onEnded { value in editor.finishScrubbing(at: (value.location.x - inset) / width * editor.timelineExtent) }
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
                    if shortcuts.matches(.split, event) && editor.canSplit {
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
