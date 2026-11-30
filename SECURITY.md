# Security Policy

## Reporting a vulnerability

Please **do not** open a public issue for security vulnerabilities.

Use GitHub's private vulnerability reporting: go to the repository's **Security** tab → **Advisories** → **Report a vulnerability**. This keeps the details visible only to the maintainers until a fix is released.

When reporting, please include:

- A description of the issue and why you believe it is exploitable
- Reproduction steps or a proof of concept
- Affected versions (the app version is shown in the report header / `app/Update-Explainer.ps1` `$AppVersion`)
- Any suggested mitigation

You can expect an acknowledgement within a few days. We will coordinate a fix and a release, and credit you in the release notes if you wish.

## Threat model (what is trusted)

The app runs on the end user's PC with the user's own privileges and trusts the following:

- **The remote feature DB repository** (`$FeatureDbUrl`, by default the public mirror repo `m-faccin/Windows-Update-Explainer_DB` served by raw.githubusercontent.com over HTTPS): its JSON is treated as **untrusted input** on the client — size-capped, ASCII-checked, schema-checked, HTML-escaped on render, links allowlisted — but it has **no signature or integrity check beyond TLS** to GitHub. Anyone who can push to the mirror repo (or who compromises that repo, GitHub raw serving, or the `$FeatureDbUrl` DNS/host) can change what the report says, within the sanitization limits above. The DB cannot execute code on the PC; the worst it can do is influence report text/links (the update banner's download link is additionally pinned to this project's own GitHub repository).
- **The `MIRROR_PAT` secret** (GitHub Actions secret, fine-grained PAT with Contents: read+write on the mirror repo only): a leak lets an attacker publish arbitrary `features.json` content to end users through the same trust path above. Rotate it immediately if exposed.
- **The app's own files on the PC** (`state.json`, `config.json`, the EXE/PS1 itself): any local malware running as the same user can already change these; the app is not a security boundary against a compromised local account.

Not trusted: the LLM curation output (validated through `ci/Common.psm1` before entering the DB), the report page's browser context (CSP-pinned script, report-id-bound ack/config requests), and any web page other than the report the app itself generated (loopback endpoint Host/Origin checks).

## Scope

- The PowerShell/VBS/BAT app in `app/`, the build in `packaging/`, and the CI in `ci/`
- The `Windows-Update-Explainer.exe` published in Releases — **unsigned by default**: the release workflow signs it via Azure Trusted Signing only when the six signing secrets are configured, so unless the release notes state otherwise you should assume an unsigned EXE (see the README's "Antivirus false positives" section)
- The public feature database mirror `m-faccin/Windows-Update-Explainer_DB` (data only)

Out of scope: vulnerabilities in Microsoft Windows itself or in Microsoft's KB/release-health pages (please report those to MSRC).

## Handling of secrets

- API keys and tokens (e.g. `LLM_API_KEY`, `MIRROR_PAT`, Azure Trusted Signing credentials) live only in GitHub Actions secrets, never in code, issues, or logs. If you find one exposed anywhere, report it privately as above — do not post the value.
- The daily curator runs with a least-privilege, repo-scoped token; fork pull requests never receive secrets and their workflows require maintainer approval before running.

## Supported versions

Only the latest release on the [Releases](https://github.com/m-faccin/Windows-Update-Explainer/releases) page receives security fixes.
