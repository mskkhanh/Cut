import Foundation

struct CutPreset: Codable, Identifiable {
    var id = UUID()
    let name: String
    let settings: PresetSettings
    let music: PresetMusic
}

struct PresetSettings: Codable {
    var size: OutputSize
    var framing: Framing
    var captionStyle: SubtitleStyle
    var captionsApplied: Bool
    var filter: VideoFilter
    var minimumPause: Double
    var pauseThreshold: Double?
}

enum PresetMusic: Codable {
    struct Clip: Codable {
        let song: LibrarySong
        let start: Double
        let length: Double
        let volume: Double
    }

    case loop(song: LibrarySong, volume: Double)
    case clips([Clip])

    init(_ music: [MusicClip], duration: Double) {
        let clips = music.sorted { $0.start < $1.start }
        if let first = clips.first, let last = clips.last, abs(first.start) < 0.001,
           last.end >= duration - 0.001,
           clips.allSatisfy({ $0.music.song.id == first.music.song.id && $0.volume == first.volume }),
           clips.dropLast().allSatisfy({ abs($0.length - first.music.duration) < 0.001 }),
           zip(clips, clips.dropFirst()).allSatisfy({ abs($0.end - $1.start) < 0.001 }) {
            self = .loop(song: first.music.song, volume: first.volume)
        } else {
            self = .clips(clips.map { Clip(song: $0.music.song, start: $0.start, length: $0.length, volume: $0.volume) })
        }
    }

    func loadClips(duration: Double) async throws -> [MusicClip] {
        switch self {
        case .loop(let song, let volume):
            let source = try await loadSong(song)
            return MusicClip.fill(source, duration: duration).map { clip in
                var clip = clip
                clip.volume = volume
                return clip
            }
        case .clips(let clips):
            var sources: [URL: MusicSource] = [:]
            var result: [MusicClip] = []
            for clip in clips {
                let source: MusicSource
                if let loaded = sources[clip.song.id] {
                    source = loaded
                } else {
                    source = try await loadSong(clip.song)
                    sources[clip.song.id] = source
                }
                result.append(MusicClip(music: source, start: clip.start,
                                        length: min(clip.length, source.duration), volume: clip.volume))
            }
            return result
        }
    }

    private func loadSong(_ song: LibrarySong) async throws -> MusicSource {
        do {
            try await MusicLibrary.ensureLocal(song)
            return try await MusicSource(song: song, preserveForEditing: true)
        } catch {
            throw CutError.message("Could not load \(song.title). \(error.localizedDescription)")
        }
    }
}
