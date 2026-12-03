#!/usr/bin/env bash
# Publishes a release to the folders people update from (a OneDrive folder named herdr-mac,
# shared with them; a folder another Mac reads over the network), separated by colons:
#   HERDR_MAC_RELEASES=~/Library/CloudStorage/OneDrive-<org>/herdr-mac:~/Public/HerdrMac scripts/publish.sh "release notes"
# (or set HERDR_MAC_RELEASES in scripts/local.env, which isn't committed).
# `scripts/publish.sh --debug "notes"` publishes a debug build instead, to the Debug folder
# of each of HERDR_MAC_DEBUG_RELEASES (debug builds update from there).
# Writes HerdrMac.zip first and version.json last, with the zip's size and SHA-256, so an
# app never offers a zip that hasn't finished syncing.
set -euo pipefail
CONFIG=release
[ "${1:-}" = --debug ] && { CONFIG=debug; shift; }
NOTES=${1:?usage: scripts/publish.sh [--debug] "release notes"}
ROOT=$(cd "$(dirname "$0")/.." && pwd)
[ -f "$ROOT/scripts/local.env" ] && . "$ROOT/scripts/local.env"
if [ "$CONFIG" = debug ]; then
  RELEASES=${HERDR_MAC_DEBUG_RELEASES:?set HERDR_MAC_DEBUG_RELEASES to the folders for debug builds (see scripts/local.env.example)}
else
  RELEASES=${HERDR_MAC_RELEASES:?set HERDR_MAC_RELEASES to the release folders (see scripts/local.env.example)}
fi
cd "$ROOT"
BUILD=$(date +%Y%m%d%H%M%S)
TMP=$(mktemp -d -t herdr-mac-publish.XXXXXX)
# A debug build goes together in the temporary folder: one debug app on disk is the test
# copy, and macOS opens any registered copy of a bundle id (a notification clicked).
APP=build/release/HerdrMac.app
[ "$CONFIG" = debug ] && APP=$TMP/HerdrMacDebug.app
APP=$APP BUILD=$BUILD scripts/bundle.sh "$CONFIG" >/dev/null
ditto -c -k --sequesterRsrc --keepParent "$APP" "$TMP/HerdrMac.zip"
[ "$CONFIG" = debug ] && rm -rf "$APP"
SIZE=$(stat -f %z "$TMP/HerdrMac.zip")
SHA=$(shasum -a 256 "$TMP/HerdrMac.zip" | cut -d' ' -f1)
python3 -I -c 'import json,sys; print(json.dumps({"version": sys.argv[1], "build": int(sys.argv[2]), "size": int(sys.argv[3]), "sha256": sys.argv[4], "notes": sys.argv[5]}, indent=2))' \
  "$(cat VERSION)" "$BUILD" "$SIZE" "$SHA" "$NOTES" > "$TMP/version.json"
IFS=: read -ra FOLDERS <<< "$RELEASES"
for DEST in "${FOLDERS[@]}"; do
  DEST=${DEST/#\~/$HOME}
  [ "$CONFIG" = debug ] && DEST=$DEST/Debug
  mkdir -p "$DEST"
  cp "$TMP/HerdrMac.zip" "$DEST/HerdrMac.zip.part" && mv -f "$DEST/HerdrMac.zip.part" "$DEST/HerdrMac.zip"
  cp "$TMP/version.json" "$DEST/version.json.part" && mv -f "$DEST/version.json.part" "$DEST/version.json"
  echo "published $(cat VERSION) ($BUILD) to $DEST"
done
