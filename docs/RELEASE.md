# Releasing Committo (SPEC §12, M6)

Updates use Sparkle 2: an EdDSA-signed appcast, notarized Developer ID builds, stable and beta channels. Nothing is
published by the repository on its own: `.github/workflows/release.yml` runs only on a `v*` tag (or by hand) and leaves a
**draft** GitHub release.

## What the owner must supply (nothing here is guessed or committed)

| Item | Where | Notes |
|---|---|---|
| Apple Developer ID Application certificate (.p12, base64) | secret `DEVELOPER_ID_CERT_P12_BASE64`, `DEVELOPER_ID_CERT_PASSWORD` | `base64 -i cert.p12` |
| Signing identity | secret `DEVELOPER_ID_IDENTITY` | `Developer ID Application: Name (TEAMID)` |
| Notarization account | secrets `APPLE_ID`, `APPLE_TEAM_ID`, `APPLE_APP_PASSWORD` | app-specific password; or use `NOTARY_PROFILE` (a `notarytool store-credentials` profile) locally |
| Sparkle EdDSA key pair | secret `SPARKLE_ED_PRIVATE_KEY`; variable `COMMITTO_SU_PUBLIC_ED_KEY` | `generate_keys` (in `.build/artifacts/sparkle/Sparkle/bin`) prints the public key; `generate_keys -x file` exports the private one. Back it up: losing it strands every installed copy |
| Feed URL | variable `COMMITTO_FEED_URL` | the host is **not decided**. `Info.plist` ships `updates.example.invalid`, so updates stay off in builds without it |
| Archive URL prefix | variable `COMMITTO_DOWNLOAD_PREFIX` | https directory the zip is served from |

Until the feed and the public key are set, the app runs normally, Settings → Updates says what is missing and the
updater is not started.

## Local build

```bash
Scripts/bundle.sh                       # ad hoc signed, no updates, for local use
CODESIGN_IDENTITY="Developer ID Application: …" NOTARY_PROFILE=committo \
COMMITTO_VERSION=0.2.0 COMMITTO_BUILD=2 COMMITTO_FEED_URL=https://… COMMITTO_SU_PUBLIC_ED_KEY=… \
COMMITTO_ARCHIVE=1 Scripts/bundle.sh    # signed, notarized, stapled, dist/Committo-0.2.0.zip
SPARKLE_ED_PRIVATE_KEY=… COMMITTO_DOWNLOAD_PREFIX=https://…/ Scripts/make-appcast.sh dist/Committo-0.2.0.zip notes.html
```

`COMMITTO_CHANNEL=beta` tags the new appcast item `sparkle:channel=beta`; stable users never see it. A tag with a
hyphen (`v0.3.0-beta.1`) is a beta in the workflow. Upload `dist/updates/appcast.xml` and the archive to the feed host.

## Update behaviour

* Checks on launch and every 24 h; downloads in the background; installs on quit or from the popover banner or Settings → Updates; optional install without asking.
* Never relaunches while a merge, rebase, cherry-pick, revert or patch series is stopped in any known repository, an agent run is active, agents are working, or a git job runs (`UpdateSafety`). The relaunch is held and released when the app is quiet.
* Older versions are never installed (`UpdatePolicy`), a stable build is never moved onto a pre-release, and Sparkle rejects any archive whose EdDSA signature does not match (`SUVerifyUpdateBeforeExtraction`).
* MCP: `update_check`, `update_install` (write tier). `committo` lives in `Committo.app/Contents/Resources/bin` and is replaced with the app.

## Not yet verified (needs the credentials above and a second Mac)

Notarization and stapling, a real 0.1 → 0.2 update on a clean Mac, rollback after a failed install, delta updates,
the 72-hour soak and the two-week beta (99.5% crash-free).
