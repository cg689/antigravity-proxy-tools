# Helpers shared by the Antigravity sync/launcher path.
# A TUN adapter already captures the whole process tree. Loading the
# version.dll hijack at the same time would create a second proxy path.

$script:TunnelKitFiles = @('version.dll', 'dbghelp.dll', 'config.json')
$script:TunnelDisabledSuffix = '.tun-disabled'

function Get-TunnelConfigPaths {
    $paths = @()

    if (-not [string]::IsNullOrWhiteSpace($env:APPDATA)) {
        $clashDir = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
        $paths += Join-Path $clashDir 'verge.yaml'
        $paths += Join-Path $clashDir 'clash-verge.yaml'
        $paths += Join-Path $clashDir 'config.yaml'

        $paths += Join-Path $env:APPDATA 'Clash Verge\config.yaml'
        $paths += Join-Path $env:APPDATA 'mihomo\config.yaml'
        $paths += Join-Path $env:APPDATA 'v2rayN\guiConfigs\guiNConfig.json'
        $paths += Join-Path $env:APPDATA 'nekoray\config.json'
        $paths += Join-Path $env:APPDATA 'Hiddify\config.json'
    }

    @($paths | Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } | Select-Object -Unique)
}

function ConvertTo-TunnelBoolean([string]$value) {
    if ([string]::IsNullOrWhiteSpace($value)) { return $false }
    return $value.Trim().TrimEnd(',').Trim().ToLowerInvariant() -in @('true', '1', 'yes', 'on')
}

function Get-PropertyValue($object, [string]$name) {
    if ($null -eq $object -or $null -eq $object.PSObject) { return $null }
    $property = $object.PSObject.Properties[$name]
    if ($null -eq $property) { return $null }
    return $property.Value
}

function Get-TunnelConfigEvidence([string]$path) {
    $evidence = @()
    try {
        $text = [System.IO.File]::ReadAllText($path)
    } catch {
        return $evidence
    }

    # JSON settings used by clients that persist a GUI toggle as a property.
    try {
        $json = $text | ConvertFrom-Json -ErrorAction Stop
        foreach ($propertyName in @('enable_tun_mode', 'enableTun', 'tunMode', 'tunnelMode')) {
            $guiTun = Get-PropertyValue $json $propertyName
            if ($null -ne $guiTun -and (ConvertTo-TunnelBoolean ([string]$guiTun))) {
                $evidence += "config:$propertyName"
            }
        }
        $tun = Get-PropertyValue $json 'tun'
        $tunEnabled = Get-PropertyValue $tun 'enable'
        if ($null -ne $tunEnabled -and (ConvertTo-TunnelBoolean ([string]$tunEnabled))) {
            $evidence += 'config:tun.enable'
        }
        $tunnel = Get-PropertyValue $json 'tunnel'
        $tunnelEnabled = Get-PropertyValue $tunnel 'enable'
        if ($null -ne $tunnelEnabled -and (ConvertTo-TunnelBoolean ([string]$tunnelEnabled))) {
            $evidence += 'config:tunnel.enable'
        }
    } catch {
        # Most supported files are YAML, so a JSON parse failure is expected.
    }

    # GUI-level toggles and simple YAML/INI-style tunnel flags.
    if ($text -match '(?im)^\s*enable_tun_mode\s*:\s*(true|1|yes|on)\s*(?:#.*)?$') {
        $evidence += 'config:enable_tun_mode'
    }
    if ($text -match '(?im)^\s*(?:tun_mode|tunnel_mode)\s*:\s*(true|1|yes|on)\s*(?:#.*)?$') {
        $evidence += 'config:tun_mode'
    }
    if ($text -match '(?im)^\s*(?:tun|tunnel)\s*:\s*(true|1|yes|on)\s*(?:#.*)?$') {
        $evidence += 'config:tun'
    }

    # Core Clash/Mihomo YAML uses a nested block:
    # tun:
    #   enable: true
    $lines = $text -split "`r?`n"
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -notmatch '^(\s*)tun\s*:\s*(?:#.*)?$') { continue }
        $baseIndent = $matches[1].Length
        for ($j = $i + 1; $j -lt $lines.Count; $j++) {
            $line = $lines[$j]
            if ($line -match '^\s*$' -or $line -match '^\s*#') { continue }
            $indent = $line.Length - $line.TrimStart().Length
            if ($indent -le $baseIndent) { break }
            if ($line -match '^\s+enable\s*:\s*(true|1|yes|on)\s*(?:#.*)?$') {
                $evidence += 'config:tun.enable'
                break
            }
        }
    }

    @($evidence | Select-Object -Unique)
}

function Get-TunnelModeStatus {
    [CmdletBinding()]
    param(
        [string[]]$ConfigPaths,
        [object[]]$Adapters
    )

    $evidence = @()
    if (-not $PSBoundParameters.ContainsKey('ConfigPaths')) {
        $ConfigPaths = Get-TunnelConfigPaths
    }
    foreach ($path in @($ConfigPaths)) {
        $evidence += Get-TunnelConfigEvidence $path
    }

    if (-not $PSBoundParameters.ContainsKey('Adapters')) {
        if (Get-Command -Name Get-NetAdapter -ErrorAction SilentlyContinue) {
            $Adapters = @(Get-NetAdapter -ErrorAction SilentlyContinue)
        } else {
            $Adapters = @()
        }
    }
    foreach ($adapter in @($Adapters)) {
        $identity = "{0} {1}" -f $adapter.Name, $adapter.InterfaceDescription
        $isUp = "$($adapter.Status)" -match '(?i)^(up|connected)$'
        $isTunnel = $identity -match '(?i)(wintun|mihomo|clash|sing[- ]?box|nekobox|nekoray|hiddify|tailscale|wireguard|warp|openvpn|tap[- ]windows|tun\s*(adapter|mode)|tunnel\s*adapter)'
        if ($isUp -and $isTunnel) {
            $evidence += "adapter:$($adapter.Name)"
        }
    }

    $evidence = @($evidence | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique)
    [pscustomobject]@{
        Enabled = ($evidence.Count -gt 0)
        Evidence = $evidence
    }
}

function Get-TunnelDisabledPath([string]$installDir, [string]$name) {
    Join-Path $installDir ($name + $script:TunnelDisabledSuffix)
}

function Disable-HijackKitForTunnel([string]$installDir) {
    $moved = @()
    $alreadyDisabled = @()
    $failed = @()

    foreach ($name in $script:TunnelKitFiles) {
        $source = Join-Path $installDir $name
        $destination = Get-TunnelDisabledPath $installDir $name
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            if (Test-Path -LiteralPath $destination -PathType Leaf) { $alreadyDisabled += $name }
            continue
        }
        try {
            Move-Item -LiteralPath $source -Destination $destination -Force -ErrorAction Stop
            $moved += $name
        } catch {
            $failed += $name
        }
    }

    [pscustomobject]@{
        Moved = $moved
        AlreadyDisabled = $alreadyDisabled
        Failed = $failed
    }
}

function Restore-HijackKitAfterTunnel([string]$installDir) {
    $restored = @()
    $preserved = @()
    $failed = @()

    foreach ($name in $script:TunnelKitFiles) {
        $source = Get-TunnelDisabledPath $installDir $name
        $destination = Join-Path $installDir $name
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { continue }
        if (Test-Path -LiteralPath $destination -PathType Leaf) {
            # Do not overwrite a file recreated by an updater while TUN was on.
            $preserved += $name
            continue
        }
        try {
            Move-Item -LiteralPath $source -Destination $destination -Force -ErrorAction Stop
            $restored += $name
        } catch {
            $failed += $name
        }
    }

    [pscustomobject]@{
        Restored = $restored
        Preserved = $preserved
        Failed = $failed
    }
}
