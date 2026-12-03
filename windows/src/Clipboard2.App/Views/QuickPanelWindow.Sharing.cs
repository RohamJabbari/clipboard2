using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Clipboard2.Core;
using Clipboard2.Core.Sharing;

namespace Clipboard2.App.Views;

/// <summary>Share links (Share Link… on secrets, Share as QR… on copies) and Wi-Fi networks: their form and join QR code
/// (docs/features/sharing.md).</summary>
public sealed partial class QuickPanelWindow
{
    /// <summary>A QR code with whole pixels per module, at most <paramref name="size"/> wide.</summary>
    private static Image QrImage(string text, double size)
    {
        var (pixels, w, h) = QrCodes.Render(text, scale: 4);
        var bitmap = BitmapSource.Create(w, h, 96, 96, PixelFormats.Bgra32, null, pixels, w * 4);
        bitmap.Freeze();
        var image = new Image
        {
            Source = bitmap, Width = Math.Min(size, w), Height = Math.Min(size, h), Margin = new Thickness(0, 10, 0, 10),
            HorizontalAlignment = HorizontalAlignment.Center,
        };
        RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.NearestNeighbor);
        return image;
    }

    private static TextBox ReadOnlyText(string text, double size) => new()
    {
        Text = text, IsReadOnly = true, FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = size,
        BorderThickness = new Thickness(0), Background = Brushes.Transparent, HorizontalContentAlignment = HorizontalAlignment.Center,
        TextWrapping = TextWrapping.Wrap,
    };

    private static StackPanel ButtonRow(params Button[] buttons)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(0, 10, 0, 0) };
        foreach (var button in buttons)
        {
            if (row.Children.Count > 0) button.Margin = new Thickness(8, 0, 0, 0);
            row.Children.Add(button);
        }
        return row;
    }

    private static Button PanelButton(string text, Action click, bool enabled = true)
    {
        var button = new Button { Content = text, IsEnabled = enabled };
        button.Click += (_, _) => click();
        return button;
    }

    /// <summary>What the detail pane's cache key needs to rebuild the share pane when its state changes.</summary>
    private static string ShareKey(ShareLinkDraft? d) =>
        d is null ? "share" : $"share:{d.GetHashCode()}|{d.OneTime}|{d.Expiry}|{d.IsWorking}|{d.Made?.Url}|{d.Error}";

    // MARK: Share Link pane

    /// <summary>The options (one-time, how long), then the link, its QR code and Copy.</summary>
    private UIElement BuildShareLink()
    {
        var draft = Model.ShareDraft!;
        var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(16), MaxWidth = 380 };
        var title = Fluent.Label($"Share “{draft.Title}”", 16, null, FontWeights.SemiBold, wrap: true);
        title.TextAlignment = TextAlignment.Center;
        stack.Children.Add(title);
        if (draft.Made is { } made)
        {
            stack.Children.Add(QrImage(made.Url, 220));
            var link = ReadOnlyText(made.Url, 12);
            AutomationName(link, "Share link");
            stack.Children.Add(link);
            var summary = Fluent.Label(draft.Summary, 12, Fluent.Secondary, wrap: true);
            summary.TextAlignment = TextAlignment.Center;
            summary.Margin = new Thickness(0, 6, 0, 0);
            stack.Children.Add(summary);
            stack.Children.Add(ButtonRow(PanelButton("Copy Link", Model.CopyShareLink), PanelButton("Done", Model.ResetMode)));
            return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
        }
        var about = Fluent.Label("It's encrypted on this PC. The key is only in the link, so the server can't read it. Anyone with the link can open it.",
            12, Fluent.Secondary, wrap: true);
        about.TextAlignment = TextAlignment.Center;
        about.Margin = new Thickness(0, 4, 0, 12);
        stack.Children.Add(about);
        var oneTime = new CheckBox { Content = "One-time link: it opens once", IsChecked = draft.OneTime, IsEnabled = !draft.IsWorking };
        oneTime.Click += (_, _) => Model.ToggleShareOneTime();
        AutomationName(oneTime, "One-time link");
        stack.Children.Add(oneTime);
        var expiries = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 10, 0, 0) };
        expiries.Children.Add(Fluent.Label("Expires after", 13, Fluent.Secondary));
        foreach (var expiry in ShareOptions.Expiries)
        {
            var option = new RadioButton
            {
                Content = expiry.Title(), IsChecked = draft.Expiry == expiry, IsEnabled = !draft.IsWorking, GroupName = "expiry",
                Margin = new Thickness(10, 0, 0, 0),
            };
            var picked = expiry;
            option.Click += (_, _) => Model.SetShareExpiry(picked);
            expiries.Children.Add(option);
        }
        stack.Children.Add(expiries);
        if (draft.Error is { } error)
        {
            var warning = Fluent.Label(error, 12, Brushes.IndianRed, wrap: true);
            warning.Margin = new Thickness(0, 10, 0, 0);
            stack.Children.Add(warning);
        }
        stack.Children.Add(ButtonRow(PanelButton(draft.IsWorking ? "Making the link…" : "Make Link", () => _ = Model.CreateShareLinkAsync(), !draft.IsWorking)));
        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    // MARK: Wi-Fi networks

    private UIElement BuildWiFiForm()
    {
        var form = Model.WiFiForm!;
        var stack = new StackPanel();
        stack.Children.Add(Fluent.Label(form.IsEdit ? "Edit Network" : "New Wi-Fi Network", 16, null, FontWeights.SemiBold));
        stack.Children.Add(Fluent.Label("Saved to Credential Manager and synced like a secret. Its QR code lets a phone join.", 13, Fluent.Secondary, wrap: true));
        TextBox Field(string label, string value, Action<string> set, Panel? into = null)
        {
            var panel = into ?? stack;
            panel.Children.Add(new TextBlock { Text = label, Margin = new Thickness(0, 10, 0, 4) });
            var box = new TextBox { Text = value };
            box.TextChanged += (_, _) => set(box.Text);
            panel.Children.Add(box);
            return box;
        }
        var ssid = Field("Network name (SSID)", form.Ssid, v => form.Ssid = v);
        var passwordPanel = new StackPanel { Visibility = form.Security.NeedsPassword() ? Visibility.Visible : Visibility.Collapsed };
        Field("Password", form.Password, v => form.Password = v, passwordPanel).FontFamily = new FontFamily("Cascadia Mono, Consolas");
        stack.Children.Add(passwordPanel);
        stack.Children.Add(new TextBlock { Text = "Security", Margin = new Thickness(0, 10, 0, 4) });
        var security = new ComboBox { MinWidth = 140, HorizontalAlignment = HorizontalAlignment.Left };
        foreach (var option in WiFiSecurities.All) security.Items.Add(new ComboBoxItem { Content = option.Title(), Tag = option });
        security.SelectedIndex = Array.IndexOf(WiFiSecurities.All, form.Security);
        security.SelectionChanged += (_, _) =>
        {
            if (security.SelectedItem is not ComboBoxItem { Tag: WiFiSecurity picked }) return;
            form.Security = picked;
            passwordPanel.Visibility = picked.NeedsPassword() ? Visibility.Visible : Visibility.Collapsed;
        };
        AutomationName(security, "Security");
        stack.Children.Add(security);
        var hidden = new CheckBox { Content = "Hidden network", IsChecked = form.Hidden, Margin = new Thickness(0, 10, 0, 0) };
        hidden.Click += (_, _) => form.Hidden = hidden.IsChecked == true;
        stack.Children.Add(hidden);
        Field("Name (optional, the network name otherwise)", form.Name, v => form.Name = v);
        if (form.Error is { } error)
        {
            var warning = Fluent.Label(error, 12, Brushes.IndianRed, wrap: true);
            warning.Margin = new Thickness(0, 8, 0, 0);
            stack.Children.Add(warning);
        }
        var save = new Button { Content = form.IsEdit ? "Save" : "Add", HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 14, 0, 0) };
        save.Click += (_, _) => Model.SubmitWiFiForm();
        stack.Children.Add(save);
        Dispatcher.BeginInvoke(() => { ssid.Focus(); ssid.SelectAll(); }, DispatcherPriority.Input);
        return Padded(new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto }, 16);
    }

    /// <summary>Show QR Code: the join code a phone camera reads, the network and its password.</summary>
    private UIElement BuildWiFiQr()
    {
        var shown = Model.RevealedWiFi!;
        var network = shown.Network;
        var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(16), MaxWidth = 380 };
        stack.Children.Add(Fluent.Label(shown.Secret.Name, 16, null, FontWeights.SemiBold));
        stack.Children.Add(Fluent.Label($"Point a phone's camera at it to join “{network.Ssid}”.", 12, Fluent.Secondary, wrap: true));
        stack.Children.Add(QrImage(shown.JoinString, 220));
        var details = Fluent.Label(network.Security.Title() + (network.Hidden ? " · hidden network" : ""), 12, Fluent.Secondary);
        details.HorizontalAlignment = HorizontalAlignment.Center;
        stack.Children.Add(details);
        if (network.Security.NeedsPassword()) stack.Children.Add(ReadOnlyText(shown.Password, 14));
        var buttons = ButtonRow(PanelButton("Copy Password", () => _services.CopySecret(shown.Secret), network.Security.NeedsPassword()),
            PanelButton("Share Link…", () => _ = Model.BeginShareSecretAsync(shown.Secret), Model.CanMakeShareLinks),
            PanelButton("Hide", Model.ResetMode));
        stack.Children.Add(buttons);
        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    // MARK: Saved bar

    /// <summary>A small accent button in Saved's bar (New Folder, Add Items, New Authenticator…, New Wi-Fi Network…).</summary>
    private Border BarButton(string glyph, string text, string tooltip, Action click)
    {
        var content = new StackPanel { Orientation = Orientation.Horizontal };
        var icon = Glyphs.Icon(glyph, 13, Fluent.Accent);
        icon.Margin = new Thickness(0, 0, 5, 0);
        content.Children.Add(icon);
        content.Children.Add(Fluent.Label(text, 12, Fluent.Accent));
        var button = new Border
        {
            Child = content, Padding = new Thickness(6, 2, 6, 2), CornerRadius = new CornerRadius(6), Cursor = System.Windows.Input.Cursors.Hand,
            Background = Brushes.Transparent, ToolTip = tooltip,
        };
        button.MouseLeftButtonUp += (_, _) => click();
        AutomationName(button, text.TrimEnd('…'));
        DockPanel.SetDock(button, Dock.Right);
        return button;
    }
}
