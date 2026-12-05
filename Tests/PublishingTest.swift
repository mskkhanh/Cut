import Foundation

private final class PublishingMock: URLProtocol, @unchecked Sendable {
    static let lock = NSLock()
    static var requests: [URLRequest] = []
    static var invalidYouTubeLocation = false
    static var youtubeMetadata: Data?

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
            body = #"{"access_token":"test-google","refresh_token":"test-refresh"}"#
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
        case ("open.tiktokapis.com", "/v2/user/info", _):
            body = #"{"error":{"code":"ok"},"data":{"user":{"open_id":"test-profile","display_name":"QA TikTok"}}}"#
        case ("open.tiktokapis.com", "/v2/post/publish/inbox/video/init", "POST"):
            body = #"{"error":{"code":"ok"},"data":{"publish_id":"mock1","upload_url":"https://open-upload.tiktokapis.com/video/mock"}}"#
        case ("open-upload.tiktokapis.com", "/video/mock", "PUT"):
            status = 201
            body = ""
        case ("open.tiktokapis.com", "/v2/post/publish/status/fetch", "POST"):
            body = #"{"error":{"code":"ok"},"data":{"status":"SEND_TO_USER_INBOX"}}"#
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
        let tooManyTags = (0..<6).map { String(repeating: "a", count: 83) + String($0) }.joined(separator: ", ")
        let invalid = YouTubePost.Snippet(title: "Video", description: "", tagInput: tooManyTags)
        try check(invalid.issue != nil, "YouTube tag limit must be enforced across multiple keywords.")
        let video = try await youtube.upload(file: fixture, post: post, connection: account) { _ in }
        try check(video.url?.absoluteString == "https://youtu.be/MOCKvideo12" && video.status?.privacyStatus == "private",
                  "YouTube upload receipt")

        PublishingMock.lock.withLock { PublishingMock.invalidYouTubeLocation = true }
        do {
            _ = try await youtube.upload(file: fixture, post: post, connection: account) { _ in }
            throw PublishingError("YouTube accepted an untrusted upload URL.")
        } catch let error as PublishingError {
            try check(error.message.contains("could not start"), error.message)
        }

        let chunks = TikTokAPI.Chunks(bytes: 65_000_000)
        try check(chunks.count == 8 && chunks.range(at: 0) == 0..<8_000_000
                  && chunks.range(at: 7) == 56_000_000..<65_000_000, "TikTok media chunk boundaries")
        let tiktok = TikTokAPI(session: session)
        let profile = try await tiktok.account("test-tiktok")
        try check(profile.name == "QA TikTok", "TikTok account name")
        let draft = try await tiktok.upload(file: fixture, connection: profile) { _ in }
        guard case .inInbox = draft else { throw PublishingError("TikTok Inbox confirmation did not arrive.") }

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
        let tiktokUpload = requests.first { $0.url?.host == "open-upload.tiktokapis.com" }
        let bytes = try FileManager.default.attributesOfItem(atPath: fixture.path)[.size] as! Int
        try check(tiktokUpload?.value(forHTTPHeaderField: "Content-Range") == "bytes 0-\(bytes - 1)/\(bytes)"
                  && tiktokUpload?.value(forHTTPHeaderField: "Authorization") == nil,
                  "TikTok signed upload request and content range")
        try check(!requests.contains { $0.url?.host == "unknown.example" }, "The file must not go to an untrusted host.")
        print("PASS  Google OAuth callback, YouTube upload metadata and TikTok Inbox with mocked requests")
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
