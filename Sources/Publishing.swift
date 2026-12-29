import AVFoundation
import Darwin
import Foundation
import Security

enum PublishDestination: String, CaseIterable, Identifiable {
    case local = "Save Locally"
    case youtube = "YouTube"
    case spotify = "Spotify"

    var id: Self { self }
}

struct PublishPlan {
    private var remaining: [PublishDestination]

    init(youtubeConnected: Bool, youtube: Bool = true, spotify: Bool = true) {
        remaining = []
        if youtubeConnected && youtube { remaining.append(.youtube) }
        if spotify { remaining.append(.spotify) }
    }

    var current: PublishDestination? { remaining.first }
    var hasNext: Bool { remaining.count > 1 }

    mutating func advance() {
        if !remaining.isEmpty { remaining.removeFirst() }
    }

    static func youtubeFile(in files: [URL], jobs: [VideoExportJob], sourceSize: CGSize?) -> URL? {
        files.first { file in
            guard let job = jobs.first(where: { $0.url == file }),
                  job.size != .original || sourceSize != nil else { return false }
            let size = job.size.dimensions(for: sourceSize)
            return size.width * 9 == size.height * 16
        } ?? files.first
    }
}

struct PublishingError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct PublishAccount<Credential: Codable>: Codable {
    let id: String
    let name: String
    let credential: Credential
}

struct YouTubeCredentials: Codable {
    let clientID: String
    let clientSecret: String?

    static func importDesktopJSON(_ data: Data) throws -> Self {
        struct Configuration: Decodable {
            let installed: YouTubeCredentials
        }
        guard let configuration = try? JSONDecoder().decode(Configuration.self, from: data),
              configuration.installed.clientID.hasSuffix(".apps.googleusercontent.com") else {
            throw PublishingError("Choose a Google OAuth client JSON file for a Desktop app.")
        }
        return configuration.installed
    }

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }
}

struct YouTubeLogin: Codable {
    let client: YouTubeCredentials
    let refreshToken: String
}

enum YouTubeVisibility: String, CaseIterable, Identifiable, Encodable {
    case `private`, unlisted, `public`
    var id: Self { self }
}

struct YouTubePost: Encodable {
    struct Snippet: Encodable {
        let title: String
        let description: String
        let tags: [String]
        let categoryId = "22"

        init(title: String, description: String, tagInput: String) {
            self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            self.description = description
            var seen = Set<String>()
            let separators = CharacterSet(charactersIn: ",").union(.newlines)
            tags = tagInput.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        }

        var issue: String? {
            if title.isEmpty || title.count > 100 || title.contains("<") || title.contains(">") {
                return "Use a title of 1–100 characters without angle brackets."
            }
            if description.contains("<") || description.contains(">") {
                return "Remove angle brackets from the description."
            }
            // YouTube counts bytes, and Vietnamese letters with marks take two or three.
            let size = description.utf8.count
            if size > 5_000 { return "Shorten the description. It takes \(size) of 5,000 bytes. Letters with marks take 2 or 3." }
            if tags.contains(where: { tag in
                let scalars = tag.unicodeScalars
                return tag.count > 100 || (scalars.count == 1 && (scalars.first?.value ?? .max) <= 0xff)
            }) {
                return "Use up to 100 characters per tag. YouTube drops single Latin-1 characters."
            }
            // The service counts separators and quotes around tags that contain spaces.
            let tagLength = tags.reduce(max(0, tags.count - 1)) { sum, tag in
                sum + tag.count + (tag.contains(" ") ? 2 : 0)
            }
            return tagLength > 500 ? "Shorten your tags to a total of 500 characters or fewer." : nil
        }
    }

    struct Status: Encodable {
        let privacyStatus: YouTubeVisibility
        let selfDeclaredMadeForKids: Bool
    }

    let snippet: Snippet
    let status: Status
}

private final class PublishTransfer: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: (@Sendable (Double) -> Void)?

    init(report: (@Sendable (Double) -> Void)? = nil) {
        self.report = report
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 {
            report?(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
        }
    }
}

private struct PublishingHTTP {
    let session: URLSession

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 90
        // A long video on a slow connection takes hours. The limit above still ends a stalled upload.
        configuration.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: configuration)
    }()

    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request, delegate: PublishTransfer())
        return (data, try http(response))
    }

    func upload(_ request: URLRequest, file: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.upload(for: request, fromFile: file, delegate: PublishTransfer(report: progress))
        return (data, try http(response))
    }

    private func http(_ response: URLResponse) throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw PublishingError("The service returned an invalid response.")
        }
        return http
    }

    static func uploadURL(_ raw: String?, hosts: Set<String>) -> URL? {
        guard let raw, let url = URL(string: raw), url.scheme == "https",
              let host = url.host?.lowercased(), hosts.contains(host),
              url.user == nil, url.password == nil, url.port == nil || url.port == 443,
              url.fragment == nil else { return nil }
        return url
    }

    static func fileSize(_ file: URL) throws -> Int {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let count = values.fileSize, count > 0 else {
            throw PublishingError("The exported MP4 is empty or unavailable.")
        }
        return count
    }
}

private extension URLRequest {
    mutating func authorize(_ token: String) {
        setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
    }

    mutating func setJSON<T: Encodable>(_ body: T) throws {
        httpMethod = "POST"
        setValue("application/json", forHTTPHeaderField: "Content-Type")
        httpBody = try JSONEncoder().encode(body)
    }
}

struct YouTubeAPI {
    private static let uploadScopes = ["https://www.googleapis.com/auth/youtube.upload", "https://www.googleapis.com/auth/youtube.readonly"]
    /// Needed to add a video to a podcast. Connections from earlier versions do not have it.
    private static let podcastScope = "https://www.googleapis.com/auth/youtube"
    static let scopes = uploadScopes + [podcastScope]
    private let http: PublishingHTTP

    init(session: URLSession? = nil) {
        http = PublishingHTTP(session: session ?? PublishingHTTP.session)
    }

    struct Token: Decodable {
        let access_token: String
        let refresh_token: String?
        let scope: String?

        var scopes: Set<String>? { scope.map { Set($0.split(separator: " ").map(String.init)) } }
    }

    private func token(client: YouTubeCredentials, form: [String: String]) async throws -> Token {
        var fields = form
        fields["client_id"] = client.clientID
        fields["client_secret"] = client.clientSecret
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        request.httpBody = Data(fields.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")
        }.joined(separator: "&").utf8)
        let (data, response) = try await http.data(request)
        guard response.statusCode == 200, let token = try? JSONDecoder().decode(Token.self, from: data),
              !token.access_token.isEmpty else {
            throw PublishingError("Google authorization failed (HTTP \(response.statusCode)). Check your OAuth client or reconnect YouTube.")
        }
        if let scopes = token.scopes, !scopes.isSuperset(of: Self.uploadScopes) {
            throw PublishingError("Reconnect YouTube and grant all requested permissions.")
        }
        return token
    }

    func connect(client: YouTubeCredentials, callback: YouTubeOAuth.Grant) async throws -> PublishAccount<YouTubeLogin> {
        let token = try await token(client: client, form: [
            "grant_type": "authorization_code", "code": callback.code,
            "redirect_uri": callback.redirect.absoluteString, "code_verifier": callback.verifier
        ])
        guard let refresh = token.refresh_token, !refresh.isEmpty else {
            throw PublishingError("Google did not grant offline access. Reconnect YouTube and approve the consent screen.")
        }
        let channel = try await account(token.access_token)
        return PublishAccount(id: channel.id, name: channel.snippet.title,
                              credential: YouTubeLogin(client: client, refreshToken: refresh))
    }

    private func refresh(_ login: YouTubeLogin) async throws -> Token {
        try await token(client: login.client, form: ["grant_type": "refresh_token", "refresh_token": login.refreshToken])
    }

    struct Podcast: Identifiable, Hashable {
        let id: String
        let title: String
    }

    /// The podcasts of the channel, and whether this connection may add videos to them.
    func podcasts(connection: PublishAccount<YouTubeLogin>) async throws -> (shows: [Podcast], canAdd: Bool) {
        struct Page: Decodable {
            struct Playlist: Decodable {
                struct Snippet: Decodable { let title: String }
                struct Status: Decodable { let podcastStatus: String? }
                let id: String
                let snippet: Snippet
                let status: Status?
            }
            let items: [Playlist]?
            let nextPageToken: String?
        }
        let token = try await refresh(connection.credential)
        var shows: [Podcast] = [], next: String?
        repeat {
            var url = URLComponents(string: "https://www.googleapis.com/youtube/v3/playlists")!
            url.queryItems = [.init(name: "part", value: "snippet,status"), .init(name: "mine", value: "true"),
                              .init(name: "maxResults", value: "50")] + (next.map { [.init(name: "pageToken", value: $0)] } ?? [])
            var request = URLRequest(url: url.url!)
            request.authorize(token.access_token)
            let (data, response) = try await http.data(request)
            guard response.statusCode == 200 else {
                throw PublishingError("Could not read your podcasts (HTTP \(response.statusCode)).")
            }
            let page = try JSONDecoder().decode(Page.self, from: data)
            shows += (page.items ?? []).filter { $0.status?.podcastStatus == "enabled" }.map { Podcast(id: $0.id, title: $0.snippet.title) }
            next = page.nextPageToken
        } while next != nil
        return (shows, token.scopes?.contains(Self.podcastScope) ?? true)
    }

    func add(_ video: Video, to podcast: Podcast, connection: PublishAccount<YouTubeLogin>) async throws {
        struct Item: Encodable {
            struct Snippet: Encodable {
                struct Resource: Encodable {
                    let kind = "youtube#video"
                    let videoId: String
                }
                let playlistId: String
                let resourceId: Resource
            }
            let snippet: Snippet
        }
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/youtube/v3/playlistItems?part=snippet")!)
        try request.setJSON(Item(snippet: .init(playlistId: podcast.id, resourceId: .init(videoId: video.id))))
        request.authorize(try await refresh(connection.credential).access_token)
        let (_, response) = try await http.data(request)
        guard (200..<300).contains(response.statusCode) else {
            throw PublishingError("YouTube did not add the video to the podcast (HTTP \(response.statusCode)).")
        }
    }

    /// Sets the picture that people see before they play the video.
    func setThumbnail(_ picture: URL, for video: Video, connection: PublishAccount<YouTubeLogin>) async throws {
        var url = URLComponents(string: "https://www.googleapis.com/upload/youtube/v3/thumbnails/set")!
        url.queryItems = [.init(name: "videoId", value: video.id), .init(name: "uploadType", value: "media")]
        var request = URLRequest(url: url.url!)
        request.httpMethod = "POST"
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        request.authorize(try await refresh(connection.credential).access_token)
        let (_, response) = try await http.upload(request, file: picture) { _ in }
        guard (200..<300).contains(response.statusCode) else {
            throw PublishingError(response.statusCode == 403
                ? "YouTube did not accept the thumbnail. Verify your phone number at youtube.com/verify to use your own thumbnails."
                : "YouTube did not accept the thumbnail (HTTP \(response.statusCode)).")
        }
    }

    private struct Channel: Decodable {
        struct Snippet: Decodable { let title: String }
        let id: String
        let snippet: Snippet
    }

    private func account(_ token: String) async throws -> Channel {
        var request = URLRequest(url: URL(string: "https://www.googleapis.com/youtube/v3/channels?part=snippet&mine=true")!)
        request.authorize(token)
        let (data, response) = try await http.data(request)
        struct Channels: Decodable { let items: [Channel]? }
        guard response.statusCode == 200 else {
            throw PublishingError("Could not read your YouTube channel (HTTP \(response.statusCode)). Check that YouTube Data API v3 is enabled.")
        }
        guard let channels = try JSONDecoder().decode(Channels.self, from: data).items, channels.count == 1,
              let channel = channels.first else {
            throw PublishingError("Google did not return a single channel. Sign in again and select the YouTube channel you want to use.")
        }
        return channel
    }

    struct Video: Decodable {
        struct Status: Decodable { let privacyStatus: String? }
        let id: String
        let status: Status?
        var url: URL? {
            guard id.wholeMatch(of: /[A-Za-z0-9_-]{11}/) != nil else { return nil }
            return URL(string: "https://youtu.be/" + id)
        }
    }

    func upload(file: URL, post: YouTubePost, connection: PublishAccount<YouTubeLogin>,
                progress: @escaping @Sendable (Double) -> Void) async throws -> Video {
        if let issue = post.snippet.issue { throw PublishingError(issue) }
        // The Mac must not fall asleep during a long upload.
        let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiated, reason: "Uploading to YouTube")
        defer { ProcessInfo.processInfo.endActivity(activity) }
        let bytes = try PublishingHTTP.fileSize(file)
        let token = try await refresh(connection.credential)
        let channel = try await account(token.access_token)
        guard channel.id == connection.id else {
            throw PublishingError("The authorized YouTube channel changed. Reconnect before uploading.")
        }
        var start = URLRequest(url: URL(string: "https://www.googleapis.com/upload/youtube/v3/videos?uploadType=resumable&part=snippet,status")!)
        try start.setJSON(post)
        start.authorize(token.access_token)
        start.setValue("video/mp4", forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(bytes), forHTTPHeaderField: "X-Upload-Content-Length")
        let (_, response) = try await http.data(start)
        guard (200..<300).contains(response.statusCode),
              let location = PublishingHTTP.uploadURL(response.value(forHTTPHeaderField: "Location"),
                                                      hosts: ["www.googleapis.com", "youtube.googleapis.com", "upload.youtube.com"]) else {
            throw PublishingError("YouTube could not start the upload (HTTP \(response.statusCode)). Check permissions and your API quota.")
        }
        var finish = URLRequest(url: location)
        finish.httpMethod = "PUT"
        finish.authorize(token.access_token)
        finish.setValue("video/mp4", forHTTPHeaderField: "Content-Type")
        finish.setValue(String(bytes), forHTTPHeaderField: "Content-Length")
        let (data, completed) = try await http.upload(finish, file: file, progress: progress)
        guard (200..<300).contains(completed.statusCode),
              let video = try? JSONDecoder().decode(Video.self, from: data), video.url != nil else {
            throw PublishingError("YouTube did not confirm the upload (HTTP \(completed.statusCode)). Check YouTube Studio before retrying.")
        }
        return video
    }
}

/// Spotify has no upload service for other apps, so Cut prepares the episode and opens the upload page.
enum SpotifyEpisode {
    static let newEpisode = URL(string: "https://creators.spotify.com/pod/dashboard/episode/wizard")!

    /// Saves the sound of an exported video beside it. An existing file is never replaced.
    static func saveSound(of video: URL) async throws -> URL {
        let base = video.deletingPathExtension()
        let folder = base.deletingLastPathComponent()
        let asset = AVURLAsset(url: video)
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw PublishingError("This video has no sound to upload.")
        }
        let staged = folder.appendingPathComponent(".cut-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: staged) }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await export.export(to: staged, as: .m4a)
        } onCancel: {
            export.cancelExport()
        }
        var number = 1
        while true {
            try Task.checkCancellation()
            let output = number == 1 ? base.appendingPathExtension("m4a")
                : folder.appendingPathComponent("\(base.lastPathComponent) \(number).m4a")
            let error = staged.withUnsafeFileSystemRepresentation { oldPath in
                output.withUnsafeFileSystemRepresentation { newPath -> Int32 in
                    guard let oldPath, let newPath else { return EINVAL }
                    return Darwin.renamex_np(oldPath, newPath, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
                }
            }
            if error == 0 { return output }
            guard error == EEXIST else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
            number += 1
        }
    }
}

enum PublishingKeychain {
    private static func query(_ destination: PublishDestination) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "local.khanh.cut") + ".Publishing",
         kSecAttrAccount as String: destination.rawValue]
    }

    static func read<T: Decodable>(_ destination: PublishDestination) throws -> T? {
        var request = query(destination)
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var value: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &value)
        if status == errSecItemNotFound { return nil }
        try check(status)
        guard let data = value as? Data else { throw PublishingError("The saved connection could not be read.") }
        return try JSONDecoder().decode(T.self, from: data)
    }

    static func save<T: Encodable>(_ value: T, for destination: PublishDestination) throws {
        let key = query(destination)
        let data = [kSecValueData as String: try JSONEncoder().encode(value)]
        let status = SecItemUpdate(key as CFDictionary, data as CFDictionary)
        if status == errSecItemNotFound {
            try check(SecItemAdd(key.merging(data) { _, new in new } as CFDictionary, nil))
        } else {
            try check(status)
        }
    }

    static func remove(_ destination: PublishDestination) throws {
        let status = SecItemDelete(query(destination) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func check(_ status: OSStatus) throws {
        guard status == errSecSuccess else {
            throw PublishingError("macOS Keychain could not access the connection (\(status)).")
        }
    }
}
