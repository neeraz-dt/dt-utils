import AppKit
import CryptoKit
import Foundation
import Network
import Security

struct Err: LocalizedError { let errorDescription: String?; init(_ m: String) { errorDescription = m } }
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
    static func load() -> Creds? {
        var q = base; q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Creds.self, from: d)
    }
    static func save(_ c: Creds?) {
        SecItemDelete(base as CFDictionary)
        guard let c, let d = try? JSONEncoder().encode(c) else { return }
        var add = base; add[kSecValueData as String] = d
        SecItemAdd(add as CFDictionary, nil)
    }
}

// OAuth 2 with PKCE (no client secret). Linear: access token 24h, refresh token 30 days.
// Register an OAuth app in Linear → Settings → API with this redirect URL.
enum LinearAuth {
    static let port: UInt16 = 53682
    static let redirect = "http://localhost:53682/callback"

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

    static func refresh(_ cr: Creds, clientID: String) async throws -> Creds {
        guard let r = cr.refresh else { throw Unauthorized() }
        return try await token(["grant_type": "refresh_token", "refresh_token": r, "client_id": clientID])
    }

    private static func token(_ form: [String: String]) async throws -> Creds {
        var r = URLRequest(url: URL(string: "https://api.linear.app/oauth/token")!)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = form.map { "\($0.key)=\($0.value.formEncoded)" }.joined(separator: "&").data(using: .utf8)
        let (d, resp) = try await URLSession.shared.data(for: r)
        struct T: Decodable { let access_token: String; let refresh_token: String?; let expires_in: Double? }
        guard (resp as? HTTPURLResponse)?.statusCode == 200, let t = try? JSONDecoder().decode(T.self, from: d) else {
            throw Err("Linear login failed: \(String(decoding: d.prefix(200), as: UTF8.self))")
        }
        return Creds(kind: "oauth", token: t.access_token, refresh: t.refresh_token,
                     expiry: t.expires_in.map { Date().addingTimeInterval($0) })
    }

    // One-shot local web server for the redirect; open for at most 5 minutes.
    private static func waitForCode(state: String, open: @escaping () -> Void) async throws -> String {
        let listener = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        return try await withCheckedThrowingContinuation { cont in
            var done = false
            func finish(_ r: Result<String, Error>) {
                guard !done else { return }
                done = true; listener.cancel(); cont.resume(with: r)
            }
            listener.newConnectionHandler = { conn in
                conn.start(queue: .main)
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, _, _ in
                    let req = String(decoding: data ?? Data(), as: UTF8.self)
                    let path = req.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                    let q = URLComponents(string: "http://localhost\(path)")?.queryItems ?? []
                    let code = q.first { $0.name == "code" }?.value
                    let ok = code != nil && q.first { $0.name == "state" }?.value == state
                    let body = ok ? "Logged in to Linear. You can close this tab." : "Linear login failed. Close this tab and try again."
                    let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nConnection: close\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
                    conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
                    guard path.hasPrefix("/callback") else { return }   // ignore favicon etc.
                    finish(ok ? .success(code!) : .failure(Err("Linear login was denied, or the reply didn't match")))
                }
            }
            listener.stateUpdateHandler = { s in
                switch s {
                case .ready: open()
                case .failed(let e): finish(.failure(Err("Can't listen on port \(port): \(e)")))
                default: break
                }
            }
            listener.start(queue: .main)
            DispatchQueue.main.asyncAfter(deadline: .now() + 300) { finish(.failure(Err("Linear login timed out"))) }
        }
    }

    private static func randomString(_ n: Int) -> String {
        var b = [UInt8](repeating: 0, count: n)
        _ = SecRandomCopyBytes(kSecRandomDefault, n, &b)
        return Data(b).base64URL
    }
}

// Critical tickets assigned to me: open ones created in the last `days`, plus done in the last 7.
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
        if (resp as? HTTPURLResponse)?.statusCode == 401 { throw Unauthorized() }
        struct List: Decodable { let nodes: [Ticket] }
        struct Viewer: Decodable { let displayName: String }
        struct D: Decodable { let viewer: Viewer; let open: List; let done: List }
        struct R: Decodable { let data: D?; let errors: [E]? }
        struct E: Decodable { let message: String }
        guard let res = try? JSONDecoder().decode(R.self, from: d) else {
            throw Err("Bad Linear reply: \(String(decoding: d.prefix(200), as: UTF8.self))")
        }
        if let e = res.errors?.first {
            if e.message.localizedCaseInsensitiveContains("authenticat") { throw Unauthorized() }
            throw Err("Linear: \(e.message)")
        }
        guard let data = res.data else { throw Err("Linear returned no data") }
        return (data.viewer.displayName, data.open.nodes + data.done.nodes)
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
