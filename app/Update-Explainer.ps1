param(
    [switch]$Force,
    [switch]$Quiet,
    [switch]$RefreshDb,
    [switch]$Boot,
    [switch]$RegisterStartup,
    [string]$Ack = "",
    [string]$AckMode = "",
    [int]$AckSeconds = 0,
    [switch]$Uninstall
)

$AppVersion = "2.6.0"
$FeatureDbUrl = "https://raw.githubusercontent.com/m-faccin/Windows-Update-Explainer_DB/main/features.json"
$DbRefreshTimeoutSec = 8
$MaxKbsInReport = 30
$StartupTaskName = "Windows Update Explainer"
$InstallRegPath = "HKCU:\Software\Windows-Update-Explainer"
$UninstallRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\Windows-Update-Explainer"
# __EMBEDDED_DB_MARKER__: packaging/Build-Exe.ps1 replaces the next line with the base64 of app/features.json
$EmbeddedDbBase64 = ""

$MonthNames = @("", "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December")

$WarningPreference = "SilentlyContinue"
$InformationPreference = "SilentlyContinue"
$VerbosePreference = "SilentlyContinue"
$ProgressPreference = "SilentlyContinue"

function Write-Log {
    param([string]$Message, [string]$Level = "INFO")
    $clean = ($Message -replace "[\x00-\x1f\x7f]", " ")
    $line = "{0} [{1}] {2}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $Level, $clean
    try { Add-Content -Path $LogPath -Value $line -Encoding UTF8 } catch { }
}

function Write-FileAtomic {
    param([string]$Path, [string]$Value)
    $tmp = $Path + ".tmp"
    Set-Content -Path $tmp -Value $Value -Encoding UTF8
    Move-Item -Path $tmp -Destination $Path -Force
}

function Show-ErrorPopup {
    param([string]$Message)
    if ($Quiet -or $Boot) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show($Message, "Windows Update Explainer - error", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    } catch {
        Write-Log -Message ("Could not show error popup: " + $Message) -Level "WARN"
    }
}

function Show-InfoPopup {
    param([string]$Message)
    if ($Quiet -or $Boot) { return }
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        [void][System.Windows.Forms.MessageBox]::Show($Message, "Windows Update Explainer", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    } catch {
        Write-Log -Message ("Could not show info popup (System.Windows.Forms unavailable): " + $Message) -Level "WARN"
    }
}

function Show-ConfirmPopup {
    param([string]$Message)
    try {
        Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
        $r = [System.Windows.Forms.MessageBox]::Show($Message, "Windows Update Explainer", [System.Windows.Forms.MessageBoxButtons]::YesNo, [System.Windows.Forms.MessageBoxIcon]::Question)
        return ($r -eq [System.Windows.Forms.DialogResult]::Yes)
    } catch {
        Write-Log -Message ("Could not show the confirmation dialog (" + $_.Exception.Message + "); a headless upgrade proceeds") -Level "WARN"
        return $true
    }
}

function Test-AppDownloadUri {
    param([string]$Uri)
    if (-not (Test-SafeUri -Uri $Uri)) { return $false }
    return $Uri.Trim().StartsWith("https://github.com/m-faccin/Windows-Update-Explainer/", [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-SafeUri {
    param([string]$Uri)
    if ([string]::IsNullOrWhiteSpace($Uri)) { return $false }
    $u = $Uri.Trim()
    if ($u -match '[\x00-\x20\x7f]') { return $false }
    if ($u -match '^https://\S+$') { return $true }
    if ($u -match '^ms-settings:[a-z0-9\-]+$') { return $true }
    return $false
}

function Get-HeaderValue {
    param($Headers, [string]$Name)
    if ($null -eq $Headers) { return "" }
    try {
        $v = $Headers[$Name]
        if ($null -ne $v) {
            if ($v -is [System.Collections.IEnumerable] -and $v -isnot [string]) {
                return ((@($v) | ForEach-Object { [string]$_ }) -join ",")
            }
            return [string]$v
        }
    } catch { }
    try {
        foreach ($kv in $Headers) {
            if ($kv.Key -eq $Name) {
                $val = $kv.Value
                if ($val -is [System.Collections.IEnumerable] -and $val -isnot [string]) {
                    return ((@($val) | ForEach-Object { [string]$_ }) -join ",")
                }
                return [string]$val
            }
        }
    } catch { }
    return ""
}

function Get-RemoteDbStamp {
    param([string]$Url)
    try {
        $resp = Invoke-WebRequest -Uri $Url -Method Head -TimeoutSec $DbRefreshTimeoutSec -MaximumRedirection 2 -UseBasicParsing -ErrorAction Stop
        $etag = Get-HeaderValue -Headers $resp.Headers -Name "ETag"
        if ($etag -ne "") { return ("E:" + $etag) }
        $lm = Get-HeaderValue -Headers $resp.Headers -Name "Last-Modified"
        if ($lm -ne "") { return ("L:" + $lm) }
    } catch {
        Write-Log -Message ("DB freshness check failed (" + $_.Exception.Message + ")") -Level "WARN"
    }
    return ""
}

function ConvertTo-SafeArray {
    param($Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function Get-WorkDir {
    param([string]$PreferredDir, [string]$FallbackDir = "")
    foreach ($dir in @($PreferredDir, $FallbackDir)) {
        if ($dir -eq "") { continue }
        if (-not (Test-Path $dir)) {
            if ($dir -ne $PreferredDir) { continue }
            try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch { continue }
        }
        $probe = Join-Path $dir ".write-probe"
        try {
            Set-Content -Path $probe -Value "probe" -ErrorAction Stop
            Remove-Item -Path $probe -Force -ErrorAction SilentlyContinue
            return $dir
        } catch { }
    }
    $base = $env:TEMP
    if ($base -eq "") { $base = (Get-Location).Path }
    Write-Log -Message ("No writable work folder found; using " + $base + " for report/log/state") -Level "WARN"
    return $base
}

function Get-DefaultWorkDir {
    $base = [Environment]::GetFolderPath("LocalApplicationData")
    if ($base -eq "") { $base = $env:TEMP }
    return (Join-Path $base "Windows-Update-Explainer")
}

function Move-LegacyWorkFiles {
    param([string]$OldDir, [string]$NewDir)
    $moved = @()
    if ([string]::IsNullOrWhiteSpace($OldDir) -or [string]::IsNullOrWhiteSpace($NewDir)) { return $moved }
    if ($OldDir.TrimEnd('\') -ieq $NewDir.TrimEnd('\')) { return $moved }
    $legacyNames = @("state.json", "config.json", "features.remote.json", "explainer.log", "report.html")
    $hasLegacy = $false
    foreach ($n in $legacyNames) {
        if (Test-Path (Join-Path $OldDir $n)) { $hasLegacy = $true }
    }
    if (-not $hasLegacy) { return $moved }
    return (Move-UpgradeHistory -OldWorkDir $OldDir -NewWorkDir $NewDir)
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

function Test-ExcludedUpdateTitle {
    param([string]$Title)
    if ($Title -match 'Definition Update|Security Intelligence Update|Platform Update for Microsoft Defender|Microsoft Defender|Antimalware|Anti-malware') { return $true }
    if ($Title -match 'for \.NET|\.NET Framework|\.NET [0-9]') { return $true }
    return $false
}

function Get-ExcludedKbIds {
    param($HistoryList)
    $ids = @()
    foreach ($e in @($HistoryList)) {
        if ($null -eq $e) { continue }
        if (Test-ExcludedUpdateTitle -Title ([string]$e.Title)) { $ids += [string]$e.Id }
    }
    return @($ids | Where-Object { $_ -ne "" } | Select-Object -Unique)
}

function Get-UpdateHistoryKbs {
    $list = @()
    try {
        $session = New-Object -ComObject Microsoft.Update.Session
        $searcher = $session.CreateUpdateSearcher()
        $total = $searcher.GetTotalHistoryCount()
        if ($total -gt 1000) { $total = 1000 }
        if ($total -gt 0) {
            foreach ($e in @($searcher.QueryHistory(0, $total))) {
                if ($null -eq $e) { continue }
                if ($e.ResultCode -ne 2 -and $e.ResultCode -ne 3) { continue }
                $kb = ""
                $title = [string]$e.Title
                if ($title -match '(KB\d{6,8})') { $kb = $Matches[1].ToUpperInvariant() }
                if ($kb -eq "" -and ([string]$e.SupportUrl) -match '/kb/(\d{6,8})') { $kb = "KB" + $Matches[1] }
                if ($kb -eq "") { continue }
                $date = ""
                try { if ($e.Date) { $date = ([datetime]$e.Date).ToString("yyyy-MM-dd") } } catch { }
                $list += [pscustomobject]@{ Id = $kb; InstalledOn = $date; Title = $title }
            }
        }
    } catch {
        Write-Log -Message ("Windows Update history unavailable (" + $_.Exception.Message + "); relying on Get-HotFix") -Level "WARN"
    }
    return $list
}

function Merge-KbLists {
    param($HistoryList, $HotfixList)
    $byId = [ordered]@{}
    foreach ($kb in @($HistoryList)) {
        if ($kb -and $kb.Id -match '^KB\d+$' -and -not $byId.Contains($kb.Id)) { $byId[$kb.Id] = $kb }
    }
    foreach ($kb in @($HotfixList)) {
        if (-not ($kb -and $kb.Id -match '^KB\d+$')) { continue }
        if ($byId.Contains($kb.Id)) {
            $existing = $byId[$kb.Id]
            if ($existing.InstalledOn -eq "" -and $kb.InstalledOn -ne "") {
                $byId[$kb.Id] = [pscustomobject]@{ Id = $kb.Id; InstalledOn = $kb.InstalledOn }
            }
        } else {
            $byId[$kb.Id] = $kb
        }
    }
    return @($byId.Values | Sort-Object -Property @{ Expression = { [int]($_.Id -replace '^KB', '') } } -Descending)
}

function Get-InstalledKbs {
    $history = Get-UpdateHistoryKbs
    $hotfix = @()
    try {
        foreach ($h in @(Get-HotFix -ErrorAction Stop | Where-Object { $_.HotFixID -match '^KB\d+$' })) {
            $installed = ""
            if ($h.InstalledOn) { $installed = ([datetime]$h.InstalledOn).ToString("yyyy-MM-dd") }
            $hotfix += [pscustomobject]@{ Id = ([string]$h.HotFixID).ToUpperInvariant(); InstalledOn = $installed }
        }
    } catch {
        Write-Log -Message ("Get-HotFix unavailable (" + $_.Exception.Message + ")") -Level "WARN"
    }
    $merged = Merge-KbLists -HistoryList $history -HotfixList $hotfix
    $excluded = Get-ExcludedKbIds -HistoryList $history
    if (@($excluded).Count -gt 0) {
        $before = @($merged).Count
        $merged = @($merged | Where-Object { $excluded -notcontains $_.Id })
        Write-Log -Message ("Skipped " + ($before - @($merged).Count) + " Defender definition/platform update(s) and .NET runtime update(s) on purpose (they recur constantly, have no curated explanation and would bury the updates worth reviewing): " + ($excluded -join ", "))
    }
    Write-Log -Message ("Detected " + $merged.Count + " KB updates (" + @($history).Count + " from the Windows Update history incl. Store-serviced updates, " + @($hotfix).Count + " from Get-HotFix, duplicates merged, Defender/.NET updates skipped)")
    return $merged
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

function Write-State {
    param($OsInfo, $AcknowledgedKbs, [string]$RemoteDbStamp, [string]$LastReportId, [bool]$StartupRegistered, $RecentReportIds = @())
    $newState = [pscustomobject]@{
        lastRun = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        displayVersion = $OsInfo.DisplayVersion
        fullBuild = $OsInfo.FullBuild
        acknowledgedKbs = @($AcknowledgedKbs)
        remoteDbStamp = $RemoteDbStamp
        lastReportId = $LastReportId
        recentReportIds = @($RecentReportIds)
        startupTaskRegistered = $StartupRegistered
    }
    Write-FileAtomic -Path $StatePath -Value ($newState | ConvertTo-Json -Depth 8)
}

function Get-PrunedStateFields {
    param($Acknowledged, $InstalledIds, [int]$MaxAck = 200)
    $ack = @()
    foreach ($kb in @($Acknowledged)) {
        if ($InstalledIds -contains $kb -and $ack -notcontains $kb) { $ack += $kb }
    }
    if ($ack.Count -gt $MaxAck) { $ack = @($ack | Select-Object -Last $MaxAck) }
    return [pscustomobject]@{ AcknowledgedKbs = @($ack) }
}

function ConvertFrom-AckPayload {
    param([string]$Payload)
    $p = $Payload.Trim().Trim('"').Trim("'")
    if ($p -notmatch '^wue-ack://ack/([a-f0-9]{12}|[a-f0-9]{32})(\?kbs=([A-Za-z0-9,%=]+))?(&src=(click|auto))?$') {
        return [pscustomobject]@{ Ok = $false; Error = "payload does not match wue-ack://ack/<id>?kbs=..."; ReportId = ""; Kbs = @(); Source = "" }
    }
    $rid = $Matches[1]
    $src = "click"
    if ($Matches[5] -eq "auto") { $src = "auto" }
    $kbs = @()
    if ($Matches[3] -and $Matches[3] -ne "") {
        $raw = [System.Net.WebUtility]::UrlDecode($Matches[3])
        if ($raw -notmatch '^KB\d+(,KB\d+)*$') {
            return [pscustomobject]@{ Ok = $false; Error = "kbs list must be a comma-separated list of KB ids"; ReportId = $rid; Kbs = @(); Source = $src }
        }
        $kbs = @($raw -split "," | ForEach-Object { $_.ToUpperInvariant() })
        if ($kbs.Count -gt 50) {
            return [pscustomobject]@{ Ok = $false; Error = "too many KBs in one ack (max 50)"; ReportId = $rid; Kbs = @(); Source = $src }
        }
    }
    return [pscustomobject]@{ Ok = $true; Error = ""; ReportId = $rid; Kbs = @($kbs); Source = $src }
}

function New-ReportId {
    $bytes = New-Object byte[] 16
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    return ([System.BitConverter]::ToString($bytes) -replace "-", "").ToLowerInvariant()
}

function Limit-LogSize {
    try {
        if (Test-Path $LogPath) {
            $f = Get-Item -Path $LogPath
            if ($f.Length -gt 524288) {
                $lines = Get-Content -Path $LogPath -Tail 2000
                Set-Content -Path $LogPath -Value $lines -Encoding UTF8
                Write-Log -Message "Log exceeded 512 KB; truncated to the last 2000 lines" -Level "WARN"
            }
        }
    } catch { }
}

function Read-Config {
    $cfg = [pscustomobject]@{ ackMode = "auto"; ackSeconds = 30 }
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content -Raw -Path $ConfigPath -Encoding UTF8 | ConvertFrom-Json
            $m = [string](Get-CardProperty $raw "ackMode")
            if ($m -eq "auto" -or $m -eq "manual") { $cfg.ackMode = $m }
            $s = Get-CardProperty $raw "ackSeconds"
            if ($null -ne $s) {
                $n = 0
                try { $n = [int]$s } catch { $n = 0 }
                if ($n -ge 3 -and $n -le 3600) { $cfg.ackSeconds = $n }
            }
        } catch {
            Write-Log -Message ("Config file unreadable, using defaults: " + $_.Exception.Message) -Level "WARN"
        }
    }
    return $cfg
}

function Write-Config {
    param($Config)
    Write-FileAtomic -Path $ConfigPath -Value ($Config | ConvertTo-Json -Depth 4)
}

function ConvertFrom-ConfigPayload {
    param([string]$Payload)
    $p = $Payload.Trim().Trim('"').Trim("'")
    if ($p -notmatch '^wue-ack://config/([a-f0-9]{12}|[a-f0-9]{32})(\?(.+))?$') {
        return [pscustomobject]@{ Ok = $false; Error = "payload does not match wue-ack://config/<report-id>?..."; Mode = ""; Seconds = -1; ReportId = "" }
    }
    $reportId = $Matches[1]
    $pairs = @()
    if ($Matches[2]) { $pairs = $Matches[3] -split "&" }
    if ($pairs.Count -lt 1 -or $pairs.Count -gt 2) {
        return [pscustomobject]@{ Ok = $false; Error = "config query must have 1-2 parameters"; Mode = ""; Seconds = -1; ReportId = $reportId }
    }
    $mode = ""
    $secs = -1
    foreach ($pair in $pairs) {
        if ($pair -match '^mode=(auto|manual)$') {
            $mode = $Matches[1]
        } elseif ($pair -match '^secs=([0-9]{1,4})$') {
            $secs = 0
            try { $secs = [int]$Matches[1] } catch { $secs = -1 }
        } else {
            return [pscustomobject]@{ Ok = $false; Error = ("bad query parameter '" + $pair + "'"); Mode = ""; Seconds = -1; ReportId = $reportId }
        }
    }
    if ($mode -eq "" -and $secs -lt 0) {
        return [pscustomobject]@{ Ok = $false; Error = "config query is empty"; Mode = ""; Seconds = -1; ReportId = $reportId }
    }
    if ($secs -ge 0 -and ($secs -lt 3 -or $secs -gt 3600)) {
        return [pscustomobject]@{ Ok = $false; Error = "secs must be 3-3600"; Mode = ""; Seconds = -1; ReportId = $reportId }
    }
    return [pscustomobject]@{ Ok = $true; Error = ""; Mode = $mode; Seconds = $secs; ReportId = $reportId }
}

function New-AckListener {
    $listener = New-Object System.Net.Sockets.TcpListener ([System.Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = 0
    try { $port = ([System.Net.IPEndPoint]$listener.LocalEndpoint).Port } catch { }
    if ($port -le 0) {
        try { $listener.Stop() } catch { }
        throw "Could not determine the loopback port"
    }
    return [pscustomobject]@{ Listener = $listener; Port = $port }
}

function Read-AckHttpRequest {
    param($Stream, [int]$MaxHeadBytes = 8192)
    try {
        $buffer = New-Object byte[] 4096
        $text = ""
        $Stream.ReadTimeout = 5000
        while ($text.Length -lt $MaxHeadBytes) {
            $toRead = $buffer.Length
            if (($MaxHeadBytes - $text.Length) -lt $toRead) { $toRead = $MaxHeadBytes - $text.Length }
            $read = $Stream.Read($buffer, 0, $toRead)
            if ($read -le 0) { break }
            $text = $text + [System.Text.Encoding]::ASCII.GetString($buffer, 0, $read)
            if ($text.Contains("`r`n`r`n")) { break }
        }
        if (-not $text.Contains("`r`n`r`n")) { return $null }
        $lines = $text -split "`r`n"
        $parts = $lines[0] -split " "
        if ($parts.Count -ne 3 -or $parts[2] -notmatch '^HTTP/1\.[01]$') { return $null }
        $headers = @{}
        for ($i = 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -eq "") { break }
            $colon = $lines[$i].IndexOf(":")
            if ($colon -le 0) { return $null }
            $name = $lines[$i].Substring(0, $colon).Trim().ToLowerInvariant()
            $value = $lines[$i].Substring($colon + 1).Trim()
            if ($headers.ContainsKey($name)) { return $null }
            $headers[$name] = $value
        }
        return [pscustomobject]@{ Method = $parts[0].ToUpperInvariant(); Path = $parts[1]; Headers = $headers }
    } catch {
        return $null
    }
}

function Write-AckHttpResponse {
    param($Stream, [int]$Status, [string]$Reason, [string]$Body)
    $bodyBytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
    $head = "HTTP/1.1 " + $Status + " " + $Reason + "`r`nContent-Type: text/plain; charset=utf-8`r`nContent-Length: " + $bodyBytes.Length + "`r`nCache-Control: no-store`r`nConnection: close`r`nAccess-Control-Allow-Origin: null`r`n`r`n"
    $headBytes = [System.Text.Encoding]::ASCII.GetBytes($head)
    try {
        $Stream.Write($headBytes, 0, $headBytes.Length)
        $Stream.Write($bodyBytes, 0, $bodyBytes.Length)
        $Stream.Flush()
    } catch { }
}

function ConvertFrom-AckRequestPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    if ($Path.Length -gt 2048) { return $null }
    if ($Path -match '^/(ack|config)/') { return "wue-ack://" + $Path.Substring(1) }
    return $null
}

function Invoke-AckListenerStep {
    param($ListenerInfo, [int]$WaitMs = 250)
    if (-not $ListenerInfo.Listener.Pending()) {
        Start-Sleep -Milliseconds $WaitMs
        return "continue"
    }
    $client = $null
    try {
        $client = $ListenerInfo.Listener.AcceptTcpClient()
        $client.ReceiveTimeout = 10000
        $stream = $client.GetStream()
        $req = Read-AckHttpRequest -Stream $stream
        if ($null -eq $req) {
            Write-AckHttpResponse -Stream $stream -Status 400 -Reason "Bad Request" -Body "bad request"
            return "continue"
        }
        $method = $req.Method
        $path = $req.Path
        $hostHeader = ""
        if ($req.Headers.ContainsKey("host")) { $hostHeader = [string]$req.Headers["host"] }
        $origin = ""
        if ($req.Headers.ContainsKey("origin")) { $origin = [string]$req.Headers["origin"] }
        $expectedHost = "127.0.0.1:" + $ListenerInfo.Port
        $originOk = ($origin -eq "" -or [string]::Equals($origin, "null", [System.StringComparison]::Ordinal))
        if (-not [string]::Equals($hostHeader, $expectedHost, [System.StringComparison]::OrdinalIgnoreCase) -or -not $originOk) {
            Write-Log -Message ("Rejected request to the mark-as-read endpoint (Host='" + $hostHeader + "', Origin='" + $origin + "', expected Host=" + $expectedHost + " and Origin absent or 'null'); the report page is the only intended client") -Level "WARN"
            Write-AckHttpResponse -Stream $stream -Status 403 -Reason "Forbidden" -Body "forbidden"
            return "continue"
        }
        if ($path -eq "/ping") {
            if ($method -ne "GET") {
                Write-AckHttpResponse -Stream $stream -Status 405 -Reason "Method Not Allowed" -Body "GET only"
                return "continue"
            }
            Write-AckHttpResponse -Stream $stream -Status 200 -Reason "OK" -Body "ok"
            return "continue"
        }
        if ($path -eq "/bye") {
            if ($method -ne "GET" -and $method -ne "POST") {
                Write-AckHttpResponse -Stream $stream -Status 405 -Reason "Method Not Allowed" -Body "GET or POST"
                return "continue"
            }
            Write-AckHttpResponse -Stream $stream -Status 200 -Reason "OK" -Body "ok"
            return "stop"
        }
        if ($method -ne "GET") {
            Write-AckHttpResponse -Stream $stream -Status 405 -Reason "Method Not Allowed" -Body "GET only"
            return "continue"
        }
        $payload = ConvertFrom-AckRequestPath -Path $path
        if ($null -eq $payload) {
            Write-AckHttpResponse -Stream $stream -Status 404 -Reason "Not Found" -Body "bad request"
            return "continue"
        }
        $rc = Invoke-Ack -Payload $payload -NoPopups
        if ($rc -eq 0) {
            Write-AckHttpResponse -Stream $stream -Status 200 -Reason "OK" -Body "ok"
            if ($payload -match '^wue-ack://ack/') { return "stop" }
            return "continue"
        }
        Write-AckHttpResponse -Stream $stream -Status 409 -Reason "Conflict" -Body "rejected"
        return "continue"
    } catch {
        return "continue"
    } finally {
        if ($null -ne $client) {
            try {
                if ($null -ne $stream -and $stream.DataAvailable) {
                    $drain = New-Object byte[] 4096
                    $drained = 0
                    while ($drained -lt 16384) {
                        $r = $stream.Read($drain, 0, $drain.Length)
                        if ($r -le 0) { break }
                        $drained += $r
                        if (-not $stream.DataAvailable) { break }
                    }
                }
            } catch { }
            try { $client.Close() } catch { }
        }
    }
}

function Invoke-AckListener {
    param($ListenerInfo, [int]$MaxSeconds = 7200)
    $deadline = [DateTime]::UtcNow.AddSeconds($MaxSeconds)
    try {
        while ([DateTime]::UtcNow -lt $deadline) {
            $step = Invoke-AckListenerStep -ListenerInfo $ListenerInfo -WaitMs 500
            if ($step -eq "stop") {
                Write-Log -Message ("Mark-as-read endpoint on 127.0.0.1:" + $ListenerInfo.Port + " closed (the report was acknowledged or its page was closed)")
                return
            }
        }
        Write-Log -Message ("Mark-as-read endpoint on 127.0.0.1:" + $ListenerInfo.Port + " timed out after " + $MaxSeconds + " s without an acknowledgment") -Level "WARN"
    } finally {
        try { $ListenerInfo.Listener.Stop() } catch { }
    }
}

function Test-RemoteDb {
    param([string]$RawJson, $Candidate, [int]$MaxBytes = 300000)
    if ([string]::IsNullOrWhiteSpace($RawJson)) { return $false }
    if ([System.Text.Encoding]::UTF8.GetByteCount($RawJson) -gt $MaxBytes) { return $false }
    foreach ($ch in $RawJson.ToCharArray()) {
        if ([int]$ch -gt 127) { return $false }
    }
    if (-not ($Candidate -and $Candidate.PSObject.Properties["meta"] -and $Candidate.meta -and $Candidate.PSObject.Properties["updates"] -and $Candidate.updates)) { return $false }
    $uaProp = Get-CardProperty $Candidate.meta "updatedAt"
    if ($uaProp -is [datetime]) {
        $ua = $uaProp.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ")
    } else {
        $ua = [string]$uaProp
    }
    if ($ua -ne "" -and $ua -notmatch '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$') { return $false }
    foreach ($u in $Candidate.updates.PSObject.Properties) {
        if ($u.Name -notmatch '^KB\d+$') { return $false }
    }
    return $true
}

function Get-FeatureDb {
    param([string]$CachedStamp)
    $db = $null
    $source = "bundled"
    $newStamp = $CachedStamp
    if ($FeatureDbUrl -ne "") {
        $remoteStamp = Get-RemoteDbStamp -Url $FeatureDbUrl
        if ($remoteStamp -ne "") { $newStamp = $remoteStamp }
        $cacheExists = Test-Path $RemoteDbCachePath
        $wantDownload = $RefreshDb -or (-not $cacheExists) -or (($remoteStamp -ne "") -and ($remoteStamp -ne $CachedStamp))
        if ($wantDownload) {
            try {
                Write-Log -Message ("Downloading feature DB from " + $FeatureDbUrl + " (timeout " + $DbRefreshTimeoutSec + "s)")
                $raw = Invoke-WebRequest -Uri $FeatureDbUrl -TimeoutSec $DbRefreshTimeoutSec -MaximumRedirection 2 -UseBasicParsing -ErrorAction Stop
                $candidate = $raw.Content | ConvertFrom-Json -ErrorAction Stop
                if (Test-RemoteDb -RawJson ([string]$raw.Content) -Candidate $candidate) {
                    $tmp = $RemoteDbCachePath + ".tmp"
                    Set-Content -Path $tmp -Value $raw.Content -Encoding UTF8
                    Move-Item -Path $tmp -Destination $RemoteDbCachePath -Force
                    $db = $candidate
                    $source = "remote"
                    Write-Log -Message "Remote feature DB downloaded and cached"
                } else {
                    Write-Log -Message "Remote DB failed validation (size, ASCII, meta stamp or KB keys); keeping existing copy" -Level "WARN"
                }
            } catch {
                Write-Log -Message ("DB refresh failed (" + $_.Exception.Message + "); falling back to cached/bundled copy") -Level "WARN"
            }
        } else {
            Write-Log -Message "Remote feature DB unchanged (stamp match); using cached copy"
        }
        if (-not $db -and $cacheExists) {
            try {
                $db = Get-Content -Raw -Path $RemoteDbCachePath -Encoding UTF8 | ConvertFrom-Json
                if ($db -and $db.PSObject.Properties["meta"] -and $db.meta -and $db.PSObject.Properties["updates"] -and $db.updates) {
                    $source = "remote-cache"
                } else {
                    $db = $null
                }
            } catch {
                Write-Log -Message "Cached remote DB unreadable; using bundled copy" -Level "WARN"
                $db = $null
            }
        }
    }
    if (-not $db) {
        if (Test-Path $BundledDbPath) {
            $db = Get-Content -Raw -Path $BundledDbPath -Encoding UTF8 | ConvertFrom-Json
            $source = "bundled"
        } elseif ($EmbeddedDbBase64 -ne "") {
            try {
                $text = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($EmbeddedDbBase64))
                $db = $text | ConvertFrom-Json
                $source = "embedded"
            } catch {
                Write-Log -Message ("Embedded DB decode failed: " + $_.Exception.Message) -Level "WARN"
            }
        }
    }
    if (-not $db) {
        throw ("No feature database available (looked for " + $BundledDbPath + " and an embedded copy)")
    }
    return [pscustomobject]@{ Db = $db; Source = $source; RemoteStamp = $newStamp }
}

function Esc {
    param([string]$Text)
    if ($null -eq $Text) { return "" }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

function ConvertTo-IsoStamp {
    param($Value)
    if ($null -eq $Value) { return "" }
    if ($Value -is [datetime]) { return $Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }
    return [string]$Value
}

function Get-CardProperty {
    param($Card, [string]$Name)
    if ($null -eq $Card) { return $null }
    $p = $Card.PSObject.Properties[$Name]
    if ($p) { return $p.Value }
    return $null
}

function ConvertTo-MonthLabel {
    param([string]$Key)
    if ($Key -match '^(\d{4})-(\d{2})$') {
        $m = 0
        try { $m = [int]$Matches[2] } catch { $m = 0 }
        if ($m -ge 1 -and $m -le 12) { return ($MonthNames[$m] + " " + $Matches[1]) }
    }
    return "Unknown date"
}

function Get-KbMonthKey {
    param($Kb, $Db)
    if ($Db -and $Db.PSObject.Properties["updates"] -and $Db.updates) {
        $uProp = $Db.updates.PSObject.Properties[$Kb.Id]
        if ($uProp) {
            $d = [string](Get-CardProperty $uProp.Value "date")
            if ($d -match '^\d{4}-\d{2}') { return $d.Substring(0, 7) }
        }
    }
    if ($Kb.InstalledOn -match '^\d{4}-\d{2}') { return $Kb.InstalledOn.Substring(0, 7) }
    return "unknown"
}

function Get-KbGroups {
    param($KbList, $Db)
    $groups = @{}
    $order = @()
    foreach ($kb in $KbList) {
        $key = Get-KbMonthKey -Kb $kb -Db $Db
        if (-not $groups.ContainsKey($key)) {
            $groups[$key] = @()
            $order += $key
        }
        $groups[$key] = $groups[$key] + $kb
    }
    $sortedKeys = $order | Sort-Object -Descending -Property @{ Expression = { if ($_ -match '^\d{4}-\d{2}$') { $_ } else { "0000-00" } } }
    $result = @()
    foreach ($k in $sortedKeys) {
        $kbs = @($groups[$k]) | Sort-Object -Property @{ Expression = { [int]($_.Id -replace '^KB', '') } } -Descending
        $result += [pscustomobject]@{ Key = $k; Label = (ConvertTo-MonthLabel -Key $k); Kbs = @($kbs) }
    }
    return $result
}

function Get-LatestDbUpdate {
    param($Db, [string]$MajorBuild)
    $best = $null
    if (-not ($Db -and $Db.PSObject.Properties["updates"] -and $Db.updates)) { return $null }
    if ($MajorBuild -eq "") { return $null }
    foreach ($u in $Db.updates.PSObject.Properties) {
        $upd = $u.Value
        if (-not $upd) { continue }
        $buildStr = [string](Get-CardProperty $upd "build")
        foreach ($m in [regex]::Matches($buildStr, '(\d{5})\.(\d+)')) {
            if ($m.Groups[1].Value -eq $MajorBuild) {
                $ubr = 0
                try { $ubr = [int]$m.Groups[2].Value } catch { $ubr = 0 }
                if ($null -eq $best -or $ubr -gt $best.Ubr) {
                    $best = [pscustomobject]@{
                        Kb = $u.Name
                        Date = [string](Get-CardProperty $upd "date")
                        Ubr = $ubr
                        Build = ($m.Groups[1].Value + "." + $m.Groups[2].Value)
                    }
                }
            }
        }
    }
    return $best
}

function Render-CardHtml {
    param($Card, [System.Text.StringBuilder]$Sb, [string]$Heading = "h5")
    $title = Esc ([string](Get-CardProperty $Card "title"))
    $summary = Esc ([string](Get-CardProperty $Card "summary"))
    $category = Esc ([string](Get-CardProperty $Card "category"))
    $uri = [string](Get-CardProperty $Card "msSettingsUri")
    $source = [string](Get-CardProperty $Card "sourceUrl")
    $gradual = (Get-CardProperty $Card "gradualRollout") -eq $true
    [void]$Sb.AppendLine('<div class="card">')
    [void]$Sb.AppendLine((('<div class="card-head"><span class="cat">{0}</span><' + $Heading + '>{1}</' + $Heading + '></div>') -f $category, $title))
    [void]$Sb.AppendLine(('<p>{0}</p>') -f $summary)
    if ($gradual) {
        [void]$Sb.AppendLine('<span class="badge">May not be visible on your device yet (gradual rollout)</span>')
    }
    [void]$Sb.AppendLine('<div class="card-links">')
    if ((Test-SafeUri -Uri $uri)) {
        [void]$Sb.AppendLine(('<a class="btn" href="{0}">Open Settings</a>') -f (Esc $uri))
    }
    if ((Test-SafeUri -Uri $source)) {
        [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener noreferrer">Source</a>') -f (Esc $source))
    }
    [void]$Sb.AppendLine('</div>')
    [void]$Sb.AppendLine('</div>')
}

function Render-StubCardHtml {
    param([string]$KbId, [System.Text.StringBuilder]$Sb)
    $kbPage = "https://support.microsoft.com/help/" + $KbId
    $winCentralSearch = "https://thewincentral.com/?s=" + $KbId
    [void]$Sb.AppendLine('<div class="card stub">')
    [void]$Sb.AppendLine(('<div class="card-head"><span class="cat">pending</span><h5>{0} - explanations pending</h5></div>') -f (Esc $KbId))
    [void]$Sb.AppendLine('<p>No curated explanation is available for this update yet. Use the links below: Microsoft''s official KB page, a WinCentral search for this KB, or Windows Update itself.</p>')
    [void]$Sb.AppendLine('<div class="card-links">')
    [void]$Sb.AppendLine('<a class="btn" href="ms-settings:windowsupdate">Open Windows Update</a>')
    [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener noreferrer">Microsoft KB page</a>') -f (Esc $kbPage))
    [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener noreferrer">WinCentral search</a>') -f (Esc $winCentralSearch))
    [void]$Sb.AppendLine('</div>')
    [void]$Sb.AppendLine('</div>')
}

function Render-KnownIssueHtml {
    param($Issue, [System.Text.StringBuilder]$Sb)
    $title = Esc ([string](Get-CardProperty $Issue "title"))
    $detail = Esc ([string](Get-CardProperty $Issue "detail"))
    $status = Esc ([string](Get-CardProperty $Issue "status"))
    $source = [string](Get-CardProperty $Issue "sourceUrl")
    if ($status -eq "") { $status = "open" }
    [void]$Sb.AppendLine(('<div class="issue issue-{0}">') -f $status.ToLowerInvariant())
    [void]$Sb.AppendLine((('<strong>{0}</strong> <span class="status">[{1}]</span>') -f $title, $status))
    [void]$Sb.AppendLine(('<p>{0}</p>') -f $detail)
    if ((Test-SafeUri -Uri $source)) {
        [void]$Sb.AppendLine(('<a class="srclink" href="{0}" target="_blank" rel="noopener noreferrer">Source</a>') -f (Esc $source))
    }
    [void]$Sb.AppendLine('</div>')
}

function Render-KbHtml {
    param($Kb, [bool]$IsNew, $Db, [System.Text.StringBuilder]$Sb)
    [void]$Sb.AppendLine(('<article class="kb" id="kb-' + $Kb.Id + '">'))
    $kbTitle = $Kb.Id
    if ($Kb.InstalledOn -ne "") { $kbTitle = $kbTitle + " (" + $Kb.InstalledOn + ")" }
    [void]$Sb.AppendLine(('<h4>' + (Esc $kbTitle)))
    if ($IsNew) { [void]$Sb.AppendLine('<span class="newbadge">NEW</span>') }
    [void]$Sb.AppendLine('</h4>')
    $rendered = $false
    if ($Db.PSObject.Properties["updates"] -and $Db.updates) {
        $uProp = $Db.updates.PSObject.Properties[$Kb.Id]
        if ($uProp) {
            $upd = $uProp.Value
            $b = [string](Get-CardProperty $upd "build")
            $d = [string](Get-CardProperty $upd "date")
            $parts = @()
            if ($d -ne "") { $parts += $d }
            if ($b -ne "") { $parts += $b }
            $meta = $parts -join " - "
            if ($meta -ne "") { [void]$Sb.AppendLine(('<div class="kbmeta">' + (Esc $meta) + '</div>')) }
            foreach ($card in (ConvertTo-SafeArray (Get-CardProperty $upd "cards"))) {
                if ($card) { Render-CardHtml -Card $card -Sb $Sb; $rendered = $true }
            }
        }
    }
    if (-not $rendered) {
        Render-StubCardHtml -KbId $Kb.Id -Sb $Sb
    }
    [void]$Sb.AppendLine('</article>')
}

$AckScript = @'
(function () {
  'use strict';
  var bar = document.getElementById('ackbar');
  if (!bar) { return; }
  var url = bar.getAttribute('data-ack-url');
  var cfgUrl = bar.getAttribute('data-cfg-url');
  var byeUrl = bar.getAttribute('data-bye-url');
  var mode = bar.getAttribute('data-mode') === 'manual' ? 'manual' : 'auto';
  var secs0 = parseInt(bar.getAttribute('data-secs'), 10);
  if (isNaN(secs0) || secs0 < 3 || secs0 > 3600) { secs0 = 30; }
  var txt = document.getElementById('acktext');
  var btn = document.getElementById('ackbtn');
  var st = document.getElementById('ackstatus');
  var sel = document.getElementById('cfgmode');
  var num = document.getElementById('cfgsecs');
  var done = false;
  var busy = false;
  var warnOnClose = (mode === 'manual');
  function offline() {
    st.textContent = 'Could not reach the app (it is no longer running). Run the app again for a fresh report; in automatic mode it marks itself as read on its own.';
  }
  function get(u, ok, fail) {
    try {
      fetch(u, { method: 'GET', cache: 'no-store' }).then(function (r) { if (r.ok) { ok(); } else { fail(r.status); } }).catch(function () { fail(0); });
    } catch (e) { fail(0); }
  }
  function ack(src) {
    if (done || busy) { return; }
    if (!src) { src = 'click'; }
    if (!url) { offline(); return; }
    busy = true;
    st.textContent = 'Marking this report as read...';
    get(url + '&src=' + src, function () {
      done = true;
      busy = false;
      warnOnClose = false;
      try { document.title = '\u2713 ' + document.title; } catch (e) {}
      st.textContent = 'Marked as read. You can close this page.';
      if (txt) { txt.textContent = 'Marked as read - thank you.'; }
      if (btn) { btn.textContent = '\u2713 Marked as read'; btn.disabled = true; btn.setAttribute('aria-disabled', 'true'); }
      if (bar) { bar.className = bar.className + ' acked'; }
    }, function (code) {
      busy = false;
      if (code === 409) {
        st.textContent = 'This report was superseded by a newer one. Run the app again for the fresh report and use its button; the updates stay listed until then.';
      } else {
        offline();
      }
    });
  }
  if (btn) { btn.addEventListener('click', function (ev) { ev.preventDefault(); ack('click'); }); }
  function saveCfg() {
    var rid = bar.getAttribute('data-report-id');
    if (!rid) { st.textContent = 'Could not save: this page is missing its report id. Open a fresh report and change the mode there.'; return; }
    if (!cfgUrl) { offline(); return; }
    get(cfgUrl + '?mode=' + sel.value + '&secs=' + num.value, function () {
      st.textContent = 'Saved: future reports will use "' + sel.value + '" mode' + (sel.value === 'auto' ? ' (' + num.value + ' s)' : '') + '.';
    }, function () { offline(); });
  }
  if (sel) { sel.addEventListener('change', saveCfg); }
  if (num) { num.addEventListener('change', saveCfg); }
  window.addEventListener('pagehide', function () {
    if (byeUrl) { try { navigator.sendBeacon(byeUrl); } catch (e) {} }
  });
  window.addEventListener('beforeunload', function (ev) {
    if (!warnOnClose) { return; }
    ev.preventDefault();
    ev.returnValue = '';
    return '';
  });
  if (mode === 'auto') {
    var secs = secs0;
    var t = setInterval(function () {
      secs = secs - 1;
      if (secs <= 0) { clearInterval(t); ack('auto'); return; }
      if (secs <= 10 || secs % 15 === 0) {
        if (txt) { txt.textContent = 'Marked as read automatically in ' + secs + 's, or click the button.'; }
      }
      if (secs === 3) { st.textContent = 'Marking this report as read in 3 seconds. Use the button to do it now, or close the page to keep it pending.'; }
    }, 1000);
  }
})();
'@

function Get-InlineScriptHash {
    $sha = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($AckScript))
        return [System.Convert]::ToBase64String($bytes)
    } finally {
        $sha.Dispose()
    }
}

function New-ReportHtml {
    param($OsInfo, $KbList, $PendingKbIds, $Db, [string]$DbSource, $State, [string]$AckMode = "auto", [int]$AckSeconds = 30, [string]$ReportId, [int]$AckPort = 0)
    $ackModeSafe = "auto"
    if ($AckMode -eq "manual") { $ackModeSafe = "manual" }
    $ackSecsSafe = 30
    try {
        $n = [int]$AckSeconds
        if ($n -ge 3 -and $n -le 3600) { $ackSecsSafe = $n }
    } catch { }
    $scriptCsp = "script-src 'none'"
    $connectCsp = ""
    if (@($PendingKbIds | Where-Object { $_ -match '^KB\d+$' }).Count -gt 0) {
        $scriptCsp = "script-src 'sha256-" + (Get-InlineScriptHash) + "'"
        if ($AckPort -gt 0 -and $AckPort -le 65535) { $connectCsp = " connect-src http://127.0.0.1:" + $AckPort + ";" }
    }
    $sb = [System.Text.StringBuilder]::new()
    [void]$sb.AppendLine('<!DOCTYPE html>')
    [void]$sb.AppendLine('<html lang="en">')
    [void]$sb.AppendLine('<head>')
    [void]$sb.AppendLine('<meta charset="utf-8">')
    [void]$sb.AppendLine('<meta name="viewport" content="width=device-width, initial-scale=1">')
    [void]$sb.AppendLine(('<meta http-equiv="Content-Security-Policy" content="default-src ''none''; ' + $scriptCsp + '; style-src ''unsafe-inline'';' + $connectCsp + ' base-uri ''none''; form-action ''none''">'))
    [void]$sb.AppendLine('<title>Windows Update Explainer report</title>')
    [void]$sb.AppendLine(@'
<style>
:root { color-scheme: light; }
* { box-sizing: border-box; }
body { font-family: "Segoe UI", system-ui, sans-serif; margin: 0; background: #f3f4f6; color: #1f2937; line-height: 1.5; padding-bottom: 64px; }
.wrap { max-width: 860px; margin: 0 auto; padding: 24px 16px 48px; }
.skip { position: absolute; left: -9999px; top: 0; background: #0f3d6e; color: #fff; padding: 8px 14px; z-index: 10; border-radius: 0 0 8px 0; font-size: 14px; }
.skip:focus { left: 0; }
header { background: #0f3d6e; color: #fff; padding: 20px 24px; border-radius: 12px; }
header h1 { margin: 0 0 6px; font-size: 22px; }
header p { margin: 2px 0; font-size: 13px; opacity: 0.95; }
.notice { background: #fff7ed; border: 1px solid #fdba74; color: #7c2d12; border-radius: 10px; padding: 12px 16px; margin: 16px 0; font-size: 14px; }
.update-card { background: #ecfdf5; border: 1px solid #6ee7b7; color: #064e3b; border-radius: 10px; padding: 14px 18px; margin: 16px 0; }
.update-card h2 { margin: 0 0 6px; font-size: 17px; }
.update-card p { margin: 4px 0; font-size: 14px; }
.update-card a.btn { background: #047857; }
section { margin-top: 26px; }
h2.sec { font-size: 18px; border-bottom: 2px solid #0f3d6e; padding-bottom: 6px; }
.toc { background: #fff; border: 1px solid #e5e7eb; border-radius: 10px; padding: 10px 16px; margin: 12px 0; font-size: 14px; }
.toc p { margin: 0; }
.toc ul { margin: 6px 0 0; padding-left: 18px; columns: 2; }
.kbgroup { margin-top: 18px; }
.kbgroup > h3 { font-size: 16px; margin: 18px 0 6px; border-bottom: 1px solid #e5e7eb; padding-bottom: 4px; }
.count { font-size: 12px; color: #4b5563; font-weight: normal; }
.chips { list-style: none; padding: 0; margin: 6px 0 10px; display: flex; flex-wrap: wrap; gap: 8px; }
.chips li { margin: 0; padding: 0; }
.chips a { background: #eef2ff; color: #3730a3; border: 1px solid #c7d2fe; border-radius: 999px; padding: 3px 10px; font-size: 12px; text-decoration: none; display: inline-block; }
.chips a:hover { background: #e0e7ff; }
.kb { background: #fff; border: 1px solid #e5e7eb; border-radius: 12px; padding: 16px 18px; margin: 14px 0; }
.kb h4 { margin: 0 0 4px; font-size: 16px; }
.kbmeta { font-size: 12px; color: #4b5563; font-weight: normal; }
.newbadge { background: #2563eb; color: #fff; font-size: 11px; border-radius: 999px; padding: 2px 8px; margin-left: 8px; vertical-align: middle; }
.card { border: 1px solid #e5e7eb; border-radius: 10px; padding: 12px 14px; margin: 10px 0; background: #fbfbfd; }
.card.stub { background: #fffbeb; border-style: dashed; }
.card-head { display: flex; align-items: center; gap: 10px; }
.card-head h3, .card-head h5 { margin: 0; font-size: 15px; }
.cat { background: #e0e7ff; color: #3730a3; font-size: 11px; border-radius: 999px; padding: 2px 8px; text-transform: uppercase; letter-spacing: 0.04em; }
.card p { font-size: 14px; line-height: 1.45; margin: 8px 0; }
.badge { display: inline-block; background: #fef3c7; color: #92400e; border: 1px solid #fcd34d; font-size: 12px; border-radius: 999px; padding: 2px 10px; margin-bottom: 6px; }
.card-links { margin-top: 6px; display: flex; gap: 12px; align-items: center; flex-wrap: wrap; }
.btn { background: #0f3d6e; color: #fff; text-decoration: none; font-size: 13px; border-radius: 8px; padding: 6px 12px; display: inline-block; transition: background 0.15s ease; border: 0; cursor: pointer; font-family: inherit; }
.btn:hover { background: #155a9e; }
.srclink { font-size: 13px; color: #1d4ed8; }
.issue { border-left: 4px solid #f59e0b; background: #fffbeb; border-radius: 6px; padding: 10px 14px; margin: 10px 0; font-size: 14px; }
.issue p { margin: 6px 0; }
.issue-resolved { border-left-color: #10b981; background: #ecfdf5; }
.issue-mitigated { border-left-color: #f59e0b; }
.issue-open { border-left-color: #ef4444; background: #fef2f2; }
.status { font-size: 11px; text-transform: uppercase; color: #4b5563; }
a:focus-visible, .btn:focus-visible { outline: 3px solid #2563eb; outline-offset: 2px; border-radius: 4px; }
footer { margin-top: 28px; font-size: 12px; color: #4b5563; border-top: 1px solid #e5e7eb; padding-top: 12px; }
#ackbar { position: fixed; left: 0; right: 0; bottom: 0; background: #0f3d6e; color: #fff; padding: 10px 18px; display: flex; gap: 14px; align-items: center; flex-wrap: wrap; font-size: 14px; box-shadow: 0 -2px 8px rgba(0,0,0,0.25); z-index: 20; transition: background 0.25s ease; }
#ackbar .btn { background: #fff; color: #0f3d6e; flex-shrink: 0; }
#ackbar .btn:hover { background: #e5e7eb; }
#ackbar.acked { background: #1a7f37; }
#ackbar.acked { animation: acked-flash 0.8s ease; }
#ackbar.acked .btn { background: #dcfce7; color: #14532d; cursor: default; }
#ackbar.acked .btn:hover { background: #dcfce7; }
@keyframes acked-flash { 0% { box-shadow: 0 -2px 8px rgba(0,0,0,0.25); } 35% { box-shadow: 0 0 0 6px rgba(74,222,128,0.55), 0 -2px 14px rgba(0,0,0,0.35); } 100% { box-shadow: 0 -2px 8px rgba(0,0,0,0.25); } }
#ackstatus { font-weight: 600; }
@media (prefers-reduced-motion: reduce) { * { transition: none !important; animation: none !important; } }
</style>
'@)
    [void]$sb.AppendLine('</head>')
    [void]$sb.AppendLine('<body>')
    [void]$sb.AppendLine('<a class="skip" href="#main">Skip to main content</a>')
    [void]$sb.AppendLine('<div class="wrap">')
    [void]$sb.AppendLine('<header>')
    [void]$sb.AppendLine(('<h1>Windows Update Explainer <span style="font-size:13px;font-weight:normal">v{0}</span></h1>') -f $AppVersion)
    [void]$sb.AppendLine(('<p>Report generated: {0}</p>') -f (Esc (Get-Date -Format "yyyy-MM-dd HH:mm:ss")))
    $osLine = "Windows 11, version " + $OsInfo.DisplayVersion + " - Build " + $OsInfo.FullBuild
    if ($OsInfo.Edition) { $osLine = $osLine + " (" + $OsInfo.Edition + ")" }
    [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $osLine))
    if ($DbSource -eq "bundled" -or $DbSource -eq "embedded") {
        [void]$sb.AppendLine(('<p>Feature database: bundled copy (' + $DbSource + ', fully offline)</p>'))
    } else {
        [void]$sb.AppendLine(('<p>Feature database: refreshed copy (' + $DbSource + ')</p>'))
    }
    if ($Db -and $Db.PSObject.Properties["meta"] -and $Db.meta) {
        $updatedAt = ConvertTo-IsoStamp (Get-CardProperty $Db.meta "updatedAt")
        if ($updatedAt -ne "") {
            $updatedDisplay = $updatedAt
            if ($updatedAt -match '^(\d{4}-\d{2}-\d{2})T(\d{2}:\d{2}:\d{2})Z$') {
                $updatedDisplay = $Matches[1] + " " + $Matches[2] + " UTC"
            }
            [void]$sb.AppendLine(('<p>Feature DB last updated: ' + (Esc $updatedDisplay) + '</p>'))
        }
    }
    $latest = Get-LatestDbUpdate -Db $Db -MajorBuild $OsInfo.Build
    if ($latest) {
        $latestLabel = ConvertTo-MonthLabel -Key $latest.Date
        $status = "this PC is behind the latest known update"
        if ($OsInfo.UBR -ge $latest.Ubr) { $status = "this PC is up to date with the latest known update" }
        [void]$sb.AppendLine(('<p>Latest known update: ' + (Esc $latest.Kb) + ' (' + (Esc $latestLabel) + ', build ' + (Esc $latest.Build) + ') - ' + (Esc $status) + '.</p>'))
    }
    [void]$sb.AppendLine('<p>This report was generated entirely on this PC. No data was sent anywhere and no AI service was used.</p>')
    [void]$sb.AppendLine('</header>')
    [void]$sb.AppendLine('<main id="main">')

    if (-not $OsInfo.IsWindows11) {
        [void]$sb.AppendLine(('<div class="notice"><strong>Heads up:</strong> this tool targets the Windows 11 stable channel only. Detected build ' + (Esc $OsInfo.FullBuild) + '. The report below is still generated, but content is curated for Windows 11.</div>'))
    } elseif ($OsInfo.IsInsider) {
        [void]$sb.AppendLine('<div class="notice"><strong>Heads up:</strong> this PC appears to be on a Windows Insider build. This tool curates the Windows 11 stable channel only.</div>')
    }

    if ($Db -and $Db.PSObject.Properties["meta"] -and $Db.meta) {
        $latestApp = [string](Get-CardProperty $Db.meta "latestAppVersion")
        $dl = [string](Get-CardProperty $Db.meta "downloadUrl")
        $cl = [string](Get-CardProperty $Db.meta "changelog")
        $showUpdate = $false
        try {
            if ($latestApp -ne "" -and ([version]$latestApp -gt [version]$AppVersion)) { $showUpdate = $true }
        } catch {
            Write-Log -Message "Could not compare app versions" -Level "WARN"
        }
        if ($showUpdate) {
            [void]$sb.AppendLine('<div class="update-card">')
            [void]$sb.AppendLine(('<h2>New version available: v{0}</h2>') -f (Esc $latestApp))
            if ($cl -ne "") { [void]$sb.AppendLine(('<p>Changelog: {0}</p>') -f (Esc $cl)) }
            if ((Test-AppDownloadUri -Uri $dl)) {
                [void]$sb.AppendLine((('<p><a class="btn" href="{0}" target="_blank" rel="noopener noreferrer">Download v{1}</a></p>') -f (Esc $dl), (Esc $latestApp)))
            } else {
                [void]$sb.AppendLine('<p>Download it from the project repository releases page.</p>')
            }
            [void]$sb.AppendLine('</div>')
        }
    }

    if ($null -eq $State) {
        [void]$sb.AppendLine('<div class="notice">First run on this PC: all recent updates are listed below, grouped by month.</div>')
    } elseif ($PendingKbIds.Count -gt 0) {
        $modeNote = "Mark it as read with the button at the bottom; closing this page before that leaves it waiting for review."
        if ($ackModeSafe -eq "auto") { $modeNote = "It is marked as read automatically " + $ackSecsSafe + " seconds after the page was opened, or with the button at the bottom. Closing the page earlier leaves it waiting for review." }
        [void]$sb.AppendLine((('<div class="notice"><strong>Waiting for your review:</strong> ' + (Esc ($PendingKbIds -join ", "))) + ' - grouped by month below. ' + (Esc $modeNote) + '</div>'))
    } else {
        [void]$sb.AppendLine('<div class="notice">No unacknowledged updates. Nothing new to review.</div>')
    }

    if ($Db.PSObject.Properties["versions"] -and $Db.versions -and $OsInfo.DisplayVersion -ne "") {
        $vProp = $Db.versions.PSObject.Properties[$OsInfo.DisplayVersion]
        if ($vProp) {
            $ver = $vProp.Value
            $vName = [string](Get-CardProperty $ver "name")
            $vNotes = [string](Get-CardProperty $ver "notes")
            [void]$sb.AppendLine('<section aria-labelledby="version-h">')
            if ($OsInfo.DisplayVersion -match '^\d{2}H2$') {
                [void]$sb.AppendLine(('<h2 class="sec" id="version-h">{0} - what became available</h2>') -f (Esc $vName))
                [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $vNotes))
                [void]$sb.AppendLine('<p><em>Annual releases like this one arrive as a small enablement package: the list below shows what was switched on, not a build-by-build diff.</em></p>')
            } else {
                [void]$sb.AppendLine(('<h2 class="sec" id="version-h">{0}</h2>') -f (Esc $vName))
                [void]$sb.AppendLine(('<p>{0}</p>') -f (Esc $vNotes))
            }
            foreach ($card in (ConvertTo-SafeArray (Get-CardProperty $ver "cards"))) {
                if ($card) { Render-CardHtml -Card $card -Sb $sb -Heading "h3" }
            }
            [void]$sb.AppendLine('</section>')
        }
    }

    [void]$sb.AppendLine('<section aria-labelledby="issues-h">')
    [void]$sb.AppendLine('<h2 class="sec" id="issues-h">Known issues on this PC</h2>')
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

    [void]$sb.AppendLine('<section aria-labelledby="installed-h">')
    [void]$sb.AppendLine('<h2 class="sec" id="installed-h">Installed updates</h2>')
    $groups = Get-KbGroups -KbList $KbList -Db $Db
    if ($groups.Count -gt 0) {
        [void]$sb.AppendLine('<nav class="toc" aria-label="Jump to a month"><p><strong>Jump to a month:</strong></p>')
        [void]$sb.AppendLine('<ul>')
        foreach ($g in $groups) {
            [void]$sb.AppendLine(('<li><a href="#group-' + $g.Key + '">' + (Esc $g.Label) + '</a></li>'))
        }
        [void]$sb.AppendLine('</ul>')
        [void]$sb.AppendLine('</nav>')
    }
    $count = 0
    foreach ($g in $groups) {
        $visible = @()
        foreach ($kb in $g.Kbs) {
            if ($count -lt $MaxKbsInReport) { $visible += $kb; $count++ }
        }
        if ($visible.Count -eq 0) { break }
        $plural = "s"
        if ($g.Kbs.Count -eq 1) { $plural = "" }
        [void]$sb.AppendLine(('<div class="kbgroup" id="group-' + $g.Key + '" aria-labelledby="group-' + $g.Key + '-h">'))
        [void]$sb.AppendLine(('<h3 id="group-' + $g.Key + '-h">' + (Esc $g.Label) + ' <span class="count">(' + $g.Kbs.Count + ' update' + $plural + ')</span></h3>'))
        [void]$sb.AppendLine('<ul class="chips">')
        foreach ($kb in $visible) {
            $isNew = ($PendingKbIds -contains $kb.Id)
            [void]$Sb.AppendLine('<li>')
            [void]$Sb.AppendLine(('<a href="#kb-' + $kb.Id + '">' + (Esc $kb.Id)))
            if ($isNew) { [void]$Sb.AppendLine('<span class="newbadge">NEW</span>') }
            [void]$Sb.AppendLine('</a>')
            [void]$Sb.AppendLine('</li>')
        }
        [void]$sb.AppendLine('</ul>')
        foreach ($kb in $visible) {
            $isNew = ($PendingKbIds -contains $kb.Id)
            Render-KbHtml -Kb $kb -IsNew $isNew -Db $Db -Sb $sb
        }
        [void]$sb.AppendLine('</div>')
    }
    if ($KbList.Count -gt $MaxKbsInReport) {
        [void]$sb.AppendLine(('<p class="kbmeta">Showing the ' + $MaxKbsInReport + ' most recent of ' + $KbList.Count + ' installed updates.</p>'))
    }
    if ($KbList.Count -eq 0) {
        [void]$sb.AppendLine('<p>No KB updates were detected on this PC. This tool reads the local Windows Update history and the Get-HotFix list; some components (for example Store-serviced or Enterprise-managed packages) do not report to either source, so the list may be shorter than what Windows Update itself shows. Windows Defender definition/platform updates and .NET runtime updates are skipped on purpose: they recur constantly, have no curated explanation, and would bury the updates worth reviewing.</p>')
    }
    [void]$sb.AppendLine('</section>')

    $safePending = @($PendingKbIds | Where-Object { $_ -match '^KB\d+$' })
    if ($safePending.Count -gt 0 -and $ReportId -ne "") {
        $ackKbs = (@($safePending | Select-Object -First $MaxKbsInReport)) -join ","
        $ackUrl = ""
        $cfgUrl = ""
        $byeUrl = ""
        if ($AckPort -gt 0 -and $AckPort -le 65535) {
            $ackUrl = "http://127.0.0.1:" + $AckPort + "/ack/" + $ReportId + "?kbs=" + $ackKbs
            $cfgUrl = "http://127.0.0.1:" + $AckPort + "/config/" + $ReportId
            $byeUrl = "http://127.0.0.1:" + $AckPort + "/bye"
        }
        $ackText = "Review the updates above. Click the button when you have read this report to mark it as read. Closing the page before that leaves the update waiting for review."
        if ($ackModeSafe -eq "auto") {
            $ackText = "Review the updates above. This page marks itself as read automatically after " + $ackSecsSafe + " seconds, or when you click the button. Closing it before " + $ackSecsSafe + " seconds leaves the update waiting for review."
        }
        $selAuto = ""
        $selManual = ""
        if ($ackModeSafe -eq "manual") { $selManual = " selected" } else { $selAuto = " selected" }
        [void]$sb.AppendLine(('<div id="ackbar" role="region" aria-label="Mark this report as read" data-ack-url="' + $ackUrl + '" data-cfg-url="' + $cfgUrl + '" data-bye-url="' + $byeUrl + '" data-mode="' + $ackModeSafe + '" data-secs="' + $ackSecsSafe + '" data-report-id="' + $ReportId + '">'))
        [void]$sb.AppendLine(('<span id="acktext">' + (Esc $ackText) + '</span>'))
        [void]$sb.AppendLine(('<button id="ackbtn" class="btn" type="button">I''ve read this - mark as read</button>'))
        [void]$sb.AppendLine('<span id="ackstatus" aria-live="polite"></span>')
        [void]$sb.AppendLine(('<span class="cfg">Future reports: <select id="cfgmode" aria-label="Acknowledgment mode for future reports"><option value="auto"' + $selAuto + '>automatic</option><option value="manual"' + $selManual + '>manual</option></select> after <input id="cfgsecs" type="number" min="3" max="3600" aria-label="Seconds before automatic acknowledgment" value="' + $ackSecsSafe + '"> s</span>'))
        [void]$sb.AppendLine('</div>')
        [void]$sb.Append('<script>')
        [void]$sb.Append($AckScript)
        [void]$sb.Append('</script>')
    }
    [void]$sb.AppendLine('</main>')

    [void]$sb.AppendLine('<footer>')
    [void]$sb.AppendLine((('<p>Generated by Windows Update Explainer v{0} on {1}. Fully self-contained file: it works offline and contains no trackers. Log: explainer.log in the app''s data folder (by default %LOCALAPPDATA%\Windows-Update-Explainer).</p>') -f $AppVersion, (Esc (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))))
    [void]$sb.AppendLine('</footer>')
    [void]$sb.AppendLine('</div>')
    [void]$sb.AppendLine('</body>')
    [void]$sb.AppendLine('</html>')
    return $sb.ToString()
}

function Register-StartupTask {
    param([string]$TaskName)
    if (-not $ScriptPath -or $ScriptPath -eq "") { throw "Cannot determine the app path to schedule" }
    $isExe = $ScriptPath.ToLowerInvariant().EndsWith(".exe")
    if ($isExe) {
        $action = New-ScheduledTaskAction -Execute $ScriptPath -Argument "-Boot"
    } else {
        $arg = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ScriptPath + '" -Boot'
        $action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument $arg
    }
    $trigger = New-ScheduledTaskTrigger -AtLogOn
    $settings = New-ScheduledTaskSettingsSet -Hidden -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable
    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings -Force | Out-Null
}

function Remove-LegacyAckProtocol {
    if (-not (Test-RegistryProvider)) { return }
    try {
        if (Test-Path "HKCU:\Software\Classes\wue-ack") {
            Remove-Item -Path "HKCU:\Software\Classes\wue-ack" -Recurse -Force -ErrorAction Stop
            Write-Log -Message "Removed the legacy wue-ack:// protocol handler from an earlier version (report pages now talk to the app's own loopback endpoint)"
        }
    } catch {
        Write-Log -Message ("Could not remove the legacy wue-ack:// protocol handler: " + $_.Exception.Message) -Level "WARN"
    }
}

function Register-Integration {
    param([string]$TaskName)
    Register-StartupTask -TaskName $TaskName
    Remove-LegacyAckProtocol
    Register-UninstallEntry
}

function Test-RegistryProvider {
    try { [void](Get-Item -Path "HKCU:\Software" -ErrorAction Stop); return $true } catch { return $false }
}

function Get-InstallRecord {
    if (-not (Test-RegistryProvider)) { return $null }
    try {
        $k = Get-ItemProperty -Path $InstallRegPath -ErrorAction Stop
        $app = [string]$k.AppPath
        $wd = [string]$k.WorkDir
        if ($app -eq "") { return $null }
        if ($wd -eq "") { $wd = Split-Path -Parent $app }
        return [pscustomobject]@{ AppPath = $app; WorkDir = $wd }
    } catch { return $null }
}

function Write-InstallRecord {
    param([string]$AppPath, [string]$WorkDir)
    if (-not (Test-RegistryProvider)) { return }
    try {
        New-Item -Path $InstallRegPath -Force | Out-Null
        Set-ItemProperty -Path $InstallRegPath -Name "AppPath" -Value $AppPath -ErrorAction Stop
        Set-ItemProperty -Path $InstallRegPath -Name "WorkDir" -Value $WorkDir -ErrorAction Stop
    } catch {
        Write-Log -Message ("Could not save the install record: " + $_.Exception.Message) -Level "WARN"
    }
}

function Clear-InstallRecord {
    if (-not (Test-RegistryProvider)) { return }
    try {
        if (Test-Path $InstallRegPath) { Remove-Item -Path $InstallRegPath -Recurse -Force -ErrorAction Stop }
    } catch {
        Write-Log -Message ("Could not remove the install record: " + $_.Exception.Message) -Level "WARN"
    }
}

function Get-UnstableAppDirs {
    $dirs = @()
    $downloads = ""
    try {
        $downloads = [string](New-Object -ComObject Shell.Application).NameSpace("shell:Downloads").Self.Path
    } catch { }
    if ([string]::IsNullOrWhiteSpace($downloads) -and -not [string]::IsNullOrWhiteSpace($env:USERPROFILE)) {
        $downloads = Join-Path $env:USERPROFILE "Downloads"
    }
    if (-not [string]::IsNullOrWhiteSpace($downloads)) { $dirs += $downloads }
    if (-not [string]::IsNullOrWhiteSpace($env:TEMP)) { $dirs += $env:TEMP }
    return @($dirs | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
}

function Test-UnstableAppDir {
    param([string]$Dir, $UnstableDirs = $null)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
    if ($null -eq $UnstableDirs) { $UnstableDirs = Get-UnstableAppDirs }
    foreach ($d in @($UnstableDirs)) {
        $dd = ([string]$d).TrimEnd('\\')
        if ($dd -ne "" -and ($Dir -ieq $dd -or $Dir.StartsWith($dd + '\', [StringComparison]::OrdinalIgnoreCase))) { return $true }
    }
    return $false
}

function Install-StableCopy {
    param([string]$Path, [string]$StableDir, $UnstableDirs = $null)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return $Path }
    if ([string]::IsNullOrWhiteSpace($StableDir)) { return $Path }
    $srcDir = Split-Path -Parent $Path
    if (-not (Test-UnstableAppDir -Dir $srcDir -UnstableDirs $UnstableDirs)) { return $Path }
    if ($srcDir.TrimEnd('\\') -ieq $StableDir.TrimEnd('\\')) { return $Path }
    $isExe = $Path.ToLowerInvariant().EndsWith(".exe")
    $isPs1 = $Path.ToLowerInvariant().EndsWith(".ps1")
    if (-not $isExe -and -not $isPs1) { return $Path }
    $target = Join-Path $StableDir $(if ($isExe) { "Windows-Update-Explainer.exe" } else { "Update-Explainer.ps1" })
    try {
        New-Item -ItemType Directory -Path $StableDir -Force | Out-Null
        $replace = $true
        if (Test-Path $target) {
            $srcStamp = (Get-Item -Path $Path -ErrorAction Stop).LastWriteTimeUtc
            $dstStamp = (Get-Item -Path $target -ErrorAction Stop).LastWriteTimeUtc
            if ($dstStamp -ge $srcStamp) { $replace = $false }
        }
        if ($replace) {
            Copy-Item -Path $Path -Destination $target -Force -ErrorAction Stop
            if ($isPs1) {
                foreach ($n in @("Update-Explainer.bat", "features.json")) {
                    $c = Join-Path $srcDir $n
                    if (Test-Path $c) {
                        try { Copy-Item -Path $c -Destination (Join-Path $StableDir $n) -Force -ErrorAction Stop } catch { Write-Log -Message ("Could not copy " + $n + " to the permanent location: " + $_.Exception.Message) -Level "WARN" }
                    }
                }
            }
        }
        return $target
    } catch {
        Write-Log -Message ("Could not install the app to the permanent location '" + $target + "': " + $_.Exception.Message + "; keeping the current location") -Level "WARN"
        return $Path
    }
}

function Register-UninstallEntry {
    param([string]$AppPath = "")
    if (-not (Test-RegistryProvider)) { return }
    if ([string]::IsNullOrWhiteSpace($AppPath)) { $AppPath = [string]$ScriptPath }
    if ([string]::IsNullOrWhiteSpace($AppPath)) { return }
    try {
        New-Item -Path $UninstallRegPath -Force | Out-Null
        Set-ItemProperty -Path $UninstallRegPath -Name "DisplayName" -Value "Windows Update Explainer" -ErrorAction Stop
        Set-ItemProperty -Path $UninstallRegPath -Name "DisplayVersion" -Value $AppVersion -ErrorAction Stop
        Set-ItemProperty -Path $UninstallRegPath -Name "DisplayIcon" -Value $AppPath -ErrorAction Stop
        Set-ItemProperty -Path $UninstallRegPath -Name "InstallLocation" -Value (Split-Path -Parent $AppPath) -ErrorAction Stop
        $un = ""
        if ($AppPath.ToLowerInvariant().EndsWith(".exe")) {
            $un = '"' + $AppPath + '" -Uninstall'
        } else {
            $un = 'powershell.exe -NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $AppPath + '" -Uninstall'
        }
        Set-ItemProperty -Path $UninstallRegPath -Name "UninstallString" -Value $un -ErrorAction Stop
        Set-ItemProperty -Path $UninstallRegPath -Name "NoModify" -Value 1 -Type DWord -ErrorAction Stop
        Set-ItemProperty -Path $UninstallRegPath -Name "NoRepair" -Value 1 -Type DWord -ErrorAction Stop
        Write-Log -Message ("Registered the Apps-installed entry (uninstall via Settings > Apps): " + $un)
    } catch {
        Write-Log -Message ("Could not save the Apps-installed entry: " + $_.Exception.Message) -Level "WARN"
    }
}

function Clear-UninstallEntry {
    if (-not (Test-RegistryProvider)) { return $false }
    try {
        if (Test-Path $UninstallRegPath) {
            Remove-Item -Path $UninstallRegPath -Force -ErrorAction Stop
            return $true
        }
    } catch {
        Write-Log -Message ("Could not remove the Apps-installed entry: " + $_.Exception.Message) -Level "WARN"
    }
    return $false
}

function Get-RegisteredTaskPath {
    try {
        $t = Get-ScheduledTask -TaskName $StartupTaskName -ErrorAction Stop
        $exe = [string]$t.Actions[0].Execute
        if ($exe -eq "") { return "" }
        if ($exe.ToLowerInvariant().EndsWith("powershell.exe")) {
            $arg = [string]$t.Actions[0].Arguments
            if ($arg -match '-File\s+"([^"]+)"') { return $Matches[1] }
            return ""
        }
        return $exe
    } catch { return "" }
}

function Move-UpgradeHistory {
    param([string]$OldWorkDir, [string]$NewWorkDir)
    $moved = @()
    if ([string]::IsNullOrWhiteSpace($OldWorkDir) -or [string]::IsNullOrWhiteSpace($NewWorkDir)) { return $moved }
    if ($OldWorkDir.TrimEnd('\') -ieq $NewWorkDir.TrimEnd('\')) { return $moved }
    foreach ($n in @("state.json", "config.json", "features.remote.json")) {
        $s = Join-Path $OldWorkDir $n
        $d = Join-Path $NewWorkDir $n
        if (Test-Path $s) {
            try {
                if (Test-Path $d) {
                    Remove-Item -Path $s -Force -ErrorAction Stop
                    Write-Log -Message ("Kept the newer '" + $n + "' already present in the data folder; discarded the older copy from the previous install")
                } else {
                    Move-Item -Path $s -Destination $d -Force -ErrorAction Stop
                    $moved += $n
                }
            } catch {
                Write-Log -Message ("Could not migrate " + $n + " from the previous install: " + $_.Exception.Message) -Level "WARN"
            }
        }
    }
    $oldLog = Join-Path $OldWorkDir "explainer.log"
    if (Test-Path $oldLog) {
        try {
            $oldLines = @(Get-Content -Path $oldLog -ErrorAction Stop | Where-Object { $_ -ne "" })
            if ($oldLines.Count -gt 0) { Add-Content -Path $LogPath -Value $oldLines -Encoding UTF8 }
            Remove-Item -Path $oldLog -Force -ErrorAction Stop
            $moved += "explainer.log"
        } catch {
            Write-Log -Message ("Could not merge the previous log: " + $_.Exception.Message) -Level "WARN"
        }
    }
    $oldReport = Join-Path $OldWorkDir "report.html"
    if (Test-Path $oldReport) {
        try { Remove-Item -Path $oldReport -Force -ErrorAction Stop } catch { }
    }
    if (Test-Path (Join-Path $OldWorkDir ".write-probe")) {
        try { Remove-Item -Path (Join-Path $OldWorkDir ".write-probe") -Force -ErrorAction Stop } catch { }
    }
    return $moved
}

function Test-SafeAppPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    $fixed = ($Path -replace '/+', '\')
    $sep = $fixed.LastIndexOf('\')
    if ($sep -lt 1) { return $false }
    $name = $fixed.Substring($sep + 1)
    $dir = $fixed.Substring(0, $sep).TrimEnd('\')
    if ($name -ine "Windows-Update-Explainer.exe" -and $name -ine "Update-Explainer.ps1") { return $false }
    if ($dir -eq "" -or $dir -imatch '^[A-Za-z]:$' -or $dir -eq "\") { return $false }
    foreach ($sysDir in @([Environment]::GetEnvironmentVariable("SystemRoot"), [Environment]::GetEnvironmentVariable("ProgramFiles"), [Environment]::GetEnvironmentVariable("ProgramFiles(x86)"))) {
        if ($sysDir) {
            $sysFixed = ($sysDir -replace '/+', '\').TrimEnd('\')
            if ($dir.StartsWith($sysFixed + "\", [StringComparison]::OrdinalIgnoreCase)) { return $false }
        }
    }
    return $true
}

function Remove-OldAppFile {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return }
    if (-not (Test-SafeAppPath -Path $Path)) {
        Write-Log -Message ("Refusing to remove the previous version file '" + $Path + "': it does not look like one of our app files in a safe location (the install record may be tampered with); delete it manually if you recognize it") -Level "WARN"
        return
    }
    $dir = Split-Path -Parent $Path
    $deleted = @()
    try {
        Remove-Item -Path $Path -Force -ErrorAction Stop
        $deleted += [System.IO.Path]::GetFileName($Path)
    } catch {
        Write-Log -Message ("Could not remove the previous version file '" + $Path + "' (" + $_.Exception.Message + "); delete it manually") -Level "WARN"
        return
    }
    if ($Path.ToLowerInvariant().EndsWith(".ps1")) {
        foreach ($n in @("Update-Explainer.bat", "features.json")) {
            $p = Join-Path $dir $n
            if (Test-Path $p) {
                try { Remove-Item -Path $p -Force -ErrorAction Stop; $deleted += $n } catch { Write-Log -Message ("Could not remove " + $p + ": " + $_.Exception.Message) -Level "WARN" }
            }
        }
    }
    Write-Log -Message ("Previous version removed: " + ($deleted -join ", "))
}

function Invoke-UpgradeCleanup {
    if ([string]::IsNullOrWhiteSpace($ScriptPath)) { return $false }
    $record = Get-InstallRecord
    $oldPath = ""
    if ($record) { $oldPath = $record.AppPath }
    if ($oldPath -eq "") { $oldPath = Get-RegisteredTaskPath }
    if ($oldPath -eq "" -or $oldPath -ieq $ScriptPath) {
        if ($oldPath -ieq $ScriptPath) { Write-InstallRecord -AppPath $ScriptPath -WorkDir $WorkDir }
        return $false
    }
    if (-not (Test-Path $oldPath)) {
        Write-Log -Message ("The previously recorded install at '" + $oldPath + "' no longer exists; taking over")
        Write-InstallRecord -AppPath $ScriptPath -WorkDir $WorkDir
        return $false
    }
    if (-not (Test-SafeAppPath -Path $oldPath)) {
        Write-Log -Message ("Refusing to treat '" + $oldPath + "' as a previous install: it does not look like one of our app files in a safe location (the install record may be tampered with)") -Level "WARN"
        Write-InstallRecord -AppPath $ScriptPath -WorkDir $WorkDir
        return $false
    }
    if ($Quiet -or $Boot) {
        Write-Log -Message ("Previous install found at '" + $oldPath + "'; automatic replacement runs only in a visible run. Run the app normally (or with -Force) to replace it.") -Level "WARN"
        return $false
    }
    $confirmed = Show-ConfirmPopup -Message ("A previous Windows Update Explainer install was found at:" + [Environment]::NewLine + $oldPath + [Environment]::NewLine + [Environment]::NewLine + "Replace it with this version? Your acknowledgment history and settings are kept and the old file is removed automatically.")
    if (-not $confirmed) {
        Write-Log -Message ("User chose to keep the previous install at '" + $oldPath + "'; no migration was done")
        return $false
    }
    Write-Log -Message ("Replacing the previous install at '" + $oldPath + "'")
    $oldWorkDir = ""
    if ($record) { $oldWorkDir = $record.WorkDir }
    if ($oldWorkDir -eq "" -or -not (Test-Path $oldWorkDir)) {
        $candidate = Split-Path -Parent $oldPath
        if (Test-Path $candidate) { $oldWorkDir = $candidate } else { $oldWorkDir = "" }
    }
    if ($oldWorkDir -ne "") {
        $moved = Move-UpgradeHistory -OldWorkDir $oldWorkDir -NewWorkDir $WorkDir
        if ($moved.Count -gt 0) { Write-Log -Message ("Kept from the previous install: " + ($moved -join ", ")) }
    }
    try {
        Register-Integration -TaskName $StartupTaskName
        Write-Log -Message "Startup task now points at this version"
    } catch {
        Write-Log -Message ("Could not re-point the integration at this version: " + $_.Exception.Message) -Level "WARN"
    }
    Remove-OldAppFile -Path $oldPath
    Write-InstallRecord -AppPath $ScriptPath -WorkDir $WorkDir
    Show-InfoPopup -Message ("Windows Update Explainer has been updated to v" + $AppVersion + "." + [Environment]::NewLine + [Environment]::NewLine + "The previous version was removed automatically. Your acknowledgment history and settings were kept.")
    return $true
}

function Remove-AppFiles {
    param([string]$Path, $StartedAt = $null)
    $removed = @()
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return $removed }
    if (-not (Test-SafeAppPath -Path $Path)) {
        Write-Log -Message ("Refusing to remove app files at '" + $Path + "': the path does not look like one of our app files in a safe location; delete it manually if you recognize it") -Level "WARN"
        return $removed
    }
    if ($Path.ToLowerInvariant().EndsWith(".exe")) {
        if ($null -ne $StartedAt) {
            try {
                $exeItem = Get-Item -Path $Path -ErrorAction Stop
                if ($exeItem.LastWriteTime -gt $StartedAt) {
                    Write-Log -Message ("The EXE at '" + $Path + "' was modified after this uninstall started (fresh download?); leaving it in place") -Level "WARN"
                    return $removed
                }
            } catch { }
        }
        $argLine = '/c ping -n 4 127.0.0.1 >nul & del /f /q "' + $Path + '"'
        try {
            Start-Process -FilePath $env:ComSpec -ArgumentList $argLine -WindowStyle Hidden -ErrorAction Stop
            $removed += [System.IO.Path]::GetFileName($Path) + " (after this window closes)"
        } catch {
            Write-Log -Message ("Could not schedule the removal of the app EXE itself: " + $_.Exception.Message + "; delete it manually") -Level "WARN"
        }
        return $removed
    }
    $dir = Split-Path -Parent $Path
    foreach ($n in @("Update-Explainer.ps1", "Update-Explainer.bat", "features.json")) {
        $p = Join-Path $dir $n
        if (Test-Path $p) {
            try {
                Remove-Item -Path $p -Force -ErrorAction Stop
                $removed += $n
            } catch {
                Write-Log -Message ("Could not delete " + $p + ": " + $_.Exception.Message) -Level "WARN"
            }
        }
    }
    try {
        if (@(Get-ChildItem -Path $dir -Force -ErrorAction Stop).Count -eq 0) {
            Remove-Item -Path $dir -Force -ErrorAction Stop
            $removed += "app folder"
        }
    } catch { }
    return $removed
}

function Invoke-Uninstall {
    $uninstallStartedAt = Get-Date
    $done = @()
    $recordedInstall = Get-InstallRecord
    try {
        Unregister-ScheduledTask -TaskName $StartupTaskName -Confirm:$false -ErrorAction Stop
        $done += ("logon task '" + $StartupTaskName + "'")
    } catch {
        Write-Log -Message ("Logon task could not be removed (it may not exist): " + $_.Exception.Message) -Level "WARN"
    }
    try {
        if (Test-Path "HKCU:\Software\Classes\wue-ack") {
            Remove-Item -Path "HKCU:\Software\Classes\wue-ack" -Recurse -Force -ErrorAction Stop
            $done += "wue-ack:// protocol handler"
        }
    } catch {
        Write-Log -Message ("Could not remove the wue-ack:// protocol handler: " + $_.Exception.Message) -Level "WARN"
    }
    Clear-InstallRecord
    $done += "install record"
    if (Clear-UninstallEntry) { $done += "Installed-apps entry" }
    foreach ($f in @($ReportPath, $StatePath, $ConfigPath, $RemoteDbCachePath)) {
        try {
            if (Test-Path $f) {
                Remove-Item -Path $f -Force -ErrorAction Stop
                $done += [System.IO.Path]::GetFileName($f)
            }
        } catch {
            Write-Log -Message ("Could not delete " + $f + ": " + $_.Exception.Message) -Level "WARN"
        }
    }
    Write-Log -Message ("Uninstalled: " + $done -join "; ")
    $appRemoved = Remove-AppFiles -Path $ScriptPath -StartedAt $uninstallStartedAt
    $extraPath = ""
    if ($recordedInstall -and -not [string]::IsNullOrWhiteSpace($recordedInstall.AppPath)) { $extraPath = [string]$recordedInstall.AppPath }
    if ($extraPath -ne "" -and $extraPath -ine $ScriptPath) {
        $extraRemoved = Remove-AppFiles -Path $extraPath -StartedAt $uninstallStartedAt
        if (@($extraRemoved).Count -gt 0) {
            Write-Log -Message ("App files removed from the permanent location as well: " + ($extraRemoved -join ", "))
            $appRemoved = @($appRemoved) + @($extraRemoved)
        }
    }
    if (@($appRemoved).Count -gt 0) {
        Write-Log -Message ("App files removed: " + ($appRemoved -join ", "))
    }
    try {
        if (Test-Path $LogPath) { Remove-Item -Path $LogPath -Force -ErrorAction Stop }
    } catch { }
}

$ScriptPath = $MyInvocation.MyCommand.Path
if (-not $ScriptPath) { $ScriptPath = "" }
if ($ScriptPath -ne "") {
    $ScriptDir = Split-Path -Parent $ScriptPath
} else {
    $ScriptDir = (Get-Location).Path
}
$BundledDbPath = Join-Path $ScriptDir "features.json"
$WorkDir = Get-WorkDir -PreferredDir (Get-DefaultWorkDir) -FallbackDir $ScriptDir
$RemoteDbCachePath = Join-Path $WorkDir "features.remote.json"
$StatePath = Join-Path $WorkDir "state.json"
$ConfigPath = Join-Path $WorkDir "config.json"
$LogPath = Join-Path $WorkDir "explainer.log"
$ReportPath = Join-Path $WorkDir "report.html"
$stabilizedTo = ""
if (-not $Uninstall -and $Ack -eq "") {
    $stablePath = Install-StableCopy -Path $ScriptPath -StableDir $WorkDir
    if ($stablePath -ne "" -and $stablePath -ne $ScriptPath) {
        $stabilizedTo = $stablePath
        $ScriptPath = $stablePath
        $ScriptDir = Split-Path -Parent $ScriptPath
        $BundledDbPath = Join-Path $ScriptDir "features.json"
        Write-Log -Message ("App installed permanently at '" + $ScriptPath + "' (it was launched from an unreliable folder); the downloaded copy can be deleted")
    }
}
$movedLegacy = Move-LegacyWorkFiles -OldDir $ScriptDir -NewDir $WorkDir
if (@($movedLegacy).Count -gt 0) {
    Write-Log -Message ("Moved the generated files previously kept next to the app into " + $WorkDir + ": " + ($movedLegacy -join ", "))
}

function Invoke-Ack {
    param([string]$Payload, [switch]$NoPopups)
    $p = $Payload.Trim().Trim('"').Trim("'")
    if ($p -match '^wue-ack://config(/|\?)') {
        $cfgRes = ConvertFrom-ConfigPayload -Payload $p
        if (-not $cfgRes.Ok) {
            Write-Log -Message ("Rejected config payload: " + $cfgRes.Error) -Level "WARN"
            return 1
        }
        $stateCfg = Read-State
        $knownCfgIds = @()
        if ($stateCfg) { $knownCfgIds = ConvertTo-SafeArray (Get-CardProperty $stateCfg "recentReportIds") }
        $lastCfgId = [string](Get-CardProperty $stateCfg "lastReportId")
        if ($lastCfgId -ne "") { $knownCfgIds += $lastCfgId }
        $knownCfgIds = @($knownCfgIds | Where-Object { $_ -ne "" } | Select-Object -Unique)
        if ($knownCfgIds -notcontains $cfgRes.ReportId) {
            Write-Log -Message ("Rejected config payload: report id is not one of the reports recently issued on this PC (known: " + ($knownCfgIds -join ", ") + "); the link did not come from one of our report pages, so the ack settings are unchanged") -Level "WARN"
            return 1
        }
        $cfg = Read-Config
        if ($cfgRes.Mode -ne "") { $cfg.ackMode = $cfgRes.Mode }
        if ($cfgRes.Seconds -ge 0) { $cfg.ackSeconds = $cfgRes.Seconds }
        Write-Config -Config $cfg
        Write-Log -Message ("Ack configuration updated via report page (report " + $cfgRes.ReportId + "): ackMode=" + $cfg.ackMode + ", ackSeconds=" + $cfg.ackSeconds + " (saved to " + $ConfigPath + ")")
        return 0
    }
    $ackResult = ConvertFrom-AckPayload -Payload $Payload
    if (-not $ackResult.Ok) {
        Write-Log -Message ("Rejected ack payload: " + $ackResult.Error + " (the report page shows its own status; nothing is marked as read)") -Level "WARN"
        return 1
    }
    $osInfoAck = Get-OsInfo
    $kbListAck = Get-InstalledKbs
    $stateAck = Read-State
    $acked = @()
    $startupReg = $false
    $recentAckIds = @()
    $stamp = ""
    $rid = ""
    if ($stateAck) {
        if ($null -ne (Get-CardProperty $stateAck "acknowledgedKbs")) {
            $acked = ConvertTo-SafeArray (Get-CardProperty $stateAck "acknowledgedKbs")
        } elseif ($stateAck.PSObject.Properties["kbs"]) {
            $acked = ConvertTo-SafeArray (Get-CardProperty $stateAck "kbs")
        }
        $startupReg = [bool](Get-CardProperty $stateAck "startupTaskRegistered")
        $stamp = [string](Get-CardProperty $stateAck "remoteDbStamp")
        $rid = [string](Get-CardProperty $stateAck "lastReportId")
        $recentAckIds = ConvertTo-SafeArray (Get-CardProperty $stateAck "recentReportIds")
    }
    $knownReportIds = @($recentAckIds)
    if ($rid -ne "") { $knownReportIds += $rid }
    $knownReportIds = @($knownReportIds | Where-Object { $_ -ne "" } | Select-Object -Unique)
    if ($knownReportIds -notcontains $ackResult.ReportId) {
        Write-Log -Message ("Rejected ack payload: report id is not one of the reports recently issued on this PC (known: " + ($knownReportIds -join ", ") + "); the page was superseded by a newer report, so nothing was marked as read") -Level "WARN"
        if (-not $NoPopups) {
            Show-ErrorPopup -Message ("Windows Update Explainer could not mark this report as read." + [Environment]::NewLine + [Environment]::NewLine + "The page you clicked was superseded by a newer report. Regenerate the report (run the app again, or with -Force) and use its button; the updates stay listed until then.")
        }
        return 1
    }
    $installedIds = @($kbListAck | ForEach-Object { $_.Id })
    $newlyAcked = @()
    foreach ($kb in $ackResult.Kbs) {
        if ($installedIds -contains $kb -and $acked -notcontains $kb) {
            $acked += $kb
            $newlyAcked += $kb
        }
    }
    $pruned = Get-PrunedStateFields -Acknowledged $acked -InstalledIds $installedIds
    try {
        Write-State -OsInfo $osInfoAck -AcknowledgedKbs $pruned.AcknowledgedKbs -RemoteDbStamp $stamp -LastReportId $rid -StartupRegistered $startupReg -RecentReportIds $recentAckIds
    } catch {
        Write-Log -Message ("Could not save the acknowledgment: " + $_.Exception.Message) -Level "ERROR"
        if (-not $NoPopups) { Show-ErrorPopup -Message ("Windows Update Explainer could not save the acknowledgment." + [Environment]::NewLine + [Environment]::NewLine + "Reason: " + $_.Exception.Message + [Environment]::NewLine + [Environment]::NewLine + "Details are in explainer.log. Try again from a fresh report (-Force).") }
        return 1
    }
    Write-Log -Message ("Acknowledged via report page (report " + $ackResult.ReportId + ", source " + $ackResult.Source + "): " + $(if ($newlyAcked.Count -gt 0) { $newlyAcked -join ", " } else { "nothing new" }) + " - confirmed to the user")
    if (-not $NoPopups -and $ackResult.Source -ne "auto") {
        Show-InfoPopup -Message ("Marked as read - thank you." + [Environment]::NewLine + [Environment]::NewLine + "This report will not be listed again for the updates it covered; you can close the report page.")
    }
    return 0
}

try {
    Limit-LogSize
    Write-Log -Message ("Windows Update Explainer v" + $AppVersion + " starting (Force=" + $Force + ", Quiet=" + $Quiet + ", RefreshDb=" + $RefreshDb + ", Boot=" + $Boot + ", RegisterStartup=" + $RegisterStartup + ", Uninstall=" + $Uninstall + ", Ack=" + ($Ack -ne "") + ")")
    if ($Uninstall) {
        Invoke-Uninstall
        exit 0
    }
    if ($Ack -ne "") {
        exit (Invoke-Ack -Payload $Ack)
    }
    [void](Invoke-UpgradeCleanup)
    $cfg = Read-Config
    if (-not (Test-Path $ConfigPath)) {
        try { Write-Config -Config $cfg } catch { Write-Log -Message ("Could not write default config: " + $_.Exception.Message) -Level "WARN" }
    }
    if ($AckMode -ne "" -or $AckSeconds -ne 0) {
        if ($AckMode -ne "" -and $AckMode -notin @("auto", "manual")) {
            Write-Log -Message ("Invalid -AckMode '" + $AckMode + "' (use auto or manual)") -Level "ERROR"
            exit 1
        }
        if ($AckSeconds -ne 0 -and ($AckSeconds -lt 3 -or $AckSeconds -gt 3600)) {
            Write-Log -Message ("Invalid -AckSeconds " + $AckSeconds + " (use 3-3600)") -Level "ERROR"
            exit 1
        }
        if ($AckMode -ne "") { $cfg.ackMode = $AckMode }
        if ($AckSeconds -ne 0) { $cfg.ackSeconds = $AckSeconds }
        Write-Config -Config $cfg
        Write-Log -Message ("Ack configuration saved to " + $ConfigPath + ": ackMode=" + $cfg.ackMode + ", ackSeconds=" + $cfg.ackSeconds + " (default is auto/30)")
        exit 0
    }
    $newlyRegistered = $false
    $startupRegistered = $false
    if ($RegisterStartup) {
        try {
            Register-Integration -TaskName $StartupTaskName
            $startupRegistered = $true
            $newlyRegistered = $true
            Write-Log -Message ("Integration registered: logon task '" + $StartupTaskName + "' (runs with -Boot); any legacy wue-ack:// protocol handler is removed")
        } catch {
            Write-Log -Message ("Could not register integration: " + $_.Exception.Message) -Level "WARN"
        }
    }
    $osInfo = Get-OsInfo
    Write-Log -Message ("OS: version " + $osInfo.DisplayVersion + ", build " + $osInfo.FullBuild + ", edition " + $osInfo.Edition + ", Windows11=" + $osInfo.IsWindows11 + ", Insider=" + $osInfo.IsInsider)
    $kbList = Get-InstalledKbs
    $state = Read-State
    if ($state) { $startupRegistered = [bool](Get-CardProperty $state "startupTaskRegistered") }
    $acknowledged = @()
    if ($state) {
        if ($null -ne (Get-CardProperty $state "acknowledgedKbs")) {
            $acknowledged = ConvertTo-SafeArray (Get-CardProperty $state "acknowledgedKbs")
        } elseif ($state.PSObject.Properties["kbs"]) {
            $acknowledged = ConvertTo-SafeArray (Get-CardProperty $state "kbs")
        }
    }
    $cachedStamp = ""
    if ($state) { $cachedStamp = [string](Get-CardProperty $state "remoteDbStamp") }
    $lastReportId = ""
    if ($state) { $lastReportId = [string](Get-CardProperty $state "lastReportId") }
    $recentReportIds = @()
    if ($state) { $recentReportIds = ConvertTo-SafeArray (Get-CardProperty $state "recentReportIds") }
    $installedIds = @($kbList | ForEach-Object { $_.Id })
    $pendingKbIds = @()
    foreach ($kb in $kbList) {
        if ($acknowledged -notcontains $kb.Id) { $pendingKbIds += $kb.Id }
    }
    $dbResult = Get-FeatureDb -CachedStamp $cachedStamp
    $db = $dbResult.Db
    Write-Log -Message ("Feature DB loaded from: " + $dbResult.Source)
    $appUpdateAvailable = $false
    $latestAppVersion = ""
    try {
        if ($db -and $db.PSObject.Properties["meta"] -and $db.meta) {
            $latestAppVersion = [string](Get-CardProperty $db.meta "latestAppVersion")
            if ($latestAppVersion -ne "" -and ([version]$latestAppVersion -gt [version]$AppVersion)) { $appUpdateAvailable = $true }
        }
    } catch {
        Write-Log -Message "Could not compare the app version against the DB announcement" -Level "WARN"
    }
    if ($appUpdateAvailable) {
        Write-Log -Message ("New app version announced by the feature DB: v" + $latestAppVersion + " (this install is v" + $AppVersion + "); the report opens to show it")
    }
    $shouldShow = $Force -or ($null -eq $state) -or ($pendingKbIds.Count -gt 0) -or $appUpdateAvailable
    if (-not $shouldShow) {
        $pruned = Get-PrunedStateFields -Acknowledged $acknowledged -InstalledIds $installedIds
        $recentReportIds = @($recentReportIds | Where-Object { $_ -ne "" })
        Write-State -OsInfo $osInfo -AcknowledgedKbs $pruned.AcknowledgedKbs -RemoteDbStamp $dbResult.RemoteStamp -LastReportId $lastReportId -StartupRegistered $startupRegistered -RecentReportIds $recentReportIds
        Write-Log -Message "All installed updates are acknowledged; the report is not shown again (use -Force to rebuild anyway)"
        exit 0
    }
    $reportId = New-ReportId
    $recentReportIds = @(@($recentReportIds | Where-Object { $_ -ne "" }) + $reportId | Select-Object -Last 5)
    $ackListener = $null
    $ackPort = 0
    if ($pendingKbIds.Count -gt 0 -and -not $Quiet) {
        try {
            $ackListener = New-AckListener
            $ackPort = $ackListener.Port
            Write-Log -Message ("Mark-as-read endpoint listening on 127.0.0.1:" + $ackPort + " (the report page uses it; no external process is launched)")
        } catch {
            $ackListener = $null
            $ackPort = 0
            Write-Log -Message ("Could not start the mark-as-read endpoint: " + $_.Exception.Message + " (the report page will explain how to acknowledge without it)") -Level "WARN"
        }
    }
    $reportHtml = New-ReportHtml -OsInfo $osInfo -KbList $kbList -PendingKbIds $pendingKbIds -Db $db -DbSource $dbResult.Source -State $state -AckMode $cfg.ackMode -AckSeconds $cfg.ackSeconds -ReportId $reportId -AckPort $ackPort
    Set-Content -Path $ReportPath -Value $reportHtml -Encoding UTF8
    Write-Log -Message ("Report written: " + $ReportPath + " (" + $pendingKbIds.Count + " update(s) waiting for review, report id " + $reportId + ")")
    if (-not $Boot -and -not $startupRegistered) {
        try {
            Register-Integration -TaskName $StartupTaskName
            $startupRegistered = $true
            $newlyRegistered = $true
            Write-Log -Message ("Integration registered: logon task '" + $StartupTaskName + "' (runs with -Boot); any legacy wue-ack:// protocol handler is removed; run once with -RegisterStartup to force re-registration")
        } catch {
            Write-Log -Message ("Could not register integration: " + $_.Exception.Message) -Level "WARN"
        }
    }
    $pruned = Get-PrunedStateFields -Acknowledged $acknowledged -InstalledIds $installedIds
    Write-State -OsInfo $osInfo -AcknowledgedKbs $pruned.AcknowledgedKbs -RemoteDbStamp $dbResult.RemoteStamp -LastReportId $reportId -StartupRegistered $startupRegistered -RecentReportIds $recentReportIds

    if ($newlyRegistered) {
        Show-InfoPopup -Message ("Windows Update Explainer has been installed on this PC." + [Environment]::NewLine + [Environment]::NewLine + "It runs quietly at every logon and opens a report (like the one opening now) only when updates you have not acknowledged yet are installed. No action is needed." + [Environment]::NewLine + [Environment]::NewLine + "The app is listed under Settings > Apps > Installed apps; uninstall it from there, or by running this app again with -Uninstall.")
    }
    if ($stabilizedTo -ne "" -and -not $Quiet -and -not $Boot) {
        Show-InfoPopup -Message ("Windows Update Explainer was launched from a temporary folder, so it installed itself permanently at:" + [Environment]::NewLine + [Environment]::NewLine + $stabilizedTo + [Environment]::NewLine + [Environment]::NewLine + "Everything (logon task, report page buttons, Apps-installed entry) now points at that location, and the logon task runs it from there. You can safely delete the copy you downloaded; your acknowledgment history is kept either way.")
    }
    if (-not $Quiet) {
        try { Invoke-Item -Path $ReportPath } catch { try { Start-Process -FilePath $ReportPath } catch { Write-Log -Message "Could not open report automatically; open report.html manually" -Level "WARN" } }
    }
    if ($null -ne $ackListener) {
        Invoke-AckListener -ListenerInfo $ackListener
    }
    Write-Log -Message "Done"
    exit 0
} catch {
    $msg = "Unexpected failure: " + $_.Exception.Message
    Write-Log -Message $msg -Level "ERROR"
    Show-ErrorPopup -Message $msg
    if (-not $Quiet -and -not $Boot) {
        try {
            if ($Host.Name -eq "ConsoleHost") { Read-Host "Press Enter to close this window" }
        } catch { }
    }
    exit 1
}
