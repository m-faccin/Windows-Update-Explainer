$script:MaxDbBytes = 256000
$script:MaxSummaryBytes = 550
$script:MsSettingsRegex = '^ms-settings:[a-z0-9\-]+$'
$script:CardIdRegex = '^[a-z0-9\-]+$'
$script:UpdatedAtRegex = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$'
$script:CardTextFields = @("id", "title", "summary", "category", "msSettingsUri", "sourceUrl")
$script:KnownIssueTextFields = @("title", "detail", "status", "sourceUrl")

function Test-StringIsAscii {
    param([string]$Text)
    if ($null -eq $Text) { return $true }
    foreach ($ch in $Text.ToCharArray()) {
        if ([int]$ch -gt 127) { return $false }
    }
    return $true
}

function ConvertTo-Ascii {
    param([object]$Text)
    if ($null -eq $Text) { return $null }
    $s = [string]$Text
    $map = @{}
    $map[[char]0x2014] = "-"
    $map[[char]0x2013] = "-"
    $map[[char]0x2018] = "'"
    $map[[char]0x2019] = "'"
    $map[[char]0x201C] = '"'
    $map[[char]0x201D] = '"'
    $map[[char]0x2026] = "..."
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $s.ToCharArray()) {
        $code = [int]$ch
        if ($map.ContainsKey([char]$code)) {
            [void]$sb.Append($map[[char]$code])
        } elseif ($code -lt 128) {
            [void]$sb.Append($ch)
        } else {
            [void]$sb.Append("?")
        }
    }
    return $sb.ToString()
}

function ConvertTo-AsciiCard {
    param([Parameter(Mandatory = $true)][object]$Card)
    if ($null -eq $Card) { throw "Cannot sanitize a null card" }
    foreach ($field in $script:CardTextFields) {
        $p = $Card.PSObject.Properties[$field]
        if ($p -and $null -ne $p.Value) {
            $Card.$field = ConvertTo-Ascii -Text $p.Value
        }
    }
    return $Card
}

function ConvertTo-AsciiKnownIssue {
    param([Parameter(Mandatory = $true)][object]$Issue)
    if ($null -eq $Issue) { throw "Cannot sanitize a null known issue" }
    if ($Issue -is [string]) {
        return (ConvertTo-Ascii -Text $Issue)
    }
    foreach ($field in $script:KnownIssueTextFields) {
        $p = $Issue.PSObject.Properties[$field]
        if ($p -and $null -ne $p.Value) {
            $Issue.$field = ConvertTo-Ascii -Text $p.Value
        }
    }
    return $Issue
}

function ConvertTo-AsciiUpdate {
    param([Parameter(Mandatory = $true)][object]$Update)
    if ($null -eq $Update) { throw "Cannot sanitize a null update" }
    $cardsProp = $Update.PSObject.Properties["cards"]
    if ($cardsProp -and $null -ne $cardsProp.Value) {
        $newCards = @()
        foreach ($card in @($cardsProp.Value)) {
            if ($null -ne $card) { $newCards += (ConvertTo-AsciiCard -Card $card) }
        }
        $Update.cards = $newCards
    }
    $kiProp = $Update.PSObject.Properties["knownIssues"]
    if ($kiProp -and $null -ne $kiProp.Value) {
        $newKi = @()
        foreach ($issue in @($kiProp.Value)) {
            if ($null -ne $issue) { $newKi += (ConvertTo-AsciiKnownIssue -Issue $issue) }
        }
        $Update.knownIssues = $newKi
    }
    foreach ($field in @("build", "date")) {
        $p = $Update.PSObject.Properties[$field]
        if ($p -and $null -ne $p.Value) { $Update.$field = ConvertTo-Ascii -Text $p.Value }
    }
    return $Update
}

function Get-FreshnessStampUtc {
    return ("{0:yyyy-MM-dd}T{0:HH:mm:ss}Z" -f (Get-Date).ToUniversalTime())
}

function Set-FreshnessStamp {
    param([Parameter(Mandatory = $true)][object]$Database)
    if ($null -eq $Database) { throw "Cannot stamp a null database" }
    $metaProp = $Database.PSObject.Properties["meta"]
    if (-not $metaProp -or -not $metaProp.Value) {
        $Database | Add-Member -MemberType NoteProperty -Name "meta" -Value ([pscustomobject]@{}) -Force
    }
    $Database.meta.updatedAt = Get-FreshnessStampUtc
    return $Database.meta.updatedAt
}

function Test-Card {
    param(
        [Parameter(Mandatory = $true)][object]$Card,
        [Parameter(Mandatory = $false)][System.Collections.Generic.HashSet[string]]$SeenIds
    )
    if ($null -eq $Card) { throw "Card is null" }
    foreach ($req in @("id", "title", "summary", "category")) {
        $p = $Card.PSObject.Properties[$req]
        if (-not $p -or $null -eq $p.Value -or ([string]$p.Value).Trim() -eq "") {
            throw ("Card is missing required non-empty field '" + $req + "'")
        }
    }
    $id = [string]$Card.id
    if ($id -notmatch $script:CardIdRegex) {
        throw ("Card id '" + $id + "' must match " + $script:CardIdRegex + " (lowercase kebab-case)")
    }
    if ($SeenIds) {
        if ($SeenIds.Contains($id)) { throw ("Duplicate card id '" + $id + "' in database") }
        [void]$SeenIds.Add($id)
    }
    $summary = [string]$Card.summary
    if ([System.Text.Encoding]::UTF8.GetByteCount($summary) -gt $script:MaxSummaryBytes) {
        throw ("Card '" + $id + "' summary exceeds " + $script:MaxSummaryBytes + " bytes")
    }
    foreach ($field in @("id", "title", "summary", "category")) {
        if (-not (Test-StringIsAscii -Text ([string]$Card.PSObject.Properties[$field].Value))) {
            throw ("Card '" + $id + "' field '" + $field + "' contains non-ASCII characters")
        }
    }
    $uriProp = $Card.PSObject.Properties["msSettingsUri"]
    if ($uriProp -and $null -ne $uriProp.Value -and ([string]$uriProp.Value).Trim() -ne "") {
        $uri = [string]$uriProp.Value
        if ($uri -notmatch $script:MsSettingsRegex) {
            throw ("Card '" + $id + "' has invalid msSettingsUri '" + $uri + "' (must match " + $script:MsSettingsRegex + ")")
        }
    }
    $srcProp = $Card.PSObject.Properties["sourceUrl"]
    if ($srcProp -and $null -ne $srcProp.Value -and ([string]$srcProp.Value).Trim() -ne "") {
        $src = [string]$srcProp.Value
        if ($src -notmatch '^https://') {
            throw ("Card '" + $id + "' sourceUrl must start with https:// (got '" + $src + "')")
        }
    }
    $grProp = $Card.PSObject.Properties["gradualRollout"]
    if ($grProp -and $null -ne $grProp.Value -and $grProp.Value -isnot [bool]) {
        throw ("Card '" + $id + "' gradualRollout must be a boolean")
    }
    return $true
}

function Test-KnownIssue {
    param(
        [Parameter(Mandatory = $true)][object]$Issue,
        [Parameter(Mandatory = $true)][string]$Context
    )
    if ($Issue -is [string]) {
        if (-not (Test-StringIsAscii -Text $Issue)) { throw ("Known issue in " + $Context + " contains non-ASCII characters") }
        if ($Issue.Trim() -eq "") { throw ("Known issue in " + $Context + " is empty") }
        return $true
    }
    foreach ($req in @("title", "detail")) {
        $p = $Issue.PSObject.Properties[$req]
        if (-not $p -or $null -eq $p.Value -or ([string]$p.Value).Trim() -eq "") {
            throw ("Known issue in " + $Context + " is missing required non-empty field '" + $req + "'")
        }
        if (-not (Test-StringIsAscii -Text ([string]$p.Value))) {
            throw ("Known issue in " + $Context + " field '" + $req + "' contains non-ASCII characters")
        }
    }
    $stProp = $Issue.PSObject.Properties["status"]
    if ($stProp -and $null -ne $stProp.Value -and ([string]$stProp.Value).Trim() -ne "") {
        $status = [string]$stProp.Value
        if ($status -notin @("open", "mitigated", "resolved")) {
            throw ("Known issue in " + $Context + " has invalid status '" + $status + "' (open|mitigated|resolved)")
        }
    }
    return $true
}

function Test-DatabaseObject {
    param(
        [Parameter(Mandatory = $true)][object]$Database,
        [int]$MaxBytes = $script:MaxDbBytes
    )
    if ($null -eq $Database) { throw "Database object is null" }
    $serialized = $Database | ConvertTo-Json -Depth 16
    $nonAscii = 0
    foreach ($ch in $serialized.ToCharArray()) {
        if ([int]$ch -gt 127) { $nonAscii++ }
    }
    if ($nonAscii -gt 0) {
        throw ("Database contains " + $nonAscii + " non-ASCII character(s); all curated text must be pure ASCII")
    }
    $byteCount = [System.Text.Encoding]::UTF8.GetByteCount($serialized)
    if ($byteCount -gt $MaxBytes) {
        throw ("Database size " + $byteCount + " bytes exceeds the hard ceiling of " + $MaxBytes + " bytes (250 KB)")
    }
    $metaProp = $Database.PSObject.Properties["meta"]
    if (-not $metaProp -or -not $metaProp.Value) { throw "Database is missing 'meta'" }
    foreach ($m in @("latestAppVersion", "downloadUrl", "changelog")) {
        if (-not $Database.meta.PSObject.Properties[$m]) { throw ("meta is missing '" + $m + "'") }
    }
    $uaProp = $Database.meta.PSObject.Properties["updatedAt"]
    if (-not $uaProp -or $null -eq $uaProp.Value -or ([string]$uaProp.Value).Trim() -eq "") {
        throw "meta is missing 'updatedAt' (required ISO-8601 UTC stamp, e.g. 2026-11-23T14:00:00Z)"
    }
    $ua = [string]$uaProp.Value
    if ($uaProp.Value -is [datetime]) { $ua = $uaProp.Value.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") }
    if ($ua -notmatch $script:UpdatedAtRegex) {
        throw ("meta.updatedAt '" + $ua + "' must match " + $script:UpdatedAtRegex + " (yyyy-MM-ddTHH:mm:ssZ, UTC)")
    }
    $versionsProp = $Database.PSObject.Properties["versions"]
    if (-not $versionsProp -or -not $versionsProp.Value) { throw "Database is missing 'versions'" }
    $updatesProp = $Database.PSObject.Properties["updates"]
    if (-not $updatesProp -or -not $updatesProp.Value) { throw "Database is missing 'updates'" }
    $seen = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($v in $versionsProp.Value.PSObject.Properties) {
        $ver = $v.Value
        if (-not $ver) { throw ("Version '" + $v.Name + "' is null") }
        foreach ($vf in @("name", "cards", "notes")) {
            if (-not $ver.PSObject.Properties[$vf]) { throw ("Version '" + $v.Name + "' is missing '" + $vf + "'") }
        }
        $cardsProp = $ver.PSObject.Properties["cards"]
        if ($cardsProp -and $null -ne $cardsProp.Value) {
            foreach ($card in @($cardsProp.Value)) {
                if ($null -ne $card) { Test-Card -Card $card -SeenIds $seen | Out-Null }
            }
        }
    }
    foreach ($u in $updatesProp.Value.PSObject.Properties) {
        $kb = $u.Name
        if ($kb -notmatch '^KB\d+$') { throw ("Update key '" + $kb + "' must look like KB<number>") }
        $upd = $u.Value
        if (-not $upd) { throw ("Update '" + $kb + "' is null") }
        foreach ($uf in @("build", "date", "cards", "knownIssues")) {
            if (-not $upd.PSObject.Properties[$uf]) { throw ("Update '" + $kb + "' is missing '" + $uf + "'") }
        }
        $cardsProp = $upd.PSObject.Properties["cards"]
        if ($cardsProp -and $null -ne $cardsProp.Value) {
            foreach ($card in @($cardsProp.Value)) {
                if ($null -ne $card) { Test-Card -Card $card -SeenIds $seen | Out-Null }
            }
        }
        $kiProp = $upd.PSObject.Properties["knownIssues"]
        if ($kiProp -and $null -ne $kiProp.Value) {
            foreach ($issue in @($kiProp.Value)) {
                if ($null -ne $issue) { Test-KnownIssue -Issue $issue -Context $kb | Out-Null }
            }
        }
    }
    return $true
}

function Test-Database {
    [CmdletBinding(DefaultParameterSetName = "Path")]
    param(
        [Parameter(Mandatory = $true, ParameterSetName = "Path")][string]$Path,
        [Parameter(Mandatory = $true, ParameterSetName = "Object")][object]$InputObject,
        [int]$MaxBytes = 256000
    )
    if ($PSCmdlet.ParameterSetName -eq "Path") {
        if (-not (Test-Path -Path $Path)) { throw ("Database file not found: " + $Path) }
        $raw = Get-Content -Raw -Path $Path -Encoding UTF8
        $fileBytes = (Get-Item -Path $Path).Length
        if ($fileBytes -gt $MaxBytes) {
            throw ("Database file " + $Path + " is " + $fileBytes + " bytes, exceeding the hard ceiling of " + $MaxBytes + " bytes (250 KB)")
        }
        $nonAscii = 0
        $samples = @()
        foreach ($ch in $raw.ToCharArray()) {
            if ([int]$ch -gt 127) {
                $nonAscii++
                if ($samples.Count -lt 5) { $samples += ("U+" + ([int]$ch).ToString("X4")) }
            }
        }
        if ($nonAscii -gt 0) {
            throw ("Database file " + $Path + " contains " + $nonAscii + " non-ASCII character(s), e.g. " + ($samples -join ", ") + "; all curated text must be pure ASCII")
        }
        $db = $raw | ConvertFrom-Json
        return (Test-DatabaseObject -Database $db -MaxBytes $MaxBytes)
    }
    return (Test-DatabaseObject -Database $InputObject -MaxBytes $MaxBytes)
}

Export-ModuleMember -Function @(
    "ConvertTo-Ascii",
    "ConvertTo-AsciiCard",
    "ConvertTo-AsciiUpdate",
    "Get-FreshnessStampUtc",
    "Set-FreshnessStamp",
    "Test-Card",
    "Test-Database"
)
