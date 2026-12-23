# brew tap neeraz-dt/dt-utils https://github.com/neeraz-dt/dt-utils && brew install --cask prqueue
# version and sha256 are set by prqueue/scripts/release.sh.
cask "prqueue" do
  version "1.7"
  sha256 "c8ac359ec78f248884767e0ff5ceb10859923d9d64c76a308c8e1929c552c438"

  url "https://github.com/neeraz-dt/dt-utils/releases/download/prqueue-v#{version}/PRQueue-#{version}.zip"
  name "PR Queue"
  desc "Menu bar app that keeps queued GitHub PRs up to date and merges them"
  homepage "https://github.com/neeraz-dt/dt-utils/tree/main/prqueue"

  depends_on arch: :arm64
  depends_on macos: :sonoma
  depends_on formula: "gh"

  app "PR Queue.app"

  # Signed ad hoc, not notarized: without this, macOS refuses to open the downloaded app ("damaged").
  postflight_steps do
    run "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "{{appdir}}/PR Queue.app"]
  end

  zap trash: [
    "~/Library/Application Support/PRQueue",
    "~/Library/Preferences/local.prqueue.plist",
  ]
end
