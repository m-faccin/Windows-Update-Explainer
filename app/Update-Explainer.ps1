param(
    [switch]$Force,
    [switch]$Quiet,
    [switch]$RefreshDb
)

$AppVersion = "1.1.0"
$FeatureDbUrl = "https://raw.githubusercontent.com/m-faccin/WIndows-Update-Explainer_DB/main/features.json"
$DbRefreshTimeoutSec = 8
$MaxKbsInReport = 30

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
if (-not $ScriptDir) { $ScriptDir = (Get-Location).Path }
$BundledDbPath = Join-Path $ScriptDir "features.json"
$RemoteDbCachePath = Join-Path $ScriptDir "features.remote.json"
$StatePath = Join-Path $ScriptDir "state.json"
$LogPath = Join-Path $ScriptDir "explainer.log"
$ReportPath = Join-Path $ScriptDir "report.html"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $Message
    try { Add-Content -Path $LogPath -Value $line -Encoding UTF8 } catch { }
    Write-Host $line
}

function Show-ErrorPopup {
    param([string]$Message)
    if ($Quiet) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show($Message, "Windows Update Explainer - error", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        Write-Host "Could not show error popup: $Message"
    }
}

function ConvertTo-SafeArray {
    param($Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function Get-OsInfo {
    $cv = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion" -ErrorAction SilentlyContinue
    $build = ""
    $ubr = 0
    $display = ""
    $edition = ""
    if ($cv) {
        if ($cv.PSObject.Properties["CurrentBuild"]) { $build = [string]$cv.CurrentBuild }
        if ($cv.PSObject.Properties["UBR"]) { try { $ubr = [int]$cv.UBR } catch { $ubr = 0 } }
        if ($cv.PSObject.Properties["DisplayVersion"]) { $display = [string]$cv.DisplayVersion }
        if (-not $display -and $cv.PSObject.Properties["ReleaseId"]) { $display = [string]$cv.ReleaseId }
        if ($cv.PSObject.Properties["EditionID"]) { $edition = [string]$cv.EditionID }
    }
    $isWin11 = $false
    if ($build -match '^\d+$') {
        if ([int]$build -ge 22000) { $isWin11 = $true }
    }
    $insider = $false
    try {
        $sh = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\WindowsSelfHost\Applicability" -ErrorAction SilentlyContinue
        if ($sh -and $sh.PSObject.Properties["ContentType"] -and $sh.ContentType) { $insider = $true }
    } catch { }
    [pscustomobject]@{
        DisplayVersion = $display
        Build = $build
        UBR = $ubr
        FullBuild = ("{0}.{1}" -f $build, $ubr)
        Edition = $edition
        IsWindows11 = $isWin11
        IsInsider = $insider
    }
}

function Get-InstalledKbs {
    $list = @()
    try {
        $hotfixes = Get-HotFix -ErrorAction Stop | Where-Object { $_.HotFixID -match '^KB\d+$' }
        $hotfixes = $hotfixes | Sort-Object -Property @{ Expression = { [int]($_.HotFixID -replace '^KB', '') } } -Descending
        foreach ($h in $hotfixes) {
            $installed = ""
            if ($h.InstalledOn) { $installed = ([datetime]$h.InstalledOn).ToString("yyyy-MM-dd") }
            $list += [pscustomobject]@{ Id = ([string]$h.HotFixID).ToUpperInvariant(); InstalledOn = $installed }
        }
    } catch {
        Write-Log -Message ("Get-HotFix failed: " + $_.Exception.Message) -Level "WARN"
    }
    return $list
}

function Read-State {
    if (Test-Path $StatePath) {
        try {
            return (Get-Content -Raw -Path $StatePath -Encoding UTF8 | ConvertFrom-Json)
        } catch {
            Write-Log -Message ("State file unreadable, treating as first run: " + $_.Exception.Message) -Level "WARN"
        }
    }
    return $null
}

function Get-FeatureDb {
    $db = $null
    $source = "bundled"
    $wantDownload = ($FeatureDbUrl -ne "") -and ($RefreshDb -or -not (Test-Path $RemoteDbCachePath))
    if ($wantDownload) {
        try {
            Write-Log -Message ("Downloading feature DB from " + $FeatureDbUrl + " (timeout " + $DbRefreshTimeoutSec + "s)")
            $raw = Invoke-WebRequest -Uri $FeatureDbUrl -TimeoutSec $DbRefreshTimeoutSec -UseBasicParsing -ErrorAction Stop
            $candidate = $raw.Content | ConvertFrom-Json -ErrorAction Stop
            if ($candidate -and $candidate.PSObject.Properties["meta"] -and $candidate.meta -and $candidate.PSObject.Properties["updates"] -and $candidate.updates) {
                Set-Content -Path $RemoteDbCachePath -Value $raw.Content -Encoding UTF8
                $db = $candidate
                $source = "remote"
                Write-Log -Message "Remote feature DB downloaded and cached"
            } else {
                Write-Log -Message "Remote DB missing meta/updates; using bundled copy" -Level "WARN"
            }
        } catch {
            Write-Log -Message ("DB refresh failed (" + $_.Exception.Message + "); using bundled copy") -Level "WARN"
        }
    }
    if (-not $db -and $FeatureDbUrl -ne "" -and (Test-Path $RemoteDbCachePath)) {
        try {
            $db = Get-Content -Raw -Path $RemoteDbCachePath -Encoding UTF8 | ConvertFrom-Json
            if ($db -and $db.PSObject.Properties["meta"] -and $db.meta -and $db.PSObject.Properties["updates"]) {
                $source = "remote-cache"
            } else {
                $db = $null
            }
        } catch {
            Write-Log -Message "Cached remote DB unreadable; using bundled copy" -Level "WARN"
            $db = $null
        }
    }
    if (-not $db) {
        if (-not (Test-Path $BundledDbPath)) {
            throw ("Bundled feature database not found: " + $BundledDbPath)
        }
        $db = Get-Content -Raw -Path $BundledDbPath -Encoding UTF8 | ConvertFrom-Json
        $source = "bundled"
    }
    return [pscustomobject]@{ Db = $db; Source = $source }
}

function Esc {
    param([string]$Text)
    if ($null -eq $Text) { return "" }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function Get-CardProperty {
    param($Card, [string]$Name)
    if ($null -eq $Card) { return $null }
    $p = $Card.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function Render-CardHtml {
    param($Card, [System.Text.StringBuilder]$Sb)
    $title = Esc ([string](Get-CardProperty $Card "title"))
    $summary = Esc ([string](Get-CardProperty $Card "summary"))
    $category = Esc ([string](Get-CardProperty $Card "category"))
    $uri = Get-CardProperty $Card "msSettingsUri"
    $source = Get-CardProperty $Card "sourceUrl"
    $gradual = (Get-CardProperty $Card "gradualRollout") -eq $true
    [void]$Sb.AppendLine('<div class="card">')
    [void]$Sb.AppendLine(('<div class="card-head"><span class="cat">{0}</span><h3>{1}</h3></div>') -f $category, $title)
    [void]$Sb.AppendLine(('<p>{0}</p>') -f $summary)
    if ($gradual) {
        [void]$Sb.AppendLine('<span class="badge">May not be visible on your device yet (gradual rollout)</span>')
    }
    [void]$Sb.AppendLine('<div class="card-links">')
    if ($uri -and ([string]$uri).Trim() -ne "") {
        [void]$Sb.AppendLine(('<a class="btn" href="{0}">Open Settings</a>') -f (Esc ([string]$uri)))
    }
    if ($source -and ([string]$source).Trim() -ne "") {
        [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener">Source</a>') -f (Esc ([string]$source)))
    }
    [void]$Sb.AppendLine('</div>')
    [void]$Sb.AppendLine('</div>')
}

function Render-StubCardHtml {
    param([string]$KbId, [System.Text.StringBuilder]$Sb)
    $kbPage = "https://support.microsoft.com/help/" + $KbId
    $winCentralSearch = "https://thewincentral.com/?s=" + $KbId
    [void]$Sb.AppendLine('<div class="card stub">')
    [void]$Sb.AppendLine(('<div class="card-head"><span class="cat">pending</span><h3>{0} - explanations pending</h3></div>') -f (Esc $KbId))
    [void]$Sb.AppendLine('<p>No curated explanation is available for this update yet. Use the links below: Microsoft''s official KB page, a WinCentral search for this KB, or Windows Update itself.</p>')
    [void]$Sb.AppendLine('<div class="card-links">')
    [void]$Sb.AppendLine(('<a class="btn" href="ms-settings:windowsupdate">Open Windows Update</a>') )
    [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener">Microsoft KB page</a>') -f (Esc $kbPage))
    [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener">WinCentral search</a>') -f (Esc $winCentralSearch))
    [void]$Sb.AppendLine('</div>')
    [void]$Sb.AppendLine('</div>')
}

function Render-KnownIssueHtml {
    param($Issue, [System.Text.StringBuilder]$Sb)
    $title = Esc ([string](Get-CardProperty $Issue "title"))
    $detail = Esc ([string](Get-CardProperty $Issue "detail"))
    $status = Esc ([string](Get-CardProperty $Issue "status"))
    $source = Get-CardProperty $Issue "sourceUrl"
    if ($status -eq "") { $status = "open" }
    [void]$Sb.AppendLine(('<div class="issue issue-{0}">') -f $status.ToLowerInvariant())
    [void]$Sb.AppendLine(('<strong>{0}</strong> <span class="status">[{1}]</span>') -f $title, $status)
    [void]$Sb.AppendLine(('<p>{0}</p>') -f $detail)
    if ($source -and ([string]$source).Trim() -ne "") {
        [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener">Source</a>') -f (Esc ([string]$source)))
    }
    [void]$Sb.AppendLine('</div>')
}

function New-ReportHtml {
    param($OsInfo, $KbList, $NewKbIds, $Db, [string]$DbSource, $State)
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="en">')
    [void]$sb.AppendLine('<head>')
    [void]$sb.AppendLine('<meta charset="utf-8">')
    [void]$sb.AppendLine('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$sb.AppendLine('<title>Windows Update Explainer report</title>')
    [void]$sb.AppendLine(@'
<style>
:root { color-scheme: light dark; }
body { font-family: "Segoe UI", system-ui, sans-serif; margin: 0; background: #f3f4f6; color: #1f2937; }
.wrap { max-width: 860px; margin: 0 auto; padding: 24px 16px 48px; }
header { background: #0f3d6e; color: #fff; padding: 20px 24px; border-radius: 12px; }
header h1 { margin: 0 0 6px; font-size: 22px; }
header p { margin: 2px 0; font-size: 13px; opacity: 0.92; }
.notice { background: #fff7ed; border: 1px solid #fdba74; color: #7c2d12; border-radius: 10px; padding: 12px 16px; margin: 16px 0; font-size: 14px; }
.update-card { background: #ecfdf5; border: 1px solid #6ee7b7; color: #064e3b; border-radius: 10px; padding: 14px 18px; margin: 16px 0; }
.update-card h2 { margin: 0 0 6px; font-size: 17px; }
.update-card p { margin: 4px 0; font-size: 14px; }
.update-card a.btn { background: #047857; }
section { margin-top: 26px; }
h2.sec { font-size: 18px; border-bottom: 2px solid #0f3d6e; padding-bottom: 6px; }
.kb { background: #fff; border: 1px solid #e5e7eb; border-radius: 12px; padding: 16px 18px; margin: 14px 0; }
.kb h2 { margin: 0 0 4px; font-size: 17px; }
.kbmeta { font-size: 12px; color: #6b7280; font-weight: normal; }
.newbadge { background: #2563eb; color: #fff; font-size: 11px; border-radius: 999px; padding: 2px 8px; margin-left: 8px; vertical-align: middle; }
.card { border: 1px solid #e5e7eb; border-radius: 10px; padding: 12px 14px; margin: 10px 0; background: #fbfbfd; }
.card.stub { background: #fffbeb; border-style: dashed; }
.card-head { display: flex; align-items: center; gap: 10px; }
.card-head h3 { margin: 0; font-size: 15px; }
.cat { background: #e0e7ff; color: #3730a3; font-size: 11px; border-radius: 999px; padding: 2px 8px; text-transform: uppercase; letter-spacing: 0.04em; }
.card p { font-size: 14px; line-height: 1.45; margin: 8px 0; }
.badge { display: inline-block; background: #fef3c7; color: #92400e; border: 1px solid #fcd34d; font-size: 12px; border-radius: 999px; padding: 2px 10px; margin-bottom: 6px; }
.card-links { margin-top: 6px; display: flex; gap: 12px; align-items: center; flex-wrap: wrap; }
.btn { background: #0f3d6e; color: #fff; text-decoration: none; font-size: 13px; border-radius: 8px; padding: 6px 12px; display: inline-block; }
.btn:hover { background: #155a9e; }
.srclink { font-size: 13px; color: #2563eb; }
.issue { border-left: 4px solid #f59e0b; background: #fffbeb; border-radius: 6px; padding: 10px 14px; margin: 10px 0; font-size: 14px; }
.issue p { margin: 6px 0; }
.issue-resolved { border-left-color: #10b981; background: #ecfdf5; }
.issue-mitigated { border-left-color: #f59e0b; }
.issue-open { border-left-color: #ef4444; background: #fef2f2; }
.status { font-size: 11px; text-transform: uppercase; color: #6b7280; }
footer { margin-top: 28px; font-size: 12px; color: #6b7280; border-top: 1px solid #e5e7eb; padding-top: 12px; }
</style>
'@)
    [void]$sb.AppendLine('</head>')
    [void]$sb.AppendLine('<body>')
    [void]$sb.AppendLine('<div class="wrap">')
    [void]$sb.AppendLine('<header>')
    [void]$sb.AppendLine(('<h1>Windows Update Explainer <span style="font-size:13px;font-weight:normal">v{0}</span></h1>') -f $AppVersion)
    [void]$sb.AppendLine(('<p>Report generated: {0}</p>') -f (Esc (Get-Date -Format "yyyy-MM-dd HH:mm:ss")))
    $osLine = "Windows 11, version " + $OsInfo.DisplayVersion + " - Build " + $OsInfo.FullBuild
    if ($OsInfo.Edition) { $osLine = $osLine + " (" + $OsInfo.Edition + ")" }
    [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $osLine))
    if ($DbSource -eq "bundled") {
        [void]$sb.AppendLine('<p>Feature database: bundled copy (fully offline)</p>')
    } else {
        [void]$sb.AppendLine(('<p>Feature database: refreshed copy (' + $DbSource + ')</p>'))
    }
    if ($Db -and $Db.PSObject.Properties["meta"] -and $Db.meta) {
        $updatedAt = [string](Get-CardProperty $Db.meta "updatedAt")
        if ($updatedAt -ne "") {
            $updatedDisplay = $updatedAt
            if ($updatedAt -match '^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})Z$') {
                $updatedDisplay = $Matches[1] + " " + $Matches[2] + " UTC"
            }
            [void]$sb.AppendLine(('<p>Feature DB last updated: ' + (Esc $updatedDisplay) + '</p>'))
        }
    }
    [void]$sb.AppendLine('<p>This report was generated entirely on this PC. No data was sent anywhere and no AI service was used.</p>')
    [void]$sb.AppendLine('</header>')

    if (-not $OsInfo.IsWindows11) {
        [void]$sb.AppendLine(('<div class="notice"><strong>Heads up:</strong> this tool targets the Windows 11 stable channel only. Detected build ' + (Esc $OsInfo.FullBuild) + '. The report below is still generated, but content is curated for Windows 11.</div>'))
    } elseif ($OsInfo.IsInsider) {
        [void]$sb.AppendLine('<div class="notice"><strong>Heads up:</strong> this PC appears to be on a Windows Insider build. This tool curates the Windows 11 stable channel only.</div>')
    }

    if ($Db -and $Db.PSObject.Properties["meta"] -and $Db.meta) {
        $latest = [string](Get-CardProperty $Db.meta "latestAppVersion")
        $dl = [string](Get-CardProperty $Db.meta "downloadUrl")
        $cl = [string](Get-CardProperty $Db.meta "changelog")
        $showUpdate = $false
        try {
            if ($latest -ne "" -and ([version]$latest -gt [version]$AppVersion)) { $showUpdate = $true }
        } catch {
            Write-Log -Message "Could not compare app versions" -Level "WARN"
        }
        if ($showUpdate) {
            [void]$sb.AppendLine('<div class="update-card">')
            [void]$sb.AppendLine(('<h2>New version available: v{0}</h2>') -f (Esc $latest))
            if ($cl -ne "") { [void]$sb.AppendLine(('<p>Changelog: {0}</p>') -f (Esc $cl)) }
            if ($dl -ne "") {
                [void]$sb.AppendLine(('<p><a class="btn" href="{0}" target="_blank" rel="noopener">Download v{1}</a></p>') -f (Esc $dl), (Esc $latest))
            } else {
                [void]$sb.AppendLine('<p>Download it from the project repository releases page.</p>')
            }
            [void]$sb.AppendLine('</div>')
        }
    }

    if ($null -eq $State) {
        [void]$sb.AppendLine('<div class="notice">First run on this PC: all recent updates are listed below.</div>')
    } elseif ($NewKbIds.Count -gt 0) {
        [void]$sb.AppendLine(('<div class="notice"><strong>New since last run:</strong> ' + (Esc ($NewKbIds -join ", "))) + '</div>')
    } else {
        [void]$sb.AppendLine('<div class="notice">No new updates since the last run.</div>')
    }

    if ($Db.PSObject.Properties["versions"] -and $Db.versions -and $OsInfo.DisplayVersion -ne "") {
        $vProp = $Db.versions.PSObject.Properties[$OsInfo.DisplayVersion]
        if ($vProp) {
            $ver = $vProp.Value
            $vName = [string](Get-CardProperty $ver "name")
            $vNotes = [string](Get-CardProperty $ver "notes")
            if ($OsInfo.DisplayVersion -match '^\d{2}H2$') {
                [void]$sb.AppendLine('<section>')
                [void]$sb.AppendLine(('<h2 class="sec">{0} - what became available</h2>') -f (Esc $vName))
                [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $vNotes))
                [void]$sb.AppendLine('<p><em>Annual releases like this one arrive as a small enablement package: the list below shows what was switched on, not a build-by-build diff.</em></p>')
            } else {
                [void]$sb.AppendLine('<section>')
                [void]$sb.AppendLine(('<h2 class="sec">{0}</h2>') -f (Esc $vName))
                [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $vNotes))
            }
            foreach ($card in (ConvertTo-SafeArray (Get-CardProperty $ver "cards"))) {
                if ($card) { Render-CardHtml -Card $card -Sb $sb }
            }
            [void]$sb.AppendLine('</section>')
        }
    }

    [void]$sb.AppendLine('<section>')
    [void]$sb.AppendLine('<h2 class="sec">Known issues on this PC</h2>')
    $anyIssue = $false
    foreach ($kb in $KbList) {
        if ($Db.PSObject.Properties["updates"] -and $Db.updates) {
            $uProp = $Db.updates.PSObject.Properties[$kb.Id]
            if ($uProp) {
                foreach ($issue in (ConvertTo-SafeArray (Get-CardProperty $uProp.Value "knownIssues"))) {
                    if ($issue) {
                        $anyIssue = $true
                        Render-KnownIssueHtml -Issue $issue -Sb $sb
                    }
                }
            }
        }
    }
    if (-not $anyIssue) {
        [void]$sb.AppendLine('<p>No known issues recorded for the updates installed on this PC.</p>')
    }
    [void]$sb.AppendLine('</section>')

    [void]$sb.AppendLine('<section>')
    [void]$sb.AppendLine('<h2 class="sec">Installed updates</h2>')
    $count = 0
    foreach ($kb in $KbList) {
        if ($count -ge $MaxKbsInReport) { break }
        $count++
        $isNew = ($NewKbIds -contains $kb.Id)
        [void]$sb.AppendLine('<div class="kb">')
        $kbTitle = $kb.Id
        if ($kb.InstalledOn -ne "") { $kbTitle = $kbTitle + " (" + $kb.InstalledOn + ")" }
        [void]$sb.AppendLine(('<h2>{0}') -f (Esc $kbTitle))
        if ($isNew) { [void]$sb.AppendLine('<span class="newbadge">NEW</span>') }
        [void]$sb.AppendLine('</h2>')
        $rendered = $false
        if ($Db.PSObject.Properties["updates"] -and $Db.updates) {
            $uProp = $Db.updates.PSObject.Properties[$kb.Id]
            if ($uProp) {
                $upd = $uProp.Value
                $meta = ""
                $b = [string](Get-CardProperty $upd "build")
                $d = [string](Get-CardProperty $upd "date")
                $parts = @()
                if ($d -ne "") { $parts += $d }
                if ($b -ne "") { $parts += $b }
                $meta = $parts -join " - "
                if ($meta -ne "") { [void]$sb.AppendLine(('<div class="kbmeta">{0}</div>') -f (Esc $meta)) }
                foreach ($card in (ConvertTo-SafeArray (Get-CardProperty $upd "cards"))) {
                    if ($card) { Render-CardHtml -Card $card -Sb $sb; $rendered = $true }
                }
            }
        }
        if (-not $rendered) {
            Render-StubCardHtml -KbId $kb.Id -Sb $sb
        }
        [void]$sb.AppendLine('</div>')
    }
    if ($KbList.Count -gt $MaxKbsInReport) {
        [void]$sb.AppendLine(('<p class="kbmeta">Showing the ' + $MaxKbsInReport + ' most recent of ' + $KbList.Count + ' installed updates.</p>'))
    }
    [void]$sb.AppendLine('</section>')

    [void]$sb.AppendLine('<footer>')
    [void]$sb.AppendLine(('<p>Generated by Windows Update Explainer v{0} on {1}. Fully self-contained file: it works offline and contains no trackers. Log: explainer.log in the app folder.</p>') -f $AppVersion, (Esc (Get-Date -Format "yyyy-MM-dd HH:mm:ss")))
    [void]$sb.AppendLine('</footer>')
    [void]$sb.AppendLine('</div>')
    [void]$sb.AppendLine('</body>')
    [void]$sb.AppendLine('</html>')
    return $sb.ToString()
}

try {
    Write-Log -Message ("Windows Update Explainer v" + $AppVersion + " starting (Force=" + $Force + ", Quiet=" + $Quiet + ", RefreshDb=" + $RefreshDb + ")")
    $osInfo = Get-OsInfo
    Write-Log -Message ("OS: version " + $osInfo.DisplayVersion + ", build " + $osInfo.FullBuild + ", edition " + $osInfo.Edition + ", Windows11=" + $osInfo.IsWindows11 + ", Insider=" + $osInfo.IsInsider)
    $kbList = Get-InstalledKbs
    Write-Log -Message ("Detected " + $kbList.Count + " KB updates via Get-HotFix")
    $state = Read-State
    $prevKbIds = @()
    if ($state) { $prevKbIds = ConvertTo-SafeArray (Get-CardProperty $state "kbs") }
    $newKbIds = @()
    foreach ($kb in $kbList) {
        if ($prevKbIds -notcontains $kb.Id) { $newKbIds += $kb.Id }
    }
    $osChanged = $false
    if ($state) {
        $prevBuild = [string](Get-CardProperty $state "fullBuild")
        $prevDisplay = [string](Get-CardProperty $state "displayVersion")
        if ($prevBuild -ne $osInfo.FullBuild -or $prevDisplay -ne $osInfo.DisplayVersion) { $osChanged = $true }
    }
    $hasChanges = ($null -eq $state) -or $Force -or ($newKbIds.Count -gt 0) -or $osChanged
    if (-not $hasChanges) {
        Write-Log -Message "No changes since last run; nothing to regenerate (use -Force to rebuild anyway)"
        exit 0
    }
    $dbResult = Get-FeatureDb
    $db = $dbResult.Db
    Write-Log -Message ("Feature DB loaded from: " + $dbResult.Source)
    $reportHtml = New-ReportHtml -OsInfo $osInfo -KbList $kbList -NewKbIds $newKbIds -Db $db -DbSource $dbResult.Source -State $state
    Set-Content -Path $ReportPath -Value $reportHtml -Encoding UTF8
    Write-Log -Message ("Report written: " + $ReportPath + " (" + $newKbIds.Count + " new KB(s) since last run)")
    $newState = [pscustomobject]@{
        lastRun = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        displayVersion = $osInfo.DisplayVersion
        fullBuild = $osInfo.FullBuild
        kbs = @($kbList | ForEach-Object { $_.Id })
    }
    Set-Content -Path $StatePath -Value ($newState | ConvertTo-Json -Depth 8) -Encoding UTF8
    if (-not $Quiet) {
        try { Invoke-Item -Path $ReportPath } catch { try { Start-Process -FilePath $ReportPath } catch { Write-Log -Message "Could not open report automatically; open report.html manually" -Level "WARN" } }
    }
    Write-Log -Message "Done"
    exit 0
} catch {
    $msg = "Unexpected failure: " + $_.Exception.Message
    Write-Log -Message $msg -Level "ERROR"
    Show-ErrorPopup -Message $msg
    if (-not $Quiet) {
        try {
            if ($Host.Name -eq "ConsoleHost") { Read-Host "Press Enter to close this window" }
        } catch { }
    }
    exit 1
}
