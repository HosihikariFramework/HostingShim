<#
    Live smoke test for the self-hosted Windows carrier.

    Usage: pwsh ./smoke.ps1 -ServerRoot <server root> [-DelaySeconds 60]

    starts through the launcher, drives the operator command through its whole
    verb set, then asks the server to stop and checks lifecycle and command
    answers. Fixtures alpha and beta must already sit under plugins/, and a
    loader package under plugins/ is exercised when present.
    ASCII only, like the carrier scripts: Windows PowerShell 5.1 reads a BOM-less
    script in the system codepage, and non-ASCII bytes corrupt the lines after them.
#>
param(
    [Parameter(Mandatory)][string]$ServerRoot,
    [int]$DelaySeconds = 60,
    [int]$CommandWaitMs = 1500
)

$ErrorActionPreference = 'Stop'
$server = (Resolve-Path $ServerRoot).Path
$launcher = Join-Path $server 'hosihikari-server.exe'
if (-not (Test-Path $launcher)) {
    throw "hosihikari-server.exe is missing in $server"
}
foreach ($fixture in @('alpha', 'beta', 'async-hook-probe', 'event-probe')) {
    if (-not (Test-Path (Join-Path $server "plugins/$fixture/hosihikari.json"))) {
        throw "fixture $fixture is not staged under plugins/"
    }
}

# UI 腿只在有 bot 模块时跑：没有就显式跳过（本机没装 bedrock-protocol 也能验其余部分）。
$botModules = $env:HOSIHIKARI_BOT_MODULES
$botScript = Join-Path $PSScriptRoot 'delivery-probe/bot.mjs'
$uiMark = 'ui' + (Get-Random -Maximum 999999)
$eventMark = 'ev' + (Get-Random -Maximum 999999)
$probeData = Join-Path $server 'data/hosihikari/ui-probe/ui-probe.txt'
$asyncProbeData = Join-Path $server 'data/hosihikari/async-hook-probe/async-hook-probe.txt'
$eventProbeData = Join-Path $server 'data/hosihikari/event-probe/event-probe.txt'
$bot = $null
$botOut = $null
$botErr = $null
$eventBot = $null
$eventBotOut = $null
$eventBotErr = $null
$eventLogOffset = 0
$serverPort = '19182'
if ($botModules) {
    if (-not (Test-Path $botScript)) { throw "the UI bot is missing at $botScript" }
    if (-not (Get-Command node -ErrorAction SilentlyContinue)) { throw 'node is not on PATH' }
    if (-not (Test-Path (Join-Path $server 'plugins/ui-probe/hosihikari.json'))) {
        throw 'the ui-probe fixture is not staged under plugins/'
    }
    # 联机鉴权会把离线 bot 挡在登录前；allow-list 同理。
    $props = Get-Content -Raw (Join-Path $server 'server.properties')
    if ($props -notmatch '(?m)^online-mode=false\s*$') { throw 'online-mode=false is required for the UI legs' }
    if ($props -notmatch '(?m)^allow-list=false\s*$') { throw 'allow-list=false is required for the UI legs' }
    $portMatch = [regex]::Match($props, '(?m)^server-port=(\d+)')
    if ($portMatch.Success) { $serverPort = $portMatch.Groups[1].Value }
} else {
    Write-Host 'SKIP ui (HOSIHIKARI_BOT_MODULES is not set)'
}

# 装好的 loader 包（有就验 pinned 拒绝；没有就跳过那一条）。
$loader = Get-ChildItem (Join-Path $server 'plugins') -Directory -ErrorAction SilentlyContinue |
    ForEach-Object {
        $manifest = Join-Path $_.FullName 'hosihikari.json'
        if (Test-Path $manifest) {
            $parsed = Get-Content -Raw $manifest | ConvertFrom-Json
            if ($parsed.kind -eq 'loader') { $parsed.name }
        }
    } | Select-Object -First 1

$running = Get-Process -Name 'bedrock_server' -ErrorAction SilentlyContinue
if ($running) {
    throw 'a server is already running; stop it first'
}

$log = Join-Path $server 'smoke-selfhosted.log'

$startInfo = [System.Diagnostics.ProcessStartInfo]::new()
$startInfo.FileName = $launcher
$startInfo.WorkingDirectory = $server
$startInfo.UseShellExecute = $false
$startInfo.RedirectStandardInput = $true
$startInfo.RedirectStandardOutput = $true
$startInfo.RedirectStandardError = $true
$startInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
$startInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8

$process = [System.Diagnostics.Process]::new()
$process.StartInfo = $startInfo
[void]$process.Start()

$stdout = $process.StandardOutput.ReadToEndAsync()
$stderr = $process.StandardError.ReadToEndAsync()

Start-Sleep -Seconds $DelaySeconds

# 探针的就绪行在启用后由轮询写出；UI 两行都到齐才让 bot 连入。
$probeReady = -not $botModules
if ($botModules) {
    for ($attempt = 0; $attempt -lt 30; $attempt++) {
        if (Test-Path $probeData) {
            $ready = Get-Content -Raw $probeData
            if ($ready -match 'UI-READY' -and $ready -match 'COMMANDS-READY') {
                $probeReady = $true
                break
            }
        }
        Start-Sleep -Seconds 1
    }
}
# The event probe polls the capability and writes EVENTS-READY once the hooks are attached.
$eventsReady = $false
for ($attempt = 0; $attempt -lt 30; $attempt++) {
    if (Test-Path $eventProbeData) {
        $eventReady = Get-Content -Raw -Encoding UTF8 $eventProbeData
        if ($eventReady -match 'EVENTS-READY') {
            $eventsReady = $true
            break
        }
    }
    Start-Sleep -Seconds 1
}

function Read-Appended([string]$path, [long]$offset) {
    if (-not (Test-Path $path)) { return '' }
    $bytes = [System.IO.File]::ReadAllBytes($path)
    if ($offset -ge $bytes.Length) { return '' }
    return [System.Text.Encoding]::UTF8.GetString($bytes, [int]$offset, [int]($bytes.Length - $offset))
}

# 命令一律从控制台行内执行；execute as 那条换到非玩家 actor 来源。
function Send([string]$line) {
    try {
        $process.StandardInput.WriteLine($line)
    } catch {
        Write-Host ("DEBUG launcher-exited=" + $process.HasExited)
        if ($process.HasExited) { Write-Host ("DEBUG exit-code=" + $process.ExitCode) }
        Write-Host 'DEBUG stdout-tail:'
        Write-Host ($stdout.Result -split "`n" | Select-Object -Last 25 | Out-String)
        Write-Host 'DEBUG stderr-tail:'
        Write-Host ($stderr.Result -split "`n" | Select-Object -Last 25 | Out-String)
        throw
    }
    Start-Sleep -Milliseconds $CommandWaitMs
}

Send 'hosihikari list'
Send 'hosihikari disable alpha'
Send 'hosihikari list'
Send 'hosihikari enable alpha'
Send 'hosihikari unload alpha'
if ($loader) { Send "hosihikari unload $loader" }
Send 'hosihikari unload beta'
Send 'hosihikari reload alpha'
Send 'hosihikari unload alpha'
Send 'hosihikari load alpha'
Send 'hosihikari list'
Send 'hosihikari enable alpha'
Send 'hosihikari enable nope'
Send 'hosihikari wat'
Send 'tickingarea add 0 0 0 16 16 16 smoke_cmd'
Start-Sleep -Seconds 8
# 新区块生成快慢不定：召唤失败逐次重试，打中即可（断言只看成功行）。
for ($attempt = 0; $attempt -lt 10; $attempt++) {
    Send 'summon armor_stand probe_stand 8 64 8'
    Start-Sleep -Seconds 2
}
Send 'execute as @e[name=probe_stand] run hosihikari list'

# UI 腿：控制台来源先验 NO-PLAYER，随后 bot 以玩家来源跑完整表单链。
if ($botModules -and $probeReady) {
    Send "ui form noplayer-$uiMark"
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        if ((Test-Path $probeData) -and ((Get-Content -Raw $probeData) -match "NO-PLAYER kind=\[form\] mark=\[noplayer-$uiMark\]")) {
            break
        }
        Start-Sleep -Seconds 1
    }
    $botLog = Join-Path $server 'ui-bot.log'
    $botInfo = [System.Diagnostics.ProcessStartInfo]::new('node')
    $botInfo.ArgumentList.Add($botScript)
    $botInfo.WorkingDirectory = $server
    $botInfo.UseShellExecute = $false
    $botInfo.RedirectStandardOutput = $true
    $botInfo.RedirectStandardError = $true
    $botInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $botInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $botInfo.Environment['HOSIHIKARI_BOT_MODULES'] = $botModules
    $botInfo.Environment['BDS_BOT_MARK'] = $uiMark
    $botInfo.Environment['BDS_BOT_NAME'] = 'UiBot'
    $botInfo.Environment['BDS_PORT'] = $serverPort
    $bot = [System.Diagnostics.Process]::Start($botInfo)
    $botOut = $bot.StandardOutput.ReadToEndAsync()
    $botErr = $bot.StandardError.ReadToEndAsync()
    if (-not $bot.WaitForExit(150000)) {
        $bot.Kill()
        throw 'the UI bot did not finish within 150 seconds'
    }
    Set-Content -Path $botLog -Value ($botOut.Result + $botErr.Result) -Encoding utf8
}
Send 'tickingarea remove smoke_cmd'

# Event leg: the event-probe must be staged and ready; the bot runs after the UI leg with its
# own mark and name, and the probe log is slice-read from the offset before this bot connected
# (the probe log appends across runs).
if ($botModules) {
    if (-not $eventsReady) { throw 'the event-probe never reported ready' }
    $eventLogOffset = if (Test-Path $eventProbeData) { (Get-Item $eventProbeData).Length } else { 0 }
    $eventBotLog = Join-Path $server 'event-bot.log'
    $eventInfo = [System.Diagnostics.ProcessStartInfo]::new('node')
    $eventInfo.ArgumentList.Add($botScript)
    $eventInfo.WorkingDirectory = $server
    $eventInfo.UseShellExecute = $false
    $eventInfo.RedirectStandardOutput = $true
    $eventInfo.RedirectStandardError = $true
    $eventInfo.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $eventInfo.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $eventInfo.Environment['HOSIHIKARI_BOT_MODULES'] = $botModules
    $eventInfo.Environment['BDS_BOT_MODE'] = 'events'
    $eventInfo.Environment['BDS_BOT_MARK'] = $eventMark
    $eventInfo.Environment['BDS_BOT_NAME'] = 'EventBot'
    $eventInfo.Environment['BDS_PORT'] = $serverPort
    $eventBot = [System.Diagnostics.Process]::Start($eventInfo)
    $eventBotOut = $eventBot.StandardOutput.ReadToEndAsync()
    $eventBotErr = $eventBot.StandardError.ReadToEndAsync()
    if (-not $eventBot.WaitForExit(90000)) {
        $eventBot.Kill()
        throw 'the event bot did not finish within 90 seconds'
    }
    Set-Content -Path $eventBotLog -Value ($eventBotOut.Result + $eventBotErr.Result) -Encoding utf8
    for ($attempt = 0; $attempt -lt 15; $attempt++) {
        if ((Read-Appended $eventProbeData $eventLogOffset) -match 'LEAVE name=\[EventBot\]') { break }
        Start-Sleep -Seconds 1
    }
} else {
    Write-Host 'SKIP event (HOSIHIKARI_BOT_MODULES is not set)'
}

# Async/Hook 腿：探针自己轮询两个能力就绪后才注册命令。
$asyncMark = 'ah' + (Get-Random -Maximum 999999)
function Wait-Probe([string]$pattern, [int]$seconds = 20) {
    for ($attempt = 0; $attempt -lt $seconds; ++$attempt) {
        if ((Test-Path $asyncProbeData) -and ((Get-Content -Raw -Encoding UTF8 $asyncProbeData) -match $pattern)) {
            return $true
        }
        Start-Sleep -Seconds 1
    }
    return $false
}
if (-not (Wait-Probe 'ASYNC-READY' 30)) { throw 'the async-hook probe never reported ready' }
Send "probe-async $asyncMark"
if (-not (Wait-Probe "ASYNC-DONE mark=\[$asyncMark\]" 30)) { throw 'the async assertions did not finish' }
Send "probe-hook $asyncMark"
if (-not (Wait-Probe 'HOOK-HIT high' 20)) { throw 'the tick detours never fired' }
Send "probe-hook-stats $asyncMark"
Start-Sleep -Milliseconds 800
Send "probe-hook-stats $asyncMark"
Start-Sleep -Seconds 2
Send "probe-hook-stats $asyncMark"
Start-Sleep -Milliseconds 500
Send "probe-hook-stop $asyncMark"
if (-not (Wait-Probe 'HOOK-STOPPED' 15)) { throw 'the detours did not stop' }
Start-Sleep -Milliseconds 500
Send "probe-hook-stats $asyncMark"
Start-Sleep -Seconds 3
Send "probe-hook-stats $asyncMark"

$process.StandardInput.WriteLine('stop')
$process.StandardInput.Close()

if (-not $process.WaitForExit(180000)) {
    $process.Kill()
    throw 'the server did not stop within three minutes'
}

$text = $stdout.Result + $stderr.Result
Set-Content -Path $log -Value $text -Encoding utf8

function Fail([string]$message) {
    Write-Host "FAIL  $message"
    Write-Host "see $log"
    Get-Content $log -Tail 120
    exit 1
}

# Phrases are spelled in code points: the file is ASCII, so powershell 5.1 reads it in any codepage.
$loadedZh = -join ([char]0x5DF2, [char]0x52A0, [char]0x8F7D)
$loadedFr = -join ([char]0x0043, [char]0x0068, [char]0x0061, [char]0x0072, [char]0x0067, [char]0x00E9)
$loadedRu = -join ([char]0x0417, [char]0x0430, [char]0x0433, [char]0x0440, [char]0x0443, [char]0x0436, [char]0x0435, [char]0x043D, [char]0x043E)
$loadedAr = -join ([char]0x062A, [char]0x0645, [char]0x0020, [char]0x062A, [char]0x062D, [char]0x0645, [char]0x064A, [char]0x0644)
$failedZh = -join ([char]0x5931, [char]0x8D25)
if ($text -notmatch ($loadedZh + '|Loaded \d+ plugin|' + $loadedFr + ' \d+|' + $loadedRu + '|Cargados \d+|' + $loadedAr)) { Fail 'core did not scan plugins/' }
if ($text -notmatch 'Starting Server') { Fail 'server did not start' }
if ($text -match ('\[hosihikari\] ' + $failedZh)) { Fail 'the launcher or shim reported a failure' }
if ($text -match 'Unhandled exception') { Fail 'the server died' }
if ($text -notmatch 'Quit correctly') { Fail 'server did not stop cleanly' }
$stoppedZh = -join ([char]0x8F7D, [char]0x4F53, [char]0x7EC4, [char]0x4EF6, [char]0x5DF2, [char]0x505C, [char]0x6B62)
if ($text -notmatch ('Carrier components stopped|' + $stoppedZh)) { Fail 'carrier components were not stopped on exit' }

if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?alpha 1\.0\.0 Loaded enabled plugin') { Fail 'list did not show alpha enabled' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?beta 1\.0\.0 Loaded enabled plugin') { Fail 'list did not show beta enabled' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: disable alpha') { Fail 'disable alpha was not ok' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?alpha 1\.0\.0 Loaded disabled plugin') { Fail 'list did not show alpha disabled' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: enable alpha') { Fail 'enable alpha was not ok' }
if ($text -notmatch 'required by: beta') { Fail 'unload alpha was not blocked by beta' }
if ($loader -and $text -notmatch 'loader is pinned until restart') { Fail 'unload of the loader was not refused as pinned' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: unload beta') { Fail 'unload beta was not ok' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: reload alpha') { Fail 'reload alpha was not ok' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: unload alpha') { Fail 'unload alpha was not ok' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?ok: load alpha') { Fail 'load alpha was not ok' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?alpha 1\.0\.0 Loaded disabled plugin') { Fail 'load did not leave alpha disabled' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?enable nope: not loaded') { Fail 'unknown name was not reported as not loaded' }
if ($text -notmatch '(?m)^(?:\[\d{4}-\d\d-\d\d [\d:]+ (?:INFO|WARN|ERROR)\] )?usage: hosihikari <list') { Fail 'unknown verb did not print usage' }
if ($text -notmatch '(?s)Object successfully summoned.*?alpha 1\.0\.0 Loaded enabled plugin') {
    Fail 'execute as did not run the command (no list output after the summon)'
}

if ($botModules) {
    if (-not $probeReady) { Fail 'the ui-probe never reported ready' }
    $probeText = if (Test-Path $probeData) { Get-Content -Raw $probeData } else { '' }
    $botText = if ($bot) { $botOut.Result + $botErr.Result } else { '' }
    if ($bot -and $bot.ExitCode -ne 0) { Fail "the UI bot exited $($bot.ExitCode); see ui-bot.log" }
    if ($botText -notmatch 'FORMS_DONE') { Fail 'the UI bot did not finish the form chain' }
    if ($probeText -notmatch "NO-PLAYER kind=\[form\] mark=\[noplayer-$uiMark\]") { Fail 'the console leg did not report NO-PLAYER' }
    if ($probeText -notmatch "FORM-SHOWN kind=\[probe-form\] name=\[UiBot\] mark=\[$uiMark\]") { Fail 'the action form was not shown to the bot' }
    if ($probeText -notmatch "SUPPORTS-UPDATE=\[False\] kind=\[probe-form\] mark=\[$uiMark\]") { Fail 'the action handle claims update support' }
    if ($probeText -notmatch "UPDATE-REFUSED kind=\[probe-form\] mark=\[$uiMark\]") { Fail 'the action update was not refused' }
    if ($probeText -notmatch "FORM-SUBMIT kind=\[probe-form\] index=\[1\] mark=\[$uiMark\]") { Fail 'the action submit did not map to the second button' }
    if ($probeText -notmatch "HANDLE-LIVE=\[False\] kind=\[probe-form\] mark=\[$uiMark\]") { Fail 'the action callback did not see a dead handle' }
    if ($probeText -notmatch "FORM-MESSAGE-SUBMIT button=\[Button2\] mark=\[$uiMark\]") { Fail 'the message submit did not invert onto Button2' }
    if ($probeText -notmatch "HANDLE-LIVE=\[False\] kind=\[probe-message\] mark=\[$uiMark\]") { Fail 'the message callback did not see a dead handle' }
    if ($probeText -notmatch "FORM-MODAL-SUBMIT button=\[Upper\] mark=\[$uiMark\]") { Fail 'the modal submit did not invert onto Upper' }
    if ($probeText -notmatch "FORM-CLOSE kind=\[probe-cancel\] mark=\[$uiMark\]") { Fail 'cancel did not reach the close handler' }
    if ($probeText -match 'FORM-ERROR') { Fail 'the probe logged FORM-ERROR' }
    if ($text -match 'FORM-ERROR') { Fail 'FORM-ERROR reached the console' }
}

# Async/Hook 腿的断言：异步回调落在服务器线程、上下文已装、故障透传；detour 按优先级
# 先 High 后 Low、在服务器线程、计数随 tick 上升，摘钩后冻结且句柄已死。
$asyncText = if (Test-Path $asyncProbeData) { Get-Content -Raw -Encoding UTF8 $asyncProbeData } else { '' }
foreach ($line in @(
    "ASYNC-POSTS ok=\[True\] mark=\[$asyncMark\]",
    "ASYNC-FAULT ok=\[True\] mark=\[$asyncMark\]",
    "ASYNC-AWAIT ok=\[True\] mark=\[$asyncMark\]",
    "ASYNC-CONTEXT ok=\[True\] mark=\[$asyncMark\]",
    "ASYNC-DONE mark=\[$asyncMark\]")) {
    if ($asyncText -notmatch $line) { Fail "the async leg is missing $line" }
}
$highIndex = $asyncText.IndexOf('HOOK-HIT high')
$lowIndex = $asyncText.IndexOf('HOOK-HIT low')
if ($highIndex -lt 0 -or $lowIndex -lt 0 -or $highIndex -gt $lowIndex) {
    Fail 'the High detour did not run before the Low one'
}
if ($asyncText -notmatch 'HOOK-HIT high same-thread=\[True\]') { Fail 'the detour did not run on the server thread' }
$stats = [regex]::Matches($asyncText, "HOOK-STATS high=\[(\d+)\] low=\[(\d+)\].*?mark=\[$asyncMark\]")
if ($stats.Count -lt 5) { Fail "expected five stats reports, saw $($stats.Count)" }
$first = [int]$stats[0].Groups[1].Value
$second = [int]$stats[1].Groups[1].Value
$third = [int]$stats[2].Groups[1].Value
$frozen = [int]$stats[3].Groups[1].Value
$later = [int]$stats[4].Groups[1].Value
if ($first -le 0 -or $second -le $first -or $third -le $second) { Fail 'the detour counter did not rise while installed' }
if ($frozen -ne $later) { Fail "the detour still ran after stop ($frozen then $later)" }
if ($asyncText -notmatch 'HOOK-STOPPED high=\[False\] low=\[False\]') { Fail 'the detours were not reported disposed' }
if ($asyncText -notmatch 'installed=\[False\] installed=\[False\]') { Fail 'a stopped detour still reports installed' }
if ($asyncText -match 'PROBE-ERROR') { Fail 'the async-hook probe logged PROBE-ERROR' }
if ($text -match 'PROBE-ERROR') { Fail 'PROBE-ERROR reached the console' }

# Event leg assertions: EVENTS-READY, the bot saw the rewrite and not the cancelled line, and
# the probe logged JOIN -> CHAT -> REWRITTEN/CANCELLED -> LEAVE for this run's EventBot.
if (-not $eventsReady) { Fail 'the event-probe never reported ready' }
$eventText = if (Test-Path $eventProbeData) { Get-Content -Raw -Encoding UTF8 $eventProbeData } else { '' }
if ($eventText -match 'EVENT-ERROR') { Fail 'the event-probe logged EVENT-ERROR' }
if ($text -match 'EVENT-ERROR') { Fail 'EVENT-ERROR reached the console' }
if ($botModules) {
    $eventBotText = if ($eventBot) { $eventBotOut.Result + $eventBotErr.Result } else { '' }
    if ($eventBot -and $eventBot.ExitCode -ne 0) { Fail "the event bot exited $($eventBot.ExitCode); see event-bot.log" }
    if ($eventBotText -notmatch 'EVENTS_DONE rewriteEcho=\[True\] cancelSilent=\[True\]') {
        Fail 'the event bot did not see the rewrite and a silent cancel'
    }
    $eventRunText = Read-Appended $eventProbeData $eventLogOffset
    if ($eventRunText -notmatch 'JOIN name=\[EventBot\] xuid=\[[^\]]*\] native=\[True\]') {
        Fail 'the event probe did not log the join with a native player'
    }
    if ($eventRunText -notmatch "CHAT name=\[EventBot\] msg=\[rewrite-me-$eventMark\]") {
        Fail 'the event probe did not log the rewritten chat'
    }
    if ($eventRunText -notmatch "REWRITTEN to=\[REWRITTEN rewrite-me-$eventMark\]") {
        Fail 'the chat rewrite was not written back'
    }
    if ($eventRunText -notmatch "CANCELLED msg=\[cancel-me-$eventMark\]") {
        Fail 'the cancelled chat was not logged'
    }
    if ($eventRunText -notmatch 'LEAVE name=\[EventBot\]') {
        Fail 'the event probe did not log the leave'
    }
    $eventJoinIndex = $eventRunText.IndexOf('JOIN name=[EventBot]')
    $eventChatIndex = $eventRunText.IndexOf("CHAT name=[EventBot] msg=[rewrite-me-$eventMark]")
    $eventCancelIndex = $eventRunText.IndexOf("CANCELLED msg=[cancel-me-$eventMark]")
    $eventLeaveIndex = $eventRunText.IndexOf('LEAVE name=[EventBot]')
    if ($eventJoinIndex -lt 0 -or $eventChatIndex -le $eventJoinIndex -or $eventCancelIndex -le $eventChatIndex -or $eventLeaveIndex -le $eventCancelIndex) {
        Fail 'the event probe did not log JOIN -> CHAT -> CANCELLED -> LEAVE in order'
    }
}

Write-Host "PASS  self-hosted Windows live smoke; log at $log"
exit 0
