using Hosihikari.Extension.Command;
using Microsoft.Extensions.Logging;

namespace Hosihikari.Carrier.SelfHosted.Management;

/// <summary>
/// 自持态的操作员命令面（FX-0068）：`hosihikari list|enable|disable|load|unload|reload`。
/// 注册晚一步都行，所以适配器组件排在前面；拿不到管理器或适配器时只警告，不拖垮启动。
/// </summary>
public sealed class ManagementServiceComponent : ICarrierComponent
{
    /// <summary>命令名。注册是进程生命期的，插件再注册同名会换掉处理器。</summary>
    public const string CommandName = "hosihikari";

    private ICommandRegistration? _registration;

    /// <inheritdoc />
    public ValueTask StartAsync(ICarrierComponentContext context, CancellationToken token)
    {
        if (
            context.CarrierServices.GetService(typeof(PluginManagerAccessor))
            is not PluginManagerAccessor { Manager: { } manager }
        )
        {
            context.Logger.LogWarning(
                "The core exposes no plugin manager; {Command} is not registered.",
                CommandName
            );
            return ValueTask.CompletedTask;
        }

        if (!manager.OwnsPluginSet)
        {
            context.Logger.LogWarning(
                "The plugin set is parented; {Command} is not registered.",
                CommandName
            );
            return ValueTask.CompletedTask;
        }

        try
        {
            var service = CommandExtension.Service;
            if (!service.IsAvailable)
            {
                context.Logger.LogWarning(
                    "No command adapter is present; {Command} is not registered.",
                    CommandName
                );
                return ValueTask.CompletedTask;
            }

            _registration = service.Register(
                new CommandDefinition(
                    CommandName,
                    "Manage plugins: list, enable, disable, load, unload, reload.",
                    CommandPermission.Admin,
                    [
                        new CommandArgument("verb", CommandArgumentKind.String),
                        new CommandArgument("name", CommandArgumentKind.String, Required: false),
                    ],
                    // 载体不支持这个标志时不带，支持面以契约为准。
                    service.SupportedFlags & CommandFlag.NotCheat
                ),
                command => PluginCommandDispatch.Run(manager, command)
            );
            context.Logger.LogInformation("{Command} registered.", CommandName);
        }
        catch (Exception exception)
        {
            // 可选的操作员命令失败不该把整次启动带走。
            context.Logger.LogError(exception, "{Command} could not be registered.", CommandName);
        }

        return ValueTask.CompletedTask;
    }

    /// <inheritdoc />
    public ValueTask StopAsync(CancellationToken token)
    {
        _registration?.Dispose();
        _registration = null;
        return ValueTask.CompletedTask;
    }
}
