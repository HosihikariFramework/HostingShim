<#
    Event-delivery smoke test for the LeviLamina carrier.

    Brings up a prepared server, loads a probe plugin that subscribes to the
    player events, connects a client so the carrier raises them, and checks that
    the plugin's handlers ran with a usable view.

    This covers what smoke-live.ps1 cannot: that script only proves registration
    and shutdown. Here the whole native path runs - the carrier's listener, the
    director, the view, the bus - and the assertions read the view's own members,
    so an empty view fails.

    The same run covers the flag projection and post-dispose dispatch: a flagged command must run
    from the player and not from `execute as`, and a registration disposed at once must answer
    `unregistered`.

    It also drives the UI adapter: the probe shows an element-bearing action form and re-sends
    it with an update; the bot answers only the update's own new form id with the second
    element button, then a message form, a modal form and a cancel, and the probe must log the
    element order, exactly one update, a dead handle in every callback, and the close.

    Prerequisites, all on the operator's side:
      - a server root with LeviLamina and the carrier already deployed;
      - `online-mode=false` and `allow-list=false` in server.properties, because
        the client connects offline;
      - `HOSIHIKARI_BOT_MODULES` pointing at the `node_modules` directory that
        holds bedrock-protocol (the bot joins `bedrock-protocol/index.js` onto
        it; the parent of node_modules is not enough).

    Usage: powershell -File smoke-delivery.ps1 -ServerRoot <server root>

    ASCII only: Windows PowerShell 5.1 reads a BOM-less script in the system
    codepage. The expected Chinese log lines are built from [char] codes.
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

$exe = if ($env:HOSIHIKARI_SMOKE_EXE) { $env:HOSIHIKARI_SMOKE_EXE } else { Join-Path $server 'bedrock_server_mod.exe' }
if (-not (Test-Path $exe)) { throw "no bedrock_server_mod.exe under $server" }

# The client has to get in without an Xbox identity, and nothing may filter it.
$properties = Get-Content (Join-Path $server 'server.properties') -Raw
foreach ($setting in 'online-mode=false', 'allow-list=false') {
    if (-not $properties.Contains($setting)) { throw "server.properties needs $setting for the delivery smoke" }
}

Write-Host '== building the probe =='
& dotnet build (Join-Path $probe 'Probe.csproj') -c Release -v q --nologo
if ($LASTEXITCODE -ne 0) { throw 'building the probe failed' }

# The scanned directory is server configuration, not a constant: a root whose
# PreLoaderConfig.json points modsPath elsewhere never sees a probe put in mods/.
$modsPath = 'mods'
$configFile = Join-Path $server 'PreLoaderConfig.json'
if (Test-Path $configFile) {
    $configText = Get-Content $configFile -Raw
    if ($configText -match '"modsPath"\s*:\s*"([^"]+)"') {
        $configured = $Matches[1].Trim('/\')
        if ($configured.StartsWith('./') -or $configured.StartsWith('.\')) {
            $configured = $configured.Substring(2)
        }
        if ($configured) { $modsPath = $configured }
    }
}
$package = Join-Path (Join-Path $server $modsPath) 'Probe'
if (Test-Path $package) { Remove-Item $package -Recurse -Force }
New-Item -ItemType Directory -Path $package | Out-Null
Copy-Item (Join-Path $probe 'bin\Release\net10.0\Probe.dll') $package
Copy-Item (Join-Path $probe 'manifest.json') $package
Copy-Item (Join-Path $probe 'hosihikari.json') $package

$dataDirectory = Join-Path $server 'data\hosihikari\Probe'
$delivered = Join-Path $dataDirectory 'delivered.txt'
if (Test-Path $delivered) { Remove-Item $delivered -Force }

$log = Join-Path $server 'smoke-delivery.log'
$exitFile = Join-Path $server 'smoke-delivery.exit'
Remove-Item $log, $exitFile -Force -ErrorAction SilentlyContinue

# The server reads commands from stdin; `ping` is the portable sleep. The bot is
# a separate process; the driver waits for the bot's exit file and then sends
# `stop`, so nothing here depends on a fixed schedule — $runSeconds is only the
# script-side margin for the shutdown that follows.
$bootSeconds = if ($env:HOSIHIKARI_SMOKE_DELAY) { [Math]::Max(1, [int]$env:HOSIHIKARI_SMOKE_DELAY) } else { 45 }
$runSeconds = if ($env:HOSIHIKARI_SMOKE_WATCH) { [Math]::Max(30, [int]$env:HOSIHIKARI_SMOKE_WATCH) } else { 75 }
$botOut = Join-Path $server 'smoke-delivery.bot.log'
$botExit = Join-Path $server 'smoke-delivery.bot.exit'
Remove-Item $botOut, $botExit -Force -ErrorAction SilentlyContinue
# cmd writes the exit code itself: Start-Process.ExitCode on a redirected node
# process is unreliable with the ESM loader. The files are declared here because
# the server driver waits for the exit file before it sends `stop`.
$driver = Join-Path $env:TEMP 'hosihikari-levilamina-delivery.cmd'
$lines = @(
    '@echo off'
    '('
    # The marker file is the readiness gate: a command sent before OnEnable
    # registers probe-cmd would fail even though the probe later enables fine.
    # The script kills the tree on its own deadline, so the wait needs none.
    '  powershell -NoProfile -Command "while (-not (Test-Path ''' + $delivered + ''') -or -not (Select-String -Path ''' + $delivered + ''' -SimpleMatch -Pattern ENABLED -Quiet)) { Start-Sleep -Milliseconds 250 }"'
    # A summon needs a player online and spawned or the spawn chunks are not
    # loaded and the server refuses it; the connection alone is too early.
    '  powershell -NoProfile -Command "while (-not (Select-String -Path ''' + $log + ''' -SimpleMatch -Pattern ''Player Spawned'' -Quiet)) { Start-Sleep -Milliseconds 250 }"'
    '  ping -n 2 127.0.0.1 >nul'
    # The counterexample to the player origin: a summoned non-player actor comes
    # in through the same path, so its Sender.Player must project to null.
    # Two targets are summoned on purpose, and `say hi` runs first: it carries no
    # managed code, so a crash there points at the vanilla wrapper and a crash on
    # the probe-cmd line points at the managed queue.
    # The nameTag comes right after the entity type; a position before it is a
    # syntax error, and quotes are not accepted either.
    '  echo kill @e[name=probe_stand]'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo summon armor_stand probe_stand ~ ~ ~'
    '  echo summon armor_stand probe_stand ~ ~ ~'
    '  ping -n 2 127.0.0.1 >nul'
    '  echo execute as @e[name=probe_stand] run say hi'
    '  echo execute as @e[name=probe_stand] run probe-cmd 5 np'
    # 已释放注册与 flag 投影：probe-gone 应答 tombstone；probe-flagged 在 execute as 里必须不跑
    #（ExecuteDisallowed），它的玩家直跑由 bot 负责。
    '  echo probe-gone'
    '  echo execute as @e[name=probe_stand] run probe-flagged np'
    '  echo probe-cmd 7 hello'
    '  ping -n 15 127.0.0.1 >nul'
    '  echo probe-cmd 7 hello'
    '  echo probe-cmd 8 boom'
    # 客户端只在收到表单请求后才应答、答完才退出；驱动等它的退出文件再停服。
    '  powershell -NoProfile -Command "while (-not (Test-Path ''' + $botExit + ''')) { Start-Sleep -Milliseconds 250 }"'
    '  ping -n 3 127.0.0.1 >nul'
    '  echo stop'
    ') | "' + $exe + '" > "' + $log + '" 2>&1'
    'set SERVER_EXIT=%ERRORLEVEL%'
    'echo %SERVER_EXIT% > "' + $exitFile + '"'
    'exit /b %SERVER_EXIT%'
)
Set-Content -Path $driver -Value $lines -Encoding ASCII

Write-Host '== starting the server =='
$run = Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', "`"$driver`"" `
    -WorkingDirectory $server -WindowStyle Hidden -PassThru

# Every throw below leaves the server up otherwise, and the next run then trips the
# "already running" guard. Kill it first on each failure path.
$stopRun = {
    if (-not $run.HasExited) { & taskkill /PID $run.Id /T /F 2>&1 | Out-Null }
    $run.WaitForExit(5000) | Out-Null
}

# Wait for the probe to report the gate open, then bring the client in.
# Subscriptions made in OnLoad are dropped until OnEnable opens the scope, so
# connecting before ENABLED would raise the events into a closed gate.
$probeDeadline = (Get-Date).AddSeconds($bootSeconds + 60)
while ((Get-Date) -lt $probeDeadline) {
    if ((Test-Path $delivered) -and (Get-Content $delivered -Raw) -match 'ENABLED') { break }
    if ($run.HasExited) { throw 'the server exited before the probe was enabled' }
    Start-Sleep -Milliseconds 500
}
if (-not ((Test-Path $delivered) -and (Get-Content $delivered -Raw) -match 'ENABLED')) {
    & $stopRun
    throw 'the probe never reported ENABLED'
}
Write-Host '== probe enabled; connecting the client =='

$env:BDS_PORT = if ($properties -match 'server-port=(\d+)') { $Matches[1] } else { '19182' }
$env:BDS_BOT_NAME = $BotName
# Unique per run: the two probe messages are matched by prefix, and a stale broadcast
# from an earlier run must not be able to satisfy them.
$mark = [guid]::NewGuid().ToString('N').Substring(0, 8)
$env:BDS_BOT_MARK = $mark
if (-not $env:HOSIHIKARI_BOT_MODULES) {
    & $stopRun
    throw 'set HOSIHIKARI_BOT_MODULES to the directory holding node_modules with bedrock-protocol'
}
$env:HOSIHIKARI_BOT_MODULES = (Resolve-Path $env:HOSIHIKARI_BOT_MODULES).Path
$botDriver = Join-Path $env:TEMP 'hosihikari-delivery-bot.cmd'
# The driver waits for the exit file; a throw before the bot exists must stop it first.
try {
    Set-Content -Path $botDriver -Encoding ASCII -Value @(
        '@echo off'
        '"' + (Get-Command node).Source + '" "' + (Join-Path $probe 'bot.mjs') + '" > "' + $botOut + '" 2>&1'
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

# Stop the server and wait for it. The driver sends `stop` on its own schedule,
# so this only has to outlast that plus the shutdown.
$deadline = (Get-Date).AddSeconds($runSeconds + 90)
while (-not $run.HasExited -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 250 }
$timedOut = -not $run.HasExited
if ($timedOut) {
    & taskkill /PID $run.Id /T /F 2>&1 | Out-Null
    $run.WaitForExit(5000) | Out-Null
}

$text = if (Test-Path $delivered) { Get-Content $delivered -Raw } else { '' }

# The driver records the exit code; without reading it a crashed server could still
# pass on the plugin's output alone.
$serverExit = $null
if (Test-Path $exitFile) {
    $parsed = 0
    if ([int]::TryParse((Get-Content $exitFile -Raw).Trim(), [ref]$parsed)) { $serverExit = $parsed }
}

# Name must equal the client's login name: an empty view or a garbage value both
# fail here. Xuid is empty under offline mode (no Xbox identity), so it is only
# required to be readable - pinned to empty so a future non-empty shows up as a
# change rather than a silent pass.
#
# The two write-backs are judged from the client, not the plugin: a plugin-side log
# alone would only prove the managed side saw its own change.
#
# LeviLamina re-sends the original packet after the hook, so a rewrite cannot ride
# the broadcast. The adapter sends the new text to the sender and cancels the packet,
# which leaves the line invisible to everyone else; only the sender is covered here.
$rewrite = "REWRITTEN rewrite-me-$mark"
$chatCount = ([regex]::Matches($text, "(?m)^CHAT name=\[$BotName\]")).Count
$botText = if (Test-Path $botOut) { Get-Content $botOut -Raw } else { '' }
# Only lines carrying this run's mark: the text event also carries system and
# translated messages, which would otherwise read as extra lines.
$clientTexts = ([regex]::Matches($botText, "(?m)^TEXT .*$([regex]::Escape($mark))")).Count
$initialId = ''
$idMatch = [regex]::Match($botText, '(?m)^FORM-REQUEST id=\[([^\]]+)\] kind=\[form\]')
if ($idMatch.Success) { $initialId = $idMatch.Groups[1].Value }
$updateId = ''
$updateMatch = [regex]::Match($botText, '(?m)^FORM-UPDATE-CONFIRMED old=\[[^\]]*\] new=\[([^\]]+)\]')
if ($updateMatch.Success) { $updateId = $updateMatch.Groups[1].Value }
$checks = @(
    @{ Name = 'probe was enabled'; Ok = ($text -match 'ENABLED') },
    @{ Name = 'join reached the plugin'; Ok = ($text -match "JOIN name=\[$BotName\]") },
    @{ Name = 'the view carries the real player'; Ok = ($text -match 'native=\[ServerPlayer\]') },
    @{ Name = 'xuid is readable (empty offline)'; Ok = ($text -match 'xuid=\[\]') },
    @{ Name = 'chat reached the plugin'; Ok = ($text -match "CHAT name=\[$BotName\] msg=\[rewrite-me-$mark\]") },
    @{ Name = 'the rewrite reached the carrier'; Ok = ($text -match [regex]::Escape("REWRITTEN to=[$rewrite]")) },
    @{ Name = 'the rewrite came back to the client'; Ok = ($botText -match 'SAW_REWRITE ') },
    @{ Name = 'the cancel reached the carrier'; Ok = ($text -match "CANCELLED msg=\[cancel-me-$mark\]") },
    @{ Name = 'the cancel silenced the broadcast'; Ok = ($botText -match 'SILENCED ') },
    @{ Name = 'the rewrite came back exactly once'; Ok = ($clientTexts -eq 1) },
    @{ Name = 'exactly two chats arrived'; Ok = ($chatCount -eq 2) },
    @{ Name = 'the released subscription never fired'; Ok = ($text -notmatch 'CHAT-DROPPED') },
    @{ Name = 'leave reached the plugin'; Ok = ($text -match "LEAVE name=\[$BotName\]") },
    @{ Name = 'the command ran'; Ok = ($text -match 'CMD name=\[Server\] count=\[7\] word=\[hello\] player=\[null\]') },
    @{ Name = 'the command arguments arrived with their types'; Ok = ($text -notmatch 'CMD-ERROR') },
    @{ Name = 'the reply reached the console'; Ok = ((Get-Content $log -Raw) -match 'CMD-OK') },
    @{ Name = 'the player origin carries the player'; Ok = ($text -match "CMD name=\[$BotName\] count=\[9\] word=\[$mark\] player=\[$BotName\]") },
    @{ Name = 'the reply came back to the player'; Ok = ($botText -match '(?m)^CMD-OUT "CMD-OK" ours') },
    @{ Name = 'a throwing handler printed an error'; Ok = ((Get-Content $log -Raw) -match 'probe-cmd: InvalidOperationException: boom') },
    @{ Name = 'a non-player actor origin yields no player'; Ok = ($text -match 'CMD name=\[probe_stand\] count=\[5\] word=\[np\] player=\[null\]') },
    @{ Name = 'the client sent the flagged command'; Ok = ($botText -match '(?m)^FLAG-COMMANDED') },
    @{ Name = 'the flagged command ran from the player'; Ok = ($text -match "CMD-FLAG name=\[$BotName\] player=\[$BotName\] mark=\[$mark\]") },
    @{ Name = 'the flagged reply came back to the player'; Ok = ($botText -match '(?m)^FLAG-OUT "FLAG-OK" ours') },
    @{ Name = 'ExecuteDisallowed kept the command out of execute as'; Ok = ($text -notmatch 'CMD-FLAG name=\[probe_stand\]') },
    @{ Name = 'a disposed registration answered unregistered'; Ok = ((Get-Content $log -Raw) -match 'probe-gone: unregistered') },
    @{ Name = 'the disposed handler never ran'; Ok = ($text -notmatch 'GONE name=') },
    @{ Name = 'the client asked for a form'; Ok = ($botText -match '(?m)^FORM-COMMANDED') },
    @{ Name = 'the form request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[form\].* title="probe-form ' + [regex]::Escape($mark) + '".* ours')) },
    @{ Name = 'the form carried the element order'; Ok = ($botText -match '(?m)^FORM-REQUEST .* kind=\[form\].* elements=\[header,label,divider,button,button\].* ours') },
    @{ Name = 'the client accepted the element order'; Ok = ($botText -match '(?m)^ELEMENTS-OK') },
    @{ Name = 'the form was served to the player'; Ok = ($text -match "FORM-SHOWN kind=\[probe-form\] name=\[$BotName\] mark=\[$mark\]") },
    @{ Name = 'the shown handle is live'; Ok = ($text -match "HANDLE-LIVE=\[True\] kind=\[probe-form\] mark=\[$mark\]") },
    @{ Name = 'the form supports update'; Ok = ($text -match "SUPPORTS-UPDATE=\[True\] kind=\[probe-form\] mark=\[$mark\]") },
    @{ Name = 'the probe issued exactly one update'; Ok = (([regex]::Matches($text, 'UPDATE-ISSUED kind=\[probe-form\]')).Count -eq 1 -and $text -notmatch 'UPDATE-SKIPPED') },
    @{ Name = 'the cancel form issued no update'; Ok = ($text -notmatch 'UPDATE-ISSUED kind=\[probe-cancel\]') },
    @{ Name = 'the update reached the client'; Ok = ($botText -match ('(?m)^FORM-UPDATE .* ours')) },
    @{ Name = 'the update carried a new form id'; Ok = ($botText -match '(?m)^FORM-UPDATE-CONFIRMED' -and $botText -notmatch 'UPDATE-SAME-ID') },
    @{ Name = 'the update id differs from the initial id'; Ok = ($initialId -ne '' -and $updateId -ne '' -and $initialId -ne $updateId) },
    @{ Name = 'the clicked button reached the plugin'; Ok = ($text -match "FORM-SUBMIT kind=\[probe-form\] index=\[1\] mark=\[$mark\]") },
    @{ Name = 'the submit fired exactly once'; Ok = (([regex]::Matches($text, 'FORM-SUBMIT ')).Count -eq 1) },
    @{ Name = 'the submit callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-form\] mark=\[$mark\]") },
    @{ Name = 'the message form was served'; Ok = ($text -match "FORM-SHOWN kind=\[probe-message\] name=\[$BotName\] mark=\[$mark\]") },
    @{ Name = 'the message submit named Button2'; Ok = ($text -match "FORM-MESSAGE-SUBMIT button=\[Button2\] mark=\[$mark\]") },
    @{ Name = 'the message submit fired once'; Ok = (([regex]::Matches($text, 'FORM-MESSAGE-SUBMIT ')).Count -eq 1) },
    @{ Name = 'the message callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-message\] mark=\[$mark\]") },
    @{ Name = 'the modal form was served'; Ok = ($text -match "FORM-SHOWN kind=\[probe-modal\] name=\[$BotName\] mark=\[$mark\]") },
    @{ Name = 'the modal submit named Upper'; Ok = ($text -match "FORM-MODAL-SUBMIT button=\[Upper\] mark=\[$mark\]") },
    @{ Name = 'the modal submit fired once'; Ok = (([regex]::Matches($text, 'FORM-MODAL-SUBMIT ')).Count -eq 1) },
    @{ Name = 'the modal callback saw the dead handle'; Ok = ($text -match "HANDLE-LIVE=\[False\] kind=\[probe-modal\] mark=\[$mark\]") },
    @{ Name = 'the client asked to cancel'; Ok = ($botText -match '(?m)^CANCEL-COMMANDED') },
    @{ Name = 'the cancel request reached the client'; Ok = ($botText -match ('(?m)^FORM-REQUEST .* kind=\[cancel\].* title="probe-cancel ' + [regex]::Escape($mark) + '".* ours')) },
    @{ Name = 'the cancel surfaced as close'; Ok = ($text -match "FORM-CLOSE kind=\[probe-cancel\] mark=\[$mark\]") },
    @{ Name = 'no form error'; Ok = ($text -notmatch 'FORM-ERROR') },
    @{ Name = 'the client answered every form'; Ok = ($botText -match '(?m)^FORMS_DONE') },
    @{ Name = 'server stopped'; Ok = (-not $timedOut -and $serverExit -eq 0) }
)
$failed = $false
foreach ($check in $checks) {
    Write-Host ("{0}  {1}" -f $(if ($check.Ok) { 'PASS' } else { 'FAIL' }), $check.Name)
    if (-not $check.Ok) { $failed = $true }
}
foreach ($bad in @('Unhandled exception', 'Segmentation fault')) {
    if ($text -match $bad -or ((Test-Path $log) -and (Get-Content $log -Raw) -match $bad)) {
        Write-Host "FAIL  the server died: $bad"
        $failed = $true
    }
}
if ($failed) {
    Write-Host "see $delivered and $log"
    exit 1
}

Write-Host "PASS  LeviLamina event delivery smoke; probe log at $delivered"
