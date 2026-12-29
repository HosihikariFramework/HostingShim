# AGENTS.md

Native hosting layer for the Hosihikari Framework: locate hostfxr, start the CLR inside BDS, hand
control to the managed core, and provide the LeviLamina, Endstone, self-hosted Linux, and
self-hosted Windows carriers.

## Repository map

- `common/` — shared native hosting code.
- `carriers/levilamina/` — xmake carrier for LeviLamina.
- `carriers/endstone/` — CMake carrier for Endstone on Windows and Linux.
- `carriers/selfhosted-linux/` — CMake carrier and launcher for the self-hosted Linux server.
- `carriers/selfhosted-windows/` — CMake shim and the NativeAOT injecting launcher for the self-hosted Windows server.
- `carriers/selfhosted-management/` — managed component with the self-hosted operator command (`hosihikari`), and `build-payload.ps1`, which builds the Windows self-hosted payload (Bedrock adapter, extension contracts, component and Bedrock shim).
- `carriers/selfhosted-fixtures/` — the fixture plugins the self-hosted smokes stage (`alpha`, `beta`, `ui-probe`, `event-probe`, `async-hook-probe`).
- `verify/` — host-glue, host DLL, and injector checks for the native to managed hop.

## Build and verify

```powershell
carriers\levilamina\build.bat
carriers\endstone\build.bat
carriers\selfhosted-windows\build.bat
pwsh carriers\selfhosted-windows\smoke.ps1 -ServerRoot <server root>
cmake -S verify -B build -G "Visual Studio 18 2026" -A x64
cmake --build build --config Release
```

```bash
bash carriers/endstone/build.sh
bash carriers/selfhosted-linux/build.sh
bash carriers/endstone/smoke.sh <server root>
```

CI also has the manual `verify-live` and `verify-providers` workflows: the former downloads BDS and
the released archives (or builds from the checkout with its `source` input) and runs the live
smokes; the latter installs the released archives (and runs the Seiko install path) and checks the
loader layout. The local smokes need a server root.

`carriers\levilamina\smoke-delivery.ps1` covers what `smoke-live.ps1` cannot: the latter only
proves registration and shutdown, while this one drives a real client in and asserts the player
events reached a plugin with a usable view (`Name` equal to the login name, non-null native
object, empty `Xuid` offline), that a chat line arrives verbatim, and that the server exits 0.
It needs `online-mode=false` and `allow-list=false` in the server root, and a
`node_modules` holding `bedrock-protocol` passed as `HOSIHIKARI_BOT_MODULES`. The probe package
lives in `carriers/levilamina/delivery-probe/` and ships two manifests, `manifest.json` for
LeviLamina (routed by `type`) and `hosihikari.json` for the framework. Subscriptions made in
`OnLoad` are dropped until the scope opens at enable time, so the script waits for the probe to
report `ENABLED` before connecting anyone.
The same smoke covers the flag projection (`probe-flagged` runs from the player and not from
`execute as`) and post-dispose dispatch (`probe-gone` answers `unregistered`).
The UI adapter rides it too: the probe shows an element-bearing form and re-sends it with
`TryUpdate`; the bot never answers the initial id, only the update's own new id (second element
button), then a message form (`Button2`), a modal form (`Upper`) and a cancel. The probe must
log the element order, exactly one update, and a dead handle inside every callback, with no
`FORM-ERROR`.

`carriers\endstone\smoke-delivery.ps1` is the Endstone counterpart. It deploys
`carriers/endstone/delivery-probe/`, gates startup on the probe's readiness markers
(`EVENTS-READY`, `COMMANDS-READY`, `HOOK-READY`), drives a real
client through join, chat write-back, cancel-silence, leave and the same element/message/modal/
cancel chain, then requires a clean stop. The enable order here is inverted: the event publisher
attaches its listeners in the carrier's own enable, which may run after the probe's, so the probe
polls `EventExtension.IsAvailable` on the scheduler, `CommandExtension.IsAvailable` the same way,
and `HookExtension.IsAvailable` for `HOOK-READY`. The driver gates on `EVENTS-READY` and
`HOOK-READY`; the script waits for `ENABLED` plus all three readiness markers before connecting
the client. After the command legs the driver runs
`probe-hook`, `probe-hook-stats` and `probe-hook-stop`: the probe installs High(100)/Low(300)
detours on a Windows VirtualAlloc fixture page (`mov eax,7; 7 nops; ret`) and asserts chain
order `high,low`, the transformed result 120 (7 -> +5 -> x10), refusal of data/null targets
(`HOOK-REFUSE`), unchanged counters and restored result 7 after unhook, and no `HOOK-ERROR`.
The fixture relies on the Windows executable-page check, so elsewhere it logs `HOOK-SKIP`;
Linux still builds the hook engine and checks its exports. The command chain runs first, over
both origins: the driver runs console legs (typed arguments, one deliberately throwing run, the
`probe-gone` tombstone) and `execute as` actor legs, and the bot issues `command_request`
packets for the player legs (`probe-admin` must be refused for the player and pass on the
console). An actor-origin reply is a native no-op, so those legs are asserted on the probe log
only; the actor summon waits for the bot's `SPAWNED` line, re-runs at the player and leaves
it a beat, because the chunk is not loaded before it. Afterwards the client raises the rest through chat lines (`rewrite-me`, `cancel-me`,
`go-form`, `go-message`, `go-modal`, `go-cancel`) that the probe dispatches by prefix. Endstone
has no form update: exactly one `UPDATE-REFUSED` is expected and any
`server_settings_response` is an `UPDATE-UNEXPECTED`; every callback must still see a dead
handle. The bot is expected on the root's NetherNet transport: it pings first,
forwards the advertised transport and network id, and overrides the login protocol while keeping
the nearest data version. Endstone 0.11.16 exits `-1` on a clean stop, so `Quit correctly` is
accepted. `ENDSTONE_EXE`, `HOSIHIKARI_BOT_MODULES`, `online-mode=false` and `allow-list=false`
are prerequisites.

`carriers\selfhosted-linux\smoke.sh` and `carriers\selfhosted-windows\smoke.ps1` start the real
server through the launcher and stop it via stdin. The Windows script also drives the operator
command end to end (`list`, disable/enable round trip, dependent-blocked and loader-pinned unload,
reload, unload/load, unknown name and verb, and one `execute as` run); it needs `alpha`, `beta`,
`async-hook-probe` and `event-probe` staged under `plugins/`, and exercises a loader package when
one is present. Its UI legs need
`HOSIHIKARI_BOT_MODULES` (bedrock-protocol), the `ui-probe` fixture staged, and
`online-mode=false` plus `allow-list=false`; without the variable they print `SKIP ui`. The bot
drives `ui form|message|modal|cancel <mark>` over `command_request`, after one console leg that
must report `NO-PLAYER`. The probe must log the element order, one `UPDATE-REFUSED`, a dead
handle in every callback, `Button2`, `Upper` and a cancel close, with no `FORM-ERROR`. The
`event-probe` fixture is always staged: it logs `EVENTS-READY` once `EventExtension.IsAvailable`
turns true, and with `HOSIHIKARI_BOT_MODULES` set a second bot (`BDS_BOT_MODE=events`,
`BDS_BOT_NAME=EventBot`) checks the chat rewrite echo and cancelled-line silence; the probe log
(appended, never truncated) is slice-read from the offset before that bot connects and must show
JOIN, CHAT, REWRITTEN, CANCELLED and LEAVE in order for this run's mark, with no `EVENT-ERROR`.
Without the variable the event leg prints `SKIP event`; the self-hosted Windows workflow requires
the variable so the leg cannot silently disappear.

## Invariants

- All C++ is formatted with the repo's `.clang-format` (clang-format 23). Run
  `clang-format -i` over `common/`, `carriers/*/src/` and `verify/` before committing; CI rejects
  drift. Includes are not sorted: the order is whatever the file says, so `winsock2.h` before
  `windows.h` is the author's job. `.editorconfig` sets the whitespace rules the formatter does not
  cover, and CI checks them separately.
- Carrier native code builds as C++23. LeviLamina headers already use `std::to_underlying`; keep the
  CMake and xmake standards aligned. The self-hosted Windows launcher is a NativeAOT .NET project
  published by `build.bat` next to the shim.
- Release archives are tar+gzip files with the `.sei` extension and contain native files plus the
  carrier manifest (`hosihikari.json`). The managed core comes from the PluginManager release
  archive; carrier components and the service configurator are declared in the manifest and ship
  with the carrier.
- The Windows Endstone, LeviLamina and self-hosted archives also carry the projection payload: the
  managed shared layer, the carrier components, the service configurator, the binding shim and, on
  self-hosted, the operator command component, built in `release.yml` from the commits pinned in
  its `env`. Packaging copies exactly the assemblies the manifest declares and fails when one is
  missing, so the manifest and the payload cannot drift apart. `build.yml` runs the same payload
  loop on every pull request, because `release.yml` is tag-triggered and would otherwise uncover a
  stale pin only at release time. That loop has to build the binding shims, not just the managed
  assemblies: shims are native PE files and are absent from `sharedAssemblies`, so a manifest-only
  check passes without them. Its last step verifies them. On the self-hosted Windows manifest the
  adapter component is declared before the management component — components start in array order
  and the command extension only sees the adapter after its `Use` call. The Endstone Linux and
  self-hosted Linux archives still declare an empty `carrier` group until their platform shims
  are built in CI.
- Every release archive extracts at the server root: LeviLamina writes `mods/hosihikari/`,
  Endstone Windows writes `plugins/hosihikari.dll`, `plugins/hosihikari/hosihikari.json` and
  `nethost.dll`, Endstone Linux writes `plugins/hosihikari.so`,
  `plugins/hosihikari/hosihikari.json` and `plugins/libnethost.so`, self-hosted Linux writes
  `hosihikari-server` and `plugins/hosihikari/`, and self-hosted Windows writes
  `hosihikari-server.exe` and `plugins/hosihikari/`.
- The self-hosted Windows shim links nethost statically: the archive carries no `nethost.dll`.
- The hosting contract version is 4: `Start`/`StartUnderParent` take
  `{ const char* carrierDirectory; void* host; }` (FX-0065), the entry set carries
  `CarrierEnabled`, which a carrier calls from its own `onEnable` (FX-0067), and `Stop`, which the
  self-hosted shims call on normal process exit to stop carrier components and reclaim the
  manager accessor without unloading child plugins (FX-0069). Only the Endstone carrier calls
  `CarrierEnabled` today — it is the one whose enable order puts children first — but the version
  check is shared, so every carrier moves with it. Apply carrier-specific changes to every
  affected carrier. The self-hosted Windows shim registers the managed `Stop` call with the
  host's dynamic UCRT `_crt_atexit`; the Linux interposer wraps `main` and also registers
  `atexit` as a fallback.
- The managed core's file names, entry type, plugin entry table and the two callback blocks
  (`LogSink`, `RemovalSink`) live only in `common/dotnet.h`; carrier shims use them instead of
  declaring their own copies.
- The LeviLamina carrier loads operator messages from `mods/hosihikari/lang/*.json` through
  `ll::i18n`; `deploy.bat` and the release archive must carry all six catalogs.
- Do not commit build trees, downloaded SDKs, or server roots.
- Public default branches are protected. Work on a branch, open a pull request, and squash merge.

## Context

- Design decisions and terminology are kept by maintainers outside the public repositories; ask for
  the relevant decision when changing lifecycle or public API.
- [Documentation](https://hoshi.srcz.one/) — quick start and carrier setup.
