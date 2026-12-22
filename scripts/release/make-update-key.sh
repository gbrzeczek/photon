#!/bin/bash
# Creates the key that signs Photon's updates, once, on a Mac. Writes its public half into
# Config/Info.plist, to be committed, and the private half to a file outside the repository.
#
# Never replace the key. Installed copies accept only updates signed with the one they carry, so a new
# key leaves every user to update by hand.
#
# Usage: make-update-key.sh <output-dir>
set -euo pipefail

OUT="${1:?usage: make-update-key.sh <output-dir>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
PLIST="$HERE/../../Config/Info.plist"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"
KEY_FILE="$OUT/photon-update-key.txt"

if git -C "$OUT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "error: $OUT is inside a git repository. Choose a directory outside it." >&2
  exit 1
fi
if [ -n "$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$PLIST")" ]; then
  echo "error: Config/Info.plist already has an update key. Keep using it." >&2
  exit 1
fi
if [ -e "$KEY_FILE" ]; then
  echo "error: $KEY_FILE already exists. Move it away first." >&2
  exit 1
fi

umask 077
KEYS="$(swift "$HERE/update-key.swift" generate)"
PUBLIC="$(sed -n 2p <<< "$KEYS")"
if [ -z "$PUBLIC" ]; then
  echo "error: no key was made." >&2
  exit 1
fi
sed -n 1p <<< "$KEYS" | tr -d '\n' > "$KEY_FILE"
/usr/libexec/PlistBuddy -c "Set :SUPublicEDKey $PUBLIC" "$PLIST"

cat <<MSG
Public key, now in Config/Info.plist: $PUBLIC
Private key: $KEY_FILE

1. Add the private key as the repository secret PHOTON_UPDATE_KEY, for example with
   gh secret set PHOTON_UPDATE_KEY < "$KEY_FILE"
2. Keep a copy of the file somewhere safe, such as a password manager. GitHub never shows it again.
3. Commit Config/Info.plist.
MSG
