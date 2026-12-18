# ============================================================================
#  change_source.ps1 - Bulk/Single Webi "Change Source" WITHOUT Bruno
# ----------------------------------------------------------------------------
#  Mirrors the Bruno "00 - Bulk Change Source (All-in-One)" flow:
#    logon -> per doc: open -> list dataproviders -> compute mapping
#             (04a default GET / 04a2 GET+strategies) -> apply (04b POST)
#             -> save (empty PUT) -> close -> logoff.
#
#  Config is READ FROM environments/my-env.bru (same single source of truth
#  Bruno uses). Zero install: PowerShell ships with Windows.
#
#  USAGE (from the WebiChangeSource folder):
#     powershell -ExecutionPolicy Bypass -File .\change_source.ps1
#     # optional per-run overrides:
#     .\change_source.ps1 -DocIds "5418,5403" -StrategyMode custom -Test
# ============================================================================
[CmdletBinding()]
param(
  [string]$EnvFile,         # path to my-env.bru (default resolved below)
  [string]$DocIds,          # override docIds (comma separated)
  [string]$TargetUniverse,  # override targetuniverse
  [string]$SourceUniverse,  # override sourceuniverse (optional SI_ID of the source universe; leave blank to infer from each data provider)
  [ValidateSet("default","custom")] [string]$StrategyMode, # override strategyMode
  [switch]$Test,            # force dry run (runnerAction=test)
  [switch]$NoVerbose,       # suppress the [OK MAPPINGS] detail block (shown by default)
  [switch]$NoHttpTrace,     # suppress HTTP request/response detail (shown by default)
  [switch]$NoPause          # do not wait for Enter at the end
)

$ErrorActionPreference = "Stop"

# Force UTF-8 output so non-ASCII object names (Korean, Arabic, Chinese, etc.)
# are displayed correctly regardless of the Windows console code page.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
try { chcp 65001 | Out-Null } catch {}

# Resolve the script's own folder robustly ($PSScriptRoot can be empty in some
# launch contexts). Fall back to $MyInvocation, then the current directory.
$scriptDir = $PSScriptRoot
if (-not $scriptDir) { $scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
if (-not $scriptDir) { $scriptDir = (Get-Location).Path }

# Default env file = <scriptDir>\environments\my-env.bru unless -EnvFile given.
if (-not $EnvFile) { $EnvFile = Join-Path $scriptDir "environments\my-env.bru" }
$ProgressPreference = "SilentlyContinue"   # hide Invoke-WebRequest progress bar for clean logs
try { [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor [Net.SecurityProtocolType]::Tls11 -bor [Net.SecurityProtocolType]::Tls } catch {}

# ---------------- parse my-env.bru (vars { key: value }) ----------------
function Read-BruVars([string]$path) {
  if (-not (Test-Path $path)) { throw "Env file not found: $path" }
  $vars = @{}
  $inVars = $false
  foreach ($raw in Get-Content -LiteralPath $path) {
    $line = $raw.Trim()
    if ($line -match '^vars\s*\{') { $inVars = $true; continue }
    if ($inVars -and $line -eq '}') { break }
    if ($inVars -and $line -and ($line -notmatch '^//')) {
      $idx = $line.IndexOf(':')
      if ($idx -gt 0) {
        $key = $line.Substring(0, $idx).Trim()
        $val = $line.Substring($idx + 1).Trim()
        $vars[$key] = $val
      }
    }
  }
  return $vars
}

$cfg = Read-BruVars $EnvFile

# ---------------- resolve config (CLI overrides env file) ----------------
$baseUrl  = ($cfg['baseUrl']).TrimEnd('/')
$cms      = $cfg['cms']
$user     = $cfg['user']
$password = $cfg['password']
$auth     = $cfg['auth']
$target   = if ($TargetUniverse) { $TargetUniverse } else { $cfg['targetuniverse'] }
$source   = if ($SourceUniverse) { $SourceUniverse } else { $cfg['sourceuniverse'] }
$runnerAction = if ($Test) { "test" } elseif ($cfg['runnerAction']) { $cfg['runnerAction'] } else { "change" }
$dryRun   = ($runnerAction.ToLower() -eq "test")
$mode     = if ($StrategyMode) { $StrategyMode } elseif ($cfg['strategyMode']) { $cfg['strategyMode'] } else { "default" }
$useCustom = ($mode.ToLower() -eq "custom")
$docIdsRaw = if ($DocIds) { $DocIds } else { $cfg['docIds'] }

$REST = "$baseUrl/biprws"

# doc ids: extract every alphanumeric token (works the same in Windows
# PowerShell 5.1 and PowerShell 7, regardless of the separator byte in the
# file). Build a plain [string[]] and de-dupe preserving order.
[string[]]$docIds = @()
if ($docIdsRaw) {
  $rawStr = [string]$docIdsRaw
  # NOTE: do NOT use $matches - it is a reserved automatic variable in PowerShell.
  $mc = [System.Text.RegularExpressions.Regex]::Matches($rawStr, '[A-Za-z0-9_]+')
  $ordered = New-Object 'System.Collections.Generic.List[string]'
  $seen = New-Object 'System.Collections.Generic.HashSet[string]'
  for ($k = 0; $k -lt $mc.Count; $k++) {
    $tok = $mc[$k].Value
    if ($tok -and $seen.Add($tok)) { $ordered.Add($tok) }
  }
  $docIds = $ordered.ToArray()
}

# strategies body (custom mode). Use mappingStrategies from env if present+valid.
function Get-Strategies($cfg) {
  $raw = $cfg['mappingStrategies']
  if ($raw) {
    try { return ($raw | ConvertFrom-Json) } catch {
      Write-Host "  [STRATEGY] invalid mappingStrategies JSON - using built-in default."
    }
  }
  return [pscustomobject]@{
    strategies = [pscustomobject]@{
      strategy = @(
        [pscustomobject]@{ name = "SamePath";          enabled = $true  },
        [pscustomobject]@{ name = "SameTechnicalName"; enabled = $true  },
        [pscustomobject]@{ name = "SameName";          enabled = $true  },
        [pscustomobject]@{ name = "Removal";           enabled = $false }
      )
    }
  }
}
$STRATEGIES = if ($useCustom) { Get-Strategies $cfg } else { $null }

# ---------------- HTTP helper ----------------
$script:token = $null
$script:csrfToken = $null
$script:apiSeq = 0

# HTTP trace indent level. Workflow steps set this so that HTTP detail appears
# nested beneath the current step. Default = 2 spaces (top-level calls).
$script:httpIndent = "  "

function Write-HttpTrace([int]$seq, [string]$method, [string]$uri, $bodyObj, [string]$bodyJson, [int]$status, [string]$responseBody) {
  if ($NoHttpTrace) { return }
  $pad = $script:httpIndent
  Write-Host ("{0}  [HTTP #{1}] {2} {3}" -f $pad, $seq, $method, $uri)
  if ($bodyObj -ne $null) {
    try {
      $payloadStr = $bodyObj | ConvertTo-Json -Depth 10 -Compress
      if ($uri -match '/logon') { $payloadStr = $payloadStr -replace '"password"\s*:\s*"[^"]*"', '"password":"***"' }
      Write-Host ("{0}    >>> payload: {1}" -f $pad, $payloadStr)
    } catch { Write-Host ("{0}    >>> payload: (unserializable)" -f $pad) }
  } elseif ($bodyJson) {
    $safeJson = $bodyJson
    if ($uri -match '/logon') { $safeJson = $safeJson -replace '"password"\s*:\s*"[^"]*"', '"password":"***"' }
    Write-Host ("{0}    >>> payload: {1}" -f $pad, $safeJson)
  }
  Write-Host ("{0}    <<< status: {1}" -f $pad, $status)
  $safeResponse = $responseBody
  if ($uri -match '/logon') { $safeResponse = $safeResponse -replace '"logonToken"\s*:\s*"[^"]*"', '"logonToken":"***"' }
  $respSnippet = if ($safeResponse.Length -gt 2000) { $safeResponse.Substring(0,2000) + " ...[truncated]" } else { $safeResponse }
  Write-Host ("{0}    <<< response: {1}" -f $pad, $respSnippet)
}

# Force UTF-8 decoding of the response body. Windows PowerShell 5.1's
# Invoke-WebRequest uses the system default encoding (often Windows-1252)
# when the server omits charset=utf-8 in Content-Type, mangling non-ASCII
# characters (Korean, Arabic, Chinese, etc.). Re-decode from raw bytes.
function Get-Utf8Body($resp) {
  try {
    if ($resp.RawContentStream) {
      $resp.RawContentStream.Position = 0
      $reader = New-Object System.IO.StreamReader($resp.RawContentStream, [System.Text.Encoding]::UTF8)
      try { return $reader.ReadToEnd() } finally { $reader.Close() }
    }
  } catch {}
  # Fallback: use Content as-is (PS 7+ or simple ASCII responses)
  return $resp.Content
}

function Invoke-Api {
  param(
    [string]$Method,
    [string]$Path,
    $Body = $null,
    [switch]$FetchCsrf
  )
  $script:apiSeq++
  $headers = @{ "Accept" = "application/json" }
  if ($script:token) { $headers["X-SAP-LogonToken"] = $script:token }
  if ($FetchCsrf) { $headers["X-CSRF-Token"] = "fetch" }
  elseif ($script:csrfToken) { $headers["X-CSRF-Token"] = $script:csrfToken }
  $uri = "$REST$Path"
  try {
    if ($null -ne $Body) {
      $json = $Body | ConvertTo-Json -Depth 40 -Compress
      $resp = Invoke-WebRequest -Uri $uri -Method $Method -Headers $headers `
                -ContentType "application/json" -Body $json -UseBasicParsing
    } else {
      $resp = Invoke-WebRequest -Uri $uri -Method $Method -Headers $headers `
                -ContentType "application/json" -UseBasicParsing
    }
    $result = [pscustomobject]@{ ok = $true; status = [int]$resp.StatusCode; headers = $resp.Headers; body = (Get-Utf8Body $resp) }
    Write-HttpTrace $script:apiSeq $Method $uri $Body $null $result.status $result.body
    return $result
  } catch {
    $status = 0; $bodyTxt = $_.Exception.Message
    if ($_.Exception.Response) {
      try {
        $status = [int]$_.Exception.Response.StatusCode.value__
        $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $bodyTxt = $sr.ReadToEnd() } finally { $sr.Close() }
      } catch {}
    }
    $result = [pscustomobject]@{ ok = $false; status = $status; headers = $null; body = $bodyTxt }
    Write-HttpTrace $script:apiSeq $Method $uri $Body $null $result.status $result.body
    return $result
  }
}

# Send a raw JSON string body (used to re-post the exact mapping payload)
function Invoke-ApiRaw {
  param([string]$Method, [string]$Path, [string]$JsonBody)
  $script:apiSeq++
  $headers = @{ "Accept" = "application/json" }
  if ($script:token) { $headers["X-SAP-LogonToken"] = $script:token }
  if ($script:csrfToken) { $headers["X-CSRF-Token"] = $script:csrfToken }
  $uri = "$REST$Path"
  try {
    $resp = Invoke-WebRequest -Uri $uri -Method $Method -Headers $headers `
              -ContentType "application/json" -Body $JsonBody -UseBasicParsing
    $result = [pscustomobject]@{ ok = $true; status = [int]$resp.StatusCode; body = (Get-Utf8Body $resp) }
    Write-HttpTrace $script:apiSeq $Method $uri $null $JsonBody $result.status $result.body
    return $result
  } catch {
    $status = 0; $bodyTxt = $_.Exception.Message
    if ($_.Exception.Response) {
      try {
        $status = [int]$_.Exception.Response.StatusCode.value__
        $sr = New-Object System.IO.StreamReader($_.Exception.Response.GetResponseStream(), [System.Text.Encoding]::UTF8)
        try { $bodyTxt = $sr.ReadToEnd() } finally { $sr.Close() }
      } catch {}
    }
    $result = [pscustomobject]@{ ok = $false; status = $status; body = $bodyTxt }
    Write-HttpTrace $script:apiSeq $Method $uri $null $JsonBody $result.status $result.body
    return $result
  }
}

function As-Array($x) {
  if ($null -eq $x) { return @() }
  if ($x -is [System.Array]) { return $x }
  return @($x)
}

function Resolve-SourceCuid([string]$docId, $dp) {
  $encDp = [uri]::EscapeDataString([string]$dp.id)
  $detail = Invoke-Api -Method GET -Path "/raylight/v1/documents/$docId/dataproviders/$encDp"
  if (-not $detail.ok) { throw "Data provider details failed (HTTP $($detail.status)): $($detail.body)" }
  $metadata = ($detail.body | ConvertFrom-Json).dataprovider
  if (-not $metadata) { throw "Data provider details contain no dataprovider object." }
  $cuid = [string]$metadata.dataSourceCuid
  if (-not $cuid) { throw "Data provider details contain no dataSourceCuid." }
  return $cuid
}

# Resolve sourceuniverse to a CUID (once). If it looks like a CUID already, use
# it as-is. If numeric (SI_ID), query CMS to get the CUID.
$script:sourceCuid = $null
function Resolve-SourceFilterCuid([string]$sourceValue) {
  if ($script:sourceCuid) { return $script:sourceCuid }
  if ($sourceValue -match '^[0-9]+$') {
    # Numeric SI_ID -> look up CUID via CMS query
    $template = Invoke-Api -Method GET -Path "/v1/cmsquery" -FetchCsrf
    if (-not $template.ok) { throw "CMS query initialization failed (HTTP $($template.status)): $($template.body)" }
    if ($template.headers -and $template.headers["X-CSRF-Token"]) {
      $script:csrfToken = [string]$template.headers["X-CSRF-Token"]
    }
    $query = "SELECT SI_ID, SI_CUID FROM CI_APPOBJECTS WHERE SI_ID=$sourceValue"
    $lookup = Invoke-Api -Method POST -Path "/v1/cmsquery?page=1&pagesize=2" -Body @{ query = $query }
    if (-not $lookup.ok) { throw "Source SI_ID->CUID lookup failed (HTTP $($lookup.status)): $($lookup.body)" }
    $entries = @(($lookup.body | ConvertFrom-Json).entries | Where-Object { $null -ne $_ })
    if ($entries.Count -ne 1 -or -not $entries[0].SI_CUID) {
      throw "Expected exactly one CMS object for SI_ID $sourceValue, got $($entries.Count)."
    }
    $script:sourceCuid = [string]$entries[0].SI_CUID
  } else {
    # Already a CUID string
    $script:sourceCuid = $sourceValue
  }
  return $script:sourceCuid
}

function Close-Doc([string]$docId) {
  $script:httpIndent = "    "
  $close = Invoke-Api -Method PUT -Path "/raylight/v1/documents/$docId/occurrences/0" `
             -Body (@{ occurrence = @{ state = @{ '$' = "Unused" } } })
  Write-Host ("  [CLOSE] occurrences/0 -> Unused (status {0})" -f $close.status)
  $script:httpIndent = "  "
}

# ---------------- MAIN ----------------
$line = ("=" * 60)
Write-Host $line
Write-Host ("BULK CHANGE SOURCE (PowerShell)  |  mode = {0}  |  target universe = {1}" -f $(if ($dryRun) {"DRY RUN (test)"} else {"CHANGE"}), $target)
if ($source) {
  Write-Host ("Source universe filter: {0}  (only DPs using this universe will be changed)" -f $source)
} else {
  Write-Host "Source universe filter: (none - ALL data providers will be changed)"
}
Write-Host ("Strategy: {0}" -f $(if ($useCustom) {"CUSTOM (declared strategies)"} else {"DEFAULT (regular mapping)"}))
Write-Host ("REST root: {0}" -f $REST)
Write-Host ("Config file: {0}" -f $EnvFile)
Write-Host ("Documents to process: {0}  (count={1})" -f ($docIds -join ", "), $docIds.Count)
Write-Host $line

if ($docIds.Count -eq 0) { Write-Host "ABORT: docIds is empty (my-env.bru or -DocIds)."; exit 1 }
if (-not $target)        { Write-Host "ABORT: targetuniverse is empty."; exit 1 }

# Logon
$script:httpIndent = "  "
$logon = Invoke-Api -Method POST -Path "/logon/long" -Body (@{ userName = $user; password = $password; auth = $auth; cms = $cms })
if (-not $logon.ok) { Write-Host "ABORT: logon failed status=$($logon.status) (response body omitted for security)"; exit 1 }
$script:token = $null
if ($logon.headers -and $logon.headers["X-SAP-LogonToken"]) { $script:token = [string]$logon.headers["X-SAP-LogonToken"] }
if (-not $script:token) { try { $script:token = ($logon.body | ConvertFrom-Json).logonToken } catch {} }
if ($script:token) { $script:token = $script:token.Trim([char]34) }
if (-not $script:token) {
  Write-Host "ABORT: no logon token returned."
  Invoke-Api -Method POST -Path "/logoff" | Out-Null
  exit 1
}
Write-Host "[LOGON] ok"

# Eagerly resolve the source filter CUID so it appears once in the startup
# banner, not mid-flow inside the first DP that triggers it.
if ($source) {
  try {
    $null = Resolve-SourceFilterCuid $source
    Write-Host ("[SOURCE] filter CUID = {0}  (resolved from sourceuniverse={1})" -f $script:sourceCuid, $source)
  } catch {
    Write-Host ("[SOURCE] FAILED to resolve sourceuniverse={0} :: {1}" -f $source, $_.Exception.Message)
    Write-Host "ABORT: cannot continue without a valid source filter."
    Invoke-Api -Method POST -Path "/logoff" | Out-Null
    exit 1
  }
}

$summary = New-Object System.Collections.ArrayList

try {
  foreach ($docId in $docIds) {
  Write-Host ""
  Write-Host ("---- DOC {0} ----" -f $docId)
  $r = [ordered]@{ docId = $docId; status = "OK"; queries = 0; changed = 0; skipped = 0; failed = 0 }

  # Open
  $script:httpIndent = "    "   # nest HTTP traces under doc-level steps
  $open = Invoke-Api -Method GET -Path "/raylight/v1/documents/$docId"
  if (-not $open.ok) {
    if ($open.status -eq 404) {
      Write-Host "  [OPEN]  NOT FOUND - docId $docId does not exist (HTTP 404). Check docIds in my-env.bru."
      $r.status = "NOT_FOUND"
    } elseif ($open.status -eq 401 -or $open.status -eq 403) {
      Write-Host "  [OPEN]  NOT AUTHORIZED for docId $docId (HTTP $($open.status))."
      $r.status = "NOT_AUTHORIZED"
    } else {
      Write-Host "  [OPEN]  FAILED for docId $docId status=$($open.status) :: $($open.body)"
      $r.status = "OPEN_FAILED"
      Close-Doc $docId
    }
    [void]$summary.Add([pscustomobject]$r)
    continue
  }
  $docName = $docId
  try { $docName = ($open.body | ConvertFrom-Json).document.name } catch {}
  Write-Host "  [OPEN]  `"$docName`""

  # List data providers
  $dpResp = Invoke-Api -Method GET -Path "/raylight/v1/documents/$docId/dataproviders"
  if (-not $dpResp.ok) {
    Write-Host "  [DPs]   FAILED status=$($dpResp.status) :: $($dpResp.body)"
    $r.status = "DP_LIST_FAILED"
    [void]$summary.Add([pscustomobject]$r)
    Close-Doc $docId
    continue
  }
  $providers = @()
  try { $providers = @(As-Array (($dpResp.body | ConvertFrom-Json).dataproviders.dataprovider)) } catch { $providers = @() }
  $r.queries = @($providers).Count
  Write-Host ("  [DPs]   found {0} data provider(s)" -f @($providers).Count)

  foreach ($dp in $providers) {
    $dpId   = $dp.id
    $dpName = if ($dp.name) { $dp.name } else { $dpId }
    Write-Host ""
    Write-Host ("    DP `"{0}`" ({1})" -f $dpName, $dpId)
    Write-Host  "    |"

    # ---- Phase 1: Identify + filter ----
    $script:httpIndent = "            "   # nest HTTP traces under phase 1
    try {
      $dpCuid = Resolve-SourceCuid $docId $dp
    } catch {
      if ($source) {
        $r.failed++
        $r.status = "SOURCE_RESOLUTION_FAILED"
        Write-Host ("      1. Identify FAILED - {0}" -f $_.Exception.Message)
        continue
      }
      $dpCuid = "(unavailable)"
    }

    if ($source) {
      # Filter is already resolved at startup — just compare
      $filterCuid = $script:sourceCuid
      if ($dpCuid -cne $filterCuid) {
        Write-Host ("      1. Identify this DP uses {0} -- not {1} -> SKIP" -f $dpCuid, $filterCuid)
        $r.skipped++
        continue
      }
      Write-Host ("      1. Identify this DP uses {0} -> MATCH (will be changed)" -f $dpCuid)
    } else {
      Write-Host ("      1. Identify this DP uses {0}" -f $dpCuid)
    }

    # ---- Phase 2: Compute mapping ----
    $script:httpIndent = "            "   # nest HTTP traces under phase 2
    $encDp  = [uri]::EscapeDataString([string]$dpId)
    $encTgt = [uri]::EscapeDataString([string]$target)
    $amp = [char]38   # '&' - build the query string safely
    $mapPath = "/raylight/v1/documents/$docId/dataproviders/mappings?originDataproviderIds=$encDp" + $amp + "targetDatasourceId=$encTgt" + $amp + "skipChecking=false"

    $viaReq = if ($useCustom) { "custom strategies" } else { "default" }
    Write-Host ("      2. Mapping  computing ({0}) ..." -f $viaReq)
    $mapCompute = Invoke-Api -Method GET -Path $mapPath -Body $STRATEGIES
    $mapMode = if ($useCustom) { "custom" } else { "default" }
    if (-not $mapCompute.ok -and $useCustom) {
      Write-Host ("         Mapping  custom strategies failed (status {0}) -> falling back to default" -f $mapCompute.status)
      $mapCompute = Invoke-Api -Method GET -Path $mapPath
      $mapMode = "default(fallback)"; $viaReq = "default (fallback)"
    }
    if (-not $mapCompute.ok) {
      $r.failed++
      Write-Host ("         Mapping  FAILED (status {0}) - {1}" -f $mapCompute.status, $mapCompute.body)
      continue
    }

    # summarise mapping status (property name is "@status")
    $statusProp  = [char]64 + "status"    # "@status"
    $messageProp = [char]64 + "message"   # "@message"
    $mappingArr = @()
    try { $mappingArr = As-Array (($mapCompute.body | ConvertFrom-Json).mappings.content.mapping) } catch { $mappingArr = @() }
    $okEntries  = @($mappingArr | Where-Object {
      $prop = $_.PSObject.Properties[$statusProp]
      -not $prop -or (([string]$prop.Value).ToLower() -eq "ok")
    })
    $notOk = @($mappingArr | Where-Object {
      $prop = $_.PSObject.Properties[$statusProp]
      $prop -and (([string]$prop.Value).ToLower() -ne "ok")
    })
    Write-Host ("         Mapping  {0} object(s): {1} Ok, {2} not-Ok" -f $mappingArr.Count, $okEntries.Count, $notOk.Count)

    # Helper: format one mapping entry as a single line
    function Format-MappingEntry($entry) {
      $statusValue  = $entry.PSObject.Properties[$statusProp]
      $entryStatus  = if ($statusValue -and $statusValue.Value) { [string]$statusValue.Value } else { "Ok" }
      $entryMessage = try { [string]$entry.PSObject.Properties[$messageProp].Value } catch { "" }
      $srcId   = try { [string]$entry.source.id   } catch { "?" }
      $srcName = try { [string]$entry.source.name } catch { "" }
      $srcDisp = if ($srcName -and $srcName -ne $srcId) { "$srcId ('$srcName')" } else { $srcId }
      $tgtId   = try { [string]$entry.target.id   } catch { "" }
      $tgtName = try { [string]$entry.target.name } catch { "" }
      $tgtDisp = if ($tgtId) {
        if ($tgtName -and $tgtName -ne $tgtId) { "$tgtId ('$tgtName')" } else { $tgtId }
      } else { "(no match)" }

      $arrow = if ($tgtId) { " -> " } else { " -x " }
      $line = "            $entryStatus  $srcDisp$arrow$tgtDisp"
      if ($entryMessage) { $line += "  ($entryMessage)" }
      return $line
    }

    # Dump Ok entries by default; suppress with -NoVerbose
    if (-not $NoVerbose -and $okEntries.Count -gt 0) {
      Write-Host "            [Ok]"
      foreach ($entry in $okEntries) { Write-Host (Format-MappingEntry $entry) }
    }

    # Always dump not-Ok entries (actionable, always relevant)
    if ($notOk.Count -gt 0) {
      Write-Host "            [Not-Ok]"
      foreach ($entry in $notOk) { Write-Host (Format-MappingEntry $entry) }
    }

    # ---- Phase 3: Apply change source ----
    $script:httpIndent = "            "   # nest HTTP traces under phase 3
    if ($dryRun) {
      Write-Host ("      3. Change   DRY RUN: {0} -> {1} (not applied)" -f $dpCuid, $target)
      $r.skipped++
      continue
    }

    Write-Host ("      3. Change   {0} -> {1} ..." -f $dpCuid, $target)
    $mapPost = Invoke-ApiRaw -Method POST -Path $mapPath -JsonBody $mapCompute.body
    if ($mapPost.ok) {
      $r.changed++
      Write-Host ("         Change   OK (status {0})" -f $mapPost.status)
    } else {
      $r.failed++
      $errMsg = ""
      if ($mapPost.body) {
        try {
          $errObj = $mapPost.body | ConvertFrom-Json
          if ($errObj.error.message) {
            $errMsg = "[$($errObj.error.error_code)] $($errObj.error.message)"
          } elseif ($errObj.message) {
            $errMsg = $errObj.message
          }
        } catch {}
        if (-not $errMsg) {
          $raw = [string]$mapPost.body
          $errMsg = if ($raw.Length -gt 300) { $raw.Substring(0, 300) + "..." } else { $raw }
        }
      }
      if (-not $errMsg) { $errMsg = "(no response body)" }
      Write-Host ("         Change   FAILED (status {0})" -f $mapPost.status)
      Write-Host ("            Reason: {0}" -f $errMsg)
      if ($notOk.Count -gt 0) {
        Write-Host ("            Hint:   {0} of {1} mapping(s) were not-Ok -> server may reject when unmatched objects exist" -f $notOk.Count, $mappingArr.Count)
      }
    }
  }

  # ---- Document-level: Save + Close ----
  $script:httpIndent = "    "   # nest HTTP traces under doc-level steps
  if ($dryRun) {
    Write-Host "  [SAVE]  n/a (dry run)"
  } elseif ($r.changed -gt 0) {
    $save = Invoke-Api -Method PUT -Path "/raylight/v1/documents/$docId"
    if ($save.ok) {
      Write-Host ("  [SAVE]  PUT documents/{0} -> OK (status {1})" -f $docId, $save.status)
    } else {
      $r.status = "SAVE_FAILED"
      Write-Host ("  [SAVE]  FAILED status={0} :: {1}" -f $save.status, $save.body)
    }
  } else {
    Write-Host "  [SAVE]  nothing changed"
  }

  Close-Doc $docId
    [void]$summary.Add([pscustomobject]$r)
  }

# ---------------- SUMMARY ----------------
Write-Host ""
Write-Host $line
Write-Host "SUMMARY"
Write-Host $line
  $totalChanged = 0; $totalFailed = 0; $totalSkipped = 0
  foreach ($s in $summary) {
    $totalChanged += $s.changed; $totalFailed += $s.failed; $totalSkipped += $s.skipped
    $marker = if ($s.failed -gt 0) { " *** HAS FAILURES ***" } else { "" }
    Write-Host ("  Doc {0}: {1} DP(s) -> {2} changed, {3} skipped, {4} failed  [{5}]{6}" -f $s.docId, $s.queries, $s.changed, $s.skipped, $s.failed, $s.status, $marker)
  }
  Write-Host ("  ----")
  Write-Host ("  Total: {0} doc(s) -> {1} changed, {2} skipped, {3} failed" -f $summary.Count, $totalChanged, $totalSkipped, $totalFailed)
  Write-Host $line
} finally {
  if ($script:token) {
    $script:httpIndent = "  "
    $off = Invoke-Api -Method POST -Path "/logoff"
    Write-Host ("[LOGOFF] status {0}" -f $off.status)
  }
  Write-Host "Done."
}

# Keep the window open when the script is double-clicked / launched in its own
# window, so the console logs remain visible. Skips the pause in -Test/CI or
# when NoPause is set.
if (-not $NoPause) {
  try {
    Write-Host ""
    Read-Host "Press Enter to close"
  } catch { }
}
