using Hosihikari;
using Hosihikari.Extension.Command;
using Hosihikari.Extension.Event;
using Hosihikari.Extension.UI;

[assembly: EntryPoint<Probe.ProbePlugin>]

namespace Probe;

/// <summary>投递探针：证明原生事件走到了插件，并记下视图取到的身份。</summary>
/// <remarks>
/// 订阅在 <c>OnLoad</c>，但要等 <c>OnEnable</c> 之后才有事件进来：作用域的闸门在
/// 启用成功后才打开，启用之前到期或到达的都被静默丢弃。脚本据此先等 <c>ENABLED</c>
/// 再让 bot 连入。
///
/// 记的是 <see cref="Hosihikari.Extension.Abstractions.IPlayerView"/> 的取值，不是
/// 原生对象本身的字段 —— 要验的正是投影视图这一层。
///
/// 聊天另有两条写入，用来证明契约不只是单向送达：
/// <list type="bullet">
/// <item>前缀 <c>rewrite-me</c>：改写 <c>Message</c>。适配器把它写回原生串，服务端随后的
/// 广播用的是改后的文本，所以客户端能收到 <c>REWRITTEN</c> 就说明写回真的发生了。</item>
/// <item>前缀 <c>cancel-me</c>：<c>Cancel()</c>。服务端不广播，客户端收不到原文。</item>
/// </list>
///
/// 另订一个聊天处理器并在 <c>OnEnable</c> 里释放，它必须一次都不触发 —— 用来证明
/// 释放掉的订阅确实停止投递，而不是计数器被随便什么东西打满。
/// </remarks>
public sealed class ProbePlugin : IPlugin
{
    private static string _log = "";

    private static void L(string line)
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

    private IDisposable? _dropped;
    private ICommandRegistration? _command;
    private ICommandRegistration? _flagged;
    private ICommandRegistration? _form;
    private ICommandRegistration? _cancel;

    private static void Run(CommandContext context)
    {
        // 参数读不出来会抛，就地记下异常名，别让它变成一条没有下文的失败。
        string count, word;
        try
        {
            count = context.GetInt("count").ToString();
            word = context.GetString("word");
        }
        catch (Exception exception)
        {
            L($"CMD-ERROR={exception.GetType().Name}");
            return;
        }

        L($"CMD name=[{context.Sender.Name}] count=[{count}] word=[{word}] player=[{context.Sender.Player?.Name ?? "null"}]");
        // A managed exception cannot unwind out of the reverse P/Invoke, so the adapter has to
        // catch it and write the error into the output itself; "boom" exercises that boundary.
        if (word == "boom")
        {
            throw new InvalidOperationException("boom");
        }
        context.Reply("CMD-OK");
    }

    private static void RunFlagged(CommandContext context)
    {
        // 必填 mark 读不出来照样就地记异常名。
        string mark;
        try
        {
            mark = context.GetString("mark");
        }
        catch (Exception exception)
        {
            L($"FLAG-ERROR={exception.GetType().Name}");
            return;
        }

        L($"CMD-FLAG name=[{context.Sender.Name}] player=[{context.Sender.Player?.Name ?? "null"}] mark=[{mark}]");
        context.Reply("FLAG-OK");
    }

    private static void RunForm(CommandContext context) => ShowForm(context, "probe-form");

    private static void RunCancel(CommandContext context) => ShowForm(context, "probe-cancel");

    private static void ShowForm(CommandContext context, string kind)
    {
        // 表单回调晚于命令调用栈到达，Reply 的输出指针到那时已失效，所以回调只写日志。
        string mark;
        try
        {
            mark = context.GetString("mark");
        }
        catch (Exception exception)
        {
            L($"FORM-ERROR={exception.GetType().Name} kind=[{kind}]");
            return;
        }

        var player = context.Sender.Player;
        if (player is null)
        {
            L($"FORM-ERROR=no-player kind=[{kind}]");
            return;
        }

        try
        {
            UiExtension.ShowActionForm(
                player,
                new ActionFormDefinition(
                    $"{kind} {mark}",
                    "Pick one",
                    [
                        new ActionButtonDefinition("First"),
                        new ActionButtonDefinition("Second", "textures/items/apple"),
                    ]
                ),
                response => L($"FORM-SUBMIT kind=[{kind}] index=[{response.ButtonIndex}] mark=[{mark}]"),
                () => L($"FORM-CLOSE kind=[{kind}] mark=[{mark}]")
            );
            L($"FORM-SHOWN kind=[{kind}] name=[{context.Sender.Name}] mark=[{mark}]");
        }
        catch (Exception exception)
        {
            L($"FORM-ERROR={exception.GetType().Name} kind=[{kind}]");
        }
    }

    public ValueTask OnLoad(IPluginContext context, CancellationToken token)
    {
        _log = Path.Combine(context.DataDirectory, "delivered.txt");
        context.Events.Subscribe<PlayerJoinEvent>(e =>
            L($"JOIN name=[{e.Player.Name}] xuid=[{e.Player.Xuid}] native=[{e.Player.NativeView?.GetType().Name ?? "null"}]")
        );
        context.Events.Subscribe<PlayerLeaveEvent>(e => L($"LEAVE name=[{e.Player.Name}]"));
        context.Events.Subscribe<PlayerChatEvent>(OnChat);
        _dropped = context.Events.Subscribe<PlayerChatEvent>(e =>
            L($"CHAT-DROPPED name=[{e.Player.Name}] msg=[{e.Message}]")
        );
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken token)
    {
        // Released before ENABLED is written, so the marker the script waits on also marks
        // the drop: anything the dropped handler saw would have to appear before it.
        _dropped?.Dispose();
        _dropped = null;
        // Registered before ENABLED so the marker doubles as "the command is live": the driver
        // sends it straight after.
        _command = CommandExtension.Register(
            new CommandDefinition(
                "probe-cmd",
                "delivery probe command",
                CommandPermission.Any,
                [
                    new CommandArgument("count", CommandArgumentKind.Integer),
                    new CommandArgument("word", CommandArgumentKind.String, false),
                ]
            ),
            Run
        );
        // flag 投影与 post-dispose：probe-flagged 必须能从玩家直跑、且被 ExecuteDisallowed 拦在
        // execute as 之外；probe-gone 注册后立刻释放，之后控制台再跑必须得到 tombstone 应答。
        _flagged = CommandExtension.Register(
            new CommandDefinition(
                "probe-flagged",
                "flag probe command",
                CommandPermission.Any,
                [new CommandArgument("mark", CommandArgumentKind.String)],
                CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
            ),
            RunFlagged
        );
        CommandExtension
            .Register(
                new CommandDefinition("probe-gone", "disposed probe command", CommandPermission.Any),
                context => L($"GONE name=[{context.Sender.Name}]")
            )
            .Dispose();
        // UI 适配器：表单标题带本轮 mark，bot 收到 modal_form_request 后按 form_id 应答。
        _form = CommandExtension.Register(
            new CommandDefinition(
                "probe-form",
                "ui probe form",
                CommandPermission.Any,
                [new CommandArgument("mark", CommandArgumentKind.String)]
            ),
            RunForm
        );
        _cancel = CommandExtension.Register(
            new CommandDefinition(
                "probe-cancel",
                "ui probe cancel",
                CommandPermission.Any,
                [new CommandArgument("mark", CommandArgumentKind.String)]
            ),
            RunCancel
        );
        L("ENABLED");
        return ValueTask.FromResult(PluginHookResult.Allow());
    }

    public ValueTask<PluginHookResult> OnDisable(CancellationToken token) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask OnUnload(CancellationToken token)
    {
        _command?.Dispose();
        _command = null;
        _flagged?.Dispose();
        _flagged = null;
        _form?.Dispose();
        _form = null;
        _cancel?.Dispose();
        _cancel = null;
        _dropped?.Dispose();
        _dropped = null;
        return ValueTask.CompletedTask;
    }

    private static void OnChat(PlayerChatEvent e)
    {
        L($"CHAT name=[{e.Player.Name}] msg=[{e.Message}]");

        if (e.Message.StartsWith("rewrite-me", StringComparison.Ordinal))
        {
            e.Message = "REWRITTEN " + e.Message;
            L($"REWRITTEN to=[{e.Message}]");
        }
        else if (e.Message.StartsWith("cancel-me", StringComparison.Ordinal))
        {
            e.Cancel();
            L($"CANCELLED msg=[{e.Message}]");
        }
    }
}
