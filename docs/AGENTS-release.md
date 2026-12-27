# Build, release, secrets, supply chain

Root rules live in [`../AGENTS.md`](../AGENTS.md). Agents never cut releases, sign with a Developer ID, or notarize (see *Boundaries*). This file is for understanding the scripts and for humans running a release.

## Scripts

- **`create_app_bundle.sh`** — release-config build (so perf issues aren't masked), assembles `.app`, copies the `BUNDLE_RESOURCES` allowlist, ad-hoc signs with `entitlements.plist` (or `DEVELOPER_ID` if set).
- **`build_production.sh`** (ask first) — optional universal build (`BUILD_UNIVERSAL=1`), `strip -x`, codesign (never `--deep`), optional notarization (`NOTARY_PROFILE`), `pkgbuild` (skip with `SKIP_PKG=1`).
- **`build_common.sh`** — resource allowlist (a past `cp -R Resources/*` shipped 2.8 MB of junk) and `actool` compilation (SPM does not compile `.xcassets`).

## Release (humans only)

Bump `version.txt`, push tag `X.Y.Z` matching it; `release.yml` builds and publishes. A release tag fails closed: without the full signing, notarization and installer secret set the run fails rather than publish an unsigned build. Only a prerelease version (`X.Y.Z-suffix`) may build ad-hoc-signed and un-notarized, and it is published as a GitHub prerelease. A partial secret set always fails. Every `.pkg` gets a build-provenance attestation (`actions/attest-build-provenance`; verify with `gh attestation verify`). The workflow is two jobs: `build` (read-only token, `release` environment, signing secrets, newest non-beta Xcode, keychain deleted afterwards) and `publish` (write token, attestation and release only; it runs no repository code). Keep the write token out of any job that runs build scripts. Runbook: [`.github/workflows/release.md`](../.github/workflows/release.md).

## Secrets

Release signing uses GitHub secrets — kept as environment secrets of the reviewer-gated `release` environment (`P12_BASE64`, `P12_PASSWORD`, `INSTALLER_P12_BASE64`, `INSTALLER_P12_PASSWORD`, `APPLE_ID`, `APPLE_TEAM_ID`, `APP_SPECIFIC_PASSWORD`) and local env vars (`DEVELOPER_ID`, `NOTARY_PROFILE`). Never print, log, commit, or pass them to other tools. `*.p12`, `*.cer`, `*.key`, and `.env*` files are git-ignored — keep it that way. The issue-fix agent workflow has its own secrets and variables, listed under *Issue-fix agent workflow* below.

## Supply chain

No dependencies (ask first). GitHub Actions are **pinned to full commit SHAs** with the version in a trailing comment; keep them pinned when updating. The agent code the issue-fix workflow runs is not pinned: see below. Its tool installs run in the job that holds the LLM keys: `codegraph` is an exact version installed with `--ignore-scripts` (check `npm view <pkg>@<v> dependencies scripts` and let a release age a week before bumping), and the agent's Python requirements are installed with `--require-hashes` once `AGENT_REPO`'s `requirements.txt` carries `--hash` pins (the step warns until then).

## Issue-fix agent workflow

[`.github/workflows/agent-fix-issue.yml`](../.github/workflows/agent-fix-issue.yml) lets an LLM agent propose a fix for an approved issue and open a pull request. It is automation for maintainers, not a way around the *Ask first* and *Never* lists in `AGENTS.md`: its pull requests are reviewed and merged like any other, and the checks that need a human (UI, dark/light, Liquid Glass, Reduce Motion, VoiceOver) still apply.

**Start it.** A maintainer applies the label `agent:fix` to an open issue (needs triage access), or runs *Actions → Agent - fix issue → Run workflow* with an issue number. Read the issue before labelling it: issue text is written by strangers and is the agent's input.

**Jobs.**
- `announce` (ubuntu) validates the configuration, comments on the issue and sets `agent:working`.
- `run-agent` (`AGENT_RUNNER`, default `macos-latest`, 150 minute limit) has read-only permissions and no persisted git credentials. It fetches the issue, pre-builds with `swift build --build-tests`, runs the agent, and uploads the patch and report as the `agent-out` artifact (7 days). The agent code comes from the private repository named by the `AGENT_REPO` variable, checked out at its default branch.
- `publish` (ubuntu) never runs anything the agent produced. A guard step checks the patch first. If it passes, publish applies it on a fresh `fix/…` branch, opens the PR and updates the issue comment. It never pushes to the default branch.

**The guard** is bash in the workflow, tested by `tests/test_workflow_guard.py` in the agent repo. Its list is hard-coded; do not move it into a repository variable. It refuses the whole patch (no push, no PR, label `agent:needs-attention`) if the patch touches:
- `.github/**`, any `*.yml` or `*.yaml`, `Package.swift`, `Package@*.swift`, `Package.resolved` (matched case-insensitively and at any depth), `entitlements.plist`, `version.txt`, `build_*.sh`, `create_app_bundle.sh`, `.gitattributes`, `.gitmodules`, `.githooks/**`, or a path with `..` or a leading `/`;
- agent instructions and tool config: `AGENTS.md`, `CLAUDE.md`, `AGENTS-*.md` (so `docs/AGENTS-*.md`), `.claude/**`, `.cursor/**`, `.vscode/**`, `.idea/**`, `.envrc`, `.gitignore`, `.mcp.json`. Issue text is attacker-controlled; a patch to these would plant instructions every later agent session follows, or a hook that runs when a maintainer opens the branch. A fix that needs a doc update therefore comes back refused, and a maintainer makes the doc change by hand;
- a symlink, a binary, a new executable file or a mode change;
- a file name git has to quote (non-ASCII or special characters).

It does not detect deleted or skipped tests, so a maintainer must still read the diff for those (*Never* list in `AGENTS.md`).

**Configuration.**

| Kind | Name | Notes |
|------|------|-------|
| Variables (required) | `AGENT_REPO`, `AGENT_MODEL` | Agent repository (`owner/name`) and model (for example `openai:gpt-4.1`) |
| Variables (optional) | `AGENT_RUNNER`, `AGENT_MAX_TOKENS`, `AGENT_MAX_MINUTES`, `AGENT_MAX_TOOL_CALLS`, `AGENT_SCOPE_GATE`, `AGENT_LLM_RETRIES`, `AGENT_LLM_TIMEOUT`, `AGENT_DIR`, `OPENAI_BASE_URL`, `LANGFUSE_BASE_URL` | Defaults are in the workflow. `AGENT_DIR` is the folder inside `AGENT_REPO` that holds `main.py` and `framework/` (empty = repo root) |
| Secrets (required) | `AGENT_REPO_TOKEN`, `OPENAI_API_KEY` and/or `ANTHROPIC_API_KEY` | `AGENT_REPO_TOKEN` is a fine-grained, read-only "Contents" token on `AGENT_REPO`. |
| Secrets (optional) | `AGENT_PR_TOKEN`, `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY` | PRs opened with `AGENT_PR_TOKEN` trigger the normal CI; PRs opened with the default `GITHUB_TOKEN` do not |

**Tailscale is off.** The `run-agent` step that joins the tailnet (to reach a private `OPENAI_BASE_URL`) is commented out in the workflow. Turning it on needs the secrets `TS_OAUTH_CLIENT_ID` and `TS_OAUTH_SECRET` (an OAuth client with the `auth_keys` scope that owns `tag:ci`).

**Keys and the agent's shell.** The LLM and Langfuse keys are in the environment of the Python process that runs the agent. The agent's shell commands and its git calls run with an allowlisted environment (toolchain variables only; `AGENT_KEEP_ENV=NAME1,NAME2` adds names). That is a leak barrier, not a sandbox. Use dedicated keys with a spend cap, and never print or log them. The allowlist lives in the agent repository, not here, and only takes effect once it is on `AGENT_REPO`'s default branch.

**Rules for changing it.**
- Editing the workflow is *Ask first* (it is under `.github/workflows/`). Keep every action pinned to a full commit SHA.
- The canonical template, with its setup guide (`SETUP.md`), lives in the agent repository under `integrations/github-issues/`. This file is byte-identical to it: change the canonical file, copy it over this one, and `diff` the two.
- Because the agent code is fetched from `AGENT_REPO`'s default branch without a pin, a push to that repository changes what this workflow runs. Protect it like this one.
- Do not point `AGENT_RUNNER` at a personal Mac. `swift test` resets `UserDefaults` keys and wipes the icon cache (see *Testing* in `AGENTS.md`), and agent-run commands would run there as you.
- Report a suspected vulnerability privately, not in an issue or PR (see *Security & privacy contract* in `AGENTS.md`).
