param(
    [string]$OutputDir = "",
    [switch]$InstallPS2EXE
)
#Requires -Version 5.1
$ErrorActionPreference = "Stop"

$RepoRoot = Split-Path -Parent $PSScriptRoot
$AppScript = Join-Path $RepoRoot "app\Update-Explainer.ps1"
$AppDb = Join-Path $RepoRoot "app\features.json"
$CommonModule = Join-Path $RepoRoot "ci\Common.psm1"
if ($OutputDir -eq "") { $OutputDir = Join-Path $RepoRoot "dist" }

foreach ($f in @($AppScript, $AppDb, $CommonModule)) {
    if (-not (Test-Path $f)) { throw "Required file not found: $f" }
}

Import-Module $CommonModule -Force
Test-Database -Path $AppDb | Out-Null
Write-Host "app/features.json passed validation (schema, ASCII, unique ids, size ceiling)"

if (-not (Get-Module -ListAvailable -Name PS2EXE)) {
    if ($InstallPS2EXE) {
        Install-Module -Name PS2EXE -Scope CurrentUser -Force -AllowClobber
    } else {
        throw "PS2EXE module is not installed. Re-run with -InstallPS2EXE, or run: Install-Module PS2EXE -Scope CurrentUser"
    }
}
Import-Module PS2EXE -Force

$src = Get-Content -Raw -Path $AppScript -Encoding UTF8
$marker = '$EmbeddedDbBase64 = ""'
if ($src.IndexOf($marker, [StringComparison]::Ordinal) -lt 0) {
    throw "Embedded-DB marker not found in Update-Explainer.ps1 (expected line: $marker)"
}
$embedded = [System.Convert]::ToBase64String([System.IO.File]::ReadAllBytes($AppDb))
$src = $src.Replace($marker, ('$EmbeddedDbBase64 = "' + $embedded + '"'))

$BuildDir = Join-Path $RepoRoot "build"
if (-not (Test-Path $BuildDir)) { New-Item -ItemType Directory -Path $BuildDir | Out-Null }
$EmbeddedScript = Join-Path $BuildDir "Update-Explainer.embedded.ps1"
Set-Content -Path $EmbeddedScript -Value $src -Encoding UTF8

if (-not (Test-Path $OutputDir)) { New-Item -ItemType Directory -Path $OutputDir | Out-Null }
$ExePath = Join-Path $OutputDir "Windows-Update-Explainer.exe"
if (Test-Path $ExePath) { Remove-Item -Path $ExePath -Force }

$appVersion = "1.0.0"
if ($src -match '\$AppVersion = "([^"]+)"') { $appVersion = $Matches[1] }

ps2exe -inputFile $EmbeddedScript -outputFile $ExePath -title "Windows Update Explainer" -description "Explains the Windows updates installed on this PC (offline, self-contained report)" -company "m-faccin" -version $appVersion -noConsole

$size = (Get-Item -Path $ExePath).Length
Write-Host ""
Write-Host ("Built " + $ExePath + " (" + [math]::Round($size / 1MB, 2) + " MB)")
Write-Host "The EXE is fully self-contained: layout (script) + bundled feature DB are embedded; PowerShell (preinstalled on Windows) is the only runtime."
Write-Host "Install on a PC: copy the EXE anywhere, run it once (it registers a logon task), or run 'Windows-Update-Explainer.exe -RegisterStartup' to (re)register the logon task."
Write-Host ("At each logon the app silently checks " + '$FeatureDbUrl' + " for a newer feature DB, downloads it if changed, and opens report.html only when this PC got new updates.")
