<#
  kimi_usages_probe.ps1  --  Kimi Code 用量端点探针（只读，独立脚本）

  做什么：
    1) 复用 kimi_quota.ps1 的 leveldb 读取逻辑（函数定义直接内置，不 dot-source，
       因为 kimi_quota.ps1 底部会执行 Main），从
         %APPDATA%\kimi-desktop\Local Storage\leveldb
       取「未过期里 exp 最大」的那枚 access_token，全程只在内存里用。
    2) GET https://api.kimi.com/coding/v1/usages
         Authorization: Bearer <token>
         Accept: application/json
         TLS 1.2，超时 20s（-TimeoutSec 可调）
       打印 HTTP 状态，body 落盘 kimi_usages_sample.json（UTF-8，不含令牌）。
    3) 解析并打印两行摘要：
         5h : 剩 63.0% (63/100) 重置 2026-12-10T18:00:00Z
         周 : 剩 81.0% (81/100) 重置 2026-12-13T09:30:00Z
       周窗口 = usage.{limit,used,remaining,resetTime}（limit<=0 或缺失 => 无周窗）
       5h 窗口 = limits[] 里 window{duration:300, timeUnit:TIME_UNIT_MINUTE}
                （兼容 timeUnit:TIME_UNIT_HOUR 且 duration:5）的 detail
    4) -SelfTest：内置合成 body，离线跑 ConvertFrom-UsagesBody 并打印结果，
       不发任何网络请求，用来证明解析器本身是好的。

  用法（PowerShell 5.1 / 7 均可）：
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_usages_probe.ps1 -SelfTest
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_usages_probe.ps1
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_usages_probe.ps1 -Raw     # 额外打印完整 body
    powershell -NoProfile -ExecutionPolicy Bypass -File tools\kimi_usages_probe.ps1 -Json    # 只输出一行机器可读结果

  不做什么：
    * 不碰 refresh_token、不续期、不改 Kimi 任何文件、不写注册表
    * 令牌不进日志、不进样本、不进异常信息

  注意：本文件是 UTF-8 带 BOM（允许中文注释）。kimi_quota.ps1 / kimi_pet.ps1 仍必须纯 ASCII。
#>
param(
    [switch]$SelfTest,
    [switch]$Raw,
    [switch]$Json,
    [int]$TimeoutSec = 20
)

$ErrorActionPreference = 'Stop'
$script:Here = $PSScriptRoot
if (-not $script:Here) { $script:Here = (Get-Location).Path }
# 样本落在项目根目录（与本文件同级的上一级；不在 tools\ 里堆产物）
$script:Root = $script:Here
if ((Split-Path $script:Here -Leaf) -eq 'tools') { $script:Root = Split-Path $script:Here -Parent }
$script:SampleFile = Join-Path $script:Root 'kimi_usages_sample.json'

$script:UsagesUrl = 'https://api.kimi.com/coding/v1/usages'

# ============================================================ file access ====
# Chrome/Electron 以 share-read 打开 leveldb 文件；用同样的共享标志读，能读活库而不动它。
function Read-FileShared([string]$path) {
    $share = [System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete
    $fs = New-Object System.IO.FileStream($path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, $share)
    try {
        $ms = New-Object System.IO.MemoryStream
        $fs.CopyTo($ms)
        return $ms.ToArray()
    } finally {
        $fs.Dispose()
    }
}

function Read-Varint([byte[]]$b, [ref]$i) {
    $val = 0; $shift = 0
    while ($i.Value -lt $b.Length) {
        $by = $b[$i.Value]; $i.Value++
        $val = $val -bor ((($by -band 0x7F)) -shl $shift)
        if (($by -band 0x80) -eq 0) { return $val }
        $shift += 7
        if ($shift -gt 35) { break }
    }
    return -1
}

# Local Storage 的值前面有 1 字节编码标记：0 = UTF-16LE，1 = UTF-8/Latin-1
function ConvertFrom-LsValue([byte[]]$v) {
    if ($v.Length -eq 0) { return '' }
    if ($v.Length -ge 4 -and $v[1] -eq 0 -and $v[0] -ne 0) {
        return [System.Text.Encoding]::Unicode.GetString($v)
    }
    $tag = $v[0]
    if ($tag -eq 0) {
        $n = $v.Length - 1
        if ($n % 2 -ne 0) { $n = $n - 1 }
        if ($n -le 0) { return '' }
        return [System.Text.Encoding]::Unicode.GetString($v, 1, $n)
    }
    if ($tag -eq 1) { return [System.Text.Encoding]::UTF8.GetString($v, 1, $v.Length - 1) }
    return [System.Text.Encoding]::UTF8.GetString($v)
}

function ConvertFrom-WriteBatch([byte[]]$d) {
    $res = @{}
    if ($d.Length -lt 12) { return $res }
    $count = [BitConverter]::ToUInt32($d, 8)
    $i = 12
    for ($k = 0; $k -lt $count; $k++) {
        if ($i -ge $d.Length) { break }
        $tag = $d[$i]; $i++
        $ref = [ref]$i
        $klen = Read-Varint $d $ref
        $i = $ref.Value
        if ($klen -lt 0 -or ($i + $klen) -gt $d.Length) { break }
        $key = [System.Text.Encoding]::UTF8.GetString($d, $i, $klen)
        $i += $klen
        if ($tag -eq 0) { continue }                       # deletion
        $ref = [ref]$i
        $vlen = Read-Varint $d $ref
        $i = $ref.Value
        if ($vlen -lt 0 -or ($i + $vlen) -gt $d.Length) { break }
        $val = New-Object byte[] $vlen
        if ($vlen -gt 0) { [Array]::Copy($d, $i, $val, 0, $vlen) }
        $i += $vlen
        $name = ($key -split "[`0`1]")[-1]
        $res[$name] = (ConvertFrom-LsValue $val)
    }
    return $res
}

# leveldb write-ahead log: [crc u32][len u16][type u8][payload]，32 KB 一个 block
function Read-LevelDbLog([byte[]]$b) {
    $records = New-Object System.Collections.ArrayList
    $blockSize = 32768
    $pos = 0
    $pending = $null
    while (($pos + 7) -le $b.Length) {
        $blockLeft = $blockSize - ($pos % $blockSize)
        if ($blockLeft -lt 7) { $pos += $blockLeft; continue }
        $len = [BitConverter]::ToUInt16($b, $pos + 4)
        $type = $b[$pos + 6]
        $pos += 7
        if ($type -eq 0) { continue }
        if ($len -eq 0 -or ($pos + $len) -gt $b.Length) { break }
        $data = New-Object byte[] $len
        [Array]::Copy($b, $pos, $data, 0, $len)
        $pos += $len
        switch ($type) {
            1 { [void]$records.Add($data) }
            2 { $pending = New-Object System.IO.MemoryStream; $pending.Write($data, 0, $data.Length) }
            3 { if ($pending) { $pending.Write($data, 0, $data.Length) } }
            4 {
                if ($pending) {
                    $pending.Write($data, 0, $data.Length)
                    [void]$records.Add($pending.ToArray())
                    $pending = $null
                }
            }
        }
    }
    return , $records
}

# ============================================================ jwt helpers ====
function ConvertFrom-Base64Url([string]$s) {
    $t = $s.Replace('-', '+').Replace('_', '/')
    switch ($t.Length % 4) {
        2 { $t += '==' }
        3 { $t += '=' }
    }
    return [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($t))
}

function Get-JwtClaims([string]$token) {
    try {
        $parts = $token.Split('.')
        if ($parts.Length -ne 3) { return $null }
        return (ConvertFrom-Base64Url $parts[1]) | ConvertFrom-Json
    } catch { return $null }
}

# ========================================================= token discovery ====
function Get-KimiTokens {
    $lsDir = Join-Path $env:APPDATA 'kimi-desktop\Local Storage\leveldb'
    $result = @{ Dir = $lsDir; Found = (New-Object System.Collections.ArrayList); Error = $null }
    if (-not (Test-Path -LiteralPath $lsDir)) {
        $result.Error = '没有找到 Kimi 桌面版数据目录（Kimi 桌面版没装过？）'
        return $result
    }

    $files = @(Get-ChildItem -LiteralPath $lsDir -File -ErrorAction SilentlyContinue |
               Where-Object { $_.Extension -in '.log', '.ldb' } |
               Sort-Object LastWriteTime -Descending)

    # pass 1: 正规 leveldb WAL 解析（值精确）
    foreach ($f in $files) {
        if ($f.Length -eq 0) { continue }
        try { $bytes = Read-FileShared $f.FullName } catch { continue }
        if ($f.Extension -ne '.log') { continue }          # .ldb 需要解块；新 token 在 WAL 里
        try { $records = Read-LevelDbLog $bytes } catch { continue }
        foreach ($rec in $records) {
            $pairs = $null
            try { $pairs = ConvertFrom-WriteBatch $rec } catch { continue }
            if (-not $pairs) { continue }
            foreach ($k in $pairs.Keys) {
                if ($k -eq 'access_token' -or $k -eq 'refresh_token' -or $k -like '*access_token*') {
                    $v = [string]$pairs[$k]
                    if ($v.Length -ge 40 -and $v.StartsWith('eyJ')) {
                        [void]$result.Found.Add(@{ Name = $k; Value = $v; File = $f.Name; How = 'wal' })
                    }
                }
            }
        }
    }

    # pass 2: 全文件正则兜底（覆盖压缩后的 .ldb / 异常布局）
    if ($result.Found.Count -eq 0) {
        $latin = [System.Text.Encoding]::GetEncoding(28591)
        foreach ($f in $files) {
            if ($f.Length -eq 0) { continue }
            try { $bytes = Read-FileShared $f.FullName } catch { continue }
            $text = $latin.GetString($bytes)
            foreach ($m in [regex]::Matches($text, 'access_token')) {
                $start = $m.Index + $m.Length
                $len = [Math]::Min(900, $text.Length - $start)
                if ($len -le 0) { continue }
                $seg = $text.Substring($start, $len)
                foreach ($jm in [regex]::Matches($seg, '[A-Za-z0-9_\-\.]{100,}')) {
                    $cand = $jm.Value
                    if ($cand.StartsWith('eyJ') -and $cand.Split('.').Length -eq 3) {
                        [void]$result.Found.Add(@{ Name = 'access_token'; Value = $cand; File = $f.Name; How = 'regex' })
                    }
                }
            }
            if ($result.Found.Count -gt 0) { break }
        }
    }

    return $result
}

# 取未过期里 exp 最大的那枚；返回 @{Ok, Token, Exp, Ttl, File, How, Error}
function Get-BestToken([object]$scan, [int64]$nowUnix) {
    $r = @{ Ok = $false; Token = $null; Exp = $null; Ttl = $null; File = $null; How = $null; Error = $null; Count = 0 }
    if ($null -eq $scan) { $r.Error = '内部错误：未拿到扫描结果'; return $r }
    if ($scan.Error) { $r.Error = $scan.Error; return $r }
    $r.Count = $scan.Found.Count
    if ($scan.Found.Count -eq 0) {
        $r.Error = ('没有从本机读到可用的 access_token' + "`n" +
                    '  - 请确认 Kimi 桌面版已经登录并处于运行状态（它在后台持续续期，关闭后 token 几分钟就失效）' + "`n" +
                    ('  - 数据目录： {0}' -f $scan.Dir))
        return $r
    }
    $best = $null
    foreach ($c in $scan.Found) {
        $claims = Get-JwtClaims $c.Value
        $exp = $null
        if ($claims -and $claims.PSObject.Properties['exp']) { $exp = [int64]$claims.exp }
        if ($null -eq $exp) { continue }
        if ($exp -le ($nowUnix + 15)) { continue }          # 已过期 / 即将过期
        if ((-not $best) -or ($exp -gt $best.Exp)) {
            $best = @{ Value = $c.Value; Exp = $exp; File = $c.File; How = $c.How; Claims = $claims }
        }
    }
    if (-not $best) {
        $r.Error = ('读到了 token 但都已过期（共 {0} 枚）' -f $scan.Found.Count) + "`n" +
                   '  - 打开 Kimi 桌面版，等它刷新一次登录态再试（token 生命周期只有几分钟）'
        return $r
    }
    $r.Ok = $true
    $r.Token = $best.Value
    $r.Exp = $best.Exp
    $r.Ttl = $best.Exp - $nowUnix
    $r.File = $best.File
    $r.How = $best.How
    return $r
}

# ============================================================ http (GET) ======
function Invoke-UsagesGet([string]$url, [string]$token, [int]$timeoutSec) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $req = [System.Net.HttpWebRequest]::Create($url)
    $req.Method = 'GET'
    $req.Accept = 'application/json'
    $req.UserAgent = 'kimi-usages-probe/0.1'
    $req.Timeout = $timeoutSec * 1000
    $req.ReadWriteTimeout = $timeoutSec * 1000
    $req.KeepAlive = $false
    $req.Proxy = [System.Net.WebRequest]::DefaultWebProxy
    $req.Headers.Add('Authorization', 'Bearer ' + $token)   # 只在内存里用，不外泄

    try {
        $resp = $req.GetResponse()
    } catch [System.Net.WebException] {
        $r = $_.Exception.Response
        if ($r) {
            $sr = New-Object System.IO.StreamReader($r.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $body = $sr.ReadToEnd(); $sr.Close()
            return @{ Status = [int]$r.StatusCode; Body = $body; Transport = $null }
        }
        return @{ Status = 0; Body = ''; Transport = $_.Exception.Message }
    }
    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
    $body = $sr.ReadToEnd(); $sr.Close()
    $code = [int]$resp.StatusCode
    $resp.Close()
    return @{ Status = $code; Body = $body; Transport = $null }
}

# ========================================================= parsing helpers ===
function Get-Node([object]$node, [string]$name) {
    if ($null -eq $node) { return $null }
    $p = $node.PSObject.Properties[$name]
    if (-not $p) { return $null }
    return $p.Value
}

# 数字一律可能以字符串形式出现（"100" / "0"），也可能真是数字；null 表示缺失
function ConvertFrom-Num([object]$v) {
    if ($null -eq $v) { return $null }
    if ($v -is [string]) {
        $s = $v.Trim()
        if ($s.Length -eq 0) { return $null }
        $d = 0.0
        $ok = [double]::TryParse($s, [System.Globalization.NumberStyles]::Float,
                                 [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)
        if ($ok) { return $d }
        return $null
    }
    try { return [double]$v } catch { return $null }
}

# resetTime: 秒/毫秒/微秒时间戳，或 ISO 字符串 -> 统一成 ISO（UTC）
function ConvertTo-IsoTime([object]$v) {
    if ($null -eq $v) { return $null }
    $num = ConvertFrom-Num $v
    if ($null -ne $num) {
        $sec = [double]$num
        if ($sec -gt 1e17) { return [string]$v }           # 纳秒级：原样返回，别瞎除
        if ($sec -gt 1e14) { $sec = $sec / 1000000.0 }      # 微秒
        elseif ($sec -gt 1e11) { $sec = $sec / 1000.0 }     # 毫秒
        try {
            $dto = [DateTimeOffset]::FromUnixTimeSeconds([int64][Math]::Floor($sec))
            return $dto.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'")
        } catch { return [string]$v }
    }
    $s = [string]$v
    if ($s.Trim().Length -eq 0) { return $null }
    $parsed = [DateTimeOffset]::MinValue
    $ok = [DateTimeOffset]::TryParse($s.Trim(), [System.Globalization.CultureInfo]::InvariantCulture,
                                     [System.Globalization.DateTimeStyles]::AssumeUniversal, [ref]$parsed)
    if ($ok) { return $parsed.UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss'Z'") }
    return $s.Trim()                                        # 解析不了就原样带出，方便排查
}

function Format-NumText([object]$v) {
    if ($null -eq $v) { return '--' }
    $d = ConvertFrom-Num $v
    if ($null -eq $d) { return '--' }
    if ([Math]::Abs($d - [Math]::Round($d)) -lt 0.000001) {
        return ([int64][Math]::Round($d)).ToString([System.Globalization.CultureInfo]::InvariantCulture)
    }
    return $d.ToString('0.##', [System.Globalization.CultureInfo]::InvariantCulture)
}

# detail{limit,used,remaining,resetTime}（或直接就是元素本身）
function ConvertFrom-QuotaDetail([object]$detail) {
    $r = @{ Has = $false; Limit = $null; Used = $null; Remaining = $null; Percent = $null; Reset = $null }
    if ($null -eq $detail) { return $r }
    $limit = ConvertFrom-Num (Get-Node $detail 'limit')
    $used = ConvertFrom-Num (Get-Node $detail 'used')
    $rem = ConvertFrom-Num (Get-Node $detail 'remaining')
    $r.Reset = ConvertTo-IsoTime (Get-Node $detail 'resetTime')
    if ($null -eq $limit -and $null -eq $used -and $null -eq $rem) { return $r }
    # remaining 缺失时用 limit-used 推；limit 缺失时用 used+remaining 推
    if ($null -eq $rem -and $null -ne $limit -and $null -ne $used) {
        $rem = $limit - $used
        if ($rem -lt 0) { $rem = 0 }
    }
    if ($null -eq $limit -and $null -ne $used -and $null -ne $rem) { $limit = $used + $rem }
    $r.Has = $true
    $r.Limit = $limit
    $r.Used = $used
    $r.Remaining = $rem
    if ($null -ne $limit -and $limit -gt 0 -and $null -ne $rem) {
        $r.Percent = [Math]::Round(($rem / $limit) * 100.0, 1)
    }
    return $r
}

# 5h 窗口判定：300 分钟；兼容 TIME_UNIT_HOUR + 5；timeUnit 缺失时只认 300
function Test-H5Window([object]$win) {
    if ($null -eq $win) { return $false }
    $dur = ConvertFrom-Num (Get-Node $win 'duration')
    if ($null -eq $dur) { return $false }
    $unit = [string](Get-Node $win 'timeUnit')
    if ($unit -eq 'TIME_UNIT_MINUTE') { return ($dur -eq 300) }
    if ($unit -eq 'TIME_UNIT_HOUR') { return ($dur -eq 5) }
    if ($unit -eq '') { return ($dur -eq 300) }              # 单位缺失：只认 300
    return $false
}

function Format-WindowLine([string]$label, [object]$detail, [bool]$matched) {
    $lbl = $label                                          # 不做补白：'5h : ' / '周 : ' 直接对齐
    $reset = '--'
    if ($detail -and $detail.Reset) { $reset = [string]$detail.Reset }

    if (-not $matched) {
        if ($label -eq '周') { return ('{0} : 无周窗 重置 {1}' -f $lbl, $reset) }
        return ('{0} : -- 重置 --' -f $lbl)
    }
    if ($null -eq $detail -or -not $detail.Has -or $null -eq $detail.Limit -or $detail.Limit -le 0) {
        if ($label -eq '周') { return ('{0} : 无周窗 重置 {1}' -f $lbl, $reset) }
        return ('{0} : 无窗口 重置 {1}' -f $lbl, $reset)
    }
    if ($null -eq $detail.Percent) {
        return ('{0} : 剩 -- ({1}/{2}) 重置 {3}' -f $lbl, (Format-NumText $detail.Remaining), (Format-NumText $detail.Limit), $reset)
    }
    $pct = $detail.Percent.ToString('0.0', [System.Globalization.CultureInfo]::InvariantCulture)
    return ('{0} : 剩 {1}% ({2}/{3}) 重置 {4}' -f $lbl, $pct,
            (Format-NumText $detail.Remaining), (Format-NumText $detail.Limit), $reset)
}

# ======================================================= body -> hashtable ===
# 返回 hashtable：ok / weekly_remaining_percent / weekly_reset /
#                  h5_remaining_percent / h5_reset / raw（+ 便于移植的辅助字段）
function ConvertFrom-UsagesBody([string]$body) {
    $out = @{
        ok                     = $false
        weekly_remaining_percent = $null
        weekly_reset           = $null
        h5_remaining_percent   = $null
        h5_reset               = $null
        raw                    = $body
        error                  = $null
        # ---- 辅助字段（C# 侧同样需要，便于格式化 (63/100) 与判空）----
        weekly_has_window      = $false
        weekly_limit           = $null
        weekly_used            = $null
        weekly_remaining       = $null
        h5_has_window          = $false
        h5_limit               = $null
        h5_used                = $null
        h5_remaining           = $null
        h5_index               = -1
        limits_count           = 0
        weekly_line            = $null
        h5_line                = $null
    }
    if ([string]::IsNullOrEmpty($body)) {
        $out.error = 'body 为空'
        $out.weekly_line = Format-WindowLine '周' $null $false
        $out.h5_line = Format-WindowLine '5h' $null $false
        return $out
    }

    $j = $null
    try { $j = $body | ConvertFrom-Json } catch {
        $out.error = 'body 不是合法 JSON: ' + $_.Exception.Message
        $out.weekly_line = Format-WindowLine '周' $null $false
        $out.h5_line = Format-WindowLine '5h' $null $false
        return $out
    }

    $usage = Get-Node $j 'usage'
    $limits = Get-Node $j 'limits'
    if ($null -eq $usage -and $null -eq $limits) {
        $data = Get-Node $j 'data'                            # 兼容包一层 data 的实现
        if ($null -ne $data) {
            $usage = Get-Node $data 'usage'
            $limits = Get-Node $data 'limits'
        }
    }

    # ---- 周窗口（7 天）----
    $wk = ConvertFrom-QuotaDetail $usage
    $out.weekly_reset = $wk.Reset
    if ($wk.Has -and $null -ne $wk.Limit -and $wk.Limit -gt 0) {
        $out.weekly_has_window = $true
        $out.weekly_limit = $wk.Limit
        $out.weekly_used = $wk.Used
        $out.weekly_remaining = $wk.Remaining
        $out.weekly_remaining_percent = $wk.Percent
    }
    $out.weekly_line = Format-WindowLine '周' $wk $true

    # ---- 5h 窗口（limits[] 里找 window.duration=300 分钟）----
    $list = @()
    if ($null -ne $limits) {
        if ($limits -is [System.Array]) { $list = $limits } else { $list = @($limits) }
    }
    $out.limits_count = $list.Count
    $matched = $false
    $h5detail = $null
    for ($i = 0; $i -lt $list.Count; $i++) {
        $e = $list[$i]
        if ($null -eq $e) { continue }
        $win = Get-Node $e 'window'
        if (-not (Test-H5Window $win)) { continue }
        $detail = Get-Node $e 'detail'
        if ($null -eq $detail) { $detail = $e }              # detail 被拍平的情况
        $matched = $true
        $out.h5_index = $i
        $h5detail = ConvertFrom-QuotaDetail $detail
        $out.h5_reset = $h5detail.Reset
        if ($h5detail.Has -and $null -ne $h5detail.Limit -and $h5detail.Limit -gt 0) {
            $out.h5_has_window = $true
            $out.h5_limit = $h5detail.Limit
            $out.h5_used = $h5detail.Used
            $out.h5_remaining = $h5detail.Remaining
            $out.h5_remaining_percent = $h5detail.Percent
        }
        break                                                 # 只取第一条 5h 窗口
    }
    $out.h5_line = Format-WindowLine '5h' $h5detail $matched

    $out.ok = $true
    if (-not $out.weekly_has_window -and -not $out.h5_has_window) {
        $out.error = 'body 里既没有可用的 usage 也没有 5h limits（套餐口径可能变了，看样本 JSON）'
    }
    return $out
}

# ================================================================= sample ====
# 落盘前再过一道：万一服务端把令牌回显在 body 里，就地抹掉
function Get-SanitizedBody([string]$body) {
    if ([string]::IsNullOrEmpty($body)) { return @{ Text = $body; Redacted = $false } }
    $pat = 'eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}'
    if (-not [regex]::IsMatch($body, $pat)) { return @{ Text = $body; Redacted = $false } }
    return @{ Text = [regex]::Replace($body, $pat, '<redacted-jwt>'); Redacted = $true }
}

function Save-Sample([string]$body) {
    $s = Get-SanitizedBody $body
    try {
        Set-Content -LiteralPath $script:SampleFile -Value $s.Text -Encoding UTF8
        return @{ Saved = $true; Redacted = $s.Redacted; Path = $script:SampleFile; Error = $null }
    } catch {
        return @{ Saved = $false; Redacted = $false; Path = $script:SampleFile; Error = $_.Exception.Message }
    }
}

# =============================================================== self test ===
# 合成 body A：标准口径（usage + 5h limits + 一条 1440 分钟干扰项）
$script:SelfTestBodyA = @'
{
  "usage": { "limit": "100", "used": "19", "remaining": "81", "resetTime": "1797154200" },
  "limits": [
    { "window": { "duration": 1440, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "500", "used": "100", "remaining": "400", "resetTime": 1797154200 } },
    { "window": { "duration": 300, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "100", "used": "37", "remaining": "63", "resetTime": "1796925600" } }
  ]
}
'@

# 合成 body B：新套餐口径（usage 缺失 / limits 里没有 5h）
$script:SelfTestBodyB = @'
{
  "usage": null,
  "limit_month_total": "1000",
  "limits": [
    { "window": { "duration": 1440, "timeUnit": "TIME_UNIT_MINUTE" },
      "detail": { "limit": "0", "used": "0", "remaining": "0", "resetTime": null } }
  ]
}
'@

# 合成 body C：timeUnit 用 HOUR、数字是数字、resetTime 是带时区的 ISO
$script:SelfTestBodyC = @'
{
  "usage": { "limit": 100, "used": 44, "remaining": 56, "resetTime": "2026-12-10T20:00:00Z" },
  "limits": [
    { "window": { "duration": 5, "timeUnit": "TIME_UNIT_HOUR" },
      "detail": { "limit": "200", "used": "80", "remaining": "120", "resetTime": "2026-12-10T22:00:00+08:00" } }
  ]
}
'@

function Test-One([string]$name, [string]$body, [string]$expectH5Line, [string]$expectWeeklyLine) {
    $r = ConvertFrom-UsagesBody $body
    $fail = 0
    Write-Host ''
    Write-Host ('--- {0} ---' -f $name) -ForegroundColor Cyan
    Write-Host $r.h5_line
    Write-Host $r.weekly_line
    Write-Host ('  hashtable : ok={0}  h5_pct={1}  weekly_pct={2}  h5_reset={3}  weekly_reset={4}' -f
        $r.ok, (Format-NumText $r.h5_remaining_percent), (Format-NumText $r.weekly_remaining_percent),
        $r.h5_reset, $r.weekly_reset)
    if ($r.h5_line -ne $expectH5Line) {
        Write-Host ('  [FAIL] 5h 行不符：期望「{0}」实得「{1}」' -f $expectH5Line, $r.h5_line) -ForegroundColor Red
        $fail++
    }
    if ($r.weekly_line -ne $expectWeeklyLine) {
        Write-Host ('  [FAIL] 周 行不符：期望「{0}」实得「{1}」' -f $expectWeeklyLine, $r.weekly_line) -ForegroundColor Red
        $fail++
    }
    if ($fail -eq 0) { Write-Host '  [PASS] 两行摘要与期望一致' -ForegroundColor Green }
    return $fail
}

function Invoke-SelfTest {
    Write-Host 'Kimi Code 用量探针 —— 离线自检（-SelfTest，不发任何网络请求）' -ForegroundColor Cyan
    Write-Host '  解析函数 : ConvertFrom-UsagesBody([string]$body) -> hashtable'
    Write-Host ('  样本文件 : {0}（自检不写盘）' -f $script:SampleFile)
    Write-Host ('  端点     : GET {0}（自检跳过）' -f $script:UsagesUrl)

    $fail = 0
    $fail += Test-One 'A 标准口径：usage + 300 分钟窗口 + 1440 分钟干扰项' $script:SelfTestBodyA `
        '5h : 剩 63.0% (63/100) 重置 2026-12-10T18:00:00Z' `
        '周 : 剩 81.0% (81/100) 重置 2026-12-13T09:30:00Z'
    $fail += Test-One 'B 新套餐口径：usage 缺失、limits 无 5h 窗口' $script:SelfTestBodyB `
        '5h : -- 重置 --' `
        '周 : 无周窗 重置 --'
    $fail += Test-One 'C 兼容口径：TIME_UNIT_HOUR/5 + 真数字 + 带时区 ISO' $script:SelfTestBodyC `
        '5h : 剩 60.0% (120/200) 重置 2026-12-10T14:00:00Z' `
        '周 : 剩 56.0% (56/100) 重置 2026-12-10T20:00:00Z'

    # 非法 body 要优雅失败，而不是抛异常
    $bad = ConvertFrom-UsagesBody '<html>502 Bad Gateway</html>'
    Write-Host ''
    Write-Host '--- D 非 JSON body ---' -ForegroundColor Cyan
    Write-Host ('  ok={0}  error={1}' -f $bad.ok, $bad.error)
    if ($bad.ok -or -not $bad.error) { Write-Host '  [FAIL] 非 JSON body 未被识别' -ForegroundColor Red; $fail++ }
    else { Write-Host '  [PASS] 非 JSON body 返回 ok=false + 错误说明' -ForegroundColor Green }

    Write-Host ''
    if ($fail -eq 0) {
        Write-Host 'selftest ok' -ForegroundColor Green
        return 0
    }
    Write-Host ('selftest failed ({0} 处不符)' -f $fail) -ForegroundColor Red
    return 1
}

# ==================================================================== main ===
function Main {
    if ($SelfTest) { return (Invoke-SelfTest) }

    $now = [int64][DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $scan = Get-KimiTokens
    $best = Get-BestToken $scan $now
    if (-not $best.Ok) { throw $best.Error }

    $resp = Invoke-UsagesGet $script:UsagesUrl $best.Token $TimeoutSec

    $saved = $null
    if ($resp.Body) { $saved = Save-Sample $resp.Body }
    $parsed = $null

    if (-not $Json) {
        Write-Host ''
        Write-Host 'Kimi Code 用量探针（只读）' -ForegroundColor Cyan
        Write-Host ('  端点      : GET {0}' -f $script:UsagesUrl)
        Write-Host ('  令牌来源  : {0}  [{1}]  剩余 {2} 分 {3} 秒（到期 {4}）' -f `
            $best.File, $best.How, [int]($best.Ttl / 60), ($best.Ttl % 60), (ConvertTo-IsoTime ([int64]$best.Exp)))
        if ($best.Count -gt 1) {
            Write-Host ('  候选令牌  : 共 {0} 枚，取未过期里 exp 最大的一枚' -f $best.Count)
        }
        Write-Host ('  HTTP 状态 : {0}  ({1} 字节)' -f $resp.Status, $(if ($resp.Body) { $resp.Body.Length } else { 0 }))
        if ($saved) {
            if ($saved.Saved) {
                Write-Host ('  样本文件  : {0}{1}' -f $saved.Path, $(if ($saved.Redacted) { '（body 里疑似回显的令牌已抹掉）' } else { '（不含令牌，可直接看）' }))
            } else {
                Write-Host ('  样本文件  : 写盘失败 - {0}' -f $saved.Error) -ForegroundColor Yellow
            }
        }
    }

    if ($resp.Status -eq 0) {
        if (-not $Json) {
            Write-Host ''
            Write-Host '  网络失败  : 没连上端点' -ForegroundColor Yellow
            Write-Host ('  原因      : {0}' -f $resp.Transport)
            Write-Host '  -> 先跑 -SelfTest 验解析器；联网/代理/证书问题与解析无关'
        }
        return @{ ok = $false; error = ('网络失败: ' + $resp.Transport); status = 0
                  weekly_remaining_percent = $null; weekly_reset = $null
                  h5_remaining_percent = $null; h5_reset = $null; raw = '' }
    }

    if ($resp.Status -eq 200) {
        $parsed = ConvertFrom-UsagesBody $resp.Body
        if (-not $Json) {
            Write-Host ''
            Write-Host $parsed.h5_line
            Write-Host $parsed.weekly_line
            Write-Host ('  其他窗口  : limits[] 共 {0} 条，5h 命中 index={1}' -f `
                $parsed.limits_count, $(if ($parsed.h5_index -ge 0) { $parsed.h5_index } else { '无' }))
            if ($parsed.error) { Write-Host ('  提示      : {0}' -f $parsed.error) -ForegroundColor Yellow }
        }
        if ($Raw -and -not $Json) {
            Write-Host ''
            Write-Host '--- 完整 body ---'
            Write-Host (Get-SanitizedBody $resp.Body).Text
        }
        return $parsed
    }

    # 非 200
    $parsed = ConvertFrom-UsagesBody $resp.Body
    if (-not $Json) {
        Write-Host ''
        Write-Host ('  接口失败  : HTTP {0}' -f $resp.Status) -ForegroundColor Yellow
        $snip = $resp.Body
        if ($snip -and $snip.Length -gt 400) { $snip = $snip.Substring(0, 400) + ' …' }
        if ($snip) { Write-Host ('  返回内容  : {0}' -f ((Get-SanitizedBody $snip).Text)) }
        if ($resp.Status -eq 401 -or $resp.Status -eq 403) {
            Write-Host '  -> 桌面令牌对该端点无效，需要 Kimi Code API Key 或 OAuth 登录态' -ForegroundColor Yellow
        } elseif ($resp.Status -eq 404) {
            Write-Host '  -> 端点不存在或账号无此能力；确认账号是 Kimi Code 套餐' -ForegroundColor Yellow
        } else {
            Write-Host '  -> 服务端异常/限流，稍后重试；body 已存样本文件' -ForegroundColor Yellow
        }
    }
    $out = $parsed
    $out.ok = $false
    $out.error = ('HTTP ' + $resp.Status)
    $out.status = $resp.Status
    return $out
}

$result = $null
$code = 0
try {
    $result = Main
    if ($SelfTest) {
        $code = [int]$result
    } elseif ($Json) {
        $view = @{
            ok = $result.ok
            status = $result.status
            weekly_remaining_percent = $result.weekly_remaining_percent
            weekly_reset = $result.weekly_reset
            h5_remaining_percent = $result.h5_remaining_percent
            h5_reset = $result.h5_reset
            error = $result.error
        }
        Write-Host ($view | ConvertTo-Json -Compress)
        if (-not $result.ok -and -not $result.weekly_has_window) { $code = 1 }
    } else {
        Write-Host ''
        if (-not $result.ok) { $code = 1 }
    }
} catch {
    $msg = $_.Exception.Message
    if ($Json -and -not $SelfTest) {
        Write-Host (@{ ok = $false; error = $msg } | ConvertTo-Json -Compress)
    } else {
        Write-Host ''
        Write-Host '读取失败：' -ForegroundColor Red
        Write-Host $msg
        Write-Host ''
    }
    $code = 1
}
exit $code
