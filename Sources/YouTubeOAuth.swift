import AppKit
import CryptoKit
import Foundation
import Network

enum YouTubeOAuth {
    struct Grant {
        let code: String
        let redirect: URL
        let verifier: String
    }

    enum Callback {
        case invalid
        case denied
        case code(String)
    }

    private static let path = "/oauth/callback"

    static func callback(_ requestLine: String, state: String) -> Callback {
        let parts = requestLine.split(separator: " ")
        guard parts.count == 3, parts[0] == "GET", parts[1].hasPrefix(path + "?"),
              let url = URLComponents(string: String(parts[1])), url.path == path,
              let query = url.queryItems, query.filter({ $0.name == "state" }).map(\.value) == [state] else {
            return .invalid
        }
        if query.contains(where: { $0.name == "error" }) { return .denied }
        let codes = query.filter { $0.name == "code" }
        guard codes.count == 1, let code = codes.first?.value, !code.isEmpty else { return .invalid }
        return .code(code)
    }

    static func authorizationURL(clientID: String, redirect: URL, state: String, verifier: String) -> URL {
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        var url = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
        url.queryItems = [
            .init(name: "client_id", value: clientID),
            .init(name: "redirect_uri", value: redirect.absoluteString),
            .init(name: "response_type", value: "code"),
            .init(name: "scope", value: YouTubeAPI.scopes.joined(separator: " ")),
            .init(name: "access_type", value: "offline"),
            .init(name: "prompt", value: "consent select_account"),
            .init(name: "state", value: state),
            .init(name: "code_challenge", value: challenge),
            .init(name: "code_challenge_method", value: "S256")
        ]
        return url.url!
    }

    private enum Event {
        case ready(NWEndpoint.Port)
        case callback(Callback)
    }

    @MainActor
    static func authorize(clientID: String,
                          openAuthorization: (URL) -> Bool = { NSWorkspace.shared.open($0) }) async throws -> Grant {
        let state = UUID().uuidString
        let verifier = UUID().uuidString + UUID().uuidString
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "Cut.YouTubeOAuth")
        let (events, output) = AsyncThrowingStream<Event, Error>.makeStream()
        listener.stateUpdateHandler = { [weak listener] newState in
            switch newState {
            case .ready:
                if let port = listener?.port { output.yield(.ready(port)) }
            case .failed:
                output.finish(throwing: PublishingError("Cut could not open a local sign-in callback."))
            default: break
            }
        }
        listener.newConnectionHandler = { connection in
            connection.start(queue: queue)
            readRequest(connection, state: state, buffer: Data()) { output.yield(.callback($0)) }
            queue.asyncAfter(deadline: .now() + 10) { connection.cancel() }
        }
        let timeout = Task.detached {
            do { try await Task.sleep(for: .seconds(180)) }
            catch { return }
            output.finish(throwing: PublishingError("Google sign-in expired. Try connecting again."))
        }
        listener.start(queue: queue)
        defer {
            output.finish()
            timeout.cancel()
            listener.cancel()
        }
        var redirect: URL?
        for try await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready(let port):
                let target = URL(string: "http://127.0.0.1:\(port.rawValue)" + path)!
                redirect = target
                guard openAuthorization(authorizationURL(clientID: clientID, redirect: target,
                                                         state: state, verifier: verifier)) else {
                    throw PublishingError("Could not open Google sign-in in your browser.")
                }
            case .callback(.code(let code)):
                if let redirect { return Grant(code: code, redirect: redirect, verifier: verifier) }
            case .callback(.denied): throw PublishingError("Google sign-in was declined.")
            case .callback(.invalid): continue
            }
        }
        throw CancellationError()
    }

    private static func readRequest(_ connection: NWConnection, state: String, buffer: Data,
                                    reply: @escaping (Callback) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
            let received = buffer + (data ?? Data())
            if let end = received.range(of: Data([13, 10]))?.lowerBound, end <= 8192,
               let line = String(data: received.prefix(end), encoding: .utf8) {
                let result = callback(line, state: state)
                switch result {
                case .invalid:
                    respond(connection, status: "400 Bad Request", message: "Invalid sign-in request.", finished: {})
                case .denied:
                    respond(connection, status: "200 OK", message: "Sign-in declined. Return to Cut.") { reply(result) }
                case .code:
                    respond(connection, status: "200 OK", message: "Sign-in received. Return to Cut.") { reply(result) }
                }
            } else if received.count > 8192 || done || error != nil {
                connection.cancel()
            } else {
                readRequest(connection, state: state, buffer: received, reply: reply)
            }
        }
    }

    private static func respond(_ connection: NWConnection, status: String, message: String, finished: @escaping () -> Void) {
        let headers = "HTTP/1.1 \(status)\r\nContent-Type: text/plain; charset=utf-8\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nContent-Length: \(message.utf8.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data((headers + message).utf8), completion: .contentProcessed { _ in
            connection.cancel()
            finished()
        })
    }
}
