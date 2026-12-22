using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Clipboard2.Core.Sync;

namespace Clipboard2.Core.Sharing;

/// <summary>How a Wi-Fi network is secured (docs/features/sharing.md → Wi-Fi entries).</summary>
public enum WiFiSecurity { WPA, WPA2, WPA3, WEP, None }

public static class WiFiSecurities
{
    public static readonly WiFiSecurity[] All = Enum.GetValues<WiFiSecurity>();

    /// <summary>The value synced in <c>wifi.security</c>.</summary>
    public static string Raw(this WiFiSecurity security) => security == WiFiSecurity.None ? "none" : security.ToString();

    public static string Title(this WiFiSecurity security) => security == WiFiSecurity.None ? "None" : security.ToString();

    public static bool NeedsPassword(this WiFiSecurity security) => security != WiFiSecurity.None;

    /// <summary><c>T:</c> in the join string: every WPA flavour is <c>WPA</c> there.</summary>
    public static string QrType(this WiFiSecurity security) => security switch
    {
        WiFiSecurity.WPA or WiFiSecurity.WPA2 or WiFiSecurity.WPA3 => "WPA",
        WiFiSecurity.WEP => "WEP",
        _ => "nopass",
    };

    /// <summary>Unknown values (a newer client's) read as WPA2, the most common.</summary>
    public static WiFiSecurity Parse(string? raw) => raw switch
    {
        "WPA" => WiFiSecurity.WPA,
        "WPA3" => WiFiSecurity.WPA3,
        "WEP" => WiFiSecurity.WEP,
        "none" => WiFiSecurity.None,
        _ => WiFiSecurity.WPA2,
    };
}

/// <summary>What makes a secret a Wi-Fi network: <c>wifi</c> on a <c>secret</c> payload. Its value is the password.
/// On this PC it lives in the secret's kept payload fields (<see cref="ISecretVault.ReadExtras"/>), so syncing it needs
/// nothing new.</summary>
public sealed record WiFiInfo(string Ssid, WiFiSecurity Security = WiFiSecurity.WPA2, bool Hidden = false)
{
    public const string ExtrasKey = "wifi";

    /// <summary>The standard join string phones read from a QR code: <c>WIFI:T:WPA;S:&lt;ssid&gt;;P:&lt;password&gt;;H:true;;</c>,
    /// with <c>\ ; , : "</c> escaped.</summary>
    public string JoinString(string password)
    {
        var text = new StringBuilder("WIFI:T:").Append(Security.QrType()).Append(";S:").Append(Escape(Ssid)).Append(';');
        if (Security.NeedsPassword()) text.Append("P:").Append(Escape(password)).Append(';');
        if (Hidden) text.Append("H:true;");
        return text.Append(';').ToString();
    }

    public static string Escape(string text)
    {
        var escaped = new StringBuilder(text.Length);
        foreach (var c in text)
        {
            if (c is '\\' or ';' or ',' or ':' or '"') escaped.Append('\\');
            escaped.Append(c);
        }
        return escaped.ToString();
    }

    /// <summary><c>hidden</c> only when true.</summary>
    public JsonObject ToJson()
    {
        var json = new JsonObject { ["ssid"] = Ssid, ["security"] = Security.Raw() };
        if (Hidden) json["hidden"] = true;
        return json;
    }

    public static WiFiInfo? FromJson(JsonNode? node) =>
        node is JsonObject json && json["ssid"] is JsonValue ssid && ssid.TryGetValue<string>(out var name)
            ? new WiFiInfo(name, WiFiSecurities.Parse(json["security"] is JsonValue s && s.TryGetValue<string>(out var raw) ? raw : null),
                json["hidden"] is JsonValue h && h.TryGetValue<bool>(out var hidden) && hidden)
            : null;

    /// <summary>The network a secret's kept payload fields describe, or null for any other secret.</summary>
    public static WiFiInfo? FromExtras(string? extras) => Parse(extras) is { } json ? FromJson(json[ExtrasKey]) : null;

    /// <summary>The kept payload fields with <c>wifi</c> set to <paramref name="wifi"/> (removed with null), every other
    /// field as it was; null when nothing is left.</summary>
    public static string? WithExtras(string? extras, WiFiInfo? wifi)
    {
        var json = Parse(extras) ?? new JsonObject();
        json.Remove(ExtrasKey);
        if (wifi is not null) json[ExtrasKey] = wifi.ToJson();
        if (json.Count == 0) return null;
        var sorted = new JsonObject(json.OrderBy(p => p.Key, StringComparer.Ordinal).ToList()
            .Select(p => KeyValuePair.Create(p.Key, p.Value?.DeepClone())));
        return Encoding.UTF8.GetString(SyncPayload.Encode(sorted));
    }

    private static JsonObject? Parse(string? extras)
    {
        if (string.IsNullOrEmpty(extras)) return null;
        try { return JsonNode.Parse(extras) as JsonObject; }
        catch (JsonException) { return null; }
    }
}
