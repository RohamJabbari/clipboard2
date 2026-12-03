namespace Clipboard2.Core;

/// <summary>This PC, as copies name it (docs/sync/PROTOCOL.md → Copied on): a random id made once and kept in the
/// settings, and the name it signs in to sync with.</summary>
public sealed record DeviceIdentity(string Id, string Name)
{
    /// <summary>This PC: its stored id (made and saved the first time) and <paramref name="name"/>.</summary>
    public static DeviceIdentity For(Settings settings, string name)
    {
        var id = settings.DeviceIdentityId;
        if (string.IsNullOrEmpty(id))
        {
            settings.DeviceIdentityId = id = Guid.NewGuid().ToString("D");
            settings.Save();
        }
        return new DeviceIdentity(id, name);
    }
}
