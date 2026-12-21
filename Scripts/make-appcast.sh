#!/usr/bin/env bash
# Adds a release archive to the Sparkle appcast and signs it (EdDSA) with Sparkle's generate_appcast. SPEC §12.
#   SPARKLE_ED_PRIVATE_KEY   required: the private EdDSA key (output of `generate_keys -x`), as a secret, never in the repo
#   COMMITTO_DOWNLOAD_PREFIX required: public URL directory the archives are uploaded to (https://…/)
#   COMMITTO_CHANNEL         stable (default) or beta
#   COMMITTO_NOTES_PREFIX    optional: URL directory of the release-notes .html files
# Usage: Scripts/make-appcast.sh dist/Committo-0.2.0.zip [notes.html]   →  dist/updates/appcast.xml (+ archives)
set -euo pipefail
cd "$(dirname "$0")/.."
ARCHIVE="${1:?usage: make-appcast.sh <archive.zip> [release-notes.html]}"; NOTES="${2:-}"
: "${SPARKLE_ED_PRIVATE_KEY:?set SPARKLE_ED_PRIVATE_KEY (see docs/RELEASE.md)}"
: "${COMMITTO_DOWNLOAD_PREFIX:?set COMMITTO_DOWNLOAD_PREFIX, the https URL the archive will be served from}"
case "$COMMITTO_DOWNLOAD_PREFIX" in https://*) ;; *) echo "COMMITTO_DOWNLOAD_PREFIX must be https" >&2; exit 1;; esac
CHANNEL="${COMMITTO_CHANNEL:-stable}"
TOOL=$(find .build/artifacts -path '*sparkle/Sparkle/bin/generate_appcast' 2>/dev/null | head -1)
[ -x "$TOOL" ] || { echo "generate_appcast not found: run 'swift build' to fetch Sparkle" >&2; exit 1; }

OUT=dist/updates; mkdir -p "$OUT"
cp "$ARCHIVE" "$OUT/"
BASE=$(basename "$ARCHIVE" .zip)
[ -n "$NOTES" ] && cp "$NOTES" "$OUT/$BASE.html"
KEY=$(mktemp); trap 'rm -f "$KEY"' EXIT; chmod 600 "$KEY"; printf '%s' "$SPARKLE_ED_PRIVATE_KEY" > "$KEY"
ARGS=(--ed-key-file "$KEY" --download-url-prefix "$COMMITTO_DOWNLOAD_PREFIX")
[ -n "${COMMITTO_NOTES_PREFIX:-}" ] && ARGS+=(--release-notes-url-prefix "$COMMITTO_NOTES_PREFIX")
# A new item gets the channel tag only for beta; stable items carry none, so stable users never see betas.
[ "$CHANNEL" = beta ] && ARGS+=(--channel beta)
"$TOOL" "${ARGS[@]}" "$OUT"
# Refuse to publish an unsigned feed.
grep -q 'sparkle:edSignature' "$OUT/appcast.xml" || { echo "appcast has no EdDSA signatures" >&2; exit 1; }
echo "Wrote $OUT/appcast.xml. Upload it and $OUT/$(basename "$ARCHIVE") to the feed host."
