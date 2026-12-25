import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PublishingConnections: ObservableObject {
    @Published private(set) var youtube: PublishAccount<YouTubeLogin>?
    @Published private(set) var loadError: String?

    func load() {
        var errors: [String] = []
        do { youtube = try PublishingKeychain.read(.youtube) }
        catch { errors.append("YouTube: " + error.localizedDescription) }
        loadError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    func connectYouTube(_ client: YouTubeCredentials) async throws {
        let grant = try await YouTubeOAuth.authorize(clientID: client.clientID)
        let account = try await YouTubeAPI().connect(client: client, callback: grant)
        try Task.checkCancellation()
        try PublishingKeychain.save(account, for: .youtube)
        youtube = account
    }

    func disconnect(_ destination: PublishDestination) throws {
        try PublishingKeychain.remove(destination)
        if destination == .youtube { youtube = nil }
    }
}

struct PublishingSetup: View {
    @ObservedObject var connections: PublishingConnections
    let close: () -> Void
    private var googleFile = State<String?>(initialValue: nil)
    private var googleClient = State<YouTubeCredentials?>(initialValue: nil)
    private var chooseFile = State<Bool>(initialValue: false)
    private var error = State<String?>(initialValue: nil)
    private var operation = State<Task<Void, Never>?>(initialValue: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Channel Connections").font(.headline)
            youtube
            Divider()
            spotify
            if let message = error.wrappedValue ?? connections.loadError {
                Text(message).foregroundStyle(.red).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                if operation.wrappedValue != nil {
                    ProgressView().controlSize(.small)
                    Button("Cancel Connection") { operation.wrappedValue?.cancel() }
                }
                Spacer()
                Button("Back", action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(operation.wrappedValue != nil)
            }
        }
        .padding(20)
        .frame(width: 418)
        .buttonStyle(CutButtonStyle())
        .textFieldStyle(.roundedBorder)
        .onDisappear { operation.wrappedValue?.cancel() }
        .fileImporter(isPresented: chooseFile.projectedValue, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                googleClient.wrappedValue = try YouTubeCredentials.importDesktopJSON(Data(contentsOf: url))
                googleFile.wrappedValue = url.lastPathComponent
                error.wrappedValue = nil
            } catch {
                googleClient.wrappedValue = nil
                googleFile.wrappedValue = nil
                self.error.wrappedValue = error.localizedDescription
            }
        }
    }

    private var youtube: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("YouTube", systemImage: "play.rectangle").fontWeight(.semibold)
            if let account = connections.youtube {
                HStack {
                    Text(account.name).textSelection(.enabled)
                    Spacer()
                    Button("Reconnect") { run { try await connections.connectYouTube(account.credential.client) } }
                        .help("Sign in again with the same Google client")
                    Button("Disconnect") { disconnect(.youtube) }
                }
            } else {
                Text("Enable YouTube Data API v3 in Google Cloud, configure OAuth consent, then create a Desktop app OAuth client. Publish the app to production in Google Cloud. In testing, Google ends the sign-in after 7 days.")
                    .foregroundStyle(.secondary).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                Link("Open Google Cloud", destination: URL(string: "https://console.cloud.google.com/apis/credentials")!)
                    .font(.caption)
                HStack(spacing: 7) {
                    Button("Import OAuth JSON…") { chooseFile.wrappedValue = true }
                    Text(googleFile.wrappedValue ?? "").lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Button("Connect") {
                        guard let client = googleClient.wrappedValue else { return }
                        run {
                            try await connections.connectYouTube(client)
                            googleFile.wrappedValue = nil
                            googleClient.wrappedValue = nil
                        }
                    }
                    .accessibilityLabel("Connect YouTube")
                    .disabled(googleClient.wrappedValue == nil)
                }
            }
        }
        .disabled(operation.wrappedValue != nil)
    }

    private var spotify: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("Spotify", systemImage: "waveform").fontWeight(.semibold)
            Text("Spotify does not let other apps upload. Cut saves the sound, copies the title and opens the upload page, where you sign in. For Apple Podcasts, the show there must use the RSS feed from Spotify.")
                .foregroundStyle(.secondary).font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Link("Open Spotify", destination: URL(string: "https://creators.spotify.com")!)
                Link("Open Apple Podcasts Connect", destination: URL(string: "https://podcastsconnect.apple.com")!)
            }
            .font(.caption)
        }
    }

    private func disconnect(_ destination: PublishDestination) {
        do {
            try connections.disconnect(destination)
            error.wrappedValue = nil
        } catch {
            self.error.wrappedValue = error.localizedDescription
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        error.wrappedValue = nil
        operation.wrappedValue = Task { @MainActor in
            defer { operation.wrappedValue = nil }
            do { try await action() }
            catch where Task.isCancelled {}
            catch { self.error.wrappedValue = publishingMessage(error) }
        }
    }
}

struct PublishRequest {
    let project: UUID
    var plan: PublishPlan
    let files: [URL]
    let youtube: PublishAccount<YouTubeLogin>?
    var title: String?
    /// The thumbnail for a wide podcast video.
    let cover: URL?
    let youtubeFile: URL?
    var spotifyFile: URL?
}

struct PublishSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: PublishRequest
    let destination: PublishDestination
    let titleChanged: (String) -> Void
    let openSpotifyAfterDismissal: (URL) -> Void
    private var selected: State<URL>
    private var title: State<String>
    private var description = State<String>(initialValue: "")
    private var tags = State<String>(initialValue: "")
    private var visibility = State<YouTubeVisibility>(initialValue: .private)
    private var podcasts = State<(shows: [YouTubeAPI.Podcast], canAdd: Bool)?>(initialValue: nil)
    private var podcast = State<YouTubeAPI.Podcast?>(initialValue: nil)
    private var podcastError = State<String?>(initialValue: nil)
    private var forChildren = State<Bool?>(initialValue: nil)
    private var confirmsGuidelines = State<Bool>(initialValue: false)
    private var operation = State<Task<Void, Never>?>(initialValue: nil)
    private var percent = State<Double>(initialValue: 0)
    private var error = State<String?>(initialValue: nil)
    private var receipt = State<String?>(initialValue: nil)
    private var link = State<URL?>(initialValue: nil)

    init(request: PublishRequest, destination: PublishDestination, titleChanged: @escaping (String) -> Void,
         openSpotifyAfterDismissal: @escaping (URL) -> Void) {
        self.request = request
        self.destination = destination
        self.titleChanged = titleChanged
        self.openSpotifyAfterDismissal = openSpotifyAfterDismissal
        let file = (destination == .youtube ? request.youtubeFile : nil) ?? request.files[0]
        selected = State(initialValue: file)
        title = State(initialValue: String((request.title ?? file.deletingPathExtension().lastPathComponent).prefix(100)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Text(heading).font(.headline)
            if let text = receipt.wrappedValue {
                Text(text).fixedSize(horizontal: false, vertical: true)
                if let url = link.wrappedValue { Link("Open on YouTube", destination: url) }
            } else {
                details.disabled(operation.wrappedValue != nil)
            }
            if let message = error.wrappedValue {
                Text(message).foregroundStyle(.red).font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if operation.wrappedValue != nil, destination == .spotify {
                HStack {
                    ProgressView().controlSize(.small)
                    Spacer()
                    Button("Cancel") { operation.wrappedValue?.cancel() }
                }
            } else if operation.wrappedValue != nil {
                HStack(spacing: 10) {
                    ProgressView(value: percent.wrappedValue)
                    Text(percent.wrappedValue.formatted(.percent.precision(.fractionLength(0)))).monospacedDigit()
                }
                Text(percent.wrappedValue >= 1 ? "Waiting for confirmation…" : "Uploading…")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Cancel Upload") { operation.wrappedValue?.cancel() }
            } else {
                HStack {
                    Spacer()
                    if receipt.wrappedValue != nil {
                        Button(request.plan.hasNext ? "Next" : "Done") { dismiss() }.keyboardShortcut(.defaultAction)
                    } else {
                        Button(request.plan.hasNext ? "Skip" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                        Button(actionLabel, action: submit).disabled(!ready)
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 430)
        .buttonStyle(CutButtonStyle())
        .textFieldStyle(.roundedBorder)
        .interactiveDismissDisabled(operation.wrappedValue != nil)
        .onExitCommand {
            // Escape must not stop an upload.
            if operation.wrappedValue == nil { dismiss() }
            else if destination == .spotify { operation.wrappedValue?.cancel() }
        }
        .onChange(of: title.wrappedValue) { _, value in titleChanged(value) }
        .onDisappear { operation.wrappedValue?.cancel() }
        .task { await loadPodcasts() }
    }

    private static let lastPodcast = "youtubePodcast"

    private func loadPodcasts() async {
        guard destination == .youtube, let connection = request.youtube else { return }
        do {
            let found = try await YouTubeAPI().podcasts(connection: connection)
            podcasts.wrappedValue = found
            let last = UserDefaults.standard.string(forKey: Self.lastPodcast)
            if found.canAdd { podcast.wrappedValue = found.shows.first { $0.id == last } }
        } catch where Task.isCancelled {
        } catch { podcastError.wrappedValue = publishingMessage(error) }
    }

    @ViewBuilder private var podcastPicker: some View {
        if let found = podcasts.wrappedValue {
            if found.shows.isEmpty {
                HStack {
                    Text("Podcast")
                    Spacer()
                    Link("Create a podcast in YouTube Studio", destination: URL(string: "https://studio.youtube.com")!).font(.caption)
                }
            } else {
                Picker("Podcast", selection: podcast.projectedValue) {
                    Text("None").tag(nil as YouTubeAPI.Podcast?)
                    ForEach(found.shows) { show in Text(show.title).tag(show as YouTubeAPI.Podcast?) }
                }
                .disabled(!found.canAdd)
                if !found.canAdd {
                    Text("To add videos to a podcast, open Export → Connections… and click Reconnect.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } else if let message = podcastError.wrappedValue {
            Text(message).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        } else {
            HStack {
                Text("Podcast")
                Spacer()
                ProgressView().controlSize(.mini)
            }
        }
    }

    private var heading: String {
        switch destination {
        case .youtube: "Upload to YouTube"
        default: "New Spotify Episode"
        }
    }

    private var actionLabel: String {
        switch destination {
        case .youtube: "Upload"
        default: "Open Spotify"
        }
    }

    private var ready: Bool {
        switch destination {
        case .youtube:
            request.youtube != nil && forChildren.wrappedValue != nil
                && confirmsGuidelines.wrappedValue
                && youtubeDetails.issue == nil
        case .spotify: true
        case .local: false
        }
    }

    private var youtubeDetails: YouTubePost.Snippet {
        .init(title: title.wrappedValue, description: description.wrappedValue, tagInput: tags.wrappedValue)
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 9) {
            if request.files.count > 1 {
                Picker("Video", selection: selected.projectedValue) {
                    ForEach(request.files, id: \.self) { file in
                        Text(file.lastPathComponent).lineLimit(1).tag(file)
                    }
                }
            } else {
                Text(selected.wrappedValue.lastPathComponent)
                    .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
            if destination == .youtube, let account = request.youtube?.name {
                Label(account, systemImage: "person.crop.circle")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Title").font(.caption)
                TextField("Title", text: title.projectedValue).accessibilityLabel("Title")
            }
            if destination == .youtube {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Description").font(.caption)
                    TextField("Optional", text: description.projectedValue, axis: .vertical)
                        .lineLimit(2...4)
                        .accessibilityLabel("Description")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("YouTube Tags").font(.caption)
                    TextField("Separate tags with commas", text: tags.projectedValue)
                        .accessibilityLabel("YouTube Tags")
                }
                if let issue = youtubeDetails.issue {
                    Text(issue).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                podcastPicker
                Picker("Visibility", selection: visibility.projectedValue) {
                    ForEach(YouTubeVisibility.allCases) { value in Text(value.rawValue.capitalized).tag(value) }
                }
                Picker("Audience", selection: forChildren.projectedValue) {
                    Text("Select audience").tag(nil as Bool?)
                    Text("Made for kids").tag(true as Bool?)
                    Text("Not made for kids").tag(false as Bool?)
                }
                Toggle(isOn: confirmsGuidelines.projectedValue) {
                    Link("This video follows YouTube’s Community Guidelines",
                         destination: URL(string: "https://www.youtube.com/howyoutubeworks/policies/community-guidelines/")!)
                }
                .toggleStyle(.checkbox)
                .font(.caption)
            } else {
                Text("Cut saves the sound as M4A, copies this title and opens Spotify. Drop the file on the page, then paste the title. For a podcast, the cover is in Downloads.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private static func isWide(_ file: URL) async -> Bool {
        guard let track = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize) else { return false }
        return size.width > size.height
    }

    private func submit() {
        guard ready else { return }
        let file = selected.wrappedValue
        error.wrappedValue = nil
        if destination == .spotify {
            run {
                let sound = try await SpotifyEpisode.saveSound(of: file)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(title.wrappedValue, forType: .string)
                openSpotifyAfterDismissal(sound)
                dismiss()
            }
            return
        }
        percent.wrappedValue = 0
        let report: @Sendable (Double) -> Void = { value in
            Task { @MainActor in
                if operation.wrappedValue != nil { percent.wrappedValue = max(percent.wrappedValue, value) }
            }
        }
        if destination == .youtube, let connection = request.youtube, let audience = forChildren.wrappedValue {
            let post = YouTubePost(snippet: youtubeDetails,
                                   status: .init(privacyStatus: visibility.wrappedValue, selfDeclaredMadeForKids: audience))
            let show = podcast.wrappedValue
            UserDefaults.standard.set(show?.id, forKey: Self.lastPodcast)
            run {
                let video = try await YouTubeAPI().upload(file: file, post: post, connection: connection, progress: report)
                link.wrappedValue = video.url
                let detail = video.status?.privacyStatus.map { " Visibility: \($0.capitalized)." } ?? ""
                receipt.wrappedValue = "YouTube received the video." + detail
                // The video is on YouTube by now, so a problem below must not look like a failed upload.
                var problems: [String] = []
                if let cover = request.cover, await Self.isWide(file) {
                    do { try await YouTubeAPI().setThumbnail(cover, for: video, connection: connection) }
                    catch { problems.append(publishingMessage(error) + " The picture is in Downloads.") }
                }
                if let show {
                    do {
                        try await YouTubeAPI().add(video, to: show, connection: connection)
                        receipt.wrappedValue = "YouTube received the video and added it to \(show.title)." + detail
                    } catch { problems.append(publishingMessage(error) + " Add it in YouTube Studio.") }
                }
                if !problems.isEmpty { self.error.wrappedValue = problems.joined(separator: "\n") }
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        operation.wrappedValue = Task { @MainActor in
            defer { operation.wrappedValue = nil }
            do { try await action() }
            catch where Task.isCancelled {
                if destination != .spotify { self.error.wrappedValue = "Upload canceled. Check the platform before retrying." }
            } catch {
                self.error.wrappedValue = publishingMessage(error)
            }
        }
    }
}

private func publishingMessage(_ error: Error) -> String {
    if error is URLError { return "The connection was interrupted. Check the platform before retrying." }
    return error.localizedDescription
}
