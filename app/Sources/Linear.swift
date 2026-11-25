import AppKit
import CryptoKit
import Foundation
import Network
import Security

struct Err: LocalizedError {
    let errorDescription: String?
    var code = 0   // AppleScript error number, when there is one
    init(_ m: String, code: Int = 0) { errorDescription = m; self.code = code }
}
struct Unauthorized: Error {}

// Login: OAuth access + refresh token, or a personal API key.
struct Creds: Codable {
    var kind: String          // "oauth" | "apikey"
    var token: String
    var refresh: String?
    var expiry: Date?
    var header: String { kind == "oauth" ? "Bearer \(token)" : token }
}

enum Keychain {
    static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: "ai.drivetrain.oncall-critical",
                                      kSecAttrAccount as String: "linear"]

    /// nil creds + nil error = not logged in. An error means the item exists but can't be read.
    static func load() -> (Creds?, String?) {
        var q = base; q[kSecReturnData as String] = true
        var out: AnyObject?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecItemNotFound { return (nil, nil) }
        guard s == errSecSuccess, let d = out as? Data else { return (nil, "Keychain read failed: \(message(s))") }
        guard let c = try? JSONDecoder().decode(Creds.self, from: d) else { return (nil, "Saved Linear login is unreadable. Log in again.") }
        return (c, nil)
    }

    /// Update in place, add only if missing: deleting first would lose the old login when the add fails.
    /// Returns an error message, or nil on success.
    static func save(_ c: Creds?) -> String? {
        guard let c else {
            let s = SecItemDelete(base as CFDictionary)
            return s == errSecSuccess || s == errSecItemNotFound ? nil : "Keychain delete failed: \(message(s))"
        }
        guard let d = try? JSONEncoder().encode(c) else { return "Couldn't encode the Linear login" }
        var s = SecItemUpdate(base as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        if s == errSecItemNotFound {
            var add = base; add[kSecValueData as String] = d
            s = SecItemAdd(add as CFDictionary, nil)
        }
        return s == errSecSuccess ? nil : "Keychain save failed: \(message(s)). You'll be logged out when the app restarts."
    }

    private static func message(_ s: OSStatus) -> String { (SecCopyErrorMessageString(s, nil) as String?) ?? "status \(s)" }
}

// OAuth 2 with PKCE (no client secret). Expiry comes from the token reply's expires_in.
// A Linear admin registers the app (Settings → API → OAuth applications) with this redirect URL.
enum LinearAuth {
    static let port: UInt16 = 53682
    static let redirect = "http://localhost:53682/callback"
    // Login in progress; a second "Log in" cancels it instead of failing on the busy port.
    @MainActor private static var pending: (listener: NWListener, cancel: () -> Void)?

    @MainActor
    static func login(clientID: String) async throws -> Creds {
        let verifier = randomString(64)
        let challenge = Data(SHA256.hash(data: Data(verifier.utf8))).base64URL
        let state = randomString(24)
        var c = URLComponents(string: "https://linear.app/oauth/authorize")!
        c.queryItems = [.init(name: "client_id", value: clientID), .init(name: "redirect_uri", value: redirect),
                        .init(name: "response_type", value: "code"), .init(name: "scope", value: "read"),
                        .init(name: "state", value: state), .init(name: "code_challenge", value: challenge),
                        .init(name: "code_challenge_method", value: "S256"), .init(name: "prompt", value: "consent")]
        let code = try await waitForCode(state: state) { NSWorkspace.shared.open(c.url!) }
        return try await token(["grant_type": "authorization_code", "code": code, "redirect_uri": redirect,
                                "client_id": clientID, "code_verifier": verifier])
    }

    /// Throws Unauthorized when Linear rejects the refresh token; other errors mean "try again later".
    static func refresh(_ cr: Creds, clientID: String) async throws -> Creds {
        guard let r = cr.refresh else { throw Unauthorized() }
        var new = try await token(["grant_type": "refresh_token", "refresh_token": r, "client_id": clientID])
        new.refresh = new.refresh ?? r   // keep the old one if the reply leaves it out
        return new
    }

    private static func token(_ form: [String: String]) async throws -> Creds {
        var r = URLRequest(url: URL(string: "https://api.linear.app/oauth/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = form.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (d, resp) = try await dataRetrying(r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        struct T: Decodable { let access_token: String; let refresh_token: String?; let expires_in: Double? }
        struct E: Decodable { let error: String?; let error_description: String? }
        if status == 200, let t = try? JSONDecoder().decode(T.self, from: d) {
            return Creds(kind: "oauth", token: t.access_token, refresh: t.refresh_token,
                         expiry: t.expires_in.map { Date().addingTimeInterval($0) })
        }
        if form["grant_type"] == "refresh_token", status == 400 || status == 401 { throw Unauthorized() }   // invalid_grant
        let e = try? JSONDecoder().decode(E.self, from: d)
        throw Err("Linear login failed (HTTP \(status)): \(e?.error_description ?? e?.error ?? String(decoding: d.prefix(200), as: UTF8.self))")
    }

    // One-shot local web server for the redirect; open for at most 5 minutes, loopback callers only.
    @MainActor
    private static func waitForCode(state: String, open: @escaping () -> Bool) async throws -> String {
        pending?.cancel()
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        return try await withCheckedThrowingContinuation { cont in
            var done = false
            func finish(_ r: Result<String, Error>) {
                guard !done else { return }
                done = true; listener.cancel(); cont.resume(with: r)
                MainActor.assumeIsolated { pending = nil }   // listener callbacks run on the main queue
            }
            pending = (listener, { finish(.failure(Err("Linear login was restarted"))) })
            listener.newConnectionHandler = { conn in
                guard isLoopback(conn.endpoint) else { conn.cancel(); return }
                conn.start(queue: .main)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                    let req = String(decoding: data ?? Data(), as: UTF8.self)
                    let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    let q = URLComponents(string: "http://localhost\(path)")?.queryItems ?? []
                    func item(_ n: String) -> String? { q.first { $0.name == n }?.value }
                    let code = item("code")
                    let ok = code != nil && item("state") == state
                    let body = ok ? "Logged in to Linear. You can close this tab." : "Linear login failed. Close this tab and try again."
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    guard path.hasPrefix("/callback") else { return }   // ignore favicon etc.
                    let why = item("error_description") ?? item("error") ?? "the reply didn't match this login"
                    finish(ok ? .success(code!) : .failure(Err("Linear login failed: \(why)")))
                }
            }
            listener.stateUpdateHandler = { s in
                switch s {
                case .ready: if !open() { finish(.failure(Err("Couldn't open the browser for Linear login"))) }
                case .failed(let e), .waiting(let e): finish(.failure(Err("Can't listen on port \(port): \(e)")))
                default: break
                }
            }
            listener.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { finish(.failure(Err("Linear login timed out"))) }
        }
    }

    private static func isLoopback(_ e: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = e else { return false }
        switch host {
        case .ipv4(let a): return a == .loopback
        case .ipv6(let a): return a == .loopback || a.asIPv4 == .loopback
        case .name(let n, _): return n == "localhost"
        @unknown default: return false
        }
    }

    private static func randomString(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

// Critical-labelled tickets assigned to me: open ones created in the last `days`, plus done in the last 7.
// Two lists, not one `or:` filter — Linear ignored the `or` and returned everything.
enum LinearAPI {
    static let teams = ["Engineering", "Product"]
    static let days = 14

    static func fetch(_ cr: Creds) async throws -> (viewer: String, tickets: [Ticket]) {
        let teamList = teams.map { "\\\"\($0)\\\"" }.joined(separator: ", ")
        let base = "assignee: { isMe: { eq: true } }, labels: { name: { eqIgnoreCase: \\\"critical\\\" } }, team: { name: { in: [\(teamList)] } }"
        let fields = "nodes { identifier title url createdAt completedAt state { name type } labels { nodes { name } } }"
        let q = "{ viewer { displayName } open: issues(first: 100, filter: { \(base), state: { type: { nin: [\\\"completed\\\", \\\"canceled\\\"] } }, createdAt: { gt: \\\"-P\(days)D\\\" } }) { \(fields) } done: issues(first: 100, filter: { \(base), completedAt: { gt: \\\"-P7D\\\" } }) { \(fields) } }"
        var r = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        r.httpMethod = "POST"
        r.timeoutInterval = 30
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(cr.header, forHTTPHeaderField: "Authorization")
        r.httpBody = Data("{\"query\":\"\(q)\"}".utf8)
        let (d, resp) = try await dataRetrying(r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if status == 401 { throw Unauthorized() }

        // Errors first, on their own: a partial reply (data.open = null) must still show Linear's message.
        struct E: Decodable { let message: String }
        struct Errors: Decodable { let errors: [E]? }
        if let e = (try? JSONDecoder().decode(Errors.self, from: d))?.errors?.first {
            if e.message.localizedCaseInsensitiveContains("authenticat") { throw Unauthorized() }
            throw Err("Linear: \(e.message)")
        }
        guard status == 200 else { throw Err("Linear HTTP \(status): \(String(decoding: d.prefix(200), as: UTF8.self))") }

        struct List: Decodable { let nodes: [Ticket] }
        struct Viewer: Decodable { let displayName: String }
        struct D: Decodable { let viewer: Viewer; let open: List; let done: List }
        struct R: Decodable { let data: D }
        do {
            let data = try JSONDecoder().decode(R.self, from: d).data
            return (data.viewer.displayName, data.open.nodes + data.done.nodes)
        } catch {
            throw Err("Unexpected Linear reply: \(error)")
        }
    }
}

// One retry for a dropped keep-alive connection ("The network connection was lost", -1005) and similar.
func dataRetrying(_ r: URLRequest) async throws -> (Data, URLResponse) {
    do { return try await URLSession.shared.data(for: r) }
    catch let e as URLError where [.networkConnectionLost, .timedOut, .cannotConnectToHost, .dnsLookupFailed].contains(e.code) {
        try await Task.sleep(nanoseconds: 1_000_000_000)
        return try await URLSession.shared.data(for: r)
    }
}

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

extension String {
    var formEncoded: String {
        addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? self
    }
}
