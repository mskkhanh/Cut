import AVFoundation
import CoreGraphics
import Foundation

enum RecordingTest {
    static func run(scratch: URL) async throws {
        try verifyPanelPlacement()
        try verifyAppScenes()
        try await verifyShortcuts()
        try await verifySystemAudioModes()
        try await verifyAppMovie(scratch: scratch)
        try require(RecordingMode.screen.includesScreen && !RecordingMode.screen.includesWebcam
                    && !RecordingMode.webcam.includesScreen && RecordingMode.webcam.includesWebcam
                    && RecordingMode.screenWithWebcam.includesScreen && RecordingMode.screenWithWebcam.includesWebcam,
                    "The combined mode must use both capture sources.")
        for microphone in [false, true] {
            for system in [false, true] {
                let configuration = ScreenRecorder.configuration(width: 5120, height: 2880,
                                                                  microphone: microphone, systemAudio: system)
                try require(configuration.captureMicrophone == microphone && configuration.capturesAudio == system,
                            "The screen recording switches must independently control both audio sources.")
                try require(configuration.width == 3840 && configuration.height == 2160,
                            "The entire display must fit the recording resolution without a change of aspect ratio.")
            }
        }

        let screen = scratch.appendingPathComponent("recorded-screen.mp4")
        let result = try await RecordingFiles.finish(screen)
        let source = try await SourceVideo(url: result.url)
        let tracks = try await source.asset.loadTracks(withMediaType: .audio)
        try require(result.url == screen && source.size == CGSize(width: 1470, height: 956) && tracks.count == 1,
                    "Screen recording import must retain its shape and mix both inputs into one soundtrack.")
        let wave = scratch.appendingPathComponent("recorded-mix.wav")
        try source.makeWave(at: wave)
        let pcm = try Data(contentsOf: wave).dropFirst(44 + SpeechWave.bytesPerSecond / 4)
        let signal = pcm.prefix(SpeechWave.bytesPerSecond / 4)
        let systemSound = strength(of: 440, in: signal)
        let microphoneSound = strength(of: 880, in: signal)
        try require(systemSound > 0.01 && microphoneSound > 0.01,
                    "The mixed file must contain both audio inputs: \(systemSound) and \(microphoneSound).")
        let continuation = scratch.appendingPathComponent("screen-resumed.mp4")
        try FileManager.default.copyItem(at: screen, to: continuation)
        let resumed = try await RecordingFiles.finishScreen([screen, continuation], at: screen)
        let joined = try await SourceVideo(url: resumed.url)
        try require(abs(joined.bounds.duration - 2 * source.bounds.duration) <= 1.0 / 30
                    && (joined.audioRange?.duration.seconds ?? 0) > 1.9
                    && !FileManager.default.fileExists(atPath: continuation.path),
                    "Pausing and resuming screen recording must produce one continuous movie with both portions.")
        try await verifyScreenFraming(resumed, scratch: scratch)
        try await verifyInsertion(scratch: scratch)
        try await verifyDropsOnUnsplitVideo(scratch: scratch)
        try await verifyRecordingPlayback(scratch: scratch)
        try await verifyProjects(scratch: scratch)
        try await verifyProjectManagement(scratch: scratch)

        let webcam = scratch.appendingPathComponent("recorded-webcam.mov")
        let original = try await SourceVideo(url: webcam)
        try require(original.bounds.duration >= 2.9, "The webcam test fixture must include the full recording.")
        let formats: [(OutputSize, CGSize)] = [
            (.landscape, CGSize(width: 1920, height: 1080)),
            (.fullHD, CGSize(width: 1080, height: 1920)),
            (.square, CGSize(width: 1080, height: 1080)),
            (.portrait, CGSize(width: 1080, height: 1350)),
        ]
        for (size, dimensions) in formats {
            let input = scratch.appendingPathComponent("webcam-\(size.rawValue).mov")
            try FileManager.default.copyItem(at: webcam, to: input)
            let result = try await RecordingFiles.finish(input, size: size)
            let framed = try await SourceVideo(url: result.url)
            try require(result.size == size && framed.size == dimensions
                        && (framed.audioRange?.duration.seconds ?? 0) >= 2.9
                        && abs(framed.bounds.duration - original.bounds.duration) <= 1.0 / 30
                        && !FileManager.default.fileExists(atPath: input.path),
                        "Webcam recording must keep the full video and audio for \(size.ratio).")
        }
        try await verifyCameraStop(at: webcam)

        let day = Date(timeIntervalSinceReferenceDate: 0)
        let first = try RecordingFiles.destination(mode: .webcam, folder: scratch, date: day)
        try Data().write(to: first.deletingPathExtension().appendingPathExtension("mp4"))
        let second = try RecordingFiles.destination(mode: .webcam, folder: scratch, date: day)
        try require(first != second, "Starting a recording must avoid reusing an existing recording filename.")
        let combined = try RecordingFiles.destination(mode: .screenWithWebcam, folder: scratch, date: day)
        try require(combined.pathExtension == "mp4", "Combined recording must use the screen recorder's MP4 output.")
        let folder = scratch.appendingPathComponent("Recording Folder", isDirectory: true)
        let opened = try RecordingFiles.prepareFolder(folder)
        let destination = try RecordingFiles.destination(mode: .screen, folder: folder, date: day)
        try require(FileManager.default.fileExists(atPath: opened.path) &&
                    opened.standardizedFileURL.path == destination.deletingLastPathComponent().standardizedFileURL.path,
                    "The folder button and capture must use the same directory, even before the first recording.")
        print("PASS  Recording window bounds, audio controls, stop handling and full-length import in all four webcam sizes")
    }

    @MainActor
    private static func verifyDropsOnUnsplitVideo(scratch: URL) async throws {
        let editor = EditorModel()
        let primary = scratch.appendingPathComponent("source-tone.mp4")
        let take = scratch.appendingPathComponent("inserted-take.mp4")
        editor.importRecording(RecordingResult(url: primary, size: nil), at: nil)
        try await waitForEditor(editor)
        editor.seek(to: 1)
        editor.importRecording(RecordingResult(url: take, size: nil), at: editor.recordingPlacement())
        try await waitForEditor(editor)
        guard let staged = editor.stagedRecordings.first, let timeline = editor.timeline else {
            throw CutError.message("The staged recording is missing from the drop test.")
        }
        let duration = timeline.duration
        let takeDuration = staged.source.bounds.duration
        let clipIDs: [UUID?] = [nil, staged.id]
        try require(timeline.clips.count == 1 && timeline.insertionPosition(near: duration - 0.05, snapDistance: 0.1) == duration,
                    "The end of an unsplit video must be a snap target.")
        editor.insertRecording(staged.id, at: duration + 3)
        try require(editor.timeline?.clips.map(\.recordingID) == clipIDs
                    && editor.timeline?.clips.last?.start == duration,
                    "Dropping anywhere after Track 1 must append with no empty gap.")

        editor.undo()
        try require(editor.stagedRecordings.first?.id == staged.id, "Undo must put the take back on Track 2.")
        editor.insertRecording(staged.id, at: 1.113)
        let middle = editor.timeline?.clips ?? []
        try require(middle.map(\.recordingID) == [nil, staged.id, nil]
                    && abs(middle[1].start - 1.1) < 0.001
                    && abs(middle[2].start - (1.1 + takeDuration)) < 0.001,
                    "Dropping inside an unsplit clip must split at a frame and move the remainder after the take.")

        editor.undo()
        editor.insertRecording(staged.id, at: 0)
        try require(editor.timeline?.clips.map(\.recordingID) == [staged.id, nil]
                    && editor.timeline?.clips.last?.start == takeDuration,
                    "The start of Track 1 must accept a drop.")

        editor.undo()
        guard let original = editor.timeline?.clips.first else { throw CutError.message("Undo did not restore Track 1.") }
        editor.select(.video(original.segment))
        editor.deleteSelection()
        editor.insertRecording(staged.id, at: 1)
        try require(editor.timeline?.clips.map(\.recordingID) == [staged.id] && editor.timeline?.clips.first?.start == 0,
                    "An empty Track 1 must accept a recording as its first clip.")
        print("PASS  Take insertion before, inside, and after an unsplit Track 1, and onto an empty track")
    }

    @MainActor
    private static func verifyRecordingPlayback(scratch: URL) async throws {
        let editor = EditorModel()
        let primary = scratch.appendingPathComponent("source-tone.mp4")
        let take = scratch.appendingPathComponent("inserted-take.mp4")
        editor.importRecording(RecordingResult(url: primary, size: nil), at: nil)
        try await waitForEditor(editor)
        let cutDuration = editor.duration
        editor.seek(to: cutDuration)
        editor.importRecording(RecordingResult(url: take, size: nil), at: editor.recordingPlacement())
        try await waitForEditor(editor)
        guard let clip = editor.stagedRecordings.first else { throw CutError.message("The new take is missing.") }
        try require(editor.isPreviewingRecording && editor.canPlay && !editor.canSplit
                    && abs(editor.playbackEnd - clip.end) < 0.001 && editor.duration == cutDuration,
                    "Selecting a staged take must cue it for playback without extending the edit.")
        editor.togglePlayback()
        try await waitForPlayback("Space must play the newly recorded clip.") {
            editor.currentTime > clip.start + 0.15 && editor.isPlaying
        }
        editor.togglePlayback()
        let pausedAt = editor.currentTime
        try await Task.sleep(for: .milliseconds(100))
        try require(!editor.isPlaying && abs(editor.currentTime - pausedAt) < 0.12,
                    "Space must pause the take.")
        editor.togglePlayback()
        try await waitForPlayback("Space must resume from the paused position.") {
            editor.isPlaying && editor.currentTime > pausedAt + 0.10
        }
        editor.seek(to: cutDuration - 0.22)
        try require(!editor.isPreviewingRecording && editor.currentTime < cutDuration,
                    "Seeking back must restore the main video.")
        editor.togglePlayback()
        try await waitForPlayback("Playback must continue into a take at the end of Track 1.") {
            editor.isPreviewingRecording && editor.isPlaying && editor.currentTime > cutDuration + 0.10
        }
        editor.togglePlayback()
        let output = scratch.appendingPathComponent("Without-take.mp4")
        let files = await withCheckedContinuation { continuation in
            editor.export([VideoExportJob(size: .hd, url: output, tags: [])]) {
                continuation.resume(returning: $0)
            }
        }
        try require(files == [output], editor.error ?? "Previewing the take must not prevent export.")
        let exported = try await SourceVideo(url: output)
        try require(abs(exported.bounds.duration - cutDuration) <= 1.0 / 30,
                    "The preview-only take must not appear in the exported video.")
        print("PASS  Track 2 preview, Space pause/resume, continuation at the end of Track 1, and unchanged export duration")
    }

    @MainActor
    private static func waitForPlayback(_ failure: String, until condition: () -> Bool) async throws {
        for _ in 0..<140 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(30))
        }
        throw CutError.message(failure)
    }

    @MainActor
    private static func verifyScreenFraming(_ recording: RecordingResult, scratch: URL) async throws {
        let editor = EditorModel()
        editor.importRecording(recording, at: nil)
        try await waitForEditor(editor)
        let dimensions = CGSize(width: 1470, height: 956)
        try require(editor.size == .original && editor.framing == .fit && editor.outputDimensions == dimensions
                    && editor.outputSizes.contains(.fullHD),
                    "A standalone screen recording must fill a preview in the original aspect ratio.")
        let options = VideoExportJob.plan(sizes: [.original, .fullHD], name: "Screen", folder: scratch,
                                          sourceSize: dimensions)
        try require(options.first?.url.lastPathComponent == "Screen-1470x956.mp4",
                    "Export filenames must show the original size.")
        let output = scratch.appendingPathComponent("Screen-Original.mp4")
        let outputs = await withCheckedContinuation { continuation in
            editor.export([VideoExportJob(size: editor.size, url: output, tags: [])]) { files in
                continuation.resume(returning: files)
            }
        }
        try require(outputs == [output], editor.error ?? "Original export failed.")
        let exported = try await SourceVideo(url: output)
        try require(exported.size == dimensions && exported.audio != nil,
                    "Original export must keep the captured resolution and audio.")
        editor.size = .fullHD
        try require(editor.outputDimensions == CGSize(width: 1080, height: 1920)
                    && editor.outputSizes.contains(.original),
                    "Selecting a vertical size must keep Original available.")
        print("PASS  Screen recording preview and export use the original, non-16:9 dimensions")
    }

    @MainActor
    private static func verifyInsertion(scratch: URL) async throws {
        let editor = EditorModel()
        let primary = scratch.appendingPathComponent("source-tone.mp4")
        let take = scratch.appendingPathComponent("inserted-take.mp4")
        editor.importRecording(RecordingResult(url: primary, size: nil), at: nil)
        try await waitForEditor(editor)
        try require(editor.canGenerateCaptions && !editor.isFindingCaptions && editor.captions.isEmpty,
                    "A new recording must wait for Generate Captions when opened in an empty editor.")
        editor.seek(to: 1)
        editor.split()
        let placement = editor.recordingPlacement()
        editor.seek(to: 0)
        editor.importRecording(RecordingResult(url: take, size: nil), at: placement)
        try await waitForEditor(editor)
        guard let staged = editor.stagedRecordings.first, let cut = editor.timeline?.clips.last else {
            throw CutError.message("The completed recording must appear on Track 2.")
        }
        try require(editor.source?.url == primary && abs(staged.start - 1) < 0.001
                    && editor.timeline?.clips.count == 2 && abs(editor.duration - 3) < 0.001
                    && !editor.isFindingCaptions && editor.captions.isEmpty,
                    "Recording must keep the project, edits, and playhead captured at Record.")
        editor.insertRecording(staged.id, at: cut.start)
        guard let timeline = editor.timeline else { throw CutError.message("The timeline is unavailable.") }
        let length = staged.source.bounds.duration
        try require(editor.stagedRecordings.isEmpty && timeline.clips.map(\.recordingID) == [nil, staged.id, nil]
                    && abs(timeline.clips[1].start - 1) < 0.001 && abs(timeline.clips[2].start - 1 - length) < 0.001
                    && abs(timeline.duration - 3 - length) < 0.001,
                    "Insert must move B after the full take, and remove the take from Track 2.")
        try require(editor.canGenerateCaptions && !editor.isFindingCaptions && editor.captions.isEmpty,
                    "Adding a recording to Track 1 must still wait for a manual request.")
        let originalWord = Caption(text: "sau", span: Span(start: 1.25, end: 1.5))
        let recordedWord = Caption(text: "mới", span: Span(start: 0.25, end: 0.5), recordingID: staged.id)
        let words = timeline.captionPositions([originalWord, recordedWord])
        try require(abs((words[originalWord.id] ?? 0) - (1.25 + length)) < 0.001
                    && abs((words[recordedWord.id] ?? 0) - 1.25) < 0.001,
                    "Each caption must move with the source clip it describes.")
        editor.undo()
        try require(editor.stagedRecordings.map(\.id) == [staged.id] && abs(editor.duration - 3) < 0.001,
                    "Undo must return the take to Track 2.")
        editor.redo()
        try require(editor.stagedRecordings.isEmpty && abs(editor.duration - 3 - length) < 0.001 && editor.canExport,
                    "Redo must restore the insert.")
        let output = scratch.appendingPathComponent("inserted-sequence.mp4")
        let jobs = [VideoExportJob(size: .hd, url: output, tags: [])]
        let files = await withCheckedContinuation { continuation in
            editor.export(jobs) { continuation.resume(returning: $0) }
        }
        try require(files == [output], "The editor must export the new sequence. \(editor.error ?? "")")
        let video = try await SourceVideo(url: output)
        try require(abs(video.bounds.duration - 3 - length) <= 1.0 / 30 && video.audio != nil,
                    "The MP4 must contain the full duration and audio.")
        let generator = AVAssetImageGenerator(asset: video.asset)
        generator.maximumSize = CGSize(width: 4, height: 4)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        for (time, red) in [(0.5, false), (1.4, true), (2.6, false)] {
            let (frame, _) = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                        bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                context?.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            let (r, g) = (Int(rgba[0]), Int(rgba[1]))
            try require(red ? r > g + 30 : g > r + 30, "Exported frames must show A, the take, then B.")
        }
        let wave = scratch.appendingPathComponent("inserted-sequence.wav")
        try video.makeWave(at: wave)
        let pcm = try Data(contentsOf: wave).dropFirst(44)
        for (time, frequency, other) in [(0.5, 440.0, 880.0), (1.4, 880.0, 440.0), (2.6, 440.0, 880.0)] {
            let sample = pcm.dropFirst(Int(time * Double(SpeechWave.bytesPerSecond))).prefix(SpeechWave.bytesPerSecond / 5)
            try require(strength(of: frequency, in: sample) > 0.02 && strength(of: other, in: sample) < 0.01,
                        "Exported audio must follow A, the take, then B.")
        }
        print("PASS  Track 2 placement, ripple insertion, captions, undo/redo, and exported video/audio order")
    }

    @MainActor
    private static func verifyProjects(scratch: URL) async throws {
        let inputs = scratch.appendingPathComponent("Project Inputs", isDirectory: true)
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
        let primary = inputs.appendingPathComponent("Project Example.mp4")
        let take = inputs.appendingPathComponent("Project Take.mp4")
        try FileManager.default.copyItem(at: scratch.appendingPathComponent("source-tone.mp4"), to: primary)
        try FileManager.default.copyItem(at: scratch.appendingPathComponent("inserted-take.mp4"), to: take)

        let store = ProjectStore(directory: scratch.appendingPathComponent("Projects", isDirectory: true))
        let editor = EditorModel(projectStore: store)
        editor.reloadProjects()
        try require(editor.showsProjects && editor.projects.isEmpty, "A fresh library must open to Projects.")
        try require(editor.newProject() && editor.source == nil && !editor.showsProjects,
                    "New Project must open an empty editor.")
        editor.open(primary, size: .hd, framing: .fit, autoCaptions: false)
        try await waitForEditor(editor)
        let listed = try store.list().first
        try require(listed?.name == "Project Example" && editor.windowTitle == "Project Example.mp4",
                    "Dự án video thường phải giữ cách đặt tên cũ.")
        editor.seek(to: 1)
        editor.split()
        editor.importRecording(RecordingResult(url: take, size: nil), at: editor.recordingPlacement())
        try await waitForEditor(editor)
        guard let staged = editor.stagedRecordings.first else { throw CutError.message("Missing staged clip.") }
        editor.insertRecording(staged.id, at: 1)
        guard let inserted = editor.timeline?.clips.first(where: { $0.recordingID == staged.id }) else {
            throw CutError.message("Missing inserted clip.")
        }
        editor.moveVideo(inserted.segment, near: 0)
        let firstOrder = editor.timeline?.clips ?? []
        guard let last = firstOrder.last, firstOrder.map(\.recordingID) == [staged.id, nil, nil] else {
            throw CutError.message("Moving the take to the start must compact Track 1.")
        }
        editor.moveVideo(last.segment, near: firstOrder[1].start)
        let reordered = editor.timeline?.clips ?? []
        try require(reordered.map(\.segment) == [inserted.segment, last.segment, firstOrder[1].segment]
                    && reordered.first?.start == 0
                    && zip(reordered, reordered.dropFirst()).allSatisfy { abs($0.end - $1.start) < 0.000001 },
                    "Moving a clip in either direction must leave neighboring clips adjacent.")
        let caption = Caption(text: "sau", span: Span(start: 1.25, end: 1.5))
        let mappedTime = editor.timeline?.captionPositions([caption])[caption.id] ?? -1
        try require(abs(mappedTime - (inserted.source.duration + 0.25)) < 0.001,
                    "Captions must follow the reordered source clips.")
        editor.undo()
        try require(editor.timeline?.clips.map(\.segment) == firstOrder.map(\.segment), "Undo reorder failed.")
        editor.redo()
        try require(editor.timeline?.clips.map(\.segment) == reordered.map(\.segment), "Redo reorder failed.")

        let song = LibrarySong(title: "Project Music", artist: "Test", style: "Instrumental", source: nil,
                               license: nil, url: take)
        try await editor.addMusic(song, to: editor.projectID)
        editor.setSelectedMusicVolume(0.31)
        editor.setVideoFilter(.sunset)
        editor.captionStyle = .yellow
        editor.setTimelineZoom(2)
        try await Task.sleep(for: .milliseconds(450))
        let projects = try store.list()
        guard let project = projects.first else { throw CutError.message("Autosave did not create a project.") }
        let snapshot = try store.load(project.id)
        try require(projects.count == 1 && project.name == "Project Example"
                    && snapshot.settings.framing == .fit && snapshot.timelineZoom == 2
                    && snapshot.music.first?.volume == 0.31 && store.hasThumbnail(for: project.id),
                    "The project must autosave timeline settings, music, and a thumbnail.")
        try FileManager.default.removeItem(at: inputs)

        let reopened = EditorModel(projectStore: store)
        reopened.reloadProjects()
        try require(reopened.showsProjects && reopened.projects.map(\.id) == [project.id],
                    "Relaunch must list the saved project.")
        reopened.openProject(project.id)
        try await waitForEditor(reopened)
        let storedPrimary = try store.mediaURL(snapshot.primary, in: project.id)
        try require(!reopened.showsProjects
                    && reopened.timeline?.clips.map(\.segment) == reordered.map(\.segment)
                    && reopened.source?.url == storedPrimary
                    && reopened.videoFilter == .sunset && reopened.captionStyle == .yellow
                    && reopened.musicClips.first?.music.song.title == "Project Music"
                    && reopened.size == .hd && reopened.framing == .fit,
                    "The project must reopen with its own copies of the videos and audio and restore the edit.")
        let output = scratch.appendingPathComponent("Reopened-Project.mp4")
        let files = await withCheckedContinuation { continuation in
            reopened.export([VideoExportJob(size: .hd, url: output, tags: [])]) { continuation.resume(returning: $0) }
        }
        try require(files == [output], "Reopened projects must export successfully.")
        let exports = try store.load(project.id).exports
        try require(exports == [output].compactMap(ProjectExport.init) && exports?.count == 1,
                    "Bản xuất MP4 phải được lưu trong dự án cùng kích thước và ngày sửa đổi.")
        try require(reopened.newProject() && reopened.source == nil, "Starting over must clear the editor.")
        reopened.showProjectBrowser()
        try require(reopened.projects.map(\.id) == [project.id], "New Project must keep the project library.")
        print("PASS  Gapless Track 1 reorder, captions, undo/redo, saved project, independent media, reopening and export")
    }

    @MainActor
    private static func verifyProjectManagement(scratch: URL) async throws {
        let files = FileManager.default
        let root = scratch.appendingPathComponent("Project Management", isDirectory: true)
        let recordings = root.appendingPathComponent("Cut Recordings", isDirectory: true)
        let imports = root.appendingPathComponent("Imports", isDirectory: true)
        let trash = root.appendingPathComponent("Test Trash", isDirectory: true)
        for folder in [recordings, imports, trash] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let store = ProjectStore(directory: root.appendingPathComponent("Projects"), recordingsDirectory: recordings) { url in
            try FileManager.default.moveItem(at: url, to: trash.appendingPathComponent(url.lastPathComponent))
        }
        let primary = recordings.appendingPathComponent("Primary.mp4")
        try files.copyItem(at: scratch.appendingPathComponent("source-tone.mp4"), to: primary)
        let editor = EditorModel(projectStore: store)
        editor.open(primary, size: .hd, autoCaptions: false)
        try await waitForEditor(editor)
        try require(editor.outputSizes.contains(.landscape), "Video mở từ ngoài phải chọn được cỡ 16:9 cho YouTube.")
        editor.showProjectBrowser()
        guard let project = editor.projects.first else { throw CutError.message("Thiếu dự án để kiểm tra.") }
        let id = project.id
        let manifest = store.folder(for: id).appendingPathComponent("project.json")
        var oldJSON = try JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as! [String: Any]
        var oldMedia = oldJSON["primary"] as! [String: Any]
        oldMedia.removeValue(forKey: "recordedInCut")
        oldJSON["primary"] = oldMedia
        oldJSON.removeValue(forKey: "customName")
        oldJSON.removeValue(forKey: "exports")
        try JSONSerialization.data(withJSONObject: oldJSON).write(to: manifest)
        let legacy = try store.load(id)
        try require(legacy.version == 1 && legacy.customName == nil && legacy.exports == nil && legacy.displayName == "Primary",
                    "Dự án phiên bản 1 không có trường mới phải mở được và giữ tên mặc định.")

        let cover = root.appendingPathComponent("Bia.jpg")
        let sound = root.appendingPathComponent("Am thanh.m4a")
        let bytes = Data([1, 2, 3])
        for file in [cover, sound] { try bytes.write(to: file) }
        editor.recordProjectExports([cover, sound].compactMap(ProjectExport.init), for: editor.projectID)
        let marker = store.folder(for: id).appendingPathComponent("extra")
        try bytes.write(to: marker)
        editor.minimumPause = 0.82
        guard let firstCopy = await editor.duplicateProject(id), let secondCopy = await editor.duplicateProject(id) else {
            throw CutError.message(editor.error ?? "Không sao chép được dự án.")
        }
        let copy = try store.load(firstCopy)
        try require(editor.projects.map(\.name) == ["Primary copy 2", "Primary copy", "Primary"]
                    && copy.exports == [] && copy.settings.minimumPause == 0.82,
                    "Bản sao phải đứng đầu, có tên riêng, giữ chỉnh sửa đang chờ và có danh sách xuất rỗng.")
        let copyMarker = store.folder(for: firstCopy).appendingPathComponent("extra")
        let copiedBytes = try Data(contentsOf: copyMarker)
        try Data([9]).write(to: copyMarker)
        let originalBytes = try Data(contentsOf: marker)
        try require(copiedBytes == bytes && originalBytes == bytes, "Sửa tệp trong bản sao phải giữ nguyên dự án gốc.")

        let order = editor.projects.map(\.id)
        let previousDate = try store.load(id).updatedAt
        editor.renameProject(id, to: "  Tập / Mới: 1  ")
        let renamed = try store.load(id)
        try require(renamed.updatedAt == previousDate && editor.projects.map(\.id) == order
                    && editor.projects.last?.name == "Tập / Mới: 1", "Đổi tên phải giữ ngày sửa và thứ tự thẻ.")
        editor.minimumPause = 0.91
        try await Task.sleep(for: .milliseconds(450))
        let autosaved = try store.load(id)
        try require(autosaved.customName == "Tập / Mới: 1" && autosaved.settings.minimumPause == 0.91,
                    "Tự lưu dự án còn trong trình dựng phải giữ tên mới.")
        editor.openProject(id)
        try require(editor.windowTitle == "Tập / Mới: 1" && editor.defaultExportName == "Tập Mới 1-Cut",
                    "Tên riêng phải hiện trên cửa sổ và tên xuất phải bỏ ký tự phân cách đường dẫn.")
        editor.showProjectBrowser()
        editor.renameProject(id, to: " \n ")
        let automatic = try store.load(id)
        try require(automatic.customName == nil && automatic.displayName == "Primary", "Tên trống phải khôi phục tên mặc định.")
        print("PASS  Dự án cũ, đổi tên qua tự lưu và bản sao độc lập")

        editor.openProject(id)
        let take = scratch.appendingPathComponent("inserted-take.mp4")
        let owned = recordings.appendingPathComponent("Recording.mp4")
        let mismatched = recordings.appendingPathComponent("Changed recording.mp4")
        let outside = imports.appendingPathComponent("Imported.mp4")
        let sameName = recordings.appendingPathComponent(outside.lastPathComponent)
        for input in [owned, mismatched, outside, sameName] { try files.copyItem(at: take, to: input) }
        for input in [owned, mismatched, outside] {
            editor.importRecording(RecordingResult(url: input, size: nil), at: editor.recordingPlacement())
            try await waitForEditor(editor)
        }
        try bytes.write(to: mismatched)
        try Data([4, 5, 6]).write(to: sound)
        try files.setAttributes([.modificationDate: Date(timeIntervalSince1970: 100)], ofItemAtPath: sound.path)
        editor.showProjectBrowser()
        guard let plan = editor.projectDeletion(id) else { throw CutError.message("Thiếu danh sách tệp chuyển vào Thùng rác.") }
        // The store shortens /private/var to /var, so both sides are resolved.
        func paths(_ urls: [URL]) -> [String] { urls.map { $0.resolvingSymlinksInPath().path } }
        try require(paths(plan.recordings) == paths([owned]) && paths(plan.exports) == paths([cover]),
                    "Chỉ lấy bản ghi đúng kích thước và tệp xuất còn khớp, bỏ qua bản ghi dùng chung và tệp nhập ngoài.")

        let session = editor.projectID
        editor.minimumPause = 0.93
        editor.deleteProject(plan)
        editor.recordProjectExports([sound].compactMap(ProjectExport.init), for: session)
        try await Task.sleep(for: .milliseconds(450))
        try require(editor.error == nil && editor.source == nil && editor.flushProject(force: true)
                    && !files.fileExists(atPath: store.folder(for: id).path),
                    "Tự lưu, một tác vụ xuất cũ và lưu khi thoát không được tạo lại dự án đã xóa.")
        let moved = Set(try files.contentsOfDirectory(atPath: trash.path))
        try require(moved == Set([id.uuidString, owned.lastPathComponent, cover.lastPathComponent])
                    && [primary, mismatched, outside, sameName, sound].allSatisfy { files.fileExists(atPath: $0.path) },
                    "Chỉ chuyển đúng thư mục dự án và các tệp đã xác nhận vào Thùng rác thử nghiệm.")
        let remaining = try store.list()
        try require(remaining.map(\.id) == [secondCopy, firstCopy], "Xóa dự án gốc phải giữ cả hai bản sao.")
        let shared = try store.deletion(for: firstCopy)
        try require(shared.recordings.isEmpty, "Còn một bản sao khác thì phải giữ bản quay gốc.")
        editor.deleteProject(shared)
        let lastCopy = try store.deletion(for: secondCopy)
        try require(paths(lastCopy.recordings) == paths([primary]), "Bản sao cuối cùng có thể chuyển bản quay gốc vào Thùng rác.")
        print("PASS  Chọn đúng tệp vào Thùng rác và không tạo lại dự án đã xóa")
    }

    @MainActor
    private static func waitForEditor(_ editor: EditorModel) async throws {
        for _ in 0..<300 {
            if !editor.busy {
                try require(editor.error == nil, editor.error ?? "")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw CutError.message("The editor import timed out.")
    }

    @MainActor
    private static func verifySystemAudioModes() throws {
        let controller = RecordingController()
        try require(!controller.systemAudio, "Quay màn hình mặc định không thu tiếng máy.")
        controller.mode = .app
        try require(controller.systemAudio, "Quay ứng dụng mặc định thu tiếng máy.")
        for mode in [RecordingMode.screen, .webcam, .screenWithWebcam] {
            controller.mode = mode
            try require(!controller.systemAudio, "Rời chế độ ứng dụng phải khôi phục lựa chọn tắt tiếng máy.")
            controller.mode = .app
        }
        controller.mode = .screen
        controller.systemAudio = true
        controller.mode = .app
        controller.systemAudio = false
        controller.mode = .screenWithWebcam
        try require(controller.systemAudio, "Tắt tiếng máy trong chế độ ứng dụng không được đổi lựa chọn quay màn hình.")
        controller.mode = .app
        try require(!controller.systemAudio, "Chế độ ứng dụng phải nhớ lựa chọn tiếng máy riêng.")
    }

    private static func verifyAppScenes() throws {
        let display = CGRect(x: -1000, y: 0, width: 1000, height: 800)
        let displays: [(id: CGDirectDisplayID, frame: CGRect)] = [(1, CGRect(x: 0, y: 0, width: 1400, height: 900)), (2, display)]
        let chat = AppWindow(id: 10, process: 5, frame: CGRect(x: -900, y: 100, width: 400, height: 300))
        let moved = AppWindow(id: 10, process: 5, frame: CGRect(x: 300, y: 50, width: 400, height: 300))
        let call = AppWindow(id: 11, process: 6, frame: CGRect(x: -450, y: 50, width: 600, height: 300))
        let area = AppArea(window: 10, unit: CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5))
        func scene(_ windows: [AppWindow], _ area: AppArea? = nil) -> AppScene? {
            AppScene(windows: windows, area: area, displays: displays)
        }
        try require(scene([chat]) == scene([moved]) && scene([chat])?.area == CGRect(x: 0, y: 0, width: 400, height: 300),
                    "A single window must be captured by itself, so that moving it changes nothing.")
        try require(scene([chat, call])?.source == .display(2, [5, 6])
                    && scene([chat, call])?.area == CGRect(x: 100, y: 50, width: 900, height: 350),
                    "A chat window and its call window must both fit in the picture, clipped to their display.")
        try require(scene([chat, call], area) == scene([moved], area)
                    && scene([chat], area)?.area == CGRect(x: 200, y: 0, width: 200, height: 150),
                    "A selected area must stay with its window.")
        try require(scene([call], area) == nil && scene([], area) == nil,
                    "Mất cửa sổ đã chọn vùng thì phải yêu cầu chọn lại.")
        func helper(_ id: String, _ name: String, _ path: String?) -> Bool {
            AppWindow.isHelper(identifier: id, name: name, path: path, ofIdentifier: "com.vng.zalo", name: "Zalo",
                               path: "/Applications/Zalo.app")
        }
        try require(helper("x", "x", "/Applications/Zalo.app/Contents/Call.app") && helper("com.vng.zalo.call", "x", nil)
                    && helper("com.vng.ZaloCall", "Zalo Call", nil) && !helper("com.vng.other", "Other", nil)
                    && !helper("net.whatsapp.WhatsApp", "WhatsApp", "/Applications/WhatsApp.app"),
                    "Only the app's own call helpers may join the recording.")
        let size = CGSize(width: 400, height: 200)
        try require(AreaPicker.unit(from: CGPoint(x: 300, y: 150), to: CGPoint(x: 100, y: 50), in: size)
                        == CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
                    && AreaPicker.unit(from: CGPoint(x: 9, y: 9), to: CGPoint(x: 12, y: 9), in: size) == nil,
                    "A drag in any direction must select an area, and a click must select the whole app.")
        print("PASS  App windows, call helpers and selected areas")
    }

    @MainActor
    private static func verifyShortcuts() throws {
        for command in CutCommand.allCases {
            let conflict = ShortcutStore(defaults: UserDefaults(suiteName: "cut-test-empty")!)
                .conflict(command.defaultShortcut, for: command)
            try require(conflict == nil, "The default shortcut for \(command) is also used by \(conflict?.rawValue ?? "").")
        }
        let suite = "cut-test-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CutError.message("No test defaults.") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ShortcutStore(defaults: defaults)
        store.set(Shortcut("k", [.command, .shift]), for: .record)
        try require(store.conflict(Shortcut("k", [.shift, .command]), for: .export) == .record
                    && store.conflict(Shortcut("r"), for: .split) == nil
                    && ShortcutStore(defaults: defaults)[.record].label == "⇧⌘K",
                    "A changed shortcut must be saved and protected from reuse.")
        store.reset()
        try require(ShortcutStore(defaults: defaults)[.record] == CutCommand.record.defaultShortcut, "Reset must restore defaults.")
        print("PASS  Default and customized shortcuts")
    }

    /// Feeds the writer what a call produces: a picture that stops changing, Mac sound,
    /// and a microphone that changes format when headphones connect, with a pause between.
    private static func verifyAppMovie(scratch: URL) async throws {
        let url = scratch.appendingPathComponent("App call.mp4")
        let writer = try MovieWriter(url: url, width: 320, height: 240, systemAudio: true, microphone: true)
        func time(_ seconds: Double) -> CMTime { CMTime(seconds: 100 + seconds, preferredTimescale: 48_000) }
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pixels)
        guard let pixels else { throw CutError.message("No test picture.") }
        for step in 0..<400 {
            let now = Double(step) / 100
            if step == 100 { writer.pause(at: time(1)) }
            if step == 200 { writer.resume(at: time(2)) }
            if step < 50, step % 5 == 0 {
                var format: CMVideoFormatDescription?
                CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: pixels, formatDescriptionOut: &format)
                guard let format else { throw CutError.message("No test picture format.") }
                writer.appendPicture(try CMSampleBuffer(imageBuffer: pixels, formatDescription: format, sampleTiming:
                    CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: time(now), decodeTimeStamp: .invalid)))
            }
            // While paused, the Mac plays a sound that must not be in the file.
            let paused = (100..<200).contains(step)
            writer.appendSystemAudio(try tone(paused ? 1500 : 440, at: now, rate: 48_000, channels: 2, time: time(now)))
            let headset = step >= 300
            writer.appendMicrophone(try tone(880, at: now, rate: headset ? 16_000 : 48_000, channels: headset ? 1 : 2, time: time(now)))
            try await Task.sleep(for: .milliseconds(2))
        }
        writer.end(at: time(4))
        try await writer.finish()
        let source = try await SourceVideo(url: url)
        try require(abs(source.bounds.duration - 3) < 0.1, "The picture must last as long as the call: \(source.bounds.duration).")
        let result = try await RecordingFiles.finishScreen([url], at: url)
        let movie = try await SourceVideo(url: result.url)
        let wave = scratch.appendingPathComponent("App call.wav")
        try movie.makeWave(at: wave)
        let pcm = try Data(contentsOf: wave).dropFirst(44)
        for start in [0.4, 1.4, 2.4] {
            let part = pcm.dropFirst(Int(start * Double(SpeechWave.sampleRate)) * 2).prefix(SpeechWave.bytesPerSecond / 4)
            let levels = [440.0, 880, 1500].map { strength(of: $0, in: part) }
            try require(levels[0] > 0.01 && levels[1] > 0.01 && levels[2] < 0.002,
                        "Both sides must be heard at \(start) s, before and after headphones connect: \(levels).")
        }
        try require(abs(movie.bounds.duration - 3) < 0.1, "Mixing the sound must keep the full picture.")
        print("PASS  App call with both sides, a pause, a still picture and a microphone change")
    }

    private static func tone(_ frequency: Double, at start: Double, rate: Double, channels: UInt32, time: CMTime) throws -> CMSampleBuffer {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: channels),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate / 100)) else {
            throw CutError.message("No test sound.")
        }
        buffer.frameLength = buffer.frameCapacity
        for channel in 0..<Int(channels) {
            for frame in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![channel][frame] = Float(0.3 * sin(2 * .pi * frequency * (start + Double(frame) / rate)))
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)), presentationTimeStamp: time,
                                        decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
                             formatDescription: format.formatDescription, sampleCount: CMItemCount(buffer.frameLength),
                             sampleTimingEntryCount: 1, sampleTimingArray: &timing, sampleSizeEntryCount: 0,
                             sampleSizeArray: nil, sampleBufferOut: &sample)
        guard let sample, CMSampleBufferSetDataBufferFromAudioBufferList(sample, blockBufferAllocator: nil,
            blockBufferMemoryAllocator: nil, flags: 0, bufferList: buffer.audioBufferList) == noErr else {
            throw CutError.message("No test sound.")
        }
        return sample
    }

    private static func verifyPanelPlacement() throws {
        let screen = CGRect(x: -1440, y: 48, width: 1440, height: 820)
        let webcam = RecordingPanelGeometry.webcamFrame(on: screen)
        let outside = CGPoint(x: screen.maxX + 100, y: screen.minY - 100)
        let clamped = RecordingPanelGeometry.constrainedOrigin(outside, size: webcam.size, on: screen)
        try require(webcam.width == webcam.height && screen.contains(webcam) && webcam.midX > screen.midX
                    && screen.contains(CGRect(origin: clamped, size: webcam.size)) && clamped.x == screen.maxX - webcam.width,
                    "The circular webcam must start and stay inside the selected display, including on a secondary screen.")
        let setup = RecordingPanelGeometry.frame(size: CGSize(width: 486, height: 80), screen: screen)
        let portrait = RecordingPanelGeometry.frame(size: CGSize(width: 188, height: 352), screen: screen,
                                                      preservingTopLeftOf: setup)
        try require(screen.contains(portrait) && portrait.maxY == setup.maxY && portrait.minX == setup.minX,
                    "The webcam preview should grow downward from the visible toolbar position.")
        let dragged = CGRect(x: -245, y: 45, width: 188, height: 84)
        let resized = RecordingPanelGeometry.frame(size: portrait.size, screen: screen, preservingTopLeftOf: dragged)
        try require(screen.contains(resized) && resized.minX == dragged.minX && resized.minY > screen.minY,
                    "A moved toolbar must stay on-screen when the webcam preview opens.")
    }

    @MainActor
    private static func verifyCameraStop(at outputURL: URL) async throws {
        let (events, interruption) = AsyncStream<RecordingEvent>.makeStream()
        let unexpected = CameraRecorder { interruption.yield($0) }
        let fileOutput = AVCaptureMovieFileOutput()
        unexpected.fileOutput(fileOutput, didFinishRecordingTo: outputURL, from: [], error: nil)
        var observed = events.makeAsyncIterator()
        guard case .failed = await observed.next() else {
            throw CutError.message("An unexpected end to webcam recording must be reported.")
        }
        interruption.finish()

        let (stopEvents, requested) = AsyncStream<RecordingEvent>.makeStream()
        let stopped = CameraRecorder { requested.yield($0) }
        stopped.fileOutput(fileOutput, didPauseRecordingTo: outputURL, from: [])
        stopped.fileOutput(fileOutput, didResumeRecordingTo: outputURL, from: [])
        stopped.stop()
        stopped.fileOutput(fileOutput, didFinishRecordingTo: outputURL, from: [], error: nil)
        var observedStop = stopEvents.makeAsyncIterator()
        guard case .paused = await observedStop.next(), case .resumed = await observedStop.next(),
              case .finished = await observedStop.next() else {
            throw CutError.message("The webcam must report pause, resume, and a successful stop in order.")
        }
        requested.finish()
    }

    private static func strength(of frequency: Double, in data: Data.SubSequence) -> Double {
        var real = 0.0
        var imaginary = 0.0
        let bytes = Array(data)
        let count = bytes.count / 2
        guard count > 0 else { return 0 }
        for index in 0..<count {
            let bits = UInt16(bytes[index * 2]) | UInt16(bytes[index * 2 + 1]) << 8
            let value = Double(Int16(bitPattern: bits)) / 32768
            let angle = 2 * Double.pi * frequency * Double(index) / Double(SpeechWave.sampleRate)
            real += value * cos(angle)
            imaginary += value * sin(angle)
        }
        return hypot(real, imaginary) / Double(count)
    }

    private static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CutError.message(message) }
    }
}
