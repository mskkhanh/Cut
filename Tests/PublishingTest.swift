import AVFoundation
import Foundation

private final class PublishingMock: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var requests: [URLRequest] = []
    static var invalidYouTubeLocation = false
    static var youtubeMetadata: Data?
    static var playlistItem: Data?
    static var scope: String?
    static var refusesThumbnail = false

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.requests.append(request)
        let invalid = Self.invalidYouTubeLocation
        Self.lock.unlock()
        guard let url = request.url, let host = url.host else { return }
        var status = 200
        var headers: [String: String] = [:]
        let body: String
        switch (host, url.path, request.httpMethod) {
        case ("oauth2.googleapis.com", "/token", "POST"):
            let scope = Self.lock.withLock { Self.scope }.map { #","scope":"\#($0)""# } ?? ""
            body = #"{"access_token":"test-google","refresh_token":"test-refresh"\#(scope)}"#
        case ("www.googleapis.com", "/youtube/v3/channels", _):
            body = #"{"items":[{"id":"test-channel","snippet":{"title":"QA Channel"}}]}"#
        case ("www.googleapis.com", "/upload/youtube/v3/videos", "POST"):
            if !invalid {
                let metadata = requestBody()
                Self.lock.withLock { Self.youtubeMetadata = metadata }
            }
            headers["Location"] = invalid ? "https://unknown.example/saved-video" : "https://www.googleapis.com/upload/video-session"
            body = ""
        case ("www.googleapis.com", "/upload/video-session", "PUT"):
            status = 201
            body = #"{"id":"MOCKvideo12","status":{"privacyStatus":"private"}}"#
        case ("www.googleapis.com", "/youtube/v3/playlists", _):
            body = url.query?.contains("pageToken=two") == true
                ? #"{"items":[{"id":"show","snippet":{"title":"Podcast của Khanh"},"status":{"podcastStatus":"enabled"}}]}"#
                : #"{"nextPageToken":"two","items":[{"id":"list","snippet":{"title":"Playlist"},"status":{"podcastStatus":"disabled"}}]}"#
        case ("www.googleapis.com", "/upload/youtube/v3/thumbnails/set", "POST"):
            let good = url.query?.contains("videoId=MOCKvideo12") == true && request.value(forHTTPHeaderField: "Content-Type") == "image/jpeg"
            status = !good ? 400 : Self.lock.withLock { Self.refusesThumbnail } ? 403 : 200
            body = "{}"
        case ("www.googleapis.com", "/youtube/v3/playlistItems", "POST"):
            let item = requestBody()
            Self.lock.withLock { Self.playlistItem = item }
            body = "{}"
        default:
            status = 500
            body = ""
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private func requestBody() -> Data? {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count < 0 { return nil }
            if count == 0 { return data }
            data.append(contentsOf: buffer.prefix(count))
        }
    }
}

enum PublishingTest {
    static func run(_ fixture: URL) async throws {
        try checkPlan()
        let credentials = try YouTubeCredentials.importDesktopJSON(Data(
            #"{"installed":{"client_id":"test.apps.googleusercontent.com","client_secret":"test+secret&value"}}"#.utf8))
        let redirect = URL(string: "http://127.0.0.1:9329/oauth/callback")!
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let url = YouTubeOAuth.authorizationURL(clientID: credentials.clientID, redirect: redirect, state: "test", verifier: verifier)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        try check(query?.contains(.init(name: "code_challenge", value: "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")) == true,
                  "Google authorization must use an S256 PKCE challenge.")
        if case .invalid = YouTubeOAuth.callback("GET /oauth/callback?state=wrong&code=123 HTTP/1.1", state: "test") {
        } else { throw PublishingError("OAuth accepted a mismatched state.") }
        guard case .code(let code) = YouTubeOAuth.callback("GET /oauth/callback?state=test&code=a%2Bb HTTP/1.1", state: "test"),
              code == "a+b" else { throw PublishingError("OAuth did not accept a matching callback.") }
        let grant = try await verifyLoopback(clientID: credentials.clientID)
        try check(grant.code == "test-code" && grant.redirect.host == "127.0.0.1", "Google desktop loopback callback")

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [PublishingMock.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let youtube = YouTubeAPI(session: session)
        let account = try await youtube.connect(client: credentials, callback: .init(code: "code+&", redirect: redirect, verifier: verifier))
        try check(account.name == "QA Channel" && account.credential.refreshToken == "test-refresh", "YouTube channel and refresh token")
        let post = YouTubePost(snippet: .init(title: "  Kế hoạch của anh  ", description: "Ghi chú tiếng Việt",
                                              tagInput: " lập kế hoạch, PlanCub ,\nplancub, "),
                               status: .init(privacyStatus: .unlisted, selfDeclaredMadeForKids: false))
        try check(post.snippet.issue == nil && post.snippet.tags == ["lập kế hoạch", "PlanCub"],
                  "YouTube tags preserve spaces, Unicode and order while deduplicating.")
        // YouTube counts bytes: "ế" takes three.
        let full = YouTubePost.Snippet(title: "Video", description: String(repeating: "ế", count: 1_666), tagInput: "")
        let over = YouTubePost.Snippet(title: "Video", description: String(repeating: "ế", count: 1_667), tagInput: "")
        try check(full.issue == nil && over.issue?.contains("5001 of") == true, "YouTube's description limit is in bytes.")
        let tooManyTags = (0..<6).map { String(repeating: "a", count: 83) + String($0) }.joined(separator: ", ")
        let invalid = YouTubePost.Snippet(title: "Video", description: "", tagInput: tooManyTags)
        try check(invalid.issue != nil, "YouTube tag limit must be enforced across multiple keywords.")
        let video = try await youtube.upload(file: fixture, post: post, connection: account) { _ in }
        try check(video.url?.absoluteString == "https://youtu.be/MOCKvideo12" && video.status?.privacyStatus == "private",
                  "YouTube upload receipt")

        // A connection from before podcasts still uploads, but cannot add to a podcast.
        PublishingMock.lock.withLock { PublishingMock.scope = YouTubeAPI.scopes.prefix(2).joined(separator: " ") }
        let old = try await youtube.podcasts(connection: account)
        try check(!old.canAdd && old.shows.map(\.title) == ["Podcast của Khanh"], "Only podcasts are listed, from every page.")
        PublishingMock.lock.withLock { PublishingMock.scope = YouTubeAPI.scopes.joined(separator: " ") }
        let current = try await youtube.podcasts(connection: account)
        try check(current.canAdd, "A new connection may add to a podcast.")
        try await youtube.add(video, to: current.shows[0], connection: account)
        let item = try PublishingMock.lock.withLock { PublishingMock.playlistItem }
            .flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: [String: Any]] }?["snippet"]
        try check(item?["playlistId"] as? String == "show"
                  && (item?["resourceId"] as? [String: String]) == ["kind": "youtube#video", "videoId": "MOCKvideo12"],
                  "The uploaded video goes into the chosen podcast.")
        try await youtube.setThumbnail(fixture, for: video, connection: account)
        PublishingMock.lock.withLock { PublishingMock.refusesThumbnail = true }
        do {
            try await youtube.setThumbnail(fixture, for: video, connection: account)
            throw PublishingError("A refused thumbnail must be reported.")
        } catch let error as PublishingError { try check(error.message.contains("youtube.com/verify"), error.message) }
        print("PASS  YouTube podcasts: list, permission check and adding an episode with mocked requests")

        PublishingMock.lock.withLock { PublishingMock.invalidYouTubeLocation = true }
        do {
            _ = try await youtube.upload(file: fixture, post: post, connection: account) { _ in }
            throw PublishingError("YouTube accepted an untrusted upload URL.")
        } catch let error as PublishingError {
            try check(error.message.contains("could not start"), error.message)
        }

        let requests = PublishingMock.lock.withLock { PublishingMock.requests }
        guard let body = PublishingMock.lock.withLock({ PublishingMock.youtubeMetadata }),
              let metadata = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw PublishingError("Mock YouTube upload did not receive metadata.")
        }
        let snippet = metadata["snippet"] as? [String: Any]
        let status = metadata["status"] as? [String: Any]
        try check(snippet?["title"] as? String == "Kế hoạch của anh"
                  && snippet?["description"] as? String == "Ghi chú tiếng Việt"
                  && snippet?["tags"] as? [String] == ["lập kế hoạch", "PlanCub"]
                  && status?["privacyStatus"] as? String == "unlisted"
                  && status?["selfDeclaredMadeForKids"] as? Bool == false,
                  "Metadata must be sent to YouTube with the selected title, description, tags, visibility and audience.")
        try check(!requests.contains { $0.url?.host == "unknown.example" }, "The file must not go to an untrusted host.")
        print("PASS  Google OAuth callback, YouTube upload metadata with mocked requests")

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let episode = folder.appendingPathComponent("Tập 1.mp4")
        try FileManager.default.copyItem(at: fixture, to: episode)
        let first = try await SpotifyEpisode.saveSound(of: episode), second = try await SpotifyEpisode.saveSound(of: episode)
        try check([first, second].map(\.lastPathComponent) == ["Tập 1.m4a", "Tập 1 2.m4a"], "An earlier sound file must stay.")
        let sound = AVURLAsset(url: first), movie = AVURLAsset(url: episode)
        let lengths = (try await sound.load(.duration).seconds, try await movie.load(.duration).seconds)
        let pictures = try await sound.loadTracks(withMediaType: .video)
        try check(pictures.isEmpty && abs(lengths.0 - lengths.1) < 0.2, "The Spotify file is the whole sound, without video.")
        let occupied = folder.appendingPathComponent("Tập 1 3.m4a")
        try FileManager.default.createSymbolicLink(atPath: occupied.path, withDestinationPath: "chưa-có.m4a")
        let original = try Data(contentsOf: first)
        async let left = SpotifyEpisode.saveSound(of: episode)
        async let right = SpotifyEpisode.saveSound(of: episode)
        let concurrent = try await [left, right]
        let preserved = try Data(contentsOf: first) == original
            && FileManager.default.destinationOfSymbolicLink(atPath: occupied.path) == "chưa-có.m4a"
        let remaining = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try check(Set(concurrent.map(\.lastPathComponent)) == ["Tập 1 4.m4a", "Tập 1 5.m4a"] && preserved
                  && !remaining.contains(where: { $0.hasPrefix(".cut-") }),
                  "Hai lượt xuất đồng thời phải giữ tệp có sẵn, dùng tên riêng và dọn tệp tạm.")
        print("PASS  Spotify episode sound from the exported video")
    }

    private static func checkPlan() throws {
        var plan = PublishPlan(youtubeConnected: true)
        try check(plan.current == .youtube && plan.hasNext, "With a connection, YouTube comes first.")
        plan.advance()
        try check(plan.current == .spotify && !plan.hasNext, "Skipping YouTube leaves Spotify as the last service.")
        plan.advance()
        plan.advance()
        try check(plan.current == nil && !plan.hasNext, "The plan ends after the last service.")
        let offline = PublishPlan(youtubeConnected: false)
        try check(offline.current == .spotify && !offline.hasNext, "Without a connection, only Spotify is selected.")
        let youtubeOnly = PublishPlan(youtubeConnected: true, spotify: false)
        try check(youtubeOnly.current == .youtube && !youtubeOnly.hasNext, "Spotify can be turned off.")
        let localOnly = PublishPlan(youtubeConnected: true, youtube: false, spotify: false)
        try check(localOnly.current == nil, "Both services can be turned off for a local export.")

        let tall = URL(fileURLWithPath: "/tall.mp4")
        let wide = URL(fileURLWithPath: "/wide.mp4")
        let original = URL(fileURLWithPath: "/original.mp4")
        let jobs: [VideoExportJob] = [
            .init(size: .fullHD, url: tall, tags: []),
            .init(size: .landscape, url: wide, tags: []),
            .init(size: .original, url: original, tags: []),
        ]
        try check(PublishPlan.youtubeFile(in: [tall, wide], jobs: jobs, sourceSize: nil) == wide,
                  "YouTube starts with the 16:9 file.")
        try check(PublishPlan.youtubeFile(in: [tall], jobs: jobs, sourceSize: nil) == tall,
                  "If the 16:9 export failed, YouTube starts with an exported file.")
        try check(PublishPlan.youtubeFile(in: [tall, original], jobs: jobs, sourceSize: CGSize(width: 1280, height: 720)) == original,
                  "A 16:9 Original file also takes priority.")
    }

    @MainActor
    private static func verifyLoopback(clientID: String) async throws -> YouTubeOAuth.Grant {
        let operation = Task {
            try await YouTubeOAuth.authorize(clientID: clientID) { authorization in
                let items = URLComponents(url: authorization, resolvingAgainstBaseURL: false)?.queryItems
                guard let redirect = items?.first(where: { $0.name == "redirect_uri" })?.value,
                      var callback = URLComponents(string: redirect), callback.host == "127.0.0.1",
                      let state = items?.first(where: { $0.name == "state" })?.value else { return false }
                callback.queryItems = [.init(name: "state", value: state), .init(name: "code", value: "test-code")]
                guard let url = callback.url else { return false }
                Task { _ = try? await URLSession.shared.data(from: url) }
                return true
            }
        }
        let timeout = Task {
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled { operation.cancel() }
        }
        defer { timeout.cancel() }
        return try await operation.value
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw PublishingError(message) }
    }
}
