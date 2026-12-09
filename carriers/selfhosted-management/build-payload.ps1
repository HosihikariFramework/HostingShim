# 自持态 Windows 的托管载荷与 Bedrock 垫片：build.yml 与 release.yml 共用这一段。
# 输入全是并列检出，输出一份平铺目录；清单声明了什么，这里就必须产出什么。
param(
    [Parameter(Mandatory = $true)][string]$CapabilitiesRoot,
    [Parameter(Mandatory = $true)][string]$BedrockBindingRoot,
    [Parameter(Mandatory = $true)][string]$AbiRoot,
    [Parameter(Mandatory = $true)][string]$Output
)

$ErrorActionPreference = "Stop"
$managementRoot = Split-Path $PSScriptRoot -Parent
$shim = "Hosihikari.Binding.Bedrock.Shim.dll"

New-Item -ItemType Directory -Force $Output | Out-Null
$Output = (Resolve-Path $Output).Path

# 与投影载荷作业同一组跨仓属性：指向并列检出的工程，不走包。
$shared = @(
    "-p:AbiProjectPath=$AbiRoot\src\Hosihikari.Binding.Abi\Hosihikari.Binding.Abi.csproj",
    "-p:BedrockInteropProjectPath=$BedrockBindingRoot\src\Hosihikari.Binding.Bedrock.Interop\Hosihikari.Binding.Bedrock.Interop.csproj",
    "-p:BedrockIdiomaticProjectPath=$BedrockBindingRoot\src\Hosihikari.Binding.Bedrock\Hosihikari.Binding.Bedrock.csproj"
)

foreach ($name in @(
    'Hosihikari.Extension.Abstractions',
    'Hosihikari.Carrier',
    'Hosihikari.Extension.Command',
    'Hosihikari.Extension.Command.Bedrock')) {
    dotnet build "$CapabilitiesRoot\src\$name\$name.csproj" -c Release -o $Output -v q --nologo @shared
    if ($LASTEXITCODE -ne 0) { throw "building $name failed" }
}

dotnet build "$managementRoot\Hosihikari.Carrier.SelfHosted.Management.csproj" -c Release -o $Output -v q --nologo
if ($LASTEXITCODE -ne 0) { throw 'building the management component failed' }

& "$BedrockBindingRoot\native\BindingShim\build.ps1" -Output (Join-Path $Output $shim)
if ($LASTEXITCODE -ne 0) { throw 'building the Bedrock binding shim failed' }

# 清单是落包的契约：少一个文件就在装配之前停下。
$manifest = Get-Content "$managementRoot\..\selfhosted-windows\hosihikari.json" -Raw |
    ConvertFrom-Json
$declared = $manifest.carrier |
    ForEach-Object { @($_.sharedAssemblies) + @($_.components.assembly) + @($_.bootstrap.assembly) } |
    Where-Object { $_ } | Select-Object -Unique
foreach ($name in (@($declared) + @($shim))) {
    if (-not (Test-Path (Join-Path $Output $name))) {
        throw "the payload is missing $name"
    }
}

Write-Output "built the self-hosted Windows payload in $Output"
