$ErrorActionPreference = 'Stop'

$root = Join-Path ([System.IO.Path]::GetTempPath()) ("antigravity-tunnel-test-" + [guid]::NewGuid().ToString('N'))
$installDir = Join-Path $root 'antigravity'
$vergeConfig = Join-Path $root 'verge.yaml'
$coreConfig = Join-Path $root 'clash-verge.yaml'
$helperPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'AntigravityProxy.Tunnel.ps1'

function Assert-True([bool]$condition, [string]$message) {
    if (-not $condition) { throw "ASSERTION FAILED: $message" }
}

try {
    New-Item -ItemType Directory -Path $installDir -Force | Out-Null

    @'
enable_tun_mode: true
enable_system_proxy: true
'@ | Set-Content -LiteralPath $vergeConfig -Encoding UTF8

    @'
tun:
  enable: true
'@ | Set-Content -LiteralPath $coreConfig -Encoding UTF8

    . $helperPath

    $status = Get-TunnelModeStatus -ConfigPaths @($vergeConfig, $coreConfig) -Adapters @()
    Assert-True $status.Enabled 'Clash Verge TUN configuration must be detected.'
    Assert-True ($status.Evidence -contains 'config:enable_tun_mode') 'Detection should report the GUI TUN setting.'

    foreach ($name in @('version.dll', 'dbghelp.dll', 'config.json')) {
        Set-Content -LiteralPath (Join-Path $installDir $name) -Value 'sentinel' -Encoding ASCII
    }

    Disable-HijackKitForTunnel -InstallDir $installDir | Out-Null
    foreach ($name in @('version.dll', 'dbghelp.dll', 'config.json')) {
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $installDir $name))) "TUN mode must hide $name before launch."
        Assert-True (Test-Path -LiteralPath (Join-Path $installDir "$name.tun-disabled")) "TUN mode must preserve $name for restoration."
    }

    Restore-HijackKitAfterTunnel -InstallDir $installDir | Out-Null
    foreach ($name in @('version.dll', 'dbghelp.dll', 'config.json')) {
        Assert-True (Test-Path -LiteralPath (Join-Path $installDir $name)) "Disabling TUN must restore $name."
        Assert-True (-not (Test-Path -LiteralPath (Join-Path $installDir "$name.tun-disabled"))) "Restoration must remove the quarantine copy of $name."
    }

    @'
enable_tun_mode: false
enable_system_proxy: true
'@ | Set-Content -LiteralPath $vergeConfig -Encoding UTF8

    $directStatus = Get-TunnelModeStatus -ConfigPaths @($vergeConfig) -Adapters @()
    Assert-True (-not $directStatus.Enabled) 'System proxy alone must not be treated as TUN mode.'

    @'
tun:
  enable: true
'@ | Set-Content -LiteralPath $coreConfig -Encoding UTF8
    $coreStatus = Get-TunnelModeStatus -ConfigPaths @($coreConfig) -Adapters @()
    Assert-True $coreStatus.Enabled 'Clash/Mihomo core tun.enable must be detected.'

    $jsonConfig = Join-Path $root 'v2rayn.json'
    '{"enableTun": true}' | Set-Content -LiteralPath $jsonConfig -Encoding UTF8
    $jsonStatus = Get-TunnelModeStatus -ConfigPaths @($jsonConfig) -Adapters @()
    Assert-True $jsonStatus.Enabled 'JSON enableTun settings must be detected.'

    $adapterStatus = Get-TunnelModeStatus -ConfigPaths @() -Adapters @([pscustomobject]@{ Name = 'Mihomo'; InterfaceDescription = 'Wintun Userspace Tunnel'; Status = 'Up' })
    Assert-True $adapterStatus.Enabled 'An active Wintun/Mihomo adapter must be detected.'
    $downAdapterStatus = Get-TunnelModeStatus -ConfigPaths @() -Adapters @([pscustomobject]@{ Name = 'Mihomo'; InterfaceDescription = 'Wintun Userspace Tunnel'; Status = 'Down' })
    Assert-True (-not $downAdapterStatus.Enabled) 'A disabled TUN adapter must not trigger clean launch.'

    $syncPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'Sync-AntigravityProxy.ps1'
    $syncText = [System.IO.File]::ReadAllText($syncPath)
    Assert-True ($syncText -match 'Get-TunnelModeStatus') 'The sync entry point must inspect TUN mode before restoring the hijack kit.'
    Assert-True ($syncText -match 'Disable-HijackKitForTunnel') 'The sync entry point must quarantine the hijack kit while TUN is active.'
    Assert-True ($syncText.IndexOf('Get-TunnelModeStatus') -lt $syncText.IndexOf('# --- stage 1:')) 'TUN detection must run before self-healing.'

    $appData = Join-Path $root 'appdata'
    $localAppData = Join-Path $root 'localappdata'
    $harnessDir = Join-Path $root 'harness'
    $syncInstallDir = Join-Path $localAppData 'Programs\antigravity'
    $syncTunnelConfigDir = Join-Path $appData 'io.github.clash-verge-rev.clash-verge-rev'
    $syncOutput = Join-Path $root 'sync.stdout'
    $syncError = Join-Path $root 'sync.stderr'
    New-Item -ItemType Directory -Path $harnessDir,$syncInstallDir,$syncTunnelConfigDir -Force | Out-Null
    $syncHarnessPath = Join-Path $harnessDir 'Sync-AntigravityProxy.ps1'
    Copy-Item -LiteralPath $syncPath -Destination $syncHarnessPath -Force
    Copy-Item -LiteralPath $helperPath -Destination (Join-Path $harnessDir 'AntigravityProxy.Tunnel.ps1') -Force
    @'
enable_tun_mode: true
'@ | Set-Content -LiteralPath (Join-Path $syncTunnelConfigDir 'verge.yaml') -Encoding UTF8
    foreach ($name in @('version.dll', 'dbghelp.dll', 'config.json')) {
        Set-Content -LiteralPath (Join-Path $syncInstallDir $name) -Value 'sentinel' -Encoding ASCII
    }

    $oldAppData = $env:APPDATA
    $oldLocalAppData = $env:LOCALAPPDATA
    try {
        $env:APPDATA = $appData
        $env:LOCALAPPDATA = $localAppData
        $process = Start-Process -FilePath 'powershell.exe' -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $syncHarnessPath) -Wait -PassThru -WindowStyle Hidden -RedirectStandardOutput $syncOutput -RedirectStandardError $syncError
        Assert-True ($process.ExitCode -eq 0) "TUN-aware sync must exit successfully (exit=$($process.ExitCode))."
        $syncStdout = Get-Content -Raw -LiteralPath $syncOutput
        Assert-True ($syncStdout -match 'TUN-MODE') 'The real sync entry point must report the TUN clean-launch path.'
        Assert-True ($syncStdout -notmatch 'Stage 2') 'TUN mode must skip proxy port calibration.'
        foreach ($name in @('version.dll', 'dbghelp.dll', 'config.json')) {
            Assert-True (-not (Test-Path -LiteralPath (Join-Path $syncInstallDir $name))) "Real sync must hide $name while TUN is active."
            Assert-True (Test-Path -LiteralPath (Join-Path $syncInstallDir "$name.tun-disabled")) "Real sync must quarantine $name while TUN is active."
        }
    } finally {
        $env:APPDATA = $oldAppData
        $env:LOCALAPPDATA = $oldLocalAppData
    }

    Write-Output 'PASS: tunnel-mode regression'
} finally {
    if (Test-Path -LiteralPath $root) {
        Remove-Item -LiteralPath $root -Recurse -Force
    }
}
