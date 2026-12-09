using Hosihikari.Extension.Command;

namespace Hosihikari.Carrier.SelfHosted.Management;

/// <summary>把命令动词翻成管理器调用，一行一条回复；不抛到适配器边界之外。</summary>
internal static class PluginCommandDispatch
{
    private const string Usage = "usage: hosihikari <list|enable|disable|load|unload|reload> [name]";

    /// <summary>命令处理器入口。异常兜在这里，适配器不必认识它们。</summary>
    public static void Run(PluginManager manager, CommandContext context)
    {
        try
        {
            Dispatch(manager, context);
        }
        catch (Exception exception)
        {
            context.Reply($"{exception.GetType().Name}: {exception.Message}");
        }
    }

    private static void Dispatch(PluginManager manager, CommandContext context)
    {
        var verb = context.GetString("verb").Trim().ToLowerInvariant();
        var name = ReadName(context);

        switch (verb)
        {
            case "list":
                List(manager, context);
                return;
            case "enable":
            case "disable":
                Switch(manager, context, verb, name);
                return;
            case "load":
                Load(manager, context, name);
                return;
            case "unload":
                Unload(manager, context, name);
                return;
            case "reload":
                Reload(manager, context, name);
                return;
            default:
                context.Reply(Usage);
                return;
        }
    }

    private static string? ReadName(CommandContext context)
    {
        string? name;
        try
        {
            name = context.GetString("name").Trim();
        }
        catch (InvalidOperationException)
        {
            return null;
        }

        return string.IsNullOrEmpty(name) ? null : name;
    }

    private static bool RequireName(CommandContext context, string verb, string? name)
    {
        if (name is not null)
        {
            return true;
        }

        context.Reply($"usage: hosihikari {verb} <name>");
        return false;
    }

    /// <summary>包名只取一段目录名：不越出 plugins/，也认不出绝对路径。</summary>
    private static bool ValidName(CommandContext context, string verb, string? name)
    {
        if (!RequireName(context, verb, name))
        {
            return false;
        }

        if (name is "." or ".." || name!.IndexOfAny(['/', '\\']) >= 0)
        {
            context.Reply($"{verb} {name}: not a package name");
            return false;
        }

        return true;
    }

    private static void List(PluginManager manager, CommandContext context)
    {
        var plugins = manager.Plugins;
        if (plugins.Count == 0)
        {
            context.Reply("no plugins");
            return;
        }

        foreach (var plugin in plugins)
        {
            context.Reply(
                $"{plugin.Name} {plugin.Version ?? "-"} {plugin.State} "
                    + $"{(plugin.Enabled ? "enabled" : "disabled")} "
                    + $"{(plugin.IsLoader ? "loader" : "plugin")}"
            );
        }
    }

    private static void Switch(
        PluginManager manager,
        CommandContext context,
        string verb,
        string? name
    )
    {
        if (!ValidName(context, verb, name))
        {
            return;
        }

        if (!manager.TryGetPlugin(name!, out var plugin) || plugin.State != PluginState.Loaded)
        {
            context.Reply($"{verb} {name}: not loaded");
            return;
        }

        var enable = verb == "enable";
        if (plugin.Enabled == enable)
        {
            context.Reply($"already {(enable ? "enabled" : "disabled")}: {name}");
            return;
        }

        var ok = enable ? manager.Enable(name!) : manager.Disable(name!);
        context.Reply(ok ? $"ok: {verb} {name}" : $"refused: {verb} {name} (see the log)");
    }

    private static void Load(PluginManager manager, CommandContext context, string? name)
    {
        if (!ValidName(context, "load", name))
        {
            return;
        }

        if (manager.TryGetPlugin(name!, out _))
        {
            context.Reply($"already registered: {name}");
            return;
        }

        var package = Path.Combine(manager.PluginsRoot, name!);
        if (!Directory.Exists(package))
        {
            context.Reply($"load {name}: package not found");
            return;
        }

        context.Reply(
            manager.Load(package) ? $"ok: load {name}" : $"refused: load {name} (see the log)"
        );
    }

    private static void Unload(PluginManager manager, CommandContext context, string? name)
    {
        if (!ValidName(context, "unload", name))
        {
            return;
        }

        if (!manager.TryGetPlugin(name!, out var plugin))
        {
            context.Reply($"unload {name}: not loaded");
            return;
        }

        if (plugin.IsLoader)
        {
            context.Reply($"{name}: loader is pinned until restart");
            return;
        }

        var dependents = manager
            .Plugins.Where(loaded => loaded.State is PluginState.Loaded or PluginState.Detached)
            .Where(loaded => loaded.Dependencies.Any(dependency => dependency.Name == name))
            .Select(loaded => loaded.Name)
            .ToArray();
        if (dependents.Length > 0)
        {
            context.Reply($"{name}: required by: {string.Join(", ", dependents)}");
            return;
        }

        var result = manager.Unload(name!);
        context.Reply(
            result.Released
                ? $"ok: unload {name}"
                : $"unload {name}: {result.Error ?? result.Failure.ToString()}"
        );
    }

    private static void Reload(PluginManager manager, CommandContext context, string? name)
    {
        if (!ValidName(context, "reload", name))
        {
            return;
        }

        var result = manager.Reload(name!);
        if (result.Reloaded)
        {
            context.Reply($"ok: reload {name}");
            return;
        }

        context.Reply(
            result.NotSupported
                ? "reload is not supported here"
                : $"reload {name}: {result.Error ?? "failed"}"
        );
    }
}
