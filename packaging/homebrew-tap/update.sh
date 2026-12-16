#!/bin/sh
# Writes Casks/ from the graft.rb asset of each release in $SRC (owner/graft-gui):
#   graft.rb          newest stable release
#   graft@beta.rb     newest release, release candidates included
#   graft@X.Y.Z.rb    every stable release, written once and kept
set -eu
mkdir -p Casks

cask() { # <tag> <token>
  gh release download "$1" -R "$SRC" -p graft.rb -O - | sed "s/^cask \"graft\"/cask \"$2\"/" > "Casks/$2.rb.tmp"
  mv "Casks/$2.rb.tmp" "Casks/$2.rb"
}

releases=$(gh release list -R "$SRC" --exclude-drafts --limit 200 --json tagName,isPrerelease \
  --jq '.[] | "\(.tagName) \(.isPrerelease)"')
[ -n "$releases" ] || exit 0

cask "$(echo "$releases" | head -1 | cut -d' ' -f1)" graft@beta

stable=$(echo "$releases" | awk '$2 == "false" { print $1 }')
[ -z "$stable" ] && exit 0
cask "$(echo "$stable" | head -1)" graft
for tag in $stable; do
  [ -f "Casks/graft@${tag#v}.rb" ] || cask "$tag" "graft@${tag#v}"
done
