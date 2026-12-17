using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using Hosihikari;
using Hosihikari.Extension.Abstractions;
using Hosihikari.Extension.Command;
using Hosihikari.Extension.Event;
using Hosihikari.Extension.Hook;
using Hosihikari.Extension.UI;

[assembly: EntryPoint<DeliveryProbe.DeliveryProbePlugin>]

namespace DeliveryProbe;

/// <summary>Endstone 投递探针：证明原生事件与 UI 适配器真的走到了插件。</summary>
/// <remarks>
/// 订阅在 OnLoad；闸门在 OnEnable 返回后才开。事件监听由载体的发布组件在它自己的启用期
/// 注册，与这里启用的先后不定，所以启用后用调度器轮询 <c>EventExtension.IsAvailable</c>，
/// 写 EVENTS-READY 再让 bot 连入。
///
/// 命令链先于表单链：命令服务可用了才注册探针命令并写 COMMANDS-READY，脚本等它再发
/// 任何命令。表单链仍由聊天行驱动：前缀 <c>go-form-</c>/<c>go-message-</c>/
/// <c>go-modal-</c>/<c>go-cancel-</c>。另两条聊天写入证明契约不只单向送达：
/// <c>rewrite-me-</c> 改写 <c>Message</c>（客户端应收到改后的广播），<c>cancel-me-</c>
/// 调 <c>Cancel()</c>（客户端应收不到原文）。
///
/// 每条回调与 Show 体都套 <see cref="Guarded"/>：异常只落 FORM-ERROR，不漏进反向 P/Invoke。
/// 动作表单先显示、追问更新（本载体不支持更新，必须被拒）再作答；回调里先记句柄已死。
/// </remarks>
public sealed class DeliveryProbePlugin : IPlugin
{
    private static readonly object LogGate = new();
    private static readonly List<IFormHandle> Handles = [];
    private static readonly List<IDisposable> Timers = [];
    private static string _log = "";
    private static IPluginContext? _context;
    private static int _readyWritten;
    private static int _commandsWritten;
    private static int _hookWritten;

    private static ICommandRegistration? _probeCmd;
    private static ICommandRegistration? _probeAdmin;
    private static ICommandRegistration? _probeFlagged;
    private static ICommandRegistration? _probeGone;
    private static ICommandRegistration? _probeHook;
    private static ICommandRegistration? _probeHookStats;
    private static ICommandRegistration? _probeHookStop;

    private static readonly ProbeHookFunction HookHighThunk = HookHigh;
    private static readonly ProbeHookFunction HookLowThunk = HookLow;
    private static IHook? _highHook;
    private static IHook? _lowHook;
    private static ProbeHookFunction? _probeTarget;
    private static ProbeHookFunction? _highOriginal;
    private static ProbeHookFunction? _lowOriginal;
    private static nint _probeTargetMemory;
    private static int _highCalls;
    private static int _lowCalls;
    private static string _hookOrder = "";

    private static void NoteHookOrder(string name)
    {
        _hookOrder = _hookOrder.Length == 0 ? name : _hookOrder + "," + name;
    }

    private static void HookGuarded(string kind, Action body)
    {
        try
        {
            body();
        }
        catch (Exception exception)
        {
            L($"HOOK-ERROR={exception.GetType().Name} kind=[{kind}] detail=[{exception.Message}]");
        }
    }

    private static void EnsureHookTarget()
    {
        if (_probeTargetMemory != 0)
        {
            return;
        }

        const uint memCommitReserve = 0x3000;
        const uint pageExecuteReadWrite = 0x40;
        var memory = VirtualAlloc(0, 64, memCommitReserve, pageExecuteReadWrite);
        if (memory == 0)
        {
            throw new InvalidOperationException(
                "VirtualAlloc failed: " + Marshal.GetLastWin32Error()
            );
        }

        // mov eax, 7; 7x nop (prologue scope 12 bytes); ret
        var code = new byte[64];
        code[0] = 0xB8;
        code[1] = 0x07;
        for (var i = 5; i < 12; i++)
        {
            code[i] = 0x90;
        }

        code[12] = 0xC3;
        Marshal.Copy(code, 0, memory, code.Length);
        _probeTargetMemory = memory;
        _probeTarget = Marshal.GetDelegateForFunctionPointer<ProbeHookFunction>(memory);
    }

    private static int HookHigh()
    {
        Interlocked.Increment(ref _highCalls);
        NoteHookOrder("high");
        var original = _highOriginal;
        return original is null ? 0 : original() * 10;
    }

    private static int HookLow()
    {
        Interlocked.Increment(ref _lowCalls);
        NoteHookOrder("low");
        var original = _lowOriginal;
        return original is null ? 0 : original() + 5;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern nint VirtualAlloc(
        nint address,
        nuint size,
        uint allocationType,
        uint protect
    );

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool VirtualFree(nint address, nuint size, uint freeType);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)]
    private delegate int ProbeHookFunction();

    private IDisposable? _dropped;
    private IDisposable? _readyPoll;
    private IDisposable? _commandPoll;
    private IDisposable? _hookPoll;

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

    private static void Track(IDisposable timer)
    {
        lock (Timers)
        {
            Timers.Add(timer);
        }
    }

    private static void TrackHandle(IFormHandle handle)
    {
        lock (Handles)
        {
            Handles.Add(handle);
        }
    }

    private static bool TryTakeMark(string message, string prefix, out string mark)
    {
        if (message.StartsWith(prefix, StringComparison.Ordinal))
        {
            mark = message[prefix.Length..];
            return true;
        }

        mark = "";
        return false;
    }

    private static void Guarded(string kind, string mark, Action body)
    {
        try
        {
            body();
        }
        catch (Exception exception)
        {
            L($"FORM-ERROR={exception.GetType().Name} kind=[{kind}] mark=[{mark}]");
        }
    }

    public ValueTask OnLoad(IPluginContext context, CancellationToken cancellationToken)
    {
        _context = context;
        Directory.CreateDirectory(context.DataDirectory);
        _log = Path.Combine(context.DataDirectory, "delivered.txt");
        // 记的是 IPlayerView 的取值，不是原生对象本身的字段 —— 要验的正是投影视图这一层。
        context.Events.Subscribe<PlayerJoinEvent>(e =>
            L($"JOIN name=[{e.Player.Name}] xuid=[{e.Player.Xuid}] native=[{e.Player.NativeView?.GetType().Name ?? "null"}]")
        );
        context.Events.Subscribe<PlayerLeaveEvent>(e => L($"LEAVE name=[{e.Player.Name}]"));
        context.Events.Subscribe<PlayerChatEvent>(OnChat);
        // 释放掉的订阅必须一次都不触发。
        _dropped = context.Events.Subscribe<PlayerChatEvent>(e =>
            L($"CHAT-DROPPED name=[{e.Player.Name}] msg=[{e.Message}]")
        );
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken)
    {
        // 在 ENABLED 之前释放，等待标记的脚本同时等到了这次释放。
        _dropped?.Dispose();
        _dropped = null;
        // 排下的表要等钩子返回、闸门打开后才开始跑；命中即停。
        _readyPoll = _context!.Scheduler.SchedulePeriodic(
            TimeSpan.FromMilliseconds(200),
            CheckEventsReady
        );
        // 命令服务要等载体的命令组件起来；注册失败就下一拍重试，写完标记再停表。
        _commandPoll = _context.Scheduler.SchedulePeriodic(
            TimeSpan.FromMilliseconds(200),
            CheckCommandsReady
        );
        _hookPoll = _context.Scheduler.SchedulePeriodic(
            TimeSpan.FromMilliseconds(200),
            CheckHookReady
        );
        L("ENABLED");
        return ValueTask.FromResult(PluginHookResult.Allow());
    }

    private void CheckEventsReady()
    {
        Guarded("events-ready", "", () =>
        {
            if (!EventExtension.IsAvailable)
            {
                return;
            }

            if (Interlocked.Exchange(ref _readyWritten, 1) != 0)
            {
                return;
            }

            L("EVENTS-READY");
            _readyPoll?.Dispose();
            _readyPoll = null;
        });
    }

    private void CheckHookReady()
    {
        HookGuarded("hook-ready", () =>
        {
            if (!HookExtension.IsAvailable)
            {
                return;
            }

            if (Interlocked.Exchange(ref _hookWritten, 1) != 0)
            {
                return;
            }

            L("HOOK-READY");
            _hookPoll?.Dispose();
            _hookPoll = null;
        });
    }

    private void CheckCommandsReady()
    {
        Guarded("commands-ready", "", () =>
        {
            if (!CommandExtension.IsAvailable || Volatile.Read(ref _commandsWritten) != 0)
            {
                return;
            }

            // 注册顺序即断言顺序：拆开登记以便 OnUnload 释放。
            _probeCmd = CommandExtension.Register(
                new CommandDefinition(
                    "probe-cmd",
                    "echoes its arguments",
                    CommandPermission.Any,
                    [
                        new CommandArgument("count", CommandArgumentKind.Integer),
                        new CommandArgument("word", CommandArgumentKind.String, false),
                    ],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnProbeCmd
            );
            _probeAdmin = CommandExtension.Register(
                new CommandDefinition(
                    "probe-admin",
                    "admin level",
                    CommandPermission.Admin,
                    [new CommandArgument("mark", CommandArgumentKind.String)]
                ),
                OnProbeAdmin
            );
            _probeFlagged = CommandExtension.Register(
                new CommandDefinition(
                    "probe-flagged",
                    "flagged",
                    CommandPermission.Any,
                    [new CommandArgument("mark", CommandArgumentKind.String)],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnProbeFlagged
            );
            _probeGone = CommandExtension.Register(
                new CommandDefinition("probe-gone", "disposed at once"),
                OnProbeGone
            );
            // 立即释放：之后再调用必须走墓碑，处理器一次都不许跑。
            _probeGone.Dispose();
            _probeGone = null;
            _probeHook = CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook",
                    "installs probe detours",
                    CommandPermission.Any,
                    null,
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnProbeHook
            );
            _probeHookStats = CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook-stats",
                    "reports hook probe counters",
                    CommandPermission.Any,
                    null,
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnProbeHookStats
            );
            _probeHookStop = CommandExtension.Register(
                new CommandDefinition(
                    "probe-hook-stop",
                    "removes probe hooks",
                    CommandPermission.Any,
                    null,
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnProbeHookStop
            );

            Interlocked.Exchange(ref _commandsWritten, 1);
            L("COMMANDS-READY");
            _commandPoll?.Dispose();
            _commandPoll = null;
        });
    }

    private static string OptionalString(CommandContext context, string name)
    {
        try
        {
            return context.GetString(name);
        }
        catch (InvalidOperationException)
        {
            return "";
        }
    }

    private static void OnProbeCmd(CommandContext context)
    {
        var count = context.GetInt("count");
        var word = OptionalString(context, "word");
        L(
            $"CMD name=[{context.Sender.Name}] count=[{count}] word=[{word}] mark=[{word}] player=[{context.Sender.Player is not null}] actor=[{context.Sender.IsActor}] level=[{context.Sender.PermissionLevel}] perm=[{context.Sender.HasPermission("hosihikari.command.probe-admin")}]"
        );
        if (word == "boom")
        {
            throw new InvalidOperationException("boom");
        }

        context.Reply("CMD-OK " + word);
    }

    private static void OnProbeAdmin(CommandContext context)
    {
        var mark = context.GetString("mark");
        L($"CMD-ADMIN name=[{context.Sender.Name}] mark=[{mark}] player=[{context.Sender.Player is not null}]");
        context.Reply("ADMIN-OK " + mark);
    }

    private static void OnProbeFlagged(CommandContext context)
    {
        var mark = context.GetString("mark");
        L($"CMD-FLAG name=[{context.Sender.Name}] mark=[{mark}] player=[{context.Sender.Player is not null}]");
        context.Reply("FLAG-OK " + mark);
    }

    private static void OnProbeGone(CommandContext context)
    {
        L("GONE");
        context.Reply("GONE-OK");
    }

    private static void OnProbeHook(CommandContext context)
    {
        HookGuarded("probe-hook", () =>
        {
            if (!OperatingSystem.IsWindows())
            {
                L("HOOK-SKIP reason=[non-windows]");
                return;
            }

            if (_highHook is not null || _lowHook is not null)
            {
                L("HOOK-BUSY");
                return;
            }

            EnsureHookTarget();
            _highCalls = 0;
            _lowCalls = 0;
            _hookOrder = "";

            var detour = Marshal.GetFunctionPointerForDelegate(HookHighThunk);
            var data = Marshal.AllocHGlobal(16);
            var refusedData = false;
            var refusedNull = false;
            try
            {
                try
                {
                    HookExtension.Attach(
                        data,
                        detour,
                        HookPriority.High,
                        suspendThreads: false
                    );
                }
                catch (InvalidOperationException)
                {
                    refusedData = true;
                }

                try
                {
                    HookExtension.Attach(
                        0,
                        detour,
                        HookPriority.High,
                        suspendThreads: false
                    );
                }
                catch (ArgumentOutOfRangeException)
                {
                    refusedNull = true;
                }
            }
            finally
            {
                Marshal.FreeHGlobal(data);
            }

            L($"HOOK-REFUSE data=[{refusedData}] null=[{refusedNull}]");

            IHook? high = null;
            IHook? low = null;
            try
            {
                var target = _probeTargetMemory;
                high = HookExtension.Attach(
                    target,
                    detour,
                    HookPriority.High,
                    suspendThreads: true
                );
                _highOriginal = Marshal.GetDelegateForFunctionPointer<ProbeHookFunction>(
                    high.Original
                );
                low = HookExtension.Attach(
                    target,
                    Marshal.GetFunctionPointerForDelegate(HookLowThunk),
                    HookPriority.Low,
                    suspendThreads: false
                );
                _lowOriginal = Marshal.GetDelegateForFunctionPointer<ProbeHookFunction>(
                    low.Original
                );
                _highHook = high;
                _lowHook = low;
                L(
                    $"HOOK-INSTALLED high=[{high.IsInstalled}] low=[{low.IsInstalled}] originalsDistinct=[{high.Original != low.Original}]"
                );
                var result = _probeTarget!();
                L($"HOOK-ORDER [{_hookOrder}]");
                L(
                    $"HOOK-RESULT value=[{result}] high=[{_highCalls}] low=[{_lowCalls}]"
                );
                L($"HOOK-CALLS high=[{_highCalls}] low=[{_lowCalls}]");
            }
            catch
            {
                low?.Dispose();
                high?.Dispose();
                _highHook = null;
                _lowHook = null;
                _highOriginal = null;
                _lowOriginal = null;
                throw;
            }
        });
    }

    private static void OnProbeHookStats(CommandContext context)
    {
        HookGuarded("probe-hook-stats", () =>
        {
            if (!OperatingSystem.IsWindows())
            {
                L("HOOK-SKIP reason=[non-windows]");
                return;
            }

            L(
                $"HOOK-STATS available=[{HookExtension.IsAvailable}] high=[{_highCalls}] low=[{_lowCalls}] highInstalled=[{_highHook?.IsInstalled ?? false}] lowInstalled=[{_lowHook?.IsInstalled ?? false}]"
            );
        });
    }

    private static void OnProbeHookStop(CommandContext context)
    {
        HookGuarded("probe-hook-stop", () =>
        {
            if (!OperatingSystem.IsWindows())
            {
                L("HOOK-SKIP reason=[non-windows]");
                return;
            }

            StopHookProbe();
            L("HOOK-STOPPED");
        });
    }

    private static void StopHookProbe()
    {
        var high = _highHook;
        var low = _lowHook;
        _highHook = null;
        _lowHook = null;
        var callsBeforeHigh = _highCalls;
        var callsBeforeLow = _lowCalls;
        high?.Dispose();
        low?.Dispose();
        _highOriginal = null;
        _lowOriginal = null;
        if (_probeTarget is not null)
        {
            var result = _probeTarget();
            L(
                $"HOOK-RESTORE value=[{result}] high=[{_highCalls}] low=[{_lowCalls}] unchanged=[{_highCalls == callsBeforeHigh && _lowCalls == callsBeforeLow}]"
            );
        }

        if (_probeTargetMemory != 0)
        {
            VirtualFree(_probeTargetMemory, 0, 0x8000);
            _probeTargetMemory = 0;
            _probeTarget = null;
        }
    }

    private static void OnChat(PlayerChatEvent e)
    {
        var message = e.Message;
        L($"CHAT name=[{e.Player.Name}] msg=[{message}]");

        if (TryTakeMark(message, "rewrite-me-", out var mark))
        {
            e.Message = "REWRITTEN " + message;
            L($"REWRITTEN to=[{e.Message}] mark=[{mark}]");
            L($"READBACK=[{e.Message}] mark=[{mark}]");
            return;
        }

        if (TryTakeMark(message, "cancel-me-", out mark))
        {
            e.Cancel();
            L($"CANCELLED msg=[{message}] mark=[{mark}]");
            return;
        }

        if (TryTakeMark(message, "go-form-", out mark))
        {
            Guarded("probe-form", mark, () => ShowAction(e.Player, "probe-form", mark));
            return;
        }

        if (TryTakeMark(message, "go-message-", out mark))
        {
            Guarded("probe-message", mark, () => ShowMessage(e.Player, mark));
            return;
        }

        if (TryTakeMark(message, "go-modal-", out mark))
        {
            Guarded("probe-modal", mark, () => ShowModal(e.Player, mark));
            return;
        }

        if (TryTakeMark(message, "go-cancel-", out mark))
        {
            Guarded("probe-cancel", mark, () => ShowAction(e.Player, "probe-cancel", mark));
        }
    }

    private static void ShowAction(IPlayerView player, string kind, string mark)
    {
        IFormHandle handle = null!;
        handle = UiExtension.ShowActionForm(
            player,
            new ActionFormDefinition(
                $"{kind} {mark}",
                "Pick one",
                [
                    new ActionFormHeaderDefinition("Head"),
                    new ActionFormLabelDefinition("Label"),
                    new ActionFormDividerDefinition(),
                    new ActionButtonDefinition("First"),
                    new ActionButtonDefinition("Second", "textures/items/apple"),
                ]
            ),
            response =>
                Guarded(kind, mark, () =>
                {
                    L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
                    L($"FORM-SUBMIT kind=[{kind}] index=[{response.ButtonIndex}] mark=[{mark}]");
                }),
            () =>
                Guarded(kind, mark, () =>
                {
                    L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
                    L($"FORM-CLOSE kind=[{kind}] mark=[{mark}]");
                })
        );
        TrackHandle(handle);
        L($"FORM-SHOWN kind=[{kind}] name=[{player.Name}] mark=[{mark}]");
        L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
        L($"SUPPORTS-UPDATE=[{handle.SupportsUpdate}] kind=[{kind}] mark=[{mark}]");

        // 只给 probe-form 追问一次更新：本载体没有表单侧状态，必须被拒；取消表单随即便答，不排。
        if (kind == "probe-form")
        {
            var timer = _context!.Scheduler.ScheduleOnce(
                TimeSpan.FromMilliseconds(500),
                () =>
                    Guarded(kind, mark, () =>
                        L(
                            handle.TryUpdate("Updated body")
                                ? $"UPDATE-ISSUED kind=[{kind}] mark=[{mark}]"
                                : $"UPDATE-REFUSED kind=[{kind}] mark=[{mark}]"
                        ))
            );
            Track(timer);
        }
    }

    private static void ShowMessage(IPlayerView player, string mark)
    {
        const string kind = "probe-message";
        IFormHandle handle = null!;
        handle = UiExtension.ShowMessageForm(
            player,
            new MessageFormDefinition(
                $"{kind} {mark}",
                "Choose one",
                "Yes",
                "No",
                () => Guarded(kind, mark, () => L($"FORM-CLOSE kind=[{kind}] mark=[{mark}]"))
            ),
            response =>
                Guarded(kind, mark, () =>
                {
                    L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
                    L($"FORM-MESSAGE-SUBMIT button=[{response.Button}] mark=[{mark}]");
                })
        );
        TrackHandle(handle);
        L($"FORM-SHOWN kind=[{kind}] name=[{player.Name}] mark=[{mark}]");
        L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
        L($"SUPPORTS-UPDATE=[{handle.SupportsUpdate}] kind=[{kind}] mark=[{mark}]");
    }

    private static void ShowModal(IPlayerView player, string mark)
    {
        const string kind = "probe-modal";
        IFormHandle handle = null!;
        handle = UiExtension.ShowModalForm(
            player,
            new ModalFormDefinition(
                $"{kind} {mark}",
                "Confirm?",
                "Confirm",
                "Decline",
                () => Guarded(kind, mark, () => L($"FORM-CLOSE kind=[{kind}] mark=[{mark}]"))
            ),
            response =>
                Guarded(kind, mark, () =>
                {
                    L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
                    L($"FORM-MODAL-SUBMIT button=[{response.Button}] mark=[{mark}]");
                })
        );
        TrackHandle(handle);
        L($"FORM-SHOWN kind=[{kind}] name=[{player.Name}] mark=[{mark}]");
        L($"HANDLE-LIVE=[{handle.IsLive}] kind=[{kind}] mark=[{mark}]");
        L($"SUPPORTS-UPDATE=[{handle.SupportsUpdate}] kind=[{kind}] mark=[{mark}]");
    }

    public ValueTask<PluginHookResult> OnDisable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask OnUnload(CancellationToken cancellationToken)
    {
        _readyPoll?.Dispose();
        _readyPoll = null;
        _commandPoll?.Dispose();
        _commandPoll = null;
        _hookPoll?.Dispose();
        _hookPoll = null;
        foreach (
            var registration in new[]
            {
                _probeCmd,
                _probeAdmin,
                _probeFlagged,
                _probeGone,
                _probeHook,
                _probeHookStats,
                _probeHookStop,
            }
        )
        {
            registration?.Dispose();
        }

        _probeCmd = null;
        _probeAdmin = null;
        _probeFlagged = null;
        _probeGone = null;
        _probeHook = null;
        _probeHookStats = null;
        _probeHookStop = null;
        StopHookProbe();
        lock (Timers)
        {
            foreach (var timer in Timers)
            {
                timer.Dispose();
            }

            Timers.Clear();
        }

        lock (Handles)
        {
            foreach (var handle in Handles)
            {
                handle.Dispose();
            }

            Handles.Clear();
        }

        _dropped?.Dispose();
        _dropped = null;
        return ValueTask.CompletedTask;
    }
}
