import Foundation
import Security

struct Err: LocalizedError {
    let errorDescription: String?
    var code = 0   // AppleScript error number, when there is one
    init(_ m: String, code: Int = 0) { errorDescription = m; self.code = code }
}
struct Unauthorized: Error {}

enum Keychain {
    static let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                      kSecAttrService as String: "ai.drivetrain.oncall-critical",
                                      kSecAttrAccount as String: "linear"]

    /// The Linear API key. nil key + nil error = not logged in; an error means the item can't be read.
    static func load() -> (String?, String?) {
        var q = base; q[kSecReturnData as String] = true
        var out: AnyObject?
        let s = SecItemCopyMatching(q as CFDictionary, &out)
        if s == errSecItemNotFound { return (nil, nil) }
        guard s == errSecSuccess, let d = out as? Data else { return (nil, "Keychain read failed: \(message(s))") }
        // ponytail: builds before 2026-11-25 saved {"kind","token"} JSON; drop this once everyone has re-saved.
        struct Old: Decodable { let token: String }
        return ((try? JSONDecoder().decode(Old.self, from: d).token) ?? String(decoding: d, as: UTF8.self), nil)
    }

    /// Update in place, add only if missing: deleting first would lose the old key when the add fails.
    /// Returns an error message, or nil on success.
    static func save(_ key: String?) -> String? {
        guard let key else {
            let s = SecItemDelete(base as CFDictionary)
            return s == errSecSuccess || s == errSecItemNotFound ? nil : "Keychain delete failed: \(message(s))"
        }
        let d = Data(key.utf8)
        var s = SecItemUpdate(base as CFDictionary, [kSecValueData as String: d] as CFDictionary)
        if s == errSecItemNotFound {
            var add = base; add[kSecValueData as String] = d
            s = SecItemAdd(add as CFDictionary, nil)
        }
        return s == errSecSuccess ? nil : "Keychain save failed: \(message(s)). You'll be logged out when the app restarts."
    }

    private static func message(_ s: OSStatus) -> String { (SecCopyErrorMessageString(s, nil) as String?) ?? "status \(s)" }
}

// Critical-labelled tickets assigned to me: open ones created in the last `days`, plus done in the last 7.
// Two lists, not one `or:` filter — Linear ignored the `or` and returned everything.
enum LinearAPI {
    static let teams = ["Engineering", "Product"]
    static let days = 14

    static func fetch(_ key: String) async throws -> (viewer: String, tickets: [Ticket]) {
        let teamList = teams.map { "\\\"\($0)\\\"" }.joined(separator: ", ")
        let base = "assignee: { isMe: { eq: true } }, labels: { name: { eqIgnoreCase: \\\"critical\\\" } }, team: { name: { in: [\(teamList)] } }"
        let fields = "nodes { identifier title url createdAt completedAt state { name type } labels { nodes { name } } }"
        let q = "{ viewer { displayName } open: issues(first: 100, filter: { \(base), state: { type: { nin: [\\\"completed\\\", \\\"canceled\\\"] } }, createdAt: { gt: \\\"-P\(days)D\\\" } }) { \(fields) } done: issues(first: 100, filter: { \(base), completedAt: { gt: \\\"-P7D\\\" } }) { \(fields) } }"
        var r = URLRequest(url: URL(string: "https://api.linear.app/graphql")!)
        r.httpMethod = "POST"
        r.timeoutInterval = 30
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(key, forHTTPHeaderField: "Authorization")   // API keys go in raw, no "Bearer"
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
