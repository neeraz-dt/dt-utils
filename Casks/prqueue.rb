# brew tap neeraz-dt/dt-utils https://github.com/neeraz-dt/dt-utils && brew install --cask prqueue
# version and sha256 are set by prqueue/scripts/release.sh.
cask "prqueue" do
  version "1.6"
  sha256 "b032c0ee4580ebb08aef343e6ca672ec05e3e704e79d0f57ea2a7136ec9b5c95"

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
