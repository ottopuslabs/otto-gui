# Homebrew cask template. The release workflow fills in {{…}} and attaches the result to the
# GitHub Release; copy it into your tap (e.g. <owner>/homebrew-tap/Casks/strand.rb).
cask "strand" do
  version "{{VERSION}}"
  sha256 "{{SHA256}}"

  url "https://github.com/{{REPO}}/releases/download/v#{version}/Strand-#{version}.dmg"
  name "Strand"
  desc "Fast native Git client for working alongside AI coding agents"
  homepage "https://github.com/{{REPO}}"

  depends_on macos: ">= :sonoma"

  app "Strand.app"

  zap trash: "~/Library/Preferences/dev.strand.Strand.plist"
end
