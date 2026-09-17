# Sync-AntigravityProxy.ps1
# Jobs, in order:
#   0. TUN guard: if a system TUN already captures Antigravity, quarantine the
#      proxy hijack kit and skip calibration so the two proxy paths do not mix.
#   1. SELF-HEAL: if Antigravity's auto-update wiped the proxy hijack kit
#      (version.dll / dbghelp.dll / config.json), re-deploy them from the
#      local backup folder next to this script.
#   2. CALIBRATE: auto-detect which local proxy app is alive AND can reach
#      Google, then align Antigravity's config.json (port + type) with it.
# Safe to run repeatedly. Pure ASCII content on purpose.
#
# v3.7 (2026-09-17): TUN coexistence fix.
#   - Detect an active TUN configuration/adapter before self-healing. A TUN
#     client already captures Antigravity and its children; loading the DLL
#     hijack as well creates two transparent proxy paths and can make the UI
#     report "Failed to fetch" when a conversation starts.
#   - Quarantine version.dll / dbghelp.dll / config.json while TUN is active,
#     skip calibration, and let the normal launcher start a clean process.
#     When TUN is disabled, the next run restores the quarantined files before
#     the existing self-heal/calibration flow.
#
# v3.6 (2026-09-15): robustness pass. Two false-success bugs found by
#   adversarial testing are fixed, plus the write path is hardened.
#   - BUG 1 (wrong key): the port/type regexes were unanchored, so they hit
#     the FIRST "port"/"type" anywhere in the file. A config carrying another
#     "port" key ahead of the proxy block (e.g. a routing rule) made the
#     script read AND rewrite that unrelated key, leave the real proxy.port
#     untouched, and still log SWITCHED - a green "fixed" on a still-broken
#     config. Both sides are now scoped to the "proxy" object, located by a
#     brace-depth scan (Get-JsonObjectSpan) that handles nested objects.
#   - BUG 2 (undetected corruption): stage 1 only did Test-Path (existence),
#     and the port/type regex only checked those two keys were present. A
#     config truncated mid-file still has both keys, so it passed, got
#     rewritten, and was reported as SWITCHED while remaining invalid JSON -
#     Antigravity then fails to load it and the proxy dies silently. The
#     config is now JSON-parsed before use; if parsing fails (or proxy
#     port/type are absent) it is restored from the pristine backup and
#     re-checked, instead of being reported as fine.
#   - The write is now atomic (temp file + File.Replace) and followed by a
#     post-write assertion: the file is re-read, re-parsed, and proxy.port/
#     proxy.type must match the detected winner. If not, the original bytes
#     are put back and the script exits non-zero - it never prints SWITCHED
#     on a write it could not verify.
#   - Encoding now matches the upstream file: written without a BOM (earlier
#     versions added one), and a BOM left behind by those versions is
#     stripped on the next run.
#   - Config-corrupt path now self-recovers from the backup like the missing
#     file case does, instead of only telling the user to go look at it.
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

# TUN-aware launch support. Keep this in a small separate file so detection
# and the reversible quarantine operation can be regression-tested without
# starting Antigravity or touching a real installation.
$tunnelHelper = Join-Path $PSScriptRoot 'AntigravityProxy.Tunnel.ps1'
if (-not (Test-Path -LiteralPath $tunnelHelper -PathType Leaf)) {
    Write-Host "ERROR: missing TUN helper: $tunnelHelper" -ForegroundColor Red
    exit 1
}
. $tunnelHelper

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

function ConvertFrom-JsonSafe([string]$text) {
    # Parse JSON, returning $null instead of throwing. Used as the single
    # validity gate for config.json: a file that cannot be parsed is treated
    # as corrupt no matter how many expected keys it appears to contain.
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    try { return ($text | ConvertFrom-Json) } catch { return $null }
}

function Get-JsonObjectSpan([string]$text, [string]$key) {
    # Locate the object value of a top-level "key": { ... } and return its
    # span. Brace-depth aware and string aware, so nested objects and braces
    # inside string values do not fool it. Returns $null when not found.
    # This is what keeps the port/type rewrite scoped to the proxy block
    # instead of hitting the first matching key anywhere in the file.
    $m = [regex]::Match($text, '"' + [regex]::Escape($key) + '"\s*:\s*\{')
    if (-not $m.Success) { return $null }
    $open = $m.Index + $m.Length - 1
    $depth = 0
    $inStr = $false
    for ($i = $open; $i -lt $text.Length; $i++) {
        $ch = $text[$i].ToString()
        if ($inStr) {
            if ($ch -eq '\') { $i++ }                # skip escaped char
            elseif ($ch -eq '"') { $inStr = $false }
            continue
        }
        if ($ch -eq '"') { $inStr = $true; continue }
        if ($ch -eq '{') { $depth++ }
        elseif ($ch -eq '}') {
            $depth--
            if ($depth -eq 0) { return @{ Start = $open; End = $i } }
        }
    }
    return $null
}

function Update-ConfigFile([string]$path, [string]$text) {
    # Atomic write: stage to a temp file, then swap it in. A crash or power
    # loss mid-write can no longer leave a half-written config.json behind -
    # which is exactly the corrupt state that used to go undetected.
    $tmp = "$path.tmp"
    [System.IO.File]::WriteAllText($tmp, $text, (New-Object System.Text.UTF8Encoding($false)))
    try {
        [System.IO.File]::Replace($tmp, $path, $null)
    } catch {
        Move-Item -LiteralPath $tmp -Destination $path -Force
    }
}

# --- stage 0: sanity ---
Write-Host "=== Antigravity Proxy Sync v3.7 ===" -ForegroundColor Yellow
Write-Host ""

if (-not (Test-Path $installDir)) {
    Write-Log "ERROR: Antigravity install dir not found: $installDir"
    Write-Host "ERROR: Antigravity install dir not found: $installDir" -ForegroundColor Red
    Write-Host "Antigravity may have moved to a new install path. Update the installDir line in this script." -ForegroundColor Red
    exit 1
}

# --- stage 0.5: avoid double interception when a system TUN is active ---
# A TUN route already covers Antigravity and its child processes. Keeping the
# version.dll proxy shim in the application directory makes the same traffic
# pass through both the shim and the TUN client, which is the failure mode this
# guard prevents.
$tunnelStatus = Get-TunnelModeStatus
if ($tunnelStatus.Enabled) {
    Write-Host "--- TUN mode detected: disabling the DLL hijack for this launch ---" -ForegroundColor Yellow
    Write-Host ("Evidence: {0}" -f ($tunnelStatus.Evidence -join ', ')) -ForegroundColor DarkGray
    $kitOnDisk = @($kitFiles | Where-Object { Test-Path (Join-Path $installDir $_) })
    $quarantinedOnDisk = @($kitFiles | Where-Object { Test-Path (Join-Path $installDir ("$_.tun-disabled")) })
    $runningAg = @(Get-Process -Name 'Antigravity', 'agy', 'language_server_windows_x64' -ErrorAction SilentlyContinue)
    if ($runningAg.Count -gt 0 -and ($kitOnDisk.Count -gt 0 -or $quarantinedOnDisk.Count -gt 0)) {
        $runningNames = @($runningAg | Select-Object -ExpandProperty ProcessName -Unique) -join ', '
        Write-Log "ERROR: TUN is active but Antigravity processes are still running ($runningNames); close them before disabling the DLL hijack."
        Write-Host "ERROR: Antigravity is still running ($runningNames)." -ForegroundColor Red
        Write-Host "Close Antigravity completely (including its tray process), then run this launcher again." -ForegroundColor Red
        exit 1
    }
    $disabled = Disable-HijackKitForTunnel -InstallDir $installDir
    if ($disabled.Failed.Count -gt 0) {
        Write-Log "ERROR: could not quarantine hijack files while TUN is active: $($disabled.Failed -join ', ')"
        Write-Host "ERROR: could not disable the DLL hijack: $($disabled.Failed -join ', ')" -ForegroundColor Red
        Write-Host "Close Antigravity completely, then run this launcher again." -ForegroundColor Red
        exit 1
    }
    $disabledNames = @($disabled.Moved + $disabled.AlreadyDisabled)
    if ($disabledNames.Count -gt 0) {
        Write-Log "TUN-MODE: hijack kit disabled for clean launch ($($disabledNames -join ', ')); evidence=$($tunnelStatus.Evidence -join ', ')"
        Write-Host ("TUN-MODE: DLL hijack disabled ({0}). Port calibration skipped." -f ($disabledNames -join ', ')) -ForegroundColor Green
    } else {
        Write-Log "TUN-MODE: no hijack files present; clean launch; evidence=$($tunnelStatus.Evidence -join ', ')"
        Write-Host "TUN-MODE: no DLL hijack files present. Port calibration skipped." -ForegroundColor Green
    }
    Write-Host "Antigravity will use the active TUN route directly." -ForegroundColor Yellow
    exit 0
}

# If TUN was just turned off, put the exact files we quarantined back before
# the normal self-heal check. Files recreated by an updater are preserved.
$restored = Restore-HijackKitAfterTunnel -InstallDir $installDir
if ($restored.Failed.Count -gt 0) {
    Write-Log "ERROR: could not restore files after TUN was disabled: $($restored.Failed -join ', ')"
    Write-Host "ERROR: could not restore files after TUN was disabled: $($restored.Failed -join ', ')" -ForegroundColor Red
    exit 1
}
if ($restored.Restored.Count -gt 0) {
    Write-Log "RESTORED: TUN-disabled hijack files restored: $($restored.Restored -join ', ')"
    Write-Host ("RESTORED after TUN was disabled: {0}" -f ($restored.Restored -join ', ')) -ForegroundColor Green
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

# Read config.json and gate it on a real JSON parse. The old code only
# regex-matched "port"/"type" - a structurally broken file can still contain
# both keys, so it was rewritten and reported as SWITCHED while remaining
# invalid JSON. Antigravity then failed to load it and the proxy died behind
# a green "fixed" message.
function Read-ProxyEndpoint([string]$path) {
    # Returns @{ Raw; Port; Type; HadBom } or $null when the file is
    # unreadable, not valid JSON, or lacks a usable proxy.port/proxy.type.
    try {
        $bytes = [System.IO.File]::ReadAllBytes($path)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    } catch {
        return $null
    }
    $hadBom = $false
    if ($text.Length -gt 0 -and [int][char]$text[0] -eq 0xFEFF) {
        $text = $text.Substring(1)
        $hadBom = $true
    }
    $obj = ConvertFrom-JsonSafe $text
    if ($null -eq $obj -or $null -eq $obj.proxy) { return $null }
    $p = 0
    $t = ''
    if ($null -ne $obj.proxy.port) { $p = [int]$obj.proxy.port }
    if ($null -ne $obj.proxy.type) { $t = [string]$obj.proxy.type }
    if ($p -le 0 -or [string]::IsNullOrEmpty($t)) { return $null }
    return @{ Raw = $text; Port = $p; Type = $t; HadBom = $hadBom }
}

$cfg = Read-ProxyEndpoint $configPath
if ($null -eq $cfg) {
    # Unreadable or corrupt. Recover from the pristine backup instead of
    # only reporting the problem and leaving the user stuck.
    $backupCfg = Join-Path $backupDir 'config.json'
    if (Test-Path $backupCfg) {
        Write-Log "WARN: config.json unreadable/corrupt (invalid JSON or no proxy.port/type) - restoring from backup."
        Write-Host "config.json looked corrupt - restoring it from the backup..." -ForegroundColor Yellow
        Copy-Item -LiteralPath $backupCfg -Destination $configPath -Force
        $cfg = Read-ProxyEndpoint $configPath
    }
    if ($null -eq $cfg) {
        Write-Log "ERROR: config.json unreadable/corrupt and the backup could not fix it. Not touching it."
        Write-Host "ERROR: config.json is corrupt and the backup did not fix it: $configPath" -ForegroundColor Red
        Write-Host "Backup folder: $backupDir" -ForegroundColor Red
        exit 1
    }
    Write-Log "RECOVERED: corrupt config.json replaced from backup."
    Write-Host "Recovered: config.json replaced from backup." -ForegroundColor Green
}

$raw = $cfg.Raw
$curPort = $cfg.Port
$curType = $cfg.Type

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
    if ($cfg.HadBom) {
        # An earlier version of this script wrote config.json with a BOM the
        # upstream file never had. Rewrite it clean so the file returns to
        # the original encoding (no BOM).
        Update-ConfigFile -path $configPath -text $raw
        Write-Log "CLEANED: stripped a stray UTF-8 BOM left by an earlier script version."
        Write-Host "Removed a stray UTF-8 BOM from config.json." -ForegroundColor Yellow
    }
    Write-Log ("OK: {0} ({1}://127.0.0.1:{2}) matches config, no change." -f $winner.name, $winner.type, $winner.port)
    Write-Host "RESULT: OK" -ForegroundColor Green
    Write-Host "$($winner.name) ($($winner.type)://127.0.0.1:$($winner.port)) matches config, no change needed." -ForegroundColor Green
    if ($redeployed) {
        Write-Host "Hijack kit was just restored - restart Antigravity to load it." -ForegroundColor Yellow
    }
    exit 0
}

# Field-level rewrite: replace only the port and type values INSIDE the
# "proxy" object, preserving every other byte (comments, indentation, key
# order) exactly as-is.
# The span comes from Get-JsonObjectSpan, so an unrelated "port"/"type" key
# elsewhere in the file (a routing rule, a mirror entry) can never be hit.
$span = Get-JsonObjectSpan $raw 'proxy'
if ($null -eq $span) {
    Write-Log "ERROR: cannot locate the 'proxy' object in config.json - refusing to rewrite it."
    Write-Host "ERROR: no 'proxy' object found in config.json - not touching it." -ForegroundColor Red
    exit 1
}
$head = $raw.Substring(0, $span.Start)
$body = $raw.Substring($span.Start, $span.End - $span.Start + 1)
$tail = $raw.Substring($span.End + 1)
$rePort = New-Object System.Text.RegularExpressions.Regex('("port"\s*:\s*)\d+')
$reType = New-Object System.Text.RegularExpressions.Regex('("type"\s*:\s*)"[^"]*"')
$body = $rePort.Replace($body, ('${1}' + $winner.port), 1)
$body = $reType.Replace($body, ('${1}"' + $winner.type + '"'), 1)
$newRaw = $head + $body + $tail

# Keep the pre-write bytes so a failed verification can put them back.
$origBytes = [System.IO.File]::ReadAllBytes($configPath)
Update-ConfigFile -path $configPath -text $newRaw

# Post-write assertion: never report SWITCHED on a write we could not verify.
# Covers both "the rewrite silently missed" and "the file did not survive".
$check = Read-ProxyEndpoint $configPath
if ($null -eq $check -or $check.Port -ne $winner.port -or $check.Type -ne $winner.type) {
    $checkDesc = 'unparsable'
    if ($null -ne $check) { $checkDesc = "$($check.Type)/$($check.Port)" }
    try { [System.IO.File]::WriteAllBytes($configPath, $origBytes) } catch { }
    Write-Log ("ERROR: post-write verification FAILED (expected {0}/{1}, file reads {2}). Original config.json restored." -f $winner.type, $winner.port, $checkDesc)
    Write-Host "ERROR: wrote config.json but could not verify it - original file put back." -ForegroundColor Red
    Write-Host "Expected $($winner.type)/$($winner.port), got $checkDesc. Check the file: $configPath" -ForegroundColor Red
    exit 1
}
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
