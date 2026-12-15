# kimi_code_probe.ps1 -- read-only probe for the Kimi Code OAuth token.
#
#   1. shows whether ~/.kimi-code/credentials/kimi-code.json holds a fresh token
#   2. POST GetSubscriptionStats  (the monthly membership figure the pet prints)
#   3. GET  api.kimi.com/coding/v1/usages (what Kimi Code itself uses; new plans
#      carry limit_month_total there)
#
# Prints status codes and field names only - never token material, never writes
# anything back. Run from the repo root:
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_code_probe.ps1
#
param(
    [string]$Creds = ""
)

$ErrorActionPreference = 'Stop'
if (-not $Creds) { $Creds = Join-Path $env:USERPROFILE '.kimi-code\credentials\kimi-code.json' }
if (-not (Test-Path -LiteralPath $Creds)) { Write-Host "credentials file not found: $Creds"; exit 1 }

$j = Get-Content -LiteralPath $Creds -Raw | ConvertFrom-Json
$tok = [string]$j.access_token
$now = [int][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
$exp = 0
if ($j.PSObject.Properties['expires_at']) { $exp = [int64]$j.expires_at }

Write-Host ("credentials : {0}" -f $Creds)
Write-Host ("scope       : {0}" -f [string]$j.scope)
Write-Host ("access_token: {0} chars, expires_at in {1}s" -f $tok.Length, ($exp - $now))
if ($exp -gt 0 -and $exp -le $now) {
    Write-Host "WARNING: access_token is expiring/expired - open Kimi Code (send one message) so it refreshes, then rerun."
}

[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Invoke-Probe([string]$method, [string]$url, [string]$body, [string]$label) {
    Write-Host "---- $label"
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = $method
    $req.Accept = 'application/json'
    $req.UserAgent = 'kimi-code-probe/1.0'
    $req.Headers.Add('Connect-Protocol-Version', '1')
    $req.Headers.Add('Authorization', 'Bearer ' + $tok)
    $req.Timeout = 20000
    if ($body) {
        $req.ContentType = 'application/json'
        $p = [System.Text.Encoding]::UTF8.GetBytes($body)
        $req.ContentLength = $p.Length
        $st = $req.GetRequestStream(); $st.Write($p, 0, $p.Length); $st.Close()
    }
    try {
        $resp = $req.GetResponse()
        $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd(); $sr.Close(); $code = [int]$resp.StatusCode; $resp.Close()
    } catch [System.Net.WebException] {
        if (-not $_.Exception.Response) { Write-Host ("request failed: " + $_.Exception.Message); return }
        $r = $_.Exception.Response
        $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $txt = $sr.ReadToEnd(); $sr.Close(); $code = [int]$r.StatusCode
    }
    Write-Host ("HTTP        : {0}  ({1} bytes)" -f $code, $txt.Length)
    if ($code -ne 200) { Write-Host ("body head   : {0}" -f $txt.Substring(0, [Math]::Min(200, $txt.Length))); return }
    foreach ($k in 'subscriptionBalance','ratelimitCode5h','ratelimitCode7d','boosterWallets',
                   'limit_5h','limit_7d','limit_month_total','limit_month_code','used_ratio',
                   'month_total','month_code','quota') {
        if ($txt.Contains($k)) { Write-Host ("has {0} : True" -f $k) }
    }
    try {
        $o = $txt | ConvertFrom-Json
        Write-Host ("top-level keys : " + (($o.PSObject.Properties | ForEach-Object Name) -join ', '))
        if ($o.usages) {
            Write-Host ("usages keys    : " + (($o.usages.PSObject.Properties | ForEach-Object Name) -join ', '))
            foreach ($k in $o.usages.PSObject.Properties) {
                $v = $k.Value
                if ($v -and $v.PSObject.Properties['used_ratio']) {
                    Write-Host ("  {0}: used_ratio={1}" -f $k.Name, $v.used_ratio)
                }
            }
        }
        if ($o.subscriptionBalance -and $o.subscriptionBalance.PSObject.Properties['amountUsedRatio']) {
            Write-Host ("plan remaining_percent : {0:N2}" -f ((1 - [double]$o.subscriptionBalance.amountUsedRatio) * 100))
        }
    } catch { Write-Host ("parse note : " + $_.Exception.Message) }
}

Invoke-Probe 'POST' 'https://www.kimi.com/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats' '{}' 'monthly membership stats'
Invoke-Probe 'GET'  'https://api.kimi.com/coding/v1/usages' '' 'Kimi Code usages (5h / week / month)'
