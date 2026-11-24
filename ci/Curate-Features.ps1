[CmdletBinding()]
param(
    [string]$MergePath,
    [switch]$ValidateOnly,
    [string[]]$Kbs,
    [string[]]$Versions
)

$ErrorActionPreference = "Stop"

$CommonPath = Join-Path $PSScriptRoot "Common.psm1"
if (-not (Test-Path -Path $CommonPath)) {
    throw ("Required module Common.psm1 not found next to this script: " + $CommonPath)
}
Import-Module -Name $CommonPath -Force

$RepoRoot = Split-Path -Parent $PSScriptRoot
$DbPath = Join-Path $RepoRoot "db" "features.json"
$DocsDbPath = Join-Path $RepoRoot "docs" "features.json"
$AppDbPath = Join-Path $RepoRoot "app" "features.json"
$InboxPath = Join-Path $RepoRoot "inbox.json"
$UpdateHistoryUrl = "https://support.microsoft.com/en-us/servicing/os/windows-11/2026/09/windows-11-version-26h2-update-history"

function ConvertTo-SafeArray {
    param($Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
}

function Read-Db {
    param([string]$Path)
    if (-not (Test-Path -Path $Path)) { throw ("Database file not found: " + $Path) }
    return (Get-Content -Raw -Path $Path -Encoding UTF8 | ConvertFrom-Json)
}

function Get-AllCardIds {
    param($Db)
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    if ($Db.PSObject.Properties["versions"] -and $Db.versions) {
        foreach ($v in $Db.versions.PSObject.Properties) {
            foreach ($card in (ConvertTo-SafeArray $v.Value.cards)) {
                if ($card -and $card.PSObject.Properties["id"]) { [void]$seen.Add([string]$card.id) }
            }
        }
    }
    if ($Db.PSObject.Properties["updates"] -and $Db.updates) {
        foreach ($u in $Db.updates.PSObject.Properties) {
            foreach ($card in (ConvertTo-SafeArray $u.Value.cards)) {
                if ($card -and $card.PSObject.Properties["id"]) { [void]$seen.Add([string]$card.id) }
            }
        }
    }
    return $seen
}

function Merge-CardIntoList {
    param([object]$List, [object]$Card)
    $newList = @()
    $replaced = $false
    foreach ($c in (ConvertTo-SafeArray $List)) {
        if ($null -ne $c -and [string]$c.id -eq [string]$Card.id) {
            $newList += $Card
            $replaced = $true
        } elseif ($null -ne $c) {
            $newList += $c
        }
    }
    if (-not $replaced) { $newList += $Card }
    return , $newList
}

function Ensure-UpdateEntry {
    param($Db, [string]$Kb)
    $prop = $Db.updates.PSObject.Properties[$Kb]
    if (-not $prop) {
        $Db.updates | Add-Member -MemberType NoteProperty -Name $Kb -Value ([pscustomobject]@{
            build = ""
            date = ""
            cards = @()
            knownIssues = @()
        })
    }
    return $Db.updates.PSObject.Properties[$Kb].Value
}

function Ensure-VersionEntry {
    param($Db, [string]$VersionKey)
    $prop = $Db.versions.PSObject.Properties[$VersionKey]
    if (-not $prop) {
        $Db.versions | Add-Member -MemberType NoteProperty -Name $VersionKey -Value ([pscustomobject]@{
            name = $VersionKey
            cards = @()
            notes = ""
        })
    }
    return $Db.versions.PSObject.Properties[$VersionKey].Value
}

function Invoke-Scan {
    $db = Read-Db -Path $DbPath
    $expectedKbs = @()
    if ($Kbs -and $Kbs.Count -gt 0) {
        $expectedKbs = @($Kbs | ForEach-Object { ([string]$_).ToUpperInvariant() })
    } else {
        try {
            $html = (Invoke-WebRequest -Uri $UpdateHistoryUrl -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop).Content
            $expectedKbs = @([regex]::Matches($html, 'KB\d{6,8}') | ForEach-Object { $_.Value.ToUpperInvariant() } | Sort-Object -Unique)
        } catch {
            Write-Warning ("Could not fetch Microsoft update history (" + $_.Exception.Message + "). Pass -Kbs explicitly.")
        }
    }
    $expectedVersions = @("26H2")
    if ($Versions -and $Versions.Count -gt 0) { $expectedVersions = @($Versions) }
    $missingKbs = @()
    foreach ($kb in $expectedKbs) {
        if (-not $db.updates.PSObject.Properties[$kb]) {
            $missingKbs += [ordered]@{
                kb = $kb
                sources = [ordered]@{
                    microsoftSupportKb = ("https://support.microsoft.com/help/" + $kb)
                    microsoftUpdateHistory = $UpdateHistoryUrl
                    winCentralSearch = ("https://thewincentral.com/?s=" + $kb)
                }
            }
        }
    }
    $missingVersions = @()
    foreach ($vk in $expectedVersions) {
        if (-not $db.versions.PSObject.Properties[$vk]) {
            $lower = $vk.ToLowerInvariant()
            $missingVersions += [ordered]@{
                version = $vk
                sources = [ordered]@{
                    microsoftLearn = ("https://learn.microsoft.com/en-us/windows/whats-new/whats-new-windows-11-version-" + $lower)
                    microsoftUpdateHistory = $UpdateHistoryUrl
                }
            }
        }
    }
    $inbox = [ordered]@{
        generated = (Get-Date -Format "yyyy-MM-dd HH:mm:ss")
        instructions = "Paste this file into a chat with an AI, ask it to produce cards.json in the documented schema, then run: .\ci\Curate-Features.ps1 -MergePath .\cards.json"
        missingKbs = $missingKbs
        missingVersions = $missingVersions
    }
    $inbox | ConvertTo-Json -Depth 10 | Set-Content -Path $InboxPath -Encoding UTF8
    Write-Host ("SCAN complete: " + $missingKbs.Count + " missing KB(s), " + $missingVersions.Count + " missing version(s). Written to " + $InboxPath)
    foreach ($m in $missingKbs) { Write-Host ("  missing KB: " + $m.kb) }
    foreach ($m in $missingVersions) { Write-Host ("  missing version: " + $m.version) }
}

function Invoke-Merge {
    param([string]$Path)
    if (-not (Test-Path -Path $Path)) { throw ("Merge file not found: " + $Path) }
    $candidates = Get-Content -Raw -Path $Path -Encoding UTF8 | ConvertFrom-Json
    $db = Read-Db -Path $DbPath
    $seen = Get-AllCardIds -Db $db
    $added = 0
    $replaced = 0
    if ($candidates.PSObject.Properties["versions"] -and $candidates.versions) {
        foreach ($v in $candidates.versions.PSObject.Properties) {
            $verKey = $v.Name
            $target = Ensure-VersionEntry -Db $db -VersionKey $verKey
            if ($v.Value.PSObject.Properties["name"] -and $v.Value.name) {
                $target.name = ConvertTo-Ascii -Text $v.Value.name
            }
            if ($v.Value.PSObject.Properties["notes"] -and $null -ne $v.Value.notes) {
                $target.notes = ConvertTo-Ascii -Text $v.Value.notes
            }
            foreach ($rawCard in (ConvertTo-SafeArray $v.Value.cards)) {
                if (-not $rawCard) { continue }
                $card = ConvertTo-AsciiCard -Card $rawCard
                $existed = $seen.Contains([string]$card.id)
                if ($existed) {
                    Test-Card -Card $card | Out-Null
                } else {
                    Test-Card -Card $card -SeenIds $seen | Out-Null
                }
                $target.cards = Merge-CardIntoList -List $target.cards -Card $card
                if ($existed) { $replaced++ } else { $added++ }
            }
        }
    }
    if ($candidates.PSObject.Properties["updates"] -and $candidates.updates) {
        foreach ($u in $candidates.updates.PSObject.Properties) {
            $kb = ([string]$u.Name).ToUpperInvariant()
            if ($kb -notmatch '^KB\d+$') { throw ("Invalid update key '" + $u.Name + "' in merge file (expected KB<number>)") }
            $target = Ensure-UpdateEntry -Db $db -Kb $kb
            if ($u.Value.PSObject.Properties["build"] -and $null -ne $u.Value.build) {
                $target.build = ConvertTo-Ascii -Text $u.Value.build
            }
            if ($u.Value.PSObject.Properties["date"] -and $null -ne $u.Value.date) {
                $target.date = ConvertTo-Ascii -Text $u.Value.date
            }
            foreach ($rawCard in (ConvertTo-SafeArray $u.Value.cards)) {
                if (-not $rawCard) { continue }
                $card = ConvertTo-AsciiCard -Card $rawCard
                $existed = $seen.Contains([string]$card.id)
                if ($existed) {
                    Test-Card -Card $card | Out-Null
                } else {
                    Test-Card -Card $card -SeenIds $seen | Out-Null
                }
                $target.cards = Merge-CardIntoList -List $target.cards -Card $card
                if ($existed) { $replaced++ } else { $added++ }
            }
            if ($u.Value.PSObject.Properties["knownIssues"] -and $null -ne $u.Value.knownIssues) {
                $kiWrapper = [pscustomobject]@{ knownIssues = @($u.Value.knownIssues) }
                $kiWrapper = ConvertTo-AsciiUpdate -Update $kiWrapper
                $target.knownIssues = $kiWrapper.knownIssues
            }
        }
    }
    $stamp = Set-FreshnessStamp -Database $db
    Write-Host ("Freshness stamp: meta.updatedAt = " + $stamp)
    Test-Database -InputObject $db | Out-Null
    $json = $db | ConvertTo-Json -Depth 16
    Set-Content -Path $DbPath -Value $json -Encoding UTF8
    Copy-Item -Path $DbPath -Destination $DocsDbPath -Force
    Copy-Item -Path $DbPath -Destination $AppDbPath -Force
    Test-Database -Path $DbPath | Out-Null
    Test-Database -Path $DocsDbPath | Out-Null
    Test-Database -Path $AppDbPath | Out-Null
    Write-Host ("MERGE complete: " + $added + " card(s) added, " + $replaced + " replaced. db/features.json, docs/features.json and app/features.json are in sync and valid.")
}

function Invoke-Validate {
    $ok = $true
    foreach ($p in @($DbPath, $DocsDbPath, $AppDbPath)) {
        if (-not (Test-Path -Path $p)) {
            Write-Host ("VALIDATE FAIL: missing file " + $p)
            $ok = $false
            continue
        }
        $raw = Get-Content -Raw -Path $p -Encoding UTF8
        $size = (Get-Item -Path $p).Length
        $nonAscii = 0
        foreach ($ch in $raw.ToCharArray()) {
            if ([int]$ch -gt 127) { $nonAscii++ }
        }
        Write-Host (("File: " + $p + " | size: " + $size + " bytes / 256000 ceiling | non-ASCII chars: " + $nonAscii))
        try {
            Test-Database -Path $p | Out-Null
            Write-Host ("VALIDATE PASS: " + $p)
        } catch {
            Write-Host ("VALIDATE FAIL: " + $p + " : " + $_.Exception.Message)
            $ok = $false
        }
    }
    $dbHash = $null
    if (Test-Path -Path $DbPath) { $dbHash = (Get-FileHash -Path $DbPath -Algorithm SHA256).Hash }
    foreach ($p in @($DocsDbPath, $AppDbPath)) {
        if (Test-Path -Path $p) {
            $h = (Get-FileHash -Path $p -Algorithm SHA256).Hash
            if ($h -ne $dbHash) {
                Write-Host ("SYNC WARNING: " + $p + " differs from db/features.json")
                $ok = $false
            }
        }
    }
    if ($ok) {
        Write-Host "VALIDATE OVERALL: PASS"
        exit 0
    } else {
        Write-Host "VALIDATE OVERALL: FAIL"
        exit 1
    }
}

if ($ValidateOnly) {
    Invoke-Validate
} elseif ($MergePath -ne "") {
    Invoke-Merge -Path $MergePath
} else {
    Invoke-Scan
}
