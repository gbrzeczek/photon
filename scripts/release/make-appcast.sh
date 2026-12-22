#!/bin/bash
# Writes the update feed for one release: an appcast.xml with the signed DMG, which installed copies of
# Photon read from the latest GitHub release. Runs on a Mac, after build-dmg.sh.
#
# Usage: PHOTON_UPDATE_KEY=<key> make-appcast.sh --dmg <file> --url <url> --version <version>
#          --build-number <n> --page <url> --notes <markdown file> --output <file>
#
#   --url    Where the DMG will be downloaded from.
#   --page   The release's page.
set -euo pipefail

DMG="" URL="" VERSION="" BUILD_NUMBER="" PAGE="" NOTES="" OUTPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dmg) DMG="${2:?}"; shift 2 ;;
    --url) URL="${2:?}"; shift 2 ;;
    --version) VERSION="${2:?}"; shift 2 ;;
    --build-number) BUILD_NUMBER="${2:?}"; shift 2 ;;
    --page) PAGE="${2:?}"; shift 2 ;;
    --notes) NOTES="${2:?}"; shift 2 ;;
    --output) OUTPUT="${2:?}"; shift 2 ;;
    *) echo "error: unknown argument $1" >&2; exit 64 ;;
  esac
done
for value in "$DMG" "$URL" "$VERSION" "$BUILD_NUMBER" "$PAGE" "$NOTES" "$OUTPUT"; do
  if [ -z "$value" ]; then
    echo "error: an argument is missing. See the top of this script." >&2
    exit 64
  fi
done

HERE="$(cd "$(dirname "$0")" && pwd)"
escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'; }

PUBLIC_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$HERE/../../Config/Info.plist")"
SIGNATURE="$(swift "$HERE/update-key.swift" sign "$DMG" "$PUBLIC_KEY")"
LENGTH="$(wc -c < "$DMG" | tr -d ' ')"
DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"
DESCRIPTION="$(escape < "$NOTES")"
VERSION="$(escape <<< "$VERSION")"
PAGE="$(escape <<< "$PAGE")"
URL="$(escape <<< "$URL")"

cat > "$OUTPUT" <<XML
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Photon</title>
    <item>
      <title>Photon $VERSION</title>
      <pubDate>$DATE</pubDate>
      <link>$PAGE</link>
      <sparkle:version>$BUILD_NUMBER</sparkle:version>
      <sparkle:shortVersionString>$VERSION</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
      <description sparkle:format="markdown">$DESCRIPTION</description>
      <enclosure url="$URL" length="$LENGTH" type="application/octet-stream" sparkle:edSignature="$SIGNATURE"/>
    </item>
  </channel>
</rss>
XML
