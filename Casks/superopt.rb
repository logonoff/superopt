cask "superopt" do
  version "27.3.0"
  sha256 "42092b970bd16f9b33c2ce2a0dc368c2deb1ffc9b87329d24de97ca556142824"

  url "https://github.com/logonoff/superopt/releases/download/#{version}/SuperOpt.zip"
  name "SuperOpt"
  desc "Menu bar app that adds GNOME hot corners, keyboard shortcuts, and tiling"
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

  uninstall quit: "co.logonoff.superopt"

  zap trash: "~/Library/Preferences/co.logonoff.superopt.plist"

  caveats <<~EOS
    SuperOpt requires two permissions:
      System & App Protection Override
      Input Monitoring
    The first time you open SuperOpt, turn both on in System Settings > Privacy & Security.

    SuperOpt isn’t signed with a Developer ID certificate.
    The Homebrew cask removes the quarantine attribute for you.
    If macOS still says SuperOpt is damaged and can’t be opened, run:
      xattr -rd com.apple.quarantine #{appdir}/SuperOpt.app
  EOS
end
