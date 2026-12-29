# HostingShim

[English](README.md) | [简体中文](README.zh_hans.md)

The **native layer** of the Hosihikari framework, named **HostingShim** (the CLR hosting shim): it
hosts the CLR inside the BDS process and then hands control to the core,
[`PluginManager`](https://github.com/HosihikariFramework/PluginManager).

It does four things: locate hostfxr, initialise the runtime from the core's `runtimeconfig.json`,
load the core assembly, and fetch the managed entry point. Everything else — discovery,
dependencies, isolation, lifecycle — happens on the managed side. It does not project carrier
APIs; that side is **BindingShim**, produced outside this repository (FX-0021).

## What is in this repository

| | |
|---|---|
| `common/` | The startup sequence — **carrier-independent**; every carrier target compiles this same code |
| `carriers/` | The carrier targets: `levilamina/` (xmake), `endstone/` (CMake, Windows and Linux), `selfhosted-linux/` (CMake), and `selfhosted-windows/` (CMake shim plus a NativeAOT launcher), plus `selfhosted-management/` (self-hosted operator command and payload builder) and `selfhosted-fixtures/` (live-smoke fixture plugins) |
| `verify/` | Programs and scaffolding that prove the native → managed hop |

nethost headers and libraries are **fetched by version from NuGet**, never committed — both the
carriers and `verify/` download their own copy at build time.

## Running it

### Carrier: LeviLamina

```
carriers\levilamina\build.bat
carriers\levilamina\deploy.bat <server root>
```

`build.bat` finds vcvars through `vswhere` and puts clang-cl on the path. On networks that need a
proxy, set `https_proxy` first — the script leaves that to the caller. The artifact and its manifest
are placed in `bin/hosihikari/` by the upstream `@levibuildscript/modpacker` rule; `deploy.bat` then
copies them, `nethost.dll` and the managed core (unless `shim-only`) into `mods/hosihikari/`; a
release install leaves the core archive in `plugins/hosihikari/`, which the carrier falls back to.

A full live pass — start the server, drive `show`/`disable`/`enable`/`unload`/`load`, then check the
log:

```
powershell -File carriers\levilamina\smoke.ps1 -ServerRoot <server root>
```

It first runs the managed assertion host (which also produces the plugin packages), so a sibling
`PluginManager` checkout is required. It needs a server with LeviLamina already
installed, and it **will not kill somebody else's server** — if one is already running it stops
with an error.

The Endstone carrier has its own live pass. It starts the server through the Endstone CLI, which
injects the runtime into the vanilla `bedrock_server.exe`; the CLI and Node must be available:

```
powershell -File carriers\endstone\smoke.ps1 -ServerRoot <Endstone server root>
```

It stages the loader package and two Node plugins, drives `plugins` / `endstone:disable` /
`endstone:enable` / `stop`, and checks the plugin files, the crash fault and the carrier's removal
warning. The CLI is taken from `ENDSTONE_EXE`, then looked up at
`%TEMP%\endstone-venv\Scripts\endstone.exe`, then on PATH.

A shorter carrier-only pass runs against an already installed release archive, without staging
loaders or plugins:

```
powershell -File carriers\endstone\smoke-live.ps1 -ServerRoot <server root>
bash carriers/endstone/smoke.sh <server root>
```

The Linux script uses `ENDSTONE_EXE` or `endstone` on PATH. Both assert that the CLR comes up, the
carrier takes over, the parent enables it, and the server stops cleanly.

### Carrier: Endstone

Windows:

```
carriers\endstone\build.bat
carriers\endstone\deploy.bat <folder containing bedrock_server.exe>
endstone -s <folder containing bedrock_server.exe>
```

Linux:

```
bash carriers/endstone/build.sh
bash carriers/endstone/deploy.sh <folder containing bedrock_server>
endstone -s <folder containing bedrock_server>
```

`build.sh` needs CMake and a C++23 compiler (Clang and libc++ on Linux, because the SDK forces
`-stdlib=libc++`); the SDK and nlohmann/json are shallow-cloned by CMake, and nethost is fetched
from nuget.org. `deploy.sh` copies the plugin, `libnethost.so` and the
managed core; the plugin is linked with `$ORIGIN`, so `libnethost.so` sits beside it.

Three structural differences from the LeviLamina carrier, all dictated by the parent:

- **Plugins are loaded by file**, so the carrier itself is a single `plugins/hosihikari.dll` (or
  `plugins/hosihikari.so`); the managed core still lives in `plugins/hosihikari/` (the data folder
  the parent assigns by plugin name). Our packages are directories, so the loader overrides
  `loadPlugins`.
- **The nethost library must be resolvable**: on Windows `nethost.dll` sits next to
  `bedrock_server.exe`, because Endstone loads plugins with a plain `LoadLibrary` and resolves
  dependencies from the application directory. On Linux `libnethost.so` sits next to the plugin and
  is found through `$ORIGIN`. The LeviLamina carrier has no such problem because that parent adds
  the mod directory to `PATH`.
- **Plugin names are normalised**: Endstone accepts `^[a-z0-9_]+$` and forbids a leading `endstone`,
  so `Bar` appears to the parent as `bar` while the managed side still tracks it by its manifest
  name.

### Carrier: self-hosted Linux

```
bash carriers/selfhosted-linux/build.sh
bash carriers/selfhosted-linux/deploy.sh <folder containing bedrock_server>
./hosihikari-server
```

`hosihikari-server` preloads `plugins/hosihikari/libhosihikari.so` with `LD_PRELOAD`. The shim
intercepts `__libc_start_main`, starts the CLR and the core before BDS' `main`, and the core scans
`plugins/` itself (FX-0005 / 0013 / 0018). The launcher `cd`s to the server folder, so the core's
relative paths land on the right server root; it needs the .NET 10 runtime installed.

The self-hosted target is BDS 1.21.3: the container itself is BDS-version-agnostic, but the
capability surface (星光) stops there (FX-0001).

There is no runtime enable/disable under this carrier (FX-0020): plugins load before the server's
`main` and stay loaded until the process ends. Source plugins work here too — install the loader
package (for example `github.com/HosihikariFramework/CSharpLoader`) alongside the carrier, exactly as
under a parent. A carrier-only live pass:

```
bash carriers/selfhosted-linux/smoke.sh <folder containing bedrock_server>
```

### Carrier: self-hosted Windows

```
carriers\selfhosted-windows\build.bat
pwsh carriers\selfhosted-windows\deploy.ps1 -ServerRoot <server root>
hosihikari-server.exe
```

`hosihikari-server.exe` starts `bedrock_server.exe` suspended, injects
`plugins/hosihikari/hosihikari.dll`, calls its exported entry, and resumes the server. The CLR starts
in that call, outside the loader lock (FX-0016); the launcher is the answer to "who loads us in
production" (FX-0046). The shim links nethost statically, so there is no `nethost.dll` to deploy.

The launcher is a NativeAOT .NET project (FX-0047); `build.bat` needs the .NET 10 SDK and an MSVC
linker, and publishes it next to the shim.

The self-hosted Windows target is BDS 1.21.3.01, the same ceiling as self-hosted Linux (FX-0001).
A carrier-only live pass:

```
pwsh carriers\selfhosted-windows\smoke.ps1 -ServerRoot <server root>
```

### Native seam (carrier-independent)

```
cmake -S verify -B build -G "Visual Studio 18 2026" -A x64
cmake --build build --config Release
./build/Release/host-glue.exe <managed output directory>
```

It walks the startup sequence and calls the managed entry point, reporting each of the four steps.
Build the managed side first with `dotnet build src/Hosihikari.PluginManager.csproj -c Release`.

`verify/host-dll/` and `verify/injector/` are the same thing inside a **real BDS process**: the
first builds the startup sequence as a DLL with an exported entry point, the second injects it into a
suspended `bedrock_server.exe` and calls that export.

> `injector` stays **verification scaffolding**: the production loader is the self-hosted Windows
> launcher, which owns the injection and the exported-entry call (FX-0046). `injector` remains a
> way to prove the native-to-managed hop against a real `bedrock_server.exe`.

## What CI covers

- **The three `verify/` targets** (host-glue, host-dll, injector) build on `windows-latest`.
- **`carriers/levilamina/`** builds on `windows-latest`. It pins the LLVM version and caches
  `~/AppData/Local/.xmake`: upstream's `levilamina` package ships no prebuilt binaries, so the first
  run compiles LeviLamina from source (about ten minutes) and later runs reuse the cache.
- **`carriers/endstone/`** builds on `windows-latest` and `ubuntu-latest` in about a minute — its
  SDK is a header-only interface library, so only our own code is compiled.
- **`carriers/selfhosted-linux/`** builds and deploys on `ubuntu-latest`; `verify-live` with the
  `selfhosted` input starts BDS through the preloaded shim.
- **`carriers/selfhosted-windows/`** builds and stages on `windows-latest` on every push and pull
  request, and in the release job; `verify-live` with the `selfhosted_windows` input runs `smoke.ps1`
  against a 1.21.3 server root.
- **`format`, `smoke-negative` (Linux and Windows), `pins` and `payload`** guard formatting, the
  smoke scripts' rejection of nonzero exits, cross-repo pin existence and freshness, and the
  projection payload loop on every push and pull request.
- **`verify-live`** (manual) downloads BDS, installs Endstone and the released archives, starts
  the server on Windows and Linux, and checks that the CLR and carrier come up and the server stops.

Live carrier behaviour is covered by the manual `verify-live` workflow, which also runs the
self-hosted Windows `smoke.ps1`; the LeviLamina and Endstone delivery/enable/disable/unload/reload
passes remain local via their `smoke*.ps1` scripts.

## Distribution

Tagging `v*` builds five native tar+gzip archives with the `.sei` extension and attaches them to
one GitHub release. Every archive extracts at the **server root**; the managed core comes from the
[Core release](https://github.com/HosihikariFramework/PluginManager/releases), which is a separate
download:

| Asset | What it installs |
|---|---|
| `hosihikari-selfhosted-linux-x64.sei` | Self-hosted Linux: `hosihikari-server` at the server root and the native shim into `plugins/hosihikari/`; run `chmod +x hosihikari-server` after extracting |
| `hosihikari-levilamina-windows-x64.sei` | LeviLamina: the native carrier into `mods/hosihikari/`; install LeviLamina and the Core archive alongside it |
| `hosihikari-endstone-windows-x64.sei` | Endstone Windows: `plugins/hosihikari.dll`, `plugins/hosihikari/` (manifest and projection payload) and `nethost.dll` at the server root |
| `hosihikari-endstone-linux-x64.sei` | Endstone Linux: `plugins/hosihikari.so`, `plugins/hosihikari/hosihikari.json` and `plugins/libnethost.so` |
| `hosihikari-selfhosted-windows-x64.sei` | Self-hosted Windows: `hosihikari-server.exe` at the server root and the native shim into `plugins/hosihikari/`; start the server through the launcher |

Every carrier also needs `hosihikari-core-<version>.sei` from the
[Core releases](https://github.com/HosihikariFramework/PluginManager/releases). Extract the carrier
and core archives (`tar -xzf <archive>.sei -C <server root>`) into the same server root; they write
different files and are meant to be merged (the LeviLamina carrier writes `mods/hosihikari/`, the
core archive `plugins/hosihikari/`). Every archive also carries a root `sei.json` (distribution
metadata). The native shim checks the hosting-contract version after initialising the runtime,
before it calls the managed entry, so pick a core release from the compatibility line listed in the
release notes. A tag and a matching release are required before any of this can be installed.

Source deployments can use `deploy.bat` / `deploy.sh` with a sibling core checkout instead; the
release archives are assembled with the same scripts in `shim-only` mode.

## Licence

LGPL-3.0-or-later, see [LICENSE.md](LICENSE.md).
