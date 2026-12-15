# 自持态 Windows 的托管载荷与 Bedrock 垫片：build.yml 与 release.yml 共用这一段。
# 输入全是并列检出，输出一份平铺目录；清单声明了什么，这里就必须产出什么。
param(
    [Parameter(Mandatory = $true)][string]$CapabilitiesRoot,
    [Parameter(Mandatory = $true)][string]$BedrockBindingRoot,
    [Parameter(Mandatory = $true)][string]$BindingIdiomaticRoot,
    [Parameter(Mandatory = $true)][string]$AbiRoot,
    [Parameter(Mandatory = $true)][string]$Output,
    # 垫片的三个前置：v0.13.5 头文件、prelink、1.21.3 运行时数据；clang-cl 由调用方给。
    [Parameter(Mandatory = $true)][string]$LeviLaminaRoot,
    [Parameter(Mandatory = $true)][string]$PrelinkExe,
    [Parameter(Mandatory = $true)][string]$BedrockRuntimeData,
    [Parameter(Mandatory = $true)][string]$ClangCl
)

$ErrorActionPreference = "Stop"
$shim = "Hosihikari.Binding.Bedrock.Shim.dll"

New-Item -ItemType Directory -Force $Output | Out-Null
$Output = (Resolve-Path $Output).Path

# 与投影载荷作业同一组跨仓属性：指向并列检出的工程，不走包。
$pluginAbstractions = Join-Path (Split-Path $CapabilitiesRoot -Parent) 'Plugin.Abstractions'
$shared = @(
    "-p:PluginAbstractionsProjectPath=$(Join-Path $pluginAbstractions 'src\Hosihikari.Plugin.Abstractions.csproj')",
    "-p:ExtensionAbstractionsProjectPath=$CapabilitiesRoot\src\Hosihikari.Extension.Abstractions\Hosihikari.Extension.Abstractions.csproj",
    "-p:ExtensionCommandProjectPath=$CapabilitiesRoot\src\Hosihikari.Extension.Command\Hosihikari.Extension.Command.csproj",
    "-p:AbiProjectPath=$AbiRoot\src\Hosihikari.Binding.Abi\Hosihikari.Binding.Abi.csproj",
    "-p:BedrockInteropProjectPath=$BedrockBindingRoot\src\Hosihikari.Binding.Bedrock.Interop\Hosihikari.Binding.Bedrock.Interop.csproj",
    "-p:IdiomaticProjectPath=$(Join-Path $BindingIdiomaticRoot 'src\Hosihikari.Binding\Hosihikari.Binding.csproj')"
)

foreach ($name in @(
    'Hosihikari.Extension.Abstractions',
    'Hosihikari.Carrier',
    'Hosihikari.Extension.Event',
    'Hosihikari.Extension.Event.Bedrock',
    'Hosihikari.Extension.Async',
    'Hosihikari.Extension.Async.Bedrock',
    'Hosihikari.Extension.Hook',
    'Hosihikari.Extension.Hook.Bedrock',
    'Hosihikari.Extension.Command',
    'Hosihikari.Extension.Command.Bedrock',
    'Hosihikari.Extension.UI',
    'Hosihikari.Extension.UI.Bedrock')) {
    dotnet build "$CapabilitiesRoot\src\$name\$name.csproj" -c Release -o $Output -v q --nologo @shared
    if ($LASTEXITCODE -ne 0) { throw "building $name failed" }
}

dotnet build "$PSScriptRoot\Hosihikari.Carrier.SelfHosted.Management.csproj" -c Release -o $Output -v q --nologo @shared
if ($LASTEXITCODE -ne 0) { throw 'building the management component failed' }

# 垫片按 clang-cl 编（MSVC STL 与头文件的模板体）：脚本自己认环境变量。
$env:HOSIHIKARI_CLANG_CL = $ClangCl
& "$BedrockBindingRoot\native\BindingShim\build.ps1" `
    -LeviLaminaRoot $LeviLaminaRoot `
    -PrelinkExe $PrelinkExe `
    -BedrockRuntimeData $BedrockRuntimeData `
    -Output (Join-Path $Output $shim)
if ($LASTEXITCODE -ne 0) { throw 'building the Bedrock binding shim failed' }

# 清单是落包的契约：少一个文件就在装配之前停下。
$manifest = Get-Content "$PSScriptRoot\..\selfhosted-windows\hosihikari.json" -Raw |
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
