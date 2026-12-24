# kimi_oauth_refresh_probe.ps1 -- safe one-shot OAuth refresh probe for Kimi Code.
#
# Performs ONE standard OAuth refresh against https://auth.kimi.com/api/oauth/token
# using the same grant parameters as the Kimi Code client itself, then:
#   - reports HTTP status, expires_in and whether refresh_token rotated (booleans/lengths only)
#   - checks the fresh access_token against GET /coding/v1/usages
#   - persists the rotated pair back to kimi-code.json ONLY IF the file on disk still
#     matches what we read (optimistic concurrency, atomic temp+replace); never touches
#     the file if Kimi Code itself already wrote a newer pair meanwhile.
#
# Deliberately does NOT replay the old refresh_token a second time: OAuth servers with
# reuse detection can revoke the whole token family on replay.
#
# Never prints token values. Pure ASCII.
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_oauth_refresh_probe.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_oauth_refresh_probe.ps1 -SelfTest

param(
    [string]$Creds = "",
    [switch]$SelfTest
)

$ErrorActionPreference = 'Stop'

function Invoke-OAuthRefresh([string]$RefreshToken, [string]$ClientId, [string]$OAuthHost, [hashtable]$DeviceHeaders) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $url = $OAuthHost.TrimEnd('/') + '/api/oauth/token'
    $body = 'client_id=' + [Uri]::EscapeDataString($ClientId) +
            '&grant_type=refresh_token&refresh_token=' + [Uri]::EscapeDataString($RefreshToken)
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'POST'
    $req.ContentType = 'application/x-www-form-urlencoded'
    $req.Accept = 'application/json'
    $req.UserAgent = 'kimi-code-probe/1.0'
    $req.Timeout = 20000
    foreach ($k in $DeviceHeaders.Keys) {
        if ($k -ne 'User-Agent') { $req.Headers.Add($k, [string]$DeviceHeaders[$k]) }
    }
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($body)
    $req.ContentLength = $bytes.Length
    $st = $req.GetRequestStream(); $st.Write($bytes, 0, $bytes.Length); $st.Close()
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd(); $sr.Close(); $code = [int]$resp.StatusCode; $resp.Close()
    } catch [System.Net.WebException] {
        if (-not $_.Exception.Response) { throw }
        $r = $_.Exception.Response
        $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd(); $sr.Close(); $code = [int]$r.StatusCode
    }
    $errCode = ''
    $obj = $null
    try { $obj = $txt | ConvertFrom-Json } catch {}
    if ($code -ne 200 -and $obj -ne $null -and $obj.error) { $errCode = [string]$obj.error }
    return @{ Status = $code; Json = $obj; ErrorCode = $errCode }
}

function Save-CredsIfUnchanged([string]$Path, [string]$OriginalRaw, [pscustomobject]$Fresh, [string]$OldRt = '') {
    $nowRaw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ($nowRaw -ne $OriginalRaw) {
        return 'skipped: file changed on disk (another refresher won); leaving it alone'
    }
    $orig = $OriginalRaw | ConvertFrom-Json
    $exp = [int64][Math]::Floor(([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())) + [int64]$Fresh.expires_in
    $rt = [string]$Fresh.refresh_token
    if ([string]::IsNullOrEmpty($rt)) { $rt = $OldRt }
    $ordered = [ordered]@{
        access_token  = [string]$Fresh.access_token
        refresh_token = $rt
        expires_at    = $exp
        scope         = $(if ($Fresh.scope) { [string]$Fresh.scope } else { [string]$orig.scope })
        token_type    = $(if ($Fresh.token_type) { [string]$Fresh.token_type } else { 'Bearer' })
        expires_in    = [int]$Fresh.expires_in
    }
    $json = ($ordered | ConvertTo-Json) + "`n"
    $enc = New-Object System.Text.UTF8Encoding($false)
    $tmp = Join-Path (Split-Path $Path -Parent) ('.kimi-code-probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($tmp, $json, $enc)
        $check = [IO.File]::ReadAllText($tmp, $enc) | ConvertFrom-Json
        if ([string]$check.refresh_token -ne $rt -or [string]$check.access_token -ne [string]$Fresh.access_token) {
            throw 'temp file verification failed'
        }
        if ([IO.File]::ReadAllText($Path, $enc) -ne $OriginalRaw) {
            return 'skipped: file changed right before replace'
        }
        [IO.File]::Replace($tmp, $Path, [NullString]::Value)
        return 'saved atomically (file had not changed)'
    } finally {
        if (Test-Path -LiteralPath $tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
    }
}

if ($SelfTest) {
    $dir = Join-Path $env:TEMP ('kc-cred-test-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    try {
        $p = Join-Path $dir 'kimi-code.json'
        $origObj = [ordered]@{ access_token = 'old-at'; refresh_token = 'old-rt'; expires_at = 1; scope = 'kimi-code'; token_type = 'Bearer'; expires_in = 900 }
        $raw = ($origObj | ConvertTo-Json) + "`n"
        $enc = New-Object System.Text.UTF8Encoding($false)
        [IO.File]::WriteAllText($p, $raw, $enc)
        $origParsed = $raw | ConvertFrom-Json
        $fresh = [pscustomobject]@{ access_token = 'new-at'; refresh_token = 'new-rt'; expires_in = 900; scope = 'kimi-code'; token_type = 'Bearer' }
        $r1 = Save-CredsIfUnchanged $p $raw $fresh
        $after = [IO.File]::ReadAllText($p) | ConvertFrom-Json
        if ($r1 -notlike 'saved*' -or $after.refresh_token -ne 'new-rt') { Write-Output "FAIL case1: $r1"; exit 1 }
        $r2 = Save-CredsIfUnchanged $p $raw $fresh
        if ($r2 -notlike 'skipped*') { Write-Output "FAIL case2: $r2"; exit 1 }
        Write-Output 'SelfTest PASS (concurrency guard + atomic save ok, no network calls)'
    } finally { Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue }
    exit 0
}

if (-not $Creds) {
    $Creds = Join-Path $env:USERPROFILE '.kimi-code\credentials\kimi-code.json'
}
if (-not (Test-Path -LiteralPath $Creds)) { Write-Output "credentials file not found: $Creds"; exit 1 }

$raw = [IO.File]::ReadAllText($Creds, [Text.Encoding]::UTF8)
$j = $raw | ConvertFrom-Json
$rt0 = [string]$j.refresh_token
$at0 = [string]$j.access_token
if ([string]::IsNullOrEmpty($rt0)) { Write-Output 'FAIL: no refresh_token in file'; exit 1 }

$homeDir = Split-Path (Split-Path $Creds -Parent) -Parent
$devHeaders = @{}
$devFile = Join-Path $homeDir 'device_id'
if (Test-Path -LiteralPath $devFile) {
    $did = (Get-Content -LiteralPath $devFile -Raw).Trim()
    if ($did) { $devHeaders['X-Msh-Device-Id'] = $did }
}
$devHeaders['X-Msh-Platform'] = 'Windows'
$devHeaders['X-Msh-Version'] = '1.0.0'

$oauthHost = if ($env:KIMI_CODE_OAUTH_HOST) { $env:KIMI_CODE_OAUTH_HOST } elseif ($env:KIMI_OAUTH_HOST) { $env:KIMI_OAUTH_HOST } else { 'https://auth.kimi.com' }
$clientId = '17e5f671-d194-4dfb-9706-5516cb48c098'

Write-Output 'step 1: one normal OAuth refresh (no replay of old refresh_token)'
$res = Invoke-OAuthRefresh $rt0 $clientId $oauthHost $devHeaders
Write-Output ("HTTP status   : " + $res.Status)
if ($res.Status -ne 200) {
    Write-Output ("error code    : " + $res.ErrorCode)
    Write-Output 'FAIL: refresh rejected; kimi-code.json untouched'
    exit 1
}
$fresh = $res.Json
$rtNew = [string]$fresh.refresh_token
$atNew = [string]$fresh.access_token
Write-Output ("expires_in    : " + $fresh.expires_in)
Write-Output ("scope         : " + $fresh.scope)
Write-Output ("refresh rotated: " + ($rtNew -ne $rt0) + " (new rt len=" + $rtNew.Length + ", old rt len=" + $rt0.Length + ")")
Write-Output ("access changed: " + ($atNew -ne $at0) + " (at len=" + $atNew.Length + ")")
Write-Output ("has new rt    : " + (-not [string]::IsNullOrEmpty($rtNew)))

$saveMsg = Save-CredsIfUnchanged $Creds $raw $fresh
Write-Output ("persist       : " + $saveMsg)
$onDisk = [IO.File]::ReadAllText($Creds) | ConvertFrom-Json
Write-Output ("disk token is usable: " + (-not [string]::IsNullOrEmpty([string]$onDisk.access_token) -and -not [string]::IsNullOrEmpty([string]$onDisk.refresh_token)))

Write-Output 'step 2: verify fresh access_token against /coding/v1/usages'
$useToken = if ($saveMsg -like 'skipped*') { [string]$onDisk.access_token } else { $atNew }
$req = [System.Net.HttpWebRequest]::Create('https://api.kimi.com/coding/v1/usages')
$req.Method = 'GET'; $req.Accept = 'application/json'
$req.Headers.Add('Authorization', 'Bearer ' + $useToken)
$resp = $req.GetResponse()
$sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
$utxt = $sr.ReadToEnd(); $sr.Close(); $code = [int]$resp.StatusCode; $resp.Close()
Write-Output ("usages HTTP   : " + $code)
if ($code -eq 200) {
    $u = $utxt | ConvertFrom-Json
    if ($u.usages -and $u.usages.limit_month_total) {
        Write-Output ("month_total used_ratio: " + $u.usages.limit_month_total.used_ratio + " reset: " + $u.usages.limit_month_total.reset_time)
    }
    Write-Output 'PASS: OAuth self-refresh round-trip works without desktop'
} else {
    Write-Output 'FAIL: usages rejected fresh token'
    exit 1
}
