using System;
using System.Collections.Concurrent;
using System.IO;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Hosihikari;
using Hosihikari.Extension.Abstractions;
using Hosihikari.Extension.Async;
using Hosihikari.Extension.Command;
using Hosihikari.Extension.Hook;

[assembly: EntryPoint<Fixture.AsyncHookProbe.AsyncHookProbePlugin>]

namespace Fixture.AsyncHookProbe;

/// <summary>自持态 async/hook 冒烟探针。</summary>
/// <remarks>
/// <c>probe-async &lt;mark&gt;</c> 先从线程池入队三条、跑一条会抛的 RunAsync、再 await
/// <c>SwitchToServerThread</c>，逐条断言回调落在服务器线程、上下文已装、任务以同一异常故障。
///
/// <c>probe-hook &lt;mark&gt;</c> 经 shim 的 tick 地址挂两条 detour（High/Low），各自计数并调
/// Original；<c>probe-hook-stats</c> 报告计数与安装状态，<c>probe-hook-stop</c> 摘钩并报已死。
/// 顺序、跳板与摘链后的冻结都由冒烟断言。
/// </remarks>
public sealed class AsyncHookProbePlugin : IPlugin
{
    private static readonly object LogGate = new();
    private static string _log = "";
    private static IPluginContext? _context;
    private static IDisposable? _readyPoll;
    private static ICommandRegistration? _commands;
    private static int _readyWritten;

    private static nint _tickAddress;
    private static int _highCount;
    private static int _lowCount;
    private static int _highFirst;
    private static int _lowFirst;
    private static int _serverThread;
    private static IHook? _high;
    private static IHook? _low;
    private static nint _highOriginal;
    private static nint _lowOriginal;

    private static void L(string line)
    {
        lock (LogGate)
        {
            try
            {
                File.AppendAllText(_log, line + "\n");
            }
            catch
            {
                // 探针写文件失败不该拖垮插件本身。
            }
        }
    }

    private static void Guarded(string kind, string mark, Action body)
    {
        try
        {
            body();
        }
        catch (Exception exception)
        {
            L($"PROBE-ERROR={exception.GetType().Name} kind=[{kind}] mark=[{mark}]");
        }
    }

    public ValueTask OnLoad(IPluginContext context, CancellationToken cancellationToken)
    {
        _context = context;
        Directory.CreateDirectory(context.DataDirectory);
        _log = Path.Combine(context.DataDirectory, "async-hook-probe.txt");
        // 同一根重复冒烟：旧行的统计会把本轮的顺序断言搅乱，装载时清空。
        try
        {
            File.WriteAllText(_log, "");
        }
        catch (IOException)
        {
            // 清不掉就照旧追加；断言按本轮 mark 找行。
        }

        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken)
    {
        _readyPoll = _context!.Scheduler.SchedulePeriodic(TimeSpan.FromMilliseconds(200), CheckReady);
        L("ENABLED");
        return ValueTask.FromResult(PluginHookResult.Allow());
    }

    public ValueTask<PluginHookResult> OnDisable(CancellationToken cancellationToken)
    {
        _readyPoll?.Dispose();
        _readyPoll = null;
        _high?.Dispose();
        _low?.Dispose();
        return ValueTask.FromResult(PluginHookResult.Allow());
    }

    public ValueTask OnUnload(CancellationToken cancellationToken)
    {
        _high?.Dispose();
        _low?.Dispose();
        return ValueTask.CompletedTask;
    }

    private void CheckReady()
    {
        Guarded("ready", "", () =>
        {
            if (!AsyncExtension.IsAvailable || !HookExtension.IsAvailable
                || Volatile.Read(ref _readyWritten) != 0)
            {
                return;
            }

            _commands = CommandExtension.Register(
                new CommandDefinition(
                    "probe-async",
                    "runs the async assertions: <mark>",
                    CommandPermission.Any,
                    [new CommandArgument("mark", CommandArgumentKind.String)],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnAsync
            );
            CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook",
                    "installs two tick detours: <mark>",
                    CommandPermission.Any,
                    [new CommandArgument("mark", CommandArgumentKind.String)],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnHook
            );
            CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook-stats",
                    "reports the detour counters: <mark>",
                    CommandPermission.Any,
                    [new CommandArgument("mark", CommandArgumentKind.String)],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnHookStats
            );
            CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook-stop",
                    "removes the detours: <mark>",
                    CommandPermission.Any,
                    [new CommandArgument("mark", CommandArgumentKind.String)],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnHookStop
            );

            Interlocked.Exchange(ref _readyWritten, 1);
            L("ASYNC-READY");
            _readyPoll?.Dispose();
            _readyPoll = null;
        });
    }

    private static async void OnAsync(CommandContext context)
    {
        var mark = context.GetString("mark");
        var serverThread = Environment.CurrentManagedThreadId;
        _serverThread = serverThread;
        L($"ASYNC-START mark=[{mark}]");
        var results = new ConcurrentBag<bool>();
        try
        {
            await Task.Run(() =>
            {
                for (var index = 0; index < 3; ++index)
                {
                    var slot = index;
                    AsyncExtension.Post(() =>
                    {
                        results.Add(Environment.CurrentManagedThreadId == serverThread);
                        L($"ASYNC-POST index=[{slot}] mark=[{mark}]");
                    });
                }
            });

            await Task.Delay(300);
            L($"ASYNC-POSTS ok=[{results.Count == 3 && results.ToArray().All(value => value)}] mark=[{mark}]");

            var fault = false;
            try
            {
                await AsyncExtension.RunAsync(() => throw new InvalidOperationException("probe-boom"));
            }
            catch (InvalidOperationException exception)
            {
                fault = exception.Message == "probe-boom";
            }

            L($"ASYNC-FAULT ok=[{fault}] mark=[{mark}]");

            await AsyncExtension.SwitchToServerThread();
            L($"ASYNC-AWAIT ok=[{Environment.CurrentManagedThreadId == serverThread}] mark=[{mark}]");
            L($"ASYNC-CONTEXT ok=[{AsyncExtension.Service.HasSynchronizationContext}] mark=[{mark}]");
            L($"ASYNC-DONE mark=[{mark}]");
        }
        catch (Exception exception)
        {
            L($"PROBE-ERROR={exception.GetType().Name} kind=[async] mark=[{mark}]");
        }
    }

    private static unsafe void OnHook(CommandContext context)
    {
        var mark = context.GetString("mark");
        Guarded("hook", mark, () =>
        {
            if (_high is not null)
            {
                L($"HOOK-BUSY mark=[{mark}]");
                return;
            }

            if (_tickAddress == 0)
            {
                var directory = Path.GetDirectoryName(typeof(AsyncHookProbePlugin).Assembly.Location)!;
                var shim = Path.Combine(
                    Path.GetDirectoryName(directory)!,
                    "hosihikari",
                    "Hosihikari.Binding.Bedrock.Shim.dll"
                );
                var library = NativeLibrary.Load(shim);
                var address = (delegate* unmanaged[Cdecl]<nint>)
                    NativeLibrary.GetExport(library, "hosihikari_bedrock_tick_address");
                _tickAddress = address();
            }

            _serverThread = Environment.CurrentManagedThreadId;
            _high = HookExtension.Attach(
                _tickAddress,
                (nint)(delegate* unmanaged[Cdecl]<void*, int, int, void>)&DetourHigh,
                HookPriority.High,
                suspendThreads: false
            );
            _highOriginal = _high.Original;
            _low = HookExtension.Attach(
                _tickAddress,
                (nint)(delegate* unmanaged[Cdecl]<void*, int, int, void>)&DetourLow,
                HookPriority.Low,
                suspendThreads: false
            );
            _lowOriginal = _low.Original;
            L($"HOOK-ATTACHED high=[{_high.IsInstalled}] low=[{_low.IsInstalled}] address=[{_tickAddress:x}] mark=[{mark}]");
        });
    }

    private static void OnHookStats(CommandContext context)
    {
        var mark = context.GetString("mark");
        L(
            $"HOOK-STATS high=[{Volatile.Read(ref _highCount)}] low=[{Volatile.Read(ref _lowCount)}] "
                + $"installed=[{_high?.IsInstalled}] installed=[{_low?.IsInstalled}] mark=[{mark}]"
        );
    }

    private static void OnHookStop(CommandContext context)
    {
        var mark = context.GetString("mark");
        Guarded("hook-stop", mark, () =>
        {
            _high?.Dispose();
            _low?.Dispose();
            L($"HOOK-STOPPED high=[{_high?.IsInstalled}] low=[{_low?.IsInstalled}] mark=[{mark}]");
        });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void DetourHigh(void* self, int arg0, int arg1)
    {
        Interlocked.Increment(ref _highCount);
        if (Interlocked.Exchange(ref _highFirst, 1) == 0)
        {
            L($"HOOK-HIT high same-thread=[{Environment.CurrentManagedThreadId == _serverThread}]");
        }

        if (_highOriginal != 0)
        {
            ((delegate* unmanaged[Cdecl]<void*, int, int, void>)_highOriginal)(self, arg0, arg1);
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void DetourLow(void* self, int arg0, int arg1)
    {
        Interlocked.Increment(ref _lowCount);
        if (Interlocked.Exchange(ref _lowFirst, 1) == 0)
        {
            L("HOOK-HIT low");
        }

        if (_lowOriginal != 0)
        {
            ((delegate* unmanaged[Cdecl]<void*, int, int, void>)_lowOriginal)(self, arg0, arg1);
        }
    }
}
