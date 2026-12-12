using System;
using System.Collections.Generic;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using Hosihikari;
using Hosihikari.Extension.Abstractions;
using Hosihikari.Extension.Command;
using Hosihikari.Extension.UI;

[assembly: EntryPoint<Fixture.UiProbe.UiProbePlugin>]

namespace Fixture.UiProbe;

/// <summary>自持态 UI 冒烟探针：证明表单真的走到了自持态适配器。</summary>
/// <remarks>
/// 命令 <c>ui form|message|modal|cancel &lt;mark&gt;</c> 一律由 bot 经 command_request
/// 以玩家来源驱动；控制台来源另跑一条，必须记 <c>NO-PLAYER</c>。标题带
/// <c>probe-form</c>/<c>probe-message</c>/<c>probe-modal</c>/<c>probe-cancel</c>
/// 前缀，bot 按前缀分派。
///
/// 动作表单固定 [header,label,divider,button,button]，bot 答元素序号 4（第二个按钮）；
/// 显示后再追问一次更新，本载体必须拒绝（UPDATE-REFUSED）。每条回调先记句柄已死。
/// 命令服务与 UI 服务由载体组件在启用期注册，插件自己的启用可能更早，所以两者都轮询
/// <c>IsAvailable</c>，写完 COMMANDS-READY / UI-READY 再停表。
///
/// 每条回调与 Show 体都套 <see cref="Guarded"/>：异常只落 FORM-ERROR，不漏进反向 P/Invoke。
/// </remarks>
public sealed class UiProbePlugin : IPlugin
{
    private static readonly object LogGate = new();
    private static readonly List<IFormHandle> Handles = [];
    private static readonly List<IDisposable> Timers = [];
    private static string _log = "";
    private static IPluginContext? _context;
    private static int _uiWritten;
    private static int _commandsWritten;
    private static ICommandRegistration? _ui;

    private IDisposable? _uiPoll;
    private IDisposable? _commandPoll;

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
        _log = Path.Combine(context.DataDirectory, "ui-probe.txt");
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken)
    {
        // 排下的表要等钩子返回、闸门打开后才开始跑；命中即停。
        _uiPoll = _context!.Scheduler.SchedulePeriodic(TimeSpan.FromMilliseconds(200), CheckUiReady);
        _commandPoll = _context.Scheduler.SchedulePeriodic(
            TimeSpan.FromMilliseconds(200),
            CheckCommandsReady
        );
        L("ENABLED");
        return ValueTask.FromResult(PluginHookResult.Allow());
    }

    private void CheckUiReady()
    {
        Guarded("ui-ready", "", () =>
        {
            if (!UiExtension.IsAvailable || Interlocked.Exchange(ref _uiWritten, 1) != 0)
            {
                return;
            }

            L("UI-READY");
            _uiPoll?.Dispose();
            _uiPoll = null;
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

            _ui = CommandExtension.Register(
                new CommandDefinition(
                    "ui",
                    "shows a probe form: form|message|modal|cancel <mark>",
                    CommandPermission.Any,
                    [
                        new CommandArgument("kind", CommandArgumentKind.String),
                        new CommandArgument("mark", CommandArgumentKind.String),
                    ],
                    CommandFlag.NotCheat | CommandFlag.ExecuteDisallowed
                ),
                OnUi
            );

            Interlocked.Exchange(ref _commandsWritten, 1);
            L("COMMANDS-READY");
            _commandPoll?.Dispose();
            _commandPoll = null;
        });
    }

    private static void OnUi(CommandContext context)
    {
        var kind = context.GetString("kind");
        var mark = context.GetString("mark");
        var player = context.Sender.Player;
        L(
            $"UI name=[{context.Sender.Name}] kind=[{kind}] mark=[{mark}] player=[{player is not null}] actor=[{context.Sender.IsActor}]"
        );
        if (player is null)
        {
            L($"NO-PLAYER kind=[{kind}] mark=[{mark}]");
            context.Reply("UI-NOPLAYER " + mark);
            return;
        }

        Guarded(kind, mark, () =>
        {
            switch (kind)
            {
                case "form":
                    ShowAction(player, "probe-form", mark);
                    break;
                case "message":
                    ShowMessage(player, mark);
                    break;
                case "modal":
                    ShowModal(player, mark);
                    break;
                case "cancel":
                    ShowAction(player, "probe-cancel", mark);
                    break;
                default:
                    L($"BAD-KIND kind=[{kind}] mark=[{mark}]");
                    break;
            }

            context.Reply($"UI-OK kind=[{kind}] mark=[{mark}]");
        });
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

        // 只给 probe-form 追问一次更新：本载体没有表单侧状态，必须被拒。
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
        _uiPoll?.Dispose();
        _uiPoll = null;
        _commandPoll?.Dispose();
        _commandPoll = null;
        _ui?.Dispose();
        _ui = null;
        lock (Timers)
        {
            foreach (var timer in Timers)
            {
                timer.Dispose();
            }

            Timers.Clear();
        }

        return ValueTask.CompletedTask;
    }
}
