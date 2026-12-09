using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Hosihikari;
using Hosihikari.Extension.Abstractions;
using Hosihikari.Extension.Event;
using Hosihikari.Extension.UI;

[assembly: EntryPoint<DeliveryProbe.DeliveryProbePlugin>]

namespace DeliveryProbe;

/// <summary>Endstone 投递探针：证明原生事件与 UI 适配器真的走到了插件。</summary>
/// <remarks>
/// 订阅在 OnLoad；闸门在 OnEnable 返回后才开。事件监听由载体的发布组件在它自己的启用期
/// 注册，与这里启用的先后不定，所以启用后用调度器轮询 <c>EventExtension.IsAvailable</c>，
/// 写 EVENTS-READY 再让 bot 连入。
///
/// 本载体没有命令面，表单链由聊天行驱动：前缀 <c>go-form-</c>/<c>go-message-</c>/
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

    private IDisposable? _dropped;
    private IDisposable? _readyPoll;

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
