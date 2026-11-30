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

## Scope

- The PowerShell/VBS/BAT app in `app/`, the build in `packaging/`, and the CI in `ci/`
- The signed `Windows-Update-Explainer.exe` published in Releases (signed via Azure Trusted Signing)
- The public feature database mirror `m-faccin/WIndows-Update-Explainer_DB` (data only)

Out of scope: vulnerabilities in Microsoft Windows itself or in Microsoft's KB/release-health pages (please report those to MSRC).

## Handling of secrets

- API keys and tokens (e.g. `LLM_API_KEY`, `MIRROR_PAT`, Azure Trusted Signing credentials) live only in GitHub Actions secrets, never in code, issues, or logs. If you find one exposed anywhere, report it privately as above — do not post the value.
- The daily curator runs with a least-privilege, repo-scoped token; fork pull requests never receive secrets and their workflows require maintainer approval before running.

## Supported versions

Only the latest release on the [Releases](https://github.com/m-faccin/Windows-Update-Explainer/releases) page receives security fixes.
