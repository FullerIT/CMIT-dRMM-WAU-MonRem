<#
Update-WAUAllowList.ps1
pellis@cmitsolutions.com
2026.01.30.001

#>

# Update-AllowList-Daily.ps1
# No parameters; reads configuration from environment variables + UDFs.

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

$DEFAULT_INCLUDE_UDF = 24
$DEFAULT_EXCLUDE_UDF = 25

try {
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.ServicePointManager]::SecurityProtocol
} catch {}

function Get-UdfByNumber {
  param([int]$Num)
  if ($Num -lt 1 -or $Num -gt 30) { return "" }
  return [Environment]::GetEnvironmentVariable(("UDF_{0}" -f $Num), "Process")
}

function Get-SelectedUdfNumber {
  param([string]$SelectorEnvName, [int]$DefaultNum)
  $raw = [Environment]::GetEnvironmentVariable($SelectorEnvName, "Process")
  if ([string]::IsNullOrWhiteSpace($raw)) { return $DefaultNum }

  $n = 0
  if ([int]::TryParse($raw.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 30) { return $n }
  return $DefaultNum
}

function Parse-AppIds {
  param([string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { return @() }
  $parts = $Text -split '[;,\r\n]+'
  $out = New-Object System.Collections.Generic.List[string]
  foreach ($p in $parts) {
    $line = $p.Trim()
    if (-not $line) { continue }
    if ($line.StartsWith("#")) { continue }
    $out.Add($line)
  }
  return $out.ToArray()
}

function Load-LocalListLines {
  param([string]$Path)
  if (-not (Test-Path $Path)) { return @() }
  $lines = Get-Content $Path -ErrorAction SilentlyContinue
  $out = New-Object System.Collections.Generic.List[string]
  foreach ($l in $lines) {
    $line = $l.Trim()
    if (-not $line) { continue }
    if ($line.StartsWith("#")) { continue }
    $out.Add($line)
  }
  return $out.ToArray()
}

function Get-RemoteFileWithCache {
  param([string]$Url,[string]$LocalPath,[string]$MetaPath)

  $etag = $null
  $lastMod = $null
  if (Test-Path $MetaPath) {
    try {
      $meta = Get-Content $MetaPath -Raw | ConvertFrom-Json
      $etag = $meta.ETag
      $lastMod = $meta.LastModified
    } catch {}
  }

  $client = New-Object System.Net.Http.HttpClient
  $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $Url)

  if ($etag) {
    try { $req.Headers.IfNoneMatch.Add([System.Net.Http.Headers.EntityTagHeaderValue]::Parse($etag)) } catch {}
  }
  if ($lastMod) {
    try { $req.Headers.IfModifiedSince = [DateTimeOffset]::Parse($lastMod) } catch {}
  }

  $resp = $client.SendAsync($req).Result

  if ($resp.StatusCode -eq 304 -and (Test-Path $LocalPath)) {
    Write-Output "Global allowlist unchanged (HTTP 304)."
    return
  }

  if (-not $resp.IsSuccessStatusCode) {
    # ✅ FIXED: removed extra parenthesis here
    if (Test-Path $LocalPath) {
      Write-Output "Global allowlist download failed ($($resp.StatusCode)); using cached copy."
      return
    }
    throw "Failed to download global allowlist and no cache exists. Status: $($resp.StatusCode)"
  }

  $bytes = $resp.Content.ReadAsByteArrayAsync().Result
  [IO.File]::WriteAllBytes($LocalPath, $bytes)

  $newEtag = $resp.Headers.ETag
  $newLastMod = $resp.Content.Headers.LastModified

  $metaOut = [pscustomobject]@{
    Url          = $Url
    DownloadedAt = (Get-Date).ToString("o")
    ETag         = if ($newEtag) { $newEtag.ToString() } else { $etag }
    LastModified = if ($newLastMod) { $newLastMod.ToString("R") } else { $lastMod }
  }
  $metaOut | ConvertTo-Json -Depth 4 | Set-Content -Path $MetaPath -Encoding UTF8

  Write-Output "Global allowlist refreshed."
}

function Write-AllowList {
  param([string[]]$GlobalLines,[string[]]$IncludeLines,[string[]]$ExcludeLines,[string]$OutFile)

  $set = New-Object System.Collections.Generic.Dictionary[StringComparer]::OrdinalIgnoreCase

  foreach ($l in ($GlobalLines + $IncludeLines)) {
    $line = $l.Trim()
    if (-not $line) { continue }
    if (-not $set.ContainsKey($line)) { $set[$line] = $line }
  }
  foreach ($x in $ExcludeLines) {
    $ex = $x.Trim()
    if (-not $ex) { continue }
    if ($set.ContainsKey($ex)) { $set.Remove($ex) }
  }

  $final = $set.Values | Sort-Object
  $final | Set-Content -Path $OutFile -Encoding UTF8
}

function HashFile {
  param([string]$Path)
  if (-not (Test-Path $Path)) { return "" }
  return (Get-FileHash -Algorithm SHA256 -Path $Path).Hash
}

# --- Read global URL from env var (PS5.1-safe)
$globalUrl = [Environment]::GetEnvironmentVariable("WAUAllowlistUrl", "Process")
if ($null -eq $globalUrl) { $globalUrl = "" }
$globalUrl = $globalUrl.Trim()

if ([string]::IsNullOrWhiteSpace($globalUrl)) { throw "Missing env var: WAUAllowlistUrl" }

# --- Read include/exclude UDFs based on selectors or defaults
$includeUdfNum = Get-SelectedUdfNumber -SelectorEnvName "WAUIncludeUDF" -DefaultNum $DEFAULT_INCLUDE_UDF
$excludeUdfNum = Get-SelectedUdfNumber -SelectorEnvName "WAUExcludeUDF" -DefaultNum $DEFAULT_EXCLUDE_UDF

$includeText = Get-UdfByNumber -Num $includeUdfNum
$excludeText = Get-UdfByNumber -Num $excludeUdfNum

$includeLines = Parse-AppIds -Text $includeText
$excludeLines = Parse-AppIds -Text $excludeText

# --- Paths
$wauDir    = Join-Path $env:ProgramFiles "Winget-AutoUpdate"
$allowFile = Join-Path $wauDir "included_apps.txt"

$workDir   = Join-Path $env:ProgramData "WAU_Deploy"
$cacheDir  = Join-Path $workDir "cache"
New-Item -ItemType Directory -Path $workDir,$cacheDir -Force | Out-Null

$globalLocal = Join-Path $cacheDir "global_included_apps.txt"
$globalMeta  = Join-Path $cacheDir "global_included_apps.meta.json"

# --- Refresh global allowlist cache (conditional)
Get-RemoteFileWithCache -Url $globalUrl -LocalPath $globalLocal -MetaPath $globalMeta
$globalLines = Load-LocalListLines -Path $globalLocal

# --- Compile temp allowlist
$tmpAllow = Join-Path $workDir "included_apps.compiled.txt"
Write-AllowList -GlobalLines $globalLines -IncludeLines $includeLines -ExcludeLines $excludeLines -OutFile $tmpAllow

$newHash = HashFile -Path $tmpAllow
$oldHash = HashFile -Path $allowFile

if ($newHash -and $newHash -eq $oldHash) {
  Write-Output "Allowlist unchanged (hash match). Include UDF_$includeUdfNum, Exclude UDF_$excludeUdfNum"
  exit 0
}

if (-not (Test-Path $wauDir)) {
  Write-Output "WAU not installed yet; cannot write allowlist."
  exit 1
}

Copy-Item $tmpAllow $allowFile -Force
Write-Output "Allowlist updated. Include UDF_$includeUdfNum, Exclude UDF_$excludeUdfNum"
exit 0