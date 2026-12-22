using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json.Nodes;
using Clipboard2.Core.Sharing;

namespace Clipboard2.Core.Sync;

// MARK: Wire types (docs/sync/PROTOCOL.md → API)

/// <param name="Username">Null when none was chosen, or the server doesn't know usernames yet.</param>
public sealed record AccountInfo(string Uid, string Email, byte[] Salt, int Iterations, byte[] WrappedAccountKey,
                                 byte[] PublicKey, byte[] WrappedPrivateKey, string PersonalSpaceId, string? Username = null);

/// <param name="Members">Member uid → name (username, or the email's part before @); null from servers without it.</param>
/// <param name="CanSend">The caller may add to the group; true when the server doesn't say.</param>
/// <param name="CanSeeSecrets">The caller gets the group's secrets; true when the server doesn't say.</param>
public sealed record SpaceInfo(string Id, string Kind, string Role, string OwnerUid, byte[] WrappedKey, byte[]? EncryptedName,
                               int MemberCount, long CreatedAt, IReadOnlyDictionary<string, string>? Members = null,
                               bool CanSend = true, bool CanSeeSecrets = true)
{
    public bool IsPersonal => Kind == "personal";
}

public sealed record RemoteItem(string Id, string Category, long Seq, long SortAt, long UpdatedAt, string? Deleted,
                                byte[]? Ciphertext, IReadOnlyList<string> BlobIds, string? AuthorUid);

public sealed record ChangesPage(IReadOnlyList<RemoteItem> Items, long NextSince, bool HasMore, bool ResetRequired);

public sealed record Kdf(byte[] Salt, int Iterations);

public sealed record SessionInfo(string Token, long ExpiresAt, AccountInfo Account);

public sealed record PendingInvite(string InviteId, long CreatedAt, long ExpiresAt);

/// <param name="Kind">"group", or "direct" for a contact code (servers before contacts send no kind: "group").</param>
/// <param name="OwnerName">For a contact code: whoever made it (username, or the email's part before @).</param>
public sealed record InviteInfo(string SpaceId, byte[] SealedKey, byte[]? EncryptedName, int MemberCount, long ExpiresAt,
                                string Kind = "group", string? OwnerName = null);

/// <summary>Someone found by username, with the public key to wrap a contact's space key to.</summary>
public sealed record SyncUser(string Uid, string? Username, string Name, byte[] PublicKey);

/// <summary>A pending contact request (docs/sync/PROTOCOL.md → Contacts). Incoming: <see cref="Uid"/> and
/// <see cref="Name"/> are the requester's; outgoing: the recipient's.</summary>
public sealed record ContactRequest(string SpaceId, string Uid, string? Username, string Name, long CreatedAt);

/// <summary>An open one-time contact code (the code itself is never sent again).</summary>
public sealed record ContactCode(string SpaceId, string InviteId, long CreatedAt, long ExpiresAt);

/// <param name="Name">The username, or the email's part before @ (servers before October 2026 send only the email).</param>
/// <param name="CanSend">May add to the group (docs/features/member-access.md); true when the server doesn't say.</param>
/// <param name="CanSeeSecrets">Gets the group's secrets; true when the server doesn't say.</param>
public sealed record GroupMember(string Uid, string Name, string Role, string? Username = null, bool CanSend = true, bool CanSeeSecrets = true)
{
    public bool IsOwner => Role == "owner";
}

/// <summary>A sign-up code just created: <see cref="Code"/> is shown once.</summary>
public sealed record SignupCode(string Id, string Code, long ExpiresAt);

/// <summary>An unused sign-up code (the code itself is never sent again).</summary>
public sealed record OpenSignupCode(string Id, long CreatedAt, long ExpiresAt);

/// <summary>One signed-in session of this account: a device. Times are UTC.</summary>
public sealed record SyncDevice(string Id, string Name, DateTime CreatedAt, DateTime LastUsedAt, bool IsCurrent);

/// <summary>A share of one of the caller's authenticators. Times are milliseconds.</summary>
public sealed record OtpShareInfo(string Uid, string Name, long CodesUntil, long CreatedAt);

/// <summary>An authenticator shared with the caller: its latest sealed batch (null until topped up).</summary>
public sealed record SharedCodes(string SpaceId, string OwnerUid, string OwnerName, long CodesUntil, byte[]? SealedCodes, long UpdatedAt);

public sealed record BlobUpload(string Url, string Method, IReadOnlyDictionary<string, string> Headers);

public abstract record WriteOutcome
{
    public sealed record Saved(long Seq, IReadOnlyList<string> Trimmed) : WriteOutcome;
    public sealed record Conflict(RemoteItem Current) : WriteOutcome;
}

public sealed class SyncApiException(HttpStatusCode status, string code, string message, TimeSpan? retryAfter = null) : Exception(message)
{
    public HttpStatusCode Status { get; } = status;
    /// <summary>The server's error code (unauthenticated, invalid_credentials, quota_exceeded…) or "network".</summary>
    public string Code { get; } = code;
    public TimeSpan? RetryAfter { get; } = retryAfter;
}

/// <summary>The clipboard2-api client. Authenticated calls send the session token.</summary>
public sealed class SyncApi(Func<string?> token, Func<string> baseUrl, HttpClient? http = null) : IShareUploader
{
    private readonly HttpClient _http = http ?? SyncConfig.Http;

    public HttpRequestMessage MakeRequest(HttpMethod method, string path, JsonNode? body, string? token)
    {
        var request = new HttpRequestMessage(method, baseUrl().TrimEnd('/') + path);
        if (token is not null) request.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
        if (body is not null) request.Content = new StringContent(body.ToJsonString(), Encoding.UTF8, "application/json");
        return request;
    }

    // MARK: Auth and sessions

    /// <summary>The account's KDF parameters (a deterministic fake for unknown emails).</summary>
    public async Task<Kdf> PreloginAsync(string email, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/auth/prelogin", new JsonObject { ["email"] = SyncCrypto.NormalizeEmail(email) }, ct, anonymous: true);
        return KdfFrom(json?["kdf"] as JsonObject);
    }

    public async Task<SessionInfo> SignupAsync(string email, byte[] authKey, Kdf kdf, string uid, byte[] wrappedAccountKey, byte[] publicKey,
                                               byte[] wrappedPrivateKey, string personalSpaceId, byte[] personalWrappedKey,
                                               string? deviceName = null, string? username = null, string? signupCode = null,
                                               string? groupInviteId = null, CancellationToken ct = default)
    {
        var body = new JsonObject
        {
            ["email"] = SyncCrypto.NormalizeEmail(email),
            ["authKey"] = B64(authKey),
            ["kdf"] = new JsonObject { ["salt"] = B64(kdf.Salt), ["iterations"] = kdf.Iterations },
            ["uid"] = uid,
            ["wrappedAccountKey"] = B64(wrappedAccountKey),
            ["publicKey"] = B64(publicKey),
            ["wrappedPrivateKey"] = B64(wrappedPrivateKey),
            ["personalSpace"] = new JsonObject { ["id"] = personalSpaceId, ["wrappedKey"] = B64(personalWrappedKey) },
        };
        if (deviceName is not null) body["deviceName"] = deviceName;
        if (username is not null) body["username"] = username;
        if (signupCode is not null) body["signupCode"] = signupCode;
        if (groupInviteId is not null) body["groupInviteId"] = groupInviteId;
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/auth/signup", body, ct, anonymous: true);
        return Session(json!);
    }

    public async Task<SessionInfo> LoginAsync(string email, byte[] authKey, string? deviceName = null, CancellationToken ct = default)
    {
        var body = new JsonObject { ["email"] = SyncCrypto.NormalizeEmail(email), ["authKey"] = B64(authKey) };
        if (deviceName is not null) body["deviceName"] = deviceName;
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/auth/login", body, ct, anonymous: true);
        return Session(json!);
    }

    public Task LogoutAsync(CancellationToken ct = default) => SendAsync(HttpMethod.Post, "/v1/auth/logout", null, ct);

    /// <summary>Replaces the password verifier and wrappedAK; every other session is revoked.</summary>
    public Task ChangePasswordAsync(byte[] authKey, byte[] newAuthKey, Kdf kdf, byte[] wrappedAccountKey, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Put, "/v1/account/password", new JsonObject
        {
            ["authKey"] = B64(authKey),
            ["newAuthKey"] = B64(newAuthKey),
            ["kdf"] = new JsonObject { ["salt"] = B64(kdf.Salt), ["iterations"] = kdf.Iterations },
            ["wrappedAccountKey"] = B64(wrappedAccountKey),
        }, ct);

    public async Task<AccountInfo> GetAccountAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/account", null, ct);
        return Account(json!);
    }

    /// <summary>Sets or changes the username; returns it as the server stored it (trimmed, NFC).</summary>
    public async Task<string> SetUsernameAsync(string username, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Put, "/v1/account/username", new JsonObject { ["username"] = username }, ct);
        return json?["username"] is JsonValue v ? v.GetValue<string>() : username;
    }

    public Task DeleteAccountAsync(byte[] authKey, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, "/v1/account", new JsonObject { ["authKey"] = B64(authKey) }, ct);

    // MARK: Sign-up codes and devices

    public async Task<SignupCode> CreateSignupCodeAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/signup-codes", new JsonObject(), ct);
        return new SignupCode(S(json!, "id"), S(json!, "code"), L(json!, "expiresAt"));
    }

    public async Task<List<OpenSignupCode>> SignupCodesAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/signup-codes", null, ct);
        return (json?["codes"] as JsonArray ?? json?["signupCodes"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(c => new OpenSignupCode(S(c, "id"), L(c, "createdAt"), L(c, "expiresAt"))).ToList();
    }

    public Task RevokeSignupCodeAsync(string id, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/signup-codes/{Uri.EscapeDataString(id)}", null, ct);

    public async Task<List<SyncDevice>> SessionsAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/sessions", null, ct);
        return (json?["sessions"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(d => new SyncDevice(S(d, "id"), Str(d, "deviceName") ?? "Unnamed device",
                SyncPayload.FromMillis(L(d, "createdAt")), SyncPayload.FromMillis(L(d, "lastUsedAt")),
                d["current"] is JsonValue c && c.TryGetValue<bool>(out var current) && current)).ToList();
    }

    /// <summary>Ends one session; it may be the calling one.</summary>
    public Task RevokeSessionAsync(string id, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/sessions/{Uri.EscapeDataString(id)}", null, ct);

    // MARK: Spaces and groups

    public async Task<List<SpaceInfo>> GetSpacesAsync(CancellationToken ct = default)
    {
        // Contacts are direct spaces, listed only when asked for (older clients would show them as unnamed groups).
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/spaces?include=direct,authenticator", null, ct);
        return (json?["spaces"] as JsonArray ?? []).OfType<JsonObject>().Select(Space).ToList();
    }

    // MARK: Authenticators

    public async Task<SpaceInfo> CreateAuthenticatorAsync(string id, byte[] wrappedKey, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/authenticators", new JsonObject { ["id"] = id, ["wrappedKey"] = B64(wrappedKey) }, ct);
        return Space(json!);
    }

    public Task DeleteAuthenticatorAsync(string id, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/authenticators/{id}", null, ct);

    public async Task<List<OtpShareInfo>> SharesAsync(string id, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/authenticators/{id}/shares", null, ct);
        return (json?["shares"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(s => new OtpShareInfo(S(s, "uid"), Str(s, "name") ?? Str(s, "username") ?? "", L(s, "codesUntil"), L(s, "createdAt"))).ToList();
    }

    /// <summary>Creates the share if needed and replaces its batch.</summary>
    public Task PutShareAsync(string id, string uid, long codesUntil, byte[] sealedCodes, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Put, $"/v1/authenticators/{id}/shares/{Uri.EscapeDataString(uid)}",
            new JsonObject { ["codesUntil"] = codesUntil, ["sealedCodes"] = B64(sealedCodes) }, ct);

    /// <summary>The owner removes someone, or the recipient leaves.</summary>
    public Task DeleteShareAsync(string id, string uid, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/authenticators/{id}/shares/{Uri.EscapeDataString(uid)}", null, ct);

    public Task TransferAuthenticatorAsync(string id, string uid, byte[] wrappedKey, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Post, $"/v1/authenticators/{id}/transfer", new JsonObject { ["uid"] = uid, ["wrappedKey"] = B64(wrappedKey) }, ct);

    /// <summary>Every authenticator shared with the caller, with its sealed batch (null before the first top-up).</summary>
    public async Task<List<SharedCodes>> SharedCodesAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/shared-codes", null, ct);
        return (json?["shared"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(s => new SharedCodes(S(s, "spaceId"), S(s, "ownerUid"), Str(s, "ownerName") ?? "", L(s, "codesUntil"),
                Str(s, "sealedCodes") is { } b64 ? Convert.FromBase64String(b64) : null, L(s, "updatedAt"))).ToList();
    }

    /// <summary>GET /v1/users/id/:uid: only contacts and people in a group with the caller (404 otherwise).</summary>
    public async Task<SyncUser> LookupUserByIdAsync(string uid, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/users/id/{Uri.EscapeDataString(uid)}", null, ct);
        return new SyncUser(S(json!, "uid"), Str(json!, "username"), Str(json!, "name") ?? Str(json!, "username") ?? "", Bytes(json!, "publicKey"));
    }

    public async Task<SpaceInfo> CreateGroupAsync(string id, byte[] encryptedName, byte[] wrappedKey, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/groups",
            new JsonObject { ["id"] = id, ["encryptedName"] = B64(encryptedName), ["wrappedKey"] = B64(wrappedKey) }, ct);
        return Space(json!);
    }

    public Task RenameGroupAsync(string id, byte[] encryptedName, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Patch, $"/v1/groups/{id}", new JsonObject { ["encryptedName"] = B64(encryptedName) }, ct);

    public Task DeleteGroupAsync(string id, CancellationToken ct = default) => SendAsync(HttpMethod.Delete, $"/v1/groups/{id}", null, ct);

    public async Task<List<GroupMember>> MembersAsync(string groupId, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/groups/{groupId}/members", null, ct);
        return (json?["members"] as JsonArray ?? []).OfType<JsonObject>().Select(Member).ToList();
    }

    /// <summary>Owner only: changes a member's Send and/or Secrets (null leaves it). Returns the member as listed.</summary>
    public async Task<GroupMember> SetMemberAccessAsync(string groupId, string uid, bool? canSend, bool? canSeeSecrets, CancellationToken ct = default)
    {
        var body = new JsonObject();
        if (canSend is { } send) body["canSend"] = send;
        if (canSeeSecrets is { } secrets) body["canSeeSecrets"] = secrets;
        var (_, json) = await SendAsync(HttpMethod.Patch, $"/v1/groups/{groupId}/members/{Uri.EscapeDataString(uid)}", body, ct);
        return json is null ? throw new SyncApiException(0, "invalid_response", "Unexpected answer from the sync server.") : Member(json);
    }

    private static GroupMember Member(JsonObject m) =>
        new(S(m, "uid"), Str(m, "name") ?? Str(m, "username") ?? Str(m, "email") ?? "", S(m, "role"), Str(m, "username"),
            Flag(m, "canSend"), Flag(m, "canSeeSecrets"));

    public Task RemoveMemberAsync(string groupId, string uid, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/groups/{groupId}/members/{Uri.EscapeDataString(uid)}", null, ct);

    // MARK: Invites

    public async Task<long> CreateInviteAsync(string groupId, string inviteId, byte[] sealedKey, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, $"/v1/groups/{groupId}/invites",
            new JsonObject { ["inviteId"] = inviteId, ["sealedKey"] = B64(sealedKey) }, ct);
        return L(json!, "expiresAt");
    }

    public async Task<List<PendingInvite>> InvitesAsync(string groupId, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/groups/{groupId}/invites", null, ct);
        return (json?["invites"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(i => new PendingInvite(S(i, "inviteId"), L(i, "createdAt"), L(i, "expiresAt"))).ToList();
    }

    public Task RevokeInviteAsync(string groupId, string inviteId, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/groups/{groupId}/invites/{inviteId}", null, ct);

    /// <summary>Null when the invite is unknown, used or expired.</summary>
    public async Task<InviteInfo?> GetInviteAsync(string inviteId, CancellationToken ct = default)
    {
        var (status, json) = await SendAsync(HttpMethod.Get, $"/v1/invites/{inviteId}", null, ct, allow: [HttpStatusCode.NotFound]);
        if (status == HttpStatusCode.NotFound) return null;
        return new InviteInfo(S(json!, "spaceId"), Bytes(json!, "sealedKey"),
            json!["encryptedName"] is JsonValue ? Bytes(json, "encryptedName") : null, (int)L(json, "memberCount"), L(json, "expiresAt"),
            Str(json, "kind") ?? "group", Str(json, "ownerName"));
    }

    public async Task<SpaceInfo> AcceptInviteAsync(string inviteId, byte[] wrappedKey, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, $"/v1/invites/{inviteId}/accept", new JsonObject { ["wrappedKey"] = B64(wrappedKey) }, ct);
        return Space(json!);
    }

    // MARK: Contacts

    /// <summary>GET /v1/users/:username: 404 not_found for nobody, 400 invalid for your own.</summary>
    public async Task<SyncUser> LookupUserAsync(string username, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/users/{Uri.EscapeDataString(username)}", null, ct);
        return new SyncUser(S(json!, "uid"), Str(json!, "username"), Str(json!, "name") ?? Str(json!, "username") ?? username, Bytes(json!, "publicKey"));
    }

    /// <summary>Creates direct space <paramref name="spaceId"/> with the caller in it and asks <paramref name="username"/> to join.</summary>
    public async Task<ContactRequest> RequestContactAsync(string username, string spaceId, byte[] wrappedKey, byte[] recipientWrappedKey,
                                                          CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/contacts/requests", new JsonObject
        {
            ["username"] = username, ["spaceId"] = spaceId, ["wrappedKey"] = B64(wrappedKey), ["recipientWrappedKey"] = B64(recipientWrappedKey),
        }, ct);
        return ContactRequestFrom(json!);
    }

    public async Task<(List<ContactRequest> Incoming, List<ContactRequest> Outgoing)> ContactRequestsAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/contacts/requests", null, ct);
        List<ContactRequest> List(string key) => [.. (json?[key] as JsonArray ?? []).OfType<JsonObject>().Select(ContactRequestFrom)];
        return (List("incoming"), List("outgoing"));
    }

    /// <summary>The recipient joins: the server adds the key the requester wrapped to them.</summary>
    public async Task<SpaceInfo> AcceptContactAsync(string spaceId, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, $"/v1/contacts/requests/{spaceId}/accept", new JsonObject(), ct);
        return Space(json!);
    }

    /// <summary>Declines an incoming request or cancels an outgoing one.</summary>
    public Task DeleteContactRequestAsync(string spaceId, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/contacts/requests/{spaceId}", null, ct);

    public async Task<long> CreateContactCodeAsync(string spaceId, byte[] wrappedKey, string inviteId, byte[] sealedKey, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Post, "/v1/contacts/invites", new JsonObject
        {
            ["spaceId"] = spaceId, ["wrappedKey"] = B64(wrappedKey), ["inviteId"] = inviteId, ["sealedKey"] = B64(sealedKey),
        }, ct);
        return L(json!, "expiresAt");
    }

    public async Task<List<ContactCode>> ContactCodesAsync(CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, "/v1/contacts/invites", null, ct);
        return (json?["invites"] as JsonArray ?? []).OfType<JsonObject>()
            .Select(i => new ContactCode(S(i, "spaceId"), S(i, "inviteId"), L(i, "createdAt"), L(i, "expiresAt"))).ToList();
    }

    public Task RevokeContactCodeAsync(string inviteId, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/contacts/invites/{inviteId}", null, ct);

    /// <summary>Ends a contact for both people: the space, its items and blobs are deleted.</summary>
    public Task RemoveContactAsync(string spaceId, CancellationToken ct = default) =>
        SendAsync(HttpMethod.Delete, $"/v1/contacts/{spaceId}", null, ct);

    private static ContactRequest ContactRequestFrom(JsonObject j) =>
        new(S(j, "spaceId"), S(j, "uid"), Str(j, "username"), Str(j, "name") ?? Str(j, "username") ?? "", L(j, "createdAt"));

    // MARK: Items

    /// <param name="fullResync">Walking the space from 0 after a reset: the server then doesn't ask for another reset
    /// when the walk passes the purge horizon.</param>
    public async Task<ChangesPage> ChangesAsync(string spaceId, long since, int limit = 500, CancellationToken ct = default, bool fullResync = false)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/spaces/{spaceId}/changes?since={since}&limit={limit}{(fullResync ? "&full=1" : "")}", null, ct);
        return new ChangesPage(
            (json?["items"] as JsonArray ?? []).OfType<JsonObject>().Select(Item).ToList(),
            L(json!, "nextSince"),
            json?["hasMore"]?.GetValue<bool>() ?? false,
            json?["resetRequired"]?.GetValue<bool>() ?? false);
    }

    public async Task<WriteOutcome> PutItemAsync(string spaceId, string itemId, string category, long sortAt, long updatedAt,
                                                 byte[] ciphertext, IReadOnlyList<string> blobIds, CancellationToken ct = default)
    {
        var body = new JsonObject
        {
            ["category"] = category,
            ["sortAt"] = sortAt,
            ["updatedAt"] = updatedAt,
            ["ciphertext"] = B64(ciphertext),
            ["blobIds"] = new JsonArray([.. blobIds.Select(b => (JsonNode?)b)]),
        };
        var (status, json) = await SendAsync(HttpMethod.Put, $"/v1/spaces/{spaceId}/items/{itemId}", body, ct, allow: [HttpStatusCode.Conflict]);
        if (status == HttpStatusCode.Conflict) return new WriteOutcome.Conflict(Item(json!["current"]!.AsObject()));
        return new WriteOutcome.Saved(L(json!, "seq"),
            (json?["trimmed"] as JsonArray ?? []).Select(t => t?.GetValue<string>()).OfType<string>().ToList());
    }

    public async Task<WriteOutcome> DeleteItemAsync(string spaceId, string itemId, long updatedAt, CancellationToken ct = default)
    {
        var (status, json) = await SendAsync(HttpMethod.Delete, $"/v1/spaces/{spaceId}/items/{itemId}?updatedAt={updatedAt}", null, ct,
            allow: [HttpStatusCode.Conflict]);
        if (status == HttpStatusCode.Conflict) return new WriteOutcome.Conflict(Item(json!["current"]!.AsObject()));
        return new WriteOutcome.Saved(L(json!, "seq"), []);
    }

    // MARK: Blobs

    public async Task<BlobUpload> RegisterBlobAsync(string spaceId, string blobId, long size, CancellationToken ct = default)
    {
        // ifGenerationMatch: the signed PUT may only create the object, never overwrite one.
        var (_, json) = await SendAsync(HttpMethod.Post, $"/v1/spaces/{spaceId}/blobs",
            new JsonObject { ["id"] = blobId, ["size"] = size, ["ifGenerationMatch"] = true }, ct);
        var headers = (json?["headers"] as JsonObject ?? []).ToDictionary(p => p.Key, p => p.Value?.ToString() ?? "", StringComparer.OrdinalIgnoreCase);
        headers.TryAdd(GenerationMatchHeader, "0");   // the server signs it whether or not it lists it
        return new BlobUpload(S(json!, "url"), json?["method"]?.GetValue<string>() ?? "PUT", headers);
    }

    public const string GenerationMatchHeader = "x-goog-if-generation-match";

    /// <summary>Registers and uploads a blob. A blob id the server already has content for (409 on register, 412 on
    /// the create-only PUT) counts as uploaded.</summary>
    public async Task RegisterAndUploadBlobAsync(string spaceId, string blobId, byte[] ciphertext, CancellationToken ct = default)
    {
        BlobUpload upload;
        try { upload = await RegisterBlobAsync(spaceId, blobId, ciphertext.Length, ct); }
        catch (SyncApiException ex) when (ex.Code == "conflict") { return; }
        try { await UploadBlobAsync(upload, ciphertext, ct); }
        catch (SyncApiException ex) when (ex.Status == HttpStatusCode.PreconditionFailed) { }
    }

    public async Task<string> BlobUrlAsync(string spaceId, string blobId, CancellationToken ct = default)
    {
        var (_, json) = await SendAsync(HttpMethod.Get, $"/v1/spaces/{spaceId}/blobs/{blobId}", null, ct);
        return S(json!, "url");
    }

    /// <summary>Uploads ciphertext to the signed URL with exactly the headers the server asked for (no bearer token).</summary>
    public async Task UploadBlobAsync(BlobUpload upload, byte[] ciphertext, CancellationToken ct = default)
    {
        using var request = new HttpRequestMessage(new HttpMethod(upload.Method), upload.Url) { Content = new ByteArrayContent(ciphertext) };
        foreach (var (name, value) in upload.Headers)
        {
            if (name.Equals("content-length", StringComparison.OrdinalIgnoreCase)) continue;   // set from the body
            if (!request.Headers.TryAddWithoutValidation(name, value)) request.Content.Headers.TryAddWithoutValidation(name, value);
        }
        using var response = await Send(request, ct);
        if (!response.IsSuccessStatusCode)
            throw new SyncApiException(response.StatusCode, "upload_failed", $"Uploading an image failed ({(int)response.StatusCode}).");
    }

    /// <summary>Downloads from a signed URL, streaming. <paramref name="progress"/> gets the bytes received so far and
    /// the Content-Length (null when the server sends none) as they arrive.</summary>
    public async Task<byte[]> DownloadAsync(string url, CancellationToken ct = default, Action<long, long?>? progress = null)
    {
        using var request = new HttpRequestMessage(HttpMethod.Get, url);
        using var response = await Send(request, ct, HttpCompletionOption.ResponseHeadersRead);
        if (!response.IsSuccessStatusCode)
            throw new SyncApiException(response.StatusCode, "download_failed", $"Downloading an image failed ({(int)response.StatusCode}).");
        var length = response.Content.Headers.ContentLength;
        // The client's timeout ends with the headers: a body that stalls as long fails like an unanswered request.
        using var stall = CancellationTokenSource.CreateLinkedTokenSource(ct);
        try
        {
            await using var stream = await response.Content.ReadAsStreamAsync(stall.Token);
            var body = new MemoryStream(length is > 0 and <= SyncEngine.MaxBlobBytes ? (int)length : 0);
            var buffer = new byte[81920];
            progress?.Invoke(0, length);
            while (true)
            {
                stall.CancelAfter(_http.Timeout);
                var read = await stream.ReadAsync(buffer, stall.Token);
                if (read == 0) break;
                body.Write(buffer, 0, read);
                progress?.Invoke(body.Length, length);
            }
            return body.Length == body.Capacity ? body.GetBuffer() : body.ToArray();
        }
        catch (Exception ex) when (ex is HttpRequestException or IOException) { throw Unreachable(ex); }
        catch (OperationCanceledException) when (!ct.IsCancellationRequested) { throw Unanswered(); }
    }

    // MARK: Share links

    public async Task<CreatedShare> CreateShareAsync(ShareKind kind, byte[] sealedValue, long expiresIn, bool oneTime, CancellationToken ct = default)
    {
        if (kind == ShareKind.Text)
        {
            var (_, json) = await SendAsync(HttpMethod.Post, "/v1/shares",
                new JsonObject { ["kind"] = "text", ["ciphertext"] = B64(sealedValue), ["expiresIn"] = expiresIn, ["oneTime"] = oneTime }, ct);
            return Share(json!);
        }
        // The bytes as they are: base64 in JSON would add a third to an upload of up to 10 MB.
        using var request = MakeRequest(HttpMethod.Post, $"/v1/shares/file?expiresIn={expiresIn}&oneTime={(oneTime ? 1 : 0)}", null, Bearer());
        request.Content = new ByteArrayContent(sealedValue);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/octet-stream");
        var (_, file) = await SendRequestAsync(request, ct);
        return Share(file!);
    }

    private static CreatedShare Share(JsonObject json) => new(S(json, "id"), L(json, "expiresAt"));

    // MARK: Plumbing

    private async Task<HttpResponseMessage> Send(HttpRequestMessage request, CancellationToken ct,
                                                 HttpCompletionOption completion = HttpCompletionOption.ResponseContentRead)
    {
        try { return await _http.SendAsync(request, completion, ct); }
        catch (HttpRequestException ex) { throw Unreachable(ex); }
        catch (TaskCanceledException) when (!ct.IsCancellationRequested) { throw Unanswered(); }
    }

    private static SyncApiException Unreachable(Exception ex) => new(0, "network", "Couldn't reach the sync server. (" + ex.Message + ")");
    private static SyncApiException Unanswered() => new(0, "network", "The sync server didn't answer in time.");

    private string Bearer() => token() ?? throw new SyncApiException(HttpStatusCode.Unauthorized, "unauthenticated", "Sign in to sync first.");

    private async Task<(HttpStatusCode Status, JsonObject? Json)> SendAsync(HttpMethod method, string path, JsonNode? body,
                                                                         CancellationToken ct, HttpStatusCode[]? allow = null, bool anonymous = false)
    {
        using var request = MakeRequest(method, path, body, anonymous ? null : Bearer());
        return await SendRequestAsync(request, ct, allow);
    }

    /// <summary>Sends a request and reads its JSON answer, or throws the server's error.</summary>
    private async Task<(HttpStatusCode Status, JsonObject? Json)> SendRequestAsync(HttpRequestMessage request, CancellationToken ct,
                                                                                HttpStatusCode[]? allow = null)
    {
        using var response = await Send(request, ct);
        var text = await response.Content.ReadAsStringAsync(ct);
        JsonObject? json = null;
        try { json = text.Length == 0 ? null : JsonNode.Parse(text) as JsonObject; } catch { }
        if (response.IsSuccessStatusCode || (allow?.Contains(response.StatusCode) ?? false)) return (response.StatusCode, json);
        var code = json?["error"] is JsonValue c ? c.GetValue<string>() : $"http_{(int)response.StatusCode}";
        var message = json?["message"]?.GetValue<string>() ?? $"The sync server answered {(int)response.StatusCode}.";
        TimeSpan? retry = response.Headers.RetryAfter?.Delta
            ?? (json?["retryAfter"] is JsonValue r && r.TryGetValue<double>(out var seconds) ? TimeSpan.FromSeconds(seconds) : null);
        throw new SyncApiException(response.StatusCode, code, message, retry);
    }

    private static string B64(byte[] bytes) => Convert.ToBase64String(bytes);
    private static string S(JsonObject json, string key) => json[key]?.GetValue<string>() ?? "";
    private static string? Str(JsonObject json, string key) => json[key] is JsonValue v && v.TryGetValue<string>(out var s) && s.Length > 0 ? s : null;
    private static long L(JsonObject json, string key) => json[key] is JsonValue v && v.TryGetValue<double>(out var d) ? (long)d : 0;
    private static byte[] Bytes(JsonObject json, string key) => json[key] is JsonValue v && v.GetValue<string>() is { } s ? Convert.FromBase64String(s) : [];

    private static Kdf KdfFrom(JsonObject? kdf) =>
        kdf is null ? throw new SyncApiException(0, "invalid_response", "Unexpected answer from the sync server.")
                    : new Kdf(Bytes(kdf, "salt"), (int)L(kdf, "iterations"));

    private static AccountInfo Account(JsonObject j)
    {
        var kdf = KdfFrom(j["kdf"] as JsonObject);
        return new(S(j, "uid"), S(j, "email"), kdf.Salt, kdf.Iterations,
            Bytes(j, "wrappedAccountKey"), Bytes(j, "publicKey"), Bytes(j, "wrappedPrivateKey"), S(j, "personalSpaceId"),
            j["username"] is JsonValue u && u.GetValue<string>() is { Length: > 0 } name ? name : null);
    }

    private static SessionInfo Session(JsonObject j) =>
        new(S(j, "token"), L(j, "expiresAt"), Account(j["account"] as JsonObject ?? throw new SyncApiException(0, "invalid_response", "Unexpected answer from the sync server.")));

    private static SpaceInfo Space(JsonObject j) => new(
        S(j, "id"), S(j, "kind"), S(j, "role"), S(j, "ownerUid"), Bytes(j, "wrappedKey"),
        j["encryptedName"] is JsonValue ? Bytes(j, "encryptedName") : null,
        (int)L(j, "memberCount"), L(j, "createdAt"), Members(j["members"] as JsonArray), Flag(j, "canSend"), Flag(j, "canSeeSecrets"));

    /// <summary>A permission flag: true unless the server says false (older servers don't send it).</summary>
    private static bool Flag(JsonObject json, string key) => json[key] is not JsonValue v || !v.TryGetValue<bool>(out var b) || b;

    private static Dictionary<string, string>? Members(JsonArray? members)
    {
        if (members is null) return null;
        var map = new Dictionary<string, string>();
        foreach (var m in members.OfType<JsonObject>())
            if (m["uid"] is JsonValue uid && m["name"] is JsonValue name) map[uid.GetValue<string>()] = name.GetValue<string>();
        return map;
    }

    private static RemoteItem Item(JsonObject j) => new(
        S(j, "id"), S(j, "category"), L(j, "seq"), L(j, "sortAt"), L(j, "updatedAt"),
        j["deleted"] is JsonValue d ? d.GetValue<string>() : null,
        j["ciphertext"] is JsonValue ? Bytes(j, "ciphertext") : null,
        (j["blobIds"] as JsonArray ?? []).Select(b => b?.GetValue<string>()).OfType<string>().ToList(),
        j["authorUid"] is JsonValue a ? a.GetValue<string>() : null);
}
