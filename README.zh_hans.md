# HostingShim

[English](README.md) | [简体中文](README.zh_hans.md)

星光框架的**原生层**，职责名是 **HostingShim**（CLR 寄宿垫片）：把 CLR 托管进 BDS 进程，然后把控制权交给插件管理器
[`PluginManager`](https://github.com/HosihikariFramework/PluginManager)。

它只做四件事：定位 hostfxr、以插件管理器的 `runtimeconfig.json` 初始化运行时、载入插件管理器程序集、取托管入口。
其余一切（发现、依赖、隔离、生命周期）都在托管侧。它不投影载体 API —— 那一侧是 **BindingShim**，
由星光产出（FX-0021）。

## 这个仓里有什么

| | |
|---|---|
| `common/` | 启动序列 —— **载体无关**，各载体的目标都编这一段 |
| `carriers/` | 各载体的目标：`levilamina/`（xmake）、`endstone/`（CMake，Windows 与 Linux）、`selfhosted-linux/`（CMake）与 `selfhosted-windows/`（CMake 垫片加 NativeAOT 启动器），另有 `selfhosted-management/`（自持态操作员命令与载荷构建）与 `selfhosted-fixtures/`（冒烟夹具插件） |
| `verify/` | 证明「原生 → 托管」这一跳的验证程序与脚手架 |

nethost 的头文件与静态库**按版本从 NuGet 取**，不随仓带二进制 —— 载体与 `verify/` 两处构建各自下载。

## 跑一遍

### 载体（LeviLamina）

```
carriers\levilamina\build.bat
carriers\levilamina\deploy.bat <服务端根目录>
```

`build.bat` 自己用 `vswhere` 找 vcvars、接上 clang-cl；出网要走代理的网络请先设好 `https_proxy`
（脚本不替你设）。产物与清单由上游的 `@levibuildscript/modpacker` 落到 `bin/hosihikari/`，
`deploy.bat` 再把它们、`nethost.dll` 与插件管理器（`shim-only` 除外）一起铺进 `mods/hosihikari/`；
Release 安装把核心归档留在 `plugins/hosihikari/`，同目录没有核心时载体回退到那里。

真机的一条龙 —— 起服、依次打 `show`/`disable`/`enable`/`unload`/`load`、再断言日志：

```
powershell -File carriers\levilamina\smoke.ps1 -ServerRoot <服务端根目录>
```

它会先跑一遍托管侧的断言宿主（顺带产出插件包），所以要有并列的 `PluginManager` checkout。
需要一台已装好 LeviLamina 的服务端；**它不会去杀别人的服务端**，发现已经在跑就直接报错退出。

Endstone 载体另有一条真机路径。它通过 Endstone CLI 启动服务端（CLI 负责把运行时注入原版
`bedrock_server.exe`），需要 CLI 与 Node：

```
powershell -File carriers\endstone\smoke.ps1 -ServerRoot <Endstone 服务端根目录>
```

它铺加载器包与两个 Node 插件，依次打 `plugins` / `endstone:disable` / `endstone:enable` /
`stop`，断言插件写出的文件、崩溃故障与载体的移除告警。CLI 先看 `ENDSTONE_EXE`，再找
`%TEMP%\endstone-venv\Scripts\endstone.exe`，最后看 PATH。

只验载体本身的一条短路径，对着已经解压好的 Release 附件跑，不铺加载器与插件：

```
powershell -File carriers\endstone\smoke-live.ps1 -ServerRoot <服务端根目录>
bash carriers/endstone/smoke.sh <服务端根目录>
```

Linux 脚本用 `ENDSTONE_EXE` 或 PATH 上的 `endstone`。两边都断言 CLR 起来、载体接管、父级启用载体、
服务端正常停服。

### 载体（Endstone）

Windows：

```
carriers\endstone\build.bat
carriers\endstone\deploy.bat <bedrock_server 所在目录>
endstone -s <bedrock_server 所在目录>
```

Linux：

```
bash carriers/endstone/build.sh
bash carriers/endstone/deploy.sh <bedrock_server 所在目录>
endstone -s <bedrock_server 所在目录>
```

`build.sh` 需要 CMake 与 C++23 编译器（Linux 上要 Clang 与 libc++，因为 SDK 强制 `-stdlib=libc++`）；SDK 与 nlohmann/json 由 CMake 浅克隆，nethost 从 nuget.org 取。
`deploy.sh` 铺插件、`libnethost.so` 与插件管理器；插件带 `$ORIGIN`，所以 `libnethost.so` 放在它旁边。

与 LeviLamina 那套的三处结构差异，都是父级的形状决定的：

- **插件是按文件加载的**，所以载体本身是 `plugins/hosihikari.dll`（Linux 上是
  `plugins/hosihikari.so`）一个文件；插件管理器仍在 `plugins/hosihikari/`（父级按插件名给的数据目录）。
  我们的包是目录，因此覆盖了 `loadPlugins`。
- **nethost 库必须能被解析到**：Windows 上 `nethost.dll` 放在 `bedrock_server.exe` 旁边，因为
  Endstone 用普通 `LoadLibrary` 加载插件，依赖按"应用目录 + 当前目录"找；Linux 上
  `libnethost.so` 放在插件旁边，由 `$ORIGIN` 找到。LeviLamina 那边是父级把 mod 目录加进了 PATH，
  这里没有这待遇。
- **插件名会被规范化**：Endstone 只接受 `^[a-z0-9_]+$` 且不以 `endstone` 开头，所以 `Bar` 在父级
  那边叫 `bar`，托管侧仍按清单里的名字记账。

### 载体（自持态 Linux）

```
bash carriers/selfhosted-linux/build.sh
bash carriers/selfhosted-linux/deploy.sh <bedrock_server 所在目录>
./hosihikari-server
```

`hosihikari-server` 用 `LD_PRELOAD` 预加载 `plugins/hosihikari/libhosihikari.so`。垫片拦截
`__libc_start_main`，在 BDS 的 `main` 之前启动 CLR 与插件管理器，插件管理器自己枚举 `plugins/`
（FX-0005 / 0013 / 0018）。启动器会先切到服务端目录，插件管理器的相对路径因此落在正确的服务端根上；
需要系统已装 .NET 10 运行时。

自持态的目标是 BDS 1.21.3：容器本身与 BDS 版本无关，但能力面（星光）止于那里（FX-0001）。

这个载体没有运行期启停（FX-0020）：插件在服务端 `main` 之前加载，一直留到进程结束。源码插件在这里同样能跑——
装上对应的加载器包（例如 `github.com/HosihikariFramework/CSharpLoader`），与父级态下的做法一样。只验载体本身的真机路径：

```
bash carriers/selfhosted-linux/smoke.sh <bedrock_server 所在目录>
```

### 载体（自持态 Windows）

```
carriers\selfhosted-windows\build.bat
pwsh carriers\selfhosted-windows\deploy.ps1 -ServerRoot <服务端根目录>
hosihikari-server.exe
```

`hosihikari-server.exe` 挂起启动 `bedrock_server.exe`，把 `plugins/hosihikari/hosihikari.dll` 注入进去，
调用它的导出入口，再恢复运行。CLR 在这次调用里启动，不在 loader lock 下（FX-0016）；启动器就是
「生产里谁加载」的答案（FX-0046）。垫片静态链接 nethost，不需要部署 `nethost.dll`。

启动器是 NativeAOT 的 .NET 项目（FX-0047）；`build.bat` 需要 .NET 10 SDK 与 MSVC 链接器，并把发布产物放在垫片旁。

自持态 Windows 的目标是 BDS 1.21.3.01，与自持态 Linux 同一个上限（FX-0001）。只验载体本身的真机路径：

```
pwsh carriers\selfhosted-windows\smoke.ps1 -ServerRoot <服务端根目录>
```

### 原生缝（与载体无关）

```
cmake -S verify -B build -G "Visual Studio 18 2026" -A x64
cmake --build build --config Release
./build/Release/host-glue.exe <托管侧输出目录>
```

它会走完启动序列并调用托管的入口，四步各自报告成败。托管侧先用
`dotnet build src/Hosihikari.PluginManager.csproj -c Release` 编出来。

`verify/host-dll/` 与 `verify/injector/` 是同一件事在**真实 BDS 进程里**的版本：前者把启动序列编成一个
导出入口的 DLL，后者把它注入一个挂起启动的 `bedrock_server.exe`，再显式调那个导出。

> `injector` 仍是**验证脚手架**：生产里的加载器是自持态 Windows 的启动器，注入与导出调用由它负责
> （FX-0046）。`injector` 保留为在真实 `bedrock_server.exe` 上验证原生到托管这一跳的手段。

## CI 覆盖到哪

- **`verify/` 的三个目标**（host-glue / host-dll / injector）在 `windows-latest` 上编出来。
- **`carriers/levilamina/`** 在 `windows-latest` 上编出来。它钉住 LLVM 版本，并缓存 `~/AppData/Local/.xmake`：
  上游的 `levilamina` 包没有预编译体，第一次会把 LeviLamina 从源码编一遍（约十分钟），之后走缓存。
- **`carriers/endstone/`** 在 `windows-latest` 与 `ubuntu-latest` 上编出来，约一分钟 —— 它的 SDK 是
  纯头文件的 INTERFACE 库，只编我们自己的代码。
- **`carriers/selfhosted-linux/`** 在 `ubuntu-latest` 上构建与装配；`verify-live` 的 `selfhosted`
  输入用预加载垫片起 BDS。
- **`carriers/selfhosted-windows/`** 每次 push 与 PR 都在 `windows-latest` 上构建并装配，发布任务
  同样会编；`verify-live` 的 `selfhosted_windows` 输入对一台 1.21.3 服务端跑 `smoke.ps1`。
- **`format`、`smoke-negative`（Linux 与 Windows）、`pins` 与 `payload`** 在每次 push 与 PR 上把关
  格式、冒烟脚本拒绝非零退出、跨仓钉值的存在与新鲜度，以及投影载荷整条循环。
- **`verify-live`**（手动）下载 BDS，装 Endstone 与 Release 附件，在 Windows 与 Linux 上起服，断言 CLR
  与载体起来、服务端正常停服。

更完整的交付/启停/卸载/重载仍由本地的 `smoke*.ps1` 跑，需要一台真服务端；自持态 Windows 的
`smoke.ps1` 由 `verify-live` 的 `selfhosted_windows` 输入触发。

## 分发

打 `v*` 会构建五个 tar+gzip 原生归档（扩展名 `.sei`）并挂到同一个 GitHub Release。每个归档都在**服务端根目录**解压；托管核心来自
[Core 的 Release](https://github.com/HosihikariFramework/PluginManager/releases)，单独下载：

| 附件 | 装什么 |
|---|---|
| `hosihikari-selfhosted-linux-x64.sei` | 自持态 Linux：`hosihikari-server` 放服务端根，原生垫片进 `plugins/hosihikari/`；解压后 `chmod +x hosihikari-server` |
| `hosihikari-levilamina-windows-x64.sei` | LeviLamina：原生载体进 `mods/hosihikari/`；同时安装 LeviLamina 与 Core 归档 |
| `hosihikari-endstone-windows-x64.sei` | Endstone Windows：`plugins/hosihikari.dll`、`plugins/hosihikari/`（清单与投影载荷）与根目录 `nethost.dll` |
| `hosihikari-endstone-linux-x64.sei` | Endstone Linux：`plugins/hosihikari.so`、`plugins/hosihikari/hosihikari.json` 与 `plugins/libnethost.so` |
| `hosihikari-selfhosted-windows-x64.sei` | 自持态 Windows：`hosihikari-server.exe` 放服务端根，原生垫片进 `plugins/hosihikari/`；用启动器启动服务端 |

每个载体还要从 [Core 的 Release](https://github.com/HosihikariFramework/PluginManager/releases)
下载 `hosihikari-core-<版本>.sei`。把载体与核心归档（`tar -xzf <归档>.sei -C <服务端根目录>`）解压到同一个服务端根目录；两者写
不同文件、按文件合并（LeviLamina 载体写 `mods/hosihikari/`，核心归档写 `plugins/hosihikari/`）。每个归档根部另有
一个 `sei.json`（分发元数据）。原生垫片在初始化运行时之后、调托管入口之前检查入口契约版本，所以选核心版本时
要对齐发布说明里的兼容线。**要先有标签与对应的 release 才装得了。**

源码部署可以改用 `deploy.bat` / `deploy.sh` 配同级插件管理器检出；发布归档就是用它们在 `shim-only`
模式下铺出来的。

## 许可

LGPL-3.0-or-later，见 [LICENSE.md](LICENSE.md)。
