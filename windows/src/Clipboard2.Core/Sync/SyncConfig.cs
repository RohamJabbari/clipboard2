namespace Clipboard2.Core.Sync;

/// <summary>Endpoints and keys for cloud sync (docs/sync/PROTOCOL.md → Endpoints).</summary>
public static class SyncConfig
{
    public const string DefaultApiBaseUrl = "https://originkit.net/clipboard2";
    // The server's old Tailscale Funnel address: a setting still holding it follows the move.
    const string MovedFrom = "https://origin.tail9bf9d6.ts.net/clipboard2";

    /// <summary>The settings override (debug) wins over the built-in base URL.</summary>
    public static string ApiBaseUrl(Settings settings) =>
        string.IsNullOrWhiteSpace(settings.SyncApiBaseUrl) || settings.SyncApiBaseUrl.Trim().TrimEnd('/') == MovedFrom ? DefaultApiBaseUrl : settings.SyncApiBaseUrl.Trim().TrimEnd('/');

    /// <summary>Shared client for all sync traffic; tests pass their own handler instead.</summary>
    public static readonly HttpClient Http = new() { Timeout = TimeSpan.FromMinutes(2) };
}
