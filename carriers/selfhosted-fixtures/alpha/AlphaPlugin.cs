using Hosihikari;
using Microsoft.Extensions.Logging;

[assembly: EntryPoint<Fixture.Alpha.AlphaPlugin>]

namespace Fixture.Alpha;

/// <summary>自持态冒烟的第一枚替身：无依赖，供启停/重载/装卸断言用。</summary>
public sealed class AlphaPlugin : IPlugin
{
    public ValueTask OnLoad(IPluginContext context, CancellationToken cancellationToken)
    {
        context.Logger.LogInformation("alpha loaded");
        return ValueTask.CompletedTask;
    }

    public ValueTask<PluginHookResult> OnEnable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask<PluginHookResult> OnDisable(CancellationToken cancellationToken) =>
        ValueTask.FromResult(PluginHookResult.Allow());

    public ValueTask OnUnload(CancellationToken cancellationToken) => ValueTask.CompletedTask;
}
