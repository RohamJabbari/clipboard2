using Clipboard2.Core.Sharing;

namespace Clipboard2.Core;

/// <summary>New Wi-Fi Network… in Saved, or Edit Network… on one: name, network name, security, hidden and password.</summary>
public sealed class WiFiForm
{
    public SecretRef? Existing { get; init; }
    public string Name { get; set; } = "";
    public string Ssid { get; set; } = "";
    public string Password { get; set; } = "";
    public WiFiSecurity Security { get; set; } = WiFiSecurity.WPA2;
    public bool Hidden { get; set; }
    public string? Error { get; set; }
    public bool IsEdit => Existing is not null;
}

/// <summary>A network shown with its join QR code, after Windows Hello.</summary>
public sealed record RevealedWiFi(SecretRef Secret, WiFiInfo Network, string Password)
{
    public string JoinString => Network.JoinString(Password);
}

/// <summary>Wi-Fi networks (secrets with a <c>wifi</c> field), Share Link on secrets and Share as QR on copies
/// (docs/features/sharing.md).</summary>
public sealed partial class PanelModel
{
    /// <summary>Seals, uploads and links an item (the app's <see cref="ShareLinkMaker"/>); null hides sharing.</summary>
    public Func<ShareItem, ShareExpiry, bool, Task<MadeShare>>? MakeShareLink { get; set; }
    public ShareLinkDraft? ShareDraft { get; private set; }
    public WiFiForm? WiFiForm { get; private set; }
    public RevealedWiFi? RevealedWiFi { get; private set; }

    /// <summary>Share links need the sync server, so only signed in.</summary>
    public bool CanMakeShareLinks => MakeShareLink is not null && IsSyncSignedIn;

    /// <summary>Each secret's network, read from Credential Manager once per refresh.</summary>
    private readonly Dictionary<string, WiFiInfo?> _networks = [];

    private void ResetSharingMode()
    {
        ShareDraft = null;
        WiFiForm = null;
        RevealedWiFi = null;
    }

    /// <summary>The network a secret stands for, or null for any other secret.</summary>
    public WiFiInfo? NetworkOf(SecretRef secret)
    {
        if (!_networks.TryGetValue(secret.Id, out var network))
            _networks[secret.Id] = network = WiFiInfo.FromExtras(secrets.ReadExtras(secret));
        return network;
    }

    private List<PanelAction> SharingActions(PanelEntry entry)
    {
        List<PanelAction> list = [];
        switch (entry)
        {
            case PanelEntry.SecretEntry k:
                if (NetworkOf(k.Secret) is not null) list.AddRange([new PanelAction.ShowWiFiQr(), new PanelAction.EditWiFi()]);
                if (CanMakeShareLinks) list.Add(new PanelAction.ShareLink());
                break;
            case PanelEntry.Clip { Item: var item } when CanMakeShareLinks && (item.Kind.IsTextual() || item.Kind == ClipKind.Image && item.ImageFile is not null):
                list.Add(new PanelAction.ShareAsQr());
                break;
        }
        return list;
    }

    /// <summary>The sharing actions; false for any other.</summary>
    private bool PerformSharingAction(PanelAction action, PanelEntry entry)
    {
        switch (action, entry)
        {
            case (PanelAction.ShareLink, PanelEntry.SecretEntry k): _ = BeginShareSecretAsync(k.Secret); return true;
            case (PanelAction.ShareAsQr, PanelEntry.Clip c): BeginShareClip(c.Item); return true;
            case (PanelAction.ShowWiFiQr, PanelEntry.SecretEntry k): _ = ShowWiFiQrAsync(k.Secret); return true;
            case (PanelAction.EditWiFi, PanelEntry.SecretEntry k): _ = BeginEditWiFiAsync(k.Secret); return true;
            default: return false;
        }
    }

    // MARK: Share links

    /// <summary>Share Link… on a secret: Windows Hello every time, even while secrets are unlocked, since the link hands
    /// the value to someone else. Cancelling leaves the panel as it was.</summary>
    public async Task BeginShareSecretAsync(SecretRef secret)
    {
        if (!await Host.VerifyUserAsync($"make a share link of “{secret.Name}”")) return;
        if (secrets.ReadValue(secret) is not { } value)
        {
            ShowNotice("Couldn't read it from Credential Manager");
            return;
        }
        BeginShare(ShareItem.ForSecret(secret.Name, value, secrets.ReadExtras(secret)), secret.Name);
    }

    /// <summary>Share as QR… on copied text or an image.</summary>
    public void BeginShareClip(ClipItem item)
    {
        if (item.Kind.IsTextual())
        {
            BeginShare(new ShareItem.Text(item.Text), item.Label ?? "Text");
            return;
        }
        var path = item.ImageFile is { } file ? store.Blobs.PathFor(file) : null;
        if (path is null || !File.Exists(path))
        {
            ShowNotice("Couldn't read this image");
            return;
        }
        var data = File.ReadAllBytes(path);
        // The header and the AEAD envelope share the server's limit with the picture.
        if (data.Length > ShareCrypto.MaxFileBytes - 4096)
        {
            ShowNotice("Images up to 10 MB can be shared");
            return;
        }
        var extension = Path.GetExtension(path);
        var mime = extension.Equals(".jpg", StringComparison.OrdinalIgnoreCase) || extension.Equals(".jpeg", StringComparison.OrdinalIgnoreCase)
            ? "image/jpeg" : "image/png";
        BeginShare(new ShareItem.Image((item.Label ?? "Image") + extension, mime, data), item.Label ?? "Image");
    }

    private void BeginShare(ShareItem item, string title)
    {
        ResetMode();
        ShareDraft = new ShareLinkDraft(item, title);
        Mode = PanelMode.ShareLink;
        Notify();
    }

    /// <summary>Enter in the share pane: seals and uploads; the pane then shows the link and its QR code.</summary>
    public async Task CreateShareLinkAsync()
    {
        if (ShareDraft is not { } draft || MakeShareLink is not { } make) return;
        var creating = draft.CreateAsync(make);
        Notify();   // "Making the link…"
        await creating;
        if (ShareDraft == draft) Notify();
    }

    public void ToggleShareOneTime()
    {
        if (ShareDraft is not { Made: null } draft) return;
        draft.OneTime = !draft.OneTime;
        Notify();
    }

    public void StepShareExpiry(int delta)
    {
        if (ShareDraft is not { } draft) return;
        draft.StepExpiry(delta);
        Notify();
    }

    public void SetShareExpiry(ShareExpiry expiry)
    {
        if (ShareDraft is not { Made: null } draft) return;
        draft.Expiry = expiry;
        Notify();
    }

    /// <summary>A secret's link is kept out of clipboard history and cleared after 30 s, like the secret itself.</summary>
    public void CopyShareLink()
    {
        if (ShareDraft is not { Made: { } made } draft) return;
        if (draft.Item.IsSecret)
        {
            Host.CopyTransient(made.Url);
            ShowNotice("Link copied · cleared in 30 seconds");
        }
        else
        {
            Host.CopyText(made.Url);
            ShowNotice("Link copied");
        }
    }

    private bool HandleShareKey(KeyInput key)
    {
        if (ShareDraft is not { } draft) return false;
        switch (key.Key)
        {
            case PanelKey.Escape: ResetMode(); return true;
            case PanelKey.Enter when draft.Made is not null: CopyShareLink(); return true;
            case PanelKey.Enter: _ = CreateShareLinkAsync(); return true;
            case PanelKey.Letter when key.Ctrl && char.ToLowerInvariant(key.Letter) == 'c': CopyShareLink(); return true;
            case PanelKey.Space: ToggleShareOneTime(); return true;
            case PanelKey.Left or PanelKey.Right: StepShareExpiry(key.Key == PanelKey.Right ? 1 : -1); return true;
            default: return false;
        }
    }

    // MARK: Wi-Fi networks

    /// <summary>New Wi-Fi Network… in the personal Saved: it goes into the folder that's open.</summary>
    public bool CanAddWiFi => IsSavedView && SavedSpace is null && SelectionItem is null;

    public void BeginNewWiFi()
    {
        if (!CanAddWiFi) return;
        ResetMode();
        WiFiForm = new WiFiForm();
        Mode = PanelMode.WiFiForm;
        Notify();
    }

    /// <summary>Edit Network…: the password is shown in the form, so it asks like Show.</summary>
    public async Task BeginEditWiFiAsync(SecretRef secret)
    {
        if (NetworkOf(secret) is not { } network || !await Host.UnlockSecretsAsync($"edit “{secret.Name}”")) return;
        ResetMode();
        Select(new PanelEntry.SecretEntry(secret).Id);
        WiFiForm = new WiFiForm
        {
            Existing = secret, Name = secret.Name, Ssid = network.Ssid, Password = secrets.ReadValue(secret) ?? "",
            Security = network.Security, Hidden = network.Hidden,
        };
        Mode = PanelMode.WiFiForm;
        Notify();
    }

    public void SubmitWiFiForm()
    {
        if (WiFiForm is not { } form) return;
        var ssid = form.Ssid.Trim();
        form.Error = ssid.Length == 0 ? "Enter the network name."
            : form.Security.NeedsPassword() && form.Password.Length == 0 ? "Enter the password, or choose None for an open network."
            : null;
        if (form.Error is not null)
        {
            Notify();
            return;
        }
        var name = form.Name.Trim() is { Length: > 0 } label ? label : ssid;
        var network = new WiFiInfo(ssid, form.Security, form.Hidden);
        var id = form.Existing is { } existing && Guid.TryParse(existing.Id, out var known) ? known : Guid.NewGuid();
        // Edits keep every other field another device synced; with security None the value is empty.
        secrets.Put(id, name, form.Security.NeedsPassword() ? form.Password : "", form.Existing?.SpaceId,
            WiFiInfo.WithExtras(form.Existing is { } old ? secrets.ReadExtras(old) : null, network));
        if (secrets.Secrets.FirstOrDefault(s => Guid.TryParse(s.Id, out var g) && g == id) is not { } saved)
        {
            form.Error = "Couldn't save it to Credential Manager.";
            Notify();
            return;
        }
        if (form.Existing is null && OpenFolder is { SpaceId: null } folder) store.SetSecretFolder(saved.Id, folder.Id);
        ResetMode();
        Refresh();
        Select(new PanelEntry.SecretEntry(saved).Id);
        ShowNotice(form.IsEdit ? $"Saved “{name}”" : $"Added “{name}”");
    }

    /// <summary>Show QR Code: the network's join code (a phone camera joins with it) and its password.</summary>
    public async Task ShowWiFiQrAsync(SecretRef secret)
    {
        if (NetworkOf(secret) is not { } network || !await Host.UnlockSecretsAsync($"show “{secret.Name}”")) return;
        ResetMode();
        Select(new PanelEntry.SecretEntry(secret).Id);
        RevealedWiFi = new RevealedWiFi(secret, network, secrets.ReadValue(secret) ?? "");
        Mode = PanelMode.WiFiQr;
        Notify();
    }
}
