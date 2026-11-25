[CmdletBinding()]
param(
    [int]$MaxKbsPerRun = 8,
    [string]$KbsCsv = ""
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
$RssUrl = "https://thewincentral.com/feed/"
$MsReleaseInfoUrl = "https://learn.microsoft.com/en-us/windows/release-health/windows11-release-information"

if (-not $env:LLM_API_KEY) { $env:LLM_API_KEY = $env:MISTRAL_API_KEY }
if (-not $env:LLM_API_KEY) { throw "Environment variable LLM_API_KEY is not set; add it as a repository secret (LLM_API_KEY, or MISTRAL_API_KEY as a fallback name)" }
$LlmBaseUrl = $env:LLM_BASE_URL
if (-not $LlmBaseUrl) { $LlmBaseUrl = "https://api.mistral.ai/v1" }
$LlmModel = $env:LLM_MODEL
if (-not $LlmModel) { $LlmModel = "mistral-small-latest" }
Write-Host ("LLM endpoint: " + $LlmBaseUrl + " | model: " + $LlmModel)

function ConvertTo-SafeArray {
    param($Value)
    if ($null -eq $Value) { return @() }
    return @($Value)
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

function Get-StableKbArticles {
    [xml]$xml = (Invoke-WebRequest -Uri $RssUrl -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).Content
    $map = [ordered]@{}
    foreach ($item in $xml.rss.channel.item) {
        $title = [string]$item.title
        if ($title -match 'KB\d{6,8}' -and $title -match 'Windows 11' -and $title -notmatch 'Insider|Canary|Dev Channel|Beta Channel') {
            $kb = ([regex]::Match($title, 'KB\d{6,8}')).Value.ToUpperInvariant()
            if (-not $map.Contains($kb)) {
                $map[$kb] = [string]$item.link
            }
        }
    }
    return $map
}

function Get-MicrosoftRecentKbArticles {
    param([int]$DaysBack = 120)
    $map = [ordered]@{}
    try {
        $html = (Invoke-WebRequest -Uri $MsReleaseInfoUrl -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).Content
        $cutoff = (Get-Date).AddDays(-$DaysBack)
        foreach ($row in [regex]::Matches($html, '<tr.*?</tr>', 'Singleline')) {
            $d = [regex]::Match($row.Value, '\d{4}-\d{2}-\d{2}')
            $k = [regex]::Match($row.Value, 'KB\d{6,8}')
            if (-not ($d.Success -and $k.Success)) { continue }
            $date = [datetime]$d.Value
            if ($date -lt $cutoff) { continue }
            $kb = $k.Value.ToUpperInvariant()
            if ($map.Contains($kb)) { continue }
            $url = "https://support.microsoft.com/help/" + $kb
            foreach ($a in [regex]::Matches($row.Value, '<a\b[^>]*?href="([^"]+)"[^>]*>(.*?)</a>', 'Singleline,IgnoreCase')) {
                if (($a.Groups[2].Value -match $kb) -or ($a.Groups[1].Value -match ('kb' + $kb.Substring(2)))) {
                    try { $url = ([uri]::new([uri]$MsReleaseInfoUrl, $a.Groups[1].Value)).AbsoluteUri } catch { }
                    break
                }
            }
            $map[$kb] = $url
        }
        Write-Host ("Microsoft release health scan: " + $map.Count + " KB(s) with an availability date in the last " + $DaysBack + " days")
    } catch {
        Write-Warning ("Could not scan Microsoft release health (" + $_.Exception.Message + "); continuing with the WinCentral RSS only")
    }
    return $map
}

function Get-ArticleText {
    param([string]$Url)
    $html = (Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 30 -ErrorAction Stop).Content
    $opts = [System.Text.RegularExpressions.RegexOptions]::Singleline -bor [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    $text = [regex]::Replace($html, '<script.*?</script>', ' ', $opts)
    $text = [regex]::Replace($text, '<style.*?</style>', ' ', $opts)
    $text = [regex]::Replace($text, '<[^>]+>', ' ', $opts)
    $text = [System.Net.WebUtility]::HtmlDecode($text)
    $text = [regex]::Replace($text, '\s+', ' ')
    if ($text.Length -gt 12000) { $text = $text.Substring(0, 12000) }
    return $text
}

function Invoke-LlmCards {
    param([string]$Kb, [string]$ArticleUrl, [string]$ArticleText)
    $systemPrompt = "You are the curation assistant for the Windows Update Explainer project. Summarize each new Windows feature as JSON cards matching this schema... ASCII only. Output JSON only, no prose."
    $schemaDoc = @'
Return a single JSON object:
{
  "kb": "KB0000000",
  "build": "26300.0000 (fill from article if known, else empty string)",
  "date": "YYYY-MM",
  "cards": [
    {
      "id": "kb0000000-unique-kebab-id",
      "title": "short plain-language title",
      "summary": "plain-language explanation, max 550 bytes, one or two sentences",
      "category": "start|shell|settings|apps|security|input|accessibility|misc",
      "msSettingsUri": "ms-settings:page" or null,
      "sourceUrl": "https://support.microsoft.com/... (the KB article)",
      "gradualRollout": true or false
    }
  ],
  "knownIssues": [
    { "title": "...", "detail": "...", "status": "open|mitigated|resolved", "sourceUrl": "https://..." }
  ]
}
'@
    $userPrompt = "KB under curation: " + $Kb + "`nArticle URL: " + $ArticleUrl + "`n`nArticle text:`n" + $ArticleText + "`n`nHard rules: pure ASCII only (no em dash, no smart quotes, no ellipsis character); only use ms-settings: URIs you are certain are valid Windows Settings URIs (lowercase letters, digits and hyphens after ms-settings:), otherwise null; every card id unique and lowercase kebab-case; summaries under 550 bytes; mark gradualRollout true when the article says the feature rolls out gradually or in phases."
    $endpoint = $LlmBaseUrl.TrimEnd('/') + "/chat/completions"
    $headers = @{
        "Authorization" = "Bearer " + $env:LLM_API_KEY
        "Content-Type" = "application/json"
    }
    $body = @{
        model = $LlmModel
        temperature = 0.2
        messages = @(
            @{ role = "system"; content = $systemPrompt }
            @{ role = "user"; content = $schemaDoc + "`n`n" + $userPrompt }
        )
        response_format = @{ type = "json_object" }
    } | ConvertTo-Json -Depth 10
    try {
        $resp = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers -Body $body -TimeoutSec 90 -ErrorAction Stop
    } catch {
        Write-Warning ("LLM call failed for " + $Kb + " with response_format; retrying without it: " + $_.Exception.Message)
        $bodyObj = @{
            model = $LlmModel
            temperature = 0.2
            messages = @(
                @{ role = "system"; content = $systemPrompt }
                @{ role = "user"; content = $schemaDoc + "`n`n" + $userPrompt }
            )
        }
        $resp = Invoke-RestMethod -Uri $endpoint -Method Post -Headers $headers -Body ($bodyObj | ConvertTo-Json -Depth 10) -TimeoutSec 90 -ErrorAction Stop
    }
    $content = [string]$resp.choices[0].message.content
    $jsonStart = $content.IndexOf('{')
    if ($jsonStart -lt 0) { throw ("LLM returned no JSON for " + $Kb) }
    return ($content.Substring($jsonStart) | ConvertFrom-Json)
}

function Merge-KbPayload {
    param($Db, $SeenIds, [string]$Kb, $Payload)
    $kbKey = ([string]$Payload.kb).ToUpperInvariant()
    if ($kbKey -ne "") { $Kb = $kbKey }
    if ($Kb -notmatch '^KB\d+$') { throw ("Payload for " + $Kb + " has invalid kb field") }
    $createdNew = $false
    if (-not $Db.updates.PSObject.Properties[$Kb]) {
        $Db.updates | Add-Member -MemberType NoteProperty -Name $Kb -Value ([pscustomobject]@{
            build = ""
            date = ""
            cards = @()
            knownIssues = @()
        })
        $createdNew = $true
    }
    $target = $Db.updates.PSObject.Properties[$Kb].Value
    if ($Payload.PSObject.Properties["build"] -and $null -ne $Payload.build -and ([string]$Payload.build).Trim() -ne "") {
        $target.build = ConvertTo-Ascii -Text $Payload.build
    }
    if ($Payload.PSObject.Properties["date"] -and $null -ne $Payload.date -and ([string]$Payload.date).Trim() -ne "") {
        $target.date = ConvertTo-Ascii -Text $Payload.date
    }
    $merged = 0
    foreach ($rawCard in (ConvertTo-SafeArray $Payload.cards)) {
        if (-not $rawCard) { continue }
        $card = ConvertTo-AsciiCard -Card $rawCard
        $existed = $SeenIds.Contains([string]$card.id)
        if ($existed) {
            Test-Card -Card $card | Out-Null
        } else {
            Test-Card -Card $card -SeenIds $SeenIds | Out-Null
        }
        $target.cards = Merge-CardIntoList -List $target.cards -Card $card
        $merged++
    }
    if ($Payload.PSObject.Properties["knownIssues"] -and $null -ne $Payload.knownIssues) {
        $kiWrapper = [pscustomobject]@{ knownIssues = @($Payload.knownIssues) }
        $kiWrapper = ConvertTo-AsciiUpdate -Update $kiWrapper
        $target.knownIssues = $kiWrapper.knownIssues
    }
    if ($merged -eq 0 -and $createdNew) {
        [void]$Db.updates.PSObject.Properties.Remove($Kb)
        return 0
    }
    return $merged
}

$db = Get-Content -Raw -Path $DbPath -Encoding UTF8 | ConvertFrom-Json
$seen = Get-AllCardIds -Db $db
$articles = Get-StableKbArticles
$msArticles = Get-MicrosoftRecentKbArticles
foreach ($kb in $msArticles.Keys) {
    if (-not $articles.Contains($kb)) { $articles[$kb] = $msArticles[$kb] }
}
$explicitKbs = @()
if ($KbsCsv.Trim() -ne "") {
    $explicitKbs = @($KbsCsv -split '[,;\s]+' | Where-Object { $_ -match '^KB\d{6,8}$' } | ForEach-Object { $_.ToUpperInvariant() } | Select-Object -Unique)
    foreach ($kb in $explicitKbs) {
        if (-not $articles.Contains($kb)) { $articles[$kb] = ("https://support.microsoft.com/help/" + $kb) }
    }
    Write-Host ("Explicit KB list: " + ($explicitKbs -join ", ") + " (KBs without a WinCentral article use their Microsoft KB page as the source)")
}
$newKbs = @()
foreach ($kb in $articles.Keys) {
    if (-not $db.updates.PSObject.Properties[$kb]) { $newKbs += $kb }
}
$newKbs = @($newKbs | Sort-Object -Descending)
if ($explicitKbs.Count -eq 0) { $newKbs = @($newKbs | Select-Object -First $MaxKbsPerRun) }
Write-Host ("Discovered " + $articles.Count + " KB article(s) (" + $msArticles.Count + " from Microsoft release health, the rest from the WinCentral RSS); " + $newKbs.Count + " not yet curated: " + ($newKbs -join ", "))
if ($newKbs.Count -eq 0) {
    Write-Host "Nothing new to curate; exiting without changes"
    exit 0
}

$changed = $false
$curated = @()
foreach ($kb in $newKbs) {
    try {
        $articleText = Get-ArticleText -Url $articles[$kb]
        $payload = Invoke-LlmCards -Kb $kb -ArticleUrl $articles[$kb] -ArticleText $articleText
        $count = Merge-KbPayload -Db $db -SeenIds $seen -Kb $kb -Payload $payload
        if ($count -gt 0) {
            Write-Host ("Curated " + $kb + ": " + $count + " card(s) merged")
            $curated += $kb
            $changed = $true
        } else {
            Write-Warning ("LLM returned no cards for " + $kb + "; entry not kept, will retry next run")
        }
    } catch {
        $errMsg = $_.Exception.Message
        if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $errMsg = $errMsg + " | " + $_.ErrorDetails.Message }
        $errMsg = ($errMsg -split "`r?`n")[0]
        if ($errMsg.Length -gt 300) { $errMsg = $errMsg.Substring(0, 300) + " ..." }
        $hint = ""
        if ($errMsg -match 'insufficient_quota|billing|credit|exceeded your current quota|429') {
            $hint = " [hint: the LLM account has no credits or hit a rate limit - add billing at the provider, or switch provider via the LLM_API_KEY secret and the LLM_BASE_URL/LLM_MODEL variables; see README 'GitHub setup' step 1]"
        } elseif ($errMsg -match '401|403|invalid_api_key|incorrect api key|authentication') {
            $hint = " [hint: authentication failed - check that the LLM_API_KEY secret holds a valid key for the configured LLM_BASE_URL]"
        }
        Write-Warning ("Skipping " + $kb + " (will retry next run): " + $errMsg + $hint)
    }
}

if (-not $changed) {
    Write-Host "No KB could be curated successfully; database left untouched"
    exit 0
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
Write-Host ("Database validated and all three copies synced: " + $curated.Count + " KB(s) curated")

git config user.email "github-actions[bot]@users.noreply.github.com"
git config user.name "github-actions[bot]"
git add db/features.json docs/features.json app/features.json
$pending = git diff --cached --name-only
if ($pending) {
    git commit -m ("chore(curate): add feature cards for " + ($curated -join ", "))
    git fetch --unshallow origin main 2>$null
    if ($LASTEXITCODE -ne 0) { git fetch --depth=100 origin main }
    git rebase origin/main
    if ($LASTEXITCODE -ne 0) {
        git checkout --theirs db/features.json docs/features.json app/features.json 2>$null
        git add db/features.json docs/features.json app/features.json
        git -c core.editor=true rebase --continue 2>$null
    }
    git push origin HEAD:main
    if ($LASTEXITCODE -ne 0) {
        Write-Warning ("git push to main was rejected; the curated database was NOT published (the commit stayed on the runner). Re-run the workflow.")
        exit 1
    }
    Write-Host "Committed and pushed updated feature database"
} else {
    Write-Host "No file changes after curation; nothing to commit"
}
