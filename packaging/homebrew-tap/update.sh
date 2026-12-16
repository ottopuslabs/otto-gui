#!/bin/sh
# Writes Casks/ from the octo.rb asset of each release in $SRC (owner/octo-gui):
#   octo.rb          newest stable release
#   octo@beta.rb     newest release, release candidates included
#   octo@X.Y.Z.rb    every stable release, written once and kept
set -eu
mkdir -p Casks

cask() { # <tag> <token>
  gh release download "$1" -R "$SRC" -p octo.rb -O - | sed "s/^cask \"octo\"/cask \"$2\"/" > "Casks/$2.rb.tmp"
  mv "Casks/$2.rb.tmp" "Casks/$2.rb"
}

releases=$(gh release list -R "$SRC" --exclude-drafts --limit 200 --json tagName,isPrerelease \
  --jq '.[] | "\(.tagName) \(.isPrerelease)"')
[ -n "$releases" ] || exit 0

cask "$(echo "$releases" | head -1 | cut -d' ' -f1)" octo@beta

stable=$(echo "$releases" | awk '$2 == "false" { print $1 }')
[ -z "$stable" ] && exit 0
cask "$(echo "$stable" | head -1)" octo
for tag in $stable; do
  [ -f "Casks/octo@${tag#v}.rb" ] || cask "$tag" "octo@${tag#v}"
done
