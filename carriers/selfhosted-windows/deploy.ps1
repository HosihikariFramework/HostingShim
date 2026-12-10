<#
    Copy the self-hosted Windows launcher and shim into a server root, and for
    source deployments the managed core as well.

    The core is taken from a sibling checkout of Hosihikari.PluginManager, or
    from HOSIHIKARI_PLUGINMANAGER. Release packaging passes -ShimOnly: the core
    then comes from its own release archive.

    Usage: pwsh ./deploy.ps1 -ServerRoot <server root> [-ShimOnly] [-Payload <dir>]

    -Payload 是 build-payload.ps1 的产物目录：清单声明的托管载荷与 Bedrock
    垫片从那里进包，缺一个就停下。发布装配恒传。
#>
param(
    [Parameter(Mandatory)][string]$ServerRoot,
    [switch]$ShimOnly,
    [string]$Version = '0.0.0-local',
    [string]$Payload = ''
)

$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$build = Join-Path $here 'build/Release'
$launcher = Join-Path $build 'hosihikari-server.exe'
$shim = Join-Path $build 'hosihikari.dll'

if (-not (Test-Path $launcher) -or -not (Test-Path $shim)) {
    throw "run build.bat first: $launcher or $shim is missing"
}

New-Item -ItemType Directory -Force $ServerRoot | Out-Null
$server = (Resolve-Path $ServerRoot).Path
$destination = Join-Path $server 'plugins/hosihikari'

if (Test-Path $destination) { Remove-Item $destination -Recurse -Force }
New-Item -ItemType Directory -Force $destination | Out-Null

Copy-Item $launcher $server -Force
Copy-Item $shim $destination -Force

# 载体清单（FX-0065）：模板在脚本旁，替换版本后拷进包里。
(Get-Content -Raw (Join-Path $here 'hosihikari.json')).Replace('__VERSION__', $Version) |
    Set-Content (Join-Path $destination 'hosihikari.json') -Encoding utf8NoBOM

if ($Payload) {
    $payloadDir = (Resolve-Path $Payload).Path
    $manifest = Get-Content -Raw (Join-Path $destination 'hosihikari.json') | ConvertFrom-Json
    $declared = $manifest.carrier |
        ForEach-Object { @($_.sharedAssemblies) + @($_.components.assembly) + @($_.bootstrap.assembly) } |
        Where-Object { $_ } | Select-Object -Unique
    # 垫片是原生 PE，不进 sharedAssemblies（没有程序集清单），单独搬。
    foreach ($name in (@($declared) + @('Hosihikari.Binding.Bedrock.Shim.dll'))) {
        $file = Join-Path $payloadDir $name
        if (-not (Test-Path $file)) { throw "the payload is missing $name" }
        Copy-Item $file $destination -Force
    }
}

if ($ShimOnly) {
    Write-Host "deployed shim-only to $destination"
    exit 0
}

$managedRoot = if ($env:HOSIHIKARI_PLUGINMANAGER) {
    $env:HOSIHIKARI_PLUGINMANAGER
} else {
    Join-Path $here '../../../PluginManager'
}
$managed = Join-Path $managedRoot 'src/bin/Release/net10.0'
if (-not (Test-Path (Join-Path $managed 'Hosihikari.PluginManager.dll'))) {
    throw "build Hosihikari.PluginManager in Release first: $managed"
}

Copy-Item (Join-Path $managed '*.dll') $destination -Force
Copy-Item (Join-Path $managed '*.json') $destination -Force
$pdbs = Get-ChildItem $managed -Filter '*.pdb' -ErrorAction SilentlyContinue
if ($pdbs) { $pdbs | Copy-Item -Destination $destination -Force }
# 本地化资源在文化子目录（zh/）里，部署时一起铺。
Get-ChildItem $managed -Directory | Copy-Item -Destination $destination -Recurse -Force

Write-Host "deployed to $destination"
