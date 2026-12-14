# brew tap neeraz-dt/dt-utils https://github.com/neeraz-dt/dt-utils && brew install --cask prqueue
# version and sha256 are set by prqueue/scripts/release.sh.
cask "prqueue" do
  version "1.2"
  sha256 "ce9f64026adf18e6ddcd37aed88dc7c1942fcc685e5f7e40661cf6a5a0c1654e"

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
