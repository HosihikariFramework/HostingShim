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
foreach ($fixture in @('alpha', 'beta')) {
    if (-not (Test-Path (Join-Path $server "plugins/$fixture/hosihikari.json"))) {
        throw "fixture $fixture is not staged under plugins/"
    }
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

# 命令一律从控制台行内执行；execute as 那条换到非玩家 actor 来源。
function Send([string]$line) {
    $process.StandardInput.WriteLine($line)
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
Send 'tickingarea remove smoke_cmd'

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

Write-Host "PASS  self-hosted Windows live smoke; log at $log"
exit 0
