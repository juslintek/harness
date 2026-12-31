using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Controls.Templates;
using Avalonia.Layout;
using Avalonia.Input;
using Avalonia.Threading;
using Harness.Core;

namespace Harness.Desktop;

public sealed class ChatView : UserControl, IDisposable
{
    readonly DesktopSession session;
    readonly ApiClient client;
    readonly long generation;
    readonly string orgId;
    readonly string orgSlug;
    readonly string ownMemberId;
    string? ownerMemberId;
    long ownerIdentityRequestVersion;
    readonly StackPanel root = new() { Spacing = 8 };
    readonly ComboBox channels = Named(new ComboBox { MinWidth = 250 }, "Chat channel");
    readonly StackPanel messages = new() { Spacing = 6 };
    readonly TextBox composer = Named(new TextBox { AcceptsReturn = true, MinHeight = 72, PlaceholderText = "Write a message" }, "Message composer");
    readonly TextBlock status = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Chat status");
    readonly StackPanel thread = new() { Spacing = 6 };
    readonly Dictionary<(string ChannelId, string? ThreadId), string> drafts = [];
    ChatChannel[] channelList = [];
    ChatMessage[] history = [];
    ChatMessage[] threadHistory = [];
    ChatMember[] members = [];
    ChatChannel? selectedChannel;
    ChatMessage? threadRoot;
    CancellationTokenSource lifetime = new();
    CancellationTokenSource? realtimeLifetime;
    long viewVersion;
    long channelListVersion;
    readonly Dictionary<(string ChannelId, string? ThreadId), long> draftRevisions = [];
    readonly HashSet<(string ChannelId, string? ThreadId)> sending = [];
    readonly HashSet<Window> dialogs = [];
    readonly HashSet<Window> memberPickers = [];
    readonly HashSet<Window> messageEditors = [];
    bool sendRefused;
    bool active;
    bool disposed;
    bool updatingChannels;
    long realtimeVersion;
    long channelScopeVersion;
    long threadScopeVersion;
    long memberRequestVersion;
    long mainHistoryRequestVersion;
    long threadHistoryRequestVersion;
    readonly Dictionary<string, long> mainMessageVersions = [];
    readonly Dictionary<string, long> threadMessageVersions = [];
    bool loadingEarlierMain;
    bool loadingEarlierThread;
    bool hasEarlierMain = true;
    bool hasEarlierThread = true;

    public ChatView(DesktopSession session, string orgId, string orgSlug, string ownMemberId)
    {
        this.session = session;
        client = session.Client ?? throw new InvalidOperationException("The session is not connected.");
        generation = session.Generation;
        this.orgId = orgId;
        this.orgSlug = orgSlug;
        this.ownMemberId = ownMemberId;
        root.Children.Add(new TextBlock { Text = "Chat", FontSize = 20, FontWeight = Avalonia.Media.FontWeight.SemiBold });
        var bar = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        bar.Children.Add(channels);
        bar.Children.Add(Button("Retry chat", Retry));
        bar.Children.Add(Button("Earlier", LoadEarlier));
        bar.Children.Add(Button("New group", CreateGroup));
        bar.Children.Add(Button("New direct message", OpenDm));
        bar.Children.Add(Button("Mention", InsertMention));
        root.Children.Add(bar);
        AutomationProperties.SetName(status, "Chat status");
        root.Children.Add(status);
        root.Children.Add(new ScrollViewer { Height = 300, Content = messages });
        root.Children.Add(thread);
        root.Children.Add(composer);
        root.Children.Add(Button("Send", Send));
        composer.AddHandler(InputElement.KeyDownEvent, (_, e) =>
        {
            if (e.Key == Avalonia.Input.Key.Enter && e.KeyModifiers == Avalonia.Input.KeyModifiers.None && !e.Handled)
            { e.Handled = true; Send(); }
        }, Avalonia.Interactivity.RoutingStrategies.Tunnel);
        composer.TextChanged += (_, _) => SaveDraft();
        channels.SelectionChanged += ChannelChanged;
        Content = root;
    }

    public void Activate()
    {
        if (active || disposed || !Current()) return;
        active = true;
        var channelId = selectedChannel?.Id;
        StartRealtime();
        _ = ReactivateAsync(channelId);
    }

    async Task ReactivateAsync(string? channelId)
    {
        await LoadChannels();
        if (!active || !Current() || channelId is null || selectedChannel?.Id != channelId) return;
        var channel = selectedChannel;
        await LoadHistory(reset: true, mergeLatest: true);
        if (active && Current() && selectedChannel?.Id == channel.Id && threadRoot is not null)
            await LoadHistory(reset: true, threadMode: true, mergeLatest: true);
        if (active && Current() && selectedChannel?.Id == channel.Id) await LoadMembers();
    }

    public void Deactivate()
    {
        active = false;
        ResetOwnerIdentity();
        viewVersion++;
        channelScopeVersion++;
        threadScopeVersion++;
        loadingEarlierMain = false;
        loadingEarlierThread = false;
        channelListVersion++;
        lifetime.Cancel();
        realtimeVersion++;
        realtimeLifetime?.Cancel();
        foreach (var dialog in dialogs.ToArray()) dialog.Close();
        memberPickers.Clear();
        lifetime.Dispose();
        lifetime = new CancellationTokenSource();
    }

    public void Dispose()
    {
        if (disposed) return;
        Deactivate();
        disposed = true;
        channels.SelectionChanged -= ChannelChanged;
        lifetime.Dispose();
    }

    bool Current() => !disposed && session.Generation == generation && ReferenceEquals(session.Client, client);
    bool IsCurrent(long version, ChatChannel? channel = null) => active && Current() && version == viewVersion &&
        (channel is null || selectedChannel?.Id == channel.Id);

    bool IsCurrentChannelScope(ChatChannel channel, long channelVersion) => active && Current() &&
        channelVersion == channelScopeVersion && selectedChannel?.Id == channel.Id;

    void HandleChannelScope(Exception error, ChatChannel channel, long channelVersion)
    {
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
        {
            session.ExpireIfCurrent(generation, client);
            return;
        }
        if (IsCurrentChannelScope(channel, channelVersion)) Handle(error, viewVersion, channel);
    }

    bool IsCurrentForScope(ChatChannel channel, string? threadId) => active && Current() &&
        selectedChannel?.Id == channel.Id && threadRoot?.Id == threadId;

    void ClearSelectedChannel()
    {
        CloseMemberPickers();
        CloseMessageEditors();
        ResetOwnerIdentity();
        if (selectedChannel is { } previous)
        {
            foreach (var key in drafts.Keys.Where(key => key.ChannelId == previous.Id).ToArray()) drafts.Remove(key);
            foreach (var key in draftRevisions.Keys.Where(key => key.ChannelId == previous.Id).ToArray()) draftRevisions.Remove(key);
        }
        viewVersion++;
        channelScopeVersion++;
        threadScopeVersion++;
        loadingEarlierMain = false;
        loadingEarlierThread = false;
        selectedChannel = null;
        history = [];
        threadHistory = [];
        members = [];
        threadRoot = null;
        mainMessageVersions.Clear();
        threadMessageVersions.Clear();
        hasEarlierMain = true;
        hasEarlierThread = true;
        sendRefused = false;
        composer.Text = "";
        messages.Children.Clear();
        thread.Children.Clear();
    }

    async Task LoadChannels()
    {
        var version = ++viewVersion;
        channelListVersion++;
        try
        {
            var loaded = await client.ListChatChannelsAsync(orgSlug, lifetime.Token);
            if (!IsCurrent(version)) return;
            channelList = loaded;
            var retained = loaded.FirstOrDefault(c => c.Id == selectedChannel?.Id);
            if (selectedChannel is not null && retained is null) ClearSelectedChannel();
            updatingChannels = true;
            channels.ItemsSource = loaded;
            channels.ItemTemplate = new FuncDataTemplate<ChatChannel>((c, _) => new TextBlock { Text = c is null ? "" : $"{c.Name}  { (c.Unread > 0 ? $"({c.Unread})" : "") }" });
            channels.SelectedItem = retained ?? loaded.FirstOrDefault();
            updatingChannels = false;
            if (channels.SelectedItem is ChatChannel selected && selected.Id != selectedChannel?.Id) ChangeChannel(selected);
            status.Text = loaded.Length == 0 ? "No channels are available." : "Choose a channel.";
        }
        catch (Exception e)
        {
            if (e is ApiException { Kind: ApiErrorKind.Unauthorized }) session.ExpireIfCurrent(generation, client);
            else if (IsCurrent(version) && e is ApiException { Status: 403 or 404 }) Handle(e, version);
            else Handle(e, version);
        }
    }

    void ChannelChanged(object? sender, SelectionChangedEventArgs e)
    {
        if (updatingChannels || !active || !Current()) return;
        if (channels.SelectedItem is not ChatChannel selected)
        {
            ClearSelectedChannel();
            return;
        }
        ChangeChannel(selected);
    }

    void ChangeChannel(ChatChannel selected)
    {
        if (!active || !Current()) return;
        CloseMemberPickers();
        CloseMessageEditors();
        ResetOwnerIdentity();
        SaveDraft();
        viewVersion++;
        selectedChannel = selected;
        channelScopeVersion++;
        threadScopeVersion++;
        loadingEarlierMain = false;
        loadingEarlierThread = false;
        history = [];
        threadHistory = [];
        members = [];
        threadRoot = null;
        mainMessageVersions.Clear();
        threadMessageVersions.Clear();
        hasEarlierMain = true;
        hasEarlierThread = true;
        sendRefused = false;
        thread.Children.Clear();
        RenderMessages(threadMode: false);
        composer.Text = DraftForCurrentScope();
        status.Text = "Loading messages…";
        StartRealtime();
        _ = LoadHistory(reset: true);
        _ = LoadMembers();
    }

    static string MessageCursor(ChatMessage message) =>
        $"{message.CreatedAt.ToString(System.Globalization.CultureInfo.InvariantCulture)}:{message.Id}";

    async Task LoadHistory(bool reset, bool threadMode = false, bool mergeLatest = false, ChatChange? change = null)
    {
        var channel = selectedChannel;
        if (channel is null || !active || !Current()) return;
        var channelVersion = channelScopeVersion;
        var threadId = threadMode ? threadRoot?.Id : null;
        var threadVersion = threadScopeVersion;
        var requestVersion = threadMode ? ++threadHistoryRequestVersion : ++mainHistoryRequestVersion;
        var source = threadMode ? threadHistory : history;
        var first = source.FirstOrDefault();
        var before = reset || first is null ? null : MessageCursor(first);
        bool IsCurrentHistory() => IsCurrentChannelScope(channel, channelVersion) &&
            (!threadMode || (threadScopeVersion == threadVersion && threadRoot?.Id == threadId));
        try
        {
            var loaded = await client.ListChatMessagesAsync(channel.Id, before, threadId, 50, lifetime.Token);
            if (!IsCurrentHistory()) return;
            var refreshed = new List<ChatMessage>(loaded);
            if (mergeLatest && loaded.Length == 50 && source.Length > 0)
            {
                var latestIds = loaded.Select(message => message.Id).ToHashSet(StringComparer.Ordinal);
                var targetId = threadMode ? change?.MessageId : change?.ThreadRootId ?? change?.MessageId;
                var older = source.Where(message => !latestIds.Contains(message.Id) &&
                    (targetId is null || message.Id == targetId)).ToArray();
                foreach (var batch in older.Chunk(200))
                {
                    var newest = batch[^1];
                    var successor = MessageCursor(newest) + "-";
                    if (newest.Id.Length >= 64)
                    {
                        var next = Array.IndexOf(source, newest) + 1;
                        if (next == source.Length) continue;
                        successor = MessageCursor(source[next]);
                    }
                    var page = await client.ListChatMessagesAsync(channel.Id, successor, threadId, batch.Length, lifetime.Token);
                    if (!IsCurrentHistory()) return;
                    var expected = batch.Select(message => message.Id).ToHashSet(StringComparer.Ordinal);
                    refreshed.AddRange(page.Where(message => expected.Contains(message.Id)));
                }
            }
            var versions = threadMode ? threadMessageVersions : mainMessageVersions;
            var current = threadMode ? threadHistory : history;
            var merged = current.ToDictionary(m => m.Id, StringComparer.Ordinal);
            foreach (var message in refreshed)
            {
                if (!merged.ContainsKey(message.Id) || requestVersion >= versions.GetValueOrDefault(message.Id))
                {
                    merged[message.Id] = message;
                    versions[message.Id] = requestVersion;
                }
            }
            var combined = merged.Values.OrderBy(m => m.CreatedAt).ThenBy(m => m.Id, StringComparer.Ordinal).ToArray();
            if (threadMode)
            {
                threadHistory = combined;
                if (loaded.Length < 50 && (!mergeLatest || current.Length == 0)) hasEarlierThread = false;
            }
            else
            {
                history = combined;
                if (threadRoot is not null && merged.TryGetValue(threadRoot.Id, out var updatedRoot) && threadRoot != updatedRoot)
                {
                    threadRoot = updatedRoot;
                    RenderMessages(threadMode: true);
                }
                if (loaded.Length < 50 && (!mergeLatest || current.Length == 0)) hasEarlierMain = false;
            }
            RenderMessages(threadMode);
            if (!threadMode)
            {
                try { await client.MarkChatReadAsync(channel.Id, lifetime.Token); }
                catch (Exception error)
                {
                    HandleChannelScope(error, channel, channelVersion);
                    return;
                }
                if (!IsCurrentChannelScope(channel, channelVersion)) return;
                selectedChannel = selectedChannel! with { Unread = 0 };
                channelList = channelList.Select(c => c.Id == channel.Id ? selectedChannel : c).ToArray();
                updatingChannels = true;
                channels.ItemsSource = channelList;
                channels.SelectedItem = selectedChannel;
                updatingChannels = false;
            }
            if (!sendRefused) status.Text = "Messages loaded.";
        }
        catch (Exception e)
        {
            if (e is ApiException { Kind: ApiErrorKind.Unauthorized })
                session.ExpireIfCurrent(generation, client);
            else if (!threadMode || (threadScopeVersion == threadVersion && threadRoot?.Id == threadId))
                HandleChannelScope(e, channel, channelVersion);
        }
    }

    async Task<bool> LoadMembers()
    {
        var channel = selectedChannel;
        if (channel is null || !active || !Current()) return false;
        var channelVersion = channelScopeVersion;
        var requestVersion = ++memberRequestVersion;
        try
        {
            var result = await client.ListChatMembersAsync(channel.Id, lifetime.Token);
            if (requestVersion != memberRequestVersion || !IsCurrentChannelScope(channel, channelVersion)) return false;
            members = result;
            await LoadOwnerIdentity();
            return requestVersion == memberRequestVersion && IsCurrentChannelScope(channel, channelVersion);
        }
        catch (Exception e)
        {
            if (e is ApiException { Kind: ApiErrorKind.Unauthorized }) session.ExpireIfCurrent(generation, client);
            else if (requestVersion == memberRequestVersion) HandleChannelScope(e, channel, channelVersion);
            return false;
        }
    }

    bool IsOwnAuthor(string? authorId) => authorId is not null && (authorId == ownMemberId || authorId == ownerMemberId);

    void ResetOwnerIdentity()
    {
        ownerIdentityRequestVersion++;
        ownerMemberId = null;
    }

    void SetOwnerIdentity(string? memberId)
    {
        if (ownerMemberId == memberId) return;
        var previousMemberId = ownerMemberId;
        ownerMemberId = memberId;
        if (previousMemberId is not null) CloseMessageEditors();
        RenderMessages(threadMode: false);
        if (threadRoot is not null) RenderMessages(threadMode: true);
    }

    async Task LoadOwnerIdentity()
    {
        var channel = selectedChannel;
        if (channel is null || !active || !Current()) return;
        var channelVersion = channelScopeVersion;
        var requestVersion = ++ownerIdentityRequestVersion;
        if (channel.OrgId == orgId)
        {
            SetOwnerIdentity(null);
            return;
        }
        try
        {
            var organisations = await client.ListOrgsAsync(lifetime.Token);
            if (!IsCurrentChannelScope(channel, channelVersion) || requestVersion != ownerIdentityRequestVersion) return;
            var owner = organisations.FirstOrDefault(organisation => organisation.Id == channel.OrgId);
            if (owner is null)
            {
                SetOwnerIdentity(null);
                return;
            }
            var workspace = await client.GetWorkspaceAsync(owner.Slug, lifetime.Token);
            if (!IsCurrentChannelScope(channel, channelVersion) || requestVersion != ownerIdentityRequestVersion) return;
            SetOwnerIdentity(workspace.Org.Id == channel.OrgId && workspace.Me.OrgId == channel.OrgId &&
                workspace.Me.UserId == session.CurrentUser?.Id ? workspace.Me.Id : null);
        }
        catch (Exception error)
        {
            if (error is ApiException { Kind: ApiErrorKind.Unauthorized }) session.ExpireIfCurrent(generation, client);
            else if (IsCurrentChannelScope(channel, channelVersion) && requestVersion == ownerIdentityRequestVersion)
            {
                SetOwnerIdentity(null);
                status.Text = "Could not verify this channel's author identity. Retry chat.";
            }
        }
    }

    void RenderMessages(bool threadMode)
    {
        var target = threadMode ? thread : messages;
        target.Children.Clear();
        if (threadMode) target.Children.Add(Button("Close thread", () =>
        {
            if (!active || !Current()) return;
            CloseMemberPickers();
            CloseMessageEditors();
            SaveDraft();
            viewVersion++;
            threadScopeVersion++;
            loadingEarlierThread = false;
            threadRoot = null;
            sendRefused = false;
            composer.Text = DraftForCurrentScope();
            thread.Children.Clear();
            RenderMessages(threadMode: false);
        }));
        if (threadMode && threadRoot is { } rootMessage)
            target.Children.Add(new TextBlock { Text = $"Thread: {rootMessage.Body}", TextWrapping = Avalonia.Media.TextWrapping.Wrap });
        var channel = selectedChannel;
        var capturedChannelVersion = channelScopeVersion;
        var capturedThreadVersion = threadScopeVersion;
        var capturedThreadId = threadRoot?.Id;
        foreach (var message in (threadMode ? threadHistory : history).Where(m => (m.ThreadRootId is not null) == threadMode &&
                     (!threadMode || m.ThreadRootId == threadRoot?.Id)))
        {
            var row = new StackPanel { Spacing = 3 };
            row.Children.Add(new TextBlock { Text = $"{message.Author?.DisplayName ?? "System"}  {DateTimeOffset.FromUnixTimeMilliseconds(message.CreatedAt):g}{(message.EditedAt is null ? "" : " (edited)")}", FontSize = 12 });
            row.Children.Add(new TextBlock { Text = message.Body, TextWrapping = Avalonia.Media.TextWrapping.Wrap });
            if (!threadMode && message.ThreadRootId is null)
                row.Children.Add(Button($"Reply ({message.ReplyCount})", () =>
                {
                    if (channel is not null) OpenThread(message, channel, capturedChannelVersion);
                }));
            if (IsOwnAuthor(message.AuthorId) && channel is not null)
            {
                var edit = Button(threadMode ? "Edit reply" : "Edit message", () =>
                    EditMessage(message, channel, capturedChannelVersion, capturedThreadVersion, capturedThreadId));
                AutomationProperties.SetAutomationId(edit, $"Edit message {message.Id}");
                row.Children.Add(edit);
            }
            target.Children.Add(row);
        }
    }

    bool IsCurrentEdit(ChatMessage message, ChatChannel channel, long channelVersion, long threadVersion, string? threadId) =>
        IsCurrentChannelScope(channel, channelVersion) && threadScopeVersion == threadVersion && threadRoot?.Id == threadId &&
        (message.ThreadRootId is null ? history : threadHistory).Any(current => current.Id == message.Id &&
            IsOwnAuthor(current.AuthorId) && current.ThreadRootId == message.ThreadRootId);

    async void EditMessage(ChatMessage message, ChatChannel channel, long channelVersion, long threadVersion, string? threadId)
    {
        if (!IsCurrentEdit(message, channel, channelVersion, threadVersion, threadId)) return;
        CloseMessageEditors();
        var dialog = new Window { Title = message.ThreadRootId is null ? "Edit message" : "Edit reply", Width = 480, Height = 280 };
        var body = Named(new TextBox { Text = message.Body, AcceptsReturn = true, MinHeight = 120 }, "Edit message body");
        var notice = Named(new TextBlock { TextWrapping = Avalonia.Media.TextWrapping.Wrap }, "Edit message status");
        var save = new Button { Content = "Save message" };
        AutomationProperties.SetName(save, "Save message");
        var pending = false;
        using var cancellation = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        dialog.Closed += (_, _) => cancellation.Cancel();
        save.Click += async (_, _) =>
        {
            if (pending || !dialog.IsVisible || !messageEditors.Contains(dialog) || !IsCurrentEdit(message, channel, channelVersion, threadVersion, threadId) ||
                string.IsNullOrWhiteSpace(body.Text)) return;
            pending = true;
            save.IsEnabled = false;
            notice.Text = "Saving message…";
            try
            {
                var updated = await client.EditChatMessageAsync(channel.Id, message.Id, body.Text, cancellation.Token);
                if (!messageEditors.Contains(dialog) || !IsCurrentEdit(message, channel, channelVersion, threadVersion, threadId)) return;
                if (message.ThreadRootId is null)
                {
                    history = history.Select(current => current.Id == updated.Id ? updated : current).ToArray();
                    mainMessageVersions[updated.Id] = ++mainHistoryRequestVersion;
                    if (threadRoot?.Id == updated.Id) threadRoot = updated;
                    RenderMessages(threadMode: false);
                    if (threadRoot is not null) RenderMessages(threadMode: true);
                }
                else
                {
                    threadHistory = threadHistory.Select(current => current.Id == updated.Id ? updated : current).ToArray();
                    threadMessageVersions[updated.Id] = ++threadHistoryRequestVersion;
                    RenderMessages(threadMode: true);
                }
                status.Text = "Message updated.";
                dialog.Close();
            }
            catch (OperationCanceledException) when (cancellation.IsCancellationRequested) { }
            catch (Exception error)
            {
                if (error is ApiException { Kind: ApiErrorKind.Unauthorized }) session.ExpireIfCurrent(generation, client);
                else if (messageEditors.Contains(dialog) && IsCurrentEdit(message, channel, channelVersion, threadVersion, threadId))
                {
                    notice.Text = error is ApiException api ? api.Message : "Chat request failed. Check the connection and retry.";
                    if (error is ApiException { Status: 403 })
                        status.Text = "You do not have permission to edit this message.";
                    else Handle(error, viewVersion, channel);
                }
            }
            finally { pending = false; save.IsEnabled = true; }
        };
        var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        actions.Children.Add(save);
        actions.Children.Add(Button("Cancel edit", () => { if (messageEditors.Contains(dialog)) dialog.Close(); }));
        dialog.Content = new StackPanel { Margin = new Avalonia.Thickness(16), Spacing = 8, Children = { body, notice, actions } };
        messageEditors.Add(dialog);
        try { await ShowDialog<object?>(dialog); }
        finally { messageEditors.Remove(dialog); }
    }

    void CloseMessageEditors()
    {
        foreach (var dialog in messageEditors.ToArray()) dialog.Close();
    }

    void OpenThread(ChatMessage message, ChatChannel channel, long capturedChannelVersion)
    {
        if (!IsCurrentChannelScope(channel, capturedChannelVersion) ||
            !history.Any(current => current.Id == message.Id && current.ThreadRootId is null)) return;
        CloseMemberPickers();
        CloseMessageEditors();
        SaveDraft();
        viewVersion++;
        threadScopeVersion++;
        loadingEarlierThread = false;
        threadRoot = message;
        threadHistory = [];
        threadMessageVersions.Clear();
        hasEarlierThread = true;
        sendRefused = false;
        composer.Text = DraftForCurrentScope();
        RenderMessages(threadMode: false);
        RenderMessages(threadMode: true);
        _ = LoadHistory(reset: true, threadMode: true);
    }

    string DraftForCurrentScope() => selectedChannel is null ? "" :
        drafts.GetValueOrDefault((selectedChannel.Id, threadRoot?.Id), "");

    void SaveDraft()
    {
        if (selectedChannel is not null)
        {
            var scope = (selectedChannel.Id, threadRoot?.Id);
            var value = composer.Text ?? "";
            if (drafts.GetValueOrDefault(scope) != value)
            {
                drafts[scope] = value;
                draftRevisions[scope] = draftRevisions.GetValueOrDefault(scope) + 1;
            }
        }
    }

    async void LoadEarlier()
    {
        if (!active || !Current() || selectedChannel is null) return;
        var threadMode = threadRoot is not null;
        var channel = selectedChannel;
        var channelVersion = channelScopeVersion;
        var threadVersion = threadScopeVersion;
        var threadId = threadRoot?.Id;
        if (threadMode)
        {
            if (loadingEarlierThread || !hasEarlierThread || threadHistory.Length == 0) return;
            loadingEarlierThread = true;
        }
        else
        {
            if (loadingEarlierMain || !hasEarlierMain || history.Length == 0) return;
            loadingEarlierMain = true;
        }
        try { await LoadHistory(reset: false, threadMode: threadMode); }
        finally
        {
            if (channelVersion == channelScopeVersion && selectedChannel?.Id == channel?.Id &&
                (!threadMode || (threadVersion == threadScopeVersion && threadRoot?.Id == threadId)))
            {
                if (threadMode) loadingEarlierThread = false;
                else loadingEarlierMain = false;
            }
        }
    }

    void Retry()
    {
        if (!active || !Current()) return;
        sendRefused = false;
        if (selectedChannel is null) _ = LoadChannels();
        else
        {
            _ = LoadHistory(reset: true, threadMode: threadRoot is not null, mergeLatest: true);
            _ = LoadMembers();
        }
        StartRealtime();
    }

    async void Send()
    {
        var channel = selectedChannel;
        var body = composer.Text ?? "";
        if (channel is null || string.IsNullOrWhiteSpace(body) || !active || !Current()) return;
        SaveDraft();
        var scope = (channel.Id, threadRoot?.Id);
        if (!sending.Add(scope)) return;
        var revision = draftRevisions.GetValueOrDefault(scope);
        var draft = body;
        try
        {
            var posted = await client.PostChatMessageAsync(channel.Id, body, scope.Item2, lifetime.Token);
            if (draftRevisions.GetValueOrDefault(scope) == revision && drafts.GetValueOrDefault(scope) == draft) drafts[scope] = "";
            if (IsCurrentForScope(channel, scope.Item2))
            {
                composer.Text = DraftForCurrentScope();
                if (scope.Item2 is null)
                {
                    history = history.Append(posted).DistinctBy(m => m.Id).OrderBy(m => m.CreatedAt).ThenBy(m => m.Id, StringComparer.Ordinal).ToArray();
                }
                else
                {
                    threadHistory = threadHistory.Append(posted).DistinctBy(m => m.Id).OrderBy(m => m.CreatedAt).ThenBy(m => m.Id, StringComparer.Ordinal).ToArray();
                }
                RenderMessages(scope.Item2 is not null);
                sendRefused = false;
                status.Text = "Message sent.";
            }
        }
        catch (Exception e)
        {
            if (e is ApiException { Kind: ApiErrorKind.Unauthorized })
                session.ExpireIfCurrent(generation, client);
            else if (IsCurrentForScope(channel, scope.Item2))
            {
                sendRefused = e is ApiException { Status: 403 };
                if (sendRefused) status.Text = "You do not have permission to send messages in this channel.";
                else Handle(e, viewVersion, channel);
            }
        }
        finally { sending.Remove(scope); }
    }

    async void CreateGroup()
    {
        if (!active || !Current()) return;
        var choices = await GetOrganisationMembers();
        if (choices is null || !active || !Current()) return;
        var name = await Prompt("Group name");
        if (string.IsNullOrWhiteSpace(name) || !active || !Current()) return;
        var selectedMembers = await PickMembers(choices);
        if (selectedMembers is null || !active || !Current()) return;
        try
        {
            var actionVersion = viewVersion;
            var group = await client.CreateChatGroupAsync(orgSlug, name, selectedMembers.Select(m => m.Id).ToArray(), lifetime.Token);
            if (!IsCurrent(actionVersion)) return;
            await LoadChannels();
            if (!Current() || !active) return;
            channels.SelectedItem = channelList.FirstOrDefault(c => c.Id == group.Id);
            status.Text = "Group created.";
        }
        catch (Exception e) { Handle(e, viewVersion); }
    }

    async void OpenDm()
    {
        if (!active || !Current()) return;
        var choices = await GetOrganisationMembers();
        if (choices is null || !active || !Current()) return;
        var person = await PickMember(choices.Where(m => m.Id != ownMemberId).ToArray());
        if (person is null || !active || !Current()) return;
        try
        {
            var actionVersion = viewVersion;
            var dm = await client.OpenChatDmAsync(orgSlug, person.Id, lifetime.Token);
            if (!IsCurrent(actionVersion)) return;
            await LoadChannels();
            if (!Current() || !active) return;
            channels.SelectedItem = channelList.FirstOrDefault(c => c.Id == dm.Id);
        }
        catch (Exception e) { Handle(e, viewVersion); }
    }

    async Task<ChatMember[]?> GetOrganisationMembers()
    {
        var channel = channelList.FirstOrDefault(c => c.Kind == "org");
        if (channel is null) { status.Text = "Organisation chat is not available."; return null; }
        var version = viewVersion;
        try
        {
            var loaded = await client.ListChatMembersAsync(channel.Id, lifetime.Token);
            return IsCurrent(version) ? loaded : null;
        }
        catch (Exception error) { Handle(error, version, channel); return null; }
    }

    async void InsertMention()
    {
        if (!active || !Current()) return;
        var channel = selectedChannel;
        if (channel is null) return;
        var channelVersion = channelScopeVersion;
        var threadVersion = threadScopeVersion;
        var threadId = threadRoot?.Id;
        if (!await LoadMembers() || !IsCurrentForScope(channel, threadId) || channelVersion != channelScopeVersion || threadVersion != threadScopeVersion) return;
        var member = await PickMember(members);
        if (member is null || !IsCurrentForScope(channel, threadId) || channelVersion != channelScopeVersion || threadVersion != threadScopeVersion) return;
        var text = composer.Text ?? "";
        composer.Text = text + (text.Length == 0 || char.IsWhiteSpace(text[^1]) ? "" : " ") + "@" + member.Handle + " ";
        composer.Focus();
        composer.CaretIndex = composer.Text.Length;
    }

    void Handle(Exception error, long version, ChatChannel? channel = null)
    {
        if (error is ApiException { Kind: ApiErrorKind.Unauthorized })
        {
            session.ExpireIfCurrent(generation, client);
            return;
        }
        if (!IsCurrent(version, channel)) return;
        if (error is ApiException { Status: 403 or 404 })
        {
            if (channel is null)
            {
                ClearAllChannels();
            }
            else
            {
                channelList = channelList.Where(c => c.Id != channel.Id).ToArray();
                ClearSelectedChannel();
                updatingChannels = true;
                channels.ItemsSource = channelList;
                channels.SelectedItem = null;
                updatingChannels = false;
            }
        }
        status.Text = error is ApiException api ? api.Message : "Chat request failed. Check the connection and retry.";
    }

    void ClearAllChannels()
    {
        ClearSelectedChannel();
        drafts.Clear();
        draftRevisions.Clear();
        channelList = [];
        updatingChannels = true;
        channels.ItemsSource = channelList;
        channels.SelectedItem = null;
        updatingChannels = false;
    }

    void StartRealtime()
    {
        realtimeLifetime?.Cancel();
        realtimeLifetime?.Dispose();
        realtimeLifetime = CancellationTokenSource.CreateLinkedTokenSource(lifetime.Token);
        var version = ++realtimeVersion;
        _ = WatchRealtime(realtimeLifetime.Token, version);
        _ = RevalidatePeriodically(realtimeLifetime.Token);
    }

    async Task RevalidatePeriodically(CancellationToken token)
    {
        while (active && !token.IsCancellationRequested)
        {
            try { await Task.Delay(TimeSpan.FromSeconds(30), token); }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            if (active && Current()) await RefreshChannels();
        }
    }

    async Task WatchRealtime(CancellationToken token, long version)
    {
        while (active && Current() && version == realtimeVersion && !token.IsCancellationRequested)
        {
            try
            {
                await foreach (var change in client.WatchOrgChatChangesAsync(orgId, orgSlug, selectedChannel?.Id, token))
                {
                    if (!active || !Current() || version != realtimeVersion || token.IsCancellationRequested) return;
                    if (change is not null)
                    {
                        await Dispatcher.UIThread.InvokeAsync(() =>
                        {
                            if (!active || version != realtimeVersion || token.IsCancellationRequested) return;
                            _ = RefreshChannels();
                            if (change.ChannelId == selectedChannel?.Id)
                            {
                                _ = LoadHistory(reset: true, mergeLatest: true, change: change);
                                if (threadRoot is not null) _ = LoadHistory(reset: true, threadMode: true, mergeLatest: true, change: change);
                            }
                        });
                    }
                    else await Dispatcher.UIThread.InvokeAsync(async () =>
                    {
                        if (!active || version != realtimeVersion || token.IsCancellationRequested) return;
                        await RefreshChannels();
                        if (selectedChannel is not null)
                        {
                            await LoadHistory(reset: true, mergeLatest: true);
                            if (threadRoot is not null) await LoadHistory(reset: true, threadMode: true, mergeLatest: true);
                            await LoadMembers();
                        }
                    });
                }
            }
            catch (OperationCanceledException) when (token.IsCancellationRequested) { return; }
            catch (Exception error)
            {
                if (!active || !Current() || version != realtimeVersion || token.IsCancellationRequested) return;
                await Dispatcher.UIThread.InvokeAsync(() => Handle(error, viewVersion,
                    error is ApiException { Status: 403 or 404 } ? null : selectedChannel));
                try { await Task.Delay(TimeSpan.FromSeconds(3), token); }
                catch (OperationCanceledException) { return; }
            }
        }
    }

    async Task RefreshChannels()
    {
        var refresh = ++channelListVersion;
        try
        {
            var loaded = await client.ListChatChannelsAsync(orgSlug, lifetime.Token);
            if (!active || !Current() || refresh != channelListVersion) return;
            var retained = loaded.FirstOrDefault(c => c.Id == selectedChannel?.Id);
            if (selectedChannel is not null && retained is null) ClearSelectedChannel();
            channelList = loaded;
            updatingChannels = true;
            channels.ItemsSource = loaded;
            channels.SelectedItem = retained;
            updatingChannels = false;
            await LoadOwnerIdentity();
        }
        catch (Exception error)
        {
            if (active && Current() && refresh == channelListVersion)
                Handle(error, viewVersion, error is ApiException { Status: 403 or 404 } ? null : selectedChannel);
        }
    }

    async Task<string?> Prompt(string title)
    {
        if (!active || !Current()) return null;
        var box = new TextBox { PlaceholderText = title };
        var dialog = new Window { Title = title, Width = 360, Height = 150 };
        var submit = new Button { Content = "Continue" };
        submit.Click += (_, _) => dialog.Close(box.Text);
        dialog.Content = new StackPanel { Margin = new Avalonia.Thickness(16), Spacing = 8, Children = { box, submit } };
        return await ShowDialog<string?>(dialog);
    }

    async Task<ChatMember?> PickMember(ChatMember[] choices)
    {
        if (choices.Length == 0) return null;
        var combo = new ComboBox { ItemsSource = choices, ItemTemplate = new FuncDataTemplate<ChatMember>((m, _) => new TextBlock { Text = m is null ? "" : $"{m.DisplayName} (@{m.Handle}) {m.OrgName}" }) };
        combo.SelectedIndex = 0;
        var dialog = new Window { Title = "Choose member", Width = 380, Height = 150 };
        var submit = new Button { Content = "Select" };
        submit.Click += (_, _) => dialog.Close(combo.SelectedItem as ChatMember);
        dialog.Content = new StackPanel { Margin = new Avalonia.Thickness(16), Spacing = 8, Children = { combo, submit } };
        if (!active || !Current()) return null;
        memberPickers.Add(dialog);
        try { return await ShowDialog<ChatMember?>(dialog); }
        finally { memberPickers.Remove(dialog); }
    }

    async Task<ChatMember[]?> PickMembers(ChatMember[] choices)
    {
        var list = new ListBox { ItemsSource = choices, SelectionMode = SelectionMode.Multiple,
            ItemTemplate = new FuncDataTemplate<ChatMember>((m, _) => new TextBlock { Text = m is null ? "" : $"{m.DisplayName} (@{m.Handle}) {m.OrgName}" }) };
        var dialog = new Window { Title = "Group members", Width = 400, Height = 420 };
        var submit = new Button { Content = "Create group" };
        submit.Click += (_, _) => dialog.Close(list.SelectedItems?.Cast<ChatMember>().ToArray() ?? []);
        dialog.Content = new StackPanel { Margin = new Avalonia.Thickness(16), Spacing = 8, Children = { list, submit } };
        if (!active || !Current()) return null;
        memberPickers.Add(dialog);
        try { return await ShowDialog<ChatMember[]?>(dialog); }
        finally { memberPickers.Remove(dialog); }
    }

    void CloseMemberPickers()
    {
        foreach (var dialog in memberPickers.ToArray()) dialog.Close();
    }

    async Task<T?> ShowDialog<T>(Window dialog)
    {
        var owner = TopLevel.GetTopLevel(this) as Window;
        if (owner is null) return default;
        dialogs.Add(dialog);
        try { return await dialog.ShowDialog<T>(owner); }
        finally { dialogs.Remove(dialog); }
    }

    static Button Button(string label, Action action)
    {
        var button = new Button { Content = label };
        AutomationProperties.SetName(button, label);
        button.Click += (_, _) => action();
        return button;
    }
    static T Named<T>(T control, string name) where T : Control { AutomationProperties.SetName(control, name); return control; }
}
