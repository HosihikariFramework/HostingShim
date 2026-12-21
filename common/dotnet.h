#pragma once

// CLR 托管的启动序列（ADR-0005）。载体无关 —— 各载体的目标都编这一段，只是接上不同的入口。
//
// 形状照官方当前的托管教程（dotnet/core/tutorials/netcore-hosting）：
//   get_hostfxr_path → hostfxr_initialize_for_runtime_config
//   → get_runtime_delegate(hdt_load_assembly_and_get_function_pointer)
//   → 一次调用拿到托管入口 → hostfxr_close
//
// 两侧都是"最小的那一层"：原生侧只做定位、初始化、取入口；
// 其余一切（发现、依赖、隔离、生命周期）都在托管侧。

#include <string>

#include "coreclr_delegates.h" // 来自随版本拉取的 runtime pack，由构建把它的 native 目录加进包含路径

// char_t 在 Windows 是 wchar_t、Linux 是 char（ADR-0005 列的跨平台差异之一）。
// 这是 TEXT() 的跨平台等价物：写字符串字面量时用它，两边都能编。
#if defined(_WIN32)
#define CHARTEXT(text) L##text
#else
#define CHARTEXT(text) text
#endif

namespace hosihikari::shim
{

/// 定位并加载 hostfxr。成功返回 0。
int LoadHostfxr();

/// 以组件的 runtimeconfig.json 初始化运行时，取回 load_assembly_and_get_function_pointer。
///
/// `hostPath` 指向组件自身（托管程序集的路径）—— **必须给**。官方教程那段传的是 nullptr，
/// 代价是运行时拿不到宿主路径，托管侧的 `AppContext.BaseDirectory` 会是**空的**；
/// 任何按基目录找东西的代码（比如按目录枚举依赖）就会拿到空路径。
int InitializeRuntime(const char_t* runtimeConfigPath, const char_t* hostPath);

/// 载入托管程序集并取回入口的函数指针。
/// 目标方法须标 `[UnmanagedCallersOnly]` —— 走 UNMANAGEDCALLERSONLY_METHOD 可以省掉封送桩。
int GetManagedEntry(const char_t*             assemblyPath,
                    const char_t*             typeName,
                    const char_t*             methodName,
                    component_entry_point_fn* entryPoint);

/// 启动参数（ADR-0065）：载体包目录与不透明的宿主句柄。
///
/// - `carrierDirectory`：UTF-8 的载体包目录（含 `hosihikari.json`），可为空。托管侧在调用期内复制。
/// - `host`：载体自己的原生句柄（例如 Endstone 的 `Plugin*`），可为空；解释它的是载体包的托管侧。
///
/// 两侧布局必须一致：`{ const char* carrierDirectory; void* host; }`。
struct StartArgs
{
    const char* carrierDirectory;
    void*       host;
};

/// 按契约 2 调托管启动入口：参数块就是上面的结构。
inline int InvokeStart(component_entry_point_fn entry, const char* carrierDirectory, void* host)
{
    StartArgs args{carrierDirectory, host};
    return entry(&args, static_cast<int>(sizeof(args)));
}

/// 核心的落盘文件名与入口类型：每个载体的垫片都按这几个名字找核心，不各写一份。
inline constexpr char_t kManagedAssemblyFileName[]      = CHARTEXT("Hosihikari.PluginManager.dll");
inline constexpr char_t kManagedRuntimeConfigFileName[] = CHARTEXT("Hosihikari.PluginManager.runtimeconfig.json");
inline constexpr char_t kManagedEntryType[] = CHARTEXT("Hosihikari.NativeHostingEntry, Hosihikari.PluginManager");

/// 父级交付给托管侧的子插件入口（FX-0003）：四个动作共用同一种入口形状。
struct ManagedPluginEntries
{
    component_entry_point_fn load;
    component_entry_point_fn unload;
    component_entry_point_fn enable;
    component_entry_point_fn disable;
};

/// 日志出口（FX-0007）的参数块：`{ 回调, user }`。两侧布局必须一致。
struct LogSink
{
    void (*callback)(void*, int, const char*);
    void* user;
};

/// 故障卸载后通知载体摘账（FX-0030）的参数块：`{ 回调, user }`。两侧布局必须一致。
struct RemovalSink
{
    void (*callback)(void*, const char*);
    void* user;
};

/// 调一个接收 UTF-8 字符串的托管入口：越过这条缝的字符串一律 UTF-8、以 null 结尾（ADR-0005）。
inline int DeliverText(component_entry_point_fn entry, const std::string& text)
{
    return entry(const_cast<char*>(text.c_str()), static_cast<int>(text.size() + 1));
}

/// 把启动序列一次走完。任一步失败即返回它的错误码，不继续。
/// 核心缺少契约版本入口时返回 -2；版本与垫片不一致时返回 -3。
int StartRuntime(const char_t*             runtimeConfigPath,
                 const char_t*             assemblyPath,
                 const char_t*             typeName,
                 const char_t*             methodName,
                 component_entry_point_fn* entryPoint);

} // namespace hosihikari::shim
