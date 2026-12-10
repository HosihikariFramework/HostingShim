using Hosihikari;
using Microsoft.Extensions.Logging;

[assembly: EntryPoint<Fixture.Beta.BetaPlugin>]

namespace Fixture.Beta;

/// <summary>依赖 alpha 的替身：卸载 alpha 必须被依赖者挡下。</summary>
public sealed class BetaPlugin : IPlugin
{
    public ValueTask OnLoad(IPluginContext context, CancellationToken cancellationToken)
    {
        context.Logger.LogInformation("beta loaded");
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask<PluginHookResult> OnDisable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask OnUnload(CancellationToken cancellationToken) => ValueTask.CompletedTask;
}
