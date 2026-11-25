import Foundation

// Ghostty only in v1. New tab in the window with the most tabs (new window if none);
// the command is typed into the user's normal shell so PATH and aliases apply.
enum Ghostty {
    static let cwd = NSHomeDirectory() + "/drivetrain/tesseract"

    /// Returns the new terminal's id so ▶️ can jump back to it later.
    static func open(_ cmd: String) throws -> String {
        try run("""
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
    }

    /// False if that terminal is gone.
    static func focus(_ terminalID: String) -> Bool {
        (try? run("""
        tell application "Ghostty"
          focus terminal id \(q(terminalID))
          activate
        end tell
        """)) != nil
    }

    private static func q(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func run(_ src: String) throws -> String {
        var err: NSDictionary?
        let out = NSAppleScript(source: src)?.executeAndReturnError(&err)
        if let err { throw Err(err[NSAppleScript.errorMessage] as? String ?? "AppleScript failed") }
        return out?.stringValue ?? ""
    }
}

// A ticket's session is running if a `claude` process was started with `-n ENG-X` or `--resume ENG-X`.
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
