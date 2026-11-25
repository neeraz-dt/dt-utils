import Foundation

// New tab in the Ghostty window with the most tabs (new window if none); the command is
// typed into the user's normal shell so PATH and aliases apply.
enum Ghostty {
    static let cwd = NSHomeDirectory() + "/drivetrain/tesseract"
    static let notAllowed = -1743   // errAEEventNotPermitted: Automation permission denied

    /// Returns the new terminal's id so "Go to Claude session" can focus it later.
    static func open(_ cmd: String) throws -> String {
        let id = try run("""
        tell application "Ghostty"
          set cfg to new surface configuration
          set initial working directory of cfg to \(q(cwd))
          set initial input of cfg to \(q(cmd)) & linefeed
          set best to missing value
          set most to 0
          repeat with w in windows
            set n to count of tabs of w
            if n > most then
              set most to n
              set best to contents of w
            end if
          end repeat
          if best is missing value then
            set w to new window with configuration cfg
            set t to focused terminal of selected tab of w
          else
            set tb to new tab in best with configuration cfg
            activate window best
            set t to focused terminal of tb
          end if
          activate
          return id of t
        end tell
        """)
        guard !id.isEmpty else { throw Err("Ghostty didn't return the new tab's id") }
        return id
    }

    /// Throws if the terminal is gone or AppleScript fails (check `Err.code` for `notAllowed`).
    static func focus(_ terminalID: String) throws {
        _ = try run("""
        tell application "Ghostty"
          focus terminal id \(q(terminalID))
          activate
        end tell
        """)
    }

    private static func q(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func run(_ src: String) throws -> String {
        guard let script = NSAppleScript(source: src) else { throw Err("Couldn't build the Ghostty AppleScript") }
        var err: NSDictionary?
        let out = script.executeAndReturnError(&err)
        if let err {
            throw Err(err[NSAppleScript.errorMessage] as? String ?? "AppleScript failed",
                      code: err[NSAppleScript.errorNumber] as? Int ?? 0)
        }
        return out.stringValue ?? ""
    }
}

// Running = a `claude` process with -n/--name or -r/--resume ENG-X in its arguments.
enum Sessions {
    static func running(_ ids: [String]) -> Set<String> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "args="]
        let pipe = Pipe()
        p.standardOutput = pipe
        guard (try? p.run()) != nil else { return [] }
        let out = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        p.waitUntilExit()
        let claude = out.split(separator: "\n").filter { $0.range(of: #"(^|/)claude\s"#, options: .regularExpression) != nil }
        return Set(ids.filter { id in
            claude.contains { $0.range(of: #"\s(-n|--name|-r|--resume)\s+'?"# + id + #"\b"#, options: .regularExpression) != nil }
        })
    }
}
