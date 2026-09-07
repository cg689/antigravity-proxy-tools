# Sync-AntigravityProxy.ps1
# Two jobs, in order:
#   1. SELF-HEAL: if Antigravity's auto-update wiped the proxy hijack kit
#      (version.dll / dbghelp.dll / config.json), re-deploy them from the
#      local backup folder next to this script.
#   2. CALIBRATE: auto-detect which local proxy app is alive AND can reach
#      Google, then align Antigravity's config.json (port + type) with it.
# Safe to run repeatedly. Pure ASCII content on purpose.
#
# v3.5 (2026-09-07): second code-review hardening round.
#   - Stage 1 now verifies files actually landed after Copy-Item. A failed
#     copy (dll locked by a running Antigravity, or no write permission)
#     used to be silently swallowed under SilentlyContinue and STILL
#     reported as REDEPLOYED - a false success signal. Now exits with an
#     explicit error telling the user to close Antigravity and retry.
#   - config.json field-level rewrite now replaces only the FIRST port/type
#     match (count=1), mirroring the read side. Regex.Replace defaults to
#     replacing ALL matches, which would corrupt a future config that gains
#     another port/type key (e.g. inside mirrors).
#   - Write-Log warns on screen (once) if sync.log is unwritable instead
#     of failing silently.
#   - Mutex is explicitly released/disposed on the normal exit path.
#   - Dynamic port scan probe timeout 2s -> 1s (pure-socks5 ports burn one
#     wasted http timeout each; shorter cap keeps the scan fast).
#   - Auto .cmd launcher: detects newest antigravity* dir (same fallback
#     logic as the script) and pauses on a non-zero sync exit code.
# v3.4 (2026-09-06): Google probe no longer depends on curl.exe. In some
#   hosted/restricted shells curl.exe silently produces NO output at all
#   (even --version), which made Stage 2 report every candidate as FAILED
#   and end in a false NO-PROXY. When curl returns an empty code the script
#   now falls back to pure-.NET probes (HTTP via HttpWebRequest, SOCKS5 via
#   a manual handshake with remote DNS) so detection works everywhere.
# v3.3 (2026-08-30): code-review hardening.
#   - Field-level config.json edit (regex replace of port/type only, no
#     full ConvertTo-Json rewrite that could mangle a future config shape)
#   - Async port probe with a 1.5s cap (TcpClient default blocks ~21s)
#   - Explicit error handling when config.json is missing/unreadable/corrupt
#   - Single-instance mutex (double-click can't race on config.json/log)
#   - Dynamic scan skips known DB/service ports + uses a shorter 2s timeout
# v3.2 (2026-08-27): dynamic port-scan fallback added. If none of the 9
#   default candidates match, enumerate all local listening ports and try
#   each as http then socks5 - so a proxy on a CUSTOM port is auto-detected
#   too. Fully portable across machines and non-default setups.
# v3.1 (2026-08-27): candidate list expanded from 3 to 9 common Windows
#   proxy apps (Clash/Mihomo 7890, v2rayN HTTP 10809, Shadowsocks 1080,
#   NekoBox 2080, Hiddify 12334, Qv2ray 1089 added) so it works out of the
#   box on other machines, not just this one. Install dir now auto-detected
#   via %LOCALAPPDATA% instead of a hard-coded user path.
# v3.0 (2026-08-26): SELF-HEAL stage added. Antigravity auto-updated on
#   2026-08-25 and wiped version.dll + config.json from the install dir
#   (known behaviour, manual section 4.1). Now one double-click restores
#   the kit AND calibrates the port - no manual file copying anymore.
#   Also deploys dbghelp.dll (part of the v2.2 kit, agy.exe CLI shim).
#   Backup path is derived from $PSScriptRoot (no Chinese literal in the
#   code, immune to encoding misreads, works wherever this folder lives).
# v2.2 (2026-08-24): Log path derived from $PSScriptRoot.
# v2.1 (2026-08-22): Moved to the E: drive management folder.
# v2   (2026-08-22): TcpClient instead of Test-NetConnection (faster),
#   retry rounds for proxy port warmup after switching proxy apps.

$ErrorActionPreference = 'SilentlyContinue'

# --- single-instance guard: prevent two concurrent runs (e.g. double-click
# --- twice) from racing on config.json / sync.log. Local namespace, so it
# --- works without admin privileges. ---
$mutex = New-Object System.Threading.Mutex($false, "AntigravityProxySync")
if (-not $mutex.WaitOne(0)) {
    Write-Host "Another instance of this script is already running. Exiting." -ForegroundColor Yellow
    $mutex.Dispose()
    exit 0
}

# --- paths (install dir auto-detected, no hard-coded user name; backup = next to this script) ---
$installDir = Join-Path $env:LOCALAPPDATA 'Programs\antigravity'
if (-not (Test-Path $installDir)) {
    # fallback: find the newest antigravity* folder under %LOCALAPPDATA%\Programs
    $found = Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Programs') -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like 'antigravity*' } |
        Sort-Object LastWriteTime -Descending |
        Select-Object -First 1
    if ($found) { $installDir = $found.FullName }
}
$configPath = Join-Path $installDir 'config.json'
$backupDir  = Join-Path $PSScriptRoot 'antigravity-proxy-setup\extracted'
$logFile    = Join-Path $PSScriptRoot 'sync.log'

# The hijack kit that Antigravity updates wipe.
$kitFiles = @('version.dll', 'dbghelp.dll', 'config.json')

# Priority order: first candidate that passes BOTH tests wins.
# Covers common Windows proxy apps and their DEFAULT local ports so it
# works out-of-the-box for other people, not just this machine.
$candidates = @(
    @{ name = "Clash Verge";  port = 7897;  type = "socks5" },  # Clash Verge / Rev mixed port
    @{ name = "Clash/Mihomo"; port = 7890;  type = "http"   },  # Clash / Clash for Windows / FlClash mixed port
    @{ name = "v2rayN";       port = 10808; type = "socks5" },  # v2rayN SOCKS5
    @{ name = "v2rayN HTTP";  port = 10809; type = "http"   },  # v2rayN HTTP
    @{ name = "Shadowsocks";  port = 1080;  type = "socks5" },  # shadowsocks-windows
    @{ name = "NekoBox";      port = 2080;  type = "socks5" },  # NekoBox / NekoRay mixed port
    @{ name = "Hiddify";      port = 12334; type = "socks5" },  # Hiddify-Next mixed port
    @{ name = "Qv2ray";       port = 1089;  type = "socks5" },  # Qv2ray SOCKS5
    @{ name = "Mesl";         port = 7688;  type = "http"   }   # Mesl Lite
)

# How many seconds to wait and retry if no port is found on first pass.
# This handles the race condition: user just switched proxy apps, the new
# one is still starting up and hasn't opened its port yet.
$retryRounds = 3
$retryWait   = 5  # seconds between rounds

function Write-Log([string]$msg) {
    $line = "[{0}] {1}" -f (Get-Date -Format "yyyy-MM-dd HH:mm:ss"), $msg
    try {
        Add-Content -Path $logFile -Value $line -Encoding UTF8 -ErrorAction Stop
        # trim log if it grows beyond ~256KB
        $f = Get-Item $logFile -ErrorAction Stop
        if ($f.Length -gt 262144) {
            $tail = Get-Content $logFile -Tail 200 -ErrorAction Stop
            Set-Content -Path $logFile -Value $tail -Encoding UTF8 -ErrorAction Stop
        }
    } catch {
        # Log file unwritable (e.g. read-only script dir). Warn once on
        # screen so the user knows sync.log will have no record, instead
        # of failing silently under the global SilentlyContinue.
        if (-not $script:logWarned) {
            Write-Host "WARN: cannot write sync.log ($logFile): $($_.Exception.Message)" -ForegroundColor DarkYellow
            Write-Host "      Continuing without a log file." -ForegroundColor DarkYellow
            $script:logWarned = $true
        }
    }
}

function Test-PortFast([int]$port) {
    # Use raw TcpClient instead of Test-NetConnection:
    # - 5x faster (no ping, no progress bar, no ICMP)
    # - Returns clean boolean, no noise
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        # Async connect with a 1.5s cap: a firewalled (DROP-ed) port would
        # otherwise block on TcpClient.Connect for its ~21s default timeout,
        # which would stall the whole full-port scan.
        $iar = $tcp.BeginConnect("127.0.0.1", $port, $null, $null)
        $ok = $iar.AsyncWaitHandle.WaitOne(1500, $false)
        if ($ok) {
            $tcp.EndConnect($iar)
            $ok = $tcp.Connected
        }
        $tcp.Close()
        return $ok
    } catch {
        return $false
    }
}

function Test-HttpDotNet([int]$port, [int]$timeoutMs = 4000) {
    # Pure-.NET http-proxy probe (used when curl.exe is unavailable).
    try {
        $req = [System.Net.HttpWebRequest]::Create("http://www.gstatic.com/generate_204")
        $req.Proxy = New-Object System.Net.WebProxy("http://127.0.0.1:$port")
        $req.Method = "GET"
        $req.Timeout = $timeoutMs
        $req.ReadWriteTimeout = $timeoutMs
        $resp = $req.GetResponse()
        $ok = ([int]$resp.StatusCode -eq 204)
        $resp.Close()
        return $ok
    } catch {
        return $false
    }
}

function Test-Socks5DotNet([int]$port, [int]$timeoutMs = 4000) {
    # Pure-.NET SOCKS5 probe (used when curl.exe is unavailable).
    # Implements the SOCKS5 handshake with domain ATYP (remote DNS, i.e.
    # the same semantics as curl's socks5h) then an HTTP GET, expecting 204.
    $tcp = $null
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        $iar = $tcp.BeginConnect("127.0.0.1", $port, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne($timeoutMs, $false)) { $tcp.Close(); return $false }
        $tcp.EndConnect($iar)
        $stream = $tcp.GetStream()
        $tcp.ReceiveTimeout = $timeoutMs
        $tcp.SendTimeout = $timeoutMs
        # --- greeting: SOCKS5, 1 method, no-auth ---
        $greet = New-Object byte[] 3
        $greet[0] = 5; $greet[1] = 1; $greet[2] = 0
        $stream.Write($greet, 0, 3)
        $hdr = New-Object byte[] 2
        $got = 0
        while ($got -lt 2) {
            $k = $stream.Read($hdr, $got, 2 - $got)
            if ($k -le 0) { break }
            $got += $k
        }
        if ($got -lt 2 -or $hdr[0] -ne 5 -or $hdr[1] -ne 0) { $tcp.Close(); return $false }
        # --- CONNECT www.gstatic.com:80 (ATYP=3 domain -> remote DNS) ---
        $hostB = [System.Text.Encoding]::ASCII.GetBytes("www.gstatic.com")
        $req = New-Object System.Collections.Generic.List[byte]
        $req.AddRange([byte[]](5, 1, 0, 3))          # ver, CMD=CONNECT, RSV, ATYP=domain
        $req.Add([byte]$hostB.Length)
        $req.AddRange($hostB)
        $req.AddRange([byte[]](0, 80))               # port 80 big-endian
        $payload = $req.ToArray()
        $stream.Write($payload, 0, $payload.Length)
        $rsp = New-Object byte[] 4
        $got = 0
        while ($got -lt 4) {
            $k = $stream.Read($rsp, $got, 4 - $got)
            if ($k -le 0) { break }
            $got += $k
        }
        if ($got -lt 2 -or $rsp[1] -ne 0) { $tcp.Close(); return $false }   # REP != 0 -> connect failed
        # consume the remainder of the CONNECT reply (bound addr/port)
        $toSkip = 0
        if ($got -ge 4) {
            if ($rsp[3] -eq 1) { $toSkip = 4 }
            elseif ($rsp[3] -eq 4) { $toSkip = 16 }
            elseif ($rsp[3] -eq 3) {
                $lenB = New-Object byte[] 1
                $null = $stream.Read($lenB, 0, 1)
                $toSkip = [int]$lenB[0]
            }
        }
        while ($toSkip -gt 0) {
            $skipBuf = New-Object byte[] $toSkip
            $r = 0
            while ($r -lt $toSkip) {
                $k = $stream.Read($skipBuf, $r, $toSkip - $r)
                if ($k -le 0) { break }
                $r += $k
            }
            $toSkip = 0
        }
        # --- HTTP GET through the tunnel ---
        $http = "GET http://www.gstatic.com/generate_204 HTTP/1.1`r`nHost: www.gstatic.com`r`nUser-Agent: Mozilla/5.0`r`nConnection: close`r`n`r`n"
        $hb = [System.Text.Encoding]::ASCII.GetBytes($http)
        $stream.Write($hb, 0, $hb.Length)
        $respHdr = ""
        $buf = New-Object byte[] 4096
        while ($true) {
            $k = $stream.Read($buf, 0, 4096)
            if ($k -le 0) { break }
            $respHdr += [System.Text.Encoding]::ASCII.GetString($buf, 0, $k)
            if ($respHdr -match "204") { break }
            if ($respHdr -match "HTTP/1\.[01] \d{3}") { break }
        }
        $tcp.Close()
        return ($respHdr -match "HTTP/1\.[01] 204")
    } catch {
        if ($null -ne $tcp) { try { $tcp.Close() } catch { } }
        return $false
    }
}

function Test-Candidate([int]$port, [string]$type, [int]$timeoutSec = 5) {
    # Layer 1: is anything listening on 127.0.0.1:port?
    if (-not (Test-PortFast $port)) {
        Write-Host "  [$port/$type] port not listening" -ForegroundColor DarkGray
        return $false
    }
    Write-Host "  [$port/$type] port is listening, testing Google..." -ForegroundColor Cyan
    # Layer 2: can this proxy actually reach Google? (204 = reachable, 000 = dead node)
    # IMPORTANT: socks5h (not socks5) = remote DNS resolution. Local DNS for google.com/gstatic.com
    # is poisoned in CN and would produce false negatives for socks5 candidates.
    $scheme = $type
    if ($type -eq "socks5") { $scheme = "socks5h" }
    $proxyUrl = ("{0}://127.0.0.1:{1}" -f $scheme, $port)
    $code = & curl.exe -x $proxyUrl -s -o NUL -w "%{http_code}" --connect-timeout $timeoutSec "http://www.gstatic.com/generate_204" 2>$null
    if ($code -eq "204") {
        Write-Host "  [$port/$type] Google OK (204)" -ForegroundColor Green
        return $true
    }
    # curl.exe returned an EMPTY string: in some hosted/restricted shells
    # (e.g. sandboxed agents) curl silently produces no output at all, even
    # for --version. That is NOT the same as "proxy dead" (which yields
    # 000/other codes), so fall back to a pure-.NET probe before judging.
    if ([string]::IsNullOrEmpty($code)) {
        Write-Host "  [$port/$type] curl gave no result, using .NET probe..." -ForegroundColor DarkYellow
        $ok = $false
        if ($type -eq "http") { $ok = Test-HttpDotNet -port $port -timeoutMs ($timeoutSec * 1000) }
        if ($type -eq "socks5") { $ok = Test-Socks5DotNet -port $port -timeoutMs ($timeoutSec * 1000) }
        if ($ok) {
            Write-Host "  [$port/$type] Google OK (204, .NET probe)" -ForegroundColor Green
            return $true
        }
        Write-Host "  [$port/$type] Google FAILED (.NET probe)" -ForegroundColor Red
        return $false
    }
    Write-Host "  [$port/$type] Google FAILED (code=$code)" -ForegroundColor Red
    return $false
}

# --- stage 0: sanity ---
Write-Host "=== Antigravity Proxy Sync v3.5 ===" -ForegroundColor Yellow
Write-Host ""

if (-not (Test-Path $installDir)) {
    Write-Log "ERROR: Antigravity install dir not found: $installDir"
    Write-Host "ERROR: Antigravity install dir not found: $installDir" -ForegroundColor Red
    Write-Host "Antigravity may have moved to a new install path. Update the installDir line in this script." -ForegroundColor Red
    exit 1
}

# --- stage 1: self-heal the hijack kit (fixes 'Antigravity updated, proxy broke') ---
Write-Host "--- Stage 1: checking hijack kit in install dir ---" -ForegroundColor Yellow
$missing = @($kitFiles | Where-Object { -not (Test-Path (Join-Path $installDir $_)) })
$redeployed = $false

if ($missing.Count -eq 0) {
    Write-Host "Kit OK: version.dll + dbghelp.dll + config.json all present." -ForegroundColor Green
} else {
    Write-Host "Missing after Antigravity update: $($missing -join ', ')" -ForegroundColor Red
    $noBackup = @($missing | Where-Object { -not (Test-Path (Join-Path $backupDir $_)) })
    if ($noBackup.Count -gt 0) {
        Write-Log "ERROR: files missing in BOTH install dir and backup: $($noBackup -join ', ')"
        Write-Host "ERROR: these files are missing in the backup too: $($noBackup -join ', ')" -ForegroundColor Red
        Write-Host "Backup folder: $backupDir" -ForegroundColor Red
        Write-Host "Re-download antigravity-proxy v2.2 (win-x64 zip) and unpack its files into that backup folder." -ForegroundColor Red
        exit 1
    }
    foreach ($f in $missing) {
        Copy-Item -LiteralPath (Join-Path $backupDir $f) -Destination (Join-Path $installDir $f) -Force
    }
    # Verify the files actually landed. With SilentlyContinue a failed copy
    # (dll locked by a running Antigravity, or no write permission) would be
    # swallowed and still reported as REDEPLOYED - a false success signal.
    $stillMissing = @($missing | Where-Object { -not (Test-Path (Join-Path $installDir $_)) })
    if ($stillMissing.Count -gt 0) {
        Write-Log "ERROR: redeploy FAILED for: $($stillMissing -join ', ') - file locked by running Antigravity or no write permission to install dir."
        Write-Host "ERROR: failed to restore: $($stillMissing -join ', ')" -ForegroundColor Red
        Write-Host "Close Antigravity completely, then run this again." -ForegroundColor Red
        exit 1
    }
    $redeployed = $true
    Write-Log "REDEPLOYED: $($missing -join ', ') restored from backup (Antigravity update had wiped them)."
    Write-Host "REDEPLOYED from backup: $($missing -join ', ')" -ForegroundColor Green
}
Write-Host ""

# --- stage 2: calibrate config.json to the live proxy app ---
Write-Host "--- Stage 2: detecting active proxy ---" -ForegroundColor Yellow

if (-not (Test-Path $configPath)) {
    # Safety net - should be unreachable after stage 1.
    Write-Log "ERROR: config.json still missing at $configPath after self-heal."
    Write-Host "ERROR: config.json still missing! Check the backup folder." -ForegroundColor Red
    exit 1
}

$winner = $null

for ($round = 1; $round -le $retryRounds; $round++) {
    if ($round -gt 1) {
        Write-Host "Retry ${round}/${retryRounds} (waiting ${retryWait}s for proxy to start)..." -ForegroundColor Yellow
        Start-Sleep -Seconds $retryWait
    }
    Write-Host "Round ${round} - Testing $($candidates.Count) candidates..." -ForegroundColor Yellow
    foreach ($c in $candidates) {
        if (Test-Candidate -port $c.port -type $c.type) { $winner = $c; break }
    }
    if ($null -ne $winner) { break }
    Write-Host ""
}

if ($null -eq $winner) {
    # Fallback: dynamic port scan - covers proxy apps on custom/non-default
    # ports that are NOT in the fixed candidate list. Enumerate every local
    # listening port and try each one as an http proxy, then socks5 proxy.
    Write-Host "No default candidate matched. Scanning all local listening ports..." -ForegroundColor Yellow
    $skipPorts = @($candidates | ForEach-Object { [int]$_.port })
    # Common DB / system-service ports that are never a proxy. Skipping them
    # avoids burning a 2x timeout on each one during the full-port scan.
    $knownNonProxy = @(135, 139, 445, 1433, 1521, 3306, 3389, 5432, 6379, 27017, 9200)
    $ports = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue |
        Select-Object -ExpandProperty LocalPort -Unique |
        Where-Object { $_ -ge 1024 -and ($skipPorts -notcontains [int]$_) -and ($knownNonProxy -notcontains [int]$_) } |
        Sort-Object
    foreach ($p in $ports) {
        $p = [int]$p
        # Shorter 1s timeout here (vs 5s for fixed candidates): the full-port
        # scan probes every listening port as http first, so a pure-socks5
        # port burns one wasted http timeout. 1s keeps the scan fast on
        # machines with many listening ports.
        foreach ($t in @("http", "socks5")) {
            if (Test-Candidate -port $p -type $t -timeoutSec 1) {
                $winner = @{ name = "Custom $p"; port = $p; type = $t }
                break
            }
        }
        if ($null -ne $winner) { break }
    }
}

Write-Host ""

# Read config as raw text and extract port/type via regex (field-level,
# keep original bytes). This avoids a ConvertFrom-Json -> ConvertTo-Json
# full rewrite, which could mangle the file if Antigravity changes its
# config shape in a future update (single-element arrays, depth > 10, etc).
try {
    $raw = Get-Content $configPath -Raw -Encoding UTF8
} catch {
    Write-Log "ERROR: cannot read config.json: $configPath ($($_.Exception.Message))"
    Write-Host "ERROR: cannot read config.json: $configPath" -ForegroundColor Red
    exit 1
}
$curPort = 0
$curType = ''
$m = [regex]::Match($raw, '"port"\s*:\s*(\d+)')
if ($m.Success) { $curPort = [int]$m.Groups[1].Value }
$m = [regex]::Match($raw, '"type"\s*:\s*"([^"]+)"')
if ($m.Success) { $curType = $m.Groups[1].Value }
if ($curPort -le 0 -or [string]::IsNullOrEmpty($curType)) {
    Write-Log "ERROR: config.json has no valid port/type - file may be corrupt. Not touching it."
    Write-Host "ERROR: config.json has no valid port/type - file may be corrupt. Not touched. Check the backup." -ForegroundColor Red
    exit 1
}

if ($null -eq $winner) {
    $candList = ($candidates | ForEach-Object { "$($_.name):$($_.port)" }) -join ', '
    Write-Log "NO-PROXY: none of the $($candidates.Count) candidates can reach Google. Config unchanged ($curType/$curPort). Check proxy apps and nodes."
    Write-Host "RESULT: NO-PROXY" -ForegroundColor Red
    Write-Host "None of the $($candidates.Count) proxy apps ($candList) can reach Google." -ForegroundColor Red
    Write-Host "Check: 1) Is a proxy app running? 2) Is its node alive (not dead/blocked)?" -ForegroundColor Red
    if ($redeployed) {
        Write-Host "Note: hijack kit WAS restored, so the DLL part is fixed - only the proxy app side needs attention." -ForegroundColor Yellow
    }
    exit 0
}

if ($curPort -eq $winner.port -and $curType -eq $winner.type) {
    Write-Log ("OK: {0} ({1}://127.0.0.1:{2}) matches config, no change." -f $winner.name, $winner.type, $winner.port)
    Write-Host "RESULT: OK" -ForegroundColor Green
    Write-Host "$($winner.name) ($($winner.type)://127.0.0.1:$($winner.port)) matches config, no change needed." -ForegroundColor Green
    if ($redeployed) {
        Write-Host "Hijack kit was just restored - restart Antigravity to load it." -ForegroundColor Yellow
    }
    exit 0
}

# Field-level rewrite: replace only the port and type values, preserving
# every other byte (comments, indentation, key order) exactly as-is.
# count=1: mirror the read side (Match takes the FIRST occurrence).
# Regex.Replace defaults to replacing ALL matches - if a future Antigravity
# config gains another "port"/"type" key (e.g. inside mirrors), a global
# replace would corrupt it.
$rePort = New-Object System.Text.RegularExpressions.Regex('("port"\s*:\s*)\d+')
$reType = New-Object System.Text.RegularExpressions.Regex('("type"\s*:\s*)"[^"]*"')
$newRaw = $rePort.Replace($raw, ('${1}' + $winner.port), 1)
$newRaw = $reType.Replace($newRaw, ('${1}"' + $winner.type + '"'), 1)
$utf8Bom = New-Object System.Text.UTF8Encoding($true)
[System.IO.File]::WriteAllText($configPath, $newRaw, $utf8Bom)
Write-Log ("SWITCHED: {0}/{1} -> {2} {3}://127.0.0.1:{4} . Restart Antigravity to apply." -f $curType, $curPort, $winner.name, $winner.type, $winner.port)
Write-Host "RESULT: SWITCHED" -ForegroundColor Green
Write-Host "$curType/$curPort -> $($winner.name) $($winner.type)://127.0.0.1:$($winner.port)" -ForegroundColor Green
if ($redeployed) {
    Write-Host "Hijack kit was also just restored from backup." -ForegroundColor Yellow
}
Write-Host "Restart Antigravity to apply." -ForegroundColor Yellow

# Release the single-instance mutex on the normal exit path. Early exit
# paths rely on process exit, where the OS reclaims the handle anyway.
try { $mutex.ReleaseMutex() | Out-Null } catch { }
$mutex.Dispose()
