# Homebrew cask template. The release workflow fills in {{…}} and attaches the result to the
# GitHub Release; the tap (<owner>/homebrew-tap) picks it up from there.
cask "graft" do
  version "{{VERSION}}"
  sha256 "{{SHA256}}"

  url "https://github.com/{{REPO}}/releases/download/v#{version}/Graft-#{version}.dmg"
  name "Graft"
  desc "Fast native Git client for working alongside AI coding agents"
  homepage "https://github.com/{{REPO}}"

  depends_on macos: ">= :sonoma"

  app "Graft.app"

  # unsigned-begin: removed by the release workflow when the build is notarized
  postflight do
    system_command "/usr/bin/xattr", args: ["-dr", "com.apple.quarantine", "#{appdir}/Graft.app"]
  end

  caveats "This build is not notarized; the cask removed the quarantine flag so it opens."
  # unsigned-end

  zap trash: "~/Library/Preferences/io.github.graftgit.Graft.plist"
end
