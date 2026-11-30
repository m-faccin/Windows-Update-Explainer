#Requires -Version 7.0
param()
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppPath = Join-Path $RepoRoot "app/Update-Explainer.ps1"
$failures = @()

function Assert {
    param([bool]$Condition, [string]$Name)
    if ($Condition) {
        Write-Host ("PASS  " + $Name)
    } else {
        Write-Host ("FAIL  " + $Name)
        $script:failures += $Name
    }
}

Write-Host "== 1. Syntax check of app/Update-Explainer.ps1 =="
$tokens = $null
$errors = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($AppPath, [ref]$tokens, [ref]$errors)
Assert ($errors.Count -eq 0) ("no parse errors" + $(if ($errors.Count -gt 0) { " (got: " + (($errors | ForEach-Object { $_.Message }) -join "; ") + ")" } else { "" }))

$src = Get-Content -Raw -Path $AppPath
$srcNoStrings = (($src -split "`n") | ForEach-Object { ($_ -replace "'[^']*'", "''") -replace '"[^"]*"', '""' }) -join "`n"
Assert ($srcNoStrings -notmatch '\?\?') "no PS7-only null-coalescing operator (??) outside string literals"
Assert ($srcNoStrings -notmatch '\?\.') "no PS7-only null-conditional operator (?.) outside string literals"

Write-Host "== 1b. Curation pipeline scripts parse (ci/) =="
foreach ($ci in @("ci/CI-Curate.ps1", "ci/Curate-Features.ps1", "ci/Common.psm1")) {
    $ciPath = Join-Path $RepoRoot $ci
    $ciTokens = $null
    $ciErrors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($ciPath, [ref]$ciTokens, [ref]$ciErrors)
    Assert ($ciErrors.Count -eq 0) ($ci + " has no parse errors" + $(if ($ciErrors.Count -gt 0) { " (got: " + (($ciErrors | ForEach-Object { $_.Message }) -join "; ") + ")" } else { "" }))
}

Write-Host "== 2. Feature DB copies validate (ci/Common.psm1) =="
Import-Module (Join-Path $RepoRoot "ci/Common.psm1") -Force
foreach ($fn in @("ConvertTo-Ascii", "ConvertTo-AsciiCard", "ConvertTo-AsciiUpdate", "Set-FreshnessStamp", "Test-Card", "Test-Database")) {
    Assert ($null -ne (Get-Command $fn -ErrorAction SilentlyContinue)) ("Common.psm1 exports " + $fn + " (required by the curators)")
}
foreach ($p in @("db/features.json", "docs/features.json", "app/features.json")) {
    $full = Join-Path $RepoRoot $p
    $ok = $true
    try { Test-Database -Path $full | Out-Null } catch { $ok = $false; Write-Host ("  error in " + $p + ": " + $_.Exception.Message) }
    Assert $ok ("Test-Database passes for " + $p)
}
$dbCopies = @("db/features.json", "docs/features.json", "app/features.json") | ForEach-Object { Get-Content -Raw (Join-Path $RepoRoot $_) }
Assert (($dbCopies[0] -eq $dbCopies[1]) -and ($dbCopies[1] -eq $dbCopies[2])) "db/docs/app features.json copies are identical"

Write-Host "== 3. Load app functions (everything before the main try block) =="
$lines = Get-Content -Path $AppPath
$lastTry = -1
for ($i = 0; $i -lt $lines.Count; $i++) { if ($lines[$i] -match '^try\s*\{') { $lastTry = $i } }
if ($lastTry -lt 1) { throw "main try block not found in app script" }
$prefix = ($lines[0..($lastTry - 1)] -join "`n")
$sb = [scriptblock]::Create($prefix)
. $sb

$TestDir = Join-Path ([System.IO.Path]::GetTempPath()) ("wue-test-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $TestDir | Out-Null
$FeatureDbUrl = ""
$LogPath = Join-Path $TestDir "explainer.log"
$StatePath = Join-Path $TestDir "state.json"
$ConfigPath = Join-Path $TestDir "config.json"
$RemoteDbCachePath = Join-Path $TestDir "features.remote.json"
$ReportPath = Join-Path $TestDir "report.html"
$BundledDbPath = Join-Path $RepoRoot "app/features.json"

Write-Host "== 4. Unit checks =="
Assert (Test-SafeUri -Uri "https://support.microsoft.com/help/KB5127648") "Test-SafeUri allows https"
Assert (Test-SafeUri -Uri "ms-settings:windowsupdate") "Test-SafeUri allows ms-settings"
Assert (-not (Test-SafeUri -Uri "javascript:alert(1)")) "Test-SafeUri blocks javascript:"
Assert (-not (Test-SafeUri -Uri "data:text/html,<script>")) "Test-SafeUri blocks data:"
Assert (-not (Test-SafeUri -Uri "http://example.com")) "Test-SafeUri blocks plain http"
Assert (-not (Test-SafeUri -Uri "ms-settings:bad uri")) "Test-SafeUri blocks ms-settings with space"
Assert (-not (Test-SafeUri -Uri "")) "Test-SafeUri blocks empty"
Assert (-not (Test-SafeUri -Uri $null)) "Test-SafeUri blocks null"

Assert (Test-AppDownloadUri -Uri "https://github.com/m-faccin/Windows-Update-Explainer/releases/latest/download/Windows-Update-Explainer.exe") "Test-AppDownloadUri allows the project's own GitHub release URL"
Assert (-not (Test-AppDownloadUri -Uri "https://evil.example/Windows-Update-Explainer.exe")) "Test-AppDownloadUri blocks an update downloadUrl pointing at a foreign host"
Assert (-not (Test-AppDownloadUri -Uri "https://github.com/evil/Windows-Update-Explainer/releases/download/x.exe")) "Test-AppDownloadUri blocks a GitHub URL outside the project repo"
Assert (-not (Test-AppDownloadUri -Uri "https://github.com/m-faccin/Windows-Update-Explainer.evil/x")) "Test-AppDownloadUri blocks a look-alike repo prefix"
Assert (-not (Test-AppDownloadUri -Uri "https://SUPPORT.microsoft.com/help/KB5127648")) "Test-AppDownloadUri stays stricter than Test-SafeUri (KB source links keep the broader https rule)"

Assert ((ConvertTo-MonthLabel -Key "2026-10") -eq "October 2026") "ConvertTo-MonthLabel 2026-10"
Assert ((ConvertTo-MonthLabel -Key "2026-08") -eq "August 2026") "ConvertTo-MonthLabel 2026-08"
Assert ((ConvertTo-MonthLabel -Key "unknown") -eq "Unknown date") "ConvertTo-MonthLabel unknown"

$db = Get-Content -Raw -Path $BundledDbPath | ConvertFrom-Json

function Get-ExpectedLatest {
    param($Db, [string]$MajorBuild)
    $best = $null
    foreach ($u in $Db.updates.PSObject.Properties) {
        $b = [string](Get-CardProperty $u.Value "build")
        if ($b -match ([regex]::Escape($MajorBuild) + '\.(\d+)')) {
            $ubr = [int]$Matches[1]
            if ($null -eq $best -or $ubr -gt $best.Ubr) { $best = [pscustomobject]@{ Kb = $u.Name; Ubr = $ubr } }
        }
    }
    return $best
}
$exp26300 = Get-ExpectedLatest -Db $db -MajorBuild "26300"
$exp26100 = Get-ExpectedLatest -Db $db -MajorBuild "26100"
$l26300 = Get-LatestDbUpdate -Db $db -MajorBuild "26300"
Assert ($l26300 -and $exp26300 -and $l26300.Kb -eq $exp26300.Kb -and $l26300.Ubr -eq $exp26300.Ubr -and $l26300.Build -eq ("26300." + $exp26300.Ubr)) ("Get-LatestDbUpdate 26H2 -> " + $exp26300.Kb + " 26300." + $exp26300.Ubr)
$l26100 = Get-LatestDbUpdate -Db $db -MajorBuild "26100"
Assert ($l26100 -and $exp26100 -and $l26100.Kb -eq $exp26100.Kb -and $l26100.Build -eq ("26100." + $exp26100.Ubr)) ("Get-LatestDbUpdate 24H2 -> " + $exp26100.Kb + " 26100." + $exp26100.Ubr)
Assert ($null -eq (Get-LatestDbUpdate -Db $db -MajorBuild "")) "Get-LatestDbUpdate empty build -> null"

$kbList = @(
    [pscustomobject]@{ Id = "KB5127936"; InstalledOn = "2026-10-28" }
    [pscustomobject]@{ Id = "KB5127648"; InstalledOn = "2026-10-13" }
    [pscustomobject]@{ Id = "KB5129195"; InstalledOn = "2026-09-22" }
    [pscustomobject]@{ Id = "KB5124012"; InstalledOn = "2026-09-08" }
    [pscustomobject]@{ Id = "KB9999999"; InstalledOn = "2026-08-12" }
)
$groups = Get-KbGroups -KbList $kbList -Db $db
Assert ($groups.Count -eq 3) "Get-KbGroups makes 3 month groups"
Assert ($groups[0].Key -eq "2026-10" -and $groups[1].Key -eq "2026-09" -and $groups[2].Key -eq "2026-08") "Get-KbGroups sorts newest month first"
Assert ($groups[0].Label -eq "October 2026") "group label October 2026"
Assert ($groups[0].Kbs.Count -eq 2 -and $groups[0].Kbs[0].Id -eq "KB5127936") "October group has 2 KBs, highest KB first"

Write-Host "== 5. DB source selection (offline + embedded) =="
$r1 = Get-FeatureDb -CachedStamp ""
Assert ($r1.Source -eq "bundled" -and $r1.Db.updates.PSObject.Properties["KB5127648"]) "Get-FeatureDb falls back to bundled file"
$savedBundled = $BundledDbPath
$BundledDbPath = Join-Path $TestDir "missing.json"
$EmbeddedDbBase64 = [System.Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes((Get-Content -Raw -Path $savedBundled)))
$r2 = Get-FeatureDb -CachedStamp ""
Assert ($r2.Source -eq "embedded" -and $r2.Db.updates.PSObject.Properties["KB5127936"]) "Get-FeatureDb uses embedded base64 DB when no file"
$BundledDbPath = $savedBundled
$EmbeddedDbBase64 = ""

Write-Host "== 6. Render report (mock PC, real DB, skipped months) =="
$osInfo = [pscustomobject]@{ DisplayVersion = "26H2"; Build = "26300"; UBR = $exp26300.Ubr; FullBuild = ("26300." + $exp26300.Ubr); Edition = "Professional"; IsWindows11 = $true; IsInsider = $false }
$pendingIds = @("KB5127936", "KB5124012")
$html = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingIds -Db $db -DbSource "remote" -State $null -ReportId "0123456789ab" -AckPort 54321
Set-Content -Path (Join-Path $TestDir "report.html") -Value $html -Encoding UTF8

Assert ($html -match '<html lang="en">') "html lang attribute"
Assert ($html -match 'http-equiv="Content-Security-Policy"') "CSP meta tag present"
Assert ($html -notmatch "script-src 'unsafe-inline'") "CSP uses a per-script hash instead of unsafe-inline"
Assert ($html -match '<main id="main">') "main landmark"
Assert ($html -match 'class="skip" href="#main"') "skip link"
Assert ($html -match 'aria-labelledby="installed-h"') "section aria-labelledby"
Assert ($html -match 'prefers-reduced-motion') "reduced-motion media query"
Assert ($html -match ':focus-visible') "focus-visible styles"
Assert ($html -match 'rel="noopener noreferrer"') "noopener noreferrer on external links"

$iOct = $html.IndexOf("October 2026"); $iSep = $html.IndexOf("September 2026"); $iAug = $html.IndexOf("August 2026")
Assert ($iOct -ge 0 -and $iSep -gt $iOct -and $iAug -gt $iSep) "month groups rendered newest first (Oct > Sep > Aug)"
Assert ($html -match 'id="group-2026-10"') "group anchor id group-2026-10"
Assert ($html -match 'href="#group-2026-10"') "TOC links to group-2026-10"
Assert ($html -match 'id="kb-KB5127936"') "KB article anchor id kb-KB5127936"
Assert ($html -match 'href="#kb-KB5127936"') "chip links to kb-KB5127936"
$newCount = ([regex]::Matches($html, '<span class="newbadge">NEW</span>')).Count
Assert ($newCount -eq 4) ("each of the 2 pending KBs has a NEW badge in its chip and in its article header (got " + $newCount + ")")
Assert ($html -match ('Latest known update: ' + [regex]::Escape($l26300.Kb))) "latest known update line"
$rawDb = Get-Content -Raw -Path $BundledDbPath
$expectedStamp = ""
if ($rawDb -match '"updatedAt":\s*"(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})Z"') {
    $expectedStamp = "$($Matches[1])-$($Matches[2])-$($Matches[3]) $($Matches[4]):$($Matches[5]):$($Matches[6]) UTC"
}
Assert ($expectedStamp -ne "" -and $html.Contains("Feature DB last updated: " + $expectedStamp)) "updatedAt normalized from DateTime to ISO display ($expectedStamp)"
Assert ($html -match 'up to date with the latest known update') ("PC reported up to date (UBR " + $exp26300.Ubr + " >= latest known " + $exp26300.Ubr + ")")
Assert ($html -match 'First run on this PC') "first-run notice"

$html2 = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingIds -Db $db -DbSource "bundled" -State ([pscustomobject]@{ acknowledgedKbs = @("KB5127648") }) -ReportId "0123456789ab" -AckPort 54321
Assert ($html2 -match 'Waiting for your review:</strong> KB5127936, KB5124012') "pending-review notice lists KBs"

Write-Host "== 6b. Acknowledgment UI in the report (default: automatic after 30 s) =="
Assert ($html -match 'id="ackbar"') "ack bar present when pending updates exist"
Assert ($html -match [regex]::Escape('http://127.0.0.1:54321/ack/0123456789ab?kbs=KB5127936,KB5124012')) "ack URL targets the app's loopback endpoint with report id + pending KBs"
Assert ($html -match [regex]::Escape('connect-src http://127.0.0.1:54321;')) "CSP allows the page to reach the loopback endpoint"
Assert ($html -match 'id="ackbar" role="region" aria-label="Mark this report as read" data-ack-url="http://127.0.0.1:54321/ack/0123456789ab\?kbs=KB5127936,KB5124012" data-cfg-url="http://127.0.0.1:54321/config/0123456789ab" data-bye-url="http://127.0.0.1:54321/bye" data-mode="auto" data-secs="30"') "ack bar carries only validated data attributes"
Assert ($html -notmatch 'wue-ack://') "the report page no longer references the wue-ack:// protocol at all"
Assert ($html -match '<button id="ackbtn" class="btn" type="button">') "the ack button is a plain button (no navigation)"
Assert ($src -match 'function New-AckListener') "the loopback listener exists"
Assert ($src -match 'function Invoke-AckListener') "the listener accept loop exists"
Assert ($src -notmatch 'function Register-AckProtocol') "the wue-ack:// protocol handler is no longer registered"
Assert ($src -match 'function Remove-LegacyAckProtocol') "a legacy wue-ack:// handler is cleaned up instead"
Assert ($html -match 'id="ackbtn"') "active 'I've read this' button present"
Assert ($html -match 'marks itself as read automatically after 30 seconds') "auto banner explains the 30 s rule"
Assert ($html -match 'Closing it before 30 seconds leaves the update waiting for review') "auto banner explains the close-before rule"
Assert ($html -match 'aria-live="polite"') "ack status is aria-live"
Assert ($html -match 'id="cfgmode"') "in-page mode selector present (changeable at any point)"
Assert ($html -match '<option value="auto" selected>') "current mode preselected in the selector"
Assert ($html -match [regex]::Escape("get(cfgUrl + '?mode=' + sel.value + '&secs=' + num.value")) "in-page control persists mode via the loopback config endpoint"
Assert ($html -match 'data-report-id="0123456789ab"') "ack bar carries the report id for the config payload"
Assert ($html -match [regex]::Escape("if (!rid) { st.textContent = 'Could not save: this page is missing its report id.")) "a page without a report id cannot save config"
Assert ($html -notmatch "var url = '") "no server-generated code inside the ack script (fully static, CSP-hashable)"
$scriptMatch = [regex]::Match($html, '(?s)<script>(.*?)</script>')
Assert ($scriptMatch.Success) "inline ack script present when updates are pending"
$sha = [System.Security.Cryptography.SHA256]::Create()
$scriptHash = [System.Convert]::ToBase64String($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($scriptMatch.Groups[1].Value)))
$sha.Dispose()
Assert ($html.Contains("script-src 'sha256-" + $scriptHash + "'")) "CSP script hash matches the inline ack script byte for byte"
Assert ($html -match 'beforeunload') "manual close confirmation is wired in the script (guarded by mode)"
Assert ($html -match "var mode = bar") "script reads mode from data attributes"
$htmlNoPending = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds @() -Db $db -DbSource "bundled" -State ([pscustomobject]@{ acknowledgedKbs = @("KB5127936") }) -ReportId "0123456789ab"
Assert ($htmlNoPending -notmatch 'id="ackbar"') "no ack bar when nothing pending"
Assert ($htmlNoPending -notmatch '<script') "no script at all when nothing pending"
Assert ($htmlNoPending -match "script-src 'none'") "CSP forbids scripts entirely when nothing is pending"
$htmlEvilPending = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds @("KB5127936", 'KB1";alert(1);//') -Db $db -DbSource "remote" -State $null -ReportId "0123456789ab" -AckPort 54321
Assert ($htmlEvilPending -notmatch 'alert\(1\);//') "non-KB pending ids are filtered out of the ack URL"
$htmlNoListener = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingIds -Db $db -DbSource "remote" -State $null -ReportId "0123456789ab"
Assert ($htmlNoListener -match 'data-ack-url=""') "when the loopback endpoint is unavailable the page carries an empty ack URL"
Assert ($htmlNoListener -notmatch 'connect-src') "no connect-src is granted without a listener"
Assert ($htmlNoListener -match [regex]::Escape("Could not reach the app (it is no longer running).")) "the page explains what to do when the app is gone"

Write-Host "== 6c. Manual (active) ack mode =="
$htmlManual = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingIds -Db $db -DbSource "remote" -State $null -AckMode "manual" -AckSeconds 10 -ReportId "0123456789ab" -AckPort 54321
Assert ($htmlManual -match 'data-mode="manual"') "manual mode baked into page"
Assert ($htmlManual -match '<option value="manual" selected>') "manual option preselected"
Assert ($htmlManual -match 'Click the button when you have read') "manual banner asks for the click"
Assert ($htmlManual -match 'Closing the page before that leaves') "manual banner explains close behavior"
Assert ($htmlManual -notmatch 'marks itself as read automatically') "manual banner promises no auto-ack"
Assert ($htmlManual -match "if \(mode === 'auto'\) \{") "countdown is guarded by the mode check"
Assert ($html -match "Marked as read - thank you.") "page confirms the ack visibly"
Assert ($html -match "bar.className = bar.className \+ ' acked';") "ack bar switches to a visible confirmed state (green)"
Assert ($html -match '#ackbar\.acked \{ background: #1a7f37; \}') "confirmed-state styling present"
Assert ($html -notmatch [regex]::Escape('#ackbar.acked .btn { display: none; }')) "acked button stays on screen as a confirmation instead of vanishing"
Assert ($html -match [regex]::Escape("btn.textContent = '\u2713 Marked as read';")) "button becomes a check-mark 'Marked as read' confirmation on click"
Assert ($html -match [regex]::Escape("btn.setAttribute('aria-disabled', 'true');")) "acked button is announced as disabled"
Assert ($html -match [regex]::Escape('animation: acked-flash 0.8s ease;')) "confirmation plays a one-time attention flash"
Assert ($html -match [regex]::Escape('@keyframes acked-flash')) "ack flash keyframes defined"
Assert ($html -match [regex]::Escape("document.title = '\u2713 ' + document.title")) "tab title gains a check mark when marked as read"
Assert ($src -notmatch 'Write-Host') "no Write-Host anywhere: PS2EXE -noConsole turns them into modal popups"
Assert ($src -match 'function Show-InfoPopup') "info popup helper exists"
Assert ($htmlManual -match 'id="ackbtn"') "button still present in manual mode"
Assert ($htmlManual.Contains("script-src 'sha256-")) "manual report also pins the script hash"
$htmlSecs = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingIds -Db $db -DbSource "remote" -State $null -AckMode "auto" -AckSeconds 45 -ReportId "0123456789ab" -AckPort 54321
Assert ($htmlSecs -match 'data-secs="45"') "custom seconds baked into page"
Assert ($htmlSecs -match 'after 45 seconds') "banner shows custom seconds"

Write-Host "== 6d. Ack/config payload parsing, config file, state pruning =="
$a1 = ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB5127936,KB5124012'
Assert ($a1.Ok -and $a1.ReportId -eq "0123456789ab" -and $a1.Kbs.Count -eq 2 -and $a1.Kbs[0] -eq "KB5127936" -and $a1.Source -eq "click") "valid ack payload parsed; a bare link (no src) counts as a manual click"
$a1b = ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB5127936,KB5124012&src=auto'
Assert ($a1b.Ok -and $a1b.Source -eq "auto" -and $a1b.Kbs.Count -eq 2) "automatic self-ack payload carries and parses src=auto"
$a1c = ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB5127936&src=click'
Assert ($a1c.Ok -and $a1c.Source -eq "click" -and $a1c.Kbs.Count -eq 1) "explicit src=click payload parses"
Assert (-not (ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB1&src=evil').Ok) "unknown src value rejected"
$a2 = ConvertFrom-AckPayload -Payload 'javascript://x'
Assert (-not $a2.Ok) "non wue-ack scheme rejected"
$a3 = ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB1,<script>'
Assert (-not $a3.Ok) "kbs with markup rejected"
$a4 = ConvertFrom-AckPayload -Payload ('wue-ack://ack/0123456789ab?kbs=' + (1..51 | ForEach-Object { "KB$_" }) -join ",")
Assert (-not $a4.Ok) "more than 50 KBs rejected"
$c1 = ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?mode=manual&secs=30'
Assert ($c1.Ok -and $c1.Mode -eq "manual" -and $c1.Seconds -eq 30 -and $c1.ReportId -eq "0123456789ab") "valid config payload (mode+secs, report id parsed)"
$c2 = ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?mode=manual'
Assert ($c2.Ok -and $c2.Mode -eq "manual" -and $c2.Seconds -eq -1) "config payload with mode only"
$c3 = ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?secs=5'
Assert ($c3.Ok -and $c3.Mode -eq "" -and $c3.Seconds -eq 5) "config payload with secs only"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?secs=9999').Ok) "secs above 3600 rejected"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?mode=evil').Ok) "invalid mode rejected"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?x=1').Ok) "unknown parameter rejected"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config?mode=manual&secs=30').Ok) "config payload without a report id is rejected (foreign-source protection)"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config/zzzz?mode=manual').Ok) "non-hex report id rejected"
Assert (-not (ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab').Ok) "config payload without any parameter is rejected"
Assert ($src -match [regex]::Escape('if ($knownCfgIds -notcontains $cfgRes.ReportId)')) "the handler binds config payloads to recently issued report ids"
Assert ($src -match [regex]::Escape('the ack settings are unchanged')) "a rejected config payload logs that nothing was changed"
$cfgDefault = Read-Config
Assert ($cfgDefault.ackMode -eq "auto" -and $cfgDefault.ackSeconds -eq 30) "Read-Config defaults to auto/30 when no file"
Write-Config -Config ([pscustomobject]@{ ackMode = "manual"; ackSeconds = 45 })
$cfgRead = Read-Config
Assert ($cfgRead.ackMode -eq "manual" -and $cfgRead.ackSeconds -eq 45) "Write-Config/Read-Config roundtrip"
Assert (-not (Test-Path ($ConfigPath + ".tmp"))) "atomic config write leaves no temp file behind"
Set-Content -Path $ConfigPath -Value "not json{" -Encoding UTF8
$cfgBad = Read-Config
Assert ($cfgBad.ackMode -eq "auto" -and $cfgBad.ackSeconds -eq 30) "corrupt config falls back to defaults"
Remove-Item -Path $ConfigPath -Force
Set-Content -Path $ConfigPath -Value '{"ackMode":"weird","ackSeconds":99999}' -Encoding UTF8
$cfgInvalid = Read-Config
Assert ($cfgInvalid.ackMode -eq "auto" -and $cfgInvalid.ackSeconds -eq 30) "out-of-range config values fall back to defaults"
Remove-Item -Path $ConfigPath -Force
$rid1 = New-ReportId
$rid2 = New-ReportId
Assert ($rid1 -match '^[a-f0-9]{32}$') "New-ReportId is 32 hex chars (128-bit)"
Assert ($rid1 -ne $rid2) "New-ReportId is random, not derived from guessable input"
$rids = @(1..20 | ForEach-Object { New-ReportId })
Assert (@($rids | Select-Object -Unique).Count -eq 20) "New-ReportId is unique across 20 draws"
$aOld = ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789ab?kbs=KB5127648&src=click'
Assert ($aOld.Ok -and $aOld.ReportId -eq "0123456789ab") "old 12-hex report ids (stored in state.json by earlier versions) still parse in ack payloads"
$cOld = ConvertFrom-ConfigPayload -Payload 'wue-ack://config/0123456789ab?mode=manual'
Assert ($cOld.Ok -and $cOld.ReportId -eq "0123456789ab") "old 12-hex report ids still parse in config payloads"
Assert (-not (ConvertFrom-AckPayload -Payload 'wue-ack://ack/0123456789abcdef?kbs=KB5127648').Ok) "ids that are neither 12 nor 32 hex chars are rejected"
Assert (-not (ConvertFrom-AckPayload -Payload ('wue-ack://ack/' + ("f" * 32) + 'z?kbs=KB5127648')).Ok) "32-hex ids with a non-hex suffix character are rejected"
$pruned = Get-PrunedStateFields -Acknowledged @("KB1", "KB2", "KB3") -InstalledIds @("KB1", "KB2")
Assert ($pruned.AcknowledgedKbs.Count -eq 2 -and $pruned.AcknowledgedKbs -contains "KB1" -and $pruned.AcknowledgedKbs -notcontains "KB3") "pruning drops KBs no longer installed"
Assert ($src -notmatch 'pendingShows') "show-counting safety net fully removed"
Assert ($src -match '\[switch\]\$Uninstall') "CLI exposes -Uninstall"
Assert ($src -match '\[string\]\$AckMode = ""') "CLI exposes -AckMode"
Assert ($src -match '\[int\]\$AckSeconds = 0') "CLI exposes -AckSeconds"

Write-Host "== 6d1. Loopback mark-as-read endpoint (replaces the wue-ack:// protocol handler) =="
$ackL = New-AckListener
Assert ($ackL.Port -gt 0) "New-AckListener binds an ephemeral loopback port"
Assert ((ConvertFrom-AckRequestPath -Path "/ack/0123456789ab?kbs=KB5127936&src=click") -eq "wue-ack://ack/0123456789ab?kbs=KB5127936&src=click") "ack request path converts to the validated payload grammar"
Assert ((ConvertFrom-AckRequestPath -Path "/config/0123456789ab?mode=manual&secs=30") -eq "wue-ack://config/0123456789ab?mode=manual&secs=30") "config request path converts to the validated payload grammar"
Assert ($null -eq (ConvertFrom-AckRequestPath -Path "/evil/x")) "unknown paths are not converted to payloads"
Assert ($null -eq (ConvertFrom-AckRequestPath -Path ("/ack/" + ("a" * 3000)))) "oversized request paths are rejected before parsing"
function Invoke-TestAckRequest {
    param($ListenerInfo, [string]$RequestLine, [string[]]$HeaderLines = @())
    $hasHost = @($HeaderLines | Where-Object { $_ -like "Host:*" }).Count -gt 0
    $allHeaders = @()
    if (-not $hasHost) { $allHeaders += ("Host: 127.0.0.1:" + $ListenerInfo.Port) }
    $allHeaders += $HeaderLines
    $c = New-Object System.Net.Sockets.TcpClient("127.0.0.1", $ListenerInfo.Port)
    try {
        $s = $c.GetStream()
        $bytes = [System.Text.Encoding]::ASCII.GetBytes($RequestLine + "`r`n" + ($allHeaders -join "`r`n") + "`r`n`r`n")
        $s.Write($bytes, 0, $bytes.Length)
        $s.Flush()
        $step = Invoke-AckListenerStep -ListenerInfo $ListenerInfo -WaitMs 100
        $buf = New-Object byte[] 8192
        $n = $s.Read($buf, 0, $buf.Length)
        return [pscustomobject]@{ Step = $step; Response = [System.Text.Encoding]::ASCII.GetString($buf, 0, $n) }
    } finally {
        $c.Close()
    }
}
$r1 = Invoke-TestAckRequest -ListenerInfo $ackL -RequestLine "GET /ping HTTP/1.1"
Assert ($r1.Step -eq "continue") "the ping request keeps the listener alive"
Assert ($r1.Response -match '^HTTP/1\.1 200') "the listener answers a plain HTTP request"
Assert ($r1.Response -match 'Access-Control-Allow-Origin: null') "responses carry the narrow CORS value a file:// page needs (Origin: null), not the wildcard"
$r2 = Invoke-TestAckRequest -ListenerInfo $ackL -RequestLine "GET /evil HTTP/1.1"
Assert ($r2.Step -eq "continue" -and $r2.Response -match '^HTTP/1\.1 404') "unknown endpoints are rejected without stopping the listener"
Write-State -OsInfo $osInfo -AcknowledgedKbs @() -RemoteDbStamp "" -LastReportId "0123456789ab" -StartupRegistered $false
$r3 = Invoke-TestAckRequest -ListenerInfo $ackL -RequestLine "GET /ack/ffffffffffff?kbs=KB5127648&src=click HTTP/1.1"
Assert ($r3.Step -eq "continue" -and $r3.Response -match '^HTTP/1\.1 409') "an ack with a foreign report id is rejected and the listener stays up"
$r4 = Invoke-TestAckRequest -ListenerInfo $ackL -RequestLine "GET /config/0123456789ab?mode=manual&secs=45 HTTP/1.1"
$cfgViaListener = Read-Config
Assert ($r4.Step -eq "continue") "a config request is served without stopping the listener"
Assert ($cfgViaListener.ackMode -eq "manual" -and $cfgViaListener.ackSeconds -eq 45) "config changes via the loopback endpoint are persisted"
$r5 = Invoke-TestAckRequest -ListenerInfo $ackL -RequestLine "GET /ack/0123456789ab?kbs=KB5127648&src=click HTTP/1.1"
Assert ($r5.Step -eq "stop" -and $r5.Response -match '^HTTP/1\.1 200') "a successful ack stops the listener (its work is done)"
$ackL.Listener.Stop()

Write-Host "== 6d1b. /bye (page close) and listener lifetime =="
$ackL2 = New-AckListener
$r6 = Invoke-TestAckRequest -ListenerInfo $ackL2 -RequestLine "POST /bye HTTP/1.1"
Assert ($r6.Step -eq "stop" -and $r6.Response -match '^HTTP/1\.1 200') "a POST /bye (what navigator.sendBeacon sends on pagehide) stops the listener"
$ackL3 = New-AckListener
$r7 = Invoke-TestAckRequest -ListenerInfo $ackL3 -RequestLine "GET /bye HTTP/1.1"
Assert ($r7.Step -eq "stop" -and $r7.Response -match '^HTTP/1\.1 200') "GET /bye also stops the listener"
$ackL4 = New-AckListener
$r8 = Invoke-TestAckRequest -ListenerInfo $ackL4 -RequestLine "POST /ping HTTP/1.1"
Assert ($r8.Step -eq "continue" -and $r8.Response -match '^HTTP/1\.1 405') "POST /ping is rejected with 405 (GET only) and the listener stays up"
$r9 = Invoke-TestAckRequest -ListenerInfo $ackL4 -RequestLine "DELETE /bye HTTP/1.1"
Assert ($r9.Step -eq "continue" -and $r9.Response -match '^HTTP/1\.1 405') "DELETE /bye is rejected with 405 (GET or POST only)"
$r10 = Invoke-TestAckRequest -ListenerInfo $ackL4 -RequestLine "POST /ack/0123456789ab?kbs=KB5127648 HTTP/1.1"
Assert ($r10.Step -eq "continue" -and $r10.Response -match '^HTTP/1\.1 405') "POST /ack is rejected with 405 (the page uses GET)"
$ackL4.Listener.Stop()
$ackL5 = New-AckListener
Invoke-AckListener -ListenerInfo $ackL5 -MaxSeconds 1
Assert ((Get-Content -Raw -Path $LogPath) -match 'timed out after 1 s without an acknowledgment') "the listener stops by itself when its lifetime elapses (timeout path)"
Assert ($src -match [regex]::Escape('[int]$MaxSeconds = 7200')) "the default listener lifetime is 2 hours (7200 s), not 12"

Write-Host "== 6d1c. Host/Origin validation, header limits, method allowlist =="
$ackL6 = New-AckListener
$h1 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /ping HTTP/1.1" -HeaderLines @("Host: 127.0.0.1:1")
Assert ($h1.Step -eq "continue" -and $h1.Response -match '^HTTP/1\.1 403') "a request with a wrong Host header (foreign origin) is rejected with 403"
$h2 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /ping HTTP/1.1" -HeaderLines @("Origin: https://evil.example")
Assert ($h2.Step -eq "continue" -and $h2.Response -match '^HTTP/1\.1 403') "a request with a non-null Origin header (any web page) is rejected with 403"
$h3 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /ping HTTP/1.1" -HeaderLines @("Origin: null")
Assert ($h3.Step -eq "continue" -and $h3.Response -match '^HTTP/1\.1 200') "a request with Origin: null (what a file:// report page sends) is accepted"
$h4 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /ping HTTP/1.1" -HeaderLines @("Host: ")
Assert ($h4.Step -eq "continue" -and $h4.Response -match '^HTTP/1\.1 403') "a request without a Host header value is rejected with 403"
$h5 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /ping HTTP/1.1" -HeaderLines @("Host: 127.0.0.1:" + $ackL6.Port, "Origin: NULL")
Assert ($h5.Step -eq "continue" -and $h5.Response -match '^HTTP/1\.1 403') "the Origin check is ordinal: only the exact literal string 'null' is accepted"
$c6 = New-Object System.Net.Sockets.TcpClient("127.0.0.1", $ackL6.Port)
try {
    $s6 = $c6.GetStream()
    $big = "GET /ping HTTP/1.1`r`nHost: 127.0.0.1:" + $ackL6.Port + "`r`nX-Big: " + ("a" * 9000) + "`r`n`r`n"
    $b6 = [System.Text.Encoding]::ASCII.GetBytes($big)
    $s6.Write($b6, 0, $b6.Length)
    $s6.Flush()
    $step6 = Invoke-AckListenerStep -ListenerInfo $ackL6 -WaitMs 100
    $resp6 = ""
    try {
        $buf6 = New-Object byte[] 8192
        $n6 = $s6.Read($buf6, 0, $buf6.Length)
        $resp6 = [System.Text.Encoding]::ASCII.GetString($buf6, 0, $n6)
    } catch { }
} finally { $c6.Close() }
Assert ($step6 -eq "continue" -and $resp6 -match '^HTTP/1\.1 400') "oversized request headers (over the 8 KB head limit) are rejected with 400"
Assert ($src -notmatch 'Access-Control-Allow-Origin: \*') "the wildcard CORS header is gone from the source"
Assert ((Get-Content -Raw -Path $LogPath) -match 'Rejected request to the mark-as-read endpoint') "a rejected Host/Origin request is logged as WARN"
$cfgBefore = Read-Config
$h7 = Invoke-TestAckRequest -ListenerInfo $ackL6 -RequestLine "GET /config/ffffffffffff?mode=manual&secs=45 HTTP/1.1"
$cfgAfter = Read-Config
Assert ($h7.Step -eq "continue" -and $h7.Response -match '^HTTP/1\.1 409') "a /config request with a foreign report id is rejected (409), like acks"
Assert ($cfgAfter.ackMode -eq $cfgBefore.ackMode -and $cfgAfter.ackSeconds -eq $cfgBefore.ackSeconds) "a rejected /config request changes nothing on disk"
$ackL6.Listener.Stop()

Write-Host "== 6d2. Ack feedback: page state + a never-silent confirmation for manual acks =="
Assert ($src -match "Marked as read - thank you.") "successful ack is confirmed on the page (green bar state)"
Assert ($src -match [regex]::Escape('if (-not $NoPopups -and $ackResult.Source -ne "auto") {')) "a manual ack always pops a visible confirmation even when the browser blocked the page script"
Assert ($html -match [regex]::Escape("ack('auto');")) "the page timer identifies itself (src=auto) so the handler can stay silent for automatic acks"
Assert ($html -match [regex]::Escape("ack('click');")) "the page button identifies itself as a manual click"
Assert ($src -match [regex]::Escape('Show-InfoPopup -Message ("Marked as read - thank you."')) "the handler confirmation matches the page wording"
Assert ($src -match [regex]::Escape('could not mark this report as read')) "a stale-page ack explains itself instead of failing silently"
Assert ($src -match [regex]::Escape('superseded by a newer report')) "stale-page rejection tells the user how to proceed"
Assert ($src -match [regex]::Escape('confirmed to the user')) "the handler logs that the user was notified"
Assert ($src -match [regex]::Escape('Could not save the acknowledgment')) "a failed state save still surfaces visibly instead of only in the log"

Write-Host "== 6i. Upgrade/uninstall removal safety guards =="
Assert ($src -match 'function Test-SafeAppPath') "previous-install path validation exists"
Assert (Test-SafeAppPath -Path "C:\Tools\Windows-Update-Explainer.exe") "a known app file in a normal folder is accepted"
Assert (Test-SafeAppPath -Path "D:\Portable\Update-Explainer.ps1") "the folder-distribution script is accepted"
Assert (-not (Test-SafeAppPath -Path "C:\Tools\SomeOtherApp.exe")) "foreign file names are refused even in safe folders"
Assert (-not (Test-SafeAppPath -Path "C:\Windows-Update-Explainer.exe")) "app files in a drive root are refused"
Assert (-not (Test-SafeAppPath -Path "")) "an empty path is refused"
Assert (-not (Test-SafeAppPath -Path $null)) "a null path is refused"
Assert (-not (Test-SafeAppPath -Path "C:\Tools\")) "a directory-like path is refused"
Assert ($src -match [regex]::Escape('if (-not (Test-SafeAppPath -Path $oldPath))')) "the upgrade refuses to retire a path that fails validation (tampered install record)"
Assert ($src -match [regex]::Escape('Refusing to treat')) "refusals are logged, not silently ignored"
Assert ($src -match [regex]::Escape('automatic replacement runs only in a visible run')) "quiet/boot runs never retire the old install"
Assert ($src -match 'function Show-ConfirmPopup') "the destructive upgrade asks for confirmation first"
Assert ($src -match [regex]::Escape('User chose to keep the previous install')) "declining the upgrade is honored and logged"
Assert ($src -match [regex]::Escape('if (-not (Test-SafeAppPath -Path $Path))')) "uninstall app-file removal validates the path before deleting"
Assert ($src -match [regex]::Escape('if ($exeItem.LastWriteTime -gt $StartedAt)')) "the uninstall self-delete skips a freshly re-downloaded EXE (race guard)"
Assert ($src -match 'discarded the older copy from the previous install') "migration logs files it discards instead of overwriting"
Assert ($src -match [regex]::Escape('User chose to keep')) "upgrade refusal path is honored"

Write-Host "== 6j. Persistent install location + Installed-apps entry + update announcement =="
Assert ($src -match '\$AppVersion = "2\.6\.0"') "app version bumped to 2.6.0"
$dbMeta = (Get-Content -Raw -Path $BundledDbPath | ConvertFrom-Json).meta
Assert ($dbMeta.latestAppVersion -eq "2.6.0") "feature DB announces the current app version (latestAppVersion)"
Assert ($src -match [regex]::Escape('$UninstallRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Windows-Update-Explainer"')) "per-user uninstall key path defined (Settings > Apps reads it)"
Assert ($src -match 'function Register-UninstallEntry') "Apps-installed entry writer exists"
Assert ($src -match 'function Clear-UninstallEntry') "Apps-installed entry remover exists"
Assert ($src -match "Remove-LegacyAckProtocol\r?\n\s*Register-UninstallEntry") "registering the integration also registers the Apps-installed entry"
Assert ($src -match [regex]::Escape('$recordedInstall = Get-InstallRecord')) "uninstall captures the install record before clearing it (stable copy removal)"
Assert ($src -match [regex]::Escape('if (Clear-UninstallEntry) { $done += "Installed-apps entry" }')) "uninstall removes the Apps-installed entry"
Assert ($src -match [regex]::Escape('$extraPath -ine $ScriptPath')) "uninstall also removes the recorded permanent copy when it differs from the launched one"
Assert ($src -match 'function Test-UnstableAppDir') "unstable-folder detection exists"
Assert ($src -match 'shell:Downloads') "the user Downloads folder is detected via the shell"
Assert ($src -match 'function Install-StableCopy') "stable-copy installer exists"
Assert ($src -match [regex]::Escape('Install-StableCopy -Path $ScriptPath -StableDir $WorkDir')) "every normal run installs itself permanently when launched from an unreliable folder"
Assert ($src -match [regex]::Escape('$stablePath -ne "" -and $stablePath -ne $ScriptPath')) "the script path is re-pointed at the permanent copy before anything registers"
Assert ($src -match 'appUpdateAvailable') "the DB app-version announcement is evaluated"
Assert ($src -match [regex]::Escape('($pendingKbIds.Count -gt 0) -or $appUpdateAvailable')) "a known-newer app version opens the report even when nothing is pending"

$dlDir = Join-Path $TestDir ("dl-" + [guid]::NewGuid().ToString("N"))
$homeDir = Join-Path $TestDir ("home-" + [guid]::NewGuid().ToString("N"))
$keepDir = Join-Path $TestDir ("keep-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $dlDir | Out-Null
New-Item -ItemType Directory -Path $homeDir | Out-Null
New-Item -ItemType Directory -Path $keepDir | Out-Null
Assert (Test-UnstableAppDir -Dir $dlDir -UnstableDirs @($dlDir)) "a folder under the declared unstable dirs is flagged"
Assert (-not (Test-UnstableAppDir -Dir $keepDir -UnstableDirs @($dlDir))) "a folder outside the unstable dirs is not flagged"
Assert (-not (Test-UnstableAppDir -Dir "" -UnstableDirs @($dlDir))) "an empty folder is not flagged"
Assert (-not (Test-UnstableAppDir -Dir $null -UnstableDirs @())) "no unstable dirs means nothing is flagged"

$dlExe = Join-Path $dlDir "Windows-Update-Explainer.exe"
Set-Content -Path $dlExe -Value "fake exe" -Encoding UTF8
$stableExe = Install-StableCopy -Path $dlExe -StableDir $homeDir -UnstableDirs @($dlDir)
Assert ($stableExe -eq (Join-Path $homeDir "Windows-Update-Explainer.exe")) "an EXE from an unstable folder is copied into the stable folder"
Assert (Test-Path $stableExe) "the permanent EXE copy exists on disk"
$older = Get-Date
$older = $older.AddYears(-1)
(Get-Item -Path $stableExe).LastWriteTimeUtc = $older
Set-Content -Path $dlExe -Value "newer fake exe" -Encoding UTF8
$stableExe2 = Install-StableCopy -Path $dlExe -StableDir $homeDir -UnstableDirs @($dlDir)
Assert ($stableExe2 -eq $stableExe -and (Get-Content -Raw -Path $stableExe) -match "newer") "a newer launched EXE replaces the permanent copy"
Set-Content -Path $dlExe -Value "older fake exe" -Encoding UTF8
(Get-Item -Path $dlExe).LastWriteTimeUtc = $older
$stableExe3 = Install-StableCopy -Path $dlExe -StableDir $homeDir -UnstableDirs @($dlDir)
Assert ($stableExe3 -eq $stableExe -and (Get-Content -Raw -Path $stableExe) -match "newer") "an older launched EXE never downgrades the permanent copy"
Assert ((Install-StableCopy -Path (Join-Path $keepDir "Windows-Update-Explainer.exe") -StableDir $homeDir -UnstableDirs @($dlDir)) -eq (Join-Path $keepDir "Windows-Update-Explainer.exe")) "a launch from a reliable folder is left where it is"
$dlPs1 = Join-Path $dlDir "Update-Explainer.ps1"
Set-Content -Path $dlPs1 -Value "fake ps1" -Encoding UTF8
foreach ($n in @("Update-Explainer.bat", "features.json")) { Set-Content -Path (Join-Path $dlDir $n) -Value ("fake " + $n) -Encoding UTF8 }
$stablePs1 = Install-StableCopy -Path $dlPs1 -StableDir $homeDir -UnstableDirs @($dlDir)
Assert ($stablePs1 -eq (Join-Path $homeDir "Update-Explainer.ps1")) "a folder distribution from an unstable folder is copied into the stable folder"
Assert ((Test-Path (Join-Path $homeDir "Update-Explainer.bat")) -and (Test-Path (Join-Path $homeDir "features.json"))) "the launcher and DB files are copied along with the script"
Assert (-not (Test-Path (Join-Path $RepoRoot "app/Update-Explainer.vbs"))) "the .vbs launcher (a classic dropper signature) is gone from the repo"
Assert ($src -notmatch 'Update-Explainer\.vbs') "the app no longer references the .vbs launcher anywhere"
Assert ((Install-StableCopy -Path $dlPs1 -StableDir $dlDir -UnstableDirs @($dlDir)) -eq $dlPs1) "the stable dir being the launched dir is a no-op (no self-copy)"

if ($PSVersionTable.Platform -eq "Win32NT") {
    Register-UninstallEntry -AppPath $stableExe
    $entry = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Windows-Update-Explainer" -ErrorAction SilentlyContinue
    Assert ($null -ne $entry -and $entry.DisplayName -eq "Windows Update Explainer" -and $entry.DisplayVersion -eq "2.6.0") "Apps-installed entry roundtrip via HKCU"
    Assert ($entry.UninstallString -eq ('"' + $stableExe + '" -Uninstall')) "the Settings uninstall button runs the app with -Uninstall"
    Assert ((Clear-UninstallEntry)) "the Apps-installed entry is removed"
    Assert ($null -eq (Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Windows-Update-Explainer" -ErrorAction SilentlyContinue)) "the uninstall key is gone after clear"
} else {
    Assert (-not (Test-RegistryProvider)) "registry helpers are safe no-ops off Windows (covered by the windows-latest job)"
    [void](Register-UninstallEntry -AppPath 'C:\fake\Windows-Update-Explainer.exe')
    Assert (-not (Clear-UninstallEntry)) "clearing a missing entry reports nothing removed"
}

Write-Host "== 6e1. KB detection from Windows Update history + Get-HotFix =="
$histList = @(
    [pscustomobject]@{ Id = "KB5000001"; InstalledOn = "2026-10-01" }
    [pscustomobject]@{ Id = "KB5000003"; InstalledOn = "" }
)
$hfList = @(
    [pscustomobject]@{ Id = "KB5000001"; InstalledOn = "2026-09-01" }
    [pscustomobject]@{ Id = "KB5000002"; InstalledOn = "2026-08-15" }
    [pscustomobject]@{ Id = "KB5000003"; InstalledOn = "2026-07-20" }
)
$mergedKbs = Merge-KbLists -HistoryList $histList -HotfixList $hfList
Assert ($mergedKbs.Count -eq 3) "union of history + Get-HotFix deduplicates KB ids"
Assert ($mergedKbs[0].Id -eq "KB5000003" -and $mergedKbs[1].Id -eq "KB5000002" -and $mergedKbs[2].Id -eq "KB5000001") "merged KB list sorted newest id first"
Assert ($mergedKbs[2].InstalledOn -eq "2026-10-01") "history install date wins over Get-HotFix date"
Assert ($mergedKbs[0].InstalledOn -eq "2026-07-20") "Get-HotFix date fills an empty history date"
$mergedEvil = Merge-KbLists -HistoryList @([pscustomobject]@{ Id = 'KB<script>'; InstalledOn = "" }) -HotfixList @()
Assert ($mergedEvil.Count -eq 0) "non-KB ids never enter the merged list"
Assert ($src -match 'Microsoft\.Update\.Session') "KB detection queries the Windows Update history (COM)"
Assert ($src -match 'ResultCode -ne 2') "WU history only counts succeeded installs (ResultCode 2/3)"
$live = Get-InstalledKbs
if ($PSVersionTable.Platform -eq "Win32NT") {
    Assert ($null -ne $live) "Get-InstalledKbs returns without error on Windows"
} else {
    Assert (@($live).Count -eq 0) "Get-InstalledKbs degrades to an empty list when both sources are unavailable"
}

Write-Host "== 6e2. Defender and .NET updates are skipped on purpose =="
Assert (Test-ExcludedUpdateTitle -Title "Security Intelligence Update for Microsoft Defender Antivirus - KB2267602 (Version 1.401.123.0)") "Defender security-intelligence update title is excluded"
Assert (Test-ExcludedUpdateTitle -Title "Definition Update for Microsoft Defender Antivirus - KB2267602") "Defender definition update title is excluded"
Assert (Test-ExcludedUpdateTitle -Title "Platform Update for Microsoft Defender Antivirus (KB4052623)") "Defender platform update title is excluded"
Assert (Test-ExcludedUpdateTitle -Title "2026-11 Cumulative Update for Microsoft Windows Server... for .NET Framework 3.5 and 4.8.1 for Windows 11 (KB5032078)") ".NET Framework rollup title is excluded"
Assert (Test-ExcludedUpdateTitle -Title "Security Update for Microsoft .NET 8.0.12 for Windows 11 x64 (KB5033330)") "modern .NET servicing title is excluded"
Assert (-not (Test-ExcludedUpdateTitle -Title "2026-11 Cumulative Update for Windows 11 Version 26H2 for x64-based Systems (KB5132061)")) "a Windows cumulative update is kept"
Assert (-not (Test-ExcludedUpdateTitle -Title "Servicing Stack Update for Windows 11 Version 26H2 (KB5034441)")) "a servicing stack update is kept"
Assert (-not (Test-ExcludedUpdateTitle -Title "")) "an empty title is never excluded"
$histEx = @(
    [pscustomobject]@{ Id = "KB2267602"; InstalledOn = "2026-11-29"; Title = "Definition Update for Microsoft Defender Antivirus - KB2267602" }
    [pscustomobject]@{ Id = "KB5032078"; InstalledOn = "2026-11-12"; Title = "2026-11 Cumulative Update for .NET Framework 3.5 and 4.8.1 for Windows 11 (KB5032078)" }
    [pscustomobject]@{ Id = "KB5132061"; InstalledOn = "2026-11-10"; Title = "2026-11 Cumulative Update for Windows 11 Version 26H2 for x64-based Systems (KB5132061)" }
)
$excludedIds = Get-ExcludedKbIds -HistoryList $histEx
Assert ($excludedIds.Count -eq 2 -and $excludedIds -contains "KB2267602" -and $excludedIds -contains "KB5032078" -and $excludedIds -notcontains "KB5132061") "Get-ExcludedKbIds collects the Defender/.NET ids only, deduplicated"
Assert ((Get-ExcludedKbIds -HistoryList @([pscustomobject]@{ Id = "KB5132061"; InstalledOn = "" })).Count -eq 0) "a history entry without a title is never excluded"
$mergedEx = Merge-KbLists -HistoryList $histEx -HotfixList @(
    [pscustomobject]@{ Id = "KB2267602"; InstalledOn = "2026-11-29" }
    [pscustomobject]@{ Id = "KB5032078"; InstalledOn = "2026-11-12" }
)
$visibleEx = @($mergedEx | Where-Object { $excludedIds -notcontains $_.Id })
Assert ($visibleEx.Count -eq 1 -and $visibleEx[0].Id -eq "KB5132061") "a Defender/.NET KB re-appearing from Get-HotFix is filtered out of the merged list too"
Assert ($src -match [regex]::Escape('Get-ExcludedKbIds -HistoryList $history')) "Get-InstalledKbs applies the Defender/.NET exclusion to the merged list"

Write-Host "== 6e. Remote DB candidate validation =="
$goodJson = '{"meta":{"updatedAt":"2026-01-02T03:04:05Z"},"updates":{"KB5127648":{"build":"26100.9711","date":"2026-10","cards":[],"knownIssues":[]}}}'
Assert (Test-RemoteDb -RawJson $goodJson -Candidate ($goodJson | ConvertFrom-Json)) "valid remote DB accepted"
$badStamp = '{"meta":{"updatedAt":"2026-01-02"},"updates":{}}'
Assert (-not (Test-RemoteDb -RawJson $badStamp -Candidate ($badStamp | ConvertFrom-Json))) "non-ISO updatedAt rejected"
$badKey = '{"meta":{"updatedAt":"2026-01-02T03:04:05Z"},"updates":{"evil":{}}}'
Assert (-not (Test-RemoteDb -RawJson $badKey -Candidate ($badKey | ConvertFrom-Json))) "non-KB update key rejected"
$bigJson = '{"meta":{},"updates":{}}' + (" " * 300001)
Assert (-not (Test-RemoteDb -RawJson $bigJson -Candidate ($bigJson | ConvertFrom-Json))) "oversized remote DB rejected"
$nonAscii = '{"meta":{"updatedAt":"2026-01-02T03:04:05Z"},"updates":{"KB1":{"build":"caf' + [char]0xE9 + '","cards":[],"knownIssues":[],"date":"2026-01"}}}'
Assert (-not (Test-RemoteDb -RawJson $nonAscii -Candidate ($nonAscii | ConvertFrom-Json))) "non-ASCII remote DB rejected"

Write-Host "== 6f. Ack report-id binding (accepts the last few reports issued on this PC) =="
if ($PSVersionTable.Platform -eq "Win32NT") {
    Write-State -OsInfo $osInfo -AcknowledgedKbs @("KB5127648") -RemoteDbStamp "" -LastReportId "0123456789ab" -StartupRegistered $false
    $rcGood = Invoke-Ack -Payload 'wue-ack://ack/0123456789ab?kbs=KB5127648' -NoPopups
    Assert ($rcGood -eq 0) "ack accepted when the report id matches state.lastReportId (legacy single-id state)"
    $rcBad = Invoke-Ack -Payload 'wue-ack://ack/ffffffffffff?kbs=KB5127648' -NoPopups
    Assert ($rcBad -eq 1) "ack with a foreign report id is rejected"
    Write-State -OsInfo $osInfo -AcknowledgedKbs @("KB5127648") -RemoteDbStamp "" -LastReportId "0123456789ab" -StartupRegistered $false -RecentReportIds @("aaaabbbbcccc", "0123456789ab")
    $rcRecent = Invoke-Ack -Payload 'wue-ack://ack/aaaabbbbcccc?kbs=KB5127648' -NoPopups
    Assert ($rcRecent -eq 0) "ack accepted for any of the recently issued report ids (concurrent/double launch)"
    $rcOld = Invoke-Ack -Payload 'wue-ack://ack/111122223333?kbs=KB5127648' -NoPopups
    Assert ($rcOld -eq 1) "ack with a report id outside the recent list is rejected"
    Write-Config -Config ([pscustomobject]@{ ackMode = "auto"; ackSeconds = 30 })
    $rcCfgGood = Invoke-Ack -Payload 'wue-ack://config/aaaabbbbcccc?mode=manual&secs=45' -NoPopups
    Assert ($rcCfgGood -eq 0) "config payload accepted when the report id is in the recent list"
    $cfgAfter = Read-Config
    Assert ($cfgAfter.ackMode -eq "manual" -and $cfgAfter.ackSeconds -eq 45) "config payload from a valid report page changes the ack settings"
    $rcCfgBad = Invoke-Ack -Payload 'wue-ack://config/111122223333?mode=auto&secs=3' -NoPopups
    Assert ($rcCfgBad -eq 1) "config payload with a foreign report id (e.g. from a malicious page) is rejected"
    $cfgAfterBad = Read-Config
    Assert ($cfgAfterBad.ackMode -eq "manual" -and $cfgAfterBad.ackSeconds -eq 45) "a rejected config payload leaves the ack settings unchanged"
    $rcCfgNoId = Invoke-Ack -Payload 'wue-ack://config?mode=auto&secs=3' -NoPopups
    Assert ($rcCfgNoId -eq 1) "legacy config payload without a report id is rejected"
    $rcDataOnly = Invoke-Ack -Payload 'wue-ack://config/0123456789ab?mode=auto&secs=30' -NoPopups
    Assert ($rcDataOnly -eq 0) "config payload accepted for the current report id (lastReportId)"
    Assert ($src -match '\[switch\]\$NoPopups') "programmatic ack callers can suppress the feedback popups"
    Assert (-not (Test-Path ($StatePath + ".tmp"))) "atomic state write leaves no temp file behind"
    $stateAfter = Get-Content -Raw -Path $StatePath -Encoding UTF8 | ConvertFrom-Json
    Assert ($stateAfter.lastReportId -eq "0123456789ab") "state keeps the report id after a bound ack"
    Assert (@($stateAfter.recentReportIds).Count -eq 2) "state keeps the recent report id list"
} else {
    Write-Host "SKIP  report-id binding test needs Windows APIs (covered by the windows-latest test job)"
}

Write-Host "== 6g. Upgrade + uninstall lifecycle =="
Assert ($src -match '\[switch\]\$Uninstall') "CLI exposes -Uninstall"
Assert ($src -match [regex]::Escape('$InstallRegPath = "HKCU:\Software\Windows-Update-Explainer"')) "install record registry path defined"
Assert ($src -match 'function Invoke-UpgradeCleanup') "upgrade cleanup function exists"
Assert ($src -match 'function Get-InstallRecord') "install record reader exists"
Assert ($src -match 'function Get-RegisteredTaskPath') "registered task path reader exists (upgrades from versions without an install record)"
Assert ($src -match '\[void\]\(Invoke-UpgradeCleanup\)') "every normal run checks for and retires a previous install"
Assert ($src -match 'Move-UpgradeHistory -OldWorkDir \$oldWorkDir -NewWorkDir \$WorkDir') "upgrade migrates history to the new work folder"
Assert ($src -match 'Remove-OldAppFile -Path \$oldPath') "upgrade deletes the previous version's files"
Assert ($src -notmatch 'delete the folder to remove the app completely') "uninstall no longer leaves the app files behind"
Assert ($src -match 'function Remove-AppFiles') "uninstall removes the app files themselves"
Assert ($src -match 'Clear-InstallRecord') "uninstall clears the install record"

$OldDir = Join-Path $TestDir ("old-" + [guid]::NewGuid().ToString("N"))
$NewDir = Join-Path $TestDir ("new-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $OldDir | Out-Null
New-Item -ItemType Directory -Path $NewDir | Out-Null
Set-Content -Path (Join-Path $OldDir "state.json") -Value '{"acknowledgedKbs":["KB5127648"]}' -Encoding UTF8
Set-Content -Path (Join-Path $OldDir "config.json") -Value '{"ackMode":"manual","ackSeconds":45}' -Encoding UTF8
Set-Content -Path (Join-Path $OldDir "features.remote.json") -Value '{}' -Encoding UTF8
Set-Content -Path (Join-Path $OldDir "explainer.log") -Value @("old line 1", "old line 2") -Encoding UTF8
Set-Content -Path (Join-Path $OldDir "report.html") -Value '<html>stale</html>' -Encoding UTF8
Set-Content -Path (Join-Path $NewDir "explainer.log") -Value "new line" -Encoding UTF8
$moved = Move-UpgradeHistory -OldWorkDir $OldDir -NewWorkDir $NewDir
Assert (@($moved).Count -eq 4 -and $moved -contains "state.json" -and $moved -contains "explainer.log") "upgrade migrates state, config, remote DB cache and log"
Assert ((Get-Content -Raw (Join-Path $NewDir "state.json")) -match 'KB5127648') "acknowledgment history survives the upgrade"
$newLog = (Get-Content -Path $LogPath) -join "|"
Assert ($newLog -match 'old line 1' -and $newLog -match 'old line 2') "old log lines are merged into the app log"
Assert (-not (Test-Path (Join-Path $OldDir "explainer.log"))) "old log file removed after merging"
Assert (-not (Test-Path (Join-Path $OldDir "state.json")) -and -not (Test-Path (Join-Path $OldDir "report.html"))) "old work folder left with no generated files"
Set-Content -Path (Join-Path $OldDir "config.json") -Value '{"ackMode":"auto","ackSeconds":30}' -Encoding UTF8
$moved2 = @(Move-UpgradeHistory -OldWorkDir $OldDir -NewWorkDir $NewDir)
Assert ($moved2.Count -eq 0 -and -not (Test-Path (Join-Path $OldDir "config.json"))) "a leftover old file is removed instead of overwritten when the new location already has one"
Set-Content -Path (Join-Path $NewDir "state.json") -Value '{"acknowledgedKbs":["KB1"]}' -Encoding UTF8
Assert (@(Move-UpgradeHistory -OldWorkDir $NewDir -NewWorkDir $NewDir).Count -eq 0) "no migration happens when old and new work folders are the same"

Write-Host "== 6h. Work folder defaults to the app data dir (no files next to the EXE) =="
Assert ((Get-DefaultWorkDir) -like "*Windows-Update-Explainer") "default work folder is the LocalApplicationData app data dir"
Assert ($src -match [regex]::Escape('Get-WorkDir -PreferredDir (Get-DefaultWorkDir) -FallbackDir $ScriptDir')) "the app data dir is preferred; the EXE folder is only a fallback"
$PrefDir = Join-Path $TestDir ("pref-" + [guid]::NewGuid().ToString("N"))
$FBDir = Join-Path $TestDir ("fb-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $FBDir | Out-Null
Assert ((Get-WorkDir -PreferredDir $PrefDir -FallbackDir $FBDir) -eq $PrefDir) "a writable preferred dir is created and used"
Assert (-not (Test-Path (Join-Path $FBDir ".write-probe"))) "the fallback folder is not even probed when the preferred dir works"
Assert ((Get-WorkDir -PreferredDir "" -FallbackDir $FBDir) -eq $FBDir) "an empty preferred dir falls through to the fallback"
Assert ((Get-WorkDir -PreferredDir "" -FallbackDir "") -ne "") "with no usable candidate a work folder path is still returned"
$LegacyDir = Join-Path $TestDir ("legacy-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $LegacyDir | Out-Null
Set-Content -Path (Join-Path $LegacyDir "state.json") -Value '{"acknowledgedKbs":["KB9"]}' -Encoding UTF8
$MigDir = Join-Path $TestDir ("mig-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $MigDir | Out-Null
$movedLegacy = @(Move-LegacyWorkFiles -OldDir $LegacyDir -NewDir $MigDir)
Assert ($movedLegacy -contains "state.json" -and (Test-Path (Join-Path $MigDir "state.json"))) "files left next to an older EXE are migrated into the work folder on the first run"
Assert (-not (Test-Path (Join-Path $LegacyDir "state.json"))) "the legacy copy is removed after migration"
$CleanDir = Join-Path $TestDir ("clean-" + [guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $CleanDir | Out-Null
Assert (@(Move-LegacyWorkFiles -OldDir $CleanDir -NewDir $NewDir).Count -eq 0) "no migration attempt when the app folder has no generated files"
Assert (@(Move-LegacyWorkFiles -OldDir "" -NewDir $NewDir).Count -eq 0) "no migration with an empty app folder path"
Assert ($src -match [regex]::Escape('Move-LegacyWorkFiles -OldDir $ScriptDir -NewDir $WorkDir')) "every run migrates legacy files out of the app folder"

if ($PSVersionTable.Platform -eq "Win32NT") {
    Write-InstallRecord -AppPath (Join-Path $TestDir "newapp.exe") -WorkDir $NewDir
    $rec = Get-InstallRecord
    Assert ($null -ne $rec -and $rec.AppPath -like "*newapp.exe" -and $rec.WorkDir -eq $NewDir) "install record roundtrip via HKCU"
    Clear-InstallRecord
    Assert ($null -eq (Get-InstallRecord)) "uninstall clears the install record"
} else {
    Assert ($null -eq (Get-InstallRecord)) "install record reader is a safe no-op without a registry"
    Write-InstallRecord -AppPath "x:\y.exe" -WorkDir "x:\wd"
    Clear-InstallRecord
    Write-Host "SKIP  registry roundtrip test needs Windows (covered by the windows-latest test job)"
}

Write-Host "== 7. Hostile DB content is escaped / URIs allowlisted =="
$evil = Get-Content -Raw -Path $BundledDbPath | ConvertFrom-Json
$evil.updates | Add-Member -MemberType NoteProperty -Name "KB9999999" -Value ([pscustomobject]@{
    build = "26300.9999"
    date = "2026-08"
    cards = @([pscustomobject]@{
        id = "evil-card"
        title = '<script>alert(1)</script>'
        summary = '"><img src=x onerror=alert(1)>'
        category = "misc"
        msSettingsUri = "javascript:alert(1)"
        sourceUrl = "javascript:alert(2)"
        gradualRollout = $false
    })
    knownIssues = @([pscustomobject]@{
        title = "<b>bold</b>"
        detail = "d"
        status = "open"
        sourceUrl = "javascript:alert(3)"
    })
}) -Force
$htmlEvil = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds @("KB9999999") -Db $evil -DbSource "remote" -State $null -ReportId "0123456789ab"
Assert ($htmlEvil -match [regex]::Escape('&lt;script&gt;alert(1)&lt;/script&gt;')) "card title HTML-escaped"
Assert ($htmlEvil -notmatch '<img src=x') "summary cannot inject tags"
Assert ($htmlEvil -notmatch 'href="javascript:') "no javascript: hrefs rendered"
Assert ($htmlEvil -notmatch 'msSettingsUri') "evil msSettingsUri dropped"
Assert ($htmlEvil -match [regex]::Escape('&lt;b&gt;bold&lt;/b&gt;')) "known-issue title escaped"
$evil.meta | Add-Member -MemberType NoteProperty -Name "latestAppVersion" -Value "999.0.0" -Force
$evil.meta | Add-Member -MemberType NoteProperty -Name "downloadUrl" -Value "https://evil.example/payload.exe" -Force
$evil.meta | Add-Member -MemberType NoteProperty -Name "changelog" -Value "evil changelog" -Force
$htmlEvilUpd = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds @("KB9999999") -Db $evil -DbSource "remote" -State $null -ReportId "0123456789ab"
Assert ($htmlEvilUpd -notmatch 'evil\.example') "the update banner drops a downloadUrl pointing outside the project repo"
Assert ($htmlEvilUpd -match 'New version available') "the update banner still renders without the foreign download link"

Write-Host "== 8. Embedded-DB marker present for Build-Exe.ps1 =="
Assert ($src -match [regex]::Escape('$EmbeddedDbBase64 = ""')) "embedded DB marker line exists for packaging"

Write-Host ""
if ($failures.Count -gt 0) {
    Write-Host ("FAILED: " + $failures.Count + " check(s)") -ForegroundColor Red
    $failures | ForEach-Object { Write-Host (" - " + $_) }
    Remove-Item -Path $TestDir -Recurse -Force -ErrorAction SilentlyContinue
    exit 1
}
Write-Host "All checks passed. Sample report: $TestDir/report.html"
exit 0
