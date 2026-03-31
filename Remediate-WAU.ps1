<#
Remediate-WAU.ps1
pellis@cmitsolutions.com
2026.01.30.001


#>
# Remediate-Install-WAU.ps1
# No parameters; reads configuration from environment variables + UDFs.
# Requires:
#   Env: WAUAllowlistUrl (global allowlist URL)
#   Env: WAUMsiUrl (WAU.msi URL)
# Optional:
#   Env: WAUIncludeUDF (1-30 as string)
#   Env: WAUExcludeUDF (1-30 as string)
#   Env: NotificationLevel (Full | SuccessOnly | ErrorsOnly | None)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Defaults for include/exclude UDFs if selectors not set
$DEFAULT_INCLUDE_UDF = 24
$DEFAULT_EXCLUDE_UDF = 25

# Ensure TLS 1.2 for PS 5.1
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
  if ([int]::TryParse($raw.Trim(), [ref]$n) -and $n -ge 1 -and $n -le 30) {
    return $n
  }
  return $DefaultNum
}

function Parse-AppIds {
  param([string]$Text)
  if ([string]::IsNullOrWhiteSpace($Text)) { return @() }

  # Split on semicolon primarily; also accept commas/newlines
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

function Get-NotificationLevel {
  $lvl = [Environment]::GetEnvironmentVariable("NotificationLevel", "Process")
  switch ($lvl) {
    "Full"        { return "Full" }
    "SuccessOnly" { return "SuccessOnly" }
    "ErrorsOnly"  { return "ErrorsOnly" }
    "None"        { return "None" }
    default       { return "SuccessOnly" }
  }
}

function Get-RemoteFileWithCache {
  param(
    [Parameter(Mandatory=$true)][string]$Url,
    [Parameter(Mandatory=$true)][string]$LocalPath,
    [Parameter(Mandatory=$true)][string]$MetaPath
  )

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
    try {
      $req.Headers.IfNoneMatch.Add([System.Net.Http.Headers.EntityTagHeaderValue]::Parse($etag))
    } catch {}
  }
  if ($lastMod) {
    try {
      $req.Headers.IfModifiedSince = [DateTimeOffset]::Parse($lastMod)
    } catch {}
  }

  $resp = $client.SendAsync($req).Result

  if ($resp.StatusCode -eq 304 -and (Test-Path $LocalPath)) {
    Write-Output "Global allowlist unchanged (HTTP 304). Using cached copy."
    return
  }

  if (-not $resp.IsSuccessStatusCode) {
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

  Write-Output "Downloaded global allowlist to cache."
}

function Write-AllowList {
  param(
    [string[]]$GlobalLines,
    [string[]]$IncludeLines,
    [string[]]$ExcludeLines,
    [string]$OutFile
  )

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

# --- Read config from env vars (PS5.1-safe)
$globalUrl = [Environment]::GetEnvironmentVariable("WAUAllowlistUrl", "Process")
if ($null -eq $globalUrl) { $globalUrl = "" }
$globalUrl = $globalUrl.Trim()

$msiUrl = [Environment]::GetEnvironmentVariable("WAUMsiUrl", "Process")
if ($null -eq $msiUrl) { $msiUrl = "" }
$msiUrl = $msiUrl.Trim()

if ([string]::IsNullOrWhiteSpace($globalUrl)) { throw "Missing env var: WAUAllowlistUrl" }
if ([string]::IsNullOrWhiteSpace($msiUrl))    { throw "Missing env var: WAUMsiUrl" }

$includeUdfNum = Get-SelectedUdfNumber -SelectorEnvName "WAUIncludeUDF" -DefaultNum $DEFAULT_INCLUDE_UDF
$excludeUdfNum = Get-SelectedUdfNumber -SelectorEnvName "WAUExcludeUDF" -DefaultNum $DEFAULT_EXCLUDE_UDF

$includeText = Get-UdfByNumber -Num $includeUdfNum
$excludeText = Get-UdfByNumber -Num $excludeUdfNum

$includeLines = Parse-AppIds -Text $includeText
$excludeLines = Parse-AppIds -Text $excludeText

$notificationLevel = Get-NotificationLevel

# --- Paths
$wauDir   = Join-Path $env:ProgramFiles "Winget-AutoUpdate"
$workDir  = Join-Path $env:ProgramData "WAU_Deploy"
$cacheDir = Join-Path $workDir "cache"
New-Item -ItemType Directory -Path $workDir,$cacheDir -Force | Out-Null

$globalLocal = Join-Path $cacheDir "global_included_apps.txt"
$globalMeta  = Join-Path $cacheDir "global_included_apps.meta.json"

# --- Refresh global allowlist cache (conditional GET)
Get-RemoteFileWithCache -Url $globalUrl -LocalPath $globalLocal -MetaPath $globalMeta
$globalLines = Load-LocalListLines -Path $globalLocal

# --- Compile final allowlist
$compiledAllow = Join-Path $workDir "included_apps.txt"
Write-AllowList -GlobalLines $globalLines -IncludeLines $includeLines -ExcludeLines $excludeLines -OutFile $compiledAllow

$finalCount = (Get-Content $compiledAllow | Where-Object { $_.Trim() -and -not $_.Trim().StartsWith("#") }).Count
Write-Output "Compiled allowlist entries: $finalCount (Include UDF_$includeUdfNum, Exclude UDF_$excludeUdfNum)"

# --- Download WAU MSI
$msiPath = Join-Path $workDir "WAU.msi"
Invoke-WebRequest -Uri $msiUrl -UseBasicParsing -OutFile $msiPath

# WAU copies included_apps.txt if placed next to WAU.msi during install. 
Copy-Item $compiledAllow (Join-Path $workDir "included_apps.txt") -Force

# --- Install WAU silently with logon-only schedule + whitelist + notification level
# /qn silent install supported; USEWHITELIST, NOTIFICATIONLEVEL, UPDATESATLOGON, UPDATESINTERVAL are MSI properties in WAU. 
$msiArgs = @(
  "/i `"$msiPath`"",
  "/qn",
  "USEWHITELIST=1",
  "UPDATESATLOGON=1",
  "UPDATESINTERVAL=Never",
  "NOTIFICATIONLEVEL=$notificationLevel"
) -join " "

Write-Output "Installing WAU (logon-only, notifications=$notificationLevel)..."
$proc = Start-Process -FilePath "msiexec.exe" -ArgumentList $msiArgs -Wait -PassThru
if ($proc.ExitCode -ne 0) { throw "WAU installation failed. msiexec exit code: $($proc.ExitCode)" }

# --- Enforce compiled allowlist post-install (idempotent)
New-Item -ItemType Directory -Path $wauDir -Force | Out-Null
Copy-Item $compiledAllow (Join-Path $wauDir "included_apps.txt") -Force

Write-Output "WAU installed and allowlist deployed: $wauDir\included_apps.txt"
exit 0