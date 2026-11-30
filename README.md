# Windows Update Explainer

A zero-install tool for **Windows 11 stable channel only** (no Insider builds, no Windows 10) that detects the updates installed on a PC and generates a self-contained `report.html` explaining what each KB actually changed, in plain language, with one-click `ms-settings:` deep links to the right Settings pages. It ships as a **single self-contained EXE** (layout + bundled database embedded; PowerShell, preinstalled on Windows, is the only runtime). At every logon it silently checks whether a newer feature database is published, downloads it if so, and opens the report **only for updates you have not acknowledged yet** - skipped updates are all shown on one page, grouped by month (e.g. *October 2026: KB5127648, KB5127936 NEW*). Acknowledgment is **automatic by default: the page marks itself as read 30 seconds after it was opened** (close it earlier and it is shown again next time), or **manual**: the page only ever asks for confirmation before it is closed. The mode can be changed at any time. Every **manual** acknowledgment is confirmed with a small dialog **from the app itself**, so a click always gets a visible response even when the browser blocked the report page's script or its protocol prompt; automatic self-acks stay silent and are confirmed on the page instead.

End users configure **nothing**: no API keys, no config files, no accounts. The report-generation path **never calls any API, network, or AI service** — it works fully offline out of the box using the bundled feature database (`app/features.json`). The only optional network action is a silent, best-effort refresh of the feature database from a URL you control, with an automatic silent fallback to the bundled copy on any failure.

A serverless curation pipeline (GitHub Actions, daily) keeps the feature database fresh by scanning Microsoft's release-health page (dated KB rows) and WinCentral's RSS feed for new KBs, and summarizing them with an LLM you configure server-side. The LLM never runs on end-user machines.

## Repository layout

| Path | Purpose |
|---|---|
| `app/Update-Explainer.ps1` | The end-user app (PowerShell 5.1 compatible). Generates `report.html`. |
| `app/Update-Explainer.bat` | Launcher for the folder distribution (visible console). The silent `-Boot` run is the registered logon task; there is intentionally no `.vbs` launcher (a VBScript spawning hidden PowerShell is a classic dropper signature, and the logon task already covers the silent case). |
| `app/features.json` | Bundled copy of the feature DB (offline fallback, shipped with the app). |
| `db/features.json` | Canonical feature database. |
| `docs/features.json` | Identical copy; published to the public mirror repo by `.github/workflows/publish.yml` and fetched by the app via `$FeatureDbUrl`. |
| `packaging/Build-Exe.ps1` | Maintainer-side build: embeds `app/features.json` into the script and compiles the single-file `Windows-Update-Explainer.exe` via PS2EXE. |
| `ci/Common.psm1` | Single source of truth for all validation gates (ASCII sanitizing, card schema, ms-settings URI regex, unique ids, 250 KB ceiling). |
| `ci/Curate-Features.ps1` | Local curation pipeline for the maintainer: SCAN / MERGE / VALIDATE. |
| `ci/CI-Curate.ps1` | Server-side curator (pwsh 7) used by GitHub Actions: Microsoft release-health + RSS discovery, LLM summarization, validation, commit. |
| `ci/Test-App.ps1` | App test suite (pwsh 7): syntax, DB validation, rendering, XSS/URI hardening, ack payloads, config. |
| `.github/workflows/curate.yml` | Daily 19:00 UTC schedule (~1 h after Patch Tuesday) + manual dispatch; `contents: write`. |
| `.github/workflows/test.yml` | Runs `ci/Test-App.ps1` and a Windows PowerShell 5.1 parse gate on pushes/PRs that touch the app, DB or CI. |

## Usage for end users

**Single-file EXE (recommended):** download the latest build straight from GitHub — [Windows-Update-Explainer.exe](https://github.com/m-faccin/Windows-Update-Explainer/releases/latest/download/Windows-Update-Explainer.exe) (stable URL: `releases/latest/download/...`, always points at the newest build). The EXE contains the whole layout and the bundled feature DB; the only runtime requirement is PowerShell, which is preinstalled on Windows. Run it once — it registers a logon task automatically (or force it any time with `-RegisterStartup`). To build it yourself instead, run `packaging\Build-Exe.ps1` on any Windows machine (needs the PS2EXE module once: run with `-InstallPS2EXE`); CI does the same automatically (see below).

**Folder distribution:** download the whole `app/` folder to the Windows 11 PC, e.g. `C:\Tools\Windows-Update-Explainer\app\`, then run `Update-Explainer.bat` (visible) or right-click `Update-Explainer.ps1` > **Run with PowerShell**. The first run registers the logon task (silent `-Boot` run) and removes any legacy `wue-ack://` protocol handler left by an earlier version.

**If Windows Defender or your antivirus blocks the download** with "file contains a virus or potentially unwanted software", that is a **false positive** on the EXE's build style (tiny script-runner EXE) — see [Antivirus false positives](#antivirus-false-positives) below for what it means and the two-minute fix.


The app detects your Windows version/build and installed KBs, writes `report.html`, and opens it in your browser **when there are updates you have not acknowledged yet** — or **when the feature DB announces a newer version of the app itself** (no silent updates: the report opens and shows a "New version available" card with the changelog and a one-click download link; nothing is downloaded or installed for you). All generated files go to the app's data folder — `%LOCALAPPDATA%\Windows-Update-Explainer\` — so the EXE stays wherever you put it with **no files created next to it**. (If that folder is unavailable, the app falls back to the folder the EXE/PS1 lives in, then to `%TEMP%`.) Generated files left next to an older version's EXE are moved into the data folder automatically on the first run.

**Permanent install:** if you launch the app from a folder that is not meant to keep it — Downloads or `%TEMP%` — it copies **itself** to `%LOCALAPPDATA%\Windows-Update-Explainer\` on the first run and everything (logon task, the Settings entry below) points there from then on. You can safely delete the downloaded copy; your acknowledgment history is kept either way. (If you install into a folder of your own like `C:\Tools\`, the app stays and runs there.) The app is also listed under **Settings > Apps > Installed apps** (with its version and a working **Uninstall** button), so it can be found and removed like any other app.

CLI flags:

- `-Force` — regenerate the report even if everything is already acknowledged.
- `-Quiet` — no popups and no browser auto-open; log only (`explainer.log`).
- `-RefreshDb` — re-download the feature DB even if the cached copy is current (only when `$FeatureDbUrl` is set).
- `-Boot` — startup mode used by the logon task: silent on errors, opens the report only when unacknowledged updates exist.
- `-RegisterStartup` — (re)register the logon task now (also removes any legacy `wue-ack://` protocol handler).
- `-AckMode auto|manual` / `-AckSeconds 3-3600` — change the acknowledgment behavior (see below) and exit.
- `-Ack <payload>` — internal handler kept for older installs whose report pages still used `wue-ack://` links; current report pages talk to the app's loopback endpoint instead. Not meant to be typed by hand.
- `-Uninstall` — remove the app's footprint completely: the logon task, any legacy `wue-ack://` protocol handler (from earlier versions), the Settings "Installed apps" entry, the install record, all generated files (`report.html`, `explainer.log`, `state.json`, `config.json`, `features.remote.json`) and the app files themselves — including the permanent copy in `%LOCALAPPDATA%` if you launched the uninstall from a downloaded one (single EXE removal is scheduled right after the process exits). This is exactly what the **Uninstall** button in Settings > Apps runs.

**Upgrades:** run a newer version's EXE (or folder) anywhere on the PC and the app takes over: the history (`state.json`), the ack settings (`config.json`), the cached feature DB and the log are migrated to the new location, the logon task is re-pointed to the new version, and the previous version's files are deleted. Acknowledgment history is never lost on upgrade. Replacing the EXE in place keeps everything in place automatically. A maintain-side DB field (`meta.latestAppVersion` in `db/features.json`) carries the latest-published app version; the daily curation keeps it in sync with the releases, so every installed copy sees the banner and its download link as soon as the DB refreshes (never before the release exists — set `latestAppVersion` only when the corresponding build is published).

Files created in the work folder: `report.html`, `explainer.log` (timestamped, capped at 512 KB), `state.json` (acknowledged KBs, current report id, DB stamp — pruned to installed KBs on every run), `config.json` (ack mode), and `features.remote.json` (cached remote DB, only if `$FeatureDbUrl` is set). The work folder is `%LOCALAPPDATA%\Windows-Update-Explainer\` — never the folder the EXE was run from.

The report always works offline. If the optional DB refresh fails (offline, URL down, timeout of 8 s), the app silently falls back to the bundled `app/features.json` and says so in the report header. Any hard failure is written to `explainer.log` **and** shown in a visible error popup (unless `-Quiet`).

### Live feature database via `$FeatureDbUrl`

The app ships with `$FeatureDbUrl` pointing at the public mirror repo:

```powershell
$FeatureDbUrl = "https://raw.githubusercontent.com/m-faccin/Windows-Update-Explainer_DB/main/features.json"
```

That single variable near the top of `app/Update-Explainer.ps1` is the only place to change. Set it to `""` for a fully offline, zero-network experience, or to your own host (e.g. `https://updates.faccin.me/features.json`) if you self-host `docs/features.json`. The fetch has an 8-second timeout and silently falls back to the bundled `app/features.json` on any failure, so the report always works offline.

### Antivirus false positives

Windows Defender (and some other antivirus tools) may flag the downloaded `Windows-Update-Explainer.exe` with **"Operation did not complete successfully because the file contains a virus or potentially unwanted software"** or a SmartScreen warning. **This is a false positive**, not a detection of anything the app does:

- The EXE is built with [PS2EXE](packaging/Build-Exe.ps1): a small PowerShell-runner wrapper with an embedded script and **no console window**. That exact shape is heavily used by malware droppers, so heuristic scanners flag it - and because every release produces a new file hash, each rebuild can get flagged again.
- The build is **not code-signed**: the release workflow supports Azure Trusted Signing but only runs that step when the signing secrets are configured, so the EXE ships unsigned and has no reputation to vouch for it.
- The app itself is fully inspectable: the entire program is the plain-text `app/Update-Explainer.ps1` in this repository (the EXE just embeds that file). It phones home to nothing except the feature-DB URL printed at the top of the script, and the report generation path is 100% offline.

**To run it anyway (two minutes):**

1. **Windows Security → Virus & threat protection → Protection history** → find the detection for `Windows-Update-Explainer.exe` → **Allow** / **Restore** if offered, then retry.
2. If Defender removed it from the download: re-download, and **before running it**, allow the app\'s permanent location instead of the download: `Add-MpPreference -ExclusionPath "$env:LOCALAPPDATA\Windows-Update-Explainer"`. The app installs itself there when run from an unreliable folder, so the exclusion covers the copy that actually runs.
3. If Windows still refuses, disable PUA blocking for this download only (**App & browser control → Reputation-based protection settings → Potentially unwanted app blocking → Off**), run the app, then set it back On.

**Bitdefender (`Gen:Heur.Krypt.x`, e.g. `Gen:Heur.Krypt.11`):** Bitdefender's Krypt heuristics fire on the same PS2EXE shape - the EXE carries large encoded blobs (the embedded script plus the base64 feature DB), which looks like packed/encrypted content to a heuristic scanner. To run it anyway:

1. **Restore from quarantine:** Bitdefender → **Protection** → **Antivirus** → **Quarantine** → select `Windows-Update-Explainer.exe` → **Restore**, and leave **Create exception for the restored files** ON so it is not re-detected.
2. Or add the exception manually: **Protection** → **Antivirus** → **Settings** → **Manage Exceptions** → **Add Exception** → pick the EXE file, or better the whole folder `%LOCALAPPDATA%\Windows-Update-Explainer` (the app copies itself there on first run, so the exclusion covers the copy the logon task actually executes), with the **Antivirus** module ticked.
3. If the browser blocked the download itself, add the GitHub releases page under **Online Threat Prevention** exceptions too, or download it with a browser that has no Bitdefender extension.

Then **report the false positive to Bitdefender Labs** so the hash gets cleared for everyone: from the Quarantine entry use **Send to Bitdefender for analysis** and note it as a false positive, or fill the online form ([Incorrect Detection: report a false positive](https://www.bitdefender.com/consumer/support/answer/29358/)) and attach the EXE. Until the build is code-signed (below), each release is a new hash and can be flagged once more - submitting every build is what breaks the "keeps flagging" loop.

**The source files themselves (`.ps1` / `.bat`) get flagged too:** cloning or unzipping this repo trips most scanners, because the folder distribution contains the same patterns malware uses:

- `app/Update-Explainer.bat` - `powershell.exe ... -ExecutionPolicy Bypass -File ...`,
- `app/Update-Explainer.ps1` - registers a hidden logon scheduled task (`Register-StartupTask`, `Register-ScheduledTask ... -Hidden`), an Apps-installed entry whose `UninstallString` is another hidden-bypass PowerShell command (`Register-UninstallEntry`), copies itself to `%LOCALAPPDATA%` and schedules its own deletion through a hidden `cmd` (`Remove-AppFiles`), and downloads the feature DB over HTTPS (`Get-RemoteDbStamp` / `Get-FeatureDb`, the only two network calls in the app). The report page's *mark as read* button no longer uses a `wue-ack://` URL protocol handler (which used to spawn `powershell.exe` from the browser and trip antivirus heuristics); it talks to a short-lived loopback-only HTTP endpoint inside the already-running app process (`New-AckListener` / `Invoke-AckListener`, bound to `127.0.0.1` only).

None of that executes anything untrusted: the only network egress in `app/` is the single `$FeatureDbUrl` at the top of the script, and the downloaded JSON is only ever parsed with `ConvertFrom-Json` - there is no `Invoke-Expression`, `-EncodedCommand`, `DownloadString` or `WebClient` anywhere in `app/` (verify with `Select-String -Path app\\Update-Explainer.ps1 -Pattern 'Invoke-Expression|iex|-enc|DownloadString'`, which finds nothing). The base64 blob the EXE build embeds is likewise decoded and parsed as JSON only.

**Fix on your PC:** exclude the folder you cloned/downloaded (e.g. `C:\Tools\Windows-Update-Explainer`) - Bitdefender: **Protection → Antivirus → Settings → Manage Exceptions → Add Exception → folder path**, Antivirus module ticked - then restore the quarantined files or re-clone. Source scripts cannot be code-signed in practice (only the EXE can, see below), so an exclusion plus a false-positive submission to your AV vendor is the practical route for the folder distribution.

On a **work PC with managed Defender** you cannot change these settings yourself - ask IT to allow the file, or use the folder distribution with an AV exclusion for its folder (see above).

**For long-term relief**, the maintainer options are: configure the signing secrets (Azure Trusted Signing, already wired in `release.yml`), submit the false positive to Microsoft ([File submission portal](https://www.microsoft.com/wdsi/filesubmission/)) and to Bitdefender ([false-positive form](https://www.bitdefender.com/consumer/support/answer/29358/)) so the hash gets cleared, or both - signed builds with reputation are rarely flagged. **Every release must also be scanned and the result recorded**: see [docs/release-av-scan.md](docs/release-av-scan.md) for the required manual VirusTotal step, the recorded results table, and the proposed (but deliberately unapplied) detection-reduction changes - nothing gets claimed to reduce detections without a measured before/after scan.

## Startup behavior and acknowledging updates

On first run the app registers (per user, no admin rights needed) a logon scheduled task (`Windows Update Explainer`, runs with `-Boot`, hidden). At every logon the app then:

1. Sends a cheap `HEAD` request to `$FeatureDbUrl` and compares the `ETag`/`Last-Modified` stamp with the one stored in `state.json`. Only if it changed does it download the new DB (8 s timeout, atomic replace of `features.remote.json`); otherwise it uses the cached copy. Offline or URL down → silent fallback to the bundled/embedded DB. The report header shows which source was used and the DB's `meta.updatedAt`.
2. Detects the installed KBs by reading the **Windows Update history** (COM: `Microsoft.Update.Session`/`QueryHistory`, which also sees Store-serviced and cumulative updates that `Get-HotFix` misses) and the **`Get-HotFix`** list, deduplicating the union (history install dates win, Get-HotFix dates fill gaps). Only entries that actually succeeded (ResultCode 2/3) are counted. **Windows Defender definition/platform updates and .NET runtime updates are deliberately skipped** (a title-based exclusion, `Test-ExcludedUpdateTitle` / `Get-ExcludedKbIds`): they recur constantly - Defender signatures often daily - are not covered by the curated feature DB, and would bury the updates actually worth reviewing; a Defender/.NET KB id is dropped from the merged list too, so it cannot re-enter via `Get-HotFix`. The merged list is compared with `state.json.acknowledgedKbs`. The report is generated and opened **only if there are unacknowledged updates** (or on first run / `-Force`) — an already-acknowledged page is never shown again at startup. The report header states whether the PC is up to date with the latest update known to the DB ("Latest known update: KB…, build …").
3. Installed updates are listed on the single page **grouped by month** (newest first, from each update's `date`, falling back to the install date), with a table of contents, KB chips and a `NEW` badge on unacknowledged ones — e.g. *October 2026 (2 updates): KB5127648, KB5127936 NEW*, *September 2026 …*.

### Ack modes (user-configurable, default: automatic after 30 s)

The report page has a bottom bar with an **"I've read this - mark as read"** button and a configurable acknowledgment rule:

- **`auto` (default, 30 s):** the page marks itself as read `ackSeconds` after it was opened (the button works too). Closing the page before the timer elapses leaves the update unacknowledged and it will be shown again at the next startup — the amount of time you actually spent on the page is what counts.
- **`manual`:** nothing is acknowledged on a timer. When you close the page without having clicked the button, the browser asks for confirmation ("Leave site?") so you cannot lose track of what is still pending; choosing to leave means *not* acknowledged and the report returns at the next startup. (Browsers only show this confirmation after you have interacted with the page.)

Either path sends a request to a tiny HTTP endpoint the app itself listens on at `http://127.0.0.1:<port>/ack/<reportId>?kbs=…` for as long as the report page is open. Nothing is launched from the browser — no `wue-ack://` protocol handler, no `powershell.exe` spawn (which is what antivirus products used to flag) — the running app validates the payload and writes `state.json.acknowledgedKbs`, so the page is never shown again for those KBs. Every request must carry `Host: 127.0.0.1:<port>` and either no `Origin` header or the literal `Origin: null` (what a `file://` page sends); anything else — including any ordinary web page's `Origin` — is answered with 403 and a WARN log line. Only the methods each path needs are accepted (GET for `/ack`, `/config` and `/ping`; GET or POST for `/bye`), request heads are capped at 8 KB with a 5 s read timeout, and responses carry `Access-Control-Allow-Origin: null` — the narrow value a `file://` page needs — not the wildcard `*`. The listener is bound to `127.0.0.1` only and closes as soon as the report is acknowledged or its page is closed (the page sends a `/bye` note on `pagehide`, which also fires on a page reload — so a *reloaded* report page can no longer reach the app and shows its "run the app again for a fresh report" notice; reload is not a supported way to keep acknowledging). As a safety net the listener always stops by itself after **2 hours** (7200 s) at the latest: in `auto` mode the page self-acks within at most 3600 s (the maximum `ackSeconds`), so the listener only needs that plus reading time; in `manual` mode a report left open longer than 2 h is no longer being read, and the next run regenerates it anyway — the short lifetime keeps the open port window small in both modes.

### Browser compatibility of the acknowledge endpoint (what is verified and what is not)

The report is a `file://` page that fetches `http://127.0.0.1:<port>`. **What we rely on by specification, verified in `ci/Test-App.ps1` at the HTTP level:** the browser serializes a `file://` page's origin to the string `null` and sends `Origin: null` on the request, so the listener accepts exactly that and answers `Access-Control-Allow-Origin: null`, which is the value the CORS check matches for a `null` origin. **What we could NOT verify (no Windows machine or installed Chrome/Edge/Firefox was available when this was written):** the actual end-to-end behavior of `fetch`/`sendBeacon` from a `file://` page to `127.0.0.1` in current Chrome, Edge and Firefox, including any *local network access* permission prompts (Chrome is rolling out Local Network Access restrictions; whether a `file://` initiator is affected has not been measured here). **Graceful degradation either way:** every request the page makes goes through one guarded `fetch` wrapper whose failure path shows the status line "Could not reach the app (it is no longer running). Run the app again for a fresh report; in automatic mode it marks itself as read on its own." — so if a browser blocks the endpoint (LNA prompt declined, CORS change, hardened settings), nothing is acknowledged and the next app run shows the report again; the updates stay pending and the page always tells the user how to proceed (run the app again, or flip the mode in `config.json`/CLI). Verifying the three browsers on a real Windows 11 machine and recording the result here is an open maintainer task.

The mode is stored in `config.json` (`{ "ackMode": "auto", "ackSeconds": 10 }`) and can be changed at any point, three ways:

- from the report page itself: the bar contains a *Future reports: automatic/manual after N s* selector, saved via the same loopback endpoint (`/config/<report-id>?mode=…&secs=…`);
- from the CLI: `Update-Explainer.exe -AckMode manual` or `-AckSeconds 30`;
- by editing `config.json` directly (invalid values fall back to the defaults).

`auto` = mark as read automatically after `ackSeconds`; `manual` = only the button, with a close-time confirmation. Ack and config payloads are strictly validated (`/ack/<id>?kbs=KB…` / `/config/<id>?mode=auto|manual&secs=3-3600`, the same grammar the older `wue-ack://` links used; `<id>` is 32 hex chars — a 128-bit value drawn from the OS cryptographic random generator, so it cannot be guessed even though the app's source is public; the 12-hex ids issued by earlier versions are still accepted, so acknowledgments keep working across an upgrade), and **ack payloads are additionally bound to the report id of one of the last few reports issued on that PC** (the last 5 are remembered in `state.json.recentReportIds`) — a request from any other web page does not know the current random report id, so it cannot acknowledge anything; it is written to the log and rejected. Remembering several ids keeps acknowledgment working even if the app runs again while a report is still open (double launch, logon task firing, `-Force` rebuild). The in-page `config` link is bound to the same recent-report-id check as acks, so a foreign page cannot change your acknowledgment settings either. To keep the local footprint small for future DB updates, `state.json` is pruned to currently installed KBs on every run (ack list capped at 200) and `explainer.log` is capped at 512 KB; `state.json` and `config.json` are always written atomically (temp file + rename), so a boot run and an ack received at the same time cannot corrupt them.

## Security and accessibility of the report

The report is a single self-contained HTML file that never loads remote resources and works offline:

The app is silent by design: everything goes to `explainer.log` — the dialogs an end user ever sees are the one-time "installed" confirmation on the first run, a **confirmation dialog before an automatic upgrade** replaces a previous version (never at logon, never with `-Quiet`, and "No" is honored - the old install is kept and it is logged), and an error popup if something fails outright. After an upgrade the result is summarized in one dialog.

**Acknowledgment feedback:** when you click the mark-as-read button, the page bottom bar turns green, says "Marked as read - thank you." and the button becomes "✓ Marked as read" - the confirmation comes straight from the app's HTTP response, so no separate dialog is needed (and no external process is launched). If the app is no longer running (an old report page reopened long after the app exited), the page says so and asks you to run the app again for a fresh report. Automatic (30 s) self-acks stay silent; the page tags its request `src=auto`. The details are in `explainer.log` (`Acknowledged via report page ... source click/auto`). If an acknowledgment genuinely **cannot be saved** (disk error, locked `state.json`), the page shows an error; if you clicked a **stale page** superseded by a newer report, the page explains that nothing was marked and how to regenerate the report.

- **OWASP:** every database string is HTML-encoded before rendering; links are allowlisted to `https://` and `ms-settings:` only (`javascript:`/`data:` are dropped; the update banner's download link is additionally pinned to the project's own repository, `https://github.com/m-faccin/Windows-Update-Explainer/` — a `downloadUrl` from the remote DB pointing anywhere else is not rendered); a strict CSP meta tag (`default-src 'none'; script-src 'sha256-…'; style-src 'unsafe-inline'; connect-src http://127.0.0.1:<port>; base-uri 'none'; form-action 'none'`) pins the **exact hash of the single static ack script** — no arbitrary inline script can run even if an escaping bug were ever introduced (page values reach the script via `data-*` attributes, generated styles stay inline-only); external links carry `rel="noopener noreferrer"`; the remote DB is treated as untrusted input (size-capped at 300 KB, ASCII-checked, meta/KB-key schema-checked on download, escaped on render, max 2 HTTP redirects, 8 s timeout); the DB cache is written atomically; the loopback ack endpoint reads and validates the request head (Host must be `127.0.0.1:<port>`, Origin must be absent or the literal `null` of a `file://` page, 8 KB head cap; anything else gets 403 and a WARN log), allows only the method each path needs, and writes only validated KB ids into local state and only when the payload's report id matches one of the recent reports, and the in-page ack-mode control (`/config/<report-id>?...`) is bound to the same report-id check, so a foreign page cannot change your acknowledgment settings; log writes strip control characters so log lines cannot be forged. Removal is first-class: `-Uninstall` deletes the task, the protocol handler, every generated file and the app files themselves, leaving nothing behind; upgrading to a new version keeps the whole history, asks for confirmation before replacing the previous one (visible runs only — quiet and logon runs skip the replacement and log it), and only ever deletes a previously recorded install that passes strict validation (exact app file name, not in a drive root or a system folder): a corrupted or tampered install record can never make the app delete anything else. One privacy note: the report itself loads nothing remote, but the *stub card* shown for uncurated KBs includes outbound links (Microsoft's KB page, a WinCentral search) — clicking those sends the KB id to that site.
- **WCAG 2.1 AA:** `lang="en"`, one `h1` and a logical heading order (h2 section → h3 month → h4 KB → h5 card), semantic landmarks (`header`/`main`/`nav`/`section` with `aria-labelledby`/`footer`), a skip-to-content link, keyboard-focusable links/buttons with `:focus-visible` outlines, visible text on all badges (never color-only), contrast-checked colors (>= 4.5:1), `aria-live` status for the ack bar, and `prefers-reduced-motion` support.

## GitHub setup (maintainer)

1. **Secrets and variables** (repo **Settings** tab > left sidebar **Secrets and variables** > **Actions**; you need admin rights on the repo):
   - Secret `LLM_API_KEY` — API key for your OpenAI-compatible LLM endpoint. Step by step:
     1. **Get a key** from your provider's dashboard and copy it once (most dashboards show it only once). Examples: OpenAI — [platform.openai.com/api-keys](https://platform.openai.com/api-keys); Mistral — [console.mistral.ai/api-keys](https://console.mistral.ai/api-keys) (La Plateforme; no "connector" is needed - the workflow calls the OpenAI-compatible REST API directly with this key). Any OpenAI-compatible provider works. When the dashboard offers it, give the key a **finite expiration** (e.g. 1 year, not "Never") so a leaked key dies on its own; also set a low monthly spend cap in the provider's billing page. If the key expires, the curate run fails with a 401 and a hint in the log - rotate by creating a new key and updating the `LLM_API_KEY` secret.
     2. In this repo, click the **Settings** tab, then in the left sidebar **Secrets and variables** > **Actions**.
     3. On the **Secrets** tab, click **New repository secret**. Name: `LLM_API_KEY` (exactly, case-sensitive; a secret named `MISTRAL_API_KEY` is accepted as a fallback). Value: paste the key. Click **Add secret**. The value is write-only — GitHub never shows it again, only the name appears in the list.
     4. **Never paste the key into a chat, issue, PR, commit, or any file in this repo.** The workflow injects it only as an environment variable into the curate run; it is never printed to logs and never reaches end-user PCs. If it leaks anywhere, rotate (delete + regenerate) it immediately in the provider dashboard.
     5. **Optional variables** (same page, **Variables** tab > **New repository variable**) — only needed to override the defaults: `LLM_BASE_URL` (default `https://api.mistral.ai/v1`; any OpenAI-compatible base URL works, e.g. `https://api.openai.com/v1` with an OpenAI key) and `LLM_MODEL` (default `mistral-small-latest`; e.g. `gpt-4o-mini` for OpenAI).
     6. **Verify**: open the **Actions** tab > **Curate feature database** > **Run workflow** > **Run workflow**. Reading the log (a green run only means the pipeline executed, not that the LLM was called — the LLM is only called when there is a new KB; the first lines print `LLM endpoint: ... | model: ...` so you can confirm Mistral small is in use):
        - To curate a specific KB that never appears in the WinCentral RSS (e.g. hotpatch-only standalone updates such as KB5135385), set the `kbs` input (e.g. `KB5135385`) before pressing **Run workflow**; the pipeline then curates it from its Microsoft KB page (`support.microsoft.com/help/<KB>`).
        - `Curated KB...: N card(s) merged` + `Committed and pushed updated feature database` = success; a `chore(curate): add feature cards for ...` commit appears on `main` and `publish.yml` mirrors it to the public DB repo automatically.
        - `Nothing new to curate; exiting without changes` = neither Microsoft release health nor the WinCentral RSS had a KB the DB lacks.
        - `No KB could be curated successfully; database left untouched` = every LLM call failed (e.g. `429`/`insufficient_quota` when the account has no credits, or `401` for a wrong/expired key - the log now appends a hint). The run stays green, commits nothing, and retries on the next run (daily, or immediately on a manual re-run).
        - Before the secret exists you instead get `Environment variable LLM_API_KEY is not set` and the run commits nothing (harmless). After this, the daily 19:00 UTC schedule works on its own.
     - Command-line alternative (on your own machine, with `gh` logged in as a repo admin): `gh secret set LLM_API_KEY --repo m-faccin/Windows-Update-Explainer` — it prompts for the value without echoing it (do **not** use `--body`, that would put the key in your shell history). Optional variable overrides: `gh variable set LLM_BASE_URL --repo m-faccin/Windows-Update-Explainer --body "https://api.mistral.ai/v1"` and `gh variable set LLM_MODEL --repo m-faccin/Windows-Update-Explainer --body "mistral-small-latest"` (these are the built-in defaults).
   - Secret `MIRROR_PAT` — a fine-grained personal access token with **Contents: read and write** on the public mirror repo only. Add it the same way (**New repository secret**, name `MIRROR_PAT`). Never commit it; it lives only in repo secrets. Without it, `publish.yml` skips the mirror push with a notice.
   - Variable `MIRROR_REPO` — optional; defaults to `m-faccin/Windows-Update-Explainer_DB`. Set it if your mirror repo has a different name.
2. **EXE releases**: `.github/workflows/release.yml` runs on every push to `main` that changes `app/Update-Explainer.ps1`, `packaging/` or `ci/Common.psm1` (and on manual dispatch) on a `windows-latest` runner: it installs PS2EXE, builds `dist\Windows-Update-Explainer.exe`, uploads it to the moving `latest` release (so `releases/latest/download/Windows-Update-Explainer.exe` always serves the newest build), and commits `meta.latestAppVersion` + `meta.downloadUrl` into `db/docs/app/features.json` so end users get the in-report "new version available" card pointing at that download URL (the commit then triggers `publish.yml`, which mirrors the DB). It also stamps `meta.changelog` with the subject line of the last commit that changed the app script, so the in-report "new version available" card says what changed. **Code signing (Azure Trusted Signing)** is one guarded step in this workflow: after the build and before the release upload, the EXE is signed via `azure/trusted-signing-action` (SHA-pinned) with an RFC 3161 timestamp (so the signature stays valid after the short-lived signing certificate expires), but only when all six repo secrets are set — `AZURE_TENANT_ID`, `AZURE_CLIENT_ID`, `AZURE_CLIENT_SECRET` (a service principal holding the **Trusted Signing Certificate Profile Signer** role), `TRUSTED_SIGNING_ENDPOINT` (e.g. `https://westeurope.codesigning.azure.net/`), `TRUSTED_SIGNING_ACCOUNT_NAME` and `TRUSTED_SIGNING_CERT_PROFILE`. While any of them is missing, the step is skipped with a warning and the EXE ships unsigned; once all are set, signing is mandatory and a signing failure fails the release instead of publishing an unsigned EXE.
3. **Public mirror repo**: create one public repo (here: `m-faccin/Windows-Update-Explainer_DB`) that holds only `features.json`. The `publish.yml` workflow pushes `docs/features.json` there on every push to `main` that touches a DB file, on manual dispatch, and via `workflow_run` whenever the release or curate workflows complete (their commits use `GITHUB_TOKEN`, and GitHub never starts a workflow run from a `GITHUB_TOKEN`-pushed event, so they cannot self-trigger the publish). End users fetch it anonymously from:
   `https://raw.githubusercontent.com/m-faccin/Windows-Update-Explainer_DB/main/features.json`
   Note: GitHub Pages on a **private** repo requires visitors to log in to GitHub, so it cannot serve end users anonymously. The public mirror repo (or your own host, e.g. `https://updates.faccin.me/features.json`) is the supported path. The app does not care where the file comes from.
4. **Workflows**: `.github/workflows/curate.yml` runs daily at 19:00 UTC (`cron: '0 19 * * *'` — 7 PM UTC = ~8 PM CET in winter, about 1 h after Microsoft's 10:00 AM PT Patch Tuesday release, so release-day KBs are curated with almost no delay; out-of-band releases on other days are picked up by the next daily run) and on manual dispatch, on `ubuntu-latest` with the preinstalled `pwsh`, with `permissions: contents: write` so it can commit. It never commits an invalid database: everything is validated through `ci/Common.psm1` before writing, and failed KBs are skipped and retried on the next run. `.github/workflows/publish.yml` mirrors `docs/features.json` to the public repo (see step 3). Curate and release runs share the `main-writers` concurrency group so their commits to `main` never race (a rejected push now fails the run loudly instead of silently dropping the curated DB), and publish runs use their own `publish-db` group so overlapping mirror pushes cancel instead of failing with HTTP 409.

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
- Windows Defender definition/platform updates and .NET runtime updates are not listed at all (deliberate title-based skip; see KB detection above) - they are not the kind of update this tool exists to explain.
- Features in gradual rollout are flagged "may not be visible on your device yet".
- If `meta.latestAppVersion` in the DB is newer than the app's `$AppVersion`, the report shows a "new version available" card with `downloadUrl` (set by `release.yml` to the stable `releases/latest/download/Windows-Update-Explainer.exe` URL) and `changelog` — that card is the updater: users download the newer EXE and replace the old one; the logon task keeps pointing at whatever is installed. The download link is rendered only if it points under `https://github.com/m-faccin/Windows-Update-Explainer/`; any other `downloadUrl` in the remote DB is ignored and the card falls back to "Download it from the project repository releases page". KB `sourceUrl` links keep the broader `https://` allowlist.
- The report is opened at startup only for updates not yet acknowledged; acknowledgment (automatic timer or button) is recorded locally in `state.json` and never re-shown.
- `Update-Explainer.ps1` and `ci/Curate-Features.ps1` are PowerShell **5.1** compatible; `ci/CI-Curate.ps1` runs on pwsh 7.

## Roadmap / to-do

- [x] **LLM curation inputs**: secret `LLM_API_KEY` (fallback name `MISTRAL_API_KEY`) plus optional variables `LLM_BASE_URL` / `LLM_MODEL` (Settings > Secrets and variables > Actions; defaults `https://api.mistral.ai/v1` + `mistral-small-latest`, so the daily 19:00 UTC curator runs on Mistral small out of the box). Discovery scans Microsoft's release-health page (dated KB rows from the last 120 days, covering monthly, OOB and hotpatch releases) plus the WinCentral RSS; article text prefers the WinCentral article and falls back to the Microsoft KB page. Exotic KBs (e.g. hotpatch-only KB5135385) can still be curated on demand via the `kbs` input on a manual **Run workflow**. The key is only used inside GitHub Actions, never on end-user PCs.
- [x] **Freshness stamp**: `meta.updatedAt` is stamped by both curators (`Curate-Features.ps1`, `CI-Curate.ps1`) via `Set-FreshnessStamp` before every database write, enforced by `Test-Database`, and the report header shows "Feature DB last updated".
- [x] **Background DB refresh at startup**: on every logon run the app `HEAD`s `$FeatureDbUrl`, compares the ETag/Last-Modified stamp stored in `state.json`, and downloads the DB only when it changed (8 s timeout, atomic rename of `features.remote.json`, silent fallback to bundled/embedded). Report generation stays fully offline.
- [x] **Scheduled task on end-user PCs**: first run registers a hidden logon task (`-Boot`) (guarded by `state.json.startupTaskRegistered`); `-RegisterStartup` forces re-registration and removes any legacy `wue-ack://` handler from earlier versions.
- [x] **Acknowledgment flow**: the report is shown only for unacknowledged updates; `auto` mode marks it read `ackSeconds` (default 30) after the page was opened, `manual` mode asks for confirmation on close (`beforeunload`); acks are bound to the current report id's payload, persist via the app's loopback-only HTTP endpoint while the report page is open; mode changeable any time (`-AckMode`/`-AckSeconds`, `config.json`, or the in-page selector). State is pruned to installed KBs each run and the log is capped at 512 KB.
- [x] **Single-file EXE packaging**: `packaging/Build-Exe.ps1` embeds `app/features.json` as base64 into the script and compiles `Windows-Update-Explainer.exe` with PS2EXE; folder distribution keeps the `app/Update-Explainer.bat` launcher (the silent `-Boot` path is the registered logon task; the old `.vbs` launcher was removed - a hidden-PowerShell VBScript is a classic dropper signature).
- [x] **Updates grouped by month** on one page (TOC + KB chips + NEW badges), with a "latest known update" status line.
- [x] Public mirror distribution of `features.json` (done: public repo `Windows-Update-Explainer_DB` + `.github/workflows/publish.yml`; default `$FeatureDbUrl` points at its raw URL).
- [x] **Automatic DB update chain**: the daily 19:00 UTC `curate.yml` run (`ci/CI-Curate.ps1`: Microsoft release-health + WinCentral RSS discovery -> LLM-summarized cards -> validation via `ci/Common.psm1` -> commit to `db/`, `docs/`, `app/`) is mirrored to the public DB repo by `publish.yml` on DB-touching pushes and via `workflow_run` whenever the release or curate workflows complete on `main` (required because `GITHUB_TOKEN` pushes do not trigger other workflows); end-user apps then pick the new DB up at logon via the ETag/Last-Modified stamp check against `$FeatureDbUrl`. `test.yml` guards the chain: it parse-checks the curator scripts, runs the DB gates, and validates the workflow trigger schemas (including that `workflow_run` is a mapping with a `workflows` list).
