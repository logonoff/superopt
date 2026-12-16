cask "superopt" do
  version "27.2.2"
  sha256 "cf29017af39f677442f99f9efd5cca83cb1f0a531fd03759adc833eb26cc2121"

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
      System & App Protection Override
      Input Monitoring
    The first time you open SuperOpt, turn both on in System Settings > Privacy & Security.

    SuperOpt isn’t signed with a Developer ID certificate.
    The Homebrew cask removes the quarantine attribute for you.
    If macOS still says SuperOpt is damaged and can’t be opened, run:
      xattr -rd com.apple.quarantine #{appdir}/SuperOpt.app
  EOS
end
