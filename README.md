# Windows Update Explainer

A zero-install tool for **Windows 11 stable channel only** (no Insider builds, no Windows 10) that detects the updates installed on a PC and generates a self-contained `report.html` explaining what each KB actually changed, in plain language, with one-click `ms-settings:` deep links to the right Settings pages.

End users configure **nothing**: no API keys, no config files, no accounts. The report-generation path **never calls any API, network, or AI service** — it works fully offline out of the box using the bundled feature database (`app/features.json`). The only optional network action is a silent, best-effort refresh of the feature database from a URL you control, with an automatic silent fallback to the bundled copy on any failure.

A serverless curation pipeline (GitHub Actions, daily) keeps the feature database fresh by reading WinCentral's RSS feed and summarizing new KBs with an LLM you configure server-side. The LLM never runs on end-user machines.

## Repository layout

| Path | Purpose |
|---|---|
| `app/Update-Explainer.ps1` | The end-user app (PowerShell 5.1 compatible). Generates `report.html`. |
| `app/features.json` | Bundled copy of the feature DB (offline fallback, shipped with the app). |
| `db/features.json` | Canonical feature database. |
| `docs/features.json` | Identical copy; published to the public mirror repo by `.github/workflows/publish.yml` and fetched by the app via `$FeatureDbUrl`. |
| `ci/Common.psm1` | Single source of truth for all validation gates (ASCII sanitizing, card schema, ms-settings URI regex, unique ids, 250 KB ceiling). |
| `ci/Curate-Features.ps1` | Local curation pipeline for the maintainer: SCAN / MERGE / VALIDATE. |
| `ci/CI-Curate.ps1` | Server-side curator (pwsh 7) used by GitHub Actions: RSS discovery + LLM summarization + validation + commit. |
| `.github/workflows/curate.yml` | Daily 14:00 UTC schedule + manual dispatch; `contents: write`. |

## Usage for end users

1. Download the whole `app/` folder (or the whole repository) to the Windows 11 PC, e.g. `C:\Tools\Windows-Update-Explainer\app\`.
2. Right-click `Update-Explainer.ps1` and choose **Run with PowerShell** (or run `powershell -ExecutionPolicy Bypass -File .\Update-Explainer.ps1` from a console).
3. The script detects your Windows version/build and installed KBs, writes `report.html` next to itself, and opens it in your browser.

CLI flags:

- `-Force` — regenerate the report even if nothing changed since the last run.
- `-Quiet` — no popups and no browser auto-open; log only (`explainer.log`).
- `-RefreshDb` — re-download the feature DB even if a cached copy exists (only when `$FeatureDbUrl` is set).

Files created next to the script: `report.html`, `explainer.log` (timestamped, append), `state.json` (last-run snapshot used for "new since last run"), and `features.remote.json` (cached remote DB, only if `$FeatureDbUrl` is set).

The report always works offline. If the optional DB refresh fails (offline, URL down, timeout of 8 s), the app silently falls back to the bundled `app/features.json` and says so in the report header. Any hard failure is written to `explainer.log` **and** shown in a visible error popup (unless `-Quiet`).

### Live feature database via `$FeatureDbUrl`

The app ships with `$FeatureDbUrl` pointing at the public mirror repo:

```powershell
$FeatureDbUrl = "https://raw.githubusercontent.com/m-faccin/WIndows-Update-Explainer_DB/main/features.json"
```

That single variable near the top of `app/Update-Explainer.ps1` is the only place to change. Set it to `""` for a fully offline, zero-network experience, or to your own host (e.g. `https://updates.faccin.me/features.json`) if you self-host `docs/features.json`. The fetch has an 8-second timeout and silently falls back to the bundled `app/features.json` on any failure, so the report always works offline.

## GitHub setup (maintainer)

1. **Secrets and variables** (Settings > Secrets and variables > Actions):
   - Secret `LLM_API_KEY` — API key for your OpenAI-compatible endpoint.
   - Variable `LLM_BASE_URL` — e.g. `https://api.openai.com/v1` (any OpenAI-compatible base URL).
   - Variable `LLM_MODEL` — e.g. `gpt-4o-mini`.
   - Secret `MIRROR_PAT` — a fine-grained personal access token with **Contents: read and write** on the public mirror repo only. Never commit it; it lives only in repo secrets.
   - Variable `MIRROR_REPO` — optional; defaults to `m-faccin/WIndows-Update-Explainer_DB`. Set it if your mirror repo has a different name.
2. **Public mirror repo**: create one public repo (here: `m-faccin/WIndows-Update-Explainer_DB`) that holds only `features.json`. The `publish.yml` workflow pushes `docs/features.json` there on every push to `main` that touches a DB file (including commits made by the daily curator), and on manual dispatch. End users fetch it anonymously from:
   `https://raw.githubusercontent.com/m-faccin/WIndows-Update-Explainer_DB/main/features.json`
   Note: GitHub Pages on a **private** repo requires visitors to log in to GitHub, so it cannot serve end users anonymously. The public mirror repo (or your own host, e.g. `https://updates.faccin.me/features.json`) is the supported path. The app does not care where the file comes from.
3. **Workflows**: `.github/workflows/curate.yml` runs daily at 14:00 UTC (`cron: '0 14 * * *'`) and on manual dispatch, on `ubuntu-latest` with the preinstalled `pwsh`, with `permissions: contents: write` so it can commit. It never commits an invalid database: everything is validated through `ci/Common.psm1` before writing, and failed KBs are skipped and retried on the next run. `.github/workflows/publish.yml` mirrors `docs/features.json` to the public repo (see step 2).

## Curation loop (maintainer, local)

All quality gates live in `ci/Common.psm1` and nowhere else. Both curation scripts import it and throw if it is missing next to the script.

```powershell
# 1. SCAN: find KBs/versions missing from db/features.json -> inbox.json with candidate source URLs
.\ci\Curate-Features.ps1

# 2. Paste inbox.json into a chat with an AI, ask for cards.json in the documented schema
#    (same schema as db/features.json: meta / versions / updates with cards + knownIssues)

# 3. MERGE: sanitize (ASCII), validate, replace-or-add by card id, sync all three copies
.\ci\Curate-Features.ps1 -MergePath .\cards.json

# 4. VALIDATE: schema + unique ids + ASCII-only + 250 KB ceiling, loudly
.\ci\Curate-Features.ps1 -ValidateOnly
```

The CI path (`ci/CI-Curate.ps1`) automates exactly the same steps server-side and produces the identical output format.

## Feature database schema

```json
{
  "meta": { "latestAppVersion": "1.1.0", "downloadUrl": "", "changelog": "", "updatedAt": "2026-11-23T14:00:00Z" },
  "versions": {
    "26H2": { "name": "Windows 11 26H2", "notes": "...", "cards": [ "<card>" ] }
  },
  "updates": {
    "KB5127648": { "build": "26300.9711", "date": "2026-10", "cards": [ "<card>" ], "knownIssues": [ "<knownIssue>" ] }
  }
}
```

Card:

```json
{
  "id": "unique-kebab-id",
  "title": "Short title",
  "summary": "Plain language, max 550 bytes, pure ASCII",
  "category": "start|shell|settings|apps|security|input|accessibility|misc",
  "msSettingsUri": "ms-settings:windowsupdate or null",
  "sourceUrl": "https://...",
  "gradualRollout": false
}
```

Known issue: `{ "title": "...", "detail": "...", "status": "open|mitigated|resolved", "sourceUrl": "https://..." }`

Rules enforced by `ci/Common.psm1` (`Test-Database`, `Test-Card`):

- `meta.updatedAt` is a required ISO-8601 UTC stamp (`yyyy-MM-ddTHH:mm:ssZ`). Both curators (`ci/Curate-Features.ps1`, `ci/CI-Curate.ps1`) re-stamp it via `Set-FreshnessStamp` on every database write, so every commit carries a fresh stamp. The report header shows it as "Feature DB last updated".
- All curated text is **pure ASCII** (sanitizers map em/en dash to `-`, smart quotes to `'`/`"`, ellipsis to `...`).
- `msSettingsUri` must be `null` or match `^ms-settings:[a-z0-9\-]+$`.
- Card ids are unique across the whole database; summaries are at most 550 bytes (UTF-8).
- The distributed JSON has a hard ceiling of **250 KB** (256000 bytes) — the build fails above it (~53 KB/year of expected growth).

## Data source priority

1. Microsoft Learn "What's new in Windows 11" + Microsoft Support update history / KB articles (authoritative backbone).
2. WinCentral per-KB articles (plain language; also the RSS feed the CI curator watches).
3. Windows Latest / Neowin / TechRepublic for version comparisons.

The seed database covers the real October 2026 stable-channel releases: Windows 11 26H2 (enablement package, 8 cards), KB5127648 (Oct 13, 2026) and KB5127936 (Oct 28, 2026 preview).

## Scope and guarantees

- Windows 11 **stable channel only**; the report notes when a non-Windows-11 or Insider build is detected.
- Annual updates (e.g. 26H2) are enablement packages: the report shows **"what became available"**, not a strict build diff.
- Uncurated KBs get an auto-generated local stub card linking to the Microsoft KB page, a WinCentral search, and `ms-settings:windowsupdate`.
- Features in gradual rollout are flagged "may not be visible on your device yet".
- If `meta.latestAppVersion` in the DB is newer than the app's `$AppVersion`, the report shows a "new version available" card with `downloadUrl` and `changelog`.
- `Update-Explainer.ps1` and `ci/Curate-Features.ps1` are PowerShell **5.1** compatible; `ci/CI-Curate.ps1` runs on pwsh 7.

## Roadmap / to-do

- [ ] **LLM curation inputs (deferred on purpose)**: add secret `LLM_API_KEY` plus variables `LLM_BASE_URL` / `LLM_MODEL` (Settings > Secrets and variables > Actions) so the daily 14:00 UTC curator can run. Until then that run fails fast with "LLM_API_KEY is not set" and commits nothing - harmless. The key is only used inside GitHub Actions, never on end-user PCs.
- [ ] **Freshness stamp**: add `meta.updatedAt` to the DB, stamped by both curators (`Curate-Features.ps1`, `CI-Curate.ps1`) before every commit; the report header then shows "feature DB updated ...".
- [ ] **Background DB refresh**: render `report.html` first from the bundled/cached DB, then fetch `$FeatureDbUrl` afterwards in a `Start-Job` (8 s timeout, atomic rename of `features.remote.json`, re-render only if the DB changed). Report generation stays fully offline.
- [ ] **Scheduled task on end-user PCs (optional)**: on first run, register a daily scheduled task that runs the script with `-Quiet` (guarded by a flag in `state.json` so it registers once).
- [x] Public mirror distribution of `features.json` (done: public repo `WIndows-Update-Explainer_DB` + `.github/workflows/publish.yml`; default `$FeatureDbUrl` points at its raw URL).
