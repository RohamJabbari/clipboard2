using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using Clipboard2.Core.AI;

namespace Clipboard2.Core.Sync;

/// <summary>Who is syncing: the unwrapped identity key pair and the personal space.</summary>
public sealed record SyncIdentity(string Uid, string Email, EcKeyPair Keys, string PersonalSpaceId);

/// <summary>A space whose key this device has unwrapped.</summary>
public sealed class SyncSpace(SpaceInfo info, byte[] key, string? name)
{
    public SpaceInfo Info { get; internal set; } = info;
    public byte[] Key { get; } = key;
    public byte[] ItemKey { get; } = SyncCrypto.ItemKey(key);
    public byte[] NameKey { get; } = SyncCrypto.NameKey(key);
    public string? Name { get; internal set; } = name;
    public string Id => Info.Id;
    public bool IsPersonal => Info.IsPersonal;
    /// <summary>A contact: two people, no name (docs/sync/PROTOCOL.md → Contacts).</summary>
    public bool IsDirect => Info.Kind == SpaceKinds.Direct;
    /// <summary>The <c>space_id</c> used locally: null for the personal space.</summary>
    public string? LocalId => IsPersonal ? null : Id;
    /// <summary>This user may add to the space: always, except a group whose owner turned their Send off.</summary>
    public bool CanSend => Info.Kind != SpaceKinds.Group || Info.CanSend;
    /// <summary>This user gets the space's secrets: always, except a group whose owner turned their Secrets off.</summary>
    public bool CanSeeSecrets => Info.Kind != SpaceKinds.Group || Info.CanSeeSecrets;
    public SpaceRecord Record => new(Id, Info.Kind, Info.Role, Name, Info.OwnerUid, Info.MemberCount, Info.Members, CanSend, CanSeeSecrets);
}

/// <summary>What one tick did.</summary>
public sealed class SyncReport
{
    public int Pulled { get; set; }
    public int Pushed { get; set; }
    public int Deleted { get; set; }
    public List<string> Warnings { get; } = [];
    /// <summary>The server refused a write because this PC's clock is ahead (400 clock_skew).</summary>
    public bool ClockSkew { get; set; }
    /// <summary>New items others wrote in groups and contacts' spaces, for notifications. Not for a space's first pull
    /// (joining, signing in) or a re-sync.</summary>
    public List<Clipboard2.Core.SyncArrival> Arrivals { get; } = [];
}

/// <summary>A received clip whose image or files are still downloading; it's added to the history once they're in.</summary>
/// <param name="Name">The first file's name ("report.pdf +2 more" for several), or "Image".</param>
/// <param name="BytesTotal">The sizes the payload gives, replaced by each blob's Content-Length once it's seen; 0 while
/// unknown. <paramref name="BytesReceived"/> never exceeds it.</param>
public sealed record IncomingDownload(Guid ItemId, string SpaceId, string Name, long BytesReceived, long BytesTotal)
{
    /// <summary>0–1, or null while the total is unknown.</summary>
    public double? Fraction => BytesTotal > 0 ? (double)BytesReceived / BytesTotal : null;

    /// <summary>"12.4 of 80 MB", both in the total's unit; "Starting…" while the total is unknown.</summary>
    public string ProgressText
    {
        get
        {
            if (BytesTotal <= 0) return "Starting…";
            var (scale, unit) = Unit(BytesTotal);
            return $"{Number(BytesReceived / scale)} of {Number(BytesTotal / scale)} {unit}";
        }
    }

    /// <summary>"512 KB", "12.4 MB", "1.2 GB": one decimal under 100.</summary>
    public static string FormatSize(long bytes)
    {
        var (scale, unit) = Unit(bytes);
        return $"{Number(bytes / scale)} {unit}";
    }

    private static (double Scale, string Unit) Unit(long bytes) =>
        bytes >= 1L << 30 ? (1 << 30, "GB") : bytes >= 1L << 20 ? (1 << 20, "MB") : (1 << 10, "KB");

    private static string Number(double value) => value.ToString(value < 100 ? "0.#" : "0", System.Globalization.CultureInfo.CurrentCulture);
}

/// <summary>The personal space is gone from the server: the account was deleted elsewhere.</summary>
public sealed class SyncAccountGoneException() : Exception("Your sync account no longer exists.");

/// <summary>
/// The SHA-256 of each space key, pinned on first unwrap and kept with the session keys
/// (<c>sync/space-pin/&lt;space id&gt;</c>, one entry each: Credential Manager entries are small). A later wrap that
/// unwraps to a different key isn't adopted. Leaving a group, or joining it with an invite code, resets its pin.
/// </summary>
public sealed class SpaceKeyPins(IKeyStore keys)
{
    private static string Account(string spaceId) => "sync/space-pin/" + spaceId;
    public static string Hash(byte[] key) => SyncCrypto.Sha256Hex(key);
    public string? Get(string spaceId) => keys.Read(Account(spaceId));
    public void Set(string spaceId, byte[] key) => keys.Save(Account(spaceId), Hash(key), "Clipboard2 sync – space key pin");
    public void Remove(string spaceId) => keys.Delete(Account(spaceId));
}

/// <summary>Marks a received file as downloaded from the internet, so Windows (SmartScreen, Office Protected View)
/// treats it with the same care as a browser download.</summary>
public static class ZoneIdentifier
{
    /// <summary>The <c>Zone.Identifier</c> stream of a file from the internet zone.</summary>
    public const string Content = "[ZoneTransfer]\r\nZoneId=3\r\n";

    /// <summary>Writes the stream (NTFS only; a no-op on other systems and file systems without streams).</summary>
    public static void Mark(string path)
    {
        if (!OperatingSystem.IsWindows()) return;
        File.WriteAllText(path + ":Zone.Identifier", Content, Encoding.ASCII);
    }
}

/// <summary>
/// One sync tick (docs/sync/PROTOCOL.md → Client sync rules, docs/sync/HARDENING-2026-10.md → Payloads, Clients):
/// refresh spaces, then per space pull before push. Change detection compares payload fingerprints with the
/// sync_meta table. Drive it from the store's thread (the UI thread in the app): network calls are awaited and every
/// store access happens between them.
/// </summary>
public sealed partial class SyncEngine
{
    public const int HistoryLimit = 200;
    public const int PageSize = 500;
    public const int MaxItemBytes = 2 * 1024 * 1024;
    /// <summary>The largest blob the server takes, ciphertext included.</summary>
    public const int MaxBlobBytes = 100 * 1024 * 1024;
    /// <summary>What sealing adds to a blob: version byte, nonce and tag.</summary>
    public const int SealOverhead = 29;
    /// <summary>The largest file that fits in a blob.</summary>
    public const int MaxFileBytes = MaxBlobBytes - SealOverhead;
    public const int MaxFilesPerItem = 10;
    /// <summary>A "send to device" older than this (a re-download, a late device) is just an item, without a notice.</summary>
    public static readonly TimeSpan SentNoticeWindow = TimeSpan.FromHours(1);

    private readonly ClipStore store;
    private readonly ISecretVault vault;
    private readonly SyncApi api;
    private readonly SpaceKeyPins? pins;
    private readonly Func<DateTime> _now;
    private readonly Dictionary<string, SyncSpace> _spaces = [];
    /// <summary>Spaces whose key changed unexpectedly: not synced until the user leaves and rejoins.</summary>
    private readonly HashSet<string> _keyChanged = [];
    /// <summary>Refusals that last until the next launch: (space, id) → refused fingerprint and why. Over quota is
    /// also forgotten after any deletion (it frees space); refusals for good go to the store instead.</summary>
    private readonly Dictionary<(string Space, string Id), (string Fingerprint, string Reason)> _refusedForNow = [];
    /// <summary>Synced items whose last push left out files too large for a blob: (space, id) → the warning.
    /// Reported every tick while the item is around.</summary>
    private readonly Dictionary<(string Space, string Id), string> _leftOut = [];
    /// <summary>The zips of the folders of file items, by folder path: made off the UI thread at the start of each
    /// tick (<see cref="PrepareFolderArchivesAsync"/>), so rendering a payload never has to walk or zip a folder.</summary>
    private readonly Dictionary<string, FolderArchive> _archives = [];
    /// <summary>Contacts this device has never synced but that are new (made here, or that appeared after this
    /// device's first sync): their very first pull is announced too.</summary>
    private readonly HashSet<string> _announceFromStart = [];
    /// <summary>Spaces pulled at least once by this engine: an empty one's cursor stays 0, yet what comes next is new.</summary>
    private readonly HashSet<string> _pulledOnce = [];
    /// <summary>Spaces pulled from the start again because their secrets came back: that pull announces nothing.</summary>
    private readonly HashSet<string> _quietPull = [];

    public SyncEngine(ClipStore store, ISecretVault vault, SyncApi api, SyncIdentity identity, Func<DateTime>? clock = null,
                      SpaceKeyPins? pins = null, AuthenticatorStore? authenticators = null)
    {
        Authenticators = authenticators ?? new AuthenticatorStore(new MemoryProtectedStore(), clock);
        this.store = store;
        this.vault = vault;
        this.api = api;
        this.pins = pins;
        Identity = identity;
        _now = clock ?? (() => DateTime.UtcNow);
        FolderArchives = new FolderArchiveCache(Path.Combine(Path.GetDirectoryName(Path.GetFullPath(store.SyncedFilesDirectory))!, "Folder Archives"));
    }

    /// <summary>Where folder zips are kept between ticks (next to "Synced Files" by default).</summary>
    public FolderArchiveCache FolderArchives { get; set; }

    public SyncIdentity Identity { get; }
    /// <summary>This user's authenticators and the codes others share with them.</summary>
    public AuthenticatorStore Authenticators { get; }
    public Action<string>? Logger { get; set; }
    public IReadOnlyCollection<SyncSpace> Spaces => _spaces.Values;
    public SyncSpace? Space(string id) => _spaces.GetValueOrDefault(id);
    /// <summary>Spaces that stopped syncing because their key changed unexpectedly.</summary>
    public IReadOnlyCollection<string> KeyChangedSpaces => _keyChanged;
    /// <summary>This session's id (GET /v1/sessions), to recognise items sent to this device.</summary>
    public string? DeviceId { get; set; }
    /// <summary>A clip another device sent to this one arrived: the item and the sender's name.</summary>
    public event Action<ClipItem, string>? ReceivedFromDevice;
    /// <summary>A contact sent this user something new: the item and the contact's name. Not raised for what was
    /// already there when this device first synced the contact (sign-in, an old contact on a new device).</summary>
    public event Action<ClipItem, string>? ReceivedFromContact;
    /// <summary>Called for every received file once it's written; marks it as downloaded.</summary>
    public Action<string> MarkReceivedFile { get; set; } = ZoneIdentifier.Mark;

    private long NowMs => SyncPayload.Millis(_now());

    // MARK: Tick

    /// <summary>Every space has been pulled; pushes and authenticator codes come after. Notifications go out here, so
    /// they don't wait seconds behind the items they're about.</summary>
    public Action<SyncReport>? Pulled { get; set; }

    public async Task<SyncReport> TickAsync(CancellationToken ct = default)
    {
        var report = new SyncReport();
        await RefreshSpacesAsync(ct);
        await PrepareFolderArchivesAsync([.. _spaces.Values.SelectMany(PushedFolderCandidates)], sweep: true, ct);
        // Groups first, and every download before any upload: a long first upload (or a rate limit
        // while sending it) must never keep new group items from arriving.
        var spaces = _spaces.Values.OrderBy(s => s.IsPersonal).ToList();
        foreach (var space in spaces)
        {
            ct.ThrowIfCancellationRequested();
            await PullAsync(space, report, ct);
        }
        Pulled?.Invoke(report);
        // Authenticators added here (or while signed out) get their space before the pushes.
        await CreatePendingAuthenticatorsAsync(report, ct);
        spaces = _spaces.Values.OrderBy(s => s.IsPersonal).ToList();
        foreach (var space in spaces)
        {
            ct.ThrowIfCancellationRequested();
            await PushAsync(space, report, ct);
        }
        await TopUpSharesAsync(report, force: false, ct);
        await ReceiveSharedCodesAsync(ct);
        report.Warnings.AddRange(_leftOut.Where(l => _spaces.ContainsKey(l.Key.Space)).Select(l => l.Value).Distinct());
        return report;
    }

    /// <summary>Why a clip can't be shared to a group, or null when it can: a file item with a file or folder larger
    /// than a blob takes, or with more files than sync sends. Other kinds are always fine.</summary>
    public static string? GroupShareProblem(ClipItem item) => item.Kind == ClipKind.File ? GroupShareProblem(item.Files) : null;

    /// <summary><see cref="GroupShareProblem(ClipItem)"/> for files about to become an item. A folder counts as one
    /// file, sized by its zip estimate (its files' bytes + 1 KB per entry) and shown with its files' total. Missing
    /// files don't count: they're never sent. Walks folders on the calling thread.</summary>
    public static string? GroupShareProblem(IEnumerable<string> files) => ShareProblem(files, "Groups take");

    /// <summary><see cref="GroupShareProblem(ClipItem)"/> worded for sending to a contact: "Sync takes files up to 100 MB."</summary>
    public static string? ContactSendProblem(ClipItem item) => item.Kind == ClipKind.File ? ShareProblem(item.Files, "Sync takes") : null;

    private static string? ShareProblem(IEnumerable<string> files, string takes)
    {
        var sized = new List<(string Name, long Shown, bool TooLarge)>();
        foreach (var path in files.Distinct())
        {
            if (FileSize(path) is { } size) sized.Add((Path.GetFileName(path), size, size > MaxFileBytes));
            else if (FolderZip.Measure(path) is { } folder) sized.Add((FolderZip.Name(path), folder.TotalBytes, folder.Estimate > MaxFileBytes));
        }
        if (sized.FirstOrDefault(f => f.TooLarge) is { Name: not null } big)
            return $"“{big.Name}” is {IncomingDownload.FormatSize(big.Shown)}. {takes} files up to {IncomingDownload.FormatSize(MaxFileBytes)}.";
        return sized.Count > MaxFilesPerItem ? $"{takes} at most {MaxFilesPerItem} files at a time." : null;
    }

    // MARK: Folder archives

    /// <summary>The paths of the file items a push renders in a space (the folders among them are found later).</summary>
    private IEnumerable<string> PushedFolderCandidates(SyncSpace space)
    {
        var history = 0;
        foreach (var clip in store.ItemsInSpace(space.LocalId))   // newest first, like LocalItems
        {
            if (!clip.IsPinned && history++ >= HistoryLimit) continue;
            if (clip.Kind == ClipKind.File) foreach (var path in clip.Files) yield return path;
        }
    }

    /// <summary>Zips the folders among <paramref name="paths"/> (or finds their zips in the cache) on a worker thread,
    /// so pushes and fingerprints know each folder's zip. <paramref name="sweep"/>: also deletes the zips of folders
    /// no item lists any more.</summary>
    private async Task PrepareFolderArchivesAsync(IReadOnlyCollection<string> paths, bool sweep, CancellationToken ct)
    {
        var candidates = paths.Distinct().ToList();
        var cache = FolderArchives;
        var prepared = await Task.Run(() =>
        {
            var found = new List<(string Path, FolderArchive? Archive)>();
            foreach (var path in candidates)
            {
                ct.ThrowIfCancellationRequested();
                bool isFolder;
                try { isFolder = Directory.Exists(path); }
                catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException) { isFolder = false; }
                found.Add((path, isFolder ? cache.Prepare(path, MaxFileBytes) : null));
            }
            if (sweep) cache.Sweep(found.Where(f => f.Archive is not null).Select(f => f.Path), TimeSpan.FromMinutes(10));
            return found;
        }, ct);
        foreach (var (path, archive) in prepared)
        {
            if (archive is null) _archives.Remove(path);
            else _archives[path] = archive;
        }
        if (sweep) foreach (var stale in _archives.Keys.Except(candidates).ToList()) _archives.Remove(stale);
    }

    /// <summary>The prepared zip of a folder that still exists.</summary>
    private FolderArchive? ArchiveOf(string path) =>
        _archives.TryGetValue(path, out var archive) && archive.ZipPath is not null && Directory.Exists(path) ? archive : null;

    /// <summary>GET /v1/spaces, unwrapping new keys. Spaces the user left or lost lose their local data. A key that
    /// differs from the pinned one is refused and its space stops syncing.</summary>
    public async Task RefreshSpacesAsync(CancellationToken ct = default)
    {
        var infos = await api.GetSpacesAsync(ct);
        if (!infos.Any(s => s.IsPersonal && s.Id == Identity.PersonalSpaceId)) throw new SyncAccountGoneException();
        var live = infos.Select(s => s.Id).ToHashSet();
        var cached = store.SyncSpaces().ToDictionary(r => r.Id);
        // Nothing cached: this is the first sync after signing in, so whatever contacts send is old news.
        var firstSync = cached.Count == 0;
        var blocked = new List<SpaceRecord>();
        // An authenticator's space only ever has its owner in it; one listed otherwise isn't read (the seed stays
        // with the owner), and its local copy goes like that of any space this user lost.
        infos = [.. infos.Where(s => s.Kind != SpaceKinds.Authenticator || s.Role == "owner")];
        live = infos.Select(s => s.Id).ToHashSet();
        foreach (var info in infos)
        {
            if (_spaces.TryGetValue(info.Id, out var known) && known.Info.WrappedKey.AsSpan().SequenceEqual(info.WrappedKey))
            {
                known.Info = info;
                known.Name = NameOf(known, info);
                continue;
            }
            byte[] key;
            try { key = SyncCrypto.UnwrapSpaceKey(info.WrappedKey, info.Id, Identity.Uid, Identity.Keys); }
            catch (CryptographicException ex)
            {
                Logger?.Invoke($"Couldn't unwrap the key of space {info.Id}: {ex.Message}");
                continue;
            }
            if (pins?.Get(info.Id) is { } pin && pin != SpaceKeyPins.Hash(key))
            {
                if (_keyChanged.Add(info.Id)) Logger?.Invoke($"The key of space {info.Id} changed unexpectedly; not syncing it");
                _spaces.Remove(info.Id);
                if (cached.TryGetValue(info.Id, out var record)) blocked.Add(record);
                continue;
            }
            pins?.Set(info.Id, key);
            _keyChanged.Remove(info.Id);
            var space = new SyncSpace(info, key, null);
            space.Name = NameOf(space, info);
            _spaces[info.Id] = space;
            if (space.IsDirect && !firstSync && !cached.ContainsKey(info.Id)) _announceFromStart.Add(info.Id);
        }
        foreach (var gone in _spaces.Keys.Where(id => !live.Contains(id)).ToList()) _spaces.Remove(gone);
        _keyChanged.IntersectWith(live);
        // A group the user left or lost, or a contact either of them ended.
        foreach (var record in store.SyncSpaces().Where(r => (r.IsGroup || r.IsDirect || r.IsAuthenticator) && !live.Contains(r.Id))) RemoveGroupLocally(record.Id);
        // An authenticator whose space went (deleted on another device, or transferred to someone else).
        foreach (var gone in Authenticators.All.Where(a => a.SpaceId is { } s && !live.Contains(s)).ToList()) Authenticators.Delete(gone.Id);
        ApplySecretsAccess(cached);
        // A blocked group stays listed (with its local items) so it can be left.
        store.SaveSyncSpaces(_spaces.Values.Select(s => s.Record).Concat(blocked));
    }

    /// <summary>Secrets access (docs/features/member-access.md): a group whose Secrets this user lost has its secrets
    /// dropped from this device; one where it came back (false → true) is pulled from the start again, so its secrets
    /// download once more.</summary>
    private void ApplySecretsAccess(IReadOnlyDictionary<string, SpaceRecord> cached)
    {
        foreach (var space in _spaces.Values)
        {
            if (!space.CanSeeSecrets) DropSecrets(space);
            else if (cached.GetValueOrDefault(space.Id) is { CanSeeSecrets: false })
            {
                Logger?.Invoke($"Secrets of {space.Id} are visible again; pulling it from the start");
                store.SetSyncCursor(space.Id, 0);
                _quietPull.Add(space.Id);   // what comes down again isn't news
            }
        }
    }

    /// <summary>Deletes a space's secrets here, and what was known of them on the server (so nothing is deleted there).</summary>
    private void DropSecrets(SyncSpace space)
    {
        var doomed = vault.Secrets.Where(s => s.SpaceId == space.LocalId).ToList();
        foreach (var secret in doomed)
        {
            vault.Delete(secret);
            store.SetSecretFolder(secret.Id, null);
        }
        store.DeleteSyncMetas(space.Id, SyncCategory.Secret);
        if (doomed.Count > 0) Logger?.Invoke($"Dropped {doomed.Count} secrets of {space.Id}: no access to them");
    }

    /// <summary>Deletes a group's (or contact's) items, snippets, secrets and sync state on this device. Its key pin
    /// stays: a server that hides a group can't reset it. Leaving or joining does.</summary>
    public void RemoveGroupLocally(string spaceId)
    {
        _spaces.Remove(spaceId);
        _announceFromStart.Remove(spaceId);
        _pulledOnce.Remove(spaceId);
        _quietPull.Remove(spaceId);
        _keyChanged.Remove(spaceId);
        foreach (var secret in vault.Secrets.Where(s => s.SpaceId == spaceId).ToList()) vault.Delete(secret);
        foreach (var a in Authenticators.All.Where(a => a.SpaceId == spaceId).ToList()) Authenticators.Delete(a.Id);
        _sharesCheckedAt.Remove(spaceId);
        store.DeleteSpaceData(spaceId);
    }

    /// <summary>Registers a group created or joined on this device so it can be used before the next tick. Its key
    /// came from this device or an invite code, so it becomes the pinned key.</summary>
    public void AddSpace(SpaceInfo info, byte[] key, string name)
    {
        pins?.Set(info.Id, key);
        _keyChanged.Remove(info.Id);
        var space = new SyncSpace(info, key, name);
        if (space.IsDirect)
        {
            space.Name = NameOf(space, info) ?? name;
            _announceFromStart.Add(info.Id);
        }
        _spaces[info.Id] = space;
        store.SaveSyncSpaces(_spaces.Values.Select(s => s.Record));
    }

    /// <summary>A group's decrypted name; for a contact, the other member's name (kept when the server sends none).</summary>
    private string? NameOf(SyncSpace space, SpaceInfo info) =>
        space.IsDirect
            ? info.Members?.FirstOrDefault(m => m.Key != Identity.Uid).Value is { Length: > 0 } other ? other : space.Name
            : DecryptName(space, info);

    private static string? DecryptName(SyncSpace space, SpaceInfo info)
    {
        if (info.EncryptedName is not { Length: > 0 } sealedName) return null;
        try { return Encoding.UTF8.GetString(SyncCrypto.Open(space.NameKey, sealedName, SyncCrypto.Aad.Name(info.Id))); }
        catch (CryptographicException) { return null; }
    }

    // MARK: Pull

    /// <param name="Json">The decrypted payload (null for tombstones).</param>
    /// <param name="KeepLocal">An unpushed local edit newer than this version: only the meta is updated, so the push
    /// sends the local one.</param>
    private sealed record Prepared(RemoteItem Item, ItemPayload? Payload, Dictionary<string, string> Blobs, JsonObject? Json = null,
                                   bool KeepLocal = false, bool Dirty = false);

    private async Task PullAsync(SyncSpace space, SyncReport report, CancellationToken ct)
    {
        var since = store.SyncCursor(space.Id);
        // A re-sync in progress survives an interruption: it carries on from the cursor and reconciles at the end.
        var resync = store.IsResyncing(space.Id);
        var restarted = false;
        var complete = false;
        // A contact's or a group's new items get a notice, except on the first pull of a space (sign-in, joining a
        // group, an old contact on a new device): a new contact's very first pull is announced.
        var announce = (space.IsDirect || space.Info.Kind == SpaceKinds.Group) && !resync && !_quietPull.Remove(space.Id)
            && (since > 0 || _pulledOnce.Contains(space.Id) || space.IsDirect && _announceFromStart.Contains(space.Id));
        _pulledOnce.Add(space.Id);
        while (true)
        {
            var page = await api.ChangesAsync(space.Id, since, PageSize, ct, fullResync: resync);
            if (page.ResetRequired)
            {
                if (restarted) break;   // the server keeps asking: give up for this tick
                restarted = true;
                resync = true;
                since = 0;
                store.BeginResync(space.Id);
                continue;
            }
            var prepared = new List<Prepared>();
            var notices = new List<(ClipItem Item, string From)>();
            var arrivals = new List<ClipItem>();
            try
            {
                foreach (var item in page.Items)
                {
                    if (await PrepareAsync(space, item, force: false, ct) is { } p) prepared.Add(p);
                    else EndDownloads([item.Id]);   // skipped, or its blobs couldn't be fetched
                }
                using (store.Batch())
                {
                    foreach (var p in prepared)
                    {
                        var arrived = announce && IsArrival(space, p);
                        var isNew = announce && IsNewFromOthers(space, p);
                        if (Apply(space, p) is { } notice) notices.Add(notice);
                        if (arrived && store.Find(Guid.Parse(p.Item.Id)) is { } item && space.IsDirect) arrivals.Add(item);
                        if (isNew && Arrival(space, p) is { } arrival) report.Arrivals.Add(arrival);
                        report.Pulled++;
                    }
                    if (resync) store.MarkResyncSeen(space.Id, page.Items.Select(i => i.Id));
                    since = Math.Max(since, page.NextSince);
                    store.SetSyncCursor(space.Id, since);
                }
            }
            finally
            {
                // After the commit: an item that's no longer incoming is in the store, unless it failed.
                EndDownloads(page.Items.Select(i => i.Id));
            }
            foreach (var (item, from) in notices) ReceivedFromDevice?.Invoke(item, from);
            foreach (var item in arrivals) ReceivedFromContact?.Invoke(item, space.Name ?? "A contact");
            if (!page.HasMore || page.Items.Count == 0)
            {
                complete = true;
                break;
            }
        }
        if (resync && complete) Reconcile(space, store.ResyncSeen(space.Id));
    }

    /// <summary>A clip the other person of a contact wrote that this device didn't have yet.</summary>
    private bool IsArrival(SyncSpace space, Prepared p) =>
        p is { Payload: ItemPayload.Clip, KeepLocal: false, Item: { Deleted: null, AuthorUid: { } author } }
        && author != Identity.Uid
        && store.SyncMetaFor(space.Id, p.Item.Id) is null
        && Guid.TryParse(p.Item.Id, out var id) && store.Find(id) is null;

    /// <summary>A clip, secret or snippet someone else wrote that this device hasn't had (folders aren't announced:
    /// their items are).</summary>
    private bool IsNewFromOthers(SyncSpace space, Prepared p) =>
        p is { KeepLocal: false, Item: { Deleted: null, AuthorUid: { } author } }
        && p.Payload is ItemPayload.Clip or ItemPayload.Secret or ItemPayload.SnippetPayload
        && author != Identity.Uid
        && store.SyncMetaFor(space.Id, p.Item.Id) is null;

    /// <summary>How a just applied item is described in a notification: never a secret's name or value.</summary>
    private SyncArrival? Arrival(SyncSpace space, Prepared p)
    {
        var id = Guid.Parse(p.Item.Id);
        return p.Payload switch
        {
            ItemPayload.Clip when store.Find(id) is { } clip => new SyncArrival(space.Id, p.Item.AuthorUid, NotificationText.Describe(clip), "c-" + clip.Id),
            ItemPayload.Secret when vault.Secrets.FirstOrDefault(s => SecretGuid(s) == id) is { } secret =>
                new SyncArrival(space.Id, p.Item.AuthorUid, NotificationText.Secret, "k-" + secret.Id),
            ItemPayload.SnippetPayload => new SyncArrival(space.Id, p.Item.AuthorUid, NotificationText.Snippet, "s-" + id),
            _ => null,
        };
    }

    /// <summary>After a full re-sync: whatever the server no longer knows was deleted or trimmed long ago.</summary>
    private void Reconcile(SyncSpace space, HashSet<string> seen)
    {
        using var _ = store.Batch();
        foreach (var meta in store.SyncMetas(space.Id).Where(m => !seen.Contains(m.LocalId)))
        {
            if (!space.IsPersonal) DeleteLocal(space, meta.LocalId, meta.Category);
            store.DeleteSyncMeta(space.Id, meta.LocalId);
        }
        store.EndResync(space.Id);
    }

    /// <summary>Decrypts and downloads blobs (writing them to disk) — everything async, before the item is applied.
    /// <paramref name="force"/> (a 409's current version) applies it even over unpushed local changes.</summary>
    private async Task<Prepared?> PrepareAsync(SyncSpace space, RemoteItem item, bool force, CancellationToken ct)
    {
        // The server leaves them out; one that slips through (access just changed) isn't kept either.
        if (item.Category == SyncCategory.Secret && !space.CanSeeSecrets) return null;
        var meta = store.SyncMetaFor(space.Id, item.Id);
        if (!force && meta is not null && item.Seq <= meta.RemoteSeq)   // already applied (often our own write)
        {
            // Synced before authors were kept: learn it now (schema v2 pulls groups again once for this).
            if (meta.AuthorUid is null && item.AuthorUid is not null) store.SaveSyncMeta(meta with { AuthorUid = item.AuthorUid });
            return null;
        }
        if (!Guid.TryParse(item.Id, out var id)) return null;
        if (item.Deleted is not null || item.Ciphertext is null) return new Prepared(item, null, []);
        ItemPayload? payload;
        JsonObject json;
        try
        {
            var plaintext = SyncCrypto.Open(space.ItemKey, item.Ciphertext, SyncCrypto.Aad.Item(space.Id, item.Id, item.Category));
            if (System.Text.Json.Nodes.JsonNode.Parse(plaintext) is not JsonObject parsed) return null;
            json = parsed;
            payload = SyncPayload.Parse(json, id, space.LocalId);
        }
        catch (Exception ex) when (ex is CryptographicException or System.Text.Json.JsonException or FormatException or InvalidOperationException)
        {
            Logger?.Invoke($"Skipping item {item.Id} in {space.Id}: {ex.Message}");
            return null;
        }
        if (payload is null) return null;
        if (payload.Rev is { } rev)
        {
            // The ciphertext belongs to another write than the one the server describes (a replay), or it is older
            // than what this device already has (a rollback).
            if (rev != item.UpdatedAt)
            {
                Logger?.Invoke($"Dropping item {item.Id}: its rev {rev} isn't the server's updatedAt {item.UpdatedAt}");
                return null;
            }
            if (meta is not null && rev < meta.UpdatedAt)
            {
                Logger?.Invoke($"Dropping item {item.Id}: rev {rev} is older than the {meta.UpdatedAt} this device has");
                return null;
            }
        }
        ClampReceivedTimes(payload);

        var local = Local(space, item.Id, item.Category);
        if (!force && meta is not null)
        {
            if (local is null) return null;   // deleted here but not pushed yet: the push sends the delete
            var dirty = SyncPayload.Fingerprint(Render(local, meta.BlobMap).Payload) != meta.Fingerprint;
            if (dirty && LocalEditTime(local) is { } edited && SyncPayload.Millis(edited) > item.UpdatedAt)
                return new Prepared(item, payload, [], json, KeepLocal: true);
            if (dirty) payload = MergeCopyActivity(payload, local);
            if (dirty) return await DownloadAsync(space, item, payload, meta, json, dirty: true, ct);
        }
        return await DownloadAsync(space, item, payload, meta, json, dirty: false, ct);
    }

    private async Task<Prepared?> DownloadAsync(SyncSpace space, RemoteItem item, ItemPayload payload, SyncMeta? meta, JsonObject json,
                                                bool dirty, CancellationToken ct)
    {
        var blobs = new Dictionary<string, string>();
        if (payload is ItemPayload.Clip clip)
        {
            var known = (meta?.BlobMap ?? new Dictionary<string, string>()).ToDictionary(p => p.Value, p => p.Key);   // blob id → file
            TrackDownload(space, item.Id, clip, known);
            try
            {
                clip.Item.ImageFile = await LocalBlobAsync(space, item.Id, clip.ImageBlob, known, blobs, ct);
                clip.Item.ThumbnailFile = await LocalBlobAsync(space, item.Id, clip.ThumbBlob, known, blobs, ct);
            }
            catch (Exception ex) when (ex is SyncApiException { Code: not "network" } or CryptographicException or IOException)
            {
                Logger?.Invoke($"Skipping image item {item.Id}: {ex.Message}");
                foreach (var file in blobs.Keys.Where(f => !known.ContainsValue(f))) store.Blobs.Delete(file);
                return null;
            }
            if (clip.Item.Kind == ClipKind.Image && clip.Item.ImageFile is null) return null;
            if (clip.FileBlobs.Count > 0) await ReceiveFilesAsync(space, item.Id, clip, known, blobs, ct);
        }
        return new Prepared(item, payload, blobs, json, Dirty: dirty);
    }

    /// <summary>A received item's creation and copy times are never later than its arrival.</summary>
    private void ClampReceivedTimes(ItemPayload payload)
    {
        var now = _now();
        switch (payload)
        {
            case ItemPayload.Clip { Item: var c }:
                if (c.CreatedAt > now) c.CreatedAt = now;
                if (c.LastCopiedAt > now) c.LastCopiedAt = now;
                break;
            case ItemPayload.SnippetPayload { Snippet: var s }:
                if (s.CreatedAt > now) s.CreatedAt = now;
                break;
            case ItemPayload.FolderPayload { Folder: var f }:
                if (f.CreatedAt > now) f.CreatedAt = now;
                break;
        }
    }

    /// <summary>When the unpushed local change was made, as far as this device knows: a snippet's edit time, a secret's
    /// last write, a clip's last copy or pin.</summary>
    private static DateTime? LocalEditTime(LocalItem local) => local switch
    {
        LocalItem.SnippetItem s => s.Snippet.UpdatedAt,
        LocalItem.FolderItem f => f.Folder.UpdatedAt,
        LocalItem.Secret k => k.Ref.CreatedAt,
        LocalItem.OtpItem o => o.Authenticator.UpdatedAt,
        LocalItem.Clip c => c.Item.PinnedAt is { } pinned && pinned > c.Item.LastCopiedAt ? pinned : c.Item.LastCopiedAt,
        _ => null,
    };

    /// <summary>The server's version wins, but copies made here meanwhile aren't lost.</summary>
    private static ItemPayload MergeCopyActivity(ItemPayload payload, LocalItem local)
    {
        if (payload is ItemPayload.Clip { Item: var remote } && local is LocalItem.Clip { Item: var mine })
        {
            if (mine.LastCopiedAt > remote.LastCopiedAt) remote.TakeLastCopy(mine);   // the copy's device with its time
            remote.CopyCount = Math.Max(remote.CopyCount, mine.CopyCount);
        }
        return payload;
    }

    /// <summary>Writes a file item's blobs to its synced folder, keeping local copies that are still intact, and makes
    /// it a file item. A file that can't be fetched is left out; with none at all it stays text listing the paths.
    /// Each new file is marked as downloaded.</summary>
    private async Task ReceiveFilesAsync(SyncSpace space, string itemId, ItemPayload.Clip clip, Dictionary<string, string> known,
                                         Dictionary<string, string> blobs, CancellationToken ct)
    {
        var item = clip.Item;
        var entries = ReceivableFiles(clip);
        var files = new string?[entries.Count];
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        // Kept files first, so a new file with the same name can't overwrite one of them.
        for (var i = 0; i < entries.Count; i++)
        {
            if (KeptFile(known, entries[i].Blob) is not { } kept) continue;
            files[i] = kept.Path;
            blobs[FileKey(kept.Path, kept.Size)] = entries[i].Blob;
            names.Add(Path.GetFileName(kept.Path));
        }
        var folder = store.SyncedFolder(item.Id);
        for (var i = 0; i < entries.Count; i++)
        {
            if (files[i] is not null) continue;
            var entry = entries[i];
            try
            {
                var url = await api.BlobUrlAsync(space.Id, entry.Blob, ct);
                var bytes = SyncCrypto.Open(space.ItemKey, await api.DownloadAsync(url, ct, DownloadProgress(itemId, entry.Blob)),
                    SyncCrypto.Aad.Blob(space.Id, entry.Blob));
                if (entry.Folder && await ReceiveFolderAsync(folder, entry, bytes, names, ct) is { } unpacked)
                {
                    files[i] = unpacked;
                    blobs[FileKey(unpacked, bytes.Length)] = entry.Blob;
                    continue;
                }
                var name = UniqueName(SafeFileName(entry.Name), names);   // a file, or a folder zip that can't be unpacked
                var path = Path.Combine(folder, name);
                Directory.CreateDirectory(folder);
                await File.WriteAllBytesAsync(path + ".tmp", bytes, ct);
                File.Move(path + ".tmp", path, overwrite: true);
                MarkDownloaded(path);
                names.Add(name);
                files[i] = path;
                blobs[FileKey(path, bytes.Length)] = entry.Blob;
            }
            catch (Exception ex) when (ex is SyncApiException { Code: not "network" } or CryptographicException or IOException or UnauthorizedAccessException)
            {
                Logger?.Invoke($"Skipping a file of item {ClipStore.SyncId(item.Id)}: {ex.Message}");
            }
        }
        var received = files.OfType<string>().ToList();
        if (received.Count == 0) return;
        var shown = ProcessedCapture.ForFiles(received);
        item.Kind = ClipKind.File;
        item.Files = received;
        item.Text = shown.Text;
        item.Preview = shown.Preview;
    }

    /// <summary>Unpacks a received folder zip into the item's synced folder and keeps the zip as that folder's
    /// archive (so it isn't pushed back). Null when the zip is refused: it's then saved as a plain file.</summary>
    private async Task<string?> ReceiveFolderAsync(string itemFolder, FileBlob entry, byte[] zip, HashSet<string> names, CancellationToken ct)
    {
        var name = UniqueName(SafeFileName(FolderZip.StripZip(entry.Name)), names);
        var target = Path.Combine(itemFolder, name);
        Directory.CreateDirectory(itemFolder);
        if (await Task.Run(() => FolderZip.Extract(zip, target), ct) is not { } extracted)
        {
            Logger?.Invoke($"Refused to unpack the folder “{name}”; keeping it as a zip");
            return null;
        }
        foreach (var file in extracted) MarkDownloaded(file);   // before the archive's signature: marking may touch them
        var cache = FolderArchives;
        if (await Task.Run(() => cache.Store(target, zip), ct) is { } archive) _archives[target] = archive;
        names.Add(name);
        return target;
    }

    private void MarkDownloaded(string path)
    {
        try { MarkReceivedFile(path); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or NotSupportedException)
        {
            Logger?.Invoke($"Couldn't mark {Path.GetFileName(path)} as downloaded: {ex.Message}");
        }
    }

    /// <summary>A received file name made safe for a folder: its last path component without the characters Windows
    /// forbids, and never empty, "." or "..".</summary>
    public static string SafeFileName(string name)
    {
        var last = name.TrimEnd('/', '\\');
        last = last[(last.LastIndexOfAny(['/', '\\']) + 1)..];
        var invalid = Path.GetInvalidFileNameChars().Concat("<>:\"/\\|?*").ToHashSet();
        var safe = new string([.. last.Where(c => c >= ' ' && !invalid.Contains(c))]).TrimEnd('.', ' ');   // Windows drops trailing dots
        if (safe.Length == 0) return "file";
        return ReservedName().IsMatch(safe) ? "_" + safe : safe;
    }

    [System.Text.RegularExpressions.GeneratedRegex(@"^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$", System.Text.RegularExpressions.RegexOptions.IgnoreCase)]
    private static partial System.Text.RegularExpressions.Regex ReservedName();

    /// <summary>"name.ext", or "name (2).ext" and so on when an earlier file of the item took it.</summary>
    private static string UniqueName(string name, HashSet<string> taken)
    {
        var stem = Path.GetFileNameWithoutExtension(name);
        var ext = Path.GetExtension(name);
        var candidate = name;
        for (var n = 2; taken.Contains(candidate); n++) candidate = $"{stem} ({n}){ext}";
        return candidate;
    }

    /// <summary>The files of a file item that are fetched: those with a valid blob id, at most <see cref="MaxFilesPerItem"/>.</summary>
    private static List<FileBlob> ReceivableFiles(ItemPayload.Clip clip) =>
        [.. clip.FileBlobs.Where(f => Guid.TryParse(f.Blob, out _)).Take(MaxFilesPerItem)];

    /// <summary>The local copy of a received file that's still intact (same size as when it was written), or of a
    /// received folder whose zip is unchanged.</summary>
    private (string Path, long Size)? KeptFile(Dictionary<string, string> known, string blobId) =>
        known.TryGetValue(blobId, out var key) && ParseFileKey(key) is { } kept && SizeOf(kept.Path) == kept.Size ? kept : null;

    /// <summary>A file's length, or a folder's zip size (as last prepared).</summary>
    private long? SizeOf(string path) => FileSize(path) ?? ArchiveOf(path)?.ZipSize;

    /// <summary>The local image file of a blob, if this device still has it.</summary>
    private string? KeptImage(Dictionary<string, string> known, string blobId) =>
        known.TryGetValue(blobId, out var existing) && File.Exists(store.Blobs.PathFor(existing)) ? existing : null;

    private async Task<string?> LocalBlobAsync(SyncSpace space, string itemId, string? blobId, Dictionary<string, string> known,
                                               Dictionary<string, string> blobs, CancellationToken ct)
    {
        if (blobId is null || !Guid.TryParse(blobId, out _)) return null;
        if (KeptImage(known, blobId) is { } existing)
        {
            blobs[existing] = blobId;
            return existing;
        }
        var url = await api.BlobUrlAsync(space.Id, blobId, ct);
        var ciphertext = await api.DownloadAsync(url, ct, DownloadProgress(itemId, blobId));
        var bytes = SyncCrypto.Open(space.ItemKey, ciphertext, SyncCrypto.Aad.Blob(space.Id, blobId));
        var file = blobId + ".png";
        store.Blobs.Write(bytes, file);
        blobs[file] = blobId;
        return file;
    }

    /// <summary>Applies a prepared change. Returns a "sent from" notice when the clip was sent to this device.</summary>
    private (ClipItem Item, string From)? Apply(SyncSpace space, Prepared p)
    {
        var item = p.Item;
        switch (item.Deleted)
        {
            case "trimmed" when space.IsPersonal:
                // The server keeps 200; this device keeps its own longer history.
                if (store.SyncMetaFor(space.Id, item.Id) is { } meta)
                    store.SaveSyncMeta(meta with { Trimmed = true, RemoteSeq = item.Seq });
                return null;
            case not null:
                DeleteLocal(space, item.Id, item.Category);
                store.DeleteSyncMeta(space.Id, item.Id);
                return null;
        }
        var remoteFingerprint = p.Json is { } json ? SyncPayload.Fingerprint(json) : "";
        if (p.KeepLocal)
        {
            // Edited here after the server's version: keep ours. The meta now describes the server's version, so the
            // push sends ours, newer than it.
            var known = store.SyncMetaFor(space.Id, item.Id)!;
            store.SaveSyncMeta(known with { Fingerprint = remoteFingerprint, RemoteSeq = item.Seq, UpdatedAt = item.UpdatedAt,
                AuthorUid = item.AuthorUid ?? known.AuthorUid });
            return null;
        }
        var id = Guid.Parse(item.Id);
        (ClipItem, string)? notice = null;
        switch (p.Payload)
        {
            case ItemPayload.Clip clip:
                if (clip.ToDevice is { } to && to == DeviceId && NowMs - item.UpdatedAt < SentNoticeWindow.TotalMilliseconds)
                {
                    clip.Item.LastCopiedAt = _now();   // at the top
                    notice = (clip.Item, clip.FromDevice is { Length: > 0 } from ? from : "another device");
                }
                if (store.Find(id) is { } old)
                {
                    if (old.ImageFile is { } f && f != clip.Item.ImageFile) store.Blobs.Delete(f);
                    if (old.ThumbnailFile is { } t && t != clip.Item.ThumbnailFile) store.Blobs.Delete(t);
                }
                store.Put(clip.Item);
                store.PruneSyncedFiles(clip.Item);   // files the previous version had
                break;
            case ItemPayload.SnippetPayload s:
                store.PutSnippet(s.Snippet);
                break;
            case ItemPayload.FolderPayload f:
                store.PutFolder(f.Folder);   // clips that already name it move into it
                break;
            case ItemPayload.Otp otp when space.Info.Kind == SpaceKinds.Authenticator:
                Authenticators.Put(otp.Authenticator with { SpaceId = space.Id, Shares = Authenticators.Find(otp.Authenticator.Id)?.Shares });
                break;
            case ItemPayload.Secret secret:
                vault.Put(id, secret.Name, secret.Value, space.LocalId, secret.Extras);
                store.SetSecretFolder(ClipStore.SyncId(id), secret.Folder);   // an unknown id reads as the root
                break;
        }
        // Remember the local rendering, so a payload written by another platform doesn't bounce back. After merging
        // local copy activity, remember the server's version instead, so the merged one is pushed.
        // Without a local copy (e.g. Credential Manager refused the write) there's no meta, so nothing is deleted remotely.
        if (Local(space, item.Id, item.Category) is not { } local) return notice;
        var fingerprint = p.Dirty ? remoteFingerprint : SyncPayload.Fingerprint(Render(local, p.Blobs).Payload);
        var author = item.AuthorUid ?? store.SyncMetaFor(space.Id, item.Id)?.AuthorUid;
        store.SaveSyncMeta(new SyncMeta(space.Id, item.Id, item.Category, fingerprint, item.Seq, item.UpdatedAt, false, p.Blobs, author));
        return notice;
    }

    private void DeleteLocal(SyncSpace space, string itemId, string category)
    {
        if (!Guid.TryParse(itemId, out var id)) return;
        if (Authenticators.Find(ClipStore.SyncId(id)) is { } a && a.SpaceId == space.Id)
        {
            Authenticators.Delete(a.Id);
            return;
        }
        if (store.Find(id) is { } clip && clip.SpaceId == space.LocalId) store.Delete(clip);
        if (category is SyncCategory.History or SyncCategory.Pinned) return;
        // Only the folder: its clips keep naming it and read as the root of Saved, without being pushed again.
        if (store.FindFolder(id) is { } folder && folder.SpaceId == space.LocalId) store.RemoveFolder(folder.Id);
        if (store.AllSnippets().FirstOrDefault(s => s.Id == id && s.SpaceId == space.LocalId) is { } snippet) store.DeleteSnippet(snippet);
        if (vault.Secrets.FirstOrDefault(s => SecretGuid(s) == id && s.SpaceId == space.LocalId) is { } secret)
        {
            vault.Delete(secret);
            store.SetSecretFolder(secret.Id, null);
        }
    }

    // MARK: Local items

    private abstract record LocalItem(string Id)
    {
        public sealed record Clip(string Id, ClipItem Item) : LocalItem(Id);
        public sealed record SnippetItem(string Id, Snippet Snippet) : LocalItem(Id);
        public sealed record FolderItem(string Id, ClipFolder Folder) : LocalItem(Id);
        public sealed record Secret(string Id, SecretRef Ref, string Value, string? Extras) : LocalItem(Id);
        public sealed record OtpItem(string Id, Authenticator Authenticator) : LocalItem(Id);
    }

    private sealed record Rendered(JsonObject Payload, string Category, long SortAt);

    private Rendered Render(LocalItem local, IReadOnlyDictionary<string, string> blobs, bool includeRichText = true) => local switch
    {
        LocalItem.Clip c => new(
            SyncPayload.ForClip(c.Item, Lookup(blobs, c.Item.ImageFile), Lookup(blobs, c.Item.ThumbnailFile), includeRichText, FileBlobs(c.Item, blobs)),
            SyncCategory.ForClip(c.Item), SyncPayload.Millis(c.Item.LastCopiedAt)),
        LocalItem.SnippetItem s => new(SyncPayload.ForSnippet(s.Snippet), SyncCategory.Snippet, SyncPayload.Millis(s.Snippet.UpdatedAt)),
        LocalItem.FolderItem f => new(SyncPayload.ForFolder(f.Folder), SyncCategory.Folder, SyncPayload.Millis(f.Folder.CreatedAt)),
        LocalItem.Secret k => new(SyncPayload.ForSecret(k.Ref.Name, k.Value, k.Ref.CreatedAt, store.SecretFolderId(k.Ref.Id), k.Extras), SyncCategory.Secret,
            SyncPayload.Millis(k.Ref.CreatedAt ?? _now())),
        LocalItem.OtpItem o => new(SyncPayload.ForOtp(o.Authenticator), SyncCategory.Otp, SyncPayload.Millis(o.Authenticator.CreatedAt)),
        _ => throw new InvalidOperationException(),
    };

    private static string? Lookup(IReadOnlyDictionary<string, string> blobs, string? file) =>
        file is not null && blobs.TryGetValue(file, out var id) ? id : null;

    // A file's blob map key is "path|size": a file whose size changed on disk no longer matches, so it's uploaded again.
    private static string FileKey(string path, long size) => $"{path}|{size}";

    private static (string Path, long Size)? ParseFileKey(string key)
    {
        var bar = key.LastIndexOf('|');
        return bar > 0 && long.TryParse(key.AsSpan(bar + 1), out var size) ? (key[..bar], size) : null;
    }

    /// <summary>The length of a regular file, or null for a folder or a missing file.</summary>
    private static long? FileSize(string path)
    {
        try { return new FileInfo(path) is { Exists: true } info ? info.Length : null; }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or ArgumentException or NotSupportedException) { return null; }
    }

    /// <summary>The files and folders of a file item that are on the server (in <paramref name="blobs"/>), in the item's order.</summary>
    private List<FileBlob> FileBlobs(ClipItem item, IReadOnlyDictionary<string, string> blobs)
    {
        if (item.Kind != ClipKind.File || blobs.Count == 0) return [];
        var uploaded = new Dictionary<string, (long Size, string Blob)>();
        foreach (var (key, blob) in blobs)
            if (ParseFileKey(key) is { } k) uploaded[k.Path] = (k.Size, blob);
        var list = new List<FileBlob>();
        foreach (var path in item.Files.Distinct())
        {
            if (!uploaded.TryGetValue(path, out var u)) continue;
            if (FileSize(path) == u.Size) list.Add(new FileBlob(Path.GetFileName(path), u.Blob, u.Size));
            else if (ArchiveOf(path)?.ZipSize == u.Size) list.Add(new FileBlob(FolderZip.Name(path) + ".zip", u.Blob, u.Size, Folder: true));
        }
        return list;
    }

    private LocalItem? Local(SyncSpace space, string itemId, string category)
    {
        if (!Guid.TryParse(itemId, out var id)) return null;
        if (space.Info.Kind == SpaceKinds.Authenticator)
            return Authenticators.Find(ClipStore.SyncId(id)) is { } a && a.SpaceId == space.Id ? new LocalItem.OtpItem(itemId, a) : null;
        if (store.Find(id) is { } clip && clip.SpaceId == space.LocalId) return new LocalItem.Clip(itemId, clip);
        if (store.AllSnippets().FirstOrDefault(s => s.Id == id && s.SpaceId == space.LocalId) is { } snippet)
            return new LocalItem.SnippetItem(itemId, snippet);
        if (store.FindFolder(id) is { } folder && folder.SpaceId == space.LocalId) return new LocalItem.FolderItem(itemId, folder);
        if (vault.Secrets.FirstOrDefault(s => SecretGuid(s) == id && s.SpaceId == space.LocalId) is { } secret
            && vault.ReadValue(secret) is { } value)
            return new LocalItem.Secret(itemId, secret, value, vault.ReadExtras(secret));
        return null;
    }

    private static Guid? SecretGuid(SecretRef secret) => Guid.TryParse(secret.Id, out var g) ? g : null;

    /// <summary>Everything in a space that should be on the server. Personal history: only the newest 200.</summary>
    private (List<LocalItem> Push, HashSet<string> Live) LocalItems(SyncSpace space)
    {
        var push = new List<LocalItem>();
        var live = new HashSet<string>();
        if (space.Info.Kind == SpaceKinds.Authenticator)
        {
            foreach (var a in Authenticators.All.Where(a => a.SpaceId == space.Id))
            {
                live.Add(a.Id);
                push.Add(new LocalItem.OtpItem(a.Id, a));
            }
            return (push, live);
        }
        var history = 0;
        foreach (var clip in store.ItemsInSpace(space.LocalId))   // newest first
        {
            var id = ClipStore.SyncId(clip.Id);
            live.Add(id);
            if (!clip.IsPinned && history++ >= HistoryLimit) continue;
            push.Add(new LocalItem.Clip(id, clip));
        }
        foreach (var snippet in store.AllSnippets().Where(s => s.SpaceId == space.LocalId))
        {
            var id = ClipStore.SyncId(snippet.Id);
            live.Add(id);
            push.Add(new LocalItem.SnippetItem(id, snippet));
        }
        foreach (var folder in store.FoldersInSpace(space.LocalId))
        {
            var id = ClipStore.SyncId(folder.Id);
            live.Add(id);
            push.Add(new LocalItem.FolderItem(id, folder));
        }
        foreach (var secret in vault.Secrets.Where(s => s.SpaceId == space.LocalId && space.CanSeeSecrets))
        {
            if (SecretGuid(secret) is not { } guid) continue;
            var id = ClipStore.SyncId(guid);
            live.Add(id);
            if (vault.ReadValue(secret) is { } value) push.Add(new LocalItem.Secret(id, secret, value, vault.ReadExtras(secret)));
        }
        return (push, live);
    }

    // MARK: Push

    /// <summary>Why the server refused an item for good, or null when the refusal is temporary.</summary>
    private static bool IsRefusedForGood(string code) => code is "too_large" or "invalid" or "forbidden";

    private async Task PushAsync(SyncSpace space, SyncReport report, CancellationToken ct)
    {
        store.ConvergeDuplicates(space.LocalId);
        var metas = store.SyncMetas(space.Id).ToDictionary(m => m.LocalId);
        var (push, live) = LocalItems(space);

        // Deletions first: they free quota, and an upload refused for quota must never hold them back.
        foreach (var meta in metas.Values.Where(m => !live.Contains(m.LocalId)))
        {
            ct.ThrowIfCancellationRequested();
            if (meta.Trimmed)
            {
                store.DeleteSyncMeta(space.Id, meta.LocalId);
                continue;
            }
            try
            {
                var outcome = await api.DeleteItemAsync(space.Id, meta.LocalId, Math.Max(NowMs, meta.UpdatedAt + 1), ct);
                switch (outcome)
                {
                    case WriteOutcome.Conflict { Current.Deleted: null } conflict:
                        await ApplyCurrentAsync(space, conflict.Current, ct);   // changed elsewhere after we deleted it: keep it
                        break;
                    default:
                        store.DeleteSyncMeta(space.Id, meta.LocalId);
                        report.Deleted++;
                        foreach (var key in _refusedForNow.Where(r => r.Value.Reason == "quota_exceeded").Select(r => r.Key).ToList())
                            _refusedForNow.Remove(key);
                        break;
                }
            }
            catch (SyncApiException ex) when (ex.Code == "forbidden")
            {
                // Someone else's item in a group: it stays deleted on this device only.
                Logger?.Invoke($"Not allowed to delete {meta.LocalId} in {space.Id}; deleted on this device only");
                store.DeleteSyncMeta(space.Id, meta.LocalId);
            }
            catch (SyncApiException ex) when (ex.Code is "quota_exceeded" or "clock_skew")
            {
                Note(report, space, ex);
            }
        }

        foreach (var gone in _leftOut.Keys.Where(k => k.Space == space.Id && !live.Contains(k.Id)).ToList()) _leftOut.Remove(gone);
        // Without Send nothing new or changed goes up (deleting one's own earlier items still does, above). Edits made
        // here meanwhile stay on this device, and go up if Send comes back.
        if (!space.CanSend) return;
        foreach (var key in _refusedForNow.Where(r => r.Key.Space == space.Id && r.Value.Reason == SendNotAllowed).Select(r => r.Key).ToList())
            _refusedForNow.Remove(key);
        var refused = store.SyncRejections(space.Id);
        foreach (var stale in refused.Keys.Where(id => !live.Contains(id))) store.ClearSyncRejected(space.Id, stale);
        foreach (var local in push)
        {
            ct.ThrowIfCancellationRequested();
            var meta = metas.GetValueOrDefault(local.Id);
            var rendered = Render(local, meta?.BlobMap ?? new Dictionary<string, string>());
            var fingerprint = SyncPayload.Fingerprint(rendered.Payload);
            if (meta is not null && meta.Category == rendered.Category && meta.Fingerprint == fingerprint) continue;
            // A contact's item stays theirs: the server would make an edit (a label, a copy) ours, and it would show
            // up in their Inbox as sent by us. The edit stays on this device.
            if (space.IsDirect && meta?.AuthorUid is { } author && author != Identity.Uid) continue;
            if (refused.GetValueOrDefault(local.Id) == fingerprint) continue;
            if (_refusedForNow.TryGetValue((space.Id, local.Id), out var now) && now.Fingerprint == fingerprint)
            {
                if (now.Reason == "clock_skew") report.ClockSkew = true;   // still waiting for the clock
                continue;
            }
            try
            {
                if (await PushItemAsync(space, local, meta, ct)) report.Pushed++;
                if (refused.ContainsKey(local.Id)) store.ClearSyncRejected(space.Id, local.Id);
            }
            catch (SyncApiException ex) when (IsRefusedForGood(ex.Code))
            {
                // forbidden: an edit of someone else's group item. The edit stays on this device.
                Logger?.Invoke($"Server refused item {local.Id}: {ex.Message}");
                report.Warnings.Add(ex.Code == "forbidden" ? $"Only its author or the group's owner can change an item in {space.Name ?? "a group"}." : ex.Message);
                store.SetSyncRejected(space.Id, local.Id, fingerprint, ex.Code);
            }
            catch (SyncApiException ex) when (ex.Code is "quota_exceeded" or "clock_skew")
            {
                Note(report, space, ex);
                _refusedForNow[(space.Id, local.Id)] = (fingerprint, ex.Code);
            }
            catch (SyncApiException ex) when (ex.Code == SendNotAllowed)
            {
                // Send was turned off after the last look at the spaces: the next tick learns it. Nothing else here goes up now.
                Logger?.Invoke($"Not allowed to send to {space.Id}: {ex.Message}");
                report.Warnings.Add($"You can't send to {space.Name ?? "this group"}.");
                _refusedForNow[(space.Id, local.Id)] = (fingerprint, ex.Code);
                break;
            }
        }
    }

    /// <summary>403 for a write to a group whose owner turned this user's Send off.</summary>
    public const string SendNotAllowed = "send_not_allowed";

    private void Note(SyncReport report, SyncSpace space, SyncApiException ex)
    {
        Logger?.Invoke($"{ex.Code} in {space.Id}: {ex.Message}");
        if (ex.Code == "clock_skew") report.ClockSkew = true;
        else report.Warnings.Add(ex.Message);
    }

    /// <summary>Uploads new blobs, encrypts and PUTs one item. False when it was skipped. <paramref name="extra"/>
    /// fields (toDevice) go into this one write only.</summary>
    private async Task<bool> PushItemAsync(SyncSpace space, LocalItem local, SyncMeta? meta, CancellationToken ct, JsonObject? extra = null)
    {
        var blobs = new Dictionary<string, string>();
        var refusedFingerprint = SyncPayload.Fingerprint(Render(local, meta?.BlobMap ?? new Dictionary<string, string>()).Payload);
        if (local is LocalItem.Clip { Item: var clip })
        {
            foreach (var file in new[] { clip.ImageFile, clip.ThumbnailFile }.OfType<string>())
            {
                // A trimmed item's blobs were deleted on the server; its map only keeps the fingerprint stable.
                if (meta is { Trimmed: false } && meta.BlobMap.TryGetValue(file, out var known)) { blobs[file] = known; continue; }
                var path = store.Blobs.PathFor(file);
                if (!File.Exists(path)) continue;
                var bytes = await File.ReadAllBytesAsync(path, ct);
                if (bytes.Length > MaxFileBytes)
                {
                    Logger?.Invoke($"Image of {local.Id} is too large to sync");
                    store.SetSyncRejected(space.Id, local.Id, refusedFingerprint, "too_large");
                    return false;
                }
                var blobId = Guid.NewGuid().ToString("D");
                var ciphertext = SyncCrypto.Seal(space.ItemKey, bytes, SyncCrypto.Aad.Blob(space.Id, blobId));
                await api.RegisterAndUploadBlobAsync(space.Id, blobId, ciphertext, ct);
                blobs[file] = blobId;
            }
            if (clip.Kind == ClipKind.File)
            {
                var tooLarge = await UploadFilesAsync(space, clip, meta, blobs, ct);
                if (tooLarge.Count == 0) _leftOut.Remove((space.Id, local.Id));
                else _leftOut[(space.Id, local.Id)] = tooLarge.Count == 1
                    ? $"“{tooLarge[0]}” is larger than {IncomingDownload.FormatSize(MaxFileBytes)}, so it doesn't sync."
                    : $"{tooLarge.Count} files are larger than {IncomingDownload.FormatSize(MaxFileBytes)}, so they don't sync.";
            }
        }
        var full = Render(local, blobs);
        var category = full.Category;
        var updatedAt = Math.Max(NowMs, (meta?.UpdatedAt ?? 0) + 1);
        var sealedItem = Seal(space, local.Id, category, Written(full.Payload, updatedAt, extra));
        if (sealedItem.Length > MaxItemBytes && local is LocalItem.Clip { Item.Kind: ClipKind.RichText })   // drop rtf/html
            sealedItem = Seal(space, local.Id, category, Written(Render(local, blobs, includeRichText: false).Payload, updatedAt, extra));
        if (sealedItem.Length > MaxItemBytes)
        {
            Logger?.Invoke($"Item {local.Id} is too large to sync");
            store.SetSyncRejected(space.Id, local.Id, refusedFingerprint, "too_large");
            return false;
        }
        var outcome = await api.PutItemAsync(space.Id, local.Id, category, full.SortAt, updatedAt, sealedItem, BlobIds(full.Payload), ct);
        switch (outcome)
        {
            case WriteOutcome.Saved saved:
                // An edit (a pin, a label) keeps the original author; a first upload is ours.
                store.SaveSyncMeta(new SyncMeta(space.Id, local.Id, category, SyncPayload.Fingerprint(full.Payload), saved.Seq, updatedAt, false, blobs,
                    meta?.AuthorUid ?? Identity.Uid));
                foreach (var trimmed in saved.Trimmed) Trim(space, trimmed);
                return true;
            case WriteOutcome.Conflict conflict:
                await ApplyCurrentAsync(space, conflict.Current, ct);
                return false;
        }
        return false;
    }

    /// <summary>The payload as written: with <c>rev</c> (the updatedAt sent with it) and this write's extra fields.</summary>
    private static JsonObject Written(JsonObject payload, long updatedAt, JsonObject? extra)
    {
        var written = (JsonObject)payload.DeepClone();
        written["rev"] = updatedAt;
        foreach (var (key, value) in extra ?? []) written[key] = value?.DeepClone();
        return written;
    }

    /// <summary>Uploads a file item's regular files and folder zips that fit in a blob, at most
    /// <see cref="MaxFilesPerItem"/>, reusing blobs already on the server. The others stay listed by path only.
    /// Returns the names of those too large.</summary>
    private async Task<List<string>> UploadFilesAsync(SyncSpace space, ClipItem clip, SyncMeta? meta, Dictionary<string, string> blobs, CancellationToken ct)
    {
        var uploaded = 0;
        var tooLarge = new List<string>();
        foreach (var path in clip.Files.Distinct())
        {
            if (uploaded == MaxFilesPerItem) break;
            if (FileSize(path) is null && Directory.Exists(path))
            {
                switch (await UploadFolderAsync(space, clip, path, meta, blobs, ct))
                {
                    case true: uploaded++; break;
                    case false: tooLarge.Add(FolderZip.Name(path)); break;
                }
                continue;
            }
            if (FileSize(path) is not { } size) continue;   // gone
            if (size > MaxFileBytes)
            {
                tooLarge.Add(Path.GetFileName(path));
                continue;
            }
            if (meta is { Trimmed: false } && meta.BlobMap.TryGetValue(FileKey(path, size), out var known))
            {
                blobs[FileKey(path, size)] = known;
                uploaded++;
                continue;
            }
            byte[] bytes;
            try { bytes = await File.ReadAllBytesAsync(path, ct); }
            catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
            {
                Logger?.Invoke($"Couldn't read a file of {ClipStore.SyncId(clip.Id)}: {ex.Message}");
                continue;
            }
            if (bytes.Length > MaxFileBytes)   // grew since
            {
                tooLarge.Add(Path.GetFileName(path));
                continue;
            }
            var blobId = Guid.NewGuid().ToString("D");
            var ciphertext = SyncCrypto.Seal(space.ItemKey, bytes, SyncCrypto.Aad.Blob(space.Id, blobId));
            await api.RegisterAndUploadBlobAsync(space.Id, blobId, ciphertext, ct);
            blobs[FileKey(path, bytes.Length)] = blobId;
            uploaded++;
        }
        return tooLarge;
    }

    /// <summary>Uploads a folder's prepared zip (or reuses its blob). True when it's on the server, false when it's too
    /// large, null when it couldn't be zipped or read.</summary>
    private async Task<bool?> UploadFolderAsync(SyncSpace space, ClipItem clip, string path, SyncMeta? meta, Dictionary<string, string> blobs,
                                                CancellationToken ct)
    {
        if (!_archives.TryGetValue(path, out var archive)) return null;
        if (archive.ZipPath is null || archive.ZipSize > MaxFileBytes) return false;
        var key = FileKey(path, archive.ZipSize);
        if (meta is { Trimmed: false } && meta.BlobMap.TryGetValue(key, out var known))
        {
            blobs[key] = known;
            return true;
        }
        byte[] bytes;
        try { bytes = await File.ReadAllBytesAsync(archive.ZipPath, ct); }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            Logger?.Invoke($"Couldn't read the zip of a folder of {ClipStore.SyncId(clip.Id)}: {ex.Message}");
            return null;
        }
        if (bytes.Length != archive.ZipSize) return null;   // replaced since it was prepared
        var blobId = Guid.NewGuid().ToString("D");
        var ciphertext = SyncCrypto.Seal(space.ItemKey, bytes, SyncCrypto.Aad.Blob(space.Id, blobId));
        await api.RegisterAndUploadBlobAsync(space.Id, blobId, ciphertext, ct);
        blobs[key] = blobId;
        return true;
    }

    /// <summary>The item's <c>blobIds</c>: image, thumbnail, then the files in payload order.</summary>
    private static List<string> BlobIds(JsonObject payload) =>
    [
        .. new[] { payload["imageBlob"], payload["thumbBlob"] }
            .Concat((payload["fileBlobs"] as JsonArray ?? []).Select(f => f?["blob"]))
            .OfType<JsonValue>().Select(v => v.GetValue<string>()).Distinct(),
    ];

    private static byte[] Seal(SyncSpace space, string id, string category, JsonObject payload) =>
        SyncCrypto.Seal(space.ItemKey, SyncPayload.Encode(payload), SyncCrypto.Aad.Item(space.Id, id, category));

    /// <summary>A 409's <c>current</c> is applied like a pulled change, even over unpushed local changes.</summary>
    private async Task ApplyCurrentAsync(SyncSpace space, RemoteItem current, CancellationToken ct)
    {
        try
        {
            if (await PrepareAsync(space, current, force: true, ct) is { } prepared)
            {
                using var _ = store.Batch();
                Apply(space, prepared);
            }
        }
        finally { EndDownloads([current.Id]); }
    }

    /// <summary>Personal: stop tracking but keep the local copy. Group: the server is the source, so delete it.</summary>
    private void Trim(SyncSpace space, string itemId)
    {
        if (space.IsPersonal)
        {
            if (store.SyncMetaFor(space.Id, itemId) is { } meta) store.SaveSyncMeta(meta with { Trimmed = true });
            return;
        }
        DeleteLocal(space, itemId, SyncCategory.History);
        store.DeleteSyncMeta(space.Id, itemId);
    }

    // MARK: Send to device

    /// <summary>Puts a clip at the top of the personal history and uploads it addressed to one device (a session id
    /// from GET /v1/sessions), which shows "Sent from <paramref name="fromDevice"/>". Group items are copied to the
    /// personal space first. False when the server had a newer version (it was applied instead).</summary>
    public async Task<bool> SendToDeviceAsync(ClipItem item, string deviceId, string fromDevice, CancellationToken ct = default)
    {
        if (Space(Identity.PersonalSpaceId) is not { } personal) throw new SyncUserException("Your personal sync space isn't available right now.");
        var target = item.SpaceId is null && store.Find(item.Id) is { } existing ? existing : store.CopyToSpace(item, null);
        store.Touch(target, _now());
        var id = ClipStore.SyncId(target.Id);
        if (target.Kind == ClipKind.File) await PrepareFolderArchivesAsync(target.Files, sweep: false, ct);
        return await PushItemAsync(personal, new LocalItem.Clip(id, store.Find(target.Id)!), store.SyncMetaFor(personal.Id, id), ct,
            new JsonObject { ["toDevice"] = deviceId, ["fromDevice"] = fromDevice });
    }

    // MARK: Incoming downloads

    public static readonly TimeSpan DownloadsNoticeInterval = TimeSpan.FromMilliseconds(100);

    /// <summary>A clip being downloaded (<paramref name="Key"/>: its remote id): per blob, the bytes received and the
    /// expected size.</summary>
    private sealed record Incoming(string Key, Guid Id, string SpaceId, string Name, Dictionary<string, (long Received, long Size)> Blobs);

    private readonly Lock _incomingLock = new();
    private readonly List<Incoming> _incoming = [];   // in arrival order
    private IReadOnlyList<IncomingDownload>? _downloads;
    private long _downloadsNoticeAt;
    private bool _downloadsNoticeQueued;

    /// <summary>Received clips whose image or files are downloading right now, oldest first. Safe to read from any thread.</summary>
    public IReadOnlyList<IncomingDownload> Downloads
    {
        get
        {
            lock (_incomingLock)
                return _downloads ??= [.. _incoming.Select(i =>
                {
                    var total = i.Blobs.Values.Sum(b => b.Size);
                    return new IncomingDownload(i.Id, i.SpaceId, i.Name, Math.Min(i.Blobs.Values.Sum(b => b.Received), total), total);
                })];
        }
    }

    /// <summary><see cref="Downloads"/> changed. At most every <see cref="DownloadsNoticeInterval"/> (the last change
    /// always follows), and possibly on a thread-pool thread.</summary>
    public event Action? DownloadsChanged;

    /// <summary>Starts showing a clip as incoming when its image or files aren't on this device yet.</summary>
    private void TrackDownload(SyncSpace space, string itemId, ItemPayload.Clip clip, Dictionary<string, string> known)
    {
        // Sizes are compared with ciphertext Content-Lengths: + the seal overhead.
        var blobs = new Dictionary<string, (long Received, long Size)>();
        foreach (var (blob, size) in new[] { (clip.ImageBlob, clip.Item.ByteCount), (clip.ThumbBlob, 0L) })
            if (blob is not null && Guid.TryParse(blob, out _) && KeptImage(known, blob) is null) blobs[blob] = (0, size > 0 ? size + SealOverhead : 0);
        var files = ReceivableFiles(clip);
        foreach (var file in files.Where(f => KeptFile(known, f.Blob) is null)) blobs[file.Blob] = (0, file.Size + SealOverhead);
        if (blobs.Count == 0) return;
        var first = files.Count == 0 ? null : files[0].Folder ? FolderZip.StripZip(files[0].Name) : files[0].Name;
        var name = first is null ? "Image" : SafeFileName(first) + (files.Count > 1 ? $" +{files.Count - 1} more" : "");
        lock (_incomingLock)
        {
            _incoming.RemoveAll(i => i.Key == itemId);
            _incoming.Add(new Incoming(itemId, clip.Item.Id, space.Id, name, blobs));
        }
        NotifyDownloads();
    }

    private Action<long, long?> DownloadProgress(string itemId, string blobId) => (received, length) =>
    {
        lock (_incomingLock)
        {
            if (_incoming.Find(i => i.Key == itemId) is not { } incoming || !incoming.Blobs.TryGetValue(blobId, out var blob)) return;
            incoming.Blobs[blobId] = (received, length ?? blob.Size);
        }
        NotifyDownloads();
    };

    private void EndDownloads(IEnumerable<string> itemIds)
    {
        var ended = itemIds.ToHashSet();
        int removed;
        lock (_incomingLock) removed = _incoming.RemoveAll(i => ended.Contains(i.Key));
        if (removed > 0) NotifyDownloads();
    }

    /// <summary>Forgets every download in progress: the engine is being dropped.</summary>
    public void ClearDownloads()
    {
        int removed;
        lock (_incomingLock)
        {
            removed = _incoming.Count;
            _incoming.Clear();
        }
        if (removed > 0) NotifyDownloads();
    }

    /// <summary>Raises <see cref="DownloadsChanged"/> now, or once the interval since the last one has passed.</summary>
    private void NotifyDownloads()
    {
        lock (_incomingLock)
        {
            _downloads = null;
            if (_downloadsNoticeQueued) return;
            var wait = _downloadsNoticeAt + (long)DownloadsNoticeInterval.TotalMilliseconds - Environment.TickCount64;
            if (wait > 0)
            {
                _downloadsNoticeQueued = true;
                _ = Task.Delay(TimeSpan.FromMilliseconds(wait)).ContinueWith(_ =>
                {
                    lock (_incomingLock)
                    {
                        _downloadsNoticeQueued = false;
                        _downloadsNoticeAt = Environment.TickCount64;
                    }
                    DownloadsChanged?.Invoke();
                }, TaskScheduler.Default);
                return;
            }
            _downloadsNoticeAt = Environment.TickCount64;
        }
        DownloadsChanged?.Invoke();
    }
}
