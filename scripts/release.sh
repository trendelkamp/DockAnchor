#!/bin/zsh
# Builds, signs, notarizes and publishes a DockAnchor release.
#
#   scripts/release.sh --build-only            build, sign, notarize, zip; publish nothing
#   scripts/release.sh <release-notes.md>      the same, then tag, GitHub release and Homebrew tap
#
# The version comes from MARKETING_VERSION in the Xcode project: bump it and commit first.
# A zip that --build-only already made for the same commit is reused, so the published
# file is the one that was tested.
#
# Needs on this Mac:
#   - Xcode, and the GitHub CLI (`gh`) signed in with push access to both repositories
#   - a "Developer ID Application" certificate of the team below in the keychain
#   - notarization credentials stored once with:
#       xcrun notarytool store-credentials "$NOTARY_PROFILE" --apple-id <id> --team-id <team>
# No credentials are read from or written to the repository.
#
# Settings (environment variables):
#   TEAM_ID         Apple Developer team      (default SU5NQCPP8W)
#   NOTARY_PROFILE  notarytool keychain profile (default dockanchor-notary)
#   REPO            GitHub repository          (default trendelkamp/DockAnchor)
#   TAP_REPO        Homebrew tap repository    (default trendelkamp/homebrew-tap)
#   OUT_DIR         build output               (default build/release, ignored by git)

set -euo pipefail

TEAM_ID=${TEAM_ID:-SU5NQCPP8W}
NOTARY_PROFILE=${NOTARY_PROFILE:-dockanchor-notary}
REPO=${REPO:-trendelkamp/DockAnchor}
TAP_REPO=${TAP_REPO:-trendelkamp/homebrew-tap}

root=${0:A:h:h}
cd "$root"
OUT_DIR=${OUT_DIR:-$root/build/release}

die() { print -u2 "error: $*"; exit 1; }
step() { print "\n==> $*"; }

build_only=false
notes=""
case "${1:-}" in
  --build-only) build_only=true ;;
  ""|-h|--help) sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  *) notes=${1:A}; [[ -f $notes ]] || die "release notes file not found: $1" ;;
esac

version=$(sed -n 's/.*MARKETING_VERSION = \([0-9.]*\);.*/\1/p' DockAnchor.xcodeproj/project.pbxproj | sort -u | grep -v '^1\.0$')
[[ $(print -r -- "$version" | wc -l) -eq 1 && -n $version ]] || die "can't read one app version from the project: '$version'"
tag=v$version
commit=$(git rev-parse HEAD)
zip=$OUT_DIR/DockAnchor-$version.zip
stamp=$OUT_DIR/DockAnchor-$version.commit

# --- Checks -----------------------------------------------------------------
[[ -z $(git status --porcelain) ]] || die "the working tree has uncommitted changes"
if ! $build_only; then
  [[ $(git branch --show-current) == main ]] || die "releases are made from main"
  remote=$(git remote -v | awk -v r="$REPO" 'index($2, r) && $3 == "(push)" { print $1; exit }')
  [[ -n $remote ]] || die "no git remote points to $REPO"
  git fetch -q "$remote" main --tags
  [[ $commit == $(git rev-parse "$remote/main") ]] || die "main differs from $remote/main: push or pull first"
  git rev-parse -q --verify "refs/tags/$tag" >/dev/null && die "tag $tag already exists: bump MARKETING_VERSION"
  gh release view "$tag" -R "$REPO" >/dev/null 2>&1 && die "release $tag already exists on GitHub"
fi

# --- Build, sign, notarize ----------------------------------------------------
if [[ -f $zip && -f $stamp && $(<$stamp) == $commit ]]; then
  step "Reusing $zip, built from this commit"
else
  step "Building DockAnchor $version (universal, Developer ID, team $TEAM_ID)"
  rm -rf "$OUT_DIR"; mkdir -p "$OUT_DIR"
  xcodebuild build -project DockAnchor.xcodeproj -scheme DockAnchor -configuration Release \
    -destination 'generic/platform=macOS' -derivedDataPath "$OUT_DIR/dd" \
    CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="Developer ID Application" DEVELOPMENT_TEAM="$TEAM_ID" \
    OTHER_CODE_SIGN_FLAGS=--timestamp CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO \
    ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO > "$OUT_DIR/xcodebuild.log" 2>&1 \
    || { tail -30 "$OUT_DIR/xcodebuild.log"; die "build failed, see $OUT_DIR/xcodebuild.log"; }
  app=$OUT_DIR/dd/Build/Products/Release/DockAnchor.app

  step "Checking the build"
  archs=$(lipo -archs "$app/Contents/MacOS/DockAnchor")
  [[ $archs == *arm64* && $archs == *x86_64* ]] || die "not a universal binary: $archs"
  built=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$app/Contents/Info.plist")
  [[ $built == $version ]] || die "the app says version $built, expected $version"
  codesign --verify --deep --strict "$app"
  # Capture before matching: with pipefail, `cmd | grep -q` fails at random when grep exits
  # early and cmd dies of SIGPIPE.
  signature=$(codesign -dvv "$app" 2>&1)
  [[ $signature == *"TeamIdentifier=$TEAM_ID"* ]] || die "not signed by team $TEAM_ID"
  # get-task-allow makes notarization fail
  entitlements=$(codesign -d --entitlements - "$app" 2>/dev/null || true)
  [[ $entitlements == *get-task-allow* ]] && die "the app has the get-task-allow entitlement"
  print "version $built, $archs, signed by $TEAM_ID"

  step "Notarizing (this takes a few minutes)"
  ditto -c -k --keepParent "$app" "$OUT_DIR/notarize.zip"
  xcrun notarytool submit "$OUT_DIR/notarize.zip" --keychain-profile "$NOTARY_PROFILE" --wait \
    | tee "$OUT_DIR/notary.log" | tail -3
  grep -q "status: Accepted" "$OUT_DIR/notary.log" || die "notarization was not accepted, see $OUT_DIR/notary.log"
  xcrun stapler staple "$app" >/dev/null
  xcrun stapler validate "$app" >/dev/null
  gatekeeper=$(spctl -a -vv "$app" 2>&1 || true)
  [[ $gatekeeper == *"source=Notarized Developer ID"* ]] || die "Gatekeeper does not accept the app"
  rm -f "$OUT_DIR/notarize.zip"

  ditto -c -k --keepParent "$app" "$zip"
  print -r -- "$commit" > "$stamp"
fi
sha=$(shasum -a 256 "$zip" | cut -d' ' -f1)
print "zip:    $zip\nsha256: $sha"

if $build_only; then
  print "\nBuilt only. Nothing was tagged or published."
  exit 0
fi

# --- Publish ----------------------------------------------------------------
step "Publishing $tag on $REPO"
git tag "$tag"
git push -q "$remote" "$tag"
gh release create "$tag" -R "$REPO" --title "DockAnchor $version" --notes-file "$notes" "$zip"

step "Updating the Homebrew tap $TAP_REPO"
tap=$(mktemp -d)
trap 'rm -rf "$tap"' EXIT
gh repo clone "$TAP_REPO" "$tap" -- -q
cask=$tap/Casks/dockanchor.rb
sed -i '' -e "s/^\( *version \)\"[^\"]*\"/\1\"$version\"/" -e "s/^\( *sha256 \)\"[^\"]*\"/\1\"$sha\"/" "$cask"
grep -q "version \"$version\"" "$cask" && grep -q "sha256 \"$sha\"" "$cask" || die "could not update $cask"
git -C "$tap" commit -q -am "dockanchor $version"
git -C "$tap" push -q

# The uploaded file must be the one the cask points to.
uploaded=$(gh api "repos/$REPO/releases/tags/$tag" --jq '.assets[0].digest')
[[ $uploaded == "sha256:$sha" ]] || die "the uploaded zip has digest $uploaded, expected sha256:$sha"

print "\nReleased DockAnchor $version: https://github.com/$REPO/releases/tag/$tag"
print "Upgrade with: brew update && brew upgrade --cask --greedy dockanchor"
