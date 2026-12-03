using System.IO.Compression;
using System.Text;
using System.Text.Json.Nodes;
using Clipboard2.Core.Sharing;
using Clipboard2.Core.Sync;
using Microsoft.Data.Sqlite;

namespace Clipboard2.Core.Tests;

/// <summary>Share links and Wi-Fi networks against docs/sync/test-vectors.json → share (docs/features/sharing.md).</summary>
public sealed class ShareVectorTests
{
    private static readonly JsonObject V = SyncCryptoVectorTests.Load()["share"]!.AsObject();

    private static byte[] B(JsonNode? node) => Convert.FromBase64String(node!.GetValue<string>());
    private static string S(JsonNode? node) => node!.GetValue<string>();

    /// <summary>The items the vectors were made from, in their order.</summary>
    private static readonly ShareItem[] Items =
    [
        new ShareItem.Text("Meeting at 3 — Zimmer 4 ✓"),
        new ShareItem.Password("GitHub", "me@example.com", "correct-horse", ["github.com"], null),
        new ShareItem.WiFi("Home", new WiFiInfo("Home;Net", WiFiSecurity.WPA2, Hidden: true), "p@ss:word"),
        new ShareItem.Image("dot.png", "image/png", Convert.FromBase64String("iVBORw==")),
    ];

    /// <summary>The vectors carry a fixed stand-in for the Wi-Fi QR PNG.</summary>
    private static byte[] VectorQr(string _) => Convert.FromBase64String("iVBORw0KGgo=");

    [Fact]
    public void ItemsSealToTheVectors()
    {
        var key = B(V["key"]);
        var nonce = B(V["nonce"]);
        var vectors = V["items"]!.AsArray();
        Assert.Equal(vectors.Count, Items.Length);
        for (var i = 0; i < Items.Length; i++)
        {
            var v = vectors[i]!;
            var item = Items[i];
            Assert.Equal(S(v["kind"]), item.Kind.Raw());
            Assert.Equal(S(v["aad"]), ShareCrypto.Aad(item.Kind));
            Assert.Equal(S(v["header"]), Encoding.UTF8.GetString(SyncPayload.Encode(item.Header(VectorQr))));
            var plaintext = ShareCrypto.Plaintext(item, VectorQr);
            Assert.Equal(B(v["plaintext"]), plaintext);
            Assert.Equal(B(v["sealed"]), ShareCrypto.Seal(plaintext, item.Kind, key, nonce));

            var (header, file) = ShareCrypto.Open(B(v["sealed"]), item.Kind, key);
            Assert.Equal(S(v["header"]), Encoding.UTF8.GetString(SyncPayload.Encode(header)));
            if (v["file"] is { } expected) Assert.Equal(B(expected), file);
            else Assert.Null(file);
        }
    }

    [Fact]
    public void LinksCarryTheKeyInTheFragment()
    {
        var link = V["link"]!;
        var key = B(V["key"]);
        Assert.Equal(S(V["keyBase64url"]), ShareCrypto.Base64Url(key));
        Assert.Equal(key, ShareCrypto.FromBase64Url(S(V["keyBase64url"])));
        var url = ShareCrypto.Link(S(link["base"]), S(link["id"]), key, link["oneTime"]!.GetValue<bool>());
        Assert.Equal(S(link["url"]), url);
        Assert.Equal(S(link["url"]), ShareCrypto.Link(S(link["base"]) + "/", S(link["id"]), key, oneTime: true));

        var (id, parsedKey, oneTime) = ShareCrypto.Parse(url);
        Assert.Equal(S(link["id"]), id);
        Assert.Equal(key, parsedKey);
        Assert.True(oneTime);
        Assert.False(ShareCrypto.Parse(ShareCrypto.Link(S(link["base"]), "abc", key, oneTime: false)).OneTime);
        Assert.Throws<BadShareLinkException>(() => ShareCrypto.Parse(S(link["base"]) + "/s/abc"));
        Assert.Throws<BadShareLinkException>(() => ShareCrypto.Parse(S(link["base"]) + "/s/abc#k=short"));
    }

    [Fact]
    public void WiFiJoinStringsMatchTheVectors()
    {
        foreach (var v in V["wifi"]!.AsArray())
        {
            var network = new WiFiInfo(S(v!["ssid"]), WiFiSecurities.Parse(S(v["security"])), v["hidden"]!.GetValue<bool>());
            Assert.Equal(S(v["qr"]), network.JoinString(S(v["password"])));
            Assert.Equal(S(v["security"]), network.Security.Raw());
        }
        Assert.Equal(WiFiSecurity.WPA2, WiFiSecurities.Parse("WPA4"));
    }
}

public sealed class ShareLinkTests
{
    private sealed class FakeUploader : IShareUploader
    {
        public (ShareKind Kind, byte[] Sealed, long ExpiresIn, bool OneTime)? Last { get; private set; }
        public Exception? Failure { get; set; }

        public Task<CreatedShare> CreateShareAsync(ShareKind kind, byte[] sealedValue, long expiresIn, bool oneTime, CancellationToken ct = default)
        {
            if (Failure is { } failure) return Task.FromException<CreatedShare>(failure);
            Last = (kind, sealedValue, expiresIn, oneTime);
            return Task.FromResult(new CreatedShare("AAECAwQFBgcICQoLDA0ODw", 1_800_000_000_000));
        }
    }

    [Fact]
    public async Task TheMakerUploadsOnlyCiphertextAndTheLinkOpensIt()
    {
        var uploader = new FakeUploader();
        var maker = new ShareLinkMaker(uploader, () => "https://originkit.net/clipboard2");
        var made = await maker.MakeAsync(new ShareItem.Secret("Database", "hunter2"), ShareExpiry.Hour, oneTime: true);

        Assert.StartsWith("https://originkit.net/clipboard2/s/AAECAwQFBgcICQoLDA0ODw#k=", made.Url);
        Assert.EndsWith("&o=1", made.Url);
        Assert.Equal(SyncPayload.FromMillis(1_800_000_000_000), made.ExpiresAt);
        var (kind, sealedValue, expiresIn, oneTime) = uploader.Last!.Value;
        Assert.Equal((ShareKind.Text, 3_600_000L, true), (kind, expiresIn, oneTime));
        Assert.DoesNotContain("hunter2", Encoding.UTF8.GetString(sealedValue));

        var (_, key, _) = ShareCrypto.Parse(made.Url);
        var (header, file) = ShareCrypto.Open(sealedValue, ShareKind.Text, key);
        Assert.Equal("""{"v":1,"type":"secret","name":"Database","value":"hunter2"}""", Encoding.UTF8.GetString(SyncPayload.Encode(header)));
        Assert.Null(file);
    }

    [Fact]
    public void TooLargeItemsAreRefusedBeforeUploading()
    {
        Assert.Throws<ShareTooLargeException>(() => ShareCrypto.Plaintext(new ShareItem.Text(new string('a', ShareCrypto.MaxTextBytes))));
        Assert.Throws<ShareTooLargeException>(() => ShareCrypto.Plaintext(new ShareItem.Image("big.png", "image/png", new byte[ShareCrypto.MaxFileBytes])));
    }

    [Fact]
    public async Task TheDraftMakesOneLinkAndSaysWhatWentWrong()
    {
        var uploader = new FakeUploader();
        var maker = new ShareLinkMaker(uploader, () => "https://x/clipboard2");
        var secret = new ShareLinkDraft(new ShareItem.Secret("A", "b"), "A");
        Assert.True(secret.OneTime);   // secrets are one-time unless changed
        Assert.False(new ShareLinkDraft(new ShareItem.Text("t"), "Text").OneTime);
        secret.StepExpiry(1);
        Assert.Equal(ShareExpiry.Week, secret.Expiry);
        secret.StepExpiry(5);
        Assert.Equal(ShareExpiry.Week, secret.Expiry);
        await secret.CreateAsync((i, e, o) => maker.MakeAsync(i, e, o));
        Assert.NotNull(secret.Made);
        Assert.StartsWith("Opens once, until ", secret.Summary);
        var first = secret.Made;
        await secret.CreateAsync((i, e, o) => maker.MakeAsync(i, e, o));
        Assert.Same(first, secret.Made);
        secret.StepExpiry(-1);
        Assert.Equal(ShareExpiry.Week, secret.Expiry);   // fixed once made

        uploader.Failure = new SyncApiException(System.Net.HttpStatusCode.Forbidden, "quota_exceeded", "");
        var failing = new ShareLinkDraft(new ShareItem.Text("t"), "Text");
        await failing.CreateAsync((i, e, o) => maker.MakeAsync(i, e, o));
        Assert.Null(failing.Made);
        Assert.Equal("Too many open links. Older ones free up when they expire.", failing.Error);
        Assert.Equal("This sync server doesn't have share links yet.",
            ShareLinkDraft.Message(new SyncApiException(System.Net.HttpStatusCode.NotFound, "not_found", "")));
    }

    [Fact]
    public void SecretsShareAsWhatTheyAre()
    {
        var wifi = WiFiInfo.WithExtras(null, new WiFiInfo("Home", WiFiSecurity.WPA3));
        Assert.IsType<ShareItem.WiFi>(ShareItem.ForSecret("Home", "pw", wifi));
        var password = Assert.IsType<ShareItem.Password>(
            ShareItem.ForSecret("GitHub", "pw", """{"notes":"2FA on phone","urls":["github.com"],"username":"me"}"""));
        Assert.Equal(("me", "2FA on phone"), (password.Username, password.Notes));
        Assert.Equal(new[] { "github.com" }, password.Urls);
        Assert.IsType<ShareItem.Secret>(ShareItem.ForSecret("Token", "x", null));
        Assert.IsType<ShareItem.Secret>(ShareItem.ForSecret("Token", "x", "not json"));
        Assert.True(ShareItem.ForSecret("Token", "x", null).IsSecret);
        Assert.False(new ShareItem.Text("x").IsSecret);
    }

    [Fact]
    public void WiFiLivesAmongASecretsKeptFields()
    {
        var extras = WiFiInfo.WithExtras("""{"username":"me"}""", new WiFiInfo("Café", WiFiSecurity.None, Hidden: true));
        Assert.Equal("""{"username":"me","wifi":{"ssid":"Café","security":"none","hidden":true}}""", extras);
        Assert.Equal(new WiFiInfo("Café", WiFiSecurity.None, true), WiFiInfo.FromExtras(extras));
        Assert.Equal("""{"username":"me"}""", WiFiInfo.WithExtras(extras, null));
        Assert.Null(WiFiInfo.WithExtras("""{"wifi":{"ssid":"x"}}""", null));
        Assert.Equal(new WiFiInfo("x"), WiFiInfo.FromExtras("""{"wifi":{"ssid":"x","security":"WPA9"}}"""));
        Assert.Null(WiFiInfo.FromExtras("""{"username":"me"}"""));
    }

    [Fact]
    public void TheWiFiQrIsAPngWithOnePixelPerModule()
    {
        const string text = "WIFI:T:WPA;S:Home;P:secret123;;";
        var png = QrCodes.ModulePng(text);
        Assert.Equal(new byte[] { 0x89, (byte)'P', (byte)'N', (byte)'G', 0x0D, 0x0A, 0x1A, 0x0A }, png[..8]);
        var modules = QrCodes.Encode(text);
        int w = modules.GetLength(0), h = modules.GetLength(1);
        Assert.Equal(w, System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(16)));
        Assert.Equal(h, System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(20)));
        // IDAT follows IHDR (8 + 4 + 4 + 13 + 4 bytes in): inflate it and compare every pixel.
        var idatLength = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(png.AsSpan(33));
        Assert.Equal("IDAT", Encoding.ASCII.GetString(png, 37, 4));
        using var inflated = new MemoryStream();
        using (var zlib = new ZLibStream(new MemoryStream(png, 41, idatLength), CompressionMode.Decompress)) zlib.CopyTo(inflated);
        var rows = inflated.ToArray();
        Assert.Equal(h * (w + 1), rows.Length);
        for (var y = 0; y < h; y++)
        {
            Assert.Equal(0, rows[y * (w + 1)]);
            for (var x = 0; x < w; x++) Assert.Equal(modules[x, y] ? 0 : 255, rows[y * (w + 1) + 1 + x]);
        }
        Assert.Equal(text, QrCodes.Decode(Upscaled(modules), w * 4, h * 4));
    }

    /// <summary>The modules as a BGRA image, 4 pixels each, for ZXing to read back.</summary>
    private static byte[] Upscaled(bool[,] modules)
    {
        int w = modules.GetLength(0) * 4, h = modules.GetLength(1) * 4;
        var pixels = new byte[w * h * 4];
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var v = modules[x / 4, y / 4] ? (byte)0 : (byte)255;
                var i = (y * w + x) * 4;
                pixels[i] = pixels[i + 1] = pixels[i + 2] = v;
                pixels[i + 3] = 255;
            }
        return pixels;
    }
}

/// <summary>Share Link…, Share as QR… and Wi-Fi networks in the quick panel.</summary>
public sealed class SharingPanelTests : IDisposable
{
    private readonly ClipStore _store = new(":memory:", new BlobStore(Path.Combine(Path.GetTempPath(), "c2share-" + Guid.NewGuid())));
    private readonly Settings _settings = new();
    private readonly FakeVault _vault = new();
    private readonly FakeHost _host = new();
    private readonly PanelModel _model;
    private readonly List<(ShareItem Item, ShareExpiry Expiry, bool OneTime)> _made = [];

    public SharingPanelTests()
    {
        _model = new PanelModel(_store, _settings, new QuickSlots(_settings), _vault, _host)
        {
            Self = () => new SyncSelf("me", "me"),
            MakeShareLink = (item, expiry, oneTime) =>
            {
                _made.Add((item, expiry, oneTime));
                return Task.FromResult(new MadeShare("https://x/clipboard2/s/id#k=key" + (oneTime ? "&o=1" : ""), DateTime.UtcNow.AddDays(1), oneTime));
            },
        };
    }

    public void Dispose() => _store.Dispose();

    private SecretRef Secret(string name, string value, string? extras = null)
    {
        var id = Guid.NewGuid();
        _vault.Put(id, name, value, null, extras);
        return _vault.Secrets.Single(s => s.Id == id.ToString());
    }

    [Fact]
    public async Task ShareLinkOfASecretAlwaysAsksWindowsHello()
    {
        var secret = Secret("Database", "hunter2");
        _model.SetFilter(PanelFilter.Labelled);
        _model.Select(new PanelEntry.SecretEntry(secret).Id);
        Assert.Contains(_model.AvailableActions, a => a is PanelAction.ShareLink);

        _host.Verifies = false;
        await _model.BeginShareSecretAsync(secret);
        Assert.Null(_model.ShareDraft);
        Assert.Equal(PanelMode.Browse, _model.Mode);

        _host.Verifies = true;
        await _model.BeginShareSecretAsync(secret);
        await _model.BeginShareSecretAsync(secret);
        Assert.Equal(3, _host.Verified.Count(v => v == "verify:make a share link of “Database”"));
        Assert.Equal(PanelMode.ShareLink, _model.Mode);
        Assert.True(_model.ShareDraft!.OneTime);

        _model.HandleKey(new KeyInput(PanelKey.Space));          // one-time off
        _model.HandleKey(new KeyInput(PanelKey.Right));          // 7 days
        _model.HandleKey(new KeyInput(PanelKey.Enter));          // make it
        await Task.Yield();
        Assert.Equal(((ShareItem)new ShareItem.Secret("Database", "hunter2"), ShareExpiry.Week, false), _made.Single());
        Assert.NotNull(_model.ShareDraft!.Made);
        _model.HandleKey(new KeyInput(PanelKey.Enter));          // copy it
        Assert.Contains("copy-text:https://x/clipboard2/s/id#k=key", _host.Log);
        Assert.Equal("Link copied · cleared in 30 seconds", _model.Notice);
        _model.HandleKey(new KeyInput(PanelKey.Escape));
        Assert.Equal(PanelMode.Browse, _model.Mode);
        Assert.Null(_model.ShareDraft);
    }

    [Fact]
    public async Task CopiesShareAsQrWithoutAskingAndNotOneTime()
    {
        var item = _store.Ingest(ProcessedCapture.ForText("see you at 3"));
        _model.PrepareForOpen(null);
        _model.Select(new PanelEntry.Clip(item).Id);
        var action = Assert.Single(_model.AvailableActions.OfType<PanelAction.ShareAsQr>());
        _model.Perform(action);
        Assert.Empty(_host.Verified);
        Assert.False(_model.ShareDraft!.OneTime);
        Assert.Equal("Text", _model.ShareDraft.Title);
        await _model.CreateShareLinkAsync();
        Assert.Equal(new ShareItem.Text("see you at 3"), _made.Single().Item);
        _model.CopyShareLink();
        Assert.Equal("Link copied", _model.Notice);
    }

    [Fact]
    public void SharingNeedsSync()
    {
        var item = _store.Ingest(ProcessedCapture.ForText("x"));
        _model.Self = () => null;
        _model.PrepareForOpen(null);
        _model.Select(new PanelEntry.Clip(item).Id);
        Assert.DoesNotContain(_model.AvailableActions, a => a is PanelAction.ShareAsQr or PanelAction.ShareLink);
    }

    [Fact]
    public async Task WiFiNetworksAreSecretsWithTheirNetwork()
    {
        _model.SetFilter(PanelFilter.Labelled);
        Assert.True(_model.CanAddWiFi);
        _model.BeginNewWiFi();
        Assert.Equal(PanelMode.WiFiForm, _model.Mode);
        _model.HandleKey(new KeyInput(PanelKey.Enter));
        Assert.Equal("Enter the network name.", _model.WiFiForm!.Error);
        _model.WiFiForm.Ssid = " Home Net ";
        _model.HandleKey(new KeyInput(PanelKey.Enter));
        Assert.StartsWith("Enter the password", _model.WiFiForm!.Error);
        _model.WiFiForm.Password = "p@ss";
        _model.WiFiForm.Hidden = true;
        _model.HandleKey(new KeyInput(PanelKey.Enter));
        Assert.Equal(PanelMode.Browse, _model.Mode);

        var secret = Assert.Single(_vault.Secrets);
        Assert.Equal("Home Net", secret.Name);
        Assert.Equal("p@ss", _vault.Value(secret.Id));
        Assert.Equal(new WiFiInfo("Home Net", WiFiSecurity.WPA2, true), _model.NetworkOf(secret));
        Assert.Equal(new PanelEntry.SecretEntry(secret).Id, _model.SelectedId);
        Assert.Contains(_model.AvailableActions, a => a is PanelAction.ShowWiFiQr);

        await _model.ShowWiFiQrAsync(secret);
        Assert.Equal(PanelMode.WiFiQr, _model.Mode);
        Assert.Equal("WIFI:T:WPA;S:Home Net;P:p@ss;H:true;;", _model.RevealedWiFi!.JoinString);
        Assert.Contains("unlock:show “Home Net”", _host.Verified);
        _model.HandleKey(new KeyInput(PanelKey.Escape));

        // Editing keeps the fields another device synced; an open network has no password.
        _vault.Put(Guid.Parse(secret.Id), secret.Name, "p@ss", null, WiFiInfo.WithExtras("""{"notes":"guest"}""", _model.NetworkOf(secret)));
        await _model.BeginEditWiFiAsync(secret);
        Assert.Equal(("Home Net", "p@ss"), (_model.WiFiForm!.Ssid, _model.WiFiForm.Password));
        _model.WiFiForm.Security = WiFiSecurity.None;
        _model.WiFiForm.Name = "Guests";
        _model.SubmitWiFiForm();
        var edited = Assert.Single(_vault.Secrets);
        Assert.Equal(("Guests", ""), (edited.Name, _vault.Value(edited.Id)));
        Assert.Equal("""{"notes":"guest","wifi":{"ssid":"Home Net","security":"none","hidden":true}}""", _vault.ReadExtras(edited));

        await _model.BeginShareSecretAsync(edited);
        Assert.Equal(new ShareItem.WiFi("Guests", new WiFiInfo("Home Net", WiFiSecurity.None, true), ""), _model.ShareDraft!.Item);
    }

    [Fact]
    public void ThePanelAlwaysOpensOnAll()
    {
        // Windows keeps secrets in Saved and has no Auth chip: whatever was left showing, ⇧V opens on All.
        _model.PrepareForOpen(null);
        _model.SetFilter(PanelFilter.Labelled);
        _model.DidClose();
        _model.PrepareForOpen(null);
        Assert.Equal(PanelFilter.All, _model.Filter);
    }
}

/// <summary>Which device a clip was last copied on (docs/sync/PROTOCOL.md → Copied on).</summary>
public sealed class CopiedOnTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "c2copied-" + Guid.NewGuid());
    private static readonly DeviceIdentity ThisPc = new("pc-id", "DESKTOP-1");

    public void Dispose()
    {
        try { Directory.Delete(_dir, recursive: true); } catch { }
    }

    [Fact]
    public void CopiesAreStampedWithThisDeviceAndSynced()
    {
        using var store = new ClipStore(":memory:", new BlobStore(Path.Combine(_dir, "B"))) { ThisDevice = ThisPc };
        var item = store.Ingest(ProcessedCapture.ForText("hello", source: new AppRef("chrome.exe", "Chrome")));
        Assert.Equal(("DESKTOP-1", "pc-id"), (item.CopiedOn, item.CopiedOnId));
        Assert.Null(item.CopiedElsewhere(ThisPc));
        Assert.Equal("Chrome", item.Origin(ThisPc));

        var payload = SyncPayload.ForClip(item);
        Assert.Equal("DESKTOP-1", payload["copiedOn"]!.GetValue<string>());
        payload["copiedOn"] = "Roham’s iPhone";
        payload["copiedOnId"] = "phone-id";
        var received = ((ItemPayload.Clip)SyncPayload.Parse(payload, item.Id, null)!).Item;
        Assert.Null(received.Extras);
        Assert.Equal("Roham’s iPhone", received.CopiedElsewhere(ThisPc));
        Assert.Equal("Chrome on Roham’s iPhone", received.Origin(ThisPc));
        received.SourceName = null;
        Assert.Equal("On Roham’s iPhone", received.Origin(ThisPc));
        store.Put(received);
        Assert.Equal("phone-id", store.Find(item.Id)!.CopiedOnId);

        // Copied again here: it's this PC's copy now.
        store.Ingest(ProcessedCapture.ForText("hello"));
        Assert.Null(store.Find(item.Id)!.CopiedElsewhere(ThisPc));

        // Clips copied before it was recorded keep their payloads (and fingerprints).
        var old = new ClipItem { Text = "old", Preview = "old", ContentHash = "h" };
        Assert.False(SyncPayload.ForClip(old).ContainsKey("copiedOn"));
    }

    [Fact]
    public void ADatabaseFromBeforeMovesCopiedOnOutOfTheExtras()
    {
        Directory.CreateDirectory(_dir);
        var path = Path.Combine(_dir, "v9.db");
        Guid both, alone, plain;
        using (var store = new ClipStore(path, new BlobStore(Path.Combine(_dir, "B"))))
        {
            both = store.Ingest(ProcessedCapture.ForText("a")).Id;
            alone = store.Ingest(ProcessedCapture.ForText("b")).Id;
            plain = store.Ingest(ProcessedCapture.ForText("c")).Id;
        }
        using (var db = new SqliteConnection($"Data Source={path};Pooling=False"))
        {
            db.Open();
            using var cmd = db.CreateCommand();
            cmd.CommandText = "ALTER TABLE clips DROP COLUMN copied_on; ALTER TABLE clips DROP COLUMN copied_on_id; "
                + """UPDATE clips SET extras = '{"copiedOn":"Mac","copiedOnId":"mac-id","x":1}' WHERE id = $both; """
                + """UPDATE clips SET extras = '{"copiedOn":"Mac"}' WHERE id = $alone; """
                + """UPDATE clips SET extras = '{"x":2}' WHERE id = $plain; PRAGMA user_version = 9;""";
            cmd.Parameters.AddWithValue("$both", both.ToString());
            cmd.Parameters.AddWithValue("$alone", alone.ToString());
            cmd.Parameters.AddWithValue("$plain", plain.ToString());
            cmd.ExecuteNonQuery();
        }
        using var migrated = new ClipStore(path, new BlobStore(Path.Combine(_dir, "B")));
        Assert.Equal(ClipStore.SchemaVersion, migrated.UserVersion);
        var a = migrated.Find(both)!;
        Assert.Equal(("Mac", "mac-id", """{"x":1}"""), (a.CopiedOn, a.CopiedOnId, a.Extras));
        var b = migrated.Find(alone)!;
        Assert.Equal(("Mac", null, null), (b.CopiedOn, b.CopiedOnId, b.Extras));
        var c = migrated.Find(plain)!;
        Assert.Equal((null, """{"x":2}"""), (c.CopiedOn, c.Extras));
    }

    [Fact]
    public void ThisPcGetsOneIdForGood()
    {
        var settings = new Settings();
        var first = DeviceIdentity.For(settings, "DESKTOP-1");
        Assert.Equal(first, DeviceIdentity.For(settings, "DESKTOP-1"));
        Assert.True(Guid.TryParse(first.Id, out _));
    }
}
