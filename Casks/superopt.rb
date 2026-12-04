cask "superopt" do
  version "27.2.1"
  sha256 "875609b51c604fad7d4675dc9351dc36971bb27b41bcf23e7ad016bea3db9a6a"

  url "https://github.com/logonoff/superopt/releases/download/#{version}/SuperOpt.zip"
  name "SuperOpt"
  desc "Menu bar app that brings GNOME desktop behavior to macOS"
  homepage "https://logonoff.co/superopt"

  livecheck do
    url :url
    strategy :github_latest
  end

  depends_on macos: :golden_gate

  app "SuperOpt.app"

  postflight_steps do
    run "/usr/bin/xattr", args: ["-rd", "com.apple.quarantine", "{{appdir}}/SuperOpt.app"]
  end

  zap trash: "~/Library/Preferences/co.logonoff.superopt.plist"

  caveats <<~EOS
    SuperOpt requires two permissions:
      Device Control and Data Access
      Input Monitoring
    The first time you open SuperOpt, turn both on in System Settings > Privacy & Security.

    SuperOpt isn’t signed with a Developer ID certificate.
    The Homebrew cask removes the quarantine attribute for you.
    If macOS still says SuperOpt is damaged and can’t be opened, run:
      xattr -rd com.apple.quarantine #{appdir}/SuperOpt.app
  EOS
end
