<#
    Event-delivery smoke test for the Endstone carrier.

    Brings up a prepared server, loads a probe plugin that subscribes to the
    player events, connects a client so the carrier raises them, and checks that
    the plugin's handlers ran with a usable view. This covers what smoke-live.ps1
    cannot: that script only proves registration and shutdown.

    The command chain runs first, over both origins: the probe registers
    probe-cmd/probe-admin/probe-flagged and disposes probe-gone at once; the
    driver runs console legs (typed arguments, a throwing run, the tombstone)
    and `execute as` actor legs, and the client issues command_request packets
    for the player legs. An actor reply is a native no-op, so those legs are
    asserted on the probe log only. Then the client raises the rest through
    chat lines: rewrite, cancel, and the form chain. Endstone forms have no
    update, so the probe's TryUpdate must be refused and the client must never
    see a server_settings_response; every callback must still see a dead handle.

    The probe polls EventExtension.IsAvailable, CommandExtension.IsAvailable and
    HookExtension.IsAvailable on the scheduler and writes EVENTS-READY /
    COMMANDS-READY / HOOK-READY; all components attach in the carrier's own enable,
    so these are the gates the driver waits on, not ENABLED. No command may be
    sent before COMMANDS-READY. After the command legs the driver exercises the
    Endstone hook bridge: probe-hook installs High/Low detours on a VirtualAlloc
    fixture page, probe-hook-stats reports counters, probe-hook-stop unhooks and
    checks the restored target (Windows only; non-Windows logs HOOK-SKIP).

    Prerequisites, all on the operator's side:
      - a server root with Endstone and the carrier already deployed
        (deploy.bat), including the UI.Endstone and Event.Endstone shared
        assemblies;
      - ENDSTONE_EXE or the default Temp venv CLI;
      - `online-mode=false` and `allow-list=false` in server.properties;
      - HOSIHIKARI_BOT_MODULES pointing at the `node_modules` directory that
        holds bedrock-protocol.

    The bot pings first and forwards the advertised NetherNet transport/network
    id, then skips discovery and overrides the login protocol while keeping the
    nearest data version - the client data normally lags the server.

    Endstone 0.11.16 exits -1 even on a clean stop, so `Quit correctly` is the
    clean-exit criterion.

    Usage: powershell -File smoke-delivery.ps1 -ServerRoot <server root>

    ASCII only: Windows PowerShell 5.1 reads a BOM-less script in the system
    codepage.
#>
param(
    [Parameter(Mandatory = $true)][string]$ServerRoot,
    [string]$BotName = 'SmokeBot'
)

$ErrorActionPreference = 'Stop'
$server = (Resolve-Path $ServerRoot).Path
$here = $PSScriptRoot
$probe = Join-Path $here 'delivery-probe'

if (Get-Process -Name 'bedrock_server', 'bedrock_server_mod' -ErrorAction SilentlyContinue) {
    throw 'a server is already running; stop it first'
}

$endstone = $env:ENDSTONE_EXE
if (-not $endstone) {
    $candidate = Join-Path $env:TEMP 'endstone-venv\Scripts\endstone.exe'
    if (Test-Path $candidate) { $endstone = $candidate }
}
if (-not $endstone) {
    $found = Get-Command endstone -ErrorAction SilentlyContinue
    if ($found) { $endstone = $found.Source }
}
if (-not $endstone -or -not (Test-Path $endstone)) {
    throw 'endstone CLI not found; set ENDSTONE_EXE or put endstone on PATH'
}

$exe = Join-Path $server 'bedrock_server.exe'
if (-not (Test-Path $exe)) { throw "no bedrock_server.exe under $server" }

# The client has to get in without an Xbox identity, and nothing may filter it.
$propertiesPath = Join-Path $server 'server.properties'
if (-not (Test-Path $propertiesPath)) { throw "no server.properties under $server" }
$properties = Get-Content $propertiesPath -Raw
foreach ($setting in 'online-mode=false', 'allow-list=false') {
    if (-not $properties.Contains($setting)) { throw "server.properties needs $setting for the delivery smoke" }
}
$transport = if ($properties -match 'transport=(\w+)') { $Matches[1] } else { 'raknet' }

if (-not (Test-Path (Join-Path $server 'eula.txt'))) {
    Set-Content -Path (Join-Path $server 'eula.txt') -Value 'eula=true' -Encoding ASCII
}

# The carrier has to be deployed with the capability components under test.
$hostPlugin = Join-Path $server 'plugins\hosihikari.dll'
$hostManifestPath = Join-Path $server 'plugins\hosihikari\hosihikari.json'
if (-not (Test-Path $hostPlugin)) { throw "the host is not deployed under $server; run carriers\endstone\deploy.bat first" }
if (-not (Test-Path $hostManifestPath)) { throw "the host payload is missing: $hostManifestPath" }
$hostManifest = Get-Content $hostManifestPath -Raw | ConvertFrom-Json
foreach ($assembly in 'Hosihikari.Extension.Event.Endstone.dll', 'Hosihikari.Extension.UI.Endstone.dll', 'Hosihikari.Extension.Command.Endstone.dll', 'Hosihikari.Extension.Hook.dll', 'Hosihikari.Extension.Hook.Endstone.dll') {
    if (-not ($hostManifest.carrier.sharedAssemblies -contains $assembly)) {
        throw "the host payload does not declare $assembly; redeploy the carrier"
    }
}
$componentTypes = @($hostManifest.carrier.components | ForEach-Object { $_.type })
foreach ($component in 'EventPublisherComponent', 'UiServiceComponent', 'CommandServiceComponent', 'HookServiceComponent') {
    if (-not ($componentTypes -match $component)) {
        throw "the host payload does not start $component; redeploy the carrier"
    }
}

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) { throw 'dotnet was not found on PATH' }
$node = (Get-Command node -ErrorAction SilentlyContinue)
if (-not $node) { throw 'node was not found on PATH' }
if (-not $env:HOSIHIKARI_BOT_MODULES) {
    throw 'set HOSIHIKARI_BOT_MODULES to the directory holding node_modules with bedrock-protocol'
}
$env:HOSIHIKARI_BOT_MODULES = (Resolve-Path $env:HOSIHIKARI_BOT_MODULES).Path
if (-not (Test-Path (Join-Path $env:HOSIHIKARI_BOT_MODULES 'bedrock-protocol\index.js'))) {
    throw "HOSIHIKARI_BOT_MODULES does not contain bedrock-protocol\index.js"
}

# The loader is itself a plugin package; rebuild it so the deployed API matches the host.
$framework = Split-Path (Split-Path (Split-Path $PSScriptRoot -Parent) -Parent) -Parent
$loaderRepo = Join-Path $framework 'PluginLoader.CSharp'
Write-Host '== building the C# loader =='
& dotnet build (Join-Path $loaderRepo 'src\Hosihikari.PluginLoader.CSharp.csproj') -c Release -v q --nologo
if ($LASTEXITCODE -ne 0) { throw 'building the C# loader failed' }
$loaderOut = Join-Path $loaderRepo 'src\bin\Release\net10.0'
$loaderPackage = Join-Path $server 'plugins\hosihikari-csharp'
if (Test-Path $loaderPackage) { Remove-Item $loaderPackage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $loaderPackage | Out-Null
Copy-Item (Join-Path $loaderOut '*.dll') $loaderPackage
Copy-Item (Join-Path $loaderOut '*.json') $loaderPackage
Copy-Item (Join-Path $loaderRepo 'pack\manifest.json') $loaderPackage -ErrorAction SilentlyContinue
@{
    name         = 'hosihikari-csharp'
    entry        = 'Hosihikari.PluginLoader.CSharp.dll'
    type         = 'hosihikari'
    version      = '1.1.0'
    dependencies = @(@{ name = 'hosihikari' })
    extraInfo    = [ordered]@{ api_version = '2'; manifest_version = '1'; loader = 'assembly' }
} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $loaderPackage 'manifest.json') -Encoding UTF8
@{
    schemaVersion = 1
    name          = 'hosihikari-csharp'
    entry         = 'Hosihikari.PluginLoader.CSharp.dll'
    version       = '1.1.0'
    loader        = 'assembly'
    kind          = 'loader'
    apiVersion    = 3
    dependencies  = @(@{ name = 'hosihikari' })
} | ConvertTo-Json -Depth 6 | Set-Content (Join-Path $loaderPackage 'hosihikari.json') -Encoding UTF8

# Park plugins that stop the server or run their own suite on enable: shim_smoke calls
# server.shutdown() at the end of its onEnable, which would cut this smoke short. The
# scanner looks one level into plugins/, so `.parked` is inert. Both are redeployed by
# their own scripts; nothing is restored here.
$parked = Join-Path $server 'plugins\.parked'
New-Item -ItemType Directory -Force -Path $parked | Out-Null
$strayShim = Join-Path $server 'plugins\shim_smoke.dll'
if (Test-Path $strayShim) { Move-Item $strayShim (Join-Path $parked 'shim_smoke.dll') -Force }
$strayIdiomatic = Join-Path $server 'plugins\idiomatic-endstone-smoke'
if (Test-Path $strayIdiomatic) {
    $target = Join-Path $parked 'idiomatic-endstone-smoke'
    if (Test-Path $target) { Remove-Item $target -Recurse -Force }
    Move-Item $strayIdiomatic $target
}

# Probe package: a source plugin compiled by the C# loader; contracts come from the shared layer.
$package = Join-Path $server 'plugins\delivery-probe'
if (Test-Path $package) { Remove-Item $package -Recurse -Force }
New-Item -ItemType Directory -Path $package | Out-Null
Copy-Item (Join-Path $probe 'main.cs') $package
Copy-Item (Join-Path $probe 'manifest.json') $package
Copy-Item (Join-Path $probe 'hosihikari.json') $package

# The data dir also holds the loader's content-addressed compile cache.
$dataDirectory = Join-Path $server 'data\hosihikari\delivery-probe'
if (Test-Path $dataDirectory) { Remove-Item $dataDirectory -Recurse -Force }
$delivered = Join-Path $dataDirectory 'delivered.txt'

$log = Join-Path $server 'smoke-delivery.log'
$exitFile = Join-Path $server 'smoke-delivery.exit'
$botOut = Join-Path $server 'smoke-delivery.bot.log'
$botExit = Join-Path $server 'smoke-delivery.bot.exit'
Remove-Item $log, $exitFile, $botOut, $botExit -Force -ErrorAction SilentlyContinue

# The server reads commands from stdin; `ping` is the portable sleep. The driver
# waits for the bot's exit file and for the quit, then sends `stop`.
$bootSeconds = if ($env:HOSIHIKARI_SMOKE_DELAY) { [Math]::Max(1, [int]$env:HOSIHIKARI_SMOKE_DELAY) } else { 45 }
$runSeconds = if ($env:HOSIHIKARI_SMOKE_WATCH) { [Math]::Max(30, [int]$env:HOSIHIKARI_SMOKE_WATCH) } else { 75 }
$driver = Join-Path $env:TEMP 'hosihikari-endstone-delivery.cmd'
$lines = @(
    '@echo off'
    '('
    # The probe's marker is the gate: the publisher attaches listeners in the
    # carrier's own enable, which may run after the probe's.
    '  powershell -NoProfile -Command "while (-not ((Test-Path ''' + $delivered + ''') -and (Select-String -Path ''' + $delivered + ''' -SimpleMatch -Pattern EVENTS-READY -Quiet -ErrorAction SilentlyContinue) -and (Select-String -Path ''' + $delivered + ''' -SimpleMatch -Pattern HOOK-READY -Quiet -ErrorAction SilentlyContinue))) { Start-Sleep -Milliseconds 250 }"'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo plugins'
    # The bot's spawn is the chunk gate; the summon is refused before it.
    '  powershell -NoProfile -Command "while (-not ((Test-Path ''' + $botOut + ''') -and (Select-String -Path ''' + $botOut + ''' -SimpleMatch -Pattern SPAWNED -Quiet -ErrorAction SilentlyContinue))) { Start-Sleep -Milliseconds 250 }"'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo kill @e[name=probe_stand]'
    '  echo execute at @p run summon armor_stand probe_stand ~ ~ ~'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo execute as @e[name=probe_stand] run probe-cmd 5 np'
    '  echo probe-gone'
    '  echo execute as @e[name=probe_stand] run probe-flagged np'
    '  echo probe-cmd 7 hello'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo probe-cmd 8 boom'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo probe-cmd 7 hello'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo probe-admin console'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo probe-hook'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo probe-hook-stats'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo probe-hook-stop'
    '  ping -n 4 127.0.0.1 >nul'
    '  powershell -NoProfile -Command "while (-not (Test-Path ''' + $botExit + ''')) { Start-Sleep -Milliseconds 250 }"'
    # Give the quit event a bounded window before stopping.
    '  powershell -NoProfile -Command "$d=0; while (-not ((Test-Path ''' + $delivered + ''') -and (Select-String -Path ''' + $delivered + ''' -SimpleMatch -Pattern ''LEAVE name=[' + $BotName + ']'' -Quiet -ErrorAction SilentlyContinue)) -and $d -lt 40) { Start-Sleep -Milliseconds 250; $d++ }"'
    '  ping -n 4 127.0.0.1 >nul'
    '  echo stop'
    ') | "' + $endstone + '" -s "' + $server + '" -y > "' + $log + '" 2>&1'
    'set SERVER_EXIT=%ERRORLEVEL%'
    'echo %SERVER_EXIT% > "' + $exitFile + '"'
    'exit /b %SERVER_EXIT%'
)
Set-Content -Path $driver -Value $lines -Encoding ASCII

Write-Host '== starting the server =='
$run = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$driver`"" `
    -WorkingDirectory $server -WindowStyle Hidden -PassThru

$stopRun = {
    if (-not $run.HasExited) { & taskkill /PID $run.Id /T /F 2>&1 | Out-Null }
    $run.WaitForExit(5000) | Out-Null
}

# Wait for the gate: the probe enabled, the event publisher attached, commands
# registered, and the hook component reported available.
$probeDeadline = (Get-Date).AddSeconds($bootSeconds + 90)
while ((Get-Date) -lt $probeDeadline) {
    $readyText = if (Test-Path $delivered) { Get-Content $delivered -Raw } else { '' }
    if ($readyText -match '(?m)^ENABLED\s*$' -and $readyText -match '(?m)^EVENTS-READY\s*$' -and $readyText -match '(?m)^COMMANDS-READY\s*$' -and $readyText -match '(?m)^HOOK-READY\s*$') { break }
    if ($run.HasExited) { throw 'the server exited before the probe was ready' }
    Start-Sleep -Milliseconds 500
}
$readyText = if (Test-Path $delivered) { Get-Content $delivered -Raw } else { '' }
if (-not ($readyText -match '(?m)^ENABLED\s*$' -and $readyText -match '(?m)^EVENTS-READY\s*$' -and $readyText -match '(?m)^COMMANDS-READY\s*$' -and $readyText -match '(?m)^HOOK-READY\s*$')) {
    & $stopRun
    throw 'the probe never reached ENABLED + EVENTS-READY + COMMANDS-READY + HOOK-READY'
}
Write-Host '== probe ready; connecting the client =='

$env:BDS_PORT = if ($properties -match 'server-port=(\d+)') { $Matches[1] } else { '19182' }
$env:BDS_TRANSPORT = $transport
$env:BDS_BOT_NAME = $BotName
# Unique per run: the messages are matched by prefix, and a stale broadcast from
# an earlier run must not satisfy them.
$mark = [guid]::NewGuid().ToString('N').Substring(0, 8)
$env:BDS_BOT_MARK = $mark

$botDriver = Join-Path $env:TEMP 'hosihikari-endstone-delivery-bot.cmd'
try {
    Set-Content -Path $botDriver -Encoding ASCII -Value @(
        '@echo off'
        '"' + $node.Source + '" "' + (Join-Path $probe 'bot.mjs') + '" > "' + $botOut + '" 2>&1'
        'echo %ERRORLEVEL% > "' + $botExit + '"'
    )
    $bot = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$botDriver`"" `
        -WorkingDirectory $probe -WindowStyle Hidden -PassThru
}
catch {
    & $stopRun
    throw
}
if (-not $bot.WaitForExit(150000)) {
    & taskkill /PID $bot.Id /T /F 2>&1 | Out-Null
    & $stopRun
    throw 'the client did not finish in time'
}
$code = if (Test-Path $botExit) { [int](Get-Content $botExit -Raw).Trim() } else { -1 }
if ($code -ne 0) { & $stopRun; throw "the client failed ($code); see $botOut" }

# The driver sends `stop` on its own schedule; outlast that plus the shutdown.
$deadline = (Get-Date).AddSeconds($runSeconds + 90)
while (-not $run.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
$timedOut = -not $run.HasExited
if ($timedOut) {
    & taskkill /PID $run.Id /T /F 2>&1 | Out-Null
    $run.WaitForExit(5000) | Out-Null
}
Get-Process bedrock_server -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -like "$server\*" } |
    Stop-Process -Force -ErrorAction SilentlyContinue

$text = if (Test-Path $delivered) { Get-Content $delivered -Raw } else { '' }
$logText = if (Test-Path $log) { Get-Content $log -Raw -Encoding UTF8 } else { '' }
$botText = if (Test-Path $botOut) { Get-Content $botOut -Raw } else { '' }
$serverExit = $null
if (Test-Path $exitFile) {
    $parsed = 0
    if ([int]::TryParse((Get-Content $exitFile -Raw).Trim(), [ref]$parsed)) { $serverExit = $parsed }
}

$markPattern = [regex]::Escape($mark)
$rewrite = "REWRITTEN rewrite-me-$mark"
$chatCount = ([regex]::Matches($text, "(?m)^CHAT name=\[$BotName\]")).Count
$updateRefused = ([regex]::Matches($text, 'UPDATE-REFUSED kind=\[probe-form\]')).Count
$formSubmits = ([regex]::Matches($text, 'FORM-SUBMIT ')).Count
$messageSubmits = ([regex]::Matches($text, 'FORM-MESSAGE-SUBMIT ')).Count
$modalSubmits = ([regex]::Matches($text, 'FORM-MODAL-SUBMIT ')).Count
$eventsReady = ([regex]::Matches($text, '(?m)^EVENTS-READY\s*$')).Count
$hookReady = ([regex]::Matches($text, '(?m)^HOOK-READY\s*$')).Count
$hookStopped = ([regex]::Matches($text, '(?m)^HOOK-STOPPED\s*$')).Count
$checks = @(
    @{ Name = 'the server runs 1.26.65.1'; Ok = ($logText -match 'Version: 1\.26\.65\.1') },
    @{ Name = 'the Endstone version matches the root'; Ok = ($logText -match 'Endstone version: 0\.11\.16 \(Minecraft: 26\.65\)') },
    @{ Name = 'no protocol or packet gotcha'; Ok = ($logText -notmatch 'Outdated|Incompatible|packet_violation|Unsupported protocol|Unsupported server protocol') },
    @{ Name = 'the client used the configured transport'; Ok = ($botText -match ('TRANSPORT-USED transport=\[' + [regex]::Escape($transport) + '\]')) },
    @{ Name = 'the plugin list includes the probe'; Ok = ($logText -match 'delivery[-_]probe') },
    @{ Name = 'probe was enabled'; Ok = ($text -match '(?m)^ENABLED\s*$') },
    @{ Name = 'the event publisher came up'; Ok = ($eventsReady -eq 1) },
    @{ Name = 'the command component came up'; Ok = (([regex]::Matches($text, '(?m)^COMMANDS-READY\s*$')).Count -eq 1) },
    @{ Name = 'the hook component came up'; Ok = ($hookReady -eq 1) },
    @{ Name = 'the probe installed both detours'; Ok = ($text -match '(?m)^HOOK-INSTALLED high=\[True\] low=\[True\] originalsDistinct=\[True\]\s*$') },
    @{ Name = 'the detour chain ran high then low'; Ok = ($text -match '(?m)^HOOK-ORDER \[high,low\]\s*$') },
    @{ Name = 'the chain transformed the target result'; Ok = ($text -match '(?m)^HOOK-RESULT value=\[120\] high=\[1\] low=\[1\]\s*$') },
    @{ Name = 'each detour ran exactly once'; Ok = ($text -match '(?m)^HOOK-CALLS high=\[1\] low=\[1\]\s*$') },
    @{ Name = 'the bridge refused data and null targets'; Ok = ($text -match '(?m)^HOOK-REFUSE data=\[True\] null=\[True\]\s*$') },
    @{ Name = 'the stats leg saw installed hooks and counters'; Ok = ($text -match '(?m)^HOOK-STATS available=\[True\] high=\[1\] low=\[1\] highInstalled=\[True\] lowInstalled=\[True\]\s*$') },
    @{ Name = 'unhook restored the target bytes'; Ok = ($text -match '(?m)^HOOK-RESTORE value=\[7\] high=\[1\] low=\[1\] unchanged=\[True\]\s*$') },
    @{ Name = 'the probe stop leg ran once'; Ok = ($hookStopped -eq 1) },
    @{ Name = 'no hook error'; Ok = ($text -notmatch 'HOOK-ERROR') },
    @{ Name = 'no hook skip on Windows'; Ok = ($text -notmatch 'HOOK-SKIP') },
    @{ Name = 'the console ran the command with typed arguments'; Ok = (([regex]::Matches($text, '(?m)^CMD name=\[Server\] count=\[7\] word=\[hello\] mark=\[hello\] player=\[False\] actor=\[False\] level=\[Host\] perm=\[True\]')).Count -ge 2) },
    @{ Name = 'console replies reached the log'; Ok = (([regex]::Matches($logText, 'CMD-OK hello')).Count -ge 2) },
    @{ Name = 'the player ran the command with a real sender'; Ok = ($text -match "(?m)^CMD name=\[$BotName\] count=\[9\] word=\[$markPattern\] mark=\[$markPattern\] player=\[True\] actor=\[True\] level=\[Any\] perm=\[False\]") },
    @{ Name = 'the player reply reached the client'; Ok = ($botText -match "CMD-OK $markPattern") },
    @{ Name = 'the throwing handler answered with its type and message'; Ok = ($logText -match 'probe-cmd: InvalidOperationException: boom') },
    @{ Name = 'the exception left no command error'; Ok = ($logText -notmatch 'CMD-ERROR') },
    @{ Name = 'the actor origin ran the command as an actor with a null player'; Ok = ($text -match '(?m)^CMD name=\[probe_stand\] count=\[5\] word=\[np\] mark=\[np\] player=\[False\] actor=\[True\]') },
    @{ Name = 'the actor origin ran the flagged command'; Ok = ($text -match '(?m)^CMD-FLAG name=\[probe_stand\] mark=\[np\] player=\[False\]') },
    @{ Name = 'the flagged command replied to the player'; Ok = ($botText -match "FLAG-OK $markPattern") },
    @{ Name = 'a disposed command answered the tombstone once'; Ok = (([regex]::Matches($logText, 'probe-gone: unregistered')).Count -eq 1) },
    @{ Name = 'the disposed handler never ran'; Ok = ($text -notmatch '(?m)^GONE') },
    @{ Name = 'the player was refused the admin command'; Ok = ($botText -match '(?m)^ADMIN-DENIED') },
    @{ Name = 'the console passed the admin command'; Ok = ($text -match '(?m)^CMD-ADMIN name=\[Server\]') },
    @{ Name = 'join reached the plugin with a real view'; Ok = ($text -match "JOIN name=\[$BotName\] xuid=\[[^\]]*\] native=\[Player\]") },
    @{ Name = 'chat reached the plugin'; Ok = ($text -match "CHAT name=\[$BotName\] msg=\[rewrite-me-$markPattern\]") },
    @{ Name = 'the rewrite reached the carrier'; Ok = ($text -match [regex]::Escape("REWRITTEN to=[$rewrite]")) },
    @{ Name = 'the rewrite was read back natively'; Ok = ($text -match "READBACK=\[REWRITTEN rewrite-me-$markPattern\]") },
    @{ Name = 'the original broadcast reached the client once (0.11.16 hook)'; Ok = (([regex]::Matches($botText, '(?m)^TEXT "rewrite-me-' + $markPattern + '"')).Count -eq 1) },
    @{ Name = 'the cancel reached the carrier'; Ok = ($text -match "CANCELLED msg=\[cancel-me-$markPattern\]") },
    @{ Name = 'the cancel silenced the broadcast'; Ok = ($botText -match 'SILENCED ' -and $botText -notmatch "(?m)^TEXT .*cancel-me-$markPattern") },
    @{ Name = 'all six chats arrived'; Ok = ($chatCount -eq 6) },
    @{ Name = 'the released subscription never fired'; Ok = ($text -notmatch 'CHAT-DROPPED') },
    @{ Name = 'leave reached the plugin'; Ok = ($text -match "LEAVE name=\[$BotName\]") },
    @{ Name = 'the client asked for a form'; Ok = ($botText -match '(?m)^FORM-SAID') },
    @{ Name = 'the form request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[form\].*probe-form ' + $markPattern + '.* ours')) },
    @{ Name = 'the form carried the element order'; Ok = ($botText -match '(?m)^FORM-REQUEST .* kind=\[form\].* elements=\[header,label,divider,button,button\].* ours') },
    @{ Name = 'the client accepted the element order'; Ok = ($botText -match '(?m)^ELEMENTS-OK') },
    @{ Name = 'the form was served to the player'; Ok = ($text -match "FORM-SHOWN kind=\[probe-form\] name=\[$BotName\] mark=\[$markPattern\]") },
    @{ Name = 'the shown handle is live'; Ok = ($text -match "HANDLE-LIVE=\[True\] kind=\[probe-form\] mark=\[$markPattern\]") },
    @{ Name = 'the form does not support update'; Ok = ($text -match "SUPPORTS-UPDATE=\[False\] kind=\[probe-form\] mark=\[$markPattern\]") },
    @{ Name = 'the probe update was refused once'; Ok = ($updateRefused -eq 1) },
    @{ Name = 'no unexpected update packet reached the client'; Ok = ($botText -notmatch 'UPDATE-UNEXPECTED') },
    @{ Name = 'the clicked element mapped to the second button'; Ok = ($text -match "FORM-SUBMIT kind=\[probe-form\] index=\[1\] mark=\[$markPattern\]") },
    @{ Name = 'the form submit fired exactly once'; Ok = ($formSubmits -eq 1) },
    @{ Name = 'the form callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-form\] mark=\[$markPattern\]") },
    @{ Name = 'the message form request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[message\].*probe-message ' + $markPattern + '.* ours')) },
    @{ Name = 'the message form was served'; Ok = ($text -match "FORM-SHOWN kind=\[probe-message\] name=\[$BotName\] mark=\[$markPattern\]") },
    @{ Name = 'the message submit named Button2'; Ok = ($text -match "FORM-MESSAGE-SUBMIT button=\[Button2\] mark=\[$markPattern\]") },
    @{ Name = 'the message submit fired once'; Ok = ($messageSubmits -eq 1) },
    @{ Name = 'the message callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-message\] mark=\[$markPattern\]") },
    @{ Name = 'the modal request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[modal\].*probe-modal ' + $markPattern + '.* ours')) },
    @{ Name = 'the modal form was served'; Ok = ($text -match "FORM-SHOWN kind=\[probe-modal\] name=\[$BotName\] mark=\[$markPattern\]") },
    @{ Name = 'the modal submit named Upper'; Ok = ($text -match "FORM-MODAL-SUBMIT button=\[Upper\] mark=\[$markPattern\]") },
    @{ Name = 'the modal submit fired once'; Ok = ($modalSubmits -eq 1) },
    @{ Name = 'the modal callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-modal\] mark=\[$markPattern\]") },
    @{ Name = 'the cancel request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[cancel\].*probe-cancel ' + $markPattern + '.* ours')) },
    @{ Name = 'the cancel surfaced as close'; Ok = ($text -match "FORM-CLOSE kind=\[probe-cancel\] mark=\[$markPattern\]") },
    @{ Name = 'the cancel callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-cancel\] mark=\[$markPattern\]") },
    @{ Name = 'no form error'; Ok = ($text -notmatch 'FORM-ERROR') },
    @{ Name = 'no form step timed out'; Ok = ($botText -notmatch 'NO_.*_REQUEST') },
    @{ Name = 'the client answered every form'; Ok = ($botText -match '(?m)^FORMS_DONE') },
    @{ Name = 'server stop requested'; Ok = ($logText -match 'Server stop requested|Stopping server') },
    @{ Name = 'server stopped cleanly'; Ok = (-not $timedOut -and ($serverExit -eq 0 -or $logText -match 'Quit correctly')) },
    @{ Name = 'the shutdown reclaimed every plugin'; Ok = ($logText -notmatch 'reclamation verification|\u56de\u6536\u9a8c\u8bc1') }
)
$failed = $false
foreach ($check in $checks) {
    Write-Host ("{0}  {1}" -f $(if ($check.Ok) { 'PASS' } else { 'FAIL' }), $check.Name)
    if (-not $check.Ok) { $failed = $true }
}
foreach ($bad in @('Unhandled exception', 'Segmentation fault')) {
    if ($text -match $bad -or $logText -match $bad) {
        Write-Host "FAIL  the server died: $bad"
        $failed = $true
    }
}
if ($failed) {
    Write-Host "see $delivered and $log"
    exit 1
}

Write-Host "PASS  Endstone event delivery smoke; probe log at $delivered"
