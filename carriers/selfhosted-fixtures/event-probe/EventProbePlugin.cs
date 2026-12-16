using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Hosihikari;
using Hosihikari.Extension.Abstractions;
using Hosihikari.Extension.Event;

[assembly: EntryPoint<Fixture.EventProbe.EventProbePlugin>]

namespace Fixture.EventProbe;

/// <summary>自持态 Event 冒烟探针：订阅 join/leave/chat，按消息前缀演示改写与取消。</summary>
/// <remarks>
/// 日志追加写 <c>data/hosihikari/event-probe/event-probe.txt</c>，不截断（断言按本轮 mark
/// 过滤）。<c>rewrite-me-*</c> 改成 <c>REWRITTEN &lt;原文&gt;</c>，<c>cancel-me-*</c> 调
/// <c>Cancel()</c>；每条回调都套 Guarded，异常只落 <c>EVENT-ERROR</c>，不漏进反向 P/Invoke。
/// 载体组件可能在插件启用之后才挂上钩子，所以轮询 EventExtension.IsAvailable 写
/// <c>EVENTS-READY</c> 再停表。
/// </remarks>
public sealed class EventProbePlugin : IPlugin
{
    private static readonly object LogGate = new();
    private static readonly List<IDisposable> Subscriptions = [];
    private static string _log = "";
    private static IPluginContext? _context;
    private static int _eventsWritten;
    private IDisposable? _poll;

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

    private static void Guarded(string kind, string detail, Action body)
    {
        try
        {
            body();
        }
        catch (Exception exception)
        {
            L($"EVENT-ERROR={exception.GetType().Name} kind=[{kind}] detail=[{detail}]");
        }
    }

    private static bool HasNative(IPlayerView player)
    {
        try
        {
            return player.NativeView is not null;
        }
        catch
        {
            return false;
        }
    }

    public ValueTask OnLoad(IPluginContext context, CancellationToken cancellationToken)
    {
        _context = context;
        Directory.CreateDirectory(context.DataDirectory);
        _log = Path.Combine(context.DataDirectory, "event-probe.txt");
        Subscriptions.Add(
            context.Events.Subscribe<PlayerJoinEvent>(e =>
                Guarded("join", "", () =>
                {
                    var player = e.Player;
                    L($"JOIN name=[{player.Name}] xuid=[{player.Xuid}] native=[{HasNative(player)}]");
                })
            )
        );
        Subscriptions.Add(
            context.Events.Subscribe<PlayerLeaveEvent>(e =>
                Guarded("leave", "", () =>
                {
                    var player = e.Player;
                    L($"LEAVE name=[{player.Name}] xuid=[{player.Xuid}]");
                })
            )
        );
        Subscriptions.Add(
            context.Events.Subscribe<PlayerChatEvent>(e =>
                Guarded("chat", e.Message, () =>
                {
                    var message = e.Message;
                    L($"CHAT name=[{e.Player.Name}] msg=[{message}]");
                    if (message.StartsWith("rewrite-me-", StringComparison.Ordinal))
                    {
                        e.Message = "REWRITTEN " + message;
                        L($"REWRITTEN to=[{e.Message}]");
                    }
                    else if (message.StartsWith("cancel-me-", StringComparison.Ordinal))
                    {
                        e.Cancel();
                        L($"CANCELLED msg=[{message}]");
                    }
                })
            )
        );
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken)
    {
        _poll = _context!.Scheduler.SchedulePeriodic(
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
            if (!EventExtension.IsAvailable || Volatile.Read(ref _eventsWritten) != 0)
            {
                return;
            }

            Interlocked.Exchange(ref _eventsWritten, 1);
            L("EVENTS-READY");
            _poll?.Dispose();
            _poll = null;
        });
    }

    public ValueTask<PluginHookResult> OnDisable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask OnUnload(CancellationToken cancellationToken)
    {
        _poll?.Dispose();
        _poll = null;
        foreach (var subscription in Subscriptions)
        {
            subscription.Dispose();
        }

        Subscriptions.Clear();
        return ValueTask.CompletedTask;
    }
}
