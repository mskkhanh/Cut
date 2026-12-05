import AppKit
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class PublishingConnections: ObservableObject {
    @Published private(set) var youtube: PublishAccount<YouTubeLogin>?
    @Published private(set) var tiktok: PublishAccount<String>?
    @Published private(set) var loadError: String?

    func load() {
        var errors: [String] = []
        do { youtube = try PublishingKeychain.read(.youtube) }
        catch { errors.append("YouTube: " + error.localizedDescription) }
        do { tiktok = try PublishingKeychain.read(.tiktok) }
        catch { errors.append("TikTok: " + error.localizedDescription) }
        loadError = errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    func connectYouTube(_ client: YouTubeCredentials) async throws {
        let grant = try await YouTubeOAuth.authorize(clientID: client.clientID)
        let account = try await YouTubeAPI().connect(client: client, callback: grant)
        try Task.checkCancellation()
        try PublishingKeychain.save(account, for: .youtube)
        youtube = account
    }

    func connectTikTok(_ token: String) async throws {
        let account = try await TikTokAPI().account(token)
        try Task.checkCancellation()
        try PublishingKeychain.save(account, for: .tiktok)
        tiktok = account
    }

    func disconnect(_ destination: PublishDestination) throws {
        try PublishingKeychain.remove(destination)
        if destination == .youtube { youtube = nil }
        if destination == .tiktok { tiktok = nil }
    }

    func accountName(for destination: PublishDestination) -> String? {
        switch destination {
        case .youtube: youtube?.name
        case .tiktok: tiktok?.name
        default: nil
        }
    }

    static let tiktokStudio = URL(string: "https://www.tiktok.com/tiktokstudio/upload")!
}

struct PublishingSetup: View {
    @ObservedObject var connections: PublishingConnections
    let close: () -> Void
    private var googleFile = State<String?>(initialValue: nil)
    private var googleClient = State<YouTubeCredentials?>(initialValue: nil)
    private var chooseFile = State<Bool>(initialValue: false)
    private var tiktokToken = State<String>(initialValue: "")
    private var error = State<String?>(initialValue: nil)
    private var operation = State<Task<Void, Never>?>(initialValue: nil)

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Channel Connections").font(.headline)
            youtube
            Divider()
            tiktok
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
                    Button("Disconnect") { disconnect(.youtube) }
                }
            }
            Text("Enable YouTube Data API v3 in Google Cloud, configure OAuth consent, then create a Desktop app OAuth client. Add your email as a test user if the project is in testing.")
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
        .disabled(operation.wrappedValue != nil)
    }

    private var tiktok: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("TikTok Inbox", systemImage: "tray.and.arrow.down").fontWeight(.semibold)
            if let account = connections.tiktok {
                HStack {
                    Text(account.name).textSelection(.enabled)
                    Spacer()
                    Button("Disconnect") { disconnect(.tiktok) }
                }
            }
            Text("Enter a user access token from an approved TikTok developer app with video.upload and user.info.basic. Review the draft in your TikTok Inbox to post it. Replace the token here when it expires.")
                .foregroundStyle(.secondary).font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            Link("TikTok Developer Setup",
                 destination: URL(string: "https://developers.tiktok.com/docs/en/content-posting-api-get-started-upload-content")!)
                .font(.caption)
            HStack {
                SecureField("User access token", text: tiktokToken.projectedValue)
                Button("Connect") {
                    let token = tiktokToken.wrappedValue
                    run {
                        try await connections.connectTikTok(token)
                        tiktokToken.wrappedValue = ""
                    }
                }
                .accessibilityLabel("Connect TikTok")
                .disabled(tiktokToken.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Link("Open TikTok Studio", destination: PublishingConnections.tiktokStudio).font(.caption)
        }
        .disabled(operation.wrappedValue != nil)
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

struct PublishRequest: Identifiable {
    let id = UUID()
    let destination: PublishDestination
    let files: [URL]
    let youtube: PublishAccount<YouTubeLogin>?
    let tiktok: PublishAccount<String>?
}

struct PublishSheet: View {
    @Environment(\.dismiss) private var dismiss
    let request: PublishRequest
    let openStudioAfterDismissal: (URL) -> Void
    private var selected: State<URL>
    private var title: State<String>
    private var description = State<String>(initialValue: "")
    private var tags = State<String>(initialValue: "")
    private var visibility = State<YouTubeVisibility>(initialValue: .private)
    private var forChildren = State<Bool?>(initialValue: nil)
    private var confirmsGuidelines = State<Bool>(initialValue: false)
    private var operation = State<Task<Void, Never>?>(initialValue: nil)
    private var percent = State<Double>(initialValue: 0)
    private var error = State<String?>(initialValue: nil)
    private var receipt = State<String?>(initialValue: nil)
    private var link = State<URL?>(initialValue: nil)

    init(request: PublishRequest, openStudioAfterDismissal: @escaping (URL) -> Void) {
        self.request = request
        self.openStudioAfterDismissal = openStudioAfterDismissal
        let file = request.files[0]
        selected = State(initialValue: file)
        title = State(initialValue: String(file.deletingPathExtension().lastPathComponent.prefix(100)))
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
            if operation.wrappedValue != nil {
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
                        Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                    } else {
                        Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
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
        .onDisappear { operation.wrappedValue?.cancel() }
    }

    private var heading: String {
        switch request.destination {
        case .youtube: "Upload to YouTube"
        case .tiktok: "Send to TikTok Inbox"
        default: "Open TikTok Studio"
        }
    }

    private var actionLabel: String {
        switch request.destination {
        case .youtube: "Upload"
        case .tiktok: "Send Draft"
        default: "Open Studio"
        }
    }

    private var ready: Bool {
        switch request.destination {
        case .youtube:
            request.youtube != nil && forChildren.wrappedValue != nil
                && confirmsGuidelines.wrappedValue
                && youtubeDetails.issue == nil
        case .tiktok: request.tiktok != nil
        case .tiktokStudio: true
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
            if let account = request.destination == .youtube ? request.youtube?.name : request.tiktok?.name {
                Label(account, systemImage: "person.crop.circle")
            }
            if request.destination == .youtube {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Title").font(.caption)
                    TextField("Video title", text: title.projectedValue).accessibilityLabel("Title")
                }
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
            } else if request.destination == .tiktok {
                Text("Finish editing and post from the upload notification in your TikTok Inbox.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Select the exported MP4 in TikTok Studio to upload it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func submit() {
        guard ready else { return }
        let file = selected.wrappedValue
        if request.destination == .tiktokStudio {
            openStudioAfterDismissal(file)
            dismiss()
            return
        }
        error.wrappedValue = nil
        percent.wrappedValue = 0
        let report: @Sendable (Double) -> Void = { value in
            Task { @MainActor in
                if operation.wrappedValue != nil { percent.wrappedValue = max(percent.wrappedValue, value) }
            }
        }
        if request.destination == .youtube, let connection = request.youtube, let audience = forChildren.wrappedValue {
            let post = YouTubePost(snippet: youtubeDetails,
                                   status: .init(privacyStatus: visibility.wrappedValue, selfDeclaredMadeForKids: audience))
            run {
                let video = try await YouTubeAPI().upload(file: file, post: post, connection: connection, progress: report)
                link.wrappedValue = video.url
                let detail = video.status?.privacyStatus.map { " Visibility: \($0.capitalized)." } ?? ""
                receipt.wrappedValue = "YouTube received the video." + detail
            }
        } else if request.destination == .tiktok, let connection = request.tiktok {
            run {
                switch try await TikTokAPI().upload(file: file, connection: connection, progress: report) {
                case .inInbox:
                    receipt.wrappedValue = "TikTok sent the draft to your Inbox. Open the notification to finish posting."
                case .processing(let reference):
                    receipt.wrappedValue = "TikTok received the file and is preparing the draft. Check your Inbox. Reference: \(reference)"
                }
            }
        }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        operation.wrappedValue = Task { @MainActor in
            defer { operation.wrappedValue = nil }
            do { try await action() }
            catch where Task.isCancelled {
                self.error.wrappedValue = "Upload canceled. Check the platform before retrying."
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
