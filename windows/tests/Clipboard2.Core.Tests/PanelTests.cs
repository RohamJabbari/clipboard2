using Clipboard2.Core;
using Clipboard2.Core.AI;

namespace Clipboard2.Core.Tests;

internal sealed class FakeVault : ISecretVault
{
    private readonly List<SecretRef> _secrets = [];
    private readonly Dictionary<string, string> _values = [];
    private readonly Dictionary<string, string> _extras = [];
    public IReadOnlyList<SecretRef> Secrets => _secrets;
    public IReadOnlySet<string> ValueHashes => _values.Values.Select(ContentHasher.HashText).ToHashSet();
    public event Action? Changed;
    public SecretRef? Add(string name, string value, string? spaceId = null)
    {
        var s = new SecretRef(Guid.NewGuid().ToString(), name, DateTime.UtcNow, spaceId);
        _secrets.Add(s);
        _values[s.Id] = value;
        Changed?.Invoke();
        return s;
    }
    public void Rename(SecretRef secret, string name) { _secrets[_secrets.FindIndex(s => s.Id == secret.Id)] = secret with { Name = name }; }
    public void SetValue(SecretRef secret, string value) => _values[secret.Id] = value;
    public void Delete(SecretRef secret) { _secrets.RemoveAll(s => s.Id == secret.Id); _values.Remove(secret.Id); _extras.Remove(secret.Id); }
    public string? Value(string id) => _values.GetValueOrDefault(id);
    public string? ReadValue(SecretRef secret) => _values.GetValueOrDefault(secret.Id);
    public string? ReadExtras(SecretRef secret) => _extras.GetValueOrDefault(secret.Id);
    public void Put(Guid id, string name, string value, string? spaceId, string? extras)
    {
        var key = id.ToString();
        _secrets.RemoveAll(s => s.Id == key);
        _secrets.Add(new SecretRef(key, name, DateTime.UtcNow, spaceId));
        _values[key] = value;
        if (extras is null) _extras.Remove(key); else _extras[key] = extras;
        Changed?.Invoke();
    }
}

internal sealed class FakeHost : IPanelHost
{
    public List<string> Log { get; } = [];
    public bool AIReady { get; set; }
    public void ClosePanel() => Log.Add("close");
    public void Paste(ClipItem item, Transform? transform) => Log.Add($"paste:{item.Text}:{transform}");
    public void Paste(IReadOnlyList<ClipItem> items, Transform? transform) => Log.Add($"paste-many:{items.Count}");
    public void PasteText(string text, int cursorOffsetFromEnd = 0) => Log.Add($"paste-text:{text}:{cursorOffsetFromEnd}");
    public void Copy(ClipItem item) => Log.Add($"copy:{item.Text}");
    public void Copy(IReadOnlyList<ClipItem> items) => Log.Add($"copy-many:{items.Count}");
    public void CopyText(string text) => Log.Add($"copy-text:{text}");
    public void PasteSecret(SecretRef secret) => Log.Add($"paste-secret:{secret.Name}");
    public void CopySecret(SecretRef secret) => Log.Add($"copy-secret:{secret.Name}");
    public void CopySecrets(IReadOnlyList<SecretRef> secrets, string? spaceId, Guid? folderId, string reason, string notice) =>
        Log.Add($"copy-secrets:{string.Join(",", secrets.Select(s => s.Name))}:{spaceId ?? "personal"}:{folderId?.ToString() ?? "root"}");
    public string? CurrentClipboardText() => "CLIP";
    public void OpenSettings() => Log.Add("settings");
    public string SaveFolder { get; set; } = Path.Combine(Path.GetTempPath(), "c2save-" + Guid.NewGuid(), "Downloads");
    public string? ChosenFolder { get; set; }
    public string? ChooseSaveFolder() { Log.Add("choose-folder"); return ChosenFolder; }
    public IAIStreamingClient MakeAIClient() => throw new AIException(AIErrorKind.NotSignedIn, "not signed in");
    public string AIProviderTitle => "Test";
    public bool IsAIReady => AIReady;
    public string AIShortName => "Claude";
    /// <summary>Windows Hello's answer, and every reason it was asked for (fresh asks, then unlocks).</summary>
    public bool Verifies { get; set; } = true;
    public List<string> Verified { get; } = [];
    public Task<bool> VerifyUserAsync(string reason) { Verified.Add("verify:" + reason); return Task.FromResult(Verifies); }
    public Task<bool> UnlockSecretsAsync(string reason) { Verified.Add("unlock:" + reason); return Task.FromResult(Verifies); }
}

public sealed class PanelTests : IDisposable
{
    private readonly ClipStore _store = new(":memory:", new BlobStore(Path.Combine(Path.GetTempPath(), "c2panel-" + Guid.NewGuid())));
    private readonly Settings _settings = new();
    private readonly FakeVault _vault = new();
    private readonly FakeHost _host = new();
    private readonly PanelModel _model;

    public PanelTests()
    {
        _model = new PanelModel(_store, _settings, new QuickSlots(_settings), _vault, _host);
    }

    public void Dispose() => _store.Dispose();

    private ClipItem Add(string text, int ageSeconds = 0) =>
        _store.Ingest(ProcessedCapture.ForText(text), DateTime.UtcNow.AddSeconds(-ageSeconds));

    private static KeyInput K(PanelKey key, KeyMods mods = KeyMods.None, int digit = 0, char letter = '\0') => new(key, mods, digit, letter);

    [Fact]
    public void OpeningSelectsNewestEvenAfterMovingAndLateCopies()
    {
        Add("older", 10);
        Add("newer");
        _model.PrepareForOpen(null);
        _model.MoveSelection(1);
        _model.PrepareForOpen(null);
        Assert.Equal(_model.Entries[0].Id, _model.SelectedId);
        var late = Add("late");
        _model.Refresh();
        Assert.Equal(new PanelEntry.Clip(late).Id, _model.SelectedId);
    }

    [Fact]
    public void EnterPastesShiftEnterPastesPlain()
    {
        Add("hello");
        _model.PrepareForOpen(null);
        _model.HandleKey(K(PanelKey.Enter));
        _model.HandleKey(K(PanelKey.Enter, KeyMods.Shift));
        Assert.Contains("paste:hello:", _host.Log);
        Assert.Contains("paste:hello:PlainText", _host.Log);
    }

    [Fact]
    public void TabCyclesFilters()
    {
        _model.PrepareForOpen(null);
        _model.HandleKey(K(PanelKey.Tab));
        Assert.Equal(PanelFilter.Labelled, _model.Filter);
        _model.HandleKey(K(PanelKey.Tab, KeyMods.Shift));
        _model.HandleKey(K(PanelKey.Tab, KeyMods.Shift));
        Assert.Equal(PanelFilter.ThisApp, _model.Filter);
    }

    [Fact]
    public void RemovedFiltersFallBackToAll()
    {
        Assert.Equal([PanelFilter.All, PanelFilter.Labelled, PanelFilter.ThisApp], PanelFilters.Chips);
        Add("some text");
        _model.PrepareForOpen(null);
        foreach (var removed in new[] { PanelFilter.Text, PanelFilter.Images, PanelFilter.Files, PanelFilter.Snippets, PanelFilter.Secrets })
        {
            Assert.True(removed.IsRemoved());
            Assert.Equal(PanelFilter.All, removed.Normalized());
            _model.SetFilter(PanelFilter.Labelled);
            _model.SetFilter(removed);                     // e.g. a value stored by an older version
            Assert.Equal(PanelFilter.All, _model.Filter);
            Assert.Equal("some text", Assert.Single(_model.Entries).ClipItem!.Text);
        }
        Assert.Equal(PanelFilter.Inbox, PanelFilter.Inbox.Normalized());
        _model.HandleKey(K(PanelKey.Tab));
        Assert.Equal(PanelFilter.Labelled, _model.Filter);
    }

    [Fact]
    public void DeleteEditsTextWhileSearching()
    {
        Add("keep me");
        _model.PrepareForOpen(null);
        _model.SetQuery("keep");
        Assert.False(_model.HandleKey(K(PanelKey.Delete, KeyMods.Ctrl)));
        Assert.Equal(1, _store.Count());
        _model.SetQuery("");
        Assert.True(_model.HandleKey(K(PanelKey.Delete)));
        Assert.Equal(0, _store.Count());
    }

    [Fact]
    public void MultiSelectWithShiftArrowsAndCtrlClick()
    {
        Add("a", 3); Add("b", 2); Add("c", 1); Add("d");
        _model.PrepareForOpen(null);
        _model.HandleKey(K(PanelKey.Down, KeyMods.Shift));
        _model.HandleKey(K(PanelKey.Down, KeyMods.Shift));
        Assert.Equal(3, _model.SelectedIds.Count);
        _model.HandleKey(K(PanelKey.Up));
        Assert.Single(_model.SelectedIds);
        _model.Click(_model.Entries[0], ctrl: false, shift: false);
        _model.Click(_model.Entries[2], ctrl: true, shift: false);
        Assert.Equal(2, _model.SelectedClips.Count);
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Contains("paste-many:2", _host.Log);
    }

    [Fact]
    public void QuickSlotsBindAndPinAndFallBackToRows()
    {
        Add("first", 1);
        Add("second");
        _model.PrepareForOpen(null);
        _model.MoveSelection(1);                                   // "first"
        _model.HandleKey(K(PanelKey.Digit, KeyMods.Ctrl | KeyMods.Shift, digit: 3));
        Assert.True(_store.AllItems().Single(i => i.Text == "first").IsPinned);
        _model.HandleKey(K(PanelKey.Digit, KeyMods.Ctrl, digit: 3));
        Assert.Contains("paste:first:", _host.Log);
        _host.Log.Clear();
        _model.HandleKey(K(PanelKey.Digit, KeyMods.Ctrl, digit: 1));   // empty slot → row 1
        Assert.Single(_host.Log, l => l.StartsWith("paste:"));
    }

    [Fact]
    public void PinActionsAreGoneLabelsKeepItems()
    {
        var plain = Add("plain", 2);
        var legacy = Add("pinned long ago", 1);
        _store.TogglePin(legacy);
        Add("labelled");
        _store.SetLabel("Kept", _store.AllItems().Single(i => i.Text == "labelled"));
        _model.PrepareForOpen(null);

        foreach (var entry in _model.Entries)
        {
            _model.Select(entry.Id);
            Assert.DoesNotContain(_model.AvailableActions, a => a.Title is "Pin" or "Unpin");
        }
        _model.Select(new PanelEntry.Clip(plain).Id);
        Assert.DoesNotContain(new PanelAction.RemoveFromSaved(), _model.AvailableActions);
        _model.SelectAll();
        Assert.DoesNotContain(_model.AvailableActions, a => a.Title is "Pin" or "Unpin");
        Assert.Contains(new PanelAction.RemoveFromSaved(), _model.AvailableActions);

        // Ctrl+P no longer pins.
        _model.Select(new PanelEntry.Clip(plain).Id);
        Assert.False(_model.HandleKey(K(PanelKey.Letter, KeyMods.Ctrl, letter: 'p')));
        Assert.False(plain.IsPinned);

        _model.SetFilter(PanelFilter.Labelled);
        Assert.Equal(["Kept", "pinned long ago"], _model.Entries.Select(e => e.ClipItem!.DisplayTitle));
        Assert.Equal("Saved", PanelFilter.Labelled.Title());

        // Only an item pinned without a label offers "Remove from Saved".
        _model.Select(_model.Entries[0].Id);
        Assert.DoesNotContain(new PanelAction.RemoveFromSaved(), _model.AvailableActions);
        _model.Select(new PanelEntry.Clip(legacy).Id);
        _model.Perform(Assert.Single(_model.AvailableActions.OfType<PanelAction.RemoveFromSaved>()));
        Assert.False(_store.Find(legacy.Id)!.IsPinned);
        Assert.Equal("Removed from Saved", _model.Notice);
        Assert.Equal("Kept", Assert.Single(_model.Entries).ClipItem!.Label);
    }

    [Fact]
    public void RemovingTheLabelInTheFormUnpins()
    {
        var item = Add("value");
        _model.PrepareForOpen(null);
        _model.BeginLabel(_model.Entries[0]);
        _model.LabelForm!.Text = "Name";
        _model.HandleKey(K(PanelKey.Enter));
        Assert.True(_store.Find(item.Id)!.IsPinned);
        Assert.Equal("Labelled", _model.Notice);
        _model.BeginLabel(_model.Entries[0]);
        _model.LabelForm!.Text = "  ";
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Equal((null, false), (_store.Find(item.Id)!.Label, _store.Find(item.Id)!.IsPinned));
        Assert.Equal("Label removed", _model.Notice);
    }

    [Fact]
    public void RemovingTheLabelOfASlottedItemKeepsIt()
    {
        var item = Add("value");
        _model.PrepareForOpen(null);
        _model.BeginLabel(_model.Entries[0]);
        _model.LabelForm!.Text = "Name";
        _model.HandleKey(K(PanelKey.Enter));
        _model.AssignSelection(3);
        _model.BeginLabel(_model.Entries[0]);
        _model.LabelForm!.Text = "";
        _model.HandleKey(K(PanelKey.Enter));
        // The slot still needs it: it stays kept, so it can't expire out of the slot.
        Assert.Equal((null, true), (_store.Find(item.Id)!.Label, _store.Find(item.Id)!.IsPinned));
        Assert.Equal("Label removed", _model.Notice);
        Assert.Equal(3, new QuickSlots(_settings).SlotFor(SlotTarget.ForClip(item.Id)));
    }

    [Fact]
    public void SaveActionsAreNamedAfterTheFolderAndWriteFiles()
    {
        var item = Add("Meeting notes for Monday");
        _model.PrepareForOpen(null);
        Assert.Contains(new PanelAction.SaveToFolder("Downloads"), _model.AvailableActions);
        Assert.Contains(new PanelAction.SaveToChosenFolder(), _model.AvailableActions);
        Assert.Equal("Save to Downloads", new PanelAction.SaveToFolder("Downloads").Title);

        _model.OpenActions();
        _model.Perform(new PanelAction.SaveToFolder("Downloads"));
        Assert.Equal(PanelMode.Browse, _model.Mode);
        Assert.Equal("Saved to Downloads", _model.Notice);
        Assert.Equal("Meeting notes for Monday", File.ReadAllText(Path.Combine(_host.SaveFolder, "Meeting notes for Monday.txt")));

        // Cancelling the picker does nothing; a chosen folder gets the item.
        _model.Perform(new PanelAction.SaveToChosenFolder());
        Assert.Contains("choose-folder", _host.Log);
        Assert.Equal("Saved to Downloads", _model.Notice);
        _host.ChosenFolder = Path.Combine(Path.GetDirectoryName(_host.SaveFolder)!, "Elsewhere");
        _model.Perform(new PanelAction.SaveToChosenFolder());
        Assert.Equal("Saved to Elsewhere", _model.Notice);
        Assert.True(File.Exists(Path.Combine(_host.ChosenFolder, "Meeting notes for Monday.txt")));

        // Several selected items are saved each; errors are reported.
        Add("second");
        _model.PrepareForOpen(null);
        _model.SelectAll();
        Assert.Contains(new PanelAction.SaveToFolder("Downloads"), _model.AvailableActions);
        _model.Perform(new PanelAction.SaveToFolder("Downloads"));
        Assert.Equal("Saved 2 items to Downloads", _model.Notice);
        Assert.True(File.Exists(Path.Combine(_host.SaveFolder, "Meeting notes for Monday (2).txt")));
        Assert.True(File.Exists(Path.Combine(_host.SaveFolder, "second.txt")));

        var files = _store.Ingest(ProcessedCapture.ForFiles([Path.Combine(_host.SaveFolder, "gone.txt")]));
        _model.PrepareForOpen(null);
        _model.Select(new PanelEntry.Clip(files).Id);
        _model.Perform(new PanelAction.SaveToFolder("Downloads"));
        Assert.Equal("Couldn't save to Downloads: The file is gone.", _model.Notice);
        Directory.Delete(Path.GetDirectoryName(_host.SaveFolder)!, recursive: true);
    }

    [Fact]
    public void PickingFilesOfAMultiFileItemPastesOnlyThose()
    {
        string[] paths = [@"C:\a.txt", @"C:\b.txt", @"C:\c.txt", @"C:\d.txt"];
        var files = _store.Ingest(ProcessedCapture.ForFiles(paths));
        Add("text", 10);
        _model.PrepareForOpen(null);
        Assert.Equal(files.Id, _model.PickableItem?.Id);
        Assert.Empty(_model.PickedFiles);

        _model.ClickFile(paths[2], shift: false);
        _model.ClickFile(paths[0], shift: false);
        Assert.Equal([paths[0], paths[2]], _model.PickedFiles);   // in the item's order
        _model.ClickFile(paths[0], shift: false);                  // toggles off
        Assert.Equal([paths[2]], _model.PickedFiles);
        _model.ClickFile(paths[2], shift: true);                   // range from the last one clicked
        Assert.Equal([paths[0], paths[1], paths[2]], _model.PickedFiles);

        _model.Perform(new PanelAction.Copy());
        Assert.Contains($"copy:{string.Join("\n", paths[..3])}", _host.Log);
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Contains($"paste:{string.Join("\n", paths[..3])}:", _host.Log);
        Assert.Equal(paths, _store.Find(files.Id)!.Files);         // the stored item is untouched

        // Moving the selection lets go of the picked files, and they don't come back.
        _model.MoveSelection(1);
        Assert.Empty(_model.PickedFiles);
        _model.MoveSelection(-1);
        Assert.Empty(_model.PickedFiles);
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Contains($"paste:{string.Join("\n", paths)}:", _host.Log);

        // Escape lets go first; closing the panel does too.
        _model.ClickFile(paths[3], shift: false);
        Assert.True(_model.HandleKey(K(PanelKey.Escape)));
        Assert.Empty(_model.PickedFiles);
        Assert.DoesNotContain("close", _host.Log.TakeLast(1));
        _model.ClickFile(paths[3], shift: false);
        _model.DidClose();
        Assert.Empty(_model.PickedFiles);

        // Every file picked is just the whole item.
        foreach (var path in paths) _model.ClickFile(path, shift: false);
        Assert.Same(files, _model.ItemForUse(files));
    }

    [Fact]
    public void SingleFileItemsAndMultiSelectionHaveNothingToPick()
    {
        var one = _store.Ingest(ProcessedCapture.ForFiles([@"C:\only.txt"]));
        _store.Ingest(ProcessedCapture.ForFiles([@"C:\x.txt", @"C:\y.txt"]), DateTime.UtcNow.AddSeconds(-5));
        _model.PrepareForOpen(null);
        Assert.Equal(one.Id, _model.SelectedEntry!.ClipItem!.Id);
        Assert.Null(_model.PickableItem);
        _model.ClickFile(@"C:\only.txt", shift: false);
        Assert.Empty(_model.PickedFiles);
        _model.MoveSelection(1);
        _model.ClickFile(@"C:\x.txt", shift: false);
        Assert.Single(_model.PickedFiles);
        _model.SelectAll();
        Assert.Null(_model.PickableItem);
        Assert.Empty(_model.PickedFiles);
    }

    [Fact]
    public void ActionsOfferSetUpAIWhenNotConfigured()
    {
        Add("text item");
        _model.PrepareForOpen(null);
        _model.OpenActions();
        Assert.Contains(new PanelAction.SetUpAI(), _model.AvailableActions);
        Assert.DoesNotContain(new PanelAction.Ask(new AIAction.Summarize()), _model.AvailableActions);
        _model.SetActionQuery("make it a haiku");
        Assert.Equal([new PanelAction.SetUpAI()], _model.FilteredActions);
        Assert.Equal("AI", _model.AIName);
    }

    [Fact]
    public void TypedTextBecomesAnInstructionWhenAIReady()
    {
        _host.AIReady = true;
        Add("text item");
        _model.PrepareForOpen(null);
        _model.OpenActions();
        _model.SetActionQuery("zzqxj");
        Assert.Equal([new PanelAction.Ask(new AIAction.Instruction("zzqxj"))], _model.FilteredActions);
    }

    [Fact]
    public void TransformPastesResultAndReportsInvalid()
    {
        Add("{\"a\":1}");
        _model.PrepareForOpen(null);
        _model.Perform(new PanelAction.ApplyTransform(Transform.JsonPrettify));
        Assert.Contains("paste-text:{\n  \"a\": 1\n}:0", _host.Log);
        Add("not json");
        _model.PrepareForOpen(null);
        _model.Perform(new PanelAction.ApplyTransform(Transform.JsonMinify));
        Assert.StartsWith("Can't apply", _model.Notice);
    }

    [Fact]
    public void SnippetWithFieldsOpensFormThenPastesExpansion()
    {
        _store.CreateSnippet("greet", ";hi", "Hi {name}, clip={clipboard}{cursor}!");
        _model.PrepareForOpen(null);
        _model.SetQuery(";hi");
        _model.Activate(_model.SelectedEntry);
        Assert.Equal(PanelMode.SnippetForm, _model.Mode);
        _model.SnippetForm!.Values["name"] = "Ana";
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Contains("paste-text:Hi Ana, clip=CLIP!:1", _host.Log);
    }

    [Fact]
    public void SaveAsSecretMovesItemOutOfHistory()
    {
        var item = Add("hunter2");
        _model.PrepareForOpen(null);
        _model.BeginSaveSecret(item);
        _model.SaveSecretForm!.Name = "DB";
        _model.HandleKey(K(PanelKey.Enter));
        Assert.Equal(0, _store.Count());
        Assert.Equal("DB", Assert.Single(_vault.Secrets).Name);
    }

    [Fact]
    public void SaveAsSecretUsesTheLabelAndKeepsTheFolder()
    {
        var item = Add("GOCSPX-abc");
        var folder = _store.CreateFolder("Werkstatt");
        _store.MoveToFolder([item], folder);
        _store.SetLabel("Mail sign-in client secret", _store.AllItems().Single());
        _model.PrepareForOpen(null);
        _model.BeginSaveSecret(_store.AllItems().Single());
        Assert.Null(_model.SaveSecretForm);                        // labelled: saved without asking
        var secret = Assert.Single(_vault.Secrets);
        Assert.Equal("Mail sign-in client secret", secret.Name);
        Assert.Equal(folder.Id, _store.SecretFolders()[secret.Id]);
        Assert.Equal(0, _store.Count());
    }

    [Fact]
    public void SecretsSearchByNameAndNeverDeleteOnPlainDelete()
    {
        _vault.Add("Prod DB password", "x");
        _model.PrepareForOpen(null);
        _model.SetQuery("prod db");
        Assert.IsType<PanelEntry.SecretEntry>(_model.SelectedEntry);
        _model.DeleteSelection();
        Assert.Single(_vault.Secrets);
        _model.Activate(_model.SelectedEntry);
        Assert.Contains("paste-secret:Prod DB password", _host.Log);
    }

    [Fact]
    public void SelectionModeIsTransient()
    {
        _model.PrepareForSelection("selected words", null);
        Assert.Equal(PanelMode.Actions, _model.Mode);
        Assert.DoesNotContain(new PanelAction.Delete(), _model.AvailableActions);
        Assert.Equal(0, _store.Count());
        _model.HandleKey(K(PanelKey.Escape));
        Assert.Contains("close", _host.Log);
    }

    [Fact]
    public void EditSecretSavesNameAndValueOnEnter()
    {
        var secret = _vault.Add("DB", "hunter2")!;
        _model.ShowEditSecret(secret, "hunter2");
        Assert.Equal(PanelMode.EditSecret, _model.Mode);
        _model.EditSecretForm!.Name = "Prod DB";
        _model.EditSecretForm!.Value = "correct horse";
        Assert.True(_model.HandleKey(K(PanelKey.Enter)));
        Assert.Equal(PanelMode.Browse, _model.Mode);
        Assert.Null(_model.EditSecretForm);
        Assert.Equal("correct horse", _vault.Value(secret.Id));
        Assert.Equal("Prod DB", _vault.Secrets.Single(s => s.Id == secret.Id).Name);
    }

    [Fact]
    public void EditSecretKeepsFormForEmptyValueAndEscapeDiscards()
    {
        var secret = _vault.Add("DB", "hunter2")!;
        _model.ShowEditSecret(secret, "hunter2");
        _model.EditSecretForm!.Value = "";
        Assert.True(_model.HandleKey(K(PanelKey.Enter)));
        Assert.Equal(PanelMode.EditSecret, _model.Mode);
        Assert.True(_model.HandleKey(K(PanelKey.Escape)));
        Assert.Equal(PanelMode.Browse, _model.Mode);
        Assert.Equal("hunter2", _vault.Value(secret.Id));
    }

    [Fact]
    public void ShareToGroupCopiesWithANewIdAndGroupsBecomeFilters()
    {
        Assert.DoesNotContain(new PanelAction.ShareToGroup(), _model.AvailableActions);
        _store.SaveSyncSpaces([new SpaceRecord("p", "personal", "owner", null, "me", 1), new SpaceRecord("g1", "group", "owner", "Team", "me", 2)]);
        var item = Add("share me");
        _model.PrepareForOpen(null);
        _model.OpenActions();
        Assert.Contains(new PanelAction.ShareToGroup(), _model.AvailableActions);
        _model.Perform(new PanelAction.ShareToGroup());
        Assert.True(_model.IsPickingGroup);
        Assert.Equal([new PanelAction.ShareTo("g1", "Team")], _model.FilteredActions);
        Assert.True(_model.HandleKey(K(PanelKey.Enter)));
        Assert.Equal(PanelMode.Browse, _model.Mode);
        var copy = Assert.Single(_store.ItemsInSpace("g1"));
        Assert.NotEqual(item.Id, copy.Id);
        Assert.Equal("share me", copy.Text);
        Assert.Equal("Team", _model.GroupBadge(new PanelEntry.Clip(copy)));
        Assert.Null(_model.GroupBadge(new PanelEntry.Clip(item)));

        // Tab cycles through the filter chips and then the group's two segments.
        for (var i = 0; i < PanelFilters.Chips.Length; i++) _model.CycleFilter(true);
        Assert.Equal("g1", _model.GroupFilter);
        Assert.False(_model.IsSavedView);
        Assert.Equal(copy.Id, Assert.Single(_model.Entries).ClipItem!.Id);
        _model.CycleFilter(true);
        Assert.Equal("g1", _model.GroupFilter);
        Assert.True(_model.IsSavedView);
        _model.CycleFilter(true);
        Assert.Null(_model.GroupFilter);
        Assert.Equal(PanelFilter.All, _model.Filter);
    }

    [Fact]
    public void EscapeWhilePickingAGroupReturnsToActions()
    {
        _store.SaveSyncSpaces([new SpaceRecord("g1", "group", "member", "Team", "x", 2)]);
        Add("x");
        var secret = _vault.Add("PIN", "1234")!;
        _model.PrepareForOpen(null);
        _model.BeginShareToGroup();
        Assert.True(_model.HandleKey(K(PanelKey.Escape)));
        Assert.Equal(PanelMode.Actions, _model.Mode);
        Assert.False(_model.IsPickingGroup);

        _model.SetFilter(PanelFilter.Labelled);
        _model.Select(new PanelEntry.SecretEntry(secret).Id);
        _model.Perform(new PanelAction.ShareTo("g1", "Team"));
        Assert.Contains("copy-secrets:PIN:g1:root", _host.Log);
    }
}
