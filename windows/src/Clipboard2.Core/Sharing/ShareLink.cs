using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Clipboard2.Core.Sync;

namespace Clipboard2.Core.Sharing;

// Share links (docs/features/sharing.md → Share links): one item sealed with a fresh key, only the ciphertext
// uploaded, the key carried in the link's fragment, which never reaches the server.

/// <summary>How the server stores a share: small JSON, or a header followed by a file's bytes.</summary>
public enum ShareKind { Text, File }

/// <summary>How long a link works, in milliseconds.</summary>
public enum ShareExpiry : long { Hour = 3_600_000, Day = 86_400_000, Week = 604_800_000 }

public static class ShareOptions
{
    public static readonly ShareExpiry[] Expiries = [ShareExpiry.Hour, ShareExpiry.Day, ShareExpiry.Week];

    public static string Raw(this ShareKind kind) => kind == ShareKind.File ? "file" : "text";

    public static string Title(this ShareExpiry expiry) => expiry switch
    {
        ShareExpiry.Hour => "1 hour",
        ShareExpiry.Week => "7 days",
        _ => "24 hours",
    };
}

/// <summary>What the user shares.</summary>
public abstract record ShareItem
{
    public sealed record Text(string Value) : ShareItem;
    public sealed record Secret(string Name, string Value) : ShareItem;
    public sealed record Password(string Name, string? Username, string Value, IReadOnlyList<string> Urls, string? Notes) : ShareItem;
    public sealed record WiFi(string Name, WiFiInfo Network, string Value) : ShareItem;
    public sealed record Image(string Name, string Mime, byte[] Data) : ShareItem;
    public sealed record File(string Name, string Mime, byte[] Data) : ShareItem;

    /// <summary>A secret as it's shared: a Wi-Fi network or a password (a username or sites among its kept payload
    /// fields, as the Mac and iPhone write them), else a plain secret.</summary>
    public static ShareItem ForSecret(string name, string value, string? extras)
    {
        if (WiFiInfo.FromExtras(extras) is { } network) return new WiFi(name, network, value);
        JsonObject? fields = null;
        try { fields = string.IsNullOrEmpty(extras) ? null : JsonNode.Parse(extras) as JsonObject; }
        catch (System.Text.Json.JsonException) { }
        static string? Field(JsonObject? json, string key) => json?[key] is JsonValue v && v.TryGetValue<string>(out var s) && s.Length > 0 ? s : null;
        var urls = (fields?["urls"] as JsonArray ?? []).Select(u => u is JsonValue v && v.TryGetValue<string>(out var s) ? s : null)
            .OfType<string>().Where(u => u.Length > 0).ToList();
        var username = Field(fields, "username");
        return username is not null || urls.Count > 0 ? new Password(name, username, value, urls, Field(fields, "notes")) : new Secret(name, value);
    }

    public ShareKind Kind => this is Image or File ? ShareKind.File : ShareKind.Text;

    /// <summary>Passwords, secrets and networks are one-time unless the user says otherwise; copies aren't.</summary>
    public bool IsSecret => this is Secret or Password or WiFi;

    public byte[]? FileData => this switch
    {
        Image i => i.Data,
        File f => f.Data,
        _ => null,
    };

    /// <summary>The header JSON, in the field order of docs/sync/test-vectors.json → share; empty fields are left out.
    /// <paramref name="qrPng"/> draws a Wi-Fi network's join code (one pixel per module).</summary>
    public JsonObject Header(Func<string, byte[]>? qrPng = null)
    {
        var json = new JsonObject { ["v"] = 1 };
        void Put(string key, JsonNode? value)
        {
            if (value is not null) json[key] = value;
        }
        static string? NonEmpty(string? text) => string.IsNullOrEmpty(text) ? null : text;
        switch (this)
        {
            case Text t:
                Put("type", "text");
                Put("text", t.Value);
                break;
            case Secret s:
                Put("type", "secret");
                Put("name", NonEmpty(s.Name));
                Put("value", s.Value);
                break;
            case Password p:
                Put("type", "password");
                Put("name", NonEmpty(p.Name));
                Put("username", NonEmpty(p.Username));
                Put("password", p.Value);
                Put("urls", p.Urls.Count == 0 ? null : new JsonArray([.. p.Urls.Select(u => (JsonNode?)u)]));
                Put("notes", NonEmpty(p.Notes));
                break;
            case WiFi w:
                Put("type", "wifi");
                Put("name", NonEmpty(w.Name));
                Put("ssid", w.Network.Ssid);
                Put("password", w.Network.Security.NeedsPassword() ? w.Value : null);
                Put("security", w.Network.Security.Raw());
                Put("hidden", w.Network.Hidden ? true : null);
                var join = w.Network.JoinString(w.Value);
                Put("qr", Convert.ToBase64String(qrPng is null ? QrCodes.ModulePng(join) : qrPng(join)));
                break;
            case Image i:
                Put("type", "image");
                Put("name", i.Name);
                Put("mime", i.Mime);
                Put("size", i.Data.Length);
                break;
            case File f:
                Put("type", "file");
                Put("name", f.Name);
                Put("mime", f.Mime);
                Put("size", f.Data.Length);
                break;
        }
        return json;
    }
}

/// <summary>Too much to share: at most 64 KiB of text or a 10 MiB file.</summary>
public sealed class ShareTooLargeException() : Exception("Too large to share.");

/// <summary>A link that isn't a share link, or lost part of its key.</summary>
public sealed class BadShareLinkException() : Exception("Not a share link.");

public static class ShareCrypto
{
    /// <summary>Largest plaintext the server takes, per kind (it adds the AEAD overhead itself).</summary>
    public const int MaxTextBytes = 64 * 1024, MaxFileBytes = 10 * 1024 * 1024;

    public static string Aad(ShareKind kind) => "c2/share/v1/" + kind.Raw();

    /// <summary><c>text</c>: the header JSON. <c>file</c>: the header JSON, a zero byte, then the file.</summary>
    public static byte[] Plaintext(byte[] header, byte[]? file) => file is null ? header : [.. header, 0, .. file];

    public static byte[] Plaintext(ShareItem item, Func<string, byte[]>? qrPng = null)
    {
        var data = Plaintext(SyncPayload.Encode(item.Header(qrPng)), item.FileData);
        if (data.Length > (item.Kind == ShareKind.Text ? MaxTextBytes : MaxFileBytes)) throw new ShareTooLargeException();
        return data;
    }

    /// <summary>A fresh random key for one share.</summary>
    public static byte[] NewKey() => RandomNumberGenerator.GetBytes(SyncCrypto.KeySize);

    public static byte[] Seal(byte[] plaintext, ShareKind kind, byte[] key, byte[]? nonce = null) =>
        SyncCrypto.Seal(key, plaintext, Aad(kind), nonce);

    /// <summary>The header JSON and (for files) the bytes after it.</summary>
    public static (JsonObject Header, byte[]? File) Open(byte[] sealedValue, ShareKind kind, byte[] key)
    {
        var plaintext = SyncCrypto.Open(key, sealedValue, Aad(kind));
        var split = kind == ShareKind.File ? Array.IndexOf(plaintext, (byte)0) : -1;
        var json = split >= 0 ? plaintext[..split] : plaintext;
        var file = split >= 0 ? plaintext[(split + 1)..] : null;
        return (JsonNode.Parse(json) as JsonObject ?? throw new BadShareLinkException(), file);
    }

    /// <summary><c>&lt;API base&gt;/s/&lt;id&gt;#k=&lt;base64url key&gt;</c>, plus <c>&amp;o=1</c> for one-time links
    /// (the page asks before opening those).</summary>
    public static string Link(string apiBase, string id, byte[] key, bool oneTime) =>
        $"{apiBase.TrimEnd('/')}/s/{id}#k={Base64Url(key)}" + (oneTime ? "&o=1" : "");

    /// <summary>The id, key and one-time flag of a link.</summary>
    public static (string Id, byte[] Key, bool OneTime) Parse(string link)
    {
        if (!Uri.TryCreate(link, UriKind.Absolute, out var uri) || uri.Fragment.Length < 2) throw new BadShareLinkException();
        var fields = new Dictionary<string, string>();
        foreach (var pair in uri.Fragment[1..].Split('&'))
            if (pair.Split('=', 2) is [var name, var value]) fields[name] = value;
        if (fields.GetValueOrDefault("k") is not { } k || FromBase64Url(k) is not { Length: SyncCrypto.KeySize } key)
            throw new BadShareLinkException();
        return (uri.Segments[^1].TrimEnd('/'), key, fields.GetValueOrDefault("o") == "1");
    }

    /// <summary>RFC 4648 §5 without padding.</summary>
    public static string Base64Url(byte[] data) => Convert.ToBase64String(data).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    public static byte[]? FromBase64Url(string text)
    {
        var base64 = text.Replace('-', '+').Replace('_', '/');
        base64 += new string('=', (4 - base64.Length % 4) % 4);
        try { return Convert.FromBase64String(base64); }
        catch (FormatException) { return null; }
    }
}

/// <summary><c>POST /v1/shares</c>: the new share's id and when it stops working (ms since 1970).</summary>
public sealed record CreatedShare(string Id, long ExpiresAt);

/// <summary>Uploads a sealed share (docs/features/sharing.md → API); the key never goes with it.</summary>
public interface IShareUploader
{
    Task<CreatedShare> CreateShareAsync(ShareKind kind, byte[] sealedValue, long expiresIn, bool oneTime, CancellationToken ct = default);
}

/// <summary>A link made: what to show, copy and send.</summary>
public sealed record MadeShare(string Url, DateTime ExpiresAt, bool OneTime);

/// <summary>Seals an item, uploads the ciphertext and builds its link.</summary>
public sealed class ShareLinkMaker(IShareUploader uploader, Func<string> apiBase)
{
    public async Task<MadeShare> MakeAsync(ShareItem item, ShareExpiry expiry, bool oneTime, CancellationToken ct = default)
    {
        var key = ShareCrypto.NewKey();
        var sealedValue = ShareCrypto.Seal(ShareCrypto.Plaintext(item), item.Kind, key);
        var created = await uploader.CreateShareAsync(item.Kind, sealedValue, (long)expiry, oneTime, ct);
        return new MadeShare(ShareCrypto.Link(apiBase(), created.Id, key, oneTime), SyncPayload.FromMillis(created.ExpiresAt), oneTime);
    }
}

/// <summary>One item on its way to a share link, as the panel's Share Link pane shows it: the options, then the link
/// (docs/features/sharing.md → In the apps).</summary>
public sealed class ShareLinkDraft(ShareItem item, string title)
{
    public ShareItem Item { get; } = item;
    /// <summary>What's being shared, for the heading ("Home Wi-Fi", "Text").</summary>
    public string Title { get; } = title;
    public bool OneTime { get; set; } = item.IsSecret;
    public ShareExpiry Expiry { get; set; } = ShareExpiry.Day;
    public MadeShare? Made { get; private set; }
    public bool IsWorking { get; private set; }
    public string? Error { get; private set; }

    /// <summary>Seals and uploads once; a second call while it runs (or after) does nothing.</summary>
    public async Task CreateAsync(Func<ShareItem, ShareExpiry, bool, Task<MadeShare>> make)
    {
        if (Made is not null || IsWorking) return;
        IsWorking = true;
        Error = null;
        try { Made = await make(Item, Expiry, OneTime); }
        catch (Exception ex) when (ex is not OperationCanceledException) { Error = Message(ex); }
        finally { IsWorking = false; }
    }

    /// <summary>The next or previous expiry (←/→ in the pane), until the link is made.</summary>
    public void StepExpiry(int delta)
    {
        if (Made is not null) return;
        var i = Array.IndexOf(ShareOptions.Expiries, Expiry);
        Expiry = ShareOptions.Expiries[Math.Clamp(i + delta, 0, ShareOptions.Expiries.Length - 1)];
    }

    public string Summary => Made is not { } made ? ""
        : (made.OneTime ? "Opens once, until " : "Works until ") + made.ExpiresAt.ToLocalTime().ToString("g") + ".";

    public static string Message(Exception error) => error switch
    {
        ShareTooLargeException => "Too large to share: at most 64 KB of text or a 10 MB image.",
        SyncApiException { Code: "not_found" } => "This sync server doesn't have share links yet.",
        SyncApiException { Code: "quota_exceeded" } => "Too many open links. Older ones free up when they expire.",
        SyncApiException { Code: "too_large" } => "Too large to share.",
        SyncApiException { Code: "unauthenticated" } => "Sign in to sync first.",
        SyncApiException { Code: "rate_limited" } => "Too many requests. Try again in a moment.",
        SyncApiException { Code: "network" } => "Couldn't reach the sync server.",
        _ => "Couldn't make the link.",
    };
}
