# Build, release, secrets, supply chain

Root rules live in [`../AGENTS.md`](../AGENTS.md). Agents never cut releases, sign with a Developer ID, or notarize (see *Boundaries*). This file is for understanding the scripts and for humans running a release.

## Scripts

- **`create_app_bundle.sh`** — release-config build (so perf issues aren't masked), assembles `.app`, copies the `BUNDLE_RESOURCES` allowlist, ad-hoc signs with `entitlements.plist` (or `DEVELOPER_ID` if set).
- **`build_production.sh`** (ask first) — optional universal build (`BUILD_UNIVERSAL=1`), `strip -x`, codesign (never `--deep`), optional notarization (`NOTARY_PROFILE`), `pkgbuild` (skip with `SKIP_PKG=1`).
- **`build_common.sh`** — resource allowlist (a past `cp -R Resources/*` shipped 2.8 MB of junk) and `actool` compilation (SPM does not compile `.xcassets`).

## Release (humans only)

Bump `version.txt`, push tag `X.Y.Z` matching it; `release.yml` builds and publishes. Signing and notarization are optional: no secrets → ad-hoc-signed, un-notarized `.pkg`; a partial secret set fails the run. Runbook: [`.github/workflows/release.md`](../.github/workflows/release.md).

## Secrets

Release signing uses GitHub secrets (`P12_BASE64`, `P12_PASSWORD`, `INSTALLER_P12_BASE64`, `INSTALLER_P12_PASSWORD`, `APPLE_ID`, `APPLE_TEAM_ID`, `APP_SPECIFIC_PASSWORD`) and local env vars (`DEVELOPER_ID`, `NOTARY_PROFILE`). Never print, log, commit, or pass them to other tools. `*.p12`, `*.cer`, `*.key`, and `.env*` files are git-ignored — keep it that way.

## Supply chain

No dependencies (ask first). GitHub Actions are **pinned to full commit SHAs** with the version in a trailing comment; keep them pinned when updating.
