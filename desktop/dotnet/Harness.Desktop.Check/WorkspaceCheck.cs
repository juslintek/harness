using System.Diagnostics;
using System.Reflection;
using System.Text.Json;
using System.Threading.Channels;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Input;
using Avalonia.Headless;
using Avalonia.Threading;
using Avalonia.VisualTree;
using Harness.Core;
using Harness.Desktop;

static class WorkspaceCheck
{
    static readonly TimeSpan FallbackTimeout = TimeSpan.FromSeconds(45);

    public static void Run()
    {
        using var fixture = WorkspaceFixture.Start();
        var originalInner = new InvalidOperationException("constructor compatibility");
        var compatibleApiException = new ApiException(ApiErrorKind.Transport, "test", null, null, originalInner);
        Expect(ReferenceEquals(compatibleApiException.InnerException, originalInner),
            "the original fifth ApiException constructor argument no longer sets InnerException");
        Console.WriteLine("WORKSPACE fixture ready");
        using (var probe = new ApiClient($"http://localhost:{fixture.Ready.Port}"))
            Expect(Task.Run(() => probe.HealthAsync()).GetAwaiter().GetResult().Ok, "private fixture health endpoint did not respond");
        using var loopback = new HttpClient(new HttpClientHandler { UseProxy = false });
        var browserOpens = 0;
        Task<HttpResponseMessage>? returnRequest = null;
        Func<Uri, CancellationToken, Task> openApprovalBrowser = (uri, token) =>
        {
            if (++browserOpens == 1) return Task.CompletedTask;
            var requestId = uri.Fragment.Split('/').Last();
            var callback = fixture.ApproveDesktopStepUp(requestId, grantee: true);
            returnRequest = loopback.GetAsync(callback, token);
            return Task.CompletedTask;
        };
        var window = (MainWindow)(Activator.CreateInstance(typeof(MainWindow), BindingFlags.Instance | BindingFlags.NonPublic,
            binder: null, args: [openApprovalBrowser], culture: null) ?? throw new Exception("could not create approval check window"));
        window.Show();
        try
        {
            Find<TextBox>(window, "Server address").Text = $"http://localhost:{fixture.Ready.Port}";
            Click(window, "Connect");
            try { Wait(() => FindOrNull<TextBlock>(window, "Connected server") is not null, "fixture server did not connect"); }
            catch (TimeoutException error)
            {
                var failedSession = Session(window);
                throw new TimeoutException($"{error.Message}; phase={failedSession.Phase}; origin={failedSession.Origin}; error={failedSession.ErrorMessage}", error);
            }
            Console.WriteLine("WORKSPACE connected");
            SignIn(window, fixture, fixture.Ready.GranteeEmail);
            Console.WriteLine("WORKSPACE grantee signed in");
            var session = Session(window);
            var orgControl = Find<ComboBox>(window, "Organisation");
            Wait(() => orgControl.Items.OfType<OrgView>().Any(org => org.Slug == fixture.Ready.GranteeSlug),
                "the signed-in organisation list did not load");
            Expect(orgControl.Focus() && orgControl.IsFocused, "the organisation picker could not receive native keyboard focus");
            SetSessionError(Session(window), "same-view notification");
            Dispatcher.UIThread.RunJobs();
            Expect(ReferenceEquals(orgControl, Find<ComboBox>(window, "Organisation")) && orgControl.IsFocused,
                "a same-view session notification replaced the focused workspace control");
            SetSessionError(Session(window), null);
            Dispatcher.UIThread.RunJobs();
            fixture.Send("malform-next-org-list");
            var malformedDecoded = false;
            try { Task.Run(() => session.Client!.ListOrgsAsync()).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Kind == ApiErrorKind.Decoding) { malformedDecoded = true; }
            Expect(malformedDecoded, "malformed workspace JSON did not surface as a decoding error");
            var granteeMe = Task.Run(() => session.Client!.MeAsync()).GetAwaiter().GetResult();
            Expect(granteeMe.Session.Method == "email" && granteeMe.User.Email == fixture.Ready.GranteeEmail,
                "native sign-in did not create the expected grantee email session");

            fixture.Send("hold-next-task-detail-response");
            fixture.WaitFor("armed-task-detail-response");
            fixture.Send("owner-edit-task", fixture.Ready.OwnerTaskId, fixture.Ready.OwnerTaskTitle);
            Expect(fixture.WaitFor("owner-edit-result").GetProperty("status").GetInt32() == 200,
                "the peer edit was blocked by the native task detail hold");
            var heldNativeRead = Task.Run(() => session.Client!.GetTaskDetailAsync(fixture.Ready.OwnerTaskId));
            var heldNativeResponse = fixture.WaitForPumping("held-task-detail-response",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}");
            Expect(heldNativeResponse.GetProperty("status").GetInt32() == 200 && !heldNativeRead.IsCompleted,
                "the authenticated native task detail did not remain held until release");
            fixture.Send("release-task-detail-response", heldNativeResponse.GetProperty("requestId").GetInt32());
            Expect(heldNativeRead.GetAwaiter().GetResult().Task.Title == fixture.Ready.OwnerTaskTitle,
                "releasing the native task detail did not return the task");

            var organisations = Find<ComboBox>(window, "Organisation");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            Console.WriteLine("WORKSPACE grantee org selected");
            var projects = Find<ComboBox>(window, "Project");
            Wait(() => ProjectItems(projects).Length == 2, "grantee projects did not include both the granted and owned project");
            var ownerProject = ProjectItems(projects).Single(project => project.Id == fixture.Ready.OwnerProjectId);
            var granteeProject = ProjectItems(projects).Single(project => project.Id == fixture.Ready.GranteeProjectId);
            Expect(ownerProject.OrgId != granteeProject.OrgId, "the fixture did not grant a project from a different owner org");

            SelectProject(projects, ownerProject.Id);
            Console.WriteLine("WORKSPACE project selected");
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null, "granted project task did not load");
            var parentRow = FindTask(window, fixture.Ready.OwnerTaskTitle)!;
            FindListContaining(window, fixture.Ready.OwnerTaskTitle).SelectedItem = parentRow;
            Wait(() => Inspector(window).Text?.Contains(fixture.Ready.OwnerTaskTitle, StringComparison.Ordinal) == true,
                "the native task inspector did not open the selected task");
            var initialDetails = Inspector(window).Text ?? "";
            Expect(initialDetails.Contains("Task detail from the TS backend.", StringComparison.Ordinal), "task description was not shown");
            Expect(initialDetails.Contains($"#{fixture.Ready.BlockerTaskNumber} Seeded blocker", StringComparison.Ordinal), "task blocker number was not shown");
            Expect(initialDetails.Contains($"#{fixture.Ready.SubtaskNumber} Seeded subtask", StringComparison.Ordinal), "task subtask number was not shown");
            Expect(initialDetails.Contains("Fixture comment visible", StringComparison.Ordinal), "task comment was not shown");
            Wait(() => !String.Equals(Inspector(window).Text, "Loading task details…", StringComparison.Ordinal),
                "the initial task detail refresh did not settle");
            Console.WriteLine("WORKSPACE task inspected");

            var api = session.Client!;
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null,
                "the native chat channel picker did not appear for the selected organisation");
            Wait(() => Find<ComboBox>(window, "Chat channel").Items.OfType<ChatChannel>().Any(),
                "the native chat channel picker did not load backend channels");
            var chatWorkspace = Task.Run(() => api.GetWorkspaceAsync(fixture.Ready.GranteeSlug)).GetAwaiter().GetResult();
            var chatOrg = chatWorkspace.Org;
            var chatChannels = Task.Run(() => api.ListChatChannelsAsync(chatWorkspace.Org.Slug)).GetAwaiter().GetResult();
            var orgChannel = chatChannels.Single(channel => channel.Kind == "org");
            var sharedProjectChannel = chatChannels.Single(channel => channel.ProjectId == fixture.Ready.OwnerProjectId);
            var candidates = Task.Run(() => api.ListChatMembersAsync(orgChannel.Id)).GetAwaiter().GetResult();
            Expect(candidates.Length > 0, "chat did not return valid member candidates");
            var chatMarker = $"native-chat-{Guid.NewGuid():N}";
            var projectMessage = Task.Run(() => api.PostChatMessageAsync(sharedProjectChannel.Id, $"{chatMarker}-project")).GetAwaiter().GetResult();
            var nativeChannels = Find<ComboBox>(window, "Chat channel");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id, "the native chat channel did not finish loading");
            var nativeComposer = Find<TextBox>(window, "Message composer");
            var nativeChatView = window.GetVisualDescendants().OfType<ChatView>().Single();
            var messageEditors = (HashSet<Window>)typeof(ChatView).GetField("messageEditors", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            Button EditButton(string messageId) => window.GetVisualDescendants().OfType<Button>()
                .Single(button => AutomationProperties.GetAutomationId(button) == $"Edit message {messageId}");
            ChatMessage ReadEditedMessage(ChatMessage original) => Task.Run(() => api.ListChatMessagesAsync(original.ChannelId,
                threadRootId: original.ThreadRootId, limit: 200)).GetAwaiter().GetResult().Single(message => message.Id == original.Id);
            var unicodeChatBody = string.Concat(Enumerable.Repeat("🙂", 5000));
            var editableRoot = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, unicodeChatBody)).GetAwaiter().GetResult();
            Click(window, "Retry chat");
            Wait(() => ContainsText(window, editableRoot.Body), "the own-authored edit root did not load");
            EditButton(editableRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the native root editor did not open");
            var editDialog = messageEditors.Single();
            Expect(Find<TextBox>(editDialog, "Edit message body").Text == unicodeChatBody,
                "the native editor truncated its prepopulated Unicode body");
            Find<TextBox>(editDialog, "Edit message body").Text = "Canceled root edit";
            var detachedCanceledSave = Find<Button>(editDialog, "Save message");
            Click(editDialog, "Cancel edit");
            Wait(() => messageEditors.Count == 0, "canceling the native editor did not dismiss it");
            detachedCanceledSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(ReadEditedMessage(editableRoot).Body == unicodeChatBody && ReadEditedMessage(editableRoot).EditedAt is null,
                "canceling an edit or clicking its detached Save wrote a message");
            EditButton(editableRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the root editor did not reopen");
            editDialog = messageEditors.Single();
            var rootEditedBody = $"{chatMarker}-edited-root";
            Find<TextBox>(editDialog, "Edit message body").Text = rootEditedBody;
            Click(editDialog, "Save message");
            Wait(() => messageEditors.Count == 0 && ContainsText(window, rootEditedBody), "the native root edit did not render or dismiss");
            var editedRoot = ReadEditedMessage(editableRoot);
            Expect(editedRoot.Body == rootEditedBody && editedRoot.EditedAt is not null && editedRoot.CreatedAt == editableRoot.CreatedAt &&
                editedRoot.ThreadRootId is null && editedRoot.AuthorId == editableRoot.AuthorId,
                "the native root edit changed its author, identity, creation date, or thread");
            fixture.Send("hold-next-workspace-response");
            fixture.WaitFor("armed-workspace-response");
            var addedAuthorLookup = api.GetWorkspaceAsync(fixture.Ready.SecondarySlug);
            fixture.WaitForPumping("held-workspace-response", response =>
                response.GetProperty("path").GetString() == $"/api/orgs/{fixture.Ready.SecondarySlug}");
            EditButton(editableRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the workspace-author editor did not open while another identity lookup was held");
            var retainedAuthorDialog = messageEditors.Single();
            var retainedAuthorDraft = $"{chatMarker}-draft-during-author-lookup";
            Find<TextBox>(retainedAuthorDialog, "Edit message body").Text = retainedAuthorDraft;
            fixture.Send("release-workspace-response");
            fixture.WaitFor("released-workspace-response");
            PumpUntilCompleted(addedAuthorLookup);
            var addedAuthorWorkspace = addedAuthorLookup.GetAwaiter().GetResult();
            Expect(addedAuthorWorkspace.Me.UserId == session.CurrentUser!.Id && addedAuthorWorkspace.Me.Id != editableRoot.AuthorId,
                "the held author lookup did not confirm a distinct member ID for the current user");
            var setOwnerIdentity = typeof(ChatView).GetMethod("SetOwnerIdentity", BindingFlags.Instance | BindingFlags.NonPublic)!;
            setOwnerIdentity.Invoke(nativeChatView, [addedAuthorWorkspace.Me.Id]);
            Expect(messageEditors.Contains(retainedAuthorDialog) && retainedAuthorDialog.IsVisible &&
                Find<TextBox>(retainedAuthorDialog, "Edit message body").Text == retainedAuthorDraft,
                "adding a confirmed author identity dismissed an existing workspace-author editor or discarded its draft");
            setOwnerIdentity.Invoke(nativeChatView, [null]);
            Wait(() => messageEditors.Count == 0, "removing the added author identity did not dismiss its existing editor");
            Expect(ReadEditedMessage(editableRoot).Body == rootEditedBody && ReadEditedMessage(editableRoot).EditedAt == editedRoot.EditedAt,
                "the held author lookup or editor dismissal wrote the retained workspace-author draft");
            var editableReply = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-edit-reply", editableRoot.Id)).GetAwaiter().GetResult();
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == rootEditedBody))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal))
                .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, editableReply.Body), "the own-authored reply did not render for editing");
            EditButton(editableRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the root edit action stopped working while its thread was open");
            Expect(Find<TextBox>(messageEditors.Single(), "Edit message body").Text == rootEditedBody,
                "the root editor opened stale text while its thread was active");
            Click(messageEditors.Single(), "Cancel edit");
            Wait(() => messageEditors.Count == 0, "the root editor did not close in thread scope");
            EditButton(editableRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the root editor did not reopen in thread scope");
            editDialog = messageEditors.Single();
            rootEditedBody += "-thread";
            Find<TextBox>(editDialog, "Edit message body").Text = rootEditedBody;
            Click(editDialog, "Save message");
            Wait(() => messageEditors.Count == 0 && ContainsText(window, rootEditedBody) && ContainsText(window, $"Thread: {rootEditedBody}"),
                "editing a root in thread scope did not update both the main pane and thread heading");
            editedRoot = ReadEditedMessage(editableRoot);
            fixture.SendChatReply(orgChannel.Id, editableRoot.Id, $"{chatMarker}-peer-reply-edit-denied");
            var peerReplyForEdit = fixture.WaitFor("chat-peer-posted");
            var peerReplyForEditId = peerReplyForEdit.GetProperty("id").GetString()!;
            Wait(() => ContainsText(window, $"{chatMarker}-peer-reply-edit-denied"), "the peer reply did not render for edit authorization");
            Expect(!window.GetVisualDescendants().OfType<Button>().Any(button => AutomationProperties.GetAutomationId(button) == $"Edit message {peerReplyForEditId}"),
                "the native chat exposed an edit action for another author's reply");
            EditButton(editableReply.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the reply editor did not open");
            editDialog = messageEditors.Single();
            Find<TextBox>(editDialog, "Edit message body").Text = "Canceled reply edit";
            Click(editDialog, "Cancel edit");
            Wait(() => messageEditors.Count == 0, "canceling a reply edit did not dismiss it");
            Expect(ReadEditedMessage(editableReply).Body == editableReply.Body && ReadEditedMessage(editableReply).EditedAt is null,
                "canceling a native reply edit wrote a message");
            EditButton(editableReply.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the reply editor did not reopen");
            editDialog = messageEditors.Single();
            var replyEditedBody = $"{chatMarker}-edited-reply";
            Find<TextBox>(editDialog, "Edit message body").Text = replyEditedBody;
            Click(editDialog, "Save message");
            Wait(() => messageEditors.Count == 0 && ContainsText(window, replyEditedBody), "the native reply edit did not render");
            var editedReply = ReadEditedMessage(editableReply);
            Expect(editedReply.Body == replyEditedBody && editedReply.ThreadRootId == editableRoot.Id && editedReply.EditedAt is not null &&
                editedReply.CreatedAt == editableReply.CreatedAt && editedReply.AuthorId == editableReply.AuthorId,
                "the native reply edit changed its original identity, author, or thread");
            var detachedThreadEdit = EditButton(editableReply.Id);
            detachedThreadEdit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the reply editor did not open before closing its thread");
            var detachedThreadSave = Find<Button>(messageEditors.Single(), "Save message");
            Click(window, "Close thread");
            Wait(() => messageEditors.Count == 0, "closing a thread retained its reply editor");
            detachedThreadEdit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            detachedThreadSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(messageEditors.Count == 0 && ReadEditedMessage(editableReply).Body == replyEditedBody && ReadEditedMessage(editableReply).EditedAt == editedReply.EditedAt,
                "detached thread controls reopened or saved after closing the thread");
            var detachedChannelEdit = EditButton(editableRoot.Id);
            detachedChannelEdit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the root editor did not open before switching channels");
            Find<TextBox>(messageEditors.Single(), "Edit message body").Text = "Stale channel edit";
            var detachedChannelSave = Find<Button>(messageEditors.Single(), "Save message");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => messageEditors.Count == 0 && ContainsText(window, projectMessage.Body), "switching channels retained an old editor");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => ContainsText(window, rootEditedBody), "the root did not return after switching channels");
            detachedChannelEdit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            detachedChannelSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(messageEditors.Count == 0 && ReadEditedMessage(editableRoot).Body == rootEditedBody && ReadEditedMessage(editableRoot).EditedAt == editedRoot.EditedAt,
                "detached edit controls survived a channel A-to-B-to-A switch");
            fixture.SendChatPost(orgChannel.Id, $"{chatMarker}-peer-edit-denied");
            var editPeerPost = fixture.WaitFor("chat-peer-posted");
            var editPeerId = editPeerPost.GetProperty("id").GetString()!;
            Click(window, "Retry chat");
            Wait(() => ContainsText(window, $"{chatMarker}-peer-edit-denied"), "the peer message did not load for edit authorization");
            Expect(!window.GetVisualDescendants().OfType<Button>().Any(button => AutomationProperties.GetAutomationId(button) == $"Edit message {editPeerId}"),
                "the native chat exposed an edit action for another author");
            var peerEditDenied = false;
            try { Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, editPeerId, "Unauthorized peer edit")).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Status == 403) { peerEditDenied = true; }
            Expect(peerEditDenied, "the backend allowed a native client to edit another author's message");
            Console.WriteLine("WORKSPACE root/reply edits, Unicode cancellation, peer denial and detached scope controls passed");
            Click(window, "Account");
            Expect(Find<Button>(window, "Verify identity in browser").IsEnabled, "the authenticated account did not offer browser verification");
            Wait(() => !(bool)typeof(ChatView).GetField("active", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!,
                "the native chat stayed active after leaving Workspace for Account");
            fixture.SeedChatHistory(orgChannel.Id, 51, 51, chatWorkspace.Me.Id);
            var seededChat = fixture.WaitFor("chat-history-seeded");
            var accountBoardPost = $"{chatMarker}-account-board";
            fixture.SendChatPost(orgChannel.Id, accountBoardPost);
            var accountPost = fixture.WaitFor("chat-peer-posted");
            Expect(accountPost.GetProperty("status").GetInt32() == 201,
                "the fixture peer could not post to the organisation channel while Account was open");
            Click(window, "Workspace");
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null,
                "returning to Workspace did not remount its existing Chat view");
            Wait(() => (bool)typeof(ChatView).GetField("active", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)! &&
                ContainsText(window, accountBoardPost) && FindTask(window, fixture.Ready.OwnerTaskTitle) is not null,
                "returning with a board loaded did not reactivate Chat and load the message posted while Account was open");

            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.", "the native project history did not clear the seeded org page");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id, "the seeded org history did not reload");
            var seededRootIds = seededChat.GetProperty("rootIds").EnumerateArray().Select(id => id.GetString()!).ToArray();
            var seededReplyIds = seededChat.GetProperty("replyIds").EnumerateArray().Select(id => id.GetString()!).ToArray();
            var expectedRootIds = Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id, limit: 200)).GetAwaiter().GetResult()
                .Where(message => message.ThreadRootId is null).Select(message => message.Id).ToHashSet(StringComparer.Ordinal);
            var nativeHistoryField = typeof(ChatView).GetField("history", BindingFlags.Instance | BindingFlags.NonPublic)!;
            var nativeThreadHistoryField = typeof(ChatView).GetField("threadHistory", BindingFlags.Instance | BindingFlags.NonPublic)!;
            var loadedNativeRoots = (ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!;
            Expect(loadedNativeRoots.Length == 50 && seededRootIds.All(expectedRootIds.Contains),
                $"the first native history page was not bounded to 50 roots; loaded={loadedNativeRoots.Length}, expected={expectedRootIds.Count}");
            Click(window, "Earlier");
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Length == expectedRootIds.Count,
                "the native main pane did not append its earlier page from the oldest loaded root");
            loadedNativeRoots = (ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!;
            Expect(loadedNativeRoots.Select(message => message.Id).Distinct(StringComparer.Ordinal).Count() == expectedRootIds.Count &&
                expectedRootIds.SetEquals(loadedNativeRoots.Select(message => message.Id)),
                "native main history paging duplicated or omitted a root across tied timestamps");
            Click(window, "Retry chat");
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Length == expectedRootIds.Count &&
                Find<TextBlock>(window, "Chat status").Text == "Messages loaded.",
                "retrying the current channel discarded its already loaded older page");

            var seededThreadRootId = seededRootIds[^1];
            var seededThreadRoot = Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id, limit: 200)).GetAwaiter().GetResult()
                .Single(message => message.Id == seededThreadRootId);
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == seededThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 50,
                "the native selected thread did not load its first 50 replies");
            fixture.Send("hold-next-chat-history-response");
            fixture.WaitFor("armed-chat-history-response");
            Click(window, "Earlier");
            var heldEarlierThread = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.Contains($"thread={seededThreadRootId}", StringComparison.Ordinal));
            var realtimeReply = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-paging-nudge", seededThreadRootId))
                .GetAwaiter().GetResult();
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Any(message => message.Id == realtimeReply.Id),
                "the realtime thread refresh did not show a new reply while an earlier-page response was held");
            fixture.Send("release-chat-history-response", heldEarlierThread.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldEarlierThread.GetProperty("requestId").GetInt32());
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == seededReplyIds.Length + 1,
                "the held earlier thread page was lost when realtime refreshed the same pane");
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == seededThreadRootId).ReplyCount == seededReplyIds.Length + 1,
                "the realtime root history did not refresh the reply count while its thread was open");
            var refreshedRoot = ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == seededThreadRootId);
            Expect(refreshedRoot.ReplyCount == seededReplyIds.Length + 1,
                $"the main history kept a stale thread reply count; actual={refreshedRoot.ReplyCount}");
            Click(window, "Retry chat");
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == seededReplyIds.Length + 1 &&
                Find<TextBlock>(window, "Chat status").Text == "Messages loaded.",
                "retrying the current thread discarded its already loaded older page");
            var oldestReplyId = seededReplyIds.Min(StringComparer.Ordinal)!;
            var oldestRootId = seededRootIds.Min(StringComparer.Ordinal)!;
            nativeComposer.Text = "Keep this draft";
            Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, oldestReplyId, "Updated older reply")).GetAwaiter().GetResult();
            Wait(() => ContainsText(window, "Updated older reply"), "a realtime edit missed a loaded reply outside the latest page");
            Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, oldestRootId, "Updated older root")).GetAwaiter().GetResult();
            Wait(() => ContainsText(window, "Updated older root"), "a realtime edit missed a loaded root outside the latest page");
            seededThreadRoot = Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, seededThreadRootId, "Updated thread title")).GetAwaiter().GetResult();
            Wait(() => ContainsText(window, $"Thread: {seededThreadRoot.Body}"), "the open thread kept its old title");
            Expect(nativeComposer.Text == "Keep this draft", "a remote edit discarded the thread draft");
            Click(window, "Account");
            Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, oldestReplyId, "Reply edited while inactive")).GetAwaiter().GetResult();
            Task.Run(() => api.EditChatMessageAsync(orgChannel.Id, oldestRootId, "Root edited while inactive")).GetAwaiter().GetResult();
            Click(window, "Workspace");
            Wait(() => ContainsText(window, "Reply edited while inactive") && ContainsText(window, "Root edited while inactive"),
                "returning to Workspace missed edits outside the latest pages");
            Expect(nativeComposer.Text == "Keep this draft", "reactivation discarded the thread draft");
            nativeComposer.Text = "";
            Click(window, "Close thread");
            Find<Button>(window, $"Reply ({seededReplyIds.Length + 1})");

            var retainedOrgReply = window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == seededThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal));
            fixture.HoldNextChatHistoryResponse(sharedProjectChannel.Id);
            fixture.WaitFor("armed-chat-history-response");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            var heldInitialMain = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.StartsWith($"/api/channels/{sharedProjectChannel.Id}/messages", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("before=", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("thread=", StringComparison.Ordinal));
            Expect(((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Length == 0 && !ContainsText(window, seededThreadRoot.Body),
                "the previous channel rows stayed visible while the next channel history was held");
            retainedOrgReply.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView) is null &&
                ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 0,
                "a retained reply action from the previous channel installed a cross-channel thread");

            var firstPeerReply = $"{chatMarker}-late-main-reply";
            fixture.SendChatReply(sharedProjectChannel.Id, projectMessage.Id, firstPeerReply);
            var firstPeerReplyReceipt = fixture.WaitForPumping("chat-peer-posted", message =>
                message.GetProperty("body").GetString() == firstPeerReply);
            Expect(firstPeerReplyReceipt.GetProperty("status").GetInt32() == 201,
                "the peer reply for the held initial main history was not accepted");
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).SingleOrDefault(message => message.Id == projectMessage.Id)?.ReplyCount == 1,
                "the realtime main refresh did not update the project root reply count while the initial history was held");
            var selfDuringHeldHistory = $"{chatMarker}-late-main-self";
            nativeComposer.Text = selfDuringHeldHistory;
            Click(window, "Send");
            var selfDuringHeldHistoryReceipt = fixture.WaitForPumping("chat-post-served", message =>
                message.GetProperty("body").GetString() == selfDuringHeldHistory &&
                message.GetProperty("channelId").GetString() == sharedProjectChannel.Id);
            Expect(selfDuringHeldHistoryReceipt.GetProperty("status").GetInt32() == 201,
                "the self message sent while initial history was held was not accepted");
            Wait(() => nativeComposer.Text == "" &&
                ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Any(message => message.Body == selfDuringHeldHistory),
                "the accepted self message did not finish its draft while initial history was held");
            fixture.Send("release-chat-history-response", heldInitialMain.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldInitialMain.GetProperty("requestId").GetInt32());
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Any(message => message.Id == projectMessage.Id) &&
                ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Any(message => message.Body == selfDuringHeldHistory) &&
                ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == projectMessage.Id).ReplyCount == 1 &&
                nativeComposer.Text == "",
                "the late initial main snapshot removed newer rows, regressed replyCount, or restored the sent draft");

            var projectRootReply = window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == projectMessage.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal));
            fixture.HoldNextChatHistoryResponse(sharedProjectChannel.Id);
            fixture.WaitFor("armed-chat-history-response");
            projectRootReply.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var heldInitialThread = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.Contains($"thread={projectMessage.Id}", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("before=", StringComparison.Ordinal));
            var secondPeerReply = $"{chatMarker}-late-thread-reply";
            fixture.SendChatReply(sharedProjectChannel.Id, projectMessage.Id, secondPeerReply);
            var secondPeerReplyReceipt = fixture.WaitForPumping("chat-peer-posted", message =>
                message.GetProperty("body").GetString() == secondPeerReply);
            Expect(secondPeerReplyReceipt.GetProperty("status").GetInt32() == 201,
                "the peer reply for the held initial thread history was not accepted");
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Any(message => message.Body == secondPeerReply) &&
                ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == projectMessage.Id).ReplyCount == 2,
                "the realtime thread refresh did not show the new reply and root count while initial thread history was held");
            fixture.Send("release-chat-history-response", heldInitialThread.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldInitialThread.GetProperty("requestId").GetInt32());
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Any(message => message.Body == secondPeerReply) &&
                ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == projectMessage.Id).ReplyCount == 2,
                "the late initial thread snapshot removed the new reply or regressed its root reply count");
            Click(window, "Close thread");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id,
                "the original channel did not reload after the held history checks");
            retainedOrgReply.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView) is null,
                "an A reply callback captured before A→B→A opened a stale thread after returning to A");

            var currentOrgReply = window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == seededThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal));
            currentOrgReply.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 50,
                "the current channel Reply action stopped working after the cross-channel scope change");
            var previousThreadRoot = seededThreadRoot;
            var nextThreadRootId = seededRootIds[^2];
            var nextThreadRoot = ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == nextThreadRootId);
            var threadPane = (StackPanel)typeof(ChatView).GetField("thread", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            fixture.Send("hold-next-chat-history-response");
            fixture.WaitFor("armed-chat-history-response");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == nextThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var heldThreadSwitch = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.Contains($"thread={nextThreadRootId}", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("before=", StringComparison.Ordinal));
            Expect(!threadPane.Children.OfType<TextBlock>().Any(text => text.Text == $"Thread: {previousThreadRoot.Body}"),
                "the previous thread remained visible while the newly selected thread history was held");
            fixture.Send("release-chat-history-response", heldThreadSwitch.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldThreadSwitch.GetProperty("requestId").GetInt32());
            Wait(() => ((ChatMessage?)typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView))?.Id == nextThreadRootId &&
                ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == nextThreadRoot.ReplyCount,
                "the new thread did not load after clearing the previous thread pane");
            Click(window, "Close thread");

            fixture.SeedChatHistory(orgChannel.Id, 1, 100);
            var staleThreadRootId = fixture.WaitFor("chat-history-seeded").GetProperty("rootIds").EnumerateArray().Single().GetString()!;
            fixture.SeedChatHistory(orgChannel.Id, 1, 100);
            var currentThreadRootId = fixture.WaitFor("chat-history-seeded").GetProperty("rootIds").EnumerateArray().Single().GetString()!;
            Click(window, "Retry chat");
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Any(message => message.Id == currentThreadRootId),
                "the newly seeded thread roots were not refreshed into the native main pane");
            var heldStaleThreadPage = default(JsonElement);
            foreach (var rootId in new[] { staleThreadRootId, currentThreadRootId })
            {
                var rootMessage = ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == rootId);
                window.GetVisualDescendants().OfType<StackPanel>()
                    .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == rootMessage.Body))
                    .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 50,
                    $"the thread {rootId} did not load its first history page");
                if (rootId == staleThreadRootId)
                {
                    fixture.Send("fail-next-chat-history-response");
                    fixture.WaitFor("chat-history-failure-armed");
                    fixture.Send("hold-next-chat-history-response");
                    fixture.WaitFor("armed-chat-history-response");
                    Click(window, "Earlier");
                    heldStaleThreadPage = fixture.WaitForPumping("held-chat-history-response", message =>
                        message.GetProperty("path").GetString()!.Contains($"thread={staleThreadRootId}", StringComparison.Ordinal));
                    Expect(heldStaleThreadPage.GetProperty("status").GetInt32() == 404,
                        "the stale thread fixture did not hold the expected 404 response");
                    Click(window, "Close thread");
                }
                else
                {
                    fixture.Send("hold-next-chat-history-response");
                    fixture.WaitFor("armed-chat-history-response");
                    Click(window, "Earlier");
                    var heldCurrentThreadPage = fixture.WaitForPumping("held-chat-history-response", message =>
                        message.GetProperty("path").GetString()!.Contains($"thread={currentThreadRootId}", StringComparison.Ordinal));
                    fixture.Send("release-chat-history-response", heldStaleThreadPage.GetProperty("requestId").GetInt32());
                    fixture.WaitForPumping("released-chat-history-response", message =>
                        message.GetProperty("requestId").GetInt32() == heldStaleThreadPage.GetProperty("requestId").GetInt32());
                    Expect(((ChatMessage?)typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView))?.Id == currentThreadRootId &&
                        (bool)typeof(ChatView).GetField("loadingEarlierThread", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!,
                        "a stale 404 from an earlier thread cleared the current thread or its in-flight earlier-page state");
                    fixture.Send("release-chat-history-response", heldCurrentThreadPage.GetProperty("requestId").GetInt32());
                    fixture.WaitForPumping("released-chat-history-response", message =>
                        message.GetProperty("requestId").GetInt32() == heldCurrentThreadPage.GetProperty("requestId").GetInt32());
                    Wait(() => ((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 100,
                        "the current thread earlier page did not complete after the stale response");
                    Click(window, "Close thread");
                }
            }

            var otherThreadRootId = seededRootIds[^2];
            var otherThreadRoot = ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Single(message => message.Id == otherThreadRootId);
            fixture.Send("hold-next-chat-history-response");
            fixture.WaitFor("armed-chat-history-response");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == otherThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            var heldOldThread = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.Contains($"thread={otherThreadRootId}", StringComparison.Ordinal));
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == sharedProjectChannel.Id, "the native channel did not change while an old thread response was held");
            fixture.Send("release-chat-history-response", heldOldThread.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldOldThread.GetProperty("requestId").GetInt32());
            Expect(((ChatMessage[])nativeThreadHistoryField.GetValue(nativeChatView)!).Length == 0 &&
                ((nativeChannels.SelectedItem as ChatChannel)?.Id == sharedProjectChannel.Id),
                "a stale thread response from the previous channel changed the selected native scope");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.", "the org channel did not reload after the stale thread check");

            var reactivatedThreadRoot = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-reactivated-thread-root"))
                .GetAwaiter().GetResult();
            Wait(() => ContainsText(window, reactivatedThreadRoot.Body), "the native chat did not render the thread root");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == reactivatedThreadRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, $"Thread: {reactivatedThreadRoot.Body}"), "the native thread pane did not open before deactivation");
            Click(window, "Account");
            var reactivatedReplyBody = $"{chatMarker}-thread-reply";
            fixture.SendChatReply(orgChannel.Id, reactivatedThreadRoot.Id, reactivatedReplyBody);
            accountPost = fixture.WaitFor("chat-peer-posted");
            Expect(accountPost.GetProperty("status").GetInt32() == 201,
                "the fixture peer could not add a reply while the selected thread was inactive");
            Click(window, "Workspace");
            Wait(() => ContainsText(window, reactivatedReplyBody),
                "returning to Workspace did not refresh the retained thread after Account was open");
            Click(window, "Close thread");
            Expect(typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView) is null &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id,
                "the reactivation check did not leave the original channel in parent-history mode");
            Console.WriteLine("WORKSPACE chat activation with board and retained thread passed");

            projects = Find<ComboBox>(window, "Project");
            projects.SelectedItem = null;
            Wait(() => window.GetVisualDescendants().OfType<BoardView>().SingleOrDefault() is null,
                "the board did not close before the no-board Chat activation check");
            Click(window, "Account");
            var accountNoBoardPost = $"{chatMarker}-account-no-board";
            fixture.SendChatPost(orgChannel.Id, accountNoBoardPost);
            accountPost = fixture.WaitFor("chat-peer-posted");
            Expect(accountPost.GetProperty("status").GetInt32() == 201,
                "the fixture peer could not post while Workspace had no board");
            Click(window, "Workspace");
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null &&
                ContainsText(window, accountNoBoardPost),
                "returning without a board did not reactivate Chat and load the message posted while Account was open");
            Console.WriteLine("WORKSPACE chat activation without board passed");
            projects = Find<ComboBox>(window, "Project");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the board did not recover after the no-board Chat activation check");
            nativeChannels = Find<ComboBox>(window, "Chat channel");
            nativeComposer = Find<TextBox>(window, "Message composer");
            nativeComposer.Text = "shift";
            Expect(nativeComposer.Focus() && nativeComposer.IsFocused, "the native chat composer could not receive keyboard focus");
            Expect(nativeComposer.Text == "shift", "the native chat composer did not retain typed text");
            HeadlessWindowExtensions.KeyPress(window, Key.Enter, RawInputModifiers.Shift, PhysicalKey.Enter, null);
            HeadlessWindowExtensions.KeyRelease(window, Key.Enter, RawInputModifiers.Shift, PhysicalKey.Enter, null);
            Expect(nativeComposer.Text?.Contains('\n') == true || nativeComposer.Text?.Contains('\r') == true,
                $"Shift+Enter did not insert a newline in the native composer: text={nativeComposer.Text?.Replace("\r", "<CR>").Replace("\n", "<LF>")}, status={Find<TextBlock>(window, "Chat status").Text}, selected={(nativeChannels.SelectedItem as ChatChannel)?.Id}");
            nativeComposer.Text = $"{chatMarker}-keyboard";
            HeadlessWindowExtensions.KeyPress(window, Key.Enter, RawInputModifiers.None, PhysicalKey.Enter, null);
            HeadlessWindowExtensions.KeyRelease(window, Key.Enter, RawInputModifiers.None, PhysicalKey.Enter, null);
            using var keyboardDeadline = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            Task<ChatMessage[]>? keyboardHistory = null;
            Wait(() =>
            {
                keyboardHistory ??= api.ListChatMessagesAsync(orgChannel.Id, ct: keyboardDeadline.Token);
                if (!keyboardHistory.IsCompleted) return false;
                var count = keyboardHistory.GetAwaiter().GetResult().Count(message => message.Body == $"{chatMarker}-keyboard");
                Expect(count <= 1, "Enter posted more than once through the native composer");
                keyboardHistory = null;
                return count == 1 && string.IsNullOrEmpty(nativeComposer.Text);
            }, "Enter did not post exactly once and clear the native composer");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.", "the native org chat did not finish loading before the held-send check");
            fixture.Send("hold-next-chat-response");
            fixture.WaitFor("armed-chat-response");
            var heldChatBody = $"{chatMarker}-held";
            nativeComposer.Text = heldChatBody;
            Click(window, "Send");
            var heldChat = fixture.WaitForPumping("held-chat-response");
            Expect(heldChat.GetProperty("channelId").GetString() == orgChannel.Id && heldChat.GetProperty("threadRootId").ValueKind == JsonValueKind.Null,
                "the held native send was not committed to the selected org channel");
            Expect(Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id)).GetAwaiter().GetResult().Count(message => message.Body == heldChatBody) == 1,
                "the held native send was not committed exactly once before its response was released");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == sharedProjectChannel.Id,
                "the native chat did not change channels while the accepted response was held");
            nativeComposer.Text = $"{chatMarker}-project-draft";
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id && nativeComposer.Text == heldChatBody,
                "the native org draft did not return while the accepted response was held");
            fixture.Send("release-chat-response");
            fixture.WaitForPumping("released-chat-response");
            var sendingScopes = (HashSet<(string ChannelId, string? ThreadId)>)typeof(ChatView)
                .GetField("sending", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            Wait(() => nativeComposer.Text == "" && sendingScopes.Count == 0,
                $"the accepted native send did not clear its unchanged draft after returning to the channel; status={Find<TextBlock>(window, "Chat status").Text}, draft={nativeComposer.Text}, selected={(nativeChannels.SelectedItem as ChatChannel)?.Id}");
            Expect(Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id)).GetAwaiter().GetResult().Count(message => message.Body == heldChatBody) == 1,
                "the accepted native send did not remain exactly once after response completion");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." && nativeComposer.Text == $"{chatMarker}-project-draft",
                "the native project draft was lost when the other channel's accepted send completed");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." && nativeComposer.Text == "",
                "the native org draft was not cleared after the accepted send completed");

            fixture.Send("hold-next-chat-response");
            fixture.WaitFor("armed-chat-response");
            var newerSameChatBody = $"{chatMarker}-same-text";
            nativeComposer.Text = newerSameChatBody;
            Click(window, "Send");
            heldChat = fixture.WaitForPumping("held-chat-response");
            Expect(heldChat.GetProperty("channelId").GetString() == orgChannel.Id, "the second held native send targeted a different channel");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.", "the native project channel did not load for the ABA draft check");
            nativeComposer.Text = $"{chatMarker}-temporary";
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." && nativeComposer.Text == newerSameChatBody,
                "the submitted native draft did not return for the ABA draft check");
            nativeComposer.Text = $"{chatMarker}-temporary";
            Dispatcher.UIThread.RunJobs();
            nativeComposer.Text = newerSameChatBody;
            HeadlessWindowExtensions.KeyPress(window, Key.Enter, RawInputModifiers.None, PhysicalKey.Enter, null);
            HeadlessWindowExtensions.KeyRelease(window, Key.Enter, RawInputModifiers.None, PhysicalKey.Enter, null);
            Expect(Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id)).GetAwaiter().GetResult().Count(message => message.Body == newerSameChatBody) == 1,
                "a second Enter posted again while the native message response was held");
            fixture.Send("release-chat-response");
            fixture.WaitForPumping("released-chat-response");
            try
            {
                Wait(() => nativeComposer.Text == newerSameChatBody && sendingScopes.Count == 0,
                    "the newer identical native draft was cleared by completion of its earlier submission");
            }
            catch (TimeoutException error)
            {
                throw new TimeoutException($"{error.Message}; status={Find<TextBlock>(window, "Chat status").Text}, draft={nativeComposer.Text}, sending={sendingScopes.Count}", error);
            }
            fixture.Send("hold-next-chat-response");
            fixture.WaitFor("armed-chat-response");
            var heldMetadataPostBody = $"{chatMarker}-held-metadata-post";
            nativeComposer.Text = heldMetadataPostBody;
            Click(window, "Send");
            var heldMetadataPost = fixture.WaitForPumping("held-chat-response");
            var heldMetadataPostId = heldMetadataPost.GetProperty("id").GetString()!;
            Expect(heldMetadataPost.GetProperty("channelId").GetString() == orgChannel.Id,
                "the metadata ordering message was committed to another channel");
            var heldMetadataDraft = $"{chatMarker}-newer-metadata-draft";
            nativeComposer.Text = heldMetadataDraft;
            var metadataPeerReplyBody = $"{chatMarker}-metadata-peer-reply";
            fixture.HoldNextChatHistoryResponse(orgChannel.Id);
            fixture.SendChatReply(orgChannel.Id, heldMetadataPostId, metadataPeerReplyBody);
            var metadataPeerReplyReceipt = fixture.WaitForPumping("chat-peer-posted", message =>
                message.GetProperty("body").GetString() == metadataPeerReplyBody);
            Expect(metadataPeerReplyReceipt.GetProperty("status").GetInt32() == 201,
                "the peer reply for the held native message was not accepted");
            var heldMetadataHistory = fixture.WaitForPumping("held-chat-history-response", message =>
                message.GetProperty("path").GetString()!.StartsWith($"/api/channels/{orgChannel.Id}/messages", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("before=", StringComparison.Ordinal) &&
                !message.GetProperty("path").GetString()!.Contains("thread=", StringComparison.Ordinal));
            fixture.Send("release-chat-response");
            fixture.WaitForPumping("released-chat-response");
            Wait(() => nativeComposer.Text == heldMetadataDraft && sendingScopes.Count == 0,
                "the held POST did not preserve the newer draft before its newer history read returned");
            fixture.Send("release-chat-history-response", heldMetadataHistory.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-chat-history-response", message =>
                message.GetProperty("requestId").GetInt32() == heldMetadataHistory.GetProperty("requestId").GetInt32());
            Wait(() => ((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).SingleOrDefault(message => message.Id == heldMetadataPostId)?.ReplyCount == 1,
                "a POST response arrival blocked the newer GET metadata for its committed message");
            Expect(((ChatMessage[])nativeHistoryField.GetValue(nativeChatView)!).Any(message => message.Body == heldMetadataPostBody) &&
                nativeComposer.Text == heldMetadataDraft,
                "the newer history snapshot removed the posted row or changed the newer draft");
            var threadRootBody = $"{chatMarker}-thread-root";
            var threadRootMessage = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, threadRootBody)).GetAwaiter().GetResult();
            Wait(() => ContainsText(window, threadRootBody), "the native parent history did not show the thread root");
            nativeComposer.Text = $"{chatMarker}-parent-draft";
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == threadRootBody))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, $"Thread: {threadRootBody}"), "the native thread pane did not open for the selected root");
            var selectedNativeThreadRoot = (ChatMessage?)typeof(ChatView)
                .GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView);
            Expect(selectedNativeThreadRoot?.Id == threadRootMessage.Id,
                $"the native composer thread scope changed after opening the selected root; expected={threadRootMessage.Id}, actual={selectedNativeThreadRoot?.Id}");
            var threadReplyBody = $"{chatMarker}-held-reply";
            fixture.Send("hold-next-chat-response");
            fixture.WaitFor("armed-chat-response");
            nativeComposer.Text = threadReplyBody;
            Click(window, "Send");
            selectedNativeThreadRoot = (ChatMessage?)typeof(ChatView)
                .GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView);
            Expect(selectedNativeThreadRoot?.Id == threadRootMessage.Id,
                $"the native composer thread scope changed before send; expected={threadRootMessage.Id}, actual={selectedNativeThreadRoot?.Id}");
            heldChat = fixture.WaitForPumping("held-chat-response");
            Expect(heldChat.GetProperty("body").GetString() == threadReplyBody,
                $"the held response belonged to another send; expected={threadReplyBody}, actual={heldChat.GetProperty("body")}");
            Expect(heldChat.GetProperty("channelId").GetString() == orgChannel.Id &&
                heldChat.GetProperty("threadRootId").GetString() == threadRootMessage.Id,
                $"the held native reply was not committed to its selected thread; expected={threadRootMessage.Id}, actual={heldChat.GetProperty("threadRootId")}, channel={heldChat.GetProperty("channelId")}");
            Click(window, "Close thread");
            Expect(nativeComposer.Text == $"{chatMarker}-parent-draft", "closing the native thread lost the parent draft");
            fixture.Send("release-chat-response");
            fixture.WaitForPumping("released-chat-response");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == threadRootBody))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, threadReplyBody) && nativeComposer.Text == "",
                "the accepted native reply was inserted into the parent composer or remained ready to resend after closing its thread");

            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == sharedProjectChannel.Id && sendingScopes.Count == 0,
                "the native shared project chat did not load before the read-only send check");
            fixture.Send("make-grantee-readonly");
            fixture.WaitFor("make-grantee-readonly");
            var refusedNativeChatBody = $"{chatMarker}-read-only";
            nativeComposer.Text = refusedNativeChatBody;
            Click(window, "Send");
            var refusedNativeChat = fixture.WaitForPumping("chat-post-served", message =>
                message.GetProperty("body").GetString() == refusedNativeChatBody &&
                message.GetProperty("channelId").GetString() == sharedProjectChannel.Id);
            Expect(refusedNativeChat.GetProperty("status").GetInt32() == 403 &&
                refusedNativeChat.GetProperty("error").GetString() == "forbidden",
                $"the native chat POST did not return the server's 403 refusal; status={refusedNativeChat.GetProperty("status")}, error={refusedNativeChat.GetProperty("error")}");
            Wait(() => sendingScopes.Count == 0, "the native chat did not finish its server-refused send");
            Expect(Find<TextBlock>(window, "Chat status").Text == "You do not have permission to send messages in this channel.",
                $"the native chat did not show the server's 403 status; status={Find<TextBlock>(window, "Chat status").Text}");
            Expect(nativeComposer.Text == refusedNativeChatBody && ContainsText(window, projectMessage.Body),
                "a native chat 403 discarded the unsent draft or authorized history");
            EditButton(projectMessage.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the native editor did not open for the current-grant check");
            editDialog = messageEditors.Single();
            Find<TextBox>(editDialog, "Edit message body").Text = "Denied after grant became read-only";
            Click(editDialog, "Save message");
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "You do not have permission to edit this message." &&
                Find<Button>(editDialog, "Save message").IsEnabled,
                "the native editor did not display the real server edit denial");
            Expect(Find<TextBlock>(editDialog, "Edit message status").Text == "forbidden" &&
                ReadEditedMessage(projectMessage).Body == projectMessage.Body,
                "the denied native edit changed the message or hid its API failure");
            Click(editDialog, "Cancel edit");
            Wait(() => messageEditors.Count == 0, "the refused editor did not dismiss");
            fixture.Send("restore-grantee-write");
            fixture.WaitFor("restore-grantee-write");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id,
                "the native org channel did not return after the read-only send check");

            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == sharedProjectChannel.Id,
                "the native project channel did not load before the grant-revocation check");
            nativeComposer.Text = $"{chatMarker}-revoked-draft";
            fixture.Send("revoke-grantee-project");
            fixture.WaitFor("grantee-project-revoked");
            var deniedChatRead = false;
            try { Task.Run(() => api.ListChatMessagesAsync(sharedProjectChannel.Id)).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Status == 404) { deniedChatRead = true; }
            Expect(deniedChatRead, "the real chat history GET did not deny a revoked project grant");
            Click(window, "Retry chat");
            var accessLostChat = window.GetVisualDescendants().OfType<ChatView>().Single();
            Wait(() => Find<TextBox>(window, "Message composer").Text == "" &&
                !ContainsText(window, projectMessage.Body) &&
                typeof(ChatView).GetField("selectedChannel", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(accessLostChat) is null,
                "the native chat retained protected history, selection, or draft after its real history GET returned 404");
            Expect(((ChatMember[])typeof(ChatView).GetField("members", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(accessLostChat)!).Length == 0 &&
                ((ChatMessage[])typeof(ChatView).GetField("history", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(accessLostChat)!).Length == 0,
                "the denied native chat selection retained members or cached messages");
            fixture.Send("chat-post-count");
            var beforeClearedSend = fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32();
            Find<TextBox>(window, "Message composer").Text = "No channel means no send";
            Click(window, "Send");
            fixture.Send("chat-post-count");
            Expect(fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32() == beforeClearedSend,
                "the native Send action issued a POST after access loss cleared its selected channel");
            Console.WriteLine("WORKSPACE chat GET 404 cleared its scope and actions");
            fixture.Send("restore-grantee-project");
            fixture.WaitFor("grantee-project-restored");
            var currentWorkspaceView = window.GetVisualDescendants().OfType<WorkspaceView>().Single();
            var projectReload = (Task)typeof(WorkspaceView).GetMethod("LoadProjectsAsync", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(currentWorkspaceView, [fixture.Ready.GranteeSlug, true])!;
            PumpUntilCompleted(projectReload);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the restored grant did not return to the native project picker");
            Click(window, "Retry chat");
            Wait(() => Find<ComboBox>(window, "Chat channel").Items.OfType<ChatChannel>().Any(channel => channel.Id == sharedProjectChannel.Id),
                "the restored grant did not return to the native chat channel picker");
            nativeChannels = Find<ComboBox>(window, "Chat channel");
            nativeComposer = Find<TextBox>(window, "Message composer");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.",
                "the native project channel did not recover after the grant was restored");

            var groupChannel = Task.Run(() => api.CreateChatGroupAsync(chatWorkspace.Org.Slug, $"{chatMarker}-fallback-group", []))
                .GetAwaiter().GetResult();
            nativeChannels.SelectedItem = null;
            Click(window, "Retry chat");
            Wait(() => nativeChannels.Items.OfType<ChatChannel>().Any(channel => channel.Id == groupChannel.Id),
                "the newly created private group did not appear after a native channel refresh");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == groupChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == groupChannel.Id,
                "the native private group did not load before membership removal");
            var groupRoot = Task.Run(() => api.PostChatMessageAsync(groupChannel.Id, $"{chatMarker}-fallback-root"))
                .GetAwaiter().GetResult();
            var groupReply = Task.Run(() => api.PostChatMessageAsync(groupChannel.Id, $"{chatMarker}-fallback-reply", groupRoot.Id))
                .GetAwaiter().GetResult();
            Wait(() => ContainsText(window, groupRoot.Body), "the private group history did not render its real root message");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == groupRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, groupReply.Body) && ContainsText(window, $"Thread: {groupRoot.Body}"),
                "the private group thread did not load before membership removal");
            nativeComposer.Text = $"{chatMarker}-fallback-draft";
            var groupMemberId = Task.Run(() => api.ListChatMembersAsync(groupChannel.Id)).GetAwaiter().GetResult()
                .Single(member => member.Id == (string)typeof(ChatView).GetField("ownMemberId", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!).Id;
            var groupHistoryBeforeRemoval = Task.Run(() => api.ListChatMessagesAsync(groupChannel.Id, threadRootId: groupRoot.Id))
                .GetAwaiter().GetResult();
            Expect(groupHistoryBeforeRemoval.Any(message => message.Id == groupReply.Id),
                "the real group thread history did not contain its seeded reply before revocation");
            var socketReady = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var socketSawOrgMessage = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
            var orgSocketWatch = Task.Run(async () =>
            {
                using var watcherLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(55));
                await using var watcher = api.WatchOrgChatAsync(chatOrg.Id, chatWorkspace.Org.Slug, orgChannel.Id,
                    watcherLifetime.Token).GetAsyncEnumerator();
                Expect(await watcher.MoveNextAsync() && watcher.Current is null,
                    "the independent org socket did not establish before group membership removal");
                socketReady.TrySetResult();
                while (await watcher.MoveNextAsync())
                    if (watcher.Current == orgChannel.Id)
                    {
                        socketSawOrgMessage.TrySetResult(watcher.Current);
                        return;
                    }
            });
            socketReady.Task.GetAwaiter().GetResult();
            EditButton(groupReply.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => messageEditors.Count == 1, "the group reply editor did not open before membership removal");
            var removedGroupEdit = EditButton(groupReply.Id);
            var removedGroupSave = Find<Button>(messageEditors.Single(), "Save message");
            Find<TextBox>(messageEditors.Single(), "Edit message body").Text = "Must not save after membership removal";
            fixture.RemoveChatGroupMember(groupChannel.Id, groupMemberId);
            var removedGroupMember = fixture.WaitFor("chat-group-member-removed");
            var channelReadCount = removedGroupMember.GetProperty("channelReadCount").GetInt32();
            Expect(removedGroupMember.GetProperty("channelId").GetString() == groupChannel.Id &&
                removedGroupMember.GetProperty("memberId").GetString() == groupMemberId,
                "the fixture did not remove the selected actor's real private-group membership");
            var groupHistoryDenied = false;
            try { Task.Run(() => api.ListChatMessagesAsync(groupChannel.Id, threadRootId: groupRoot.Id)).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Status == 404) { groupHistoryDenied = true; }
            Expect(groupHistoryDenied, "the real private-group history GET did not return 404 after membership removal");
            var chatViewBeforeFallback = window.GetVisualDescendants().OfType<ChatView>().Single();
            var fallbackTimer = Stopwatch.StartNew();
            WaitForFallback(() => nativeComposer.Text == "" &&
                (nativeChannels.SelectedItem as ChatChannel) is null &&
                !nativeChannels.Items.OfType<ChatChannel>().Any(channel => channel.Id == groupChannel.Id) &&
                typeof(ChatView).GetField("selectedChannel", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(chatViewBeforeFallback) is null &&
                typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(chatViewBeforeFallback) is null &&
                ((ChatMember[])typeof(ChatView).GetField("members", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(chatViewBeforeFallback)!).Length == 0 &&
                ((ChatMessage[])typeof(ChatView).GetField("history", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(chatViewBeforeFallback)!).Length == 0 &&
                ((ChatMessage[])typeof(ChatView).GetField("threadHistory", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(chatViewBeforeFallback)!).Length == 0,
                "the real periodic Chat fallback did not clear the inaccessible group, its thread, member cache, and draft", fallbackTimer);
            Wait(() => messageEditors.Count == 0, "membership removal retained its message editor");
            removedGroupEdit.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            removedGroupSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(messageEditors.Count == 0, "detached edit controls reopened after group membership removal");
            var periodicChannelRefresh = fixture.WaitForPumping("chat-channel-list-served", read =>
                read.GetProperty("readId").GetInt32() > channelReadCount &&
                read.GetProperty("path").GetString() == $"/api/orgs/{chatWorkspace.Org.Slug}/channels", FallbackTimeout - fallbackTimer.Elapsed);
            Expect(periodicChannelRefresh.GetProperty("status").GetInt32() == 200,
                "the Chat fallback channel-list request did not succeed after private membership removal");
            fixture.Send("chat-post-count");
            var postCountBeforeStaleGroupSend = fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32();
            nativeComposer.Text = "stale group draft";
            Click(window, "Send");
            fixture.Send("chat-post-count");
            Expect(fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32() == postCountBeforeStaleGroupSend,
                "the native Send action posted through a revoked private-group selection");
            var orgSocketMessage = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-org-socket-survived"))
                .GetAwaiter().GetResult();
            Expect(orgSocketMessage.ChannelId == orgChannel.Id && socketSawOrgMessage.Task.Wait(TimeSpan.FromSeconds(10)),
                "the actual org WebSocket did not receive an org-channel event across private-group fallback");
            orgSocketWatch.GetAwaiter().GetResult();
            Console.WriteLine("WORKSPACE private chat membership fallback preserved the org socket");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id,
                "the native org channel did not recover after the private-group fallback check");

            Task.Run(async () =>
            {
                using var chatWatchTimeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                await using var chatWatch = api.WatchOrgChatAsync(chatOrg.Id, chatWorkspace.Org.Slug, orgChannel.Id,
                    chatWatchTimeout.Token).GetAsyncEnumerator();
                Expect(await chatWatch.MoveNextAsync() && chatWatch.Current is null,
                    "chat realtime did not establish its org subscription");
                var realtimeMessage = await api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-realtime");
                var received = false;
                while (await chatWatch.MoveNextAsync())
                {
                    if (chatWatch.Current == orgChannel.Id) { received = true; break; }
                }
                Expect(received && realtimeMessage.ChannelId == orgChannel.Id, "the chat realtime subscription missed a message event");
            }).GetAwaiter().GetResult();
            var posted = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker} @{candidates[0].Handle}")).GetAwaiter().GetResult();
            Expect(posted.ChannelId == orgChannel.Id && posted.Mentions.Contains(candidates[0].Id),
                "chat message or server-resolved mention did not round-trip");
            var reply = Task.Run(() => api.PostChatMessageAsync(orgChannel.Id, $"{chatMarker}-reply", posted.Id)).GetAwaiter().GetResult();
            Expect(reply.ThreadRootId == posted.Id, "chat thread reply was not attached to its root");
            var replies = Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id, threadRootId: posted.Id)).GetAwaiter().GetResult();
            Expect(replies.Any(message => message.Id == reply.Id), "chat thread history did not return the posted reply");
            var older = Task.Run(() => api.ListChatMessagesAsync(orgChannel.Id,
                $"{posted.CreatedAt}:{posted.Id}")).GetAwaiter().GetResult();
            Expect(older.All(message => message.Id != posted.Id), "chat history cursor repeated its boundary message");
            Task.Run(() => api.MarkChatReadAsync(orgChannel.Id)).GetAwaiter().GetResult();
            Expect(Task.Run(() => api.ListChatChannelsAsync(chatWorkspace.Org.Slug)).GetAwaiter().GetResult()
                .Single(channel => channel.Id == orgChannel.Id).Unread == 0, "mark-read did not clear the channel unread count");
            var group = Task.Run(() => api.CreateChatGroupAsync(chatWorkspace.Org.Slug, $"{chatMarker}-group", [])).GetAwaiter().GetResult();
            Expect(group.Kind == "group" && group.Name == $"{chatMarker}-group", "the group endpoint did not create the requested group");
            var sharedMembers = Task.Run(() => api.ListChatMembersAsync(sharedProjectChannel.Id)).GetAwaiter().GetResult();
            var ownMemberId = (string)typeof(ChatView).GetField("ownMemberId", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            var ownRoster = Task.Run(() => api.ListChatMembersAsync(orgChannel.Id)).GetAwaiter().GetResult();
            var otherOrgMember = sharedMembers.FirstOrDefault(member => ownRoster.All(own => own.Id != member.Id));
            Expect(otherOrgMember is not null, "the project channel did not expose a member outside the owning organisation roster");
            var ownMember = ownRoster.Single(member => member.Id == ownMemberId);
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (nativeChannels.SelectedItem as ChatChannel)?.Id == orgChannel.Id,
                "the org channel did not load before the held member-roster race");
            fixture.Send("hold-next-chat-members-response");
            Click(window, "Mention");
            var heldMemberRead = fixture.WaitForPumping("held-chat-members-response",
                message => message.GetProperty("path").GetString() == $"/api/channels/{orgChannel.Id}/members");
            var heldMemberReadId = heldMemberRead.GetProperty("requestId").GetInt32();
            var changedDisplayName = $"{chatMarker}-fresh-roster";
            fixture.SetChatMemberDisplayName(ownMemberId, changedDisplayName);
            Expect(fixture.WaitFor("chat-member-display-name-set").GetProperty("displayName").GetString() == changedDisplayName,
                "the fixture did not change the live member name while the older roster response was held");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == sharedProjectChannel.Id);
            var projectRosterRead = fixture.WaitForPumping("chat-members-read-served", read =>
                read.GetProperty("path").GetString() == $"/api/channels/{sharedProjectChannel.Id}/members" &&
                read.GetProperty("requestId").GetInt32() > heldMemberReadId &&
                read.GetProperty("status").GetInt32() == 200);
            Expect(projectRosterRead.GetProperty("requestId").GetInt32() > heldMemberReadId,
                "the project member GET did not follow the held org roster read");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            var latestOrgRosterRead = fixture.WaitForPumping("chat-members-read-served", read =>
                read.GetProperty("path").GetString() == $"/api/channels/{orgChannel.Id}/members" &&
                read.GetProperty("requestId").GetInt32() > projectRosterRead.GetProperty("requestId").GetInt32() &&
                read.GetProperty("status").GetInt32() == 200);
            Expect(latestOrgRosterRead.GetProperty("requestId").GetInt32() > projectRosterRead.GetProperty("requestId").GetInt32(),
                "the final A roster read did not follow the intervening B scope");
            Wait(() => ((ChatMember[])typeof(ChatView).GetField("members", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!)
                .Any(member => member.Id == ownMemberId && member.DisplayName == changedDisplayName),
                "the newest org roster did not update its member snapshot");
            fixture.Send("release-chat-members-response", heldMemberReadId);
            fixture.WaitForPumping("released-chat-members-response", message => message.GetProperty("requestId").GetInt32() == heldMemberReadId);
            Expect(((ChatMember[])typeof(ChatView).GetField("members", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!)
                .Any(member => member.Id == ownMemberId && member.DisplayName == changedDisplayName),
                "the older A response overwrote the latest same-channel roster after A-to-B-to-A");
            fixture.SetChatMemberDisplayName(ownMemberId, ownMember.DisplayName);
            fixture.WaitFor("chat-member-display-name-set");
            Click(window, "New direct message");
            var chatMemberPickers = (HashSet<Window>)typeof(ChatView).GetField("memberPickers", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            Wait(() => chatMemberPickers.Count == 1, "the native direct-message member picker did not open");
            var directMessagePicker = chatMemberPickers.Single();
            var directMessageChoices = directMessagePicker.GetVisualDescendants().OfType<ComboBox>().Single()
                .Items.OfType<ChatMember>().ToArray();
            Expect(directMessageChoices.Select(member => member.Id).ToHashSet().SetEquals(ownRoster.Where(member => member.Id != ownMemberId).Select(member => member.Id)) &&
                directMessageChoices.All(member => member.Id != otherOrgMember!.Id),
                $"the native direct-message picker used project members instead of its owning organisation roster; " +
                $"actual=[{string.Join(",", directMessageChoices.Select(member => member.Id))}], " +
                $"own=[{string.Join(",", ownRoster.Where(member => member.Id != ownMemberId).Select(member => member.Id))}], external={otherOrgMember!.Id}");
            directMessagePicker.Close();
            Wait(() => chatMemberPickers.Count == 0, "the closed direct-message picker remained in the native Chat view");
            Click(window, "New group");
            var chatDialogs = (HashSet<Window>)typeof(ChatView).GetField("dialogs", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!;
            Wait(() => chatDialogs.Any(dialog => dialog.Title == "Group name"), "the native group-name prompt did not open");
            var groupNamePrompt = chatDialogs.Single(dialog => dialog.Title == "Group name");
            groupNamePrompt.GetVisualDescendants().OfType<TextBox>().Single().Text = $"{chatMarker}-picker-scope";
            groupNamePrompt.GetVisualDescendants().OfType<Button>().Single().RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => chatMemberPickers.Count == 1, "the native group member picker did not open after its name prompt");
            var groupMemberPicker = chatMemberPickers.Single();
            var groupMemberChoices = groupMemberPicker.GetVisualDescendants().OfType<ListBox>().Single()
                .Items.OfType<ChatMember>().ToArray();
            Expect(groupMemberChoices.Select(member => member.Id).ToHashSet().SetEquals(ownRoster.Select(member => member.Id)) &&
                groupMemberChoices.All(member => member.Id != otherOrgMember!.Id),
                $"the native group picker used project members instead of its owning organisation roster; " +
                $"actual=[{string.Join(",", groupMemberChoices.Select(member => member.Id))}], " +
                $"own=[{string.Join(",", ownRoster.Select(member => member.Id))}], external={otherOrgMember!.Id}");
            groupMemberPicker.Close();
            Wait(() => chatMemberPickers.Count == 0, "the closed group member picker remained in the native Chat view");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == orgChannel.Id);
            Click(window, "Retry chat");
            Wait(() => ContainsText(window, posted.Body), "the org message did not render before the thread-scoped mention check");
            nativeComposer.Text = $"{chatMarker}-thread-mention-draft";
            Click(window, "Mention");
            Wait(() => chatMemberPickers.Count == 1, "the thread-scoped mention picker did not open after its fresh roster read");
            var staleMentionPicker = chatMemberPickers.Single();
            var staleMentionSelect = staleMentionPicker.GetVisualDescendants().OfType<Button>().Single();
            var postedRow = window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == posted.Body));
            postedRow.Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => chatMemberPickers.Count == 0 &&
                ((ChatMessage?)typeof(ChatView).GetField("threadRoot", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView))?.Id == posted.Id,
                "changing the thread did not close the old mention picker");
            staleMentionSelect.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(nativeComposer.Text == "" && !nativeComposer.Text.Contains('@'),
                "a selection from the closed main-channel picker inserted into the new thread composer");
            Click(window, "Close thread");
            nativeComposer.Text = "";
            var newTitle = Find<TextBox>(window, "New task title");
            FindListContaining(window, fixture.Ready.OwnerTaskTitle).SelectedItem = null;
            Click(window, "Refresh tasks");
            Wait(() => Find<TextBlock>(window, "Board status").Text?.EndsWith("tasks loaded.", StringComparison.Ordinal) == true,
                "the no-selection board did not settle before task creation");
            fixture.Send("hold-next-task-list-response");
            fixture.WaitFor("armed-task-list-response");
            newTitle.Text = "Native control task";
            var taskCreateBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            var taskCreateBefore = DescribeBoardScope(taskCreateBoard);
            Click(window, "Create task");
            var createReceipt = fixture.WaitForTaskCreate("Native control task");
            Expect(createReceipt.GetProperty("status").GetInt32() == 201 &&
                createReceipt.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks",
                "the native create-task POST did not return HTTP 201");
            var createRefresh = fixture.WaitForPumping("held-task-list-response",
                message => message.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks");
            fixture.Send("release-task-list-response", createRefresh.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-task-list-response",
                message => message.GetProperty("requestId").GetInt32() == createRefresh.GetProperty("requestId").GetInt32());
            Wait(() => FindTask(window, "Native control task") is not null,
                "the native create-task control did not refresh the board");
            Wait(() => Find<TextBlock>(window, "Board status").Text?.EndsWith("tasks loaded.", StringComparison.Ordinal) == true,
                "the no-selection task-list refresh did not complete");
            Expect(Find<TextBlock>(window, "Task action status").Text == "Task created.",
                "a completed no-selection refresh cleared the successful create status");
            WaitForAction(window, "Task created.", "Create task");
            var uiTask = FindTask(window, "Native control task")!;
            var uiTaskFromServer = Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult()
                .Single(task => task.Id == uiTask.Id);
            Expect(uiTaskFromServer.Title == "Native control task", "the native create-task control did not persist its task");
            FindListContaining(window, "Native control task").SelectedItem = uiTask;
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the created task could not be selected in the native board");
            newTitle.Text = "Native editor task";
            Click(window, "Create task");
            WaitForAction(window, "Task created.", "Create task");
            Wait(() => FindTask(window, "Native editor task") is not null,
                "the isolated task editor task did not appear on the board");
            var editorTask = FindTask(window, "Native editor task")!;
            FindListContaining(window, "Native editor task").SelectedItem = editorTask;
            Wait(() => Inspector(window).Text?.Contains("Native editor task", StringComparison.Ordinal) == true,
                "the isolated task editor task could not be selected");

            var editorTitle = Find<TextBox>(window, "Edit task title");
            var editorDescription = Find<TextBox>(window, "Edit task description");
            var editorEstimate = Find<TextBox>(window, "Edit task estimate minutes");
            var editorAssignee = Find<ComboBox>(window, "Edit task assignee");
            var editorSave = Find<Button>(window, "Save task fields");
            var editorStatus = Find<TextBlock>(window, "Task editor status");
            var detailReadsBeforeEditor = fixture.Snapshot().TaskDetailReads;
            Wait(() => editorAssignee.Items.Count > 1, "the native editor did not load writable assignees");
            var writers = Task.Run(() => api.ListProjectWritersAsync(ownerProject.Id)).GetAwaiter().GetResult();
            Expect(writers.Length > 0, "the real project-writer endpoint returned no writable assignees");
            editorTitle.Text = string.Concat(Enumerable.Repeat("😀", 200));
            editorDescription.Text = string.Concat(Enumerable.Repeat("😀", 20_000));
            editorEstimate.Text = "1.5";
            Expect(!editorSave.IsEnabled, "the task editor allowed fractional minutes");
            editorEstimate.Text = "-1";
            Expect(!editorSave.IsEnabled, "the task editor allowed negative minutes");
            editorEstimate.Text = "525601";
            Expect(!editorSave.IsEnabled, "the task editor allowed minutes above the server limit");
            editorEstimate.Text = "525600";
            editorAssignee.SelectedIndex = 1;
            Expect(editorAssignee.SelectedItem is not null &&
                (editorAssignee.SelectedItem.ToString() ?? "").Contains(writers[0].DisplayName, StringComparison.Ordinal),
                $"the native assignee picker did not select its first writer: {editorAssignee.SelectedItem}");
            Click(window, "Save task fields");
            var boundaryPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Expect(boundaryPatch.GetProperty("status").GetInt32() == 200,
                $"the backend refused valid task edit fields with HTTP {boundaryPatch.GetProperty("status").GetInt32()}");
            var boundaryDetail = Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult();
            Expect(boundaryDetail.Task.Title.EnumerateRunes().Count() == 200 &&
                boundaryDetail.Task.Description.EnumerateRunes().Count() == 20_000 &&
                boundaryDetail.Task.EstimateMinutes == 525600 && boundaryDetail.Task.AssigneeId == writers[0].Id,
                "the native editor did not persist its codepoint boundary, estimate, and assignee values");
            Expect(ReferenceEquals(editorTitle, Find<TextBox>(window, "Edit task title")) &&
                editorTitle.Text == boundaryDetail.Task.Title && editorDescription.Text == boundaryDetail.Task.Description &&
                editorEstimate.Text == "525600",
                $"the editor controls changed identity or contents before acknowledging the confirmed server version: same={ReferenceEquals(editorTitle, Find<TextBox>(window, "Edit task title"))}, title={editorTitle.Text == boundaryDetail.Task.Title}, description={editorDescription.Text == boundaryDetail.Task.Description}, estimate={editorEstimate.Text}, assignee={editorAssignee.SelectedItem}");
            Wait(() => Find<TextBlock>(window, "Task action status").Text == "Task fields saved.",
                "the successful field PATCH had not completed before the receipt refresh began");
            Click(window, "Refresh tasks");
            Wait(() => FindOrNull<TextBox>(window, "Edit task title") is not null,
                "the fresh detail refresh removed the selected task editor");
            var refreshedEditorTitle = Find<TextBox>(window, "Edit task title");
            Wait(() => editorStatus.Text is "Task fields saved." or "Task fields loaded from the server.",
                $"the native field editor did not confirm the fresh server version: {editorStatus.Text}; same={ReferenceEquals(editorTitle, refreshedEditorTitle)}; enabled={editorSave.IsEnabled}; selected={typeof(BoardView).GetField("selectedTaskId", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(window.GetVisualDescendants().OfType<BoardView>().Single())}; detailReadsBefore={detailReadsBeforeEditor}; action={Find<TextBlock>(window, "Task action status").Text}; board={Find<TextBlock>(window, "Board status").Text}; snapshot={fixture.Snapshot()}");
            var liveEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            var draftAssigneeId = liveEditor.GetType().GetField("draftAssigneeId", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(liveEditor);
            Wait(() => (editorAssignee.SelectedItem?.ToString() ?? "").Contains(writers[0].DisplayName, StringComparison.Ordinal),
                $"the fresh detail did not keep the task's selected assignee in the editor: selected={editorAssignee.SelectedItem}, draftId={draftAssigneeId}, expected={writers[0].Id}, items={editorAssignee.Items.Count}");

            var refreshPumpField = typeof(WorkspaceView).GetField("refreshPump", BindingFlags.Instance | BindingFlags.NonPublic)!;
            var editorWorkspace = window.GetVisualDescendants().OfType<WorkspaceView>().Single();
            editorEstimate.Text = "1.";
            Click(window, "Refresh tasks");
            var estimateRefresh = refreshPumpField.GetValue(editorWorkspace) as Task;
            Expect(estimateRefresh is not null, "refreshing tasks did not start a workspace refresh");
            PumpUntilCompleted(estimateRefresh!, "the incomplete-estimate workspace refresh did not complete");
            Expect(editorEstimate.Text == "1.", "a task refresh erased the incomplete estimate input");
            Expect(!editorSave.IsEnabled, "the incomplete estimate unexpectedly enabled Save");
            editorEstimate.Text = "525600";

            FindListContaining(window, "Native control task").SelectedItem = uiTask;
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the board did not leave the editor task before retrying assignees");
            Wait(() => Find<ComboBox>(window, "Edit task assignee").Items.Count > 1,
                "the other task editor did not finish loading its writers before the fixture armed the failure");
            fixture.Send("fail-next-project-writers-read");
            fixture.WaitFor("project-writers-read-failure-armed");
            var editorTaskRow = FindTaskById(window, editorTask.Id)!;
            FindListContainingTaskId(window, editorTask.Id).SelectedItem = editorTaskRow;
            Wait(() => Inspector(window).Text?.Contains(editorTaskRow.Title, StringComparison.Ordinal) == true,
                "the editor task did not reopen after leaving it");
            editorTitle = Find<TextBox>(window, "Edit task title");
            editorDescription = Find<TextBox>(window, "Edit task description");
            editorEstimate = Find<TextBox>(window, "Edit task estimate minutes");
            editorAssignee = Find<ComboBox>(window, "Edit task assignee");
            editorSave = Find<Button>(window, "Save task fields");
            editorStatus = Find<TextBlock>(window, "Task editor status");
            fixture.WaitForPumping("project-writers-read-failed",
                message => message.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/members");
            Wait(() => editorStatus.Text?.StartsWith("Could not load assignees:", StringComparison.Ordinal) == true,
                "the editor did not report its failed writer-list request");
            Expect((editorAssignee.SelectedItem?.ToString() ?? "").Contains("Current assignee", StringComparison.Ordinal),
                "a writer-list failure dropped the current assignment from the editor");
            Click(window, "Retry assignee list");
            Wait(() => editorAssignee.Items.Count > 1 && editorStatus.Text == "Assignee list loaded.",
                "retrying the writer list did not restore the assignee choices");
            Expect((editorAssignee.SelectedItem?.ToString() ?? "").Contains(writers[0].DisplayName, StringComparison.Ordinal),
                "retrying the writer list changed the current task assignment");

            editorTitle.Text = "Draft without an edit hash";
            fixture.Send("omit-next-task-edit-hash");
            fixture.WaitFor("task-edit-hash-modification-armed");
            Click(window, "Refresh tasks");
            fixture.WaitForPumping("task-edit-hash-modified");
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true,
                "a missing edit hash did not show the backend compatibility message");
            Expect(!editorSave.IsEnabled, "the editor allowed Save without an edit hash");

            editorTitle.Text = "Draft with a malformed edit hash";
            fixture.Send("malform-next-task-edit-hash");
            fixture.WaitFor("task-edit-hash-modification-armed");
            Click(window, "Refresh tasks");
            fixture.WaitForPumping("task-edit-hash-modified");
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true,
                "a malformed edit hash did not show the backend compatibility message");
            Expect(!editorSave.IsEnabled, "the editor allowed Save with a malformed edit hash");
            Click(window, "Refresh tasks");
            Wait(() => editorStatus.Text == "Task edit hash loaded. Your draft is still here.",
                "a valid server edit hash did not restore the editor after compatibility checks");
            Expect(editorTitle.Text == "Draft with a malformed edit hash" && editorSave.IsEnabled,
                "restoring valid edit capability discarded the draft or kept Save disabled");

            editorTitle.Text = "Draft with a wrong-type edit hash";
            fixture.Send("wrong-type-next-task-edit-hash");
            fixture.WaitFor("task-edit-hash-modification-armed");
            Click(window, "Refresh tasks");
            fixture.WaitForPumping("task-edit-hash-modified");
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true,
                "a non-string edit hash did not preserve the task detail and show the compatibility message");
            Expect(editorTitle.Text == "Draft with a wrong-type edit hash" && !editorSave.IsEnabled,
                "a non-string edit hash discarded the draft or left Save enabled");
            Click(window, "Refresh tasks");
            Wait(() => editorStatus.Text == "Task edit hash loaded. Your draft is still here.",
                "a valid server edit hash did not restore the editor after a wrong-type compatibility response");
            Expect(editorTitle.Text == "Draft with a wrong-type edit hash" && editorSave.IsEnabled,
                "valid capability restored after a non-string hash but the original dirty draft/base was lost");

            editorTitle.Text = "Saved without edit hash";
            fixture.Send("omit-next-task-edit-hash-after-next-patch");
            fixture.WaitFor("task-edit-hash-after-patch-armed");
            Wait(() => editorSave.IsEnabled, "the compatibility receipt draft did not enable Save");
            Click(window, "Save task fields");
            var hashlessReceiptPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Saved without edit hash");
            Expect(hashlessReceiptPatch.GetProperty("status").GetInt32() == 200,
                "the compatibility receipt scenario did not commit its real PATCH");
            fixture.WaitForPumping("task-edit-hash-modified",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            var hashlessReceiptBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true &&
                !editorSave.IsEnabled && !OperationStateFlag(hashlessReceiptBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                $"a successful hashless receipt replaced the backend compatibility message or left Save enabled: status={editorStatus.Text}; title={editorTitle.Text}; enabled={editorSave.IsEnabled}; pending={OperationStateFlag(hashlessReceiptBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id)}; action={Find<TextBlock>(window, "Task action status").Text}; snapshot={fixture.Snapshot()}");
            Expect(editorTitle.Text == "Saved without edit hash",
                "the hashless receipt did not show the committed task version");
            fixture.Send("omit-next-task-edit-hash");
            fixture.WaitFor("task-edit-hash-modification-armed");
            var hashlessRefreshReadWatermark = fixture.Snapshot().TaskDetailReads;
            Click(window, "Refresh tasks");
            fixture.WaitForPumping("task-edit-hash-modified",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("readId").GetInt32() > hashlessRefreshReadWatermark);
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true &&
                !editorSave.IsEnabled,
                "an ordinary refresh replaced the backend compatibility message or enabled Save");
            editorTitle.Text = "Draft while edit hash is unavailable";
            Expect(!editorSave.IsEnabled,
                "the editor allowed Save for a draft entered while the edit hash was unavailable");
            fixture.Send("restore-task-edit-hash");
            fixture.WaitFor("task-edit-hash-restored");
            Click(window, "Refresh tasks");
            Wait(() => editorStatus.Text?.Contains("explicitly reapply your draft", StringComparison.Ordinal) == true &&
                Find<TextBlock>(window, "Task edit conflict server version").Text?.Contains("Saved without edit hash", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Reapply my draft").IsEnabled && !editorSave.IsEnabled,
                "restoring a valid edit hash did not stage the current server version for explicit draft review");
            var returnedHashReviewEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            Expect(editorTitle.Text == "Draft while edit hash is unavailable" &&
                Find<Button>(window, "Reload server version").IsEnabled &&
                returnedHashReviewEditor.GetType().GetField("baseHash", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(returnedHashReviewEditor)?.ToString() == "",
                "restoring a valid edit hash advanced the draft base or omitted its explicit reload action");
            Click(window, "Reapply my draft");
            Expect(editorTitle.Text == "Draft while edit hash is unavailable" && editorSave.IsEnabled,
                "explicitly reviewing the current version did not preserve the draft and enable Save");
            Expect(returnedHashReviewEditor.GetType().GetField("baseHash", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(returnedHashReviewEditor)?.ToString() is { Length: 64 },
                "explicitly reviewing the current version did not adopt its valid base hash");
            var writesBeforeReturnedHashDraft = fixture.Snapshot().WriteRequests;
            Click(window, "Save task fields");
            var returnedHashDraftPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Draft while edit hash is unavailable");
            Expect(returnedHashDraftPatch.GetProperty("status").GetInt32() == 200,
                "the explicitly reviewed draft did not save against the restored edit hash");
            var returnedHashDraftBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => (editorStatus.Text is "Task fields saved." or "Task fields loaded from the server.") && !editorSave.IsEnabled &&
                !OperationStateFlag(returnedHashDraftBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                $"the restored-hash draft save did not finish its separate server refresh: status={editorStatus.Text}; enabled={editorSave.IsEnabled}; pending={OperationStateFlag(returnedHashDraftBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id)}; action={Find<TextBlock>(window, "Task action status").Text}; snapshot={fixture.Snapshot()}");
            Expect(Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title ==
                "Draft while edit hash is unavailable" && fixture.Snapshot().WriteRequests == writesBeforeReturnedHashDraft + 1,
                "the explicitly reviewed draft was not persisted in a single write and verified by a separate GET");

            editorTitle.Text = "Draft for hashless conflict reload";
            fixture.Send("owner-edit-task", editorTask.Id, "Peer winner before hashless reload");
            Expect(fixture.WaitFor("owner-edit-result").GetProperty("status").GetInt32() == 200,
                "the peer could not prepare the hashless reload conflict");
            fixture.Send("omit-next-task-edit-hash-after-next-patch");
            fixture.WaitFor("task-edit-hash-after-patch-armed");
            Click(window, "Save task fields");
            var hashlessConflictPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Draft for hashless conflict reload");
            Expect(hashlessConflictPatch.GetProperty("status").GetInt32() == 409,
                "the hashless reload scenario did not exercise a real stale edit");
            fixture.WaitForPumping("task-edit-hash-modified",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Wait(() => Find<Button>(window, "Reload server version").IsEnabled && !editorSave.IsEnabled &&
                editorStatus.Text?.Contains("backend does not provide a valid task edit hash", StringComparison.Ordinal) == true &&
                Find<TextBlock>(window, "Task edit conflict server version").Text?.Contains("Peer winner before hashless reload", StringComparison.Ordinal) == true,
                "the hashless conflict version was not ready for explicit reload");
            Expect(editorTitle.Text == "Draft for hashless conflict reload" &&
                Find<Button>(window, "Reapply my draft").IsVisible && !Find<Button>(window, "Reapply my draft").IsEnabled,
                "the hashless conflict did not explain disabled reapply while retaining the draft and current version");
            editorTitle.Text = "Typing while hashless conflict is unresolved";
            Expect(editorStatus.Text?.Contains("backend does not provide a valid task edit hash", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Reload server version").IsEnabled && !editorSave.IsEnabled &&
                Find<Button>(window, "Reapply my draft").IsVisible && !Find<Button>(window, "Reapply my draft").IsEnabled,
                "typing into the unresolved hashless conflict replaced its compatibility explanation or enabled a blocked action");
            editorTitle.Text = "Draft for hashless conflict reload";
            Click(window, "Reload server version");
            Wait(() => editorTitle.Text == "Peer winner before hashless reload" &&
                editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true &&
                !editorSave.IsEnabled,
                "explicit reload replaced the backend compatibility message or enabled Save");
            fixture.Send("omit-next-task-edit-hash");
            fixture.WaitFor("task-edit-hash-modification-armed");
            Click(window, "Refresh tasks");
            fixture.WaitForPumping("task-edit-hash-modified",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Wait(() => editorStatus.Text?.Contains("does not provide a task edit hash", StringComparison.Ordinal) == true &&
                !editorSave.IsEnabled,
                "a later refresh replaced the hashless reload compatibility message or enabled Save");
            fixture.Send("restore-task-edit-hash");
            fixture.WaitFor("task-edit-hash-restored");
            fixture.Send("hold-task-detail-responses", editorTask.Id);
            fixture.WaitForPumping("armed-task-detail-responses",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            var detailReadsBeforeCapabilityRestore = fixture.Snapshot().TaskDetailReads;
            Click(window, "Refresh tasks");
            var restoredCapabilityRead = fixture.WaitForPumping("held-task-detail-response",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("readId").GetInt32() > detailReadsBeforeCapabilityRestore);
            Expect(restoredCapabilityRead.GetProperty("hasValidEditHash").GetBoolean(),
                $"the task detail refresh after restoring edit-hash support returned no valid capability: {restoredCapabilityRead}");
            fixture.Send("release-task-detail-responses", editorTask.Id);
            fixture.WaitForPumping("released-task-detail-responses",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("count").GetInt32() > 0);
            try
            {
                Wait(() => editorStatus.Text == "Task fields loaded from the server." && !editorSave.IsEnabled,
                    "restoring valid capability after explicit reload unexpectedly re-enabled a clean draft");
            }
            catch (TimeoutException error)
            {
                throw new TimeoutException($"{error.Message}; status={editorStatus.Text}; saveEnabled={editorSave.IsEnabled}", error);
            }

            fixture.Send("fail-next-task-detail-read-and-hold-retry");
            fixture.WaitFor("task-detail-read-failure-armed");
            var writesBeforeFailedEditorRead = fixture.Snapshot().WriteRequests;
            editorTitle.Text = "Confirmed editor write";
            Wait(() => editorSave.IsEnabled, "the valid editor draft did not enable Save after compatibility checks");
            Click(window, "Save task fields");
            var failedEditorRead = fixture.WaitForPumping("task-detail-read-failed",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Expect(failedEditorRead.GetProperty("status").GetInt32() == 503,
                "the editor task-detail retry fixture did not fail its read");
            Click(window, "Refresh tasks");
            var heldEditorRetry = fixture.WaitForPumping("held-task-detail-read",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Expect(heldEditorRetry.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}",
                "the editor's failed receipt did not retry through a task detail GET");
            var failedReceiptBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Expect(OperationStateFlag(failedReceiptBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id) &&
                fixture.Snapshot().WriteRequests == writesBeforeFailedEditorRead + 1,
                "the confirmed editor write was released before its held GET receipt or was written twice");
            fixture.Send("release-task-detail-reads");
            fixture.WaitForPumping("released-task-detail-read");
            Wait(() => editorStatus.Text is "Task fields saved." or "Task fields loaded from the server." &&
                !OperationStateFlag(failedReceiptBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                "the GET-only retry did not confirm the editor write");
            Expect(Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title == "Confirmed editor write" &&
                fixture.Snapshot().WriteRequests == writesBeforeFailedEditorRead + 1,
                "the failed editor detail read lost its committed write or retried its PATCH");
            Expect(fixture.Snapshot().WriteRequests == writesBeforeFailedEditorRead + 1,
                "the editor's confirmed-read retry issued another PATCH");

            var beforeAmbiguousEditor = fixture.Snapshot();
            fixture.Send("hold-task-detail-reads");
            fixture.WaitFor("armed-task-detail-reads");
            fixture.Send("corrupt-next-task-patch-response");
            fixture.WaitFor("task-patch-response-corruption-armed");
            editorTitle.Text = "Committed editor patch response lost";
            Wait(() => editorSave.IsEnabled, "the editor did not enable the ambiguous response check");
            Click(window, "Save task fields");
            var corruptedEditorPatch = fixture.WaitForPumping("task-patch-response-corrupted");
            Expect(corruptedEditorPatch.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}",
                "the ambiguous editor PATCH targeted a different task");
            fixture.WaitForPumping("held-task-detail-read",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            var editorBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Expect(OperationStateFlag(editorBoard, "IsUncertain", ownerProject.Id, editorTask.Id),
                "the ambiguous editor write never became uncertain while its recovery inspection was held");
            Expect(fixture.Snapshot().WriteRequests == beforeAmbiguousEditor.WriteRequests + 1,
                "the uncertain editor write started another PATCH before its held inspection was released");
            fixture.Send("release-task-detail-reads");
            fixture.WaitForPumping("released-task-detail-read");
            Wait(() => !OperationStateFlag(editorBoard, "IsUncertain", ownerProject.Id, editorTask.Id),
                "a malformed editor response did not recover through a fresh task inspection");
            Expect(fixture.Snapshot().WriteRequests == beforeAmbiguousEditor.WriteRequests + 1 &&
                Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title == "Committed editor patch response lost",
                "the malformed PATCH response duplicated or lost the committed editor write");
            FindListContaining(window, "Native control task").SelectedItem = uiTask;
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the board did not leave the editor after recovering an ambiguous PATCH");
            var recoveredEditorTask = FindTaskById(window, editorTask.Id)!;
            FindListContainingTaskId(window, editorTask.Id).SelectedItem = recoveredEditorTask;
            Wait(() => Inspector(window).Text?.Contains(recoveredEditorTask.Title, StringComparison.Ordinal) == true,
                "the editor did not reload the committed version after switching back");
            editorTitle = Find<TextBox>(window, "Edit task title");
            editorDescription = Find<TextBox>(window, "Edit task description");
            editorEstimate = Find<TextBox>(window, "Edit task estimate minutes");
            editorAssignee = Find<ComboBox>(window, "Edit task assignee");
            editorSave = Find<Button>(window, "Save task fields");
            editorStatus = Find<TextBlock>(window, "Task editor status");

            editorTitle.Text = "Native edit clear values";
            editorDescription.Text = "Description after explicit clear";
            editorEstimate.Text = "";
            editorAssignee.SelectedIndex = 0;
            Click(window, "Save task fields");
            Wait(() => editorStatus.Text is "Task fields saved." or "Task fields loaded from the server.",
                "the native field editor did not save explicit nullable clears");
            var clearedDetail = Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult();
            Expect(clearedDetail.Task.EstimateMinutes is null && clearedDetail.Task.AssigneeId is null &&
                clearedDetail.Task.Title == "Native edit clear values" && clearedDetail.Task.Description == "Description after explicit clear",
                "the native edit API did not send explicit nulls to clear estimate and assignee");

            editorTitle.Text = "Draft kept after peer update";
            editorDescription.Text = "My unsent description";
            editorTitle.Focus();
            editorTitle.CaretIndex = editorTitle.Text!.Length;
            var focusEditor = editorTitle;
            Click(window, "Refresh tasks");
            Wait(() => Find<TextBox>(window, "Edit task title").Text == "Draft kept after peer update",
                "a queued task refresh overwrote the dirty task draft");
            Expect(ReferenceEquals(focusEditor, Find<TextBox>(window, "Edit task title")) && focusEditor.IsFocused,
                "refresh replaced the native editor or removed focus from its active field");
            fixture.Send("hold-next-task-detail-response");
            Click(window, "Refresh tasks");
            var oldBoardDetail = fixture.WaitForPumping("held-task-detail-response",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            fixture.Send("owner-edit-task", editorTask.Id, "Peer winner");
            Expect(fixture.WaitFor("owner-edit-result").GetProperty("status").GetInt32() == 200,
                "the second real TS session could not perform its competing task edit");
            var activeTaskEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            var activeSave = Find<Button>(window, "Save task fields");
            var currentSelection = typeof(BoardView).GetField("selectedTaskId", BindingFlags.Instance | BindingFlags.NonPublic)?
                .GetValue(window.GetVisualDescendants().OfType<BoardView>().Single());
            var currentEditorCallback = activeTaskEditor.GetType().GetField("isCurrent", BindingFlags.Instance | BindingFlags.NonPublic)?
                .GetValue(activeTaskEditor) as Delegate;
            var callbackAcceptsEditor = currentEditorCallback?.DynamicInvoke(activeTaskEditor) as bool?;
            var boardOperationState = typeof(BoardView).GetField("operationState", BindingFlags.Instance | BindingFlags.NonPublic)?
                .GetValue(window.GetVisualDescendants().OfType<BoardView>().Single());
            var operationToken = (CancellationToken)(boardOperationState?.GetType().GetProperty("OperationToken")?.GetValue(boardOperationState)
                ?? CancellationToken.None);
            var operationAlive = boardOperationState?.GetType().GetProperty("IsAlive")?.GetValue(boardOperationState);
            Expect(ReferenceEquals(activeSave, editorSave) && Equals(currentSelection, editorTask.Id) && callbackAcceptsEditor == true,
                $"the task editor callback lost current selection after refresh: sameSave={ReferenceEquals(activeSave, editorSave)}; selection={currentSelection}; accepted={callbackAcceptsEditor}");
            Expect(!operationToken.IsCancellationRequested && Equals(operationAlive, true),
                $"the board write state was invalid before stale save: canceled={operationToken.IsCancellationRequested}; alive={operationAlive}");
            var writesBeforeStaleSave = fixture.Snapshot().WriteRequests;
            Wait(() => editorSave.IsEnabled,
                $"the native stale-save button stayed disabled: {editorStatus.Text}; action={Find<TextBlock>(window, "Task action status").Text}");
            fixture.Send("fail-next-task-detail-read-and-hold-retry");
            fixture.WaitFor("task-detail-read-failure-armed");
            Click(window, "Save task fields");
            Wait(() => Find<TextBlock>(window, "Task action status").Text != "Saving task action…",
                $"the native stale save stayed in progress: enabled={editorSave.IsEnabled}; status={editorStatus.Text}; board={Find<TextBlock>(window, "Board status").Text}; snapshot={fixture.Snapshot()}");
            var staleWriteStarted = fixture.Snapshot();
            Expect(staleWriteStarted.WriteRequests == writesBeforeStaleSave + 1,
                $"the native stale save did not reach the backend: enabled={editorSave.IsEnabled}; status={editorStatus.Text}; action={Find<TextBlock>(window, "Task action status").Text}; before={writesBeforeStaleSave}; after={staleWriteStarted.WriteRequests}");
            var stalePatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Draft kept after peer update");
            Expect(stalePatch.GetProperty("status").GetInt32() == 409,
                $"the backend did not reject the competing edit with HTTP {stalePatch.GetProperty("status").GetInt32()}");
            var failedConflictRead = fixture.WaitForPumping("task-detail-read-failed",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Expect(failedConflictRead.GetProperty("status").GetInt32() == 503,
                "the conflict-detail fixture did not fail its GET");
            var heldConflictRetry = fixture.WaitForPumping("held-task-detail-read",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            Expect(heldConflictRetry.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}",
                "the stale conflict retry did not issue a fresh detail GET");
            Wait(() => editorStatus.Text?.Contains("current version could not be loaded", StringComparison.Ordinal) == true &&
                !editorSave.IsEnabled && !Find<Button>(window, "Reapply my draft").IsVisible,
                "the failed conflict GET did not keep Save and Reapply disabled while the post-conflict retry was held");
            fixture.Send("release-task-detail-response", oldBoardDetail.GetProperty("requestId").GetInt32());
            fixture.WaitForPumping("released-task-detail-response",
                message => message.GetProperty("requestId").GetInt32() == oldBoardDetail.GetProperty("requestId").GetInt32());
            Expect(editorTitle.Text == "Draft kept after peer update" && !editorSave.IsEnabled &&
                !Find<Button>(window, "Reapply my draft").IsVisible &&
                fixture.Snapshot().WriteRequests == writesBeforeStaleSave + 1,
                "the pre-conflict board response became a winner, discarded the draft, enabled Save, or repeated PATCH");
            fixture.Send("release-task-detail-reads");
            fixture.WaitForPumping("released-task-detail-read");
            Wait(() => editorStatus.Text?.Contains("reapply your draft", StringComparison.OrdinalIgnoreCase) == true,
                $"the native editor did not surface a conditional stale-edit conflict: {editorStatus.Text}; action={Find<TextBlock>(window, "Task action status").Text}; board={Find<TextBlock>(window, "Board status").Text}; currentEditor={window.GetVisualDescendants().FirstOrDefault(control => control.GetType().Name == "TaskEditor") is { } currentTaskEditor && ReferenceEquals(currentTaskEditor, activeTaskEditor)}; currentSelection={typeof(BoardView).GetField("selectedTaskId", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(window.GetVisualDescendants().OfType<BoardView>().Single())}; snapshot={fixture.Snapshot()}");
            Console.WriteLine("WORKSPACE stale edit surfaced");
            Expect(editorTitle.Text == "Draft kept after peer update", "the stale conflict did not retain the user draft");
            var conflictLabel = Find<TextBlock>(window, "Task edit conflict server version");
            Expect(conflictLabel.Text?.Contains("Peer winner", StringComparison.Ordinal) == true,
                "the stale conflict did not show the competing server version");
            Console.WriteLine("WORKSPACE conflict fields reviewed");
            Expect(fixture.Snapshot().WriteRequests == writesBeforeStaleSave + 1,
                "a stale edit caused an automatic second PATCH");
            fixture.Send("owner-edit-task", editorTask.Id, "Peer winner two");
            Expect(fixture.WaitFor("owner-edit-result").GetProperty("status").GetInt32() == 200,
                "the second competing edit could not change the server after explicit reapply");
            var writesBeforeSecondStaleSave = fixture.Snapshot().WriteRequests;
            try { Click(window, "Reapply my draft"); }
            catch (Exception error) { throw new Exception(error.ToString(), error); }
            Console.WriteLine("WORKSPACE draft reapply clicked");
            Expect(editorTitle.Text == "Draft kept after peer update", "explicit reapply discarded the task draft");
            Click(window, "Save task fields");
            var repeatedStalePatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Draft kept after peer update");
            Expect(repeatedStalePatch.GetProperty("status").GetInt32() == 409,
                "a second competing edit was not rejected after explicit reapply");
            Wait(() => editorStatus.Text?.Contains("reapply your draft", StringComparison.OrdinalIgnoreCase) == true,
                "the second stale-edit race did not offer another explicit review");
            Expect(fixture.Snapshot().WriteRequests == writesBeforeSecondStaleSave + 1 &&
                Find<TextBlock>(window, "Task edit conflict server version").Text?.Contains("Peer winner two", StringComparison.Ordinal) == true,
                $"the second peer winner was not shown or the stale PATCH was automatically retried: writes={fixture.Snapshot().WriteRequests}, before={writesBeforeSecondStaleSave}, conflict={Find<TextBlock>(window, "Task edit conflict server version").Text}");
            Click(window, "Reload server version");
            Expect(editorTitle.Text == "Peer winner two" && !editorSave.IsEnabled,
                "explicit reload did not discard the old draft and retain the second peer version");
            Expect(Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title == "Peer winner two",
                "the explicit reload did not match a fresh server GET");
            editorTitle.Text = "Draft kept after peer update";
            Wait(() => editorSave.IsEnabled, "the explicitly reviewed editor draft did not enable Save");
            Click(window, "Save task fields");
            var reviewedPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Draft kept after peer update");
            Expect(reviewedPatch.GetProperty("status").GetInt32() == 200,
                $"the explicitly reviewed draft did not use the refreshed hash: HTTP {reviewedPatch.GetProperty("status").GetInt32()}");
            var reviewedBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => (editorStatus.Text is "Task fields saved." or "Task fields loaded from the server.") &&
                !OperationStateFlag(reviewedBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                $"the explicit reapply did not allow a deliberate second save: {editorStatus.Text}; action={Find<TextBlock>(window, "Task action status").Text}; board={Find<TextBlock>(window, "Board status").Text}; snapshot={fixture.Snapshot()}");
            Console.WriteLine("WORKSPACE draft reapply saved");
            Expect(Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title == "Draft kept after peer update",
                "the explicit reapply did not persist the reviewed draft");
            Console.WriteLine("WORKSPACE reapply GET verified");
            Wait(() => ReferenceEquals(editorTitle, FindOrNull<TextBox>(window, "Edit task title")),
                "the successful same-task reapply refresh replaced the native editor instance");
            Console.WriteLine("WORKSPACE editor instance retained");

            editorTitle.Text = "Reapplied draft succeeds";
            fixture.Send("owner-edit-task", editorTask.Id, "Peer winner three");
            Expect(fixture.WaitFor("owner-edit-result").GetProperty("status").GetInt32() == 200,
                "the competing session could not create the reapply success conflict");
            Wait(() => !OperationStateFlag(reviewedBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id) &&
                editorSave.IsEnabled && ReferenceEquals(editorSave, Find<Button>(window, "Save task fields")),
                "the fresh editor receipt did not settle before the competing-save scenario");
            Click(window, "Save task fields");
            var reapplyConflict = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Reapplied draft succeeds");
            Expect(reapplyConflict.GetProperty("status").GetInt32() == 409,
                "the reapply success scenario did not first surface a real stale edit");
            Wait(() => editorStatus.Text?.Contains("reapply your draft", StringComparison.OrdinalIgnoreCase) == true &&
                Find<TextBlock>(window, "Task edit conflict server version").Text?.Contains("Peer winner three", StringComparison.Ordinal) == true,
                "the latest peer detail was not ready for explicit reapply");
            var writesBeforeSuccessfulReapply = fixture.Snapshot().WriteRequests;
            Click(window, "Reapply my draft");
            Expect(editorTitle.Text == "Reapplied draft succeeds" && editorSave.IsEnabled,
                "explicit reapply changed the retained draft or did not enable Save");
            Click(window, "Save task fields");
            var successfulReapplyPatch = fixture.WaitForPumping("task-patch-responded",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}" &&
                    message.GetProperty("title").GetString() == "Reapplied draft succeeds");
            Expect(successfulReapplyPatch.GetProperty("status").GetInt32() == 200,
                "the explicitly reapplied draft did not save without another peer race");
            var successfulReapplyBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => (editorStatus.Text is "Task fields saved." or "Task fields loaded from the server.") && !editorSave.IsEnabled &&
                !OperationStateFlag(successfulReapplyBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                "the successful reapply receipt did not settle the unchanged editor draft");
            Expect(Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult().Task.Title == "Reapplied draft succeeds" &&
                fixture.Snapshot().WriteRequests == writesBeforeSuccessfulReapply + 1,
                "the successful reapply was not persisted exactly once and verified by a separate GET");

            var titleBeforeHeldSave = editorTitle.Text;
            var descriptionBeforeHeldSave = editorDescription.Text;
            var heldSaveEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            var baseHashBeforeHeldSave = heldSaveEditor.GetType().GetField("baseHash", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(heldSaveEditor)?.ToString();
            editorTitle.Text = "Submitted while typing";
            fixture.Send("hold-next-task-patch");
            fixture.WaitFor("armed-task-patch");
            Console.WriteLine("WORKSPACE patch hold armed");
            Wait(() => editorSave.IsEnabled, "the task editor did not become available for the held save");
            Console.WriteLine("WORKSPACE held save enabled");
            Expect(ReferenceEquals(editorSave, FindOrNull<Button>(window, "Save task fields")),
                "the task editor was detached before its held save");
            try { editorSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent)); }
            catch (Exception error) { throw new Exception(error.ToString(), error); }
            var heldEdit = fixture.WaitForPumping("held-task-patch");
            Expect(heldEdit.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}", "the field editor PATCH targeted a different task");
            editorTitle.Text = titleBeforeHeldSave;
            fixture.Send("hold-task-detail-reads");
            fixture.WaitFor("armed-task-detail-reads");
            fixture.Send("release-task-patch");
            fixture.WaitForPumping("released-task-patch");
            fixture.WaitForPumping("held-task-detail-read",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{editorTask.Id}");
            fixture.Send("release-task-detail-reads");
            fixture.WaitForPumping("released-task-detail-read");
            var heldSaveBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => editorStatus.Text == "Save confirmed. Your newer draft is still here." &&
                !OperationStateFlag(heldSaveBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                "the held save receipt did not finish its confirmed GET");
            var activeHeldSaveEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            var appliedReadBeforeRefresh = (long)activeHeldSaveEditor.GetType().GetField("appliedReadSequence", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(activeHeldSaveEditor)!;
            var readsBeforeFollowupRefresh = fixture.Snapshot().TaskDetailReads;
            Click(window, "Refresh tasks");
            Wait(() => fixture.Snapshot().TaskDetailReads > readsBeforeFollowupRefresh,
                "the ordinary post-receipt refresh did not start a task detail GET");
            Wait(() => (long)window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor")
                    .GetType().GetField("appliedReadSequence", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(
                        window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor"))! > appliedReadBeforeRefresh &&
                ReferenceEquals(editorTitle, Find<TextBox>(window, "Edit task title")) &&
                editorTitle.Text == titleBeforeHeldSave && editorDescription.Text == descriptionBeforeHeldSave &&
                editorStatus.Text == "Save confirmed. Your newer draft is still here." && editorSave.IsEnabled &&
                !OperationStateFlag(heldSaveBoard, "IsConfirmedPending", ownerProject.Id, editorTask.Id),
                "the subsequent ordinary refresh lost the title-only A-to-B-to-A draft or its original save base");
            var heldSaveReceipt = Task.Run(() => api.GetTaskDetailAsync(editorTask.Id)).GetAwaiter().GetResult();
            var latestHeldSaveEditor = window.GetVisualDescendants().Single(control => control.GetType().Name == "TaskEditor");
            var latestEditorHash = latestHeldSaveEditor.GetType().GetField("baseHash", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(latestHeldSaveEditor)?.ToString();
            Expect(ReferenceEquals(heldSaveEditor, latestHeldSaveEditor) &&
                heldSaveReceipt.Task.Title == "Submitted while typing" && heldSaveReceipt.Task.Description == descriptionBeforeHeldSave &&
                latestEditorHash == baseHashBeforeHeldSave,
                "the pending PATCH did not save the submitted field snapshot");

            var detachedEditorSave = editorSave;
            FindListContaining(window, "Native control task").SelectedItem = uiTask;
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the board did not switch away from the edited task");
            Wait(() => Find<ComboBox>(window, "Edit task assignee").Items.Count > 1,
                "the new task editor did not finish loading its assignees");
            Expect(!ReferenceEquals(detachedEditorSave, Find<Button>(window, "Save task fields")),
                "switching tasks retained the former editor Save control");
            var beforeDetachedEditorSave = fixture.Snapshot();
            detachedEditorSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Dispatcher.UIThread.RunJobs();
            Expect(fixture.Snapshot() == beforeDetachedEditorSave,
                $"a detached editor Save issued a request after switching tasks: before={beforeDetachedEditorSave}; after={fixture.Snapshot()}");

            newTitle.Text = "Native control subtask";
            Click(window, "Create subtask");
            WaitForAction(window, "Subtask created.", "Create subtask");
            Wait(() => Inspector(window).Text?.Contains("Native control subtask", StringComparison.Ordinal) == true,
                "the native create-subtask control did not refresh the selected task");
            var uiDetail = Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult();
            var uiSubtask = uiDetail.Subtasks.Single(task => task.Title == "Native control subtask");
            Expect(uiSubtask.ParentId == uiTask.Id, "the native subtask control did not use the selected task ID");
            Expect(Inspector(window).Text?.Contains($"#{uiSubtask.Number} Native control subtask", StringComparison.Ordinal) == true,
                "the native inspector did not show the open subtask number");

            Find<ComboBox>(window, "Move task status").SelectedItem = "todo";
            Click(window, "Move task");
            WaitForAction(window, "Task moved.", "Move task");
            Wait(() => FindTask(window, "Native control task")?.Status == "todo",
                "the native move control did not place the task in its selected column");
            Expect(Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Task.Status == "todo",
                "the native move control did not persist the selected status");

            FindListContaining(window, "Native control subtask").SelectedItem = FindTask(window, "Native control subtask");
            Wait(() => Inspector(window).Text?.StartsWith($"#{uiSubtask.Number} Native control subtask", StringComparison.Ordinal) == true,
                "the native subtask could not be selected for position placement");
            Find<ComboBox>(window, "Move task status").SelectedItem = "todo";
            Find<ComboBox>(window, "Move before task number").SelectedItem =
                Find<ComboBox>(window, "Move before task number").Items.OfType<TaskView>().Single(task => task.Id == uiTask.Id);
            Click(window, "Move task");
            WaitForAction(window, "Task moved.", "Move task");
            var todoOrder = Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult()
                .Where(task => task.Status == "todo").OrderBy(task => task.Rank).ThenBy(task => task.Number).ToArray();
            var todoIds = todoOrder.Select(task => task.Id).ToArray();
            var subtaskPosition = Array.IndexOf(todoIds, uiSubtask.Id);
            var taskPosition = Array.IndexOf(todoIds, uiTask.Id);
            Expect(subtaskPosition >= 0 && taskPosition >= 0 && subtaskPosition < taskPosition,
                "the native optional position chooser did not place the subtask before its selected task");
            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.StartsWith($"#{uiTask.Number} Native control task", StringComparison.Ordinal) == true,
                "the native task could not be reselected after position placement");

            var writeBeforeHeldComment = fixture.Snapshot();
            fixture.Send("hold-next-comment-write");
            fixture.WaitFor("armed-comment-write");
            Find<TextBox>(window, "Task comment draft").Text = "Submitted draft A";
            Click(window, "Add comment");
            var heldComment = fixture.WaitForPumping("held-comment-write");
            Expect(heldComment.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments",
                "the held native comment targeted a different task");
            FindListContaining(window, "Native control subtask").SelectedItem = FindTask(window, "Native control subtask");
            Wait(() => Inspector(window).Text?.Contains("Native control subtask", StringComparison.Ordinal) == true,
                "the native inspector did not switch while the comment write was pending");
            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.StartsWith($"#{uiTask.Number} Native control task", StringComparison.Ordinal) == true,
                "the native inspector did not return to the comment target");
            Find<TextBox>(window, "Task comment draft").Text = "Newer draft B";
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "the native comment control allowed a duplicate write to the same target");
            fixture.Send("release-comment-write");
            fixture.WaitFor("released-comment-write");
            Wait(() => Inspector(window).Text?.Contains("Submitted draft A", StringComparison.Ordinal) == true,
                "the accepted native comment was not recovered from server detail");
            Expect(Find<TextBox>(window, "Task comment draft").Text == "Newer draft B",
                "the completed comment write erased newer text entered while it was pending");
            var heldCommentDetail = Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult();
            Expect(heldCommentDetail.Comments.Count(comment => comment.Body == "Submitted draft A") == 1 &&
                heldCommentDetail.Comments.All(comment => comment.Body != "Newer draft B"),
                "the held UI comment did not persist exactly once against its original task");
            Expect(fixture.Snapshot().WriteRequests == writeBeforeHeldComment.WriteRequests + 1,
                "the held UI comment issued more than one write request");

            var ambiguousBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            Wait(() => Find<Button>(window, "Add comment").IsEnabled &&
                !OperationStateFlag(ambiguousBoard, "IsConfirmedPending", ownerProject.Id, uiTask.Id),
                "the previous accepted comment did not finish its confirmed-target inspection before the malformed response case");
            fixture.Send("hold-task-detail-reads");
            fixture.WaitFor("armed-task-detail-reads");
            fixture.Send("corrupt-next-comment-response");
            fixture.WaitFor("comment-response-corruption-armed");
            var ambiguousCommentBody = $"Committed with lost response {Guid.NewGuid():N}";
            Find<TextBox>(window, "Task comment draft").Text = ambiguousCommentBody;
            var beforeAmbiguousComment = fixture.Snapshot();
            Click(window, "Add comment");
            var corruptedComment = fixture.WaitForPumping("comment-response-corrupted", message =>
                message.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments" &&
                message.GetProperty("body").GetString() == ambiguousCommentBody);
            var readFloor = corruptedComment.GetProperty("readFloor").GetInt32();
            var heldRecoveryRead = fixture.WaitForPumping("held-task-detail-read", message =>
                message.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}" &&
                message.GetProperty("readId").GetInt32() > readFloor);
            Expect(heldRecoveryRead.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}" &&
                heldRecoveryRead.GetProperty("readId").GetInt32() > readFloor,
                "an ambiguous comment response did not trigger a task inspection");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains(
                "result is unknown", StringComparison.Ordinal) == true,
                "the malformed success response was not reported as an unknown write outcome");
            var selectedWriteTask = typeof(BoardView).GetField("selectedTaskId", BindingFlags.Instance | BindingFlags.NonPublic)!
                .GetValue(ambiguousBoard);
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                $"an ambiguous comment outcome allowed a retry before server inspection; status={Find<TextBlock>(window, "Task action status").Text}; " +
                $"board={Find<TextBlock>(window, "Board status").Text}; detail={Find<TextBlock>(window, "Task inspector").Text}; " +
                $"selected={selectedWriteTask}; target={uiTask.Id}");
            var ambiguousRetryWriteCount = fixture.Snapshot().WriteRequests;
            Click(window, "Add comment");
            Expect(fixture.Snapshot().WriteRequests == ambiguousRetryWriteCount,
                "the ambiguous comment outcome issued a second POST when retry was attempted");
            fixture.Send("release-task-detail-reads");
            Expect(corruptedComment.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments" &&
                corruptedComment.GetProperty("commentId").GetString() is { Length: > 0 },
                "the TS fixture did not commit the comment before corrupting its response");
            Wait(() => Inspector(window).Text?.Contains(ambiguousCommentBody, StringComparison.Ordinal) == true &&
                Find<Button>(window, "Add comment").IsEnabled,
                "the ambiguous write did not recover through a fresh server inspection");
            var afterAmbiguousComment = fixture.Snapshot();
            var recoveredCommentDetail = Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult();
            Expect(afterAmbiguousComment.WriteRequests == beforeAmbiguousComment.WriteRequests + 1 &&
                afterAmbiguousComment.ProjectReads > beforeAmbiguousComment.ProjectReads &&
                afterAmbiguousComment.TaskDetailReads > readFloor &&
                recoveredCommentDetail.Comments.Count(comment => comment.Body == ambiguousCommentBody) == 1,
                "the malformed success response caused a second POST or failed to recover through reads");

            fixture.Send("hold-next-task-detail-response");
            fixture.WaitFor("armed-task-detail-response");
            var oldDetailRead = (Task)typeof(BoardView).GetMethod("LoadDetailAsync", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(ambiguousBoard, [uiTask.Id])!;
            var staleDetailResponse = fixture.WaitForPumping("held-task-detail-response");
            Expect(staleDetailResponse.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}",
                "the stale held detail response targeted a different task");
            fixture.Send("hold-next-workspace-read");
            fixture.WaitFor("armed-workspace-read");
            fixture.Send("corrupt-next-comment-response");
            fixture.WaitFor("comment-response-corruption-armed");
            Find<TextBox>(window, "Task comment draft").Text = "New uncertain revision";
            Dispatcher.UIThread.RunJobs();
            Click(window, "Add comment");
            var corruptedNewRevision = fixture.WaitFor("comment-response-corrupted");
            Expect(corruptedNewRevision.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments",
                "the newer uncertain comment targeted a different task");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains("result is unknown", StringComparison.Ordinal) == true,
                "the newer malformed comment response was not reported as uncertain");
            fixture.WaitForPumping("held-workspace-read");
            fixture.Send("release-task-detail-response");
            fixture.WaitFor("released-task-detail-response");
            PumpUntilCompleted(oldDetailRead);
            Expect(OperationStateFlag(ambiguousBoard, "IsUncertain", ownerProject.Id, uiTask.Id) && !Find<Button>(window, "Add comment").IsEnabled,
                "a detail response started before the uncertain write unlocked that task target");
            fixture.Send("release-workspace-read");
            fixture.WaitFor("released-workspace-read");
            Wait(() => Find<Button>(window, "Add comment").IsEnabled &&
                Inspector(window).Text?.Contains("New uncertain revision", StringComparison.Ordinal) == true,
                "a post-failure detail inspection did not release the task-specific uncertain target");

            fixture.Send("hold-next-task-list-response");
            fixture.WaitFor("armed-task-list-response");
            Click(window, "Refresh tasks");
            var oldTaskListResponse = fixture.WaitForPumping("held-task-list-response");
            Expect(oldTaskListResponse.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks",
                "the stale project task list came from a different project");
            fixture.Send("corrupt-next-task-response");
            fixture.WaitFor("task-response-corruption-armed");
            fixture.Send("hold-next-workspace-read");
            fixture.WaitFor("armed-workspace-read");
            var beforeAmbiguousCreate = fixture.Snapshot();
            newTitle.Text = "Committed task with lost response";
            Dispatcher.UIThread.RunJobs();
            Click(window, "Create task");
            fixture.WaitFor("task-response-corrupted");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains("result is unknown", StringComparison.Ordinal) == true,
                "the malformed create response was not reported as an unknown write outcome");
            fixture.Send("release-task-list-response");
            fixture.WaitFor("released-task-list-response");
            fixture.WaitForPumping("held-workspace-read");
            Expect(OperationStateFlag(ambiguousBoard, "IsUncertain", ownerProject.Id, "") && !Find<Button>(window, "Create task").IsEnabled,
                "a project task list started before an uncertain create unlocked the project target");
            fixture.Send("release-workspace-read");
            fixture.WaitFor("released-workspace-read");
            Wait(() => FindTask(window, "Committed task with lost response") is not null &&
                Find<Button>(window, "Create task").IsEnabled,
                "a fresh task-list inspection did not recover the uncertain create target");
            Expect(fixture.Snapshot().WriteRequests == beforeAmbiguousCreate.WriteRequests + 1 &&
                Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult()
                    .Count(task => task.Title == "Committed task with lost response") == 1,
                "the uncertain create was duplicated or not recovered through a fresh list read");

            Find<TextBox>(window, "Task comment draft").Text = "  whitespace draft  ";
            Dispatcher.UIThread.RunJobs();
            var beforeWhitespaceWrite = fixture.Snapshot();
            Click(window, "Add comment");
            WaitForAction(window, "Comment added.", "Add comment");
            Wait(() => Find<TextBox>(window, "Task comment draft").Text == "",
                "the normalized comment draft did not clear after the successful write");
            Expect(Find<TextBox>(window, "Task comment draft").Text == "",
                $"an unchanged comment draft with outer whitespace was not cleared after normalization; text='{Find<TextBox>(window, "Task comment draft").Text}', status='{Find<TextBlock>(window, "Task action status").Text}'");
            Expect(Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                .Count(comment => comment.Body == "whitespace draft") == 1 &&
                fixture.Snapshot().WriteRequests == beforeWhitespaceWrite.WriteRequests + 1,
                "the whitespace comment was not normalized and persisted exactly once");

            fixture.Send("hold-next-comment-response");
            fixture.WaitFor("armed-comment-response");
            Find<TextBox>(window, "Task comment draft").Text = "Committed before Account switch";
            var beforeInterruptedWrite = fixture.Snapshot();
            Click(window, "Add comment");
            var committedHeldResponse = fixture.WaitForPumping("held-comment-response");
            Expect(committedHeldResponse.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments",
                "the held committed comment response targeted a different task");
            fixture.Send("hold-next-task-detail-read");
            fixture.WaitFor("armed-task-detail-read");
            Click(window, "Account");
            Wait(() =>
            {
                return !OperationStateFlag(ambiguousBoard, "IsBusy", ownerProject.Id, uiTask.Id) &&
                    OperationStateFlag(ambiguousBoard, "IsUncertain", ownerProject.Id, uiTask.Id);
            }, "an interrupted committed POST did not retain its uncertain target while Account was open");
            Click(window, "Workspace");
            var interruptedRecovery = fixture.WaitForPumping("held-task-detail-read");
            Expect(interruptedRecovery.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}",
                "returning from Account did not hold the target task inspection");
            var writesBeforeBlockedRetry = fixture.Snapshot().WriteRequests;
            Find<TextBox>(window, "Task comment draft").Text = "Explicit retry after inspection";
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "an interrupted POST allowed a second write before recovery inspection completed");
            Click(window, "Add comment");
            Expect(fixture.Snapshot().WriteRequests == writesBeforeBlockedRetry,
                "clicking the blocked comment control issued another POST");
            fixture.Send("release-task-detail-read");
            fixture.WaitFor("released-task-detail-read");
            Wait(() => Find<Button>(window, "Add comment").IsEnabled &&
                Inspector(window).Text?.Contains("Committed before Account switch", StringComparison.Ordinal) == true,
                "the fresh detail inspection did not release the interrupted write target");
            fixture.Send("release-comment-response");
            fixture.WaitFor("released-comment-response");
            Click(window, "Add comment");
            WaitForAction(window, "Comment added.", "Add comment");
            Expect(fixture.Snapshot().WriteRequests == beforeInterruptedWrite.WriteRequests + 2 &&
                Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                    .Count(comment => comment.Body == "Committed before Account switch") == 1 &&
                Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                    .Count(comment => comment.Body == "Explicit retry after inspection") == 1,
                "the Account round trip duplicated or lost the committed comment instead of requiring an explicit resubmit");

            fixture.Send("hold-next-comment-response");
            fixture.WaitFor("armed-comment-response");
            Find<TextBox>(window, "Task comment draft").Text = "Committed before project and org switches";
            var beforeScopeSwitchWrite = fixture.Snapshot();
            Click(window, "Add comment");
            fixture.WaitForPumping("held-comment-response");
            SelectProject(projects, granteeProject.Id);
            Wait(() => FindTask(window, "Grantee task") is not null && projects.IsEnabled,
                "the project B board did not load while project A's comment response was held");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, "Native control task") is not null && projects.IsEnabled,
                "project A did not recreate while its comment response was held");
            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the project A task did not inspect after the board was recreated");
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "the recreated project A board forgot the in-flight write target");
            var beforeProjectSwitchClick = fixture.Snapshot();
            Find<TextBox>(window, "Task comment draft").Text = "Must wait through project A-B-A";
            Click(window, "Add comment");
            Expect(fixture.Snapshot() == beforeProjectSwitchClick,
                "the project A-B-A board sent a second comment while the original POST was held");

            SelectOrg(organisations, fixture.Ready.SecondarySlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the second grantee org did not retain the shared project during the pending write");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, "Native control task") is not null && projects.IsEnabled,
                "the same project did not reopen through the second grantee org");
            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the shared project task did not inspect through the second org");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the first grantee org did not regain the shared project during the pending write");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, "Native control task") is not null && projects.IsEnabled,
                "project A did not reopen through the original grantee org");
            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the original org task did not inspect after project A-B-A and org A-B-A");
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "switching orgs cleared the pending shared project write target");
            fixture.Send("hold-next-task-detail-read");
            fixture.WaitFor("armed-task-detail-read");
            fixture.Send("release-comment-response");
            var refreshedScopeDetail = fixture.WaitForPumping("held-task-detail-read");
            Expect(refreshedScopeDetail.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}",
                "the pending project write did not inspect its task after its POST committed");
            var beforeConfirmedScopeRetry = fixture.Snapshot();
            Find<TextBox>(window, "Task comment draft").Text = "Must wait for confirmed write inspection";
            Click(window, "Add comment");
            Expect(!Find<Button>(window, "Add comment").IsEnabled && fixture.Snapshot() == beforeConfirmedScopeRetry,
                "a confirmed write allowed a second POST before the recreated board's detail inspection completed");
            fixture.Send("release-task-detail-read");
            fixture.WaitFor("released-task-detail-read");
            Wait(() => Find<Button>(window, "Add comment").IsEnabled &&
                Inspector(window).Text?.Contains("Committed before project and org switches", StringComparison.Ordinal) == true,
                "the fresh detail inspection did not release the shared confirmed write target");
            Find<TextBox>(window, "Task comment draft").Text = "Explicit retry after project and org switches";
            Click(window, "Add comment");
            WaitForAction(window, "Comment added.", "Add comment");
            Expect(fixture.Snapshot().WriteRequests == beforeScopeSwitchWrite.WriteRequests + 2 &&
                Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                    .Count(comment => comment.Body == "Committed before project and org switches") == 1 &&
                Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                    .Count(comment => comment.Body == "Explicit retry after project and org switches") == 1,
                "the project and org round trips lost or duplicated the committed comment");

            Wait(() => Find<Button>(window, "Add comment").IsEnabled,
                "the project and org write inspection did not settle before the create-read race");
            var orgDetachedTitle = Find<TextBox>(window, "Edit task title");
            orgDetachedTitle.Text = "Draft before org switch";
            Wait(() => Find<Button>(window, "Save task fields").IsEnabled,
                "the editor draft was not available before switching organisations");
            var orgDetachedSave = Find<Button>(window, "Save task fields");
            SelectOrg(organisations, fixture.Ready.SecondarySlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the second grantee organisation did not retain the shared project");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTaskById(window, uiTask.Id) is not null && projects.IsEnabled,
                "the shared project did not reopen after switching organisations");
            FindListContainingTaskId(window, uiTask.Id).SelectedItem = FindTaskById(window, uiTask.Id);
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the task did not reopen after switching organisations");
            Wait(() => Find<ComboBox>(window, "Edit task assignee").Items.Count > 1,
                "the replacement editor did not finish loading its writers");
            var beforeOrgDetachedSave = fixture.Snapshot();
            orgDetachedSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Dispatcher.UIThread.RunJobs();
            Expect(fixture.Snapshot() == beforeOrgDetachedSave && Find<TextBox>(window, "Edit task title").Text == "Native control task",
                "the old organisation's editor saved its draft or changed the replacement editor");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the original grantee organisation did not regain the shared project");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTaskById(window, uiTask.Id) is not null && projects.IsEnabled,
                "the shared project did not return after switching organisations");
            FindListContainingTaskId(window, uiTask.Id).SelectedItem = FindTaskById(window, uiTask.Id);
            Wait(() => Inspector(window).Text?.Contains("Native control task", StringComparison.Ordinal) == true,
                "the task did not return after switching organisations");
            fixture.Send("hold-next-task-list-response");
            fixture.WaitFor("armed-task-list-response");
            Click(window, "Refresh tasks");
            var oldCreateList = fixture.WaitForPumping("held-task-list-response");
            Expect(oldCreateList.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks",
                "the pre-create list response came from a different project");
            var beforeCreateListRace = fixture.Snapshot();
            Find<TextBox>(window, "New task title").Text = "Created while an older list was held";
            fixture.Send("fail-workspace-read-after-current");
            fixture.WaitFor("armed-workspace-read-failure");
            Click(window, "Create task");
            var createResponse = fixture.WaitForTaskCreate("Created while an older list was held");
            Expect(createResponse.GetProperty("status").GetInt32() == 201 &&
                createResponse.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks",
                "the create POST did not commit while the older list was held");
            var freshTaskListAfterCreate = Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult();
            var createdDuringList = freshTaskListAfterCreate.SingleOrDefault(task => task.Title == "Created while an older list was held");
            Expect(createdDuringList is not null && createdDuringList.Id == createResponse.GetProperty("taskId").GetString(),
                $"the committed create was absent from a fresh HTTP list; response task ID={createResponse.GetProperty("taskId").GetString()}, " +
                $"request title={createResponse.GetProperty("title").GetString()}, list={string.Join("|", freshTaskListAfterCreate.Select(task => task.Title))}");
            fixture.Send("release-task-list-response");
            fixture.WaitFor("released-task-list-response");
            try
            {
                Wait(() => Find<TextBlock>(window, "Board status").Text?.Contains(
                        "Write confirmed, but the refresh failed", StringComparison.Ordinal) == true,
                    "the older list or queued workspace failure cleared the confirmed create state");
            }
            catch (Exception error)
            {
                throw new Exception($"{error.Message}; board={Find<TextBlock>(window, "Board status").Text}; " +
                    $"workspace={Find<TextBlock>(window, "Workspace status").Text}; " +
                    $"createEnabled={Find<Button>(window, "Create task").IsEnabled}; " +
                    $"createdVisible={FindTask(window, "Created while an older list was held") is not null}", error);
            }
            Expect(FindTask(window, "Created while an older list was held") is null &&
                !Find<Button>(window, "Create task").IsEnabled,
                "the old list exposed the task as refreshed or allowed a duplicate create");
            fixture.WaitFor("workspace-read-failed");
            var beforeCreateRetry = fixture.Snapshot();
            Click(window, "Refresh tasks");
            Wait(() => FindTask(window, "Created while an older list was held") is not null &&
                Find<Button>(window, "Create task").IsEnabled,
                "a GET-only retry did not find the created task and clear its confirmed refresh state");
            var afterCreateRetry = fixture.Snapshot();
            Expect(afterCreateRetry.WriteRequests == beforeCreateRetry.WriteRequests &&
                Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult()
                    .Count(task => task.Id == createdDuringList!.Id) == 1,
                "the confirmed create refresh retry issued another POST or lost the created task");

            Find<TextBox>(window, "Task comment draft").Text = "Native control comment";
            Click(window, "Add comment");
            WaitForAction(window, "Comment added.", "Add comment");
            Wait(() => Inspector(window).Text?.Contains("Native control comment", StringComparison.Ordinal) == true,
                "the native comment control did not show the confirmed comment");
            Expect(Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                .Any(comment => comment.Body == "Native control comment"), "the native comment control did not persist the comment");

            Click(window, "Take task");
            WaitForAction(window, "Task taken.", "Take task");
            Wait(() => Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Task.HolderId is not null,
                "the native take-task control did not set a server holder");
            Wait(() => Find<TextBlock>(window, "Task action status").Text == "Task taken.",
                "the native take-task action did not finish its UI continuation");
            fixture.Send("owner-checkout-task", uiTask.Id);
            var collision = fixture.WaitFor("owner-checkout-result");
            Expect(collision.GetProperty("status").GetInt32() == 409 && collision.GetProperty("reason").GetString() == "held",
                "a second account took a task already held through the native control");
            var letGoButton = Find<Button>(window, "Let go");
            Expect(letGoButton.IsEnabled,
                $"the native let-go control was disabled before click; action={Find<TextBlock>(window, "Task action status").Text}");
            Click(window, "Let go");
            var releaseServed = fixture.WaitFor("task-release-served");
            Expect(releaseServed.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/release" &&
                releaseServed.GetProperty("status").GetInt32() == 200,
                $"the native let-go request was refused: {releaseServed}");
            Wait(() => Find<Button>(window, "Let go").IsEnabled,
                $"the native let-go action did not finish: {Find<TextBlock>(window, "Task action status").Text}");
            Expect(Find<TextBlock>(window, "Task action status").Text == "Task released.",
                $"the native let-go action did not report success: {Find<TextBlock>(window, "Task action status").Text}");
            Wait(() => Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Task.HolderId is null,
                $"the native let-go control did not clear the server holder; {Find<TextBlock>(window, "Task action status").Text}");
            Click(window, "Let go");
            var emptyHolderRefusal = fixture.WaitFor("task-release-served");
            Expect(emptyHolderRefusal.GetProperty("status").GetInt32() == 409 &&
                emptyHolderRefusal.GetProperty("reason").GetString() == "held" &&
                emptyHolderRefusal.GetProperty("holderId").GetString() == "",
                "the server did not return the empty holder value for a release of an unheld task");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains(
                "no longer held", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Let go").IsEnabled,
                "the native release refusal did not explain and recheck the empty holder state");

            Find<TextBox>(window, "Dependency task number").Text = uiSubtask.Number.ToString(System.Globalization.CultureInfo.InvariantCulture);
            Click(window, "Add blocker");
            WaitForAction(window, "Blocker added.", "Add blocker");
            Wait(() => Inspector(window).Text?.Contains($"#{uiSubtask.Number}", StringComparison.Ordinal) == true,
                "the native dependency control did not show its blocker");
            Expect(Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Deps.Any(task => task.Id == uiSubtask.Id),
                "the native dependency control did not persist its blocker");

            FindListContaining(window, "Native control subtask").SelectedItem = FindTask(window, "Native control subtask");
            Wait(() => Inspector(window).Text?.StartsWith($"#{uiSubtask.Number} Native control subtask", StringComparison.Ordinal) == true,
                "the native subtask could not be selected for the cycle check");
            Find<TextBox>(window, "Dependency task number").Text = uiTask.Number.ToString(System.Globalization.CultureInfo.InvariantCulture);
            Find<TextBox>(window, "Task comment draft").Text = "Keep this draft after refusal";
            Click(window, "Add blocker");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains("cycle", StringComparison.OrdinalIgnoreCase) == true &&
                Find<Button>(window, "Add blocker").IsEnabled,
                "the native dependency control did not report the server's cycle refusal");
            Expect(Find<TextBox>(window, "Task comment draft").Text == "Keep this draft after refusal",
                "a refused task action discarded an unsent comment draft");

            FindListContaining(window, "Native control task").SelectedItem = FindTask(window, "Native control task");
            Wait(() => Inspector(window).Text?.StartsWith($"#{uiTask.Number} Native control task", StringComparison.Ordinal) == true,
                "the native parent task could not be reselected after the cycle refusal");
            Find<TextBox>(window, "Dependency task number").Text = uiSubtask.Number.ToString(System.Globalization.CultureInfo.InvariantCulture);
            Click(window, "Remove blocker");
            WaitForAction(window, "Blocker removed.", "Remove blocker");
            Wait(() => Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Deps.All(task => task.Id != uiSubtask.Id),
                "the native dependency control did not remove the blocker");

            Find<TextBox>(window, "Task comment draft").Text = "Keep draft after open-child refusal";
            Find<ComboBox>(window, "Move task status").SelectedItem = "done";
            Click(window, "Move task");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains(
                    $"Open child tasks: #{uiSubtask.Number}", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Move task").IsEnabled,
                "the native move control did not show the open child number after refusal");
            var childRefusalDraft = Find<TextBox>(window, "Task comment draft").Text;
            var childRefusalStatus = Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Task.Status;
            Expect(childRefusalDraft == "Keep draft after open-child refusal" && childRefusalStatus == "in_progress",
                $"the refused move changed the task or discarded its comment draft; status={childRefusalStatus}, " +
                $"draft={childRefusalDraft}, action={Find<TextBlock>(window, "Task action status").Text}");

            Find<TextBox>(window, "Task comment draft").Text = "Read-only comment draft";
            var beforeReadOnlyRefusal = fixture.Snapshot();
            fixture.Send("make-grantee-readonly");
            fixture.WaitFor("make-grantee-readonly");
            Expect(Task.Run(() => api.ListChatMessagesAsync(sharedProjectChannel.Id)).GetAwaiter().GetResult()
                .Any(message => message.Id == projectMessage.Id), "read-only chat history was not available");
            var refusedChatWrite = false;
            try { Task.Run(() => api.PostChatMessageAsync(sharedProjectChannel.Id, "read-only chat refusal")).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Status == 403) { refusedChatWrite = true; }
            Expect(refusedChatWrite, "the read-only project chat accepted a message write");
            Click(window, "Add comment");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains("does not have permission", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Add comment").IsEnabled,
                "a read-only project write was not distinguished from lost board access");
            Expect(Find<TextBox>(window, "Task comment draft").Text == "Read-only comment draft",
                "a read-only refusal discarded the comment draft");
            Expect(Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                .All(comment => comment.Body != "Read-only comment draft"), "a read-only comment unexpectedly reached the server");
            Wait(() => fixture.Snapshot() is var readOnlyRefresh &&
                readOnlyRefresh.ProjectReads > beforeReadOnlyRefusal.ProjectReads &&
                readOnlyRefresh.TaskDetailReads > beforeReadOnlyRefusal.TaskDetailReads,
                "a read-only write refusal did not promptly recheck project access and task detail");
            fixture.Send("restore-grantee-write");
            fixture.WaitFor("restore-grantee-write");

            fixture.Send("refuse-next-comment-for-step-up");
            fixture.WaitFor("step-up-write-refusal-armed");
            Find<TextBox>(window, "Task comment draft").Text = "Step-up refusal draft";
            Click(window, "Add comment");
            var stepUpRefusal = fixture.WaitFor("step-up-write-refused");
            Expect(stepUpRefusal.GetProperty("path").GetString() == $"/api/tasks/{uiTask.Id}/comments",
                "the step-up refusal targeted a different native task");
            Wait(() => Find<TextBlock>(window, "Task action status").Text?.Contains(
                "Open Account, choose Verify identity in browser, then return to the board and retry this action.", StringComparison.Ordinal) == true &&
                Find<Button>(window, "Add comment").IsEnabled,
                "step_up_required did not explain how to verify in the browser and retry");
            Expect(Find<TextBox>(window, "Task comment draft").Text == "Step-up refusal draft" &&
                Task.Run(() => api.GetTaskDetailAsync(uiTask.Id)).GetAwaiter().GetResult().Comments
                    .All(comment => comment.Body != "Step-up refusal draft"),
                "step_up_required discarded the draft or retried the refused write");
            Console.WriteLine("WORKSPACE native task controls verified against the TS backend");

            var createdTask = Task.Run(() => api.CreateTaskAsync(ownerProject.Id, "Native action task")).GetAwaiter().GetResult();
            Expect(createdTask.ProjectId == ownerProject.Id && createdTask.Title == "Native action task",
                "the typed create-task call did not return the backend task");
            var createdSubtask = Task.Run(() => api.CreateTaskAsync(ownerProject.Id, "Native action subtask", createdTask.Id))
                .GetAwaiter().GetResult();
            Expect(createdSubtask.ParentId == createdTask.Id, "the typed create-subtask call did not preserve its parent");
            var movedTask = Task.Run(() => api.MoveTaskAsync(createdTask.Id, "todo", null)).GetAwaiter().GetResult();
            Expect(movedTask.Status == "todo", "the typed move call did not return the moved task");
            var comment = Task.Run(() => api.AddCommentAsync(createdTask.Id, "Native API comment"))
                .GetAwaiter().GetResult();
            Expect(comment.TaskId == createdTask.Id && comment.Body == "Native API comment",
                "the typed comment call did not return the backend comment");
            Task.Run(() => api.SetDependencyAsync(createdTask.Id, fixture.Ready.OwnerTaskId, add: true)).GetAwaiter().GetResult();
            var linkedDetail = Task.Run(() => api.GetTaskDetailAsync(createdTask.Id)).GetAwaiter().GetResult();
            Expect(linkedDetail.Deps.Any(task => task.Id == fixture.Ready.OwnerTaskId),
                "the typed dependency add did not update task detail");
            Task.Run(() => api.SetDependencyAsync(createdTask.Id, fixture.Ready.OwnerTaskId, add: false)).GetAwaiter().GetResult();
            var unlinkedDetail = Task.Run(() => api.GetTaskDetailAsync(createdTask.Id)).GetAwaiter().GetResult();
            Expect(unlinkedDetail.Deps.All(task => task.Id != fixture.Ready.OwnerTaskId),
                "the typed dependency delete did not update task detail");
            var heldTask = Task.Run(() => api.CheckoutTaskAsync(createdTask.Id)).GetAwaiter().GetResult();
            var granteeWorkspace = Task.Run(() => api.GetWorkspaceAsync(fixture.Ready.GranteeSlug)).GetAwaiter().GetResult();
            Expect(heldTask.HolderId == granteeWorkspace.Me.Id && heldTask.CheckedOutAt is not null,
                "checkout did not return the server holder assignment");
            var releasedTask = Task.Run(() => api.ReleaseTaskAsync(createdTask.Id)).GetAwaiter().GetResult();
            Expect(releasedTask.HolderId is null && releasedTask.CheckedOutAt is null,
                "release did not return the cleared server holder assignment");
            var blockerConflict = false;
            try { Task.Run(() => api.CheckoutTaskAsync(fixture.Ready.OwnerTaskId)).GetAwaiter().GetResult(); }
            catch (ApiException error) when (error.Status == 409 && error.Reason == "deps_open" &&
                error.Open.SequenceEqual([fixture.Ready.BlockerTaskNumber])) { blockerConflict = true; }
            Expect(blockerConflict, "the typed API did not preserve the open-dependency move conflict");
            var createdOnBackend = Task.Run(() => api.ListTasksAsync(ownerProject.Id)).GetAwaiter().GetResult();
            Expect(createdOnBackend.Any(task => task.Id == createdTask.Id && task.Status == "in_progress") &&
                createdOnBackend.Any(task => task.Id == createdSubtask.Id && task.ParentId == createdTask.Id),
                "the real backend task list did not retain the created task and subtask");
            Task.Run(async () =>
            {
                using var realtimeLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(8));
                await using var updates = api.WatchOrgTasksAsync(granteeWorkspace.Org.Id, ownerProject.Id, realtimeLifetime.Token).GetAsyncEnumerator();
                Expect(await updates.MoveNextAsync() && updates.Current is null,
                    "the realtime watcher did not signal its initial connection");
                fixture.Send("comment-owner-parent");
                Expect(await updates.MoveNextAsync() &&
                    updates.Current == fixture.Ready.OwnerTaskId,
                    "the realtime watcher did not deliver the task change from the TS backend");
            }).GetAwaiter().GetResult();
            fixture.WaitFor("owner-commented");
            FindListContaining(window, fixture.Ready.OwnerTaskTitle).SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.OwnerTaskNumber} {fixture.Ready.OwnerTaskTitle}", StringComparison.Ordinal) == true,
                "the owner task was not selected before checking UI realtime delivery");
            Wait(() => Find<TextBlock>(window, "Realtime status").Text == "Live updates connected.",
                "the native board did not report an open organisation realtime connection");
            var realtimeObserved = Stopwatch.StartNew();
            fixture.Send("comment-owner-parent-ui");
            fixture.WaitFor("owner-commented");
            Wait(() => Inspector(window).Text?.Contains("Owner UI realtime comment", StringComparison.Ordinal) == true,
                "the other account's comment did not reach the native inspector over realtime");
            Expect(realtimeObserved.Elapsed < TimeSpan.FromSeconds(30),
                "the other account's comment appeared only after the 30-second fallback interval");

            fixture.Send("close-realtime-connections");
            fixture.WaitFor("realtime-connections-closed");
            var reconnectObserved = Stopwatch.StartNew();
            fixture.Send("comment-owner-parent-ui-reconnect");
            var reconnectComment = fixture.WaitFor("owner-commented").GetProperty("commentId").GetString();
            Wait(() => Inspector(window).Text?.Contains("Owner reconnect catch-up", StringComparison.Ordinal) == true &&
                Find<TextBlock>(window, "Realtime status").Text == "Live updates connected.",
                "the native workspace consumer did not reconnect and read a change made while offline");
            Expect(reconnectComment is { Length: > 0 } && reconnectObserved.Elapsed < TimeSpan.FromSeconds(30),
                "the native reconnect catch-up did not complete before the visible fallback interval");

            fixture.Send("remove-seeded-blocker");
            fixture.WaitFor("blocker-removed");
            var fallbackDetail = Task.Run(() => api.GetTaskDetailAsync(fixture.Ready.OwnerTaskId)).GetAwaiter().GetResult();
            Expect(fallbackDetail.Deps.All(task => task.Id != fixture.Ready.OwnerTaskId) &&
                fallbackDetail.Deps.All(task => task.Title != "Seeded blocker"),
                "the backend did not remove the seeded blocker before the fallback check");
            Expect(Inspector(window).Text?.Contains("Seeded blocker", StringComparison.Ordinal) == true,
                "the fixture edge mutation unexpectedly nudged the native inspector before fallback");
            var workspaceView = window.GetVisualDescendants().OfType<WorkspaceView>().Single();
            var refreshTimer = typeof(WorkspaceView)
                .GetField("refreshTimer", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(workspaceView);
            var refreshTimerEnabled = (bool?)refreshTimer?.GetType().GetProperty("IsEnabled")?.GetValue(refreshTimer);
            try
            {
                WaitForFallback(() => Inspector(window).Text?.Contains("Blockers: none", StringComparison.Ordinal) == true,
                    "the visible native board did not discover the edge change on its 30-second fallback");
            }
            catch (TimeoutException error)
            {
                throw new TimeoutException($"{error.Message}; windowVisible={window.IsVisible}; state={window.WindowState}; " +
                    $"timerEnabled={refreshTimerEnabled}; realtime={Find<TextBlock>(window, "Realtime status").Text}; " +
                    $"workspace={Find<TextBlock>(window, "Workspace status").Text}", error);
            }

            fixture.Send("add-activation-dependency");
            fixture.WaitFor("activation-dependency-added");
            workspaceView.WindowActivated();
            Wait(() => Inspector(window).Text?.Contains($"#{fixture.Ready.SubtaskNumber} Seeded subtask", StringComparison.Ordinal) == true,
                "window activation did not revalidate the task dependency edge");
            Console.WriteLine("WORKSPACE realtime, visible fallback and activation revalidation verified");

            Console.WriteLine("WORKSPACE typed task actions and realtime event verified against TS backend");

            fixture.Send("reject-next-websocket");
            var rejectedArmed = fixture.WaitFor("websocket-fault-armed");
            Expect(rejectedArmed.GetProperty("fault").GetString() == "reject",
                "the rejected-handshake fixture mode was not armed");
            var rejectedHandshake = false;
            Task.Run(async () =>
            {
                try
                {
                    using var rejectedLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                    await using var rejected = api.WatchOrgTasksAsync(granteeWorkspace.Org.Id, ownerProject.Id, rejectedLifetime.Token)
                        .GetAsyncEnumerator();
                    await rejected.MoveNextAsync();
                }
                catch (ApiException error) when (error.Kind == ApiErrorKind.Forbidden && error.Status == 403)
                {
                    rejectedHandshake = true;
                }
            }).GetAwaiter().GetResult();
            Expect(rejectedHandshake, "a rejected realtime handshake was retried or did not surface its 403");
            var rejectedServed = fixture.WaitFor("websocket-fault-served");
            Expect(rejectedServed.GetProperty("fault").GetString() == "reject" &&
                rejectedServed.GetProperty("status").GetInt32() == 403 &&
                rejectedServed.GetProperty("authenticated").GetBoolean(),
                "the fixture did not reject an authenticated WebSocket handshake with 403");

            fixture.Send("redirect-next-websocket");
            var redirectArmed = fixture.WaitFor("websocket-fault-armed");
            Expect(redirectArmed.GetProperty("fault").GetString() == "redirect",
                "the redirect fixture mode was not armed");
            var redirectedHandshakeFailed = false;
            Task.Run(async () =>
            {
                try
                {
                    using var redirectLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                    await using var redirected = api.WatchOrgTasksAsync(granteeWorkspace.Org.Id, ownerProject.Id, redirectLifetime.Token)
                        .GetAsyncEnumerator();
                    await redirected.MoveNextAsync();
                }
                catch (ApiException error) when (error.Kind == ApiErrorKind.Transport &&
                    error.InnerException is System.Net.WebSockets.WebSocketException)
                {
                    redirectedHandshakeFailed = true;
                }
            }).GetAwaiter().GetResult();
            var redirectServed = fixture.WaitFor("websocket-fault-served");
            Expect(redirectServed.GetProperty("fault").GetString() == "redirect" &&
                redirectServed.GetProperty("status").GetInt32() == 307 &&
                redirectServed.GetProperty("authenticated").GetBoolean(),
                "the fixture did not redirect an authenticated WebSocket handshake with 307");
            Expect(redirectedHandshakeFailed, "the authenticated 307 realtime handshake did not fail as expected");
            fixture.Send("redirect-target-state");
            var redirectTarget = fixture.WaitFor("redirect-target-state");
            Expect(redirectTarget.GetProperty("hits").GetInt32() == 0 && !redirectTarget.GetProperty("cookieSeen").GetBoolean(),
                "the redirected WebSocket handshake replayed the authenticated session cookie");

            Task.Run(async () =>
            {
                using var disconnectedLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(8));
                await using var disconnected = api.WatchOrgTasksAsync(granteeWorkspace.Org.Id, ownerProject.Id, disconnectedLifetime.Token)
                    .GetAsyncEnumerator();
                Expect(await disconnected.MoveNextAsync() && disconnected.Current is null,
                    "the reconnect check did not establish its first socket");
                fixture.Send("close-realtime-connections");
                fixture.WaitFor("realtime-connections-closed");
                var surfacedDisconnect = false;
                try { await disconnected.MoveNextAsync(); }
                catch (ApiException error) when (error.Kind == ApiErrorKind.Transport) { surfacedDisconnect = true; }
                Expect(surfacedDisconnect, "the watcher hid a dropped socket instead of returning control to its consumer");
                fixture.Send("comment-owner-parent");
                var offlineCommentId = fixture.WaitFor("owner-commented").GetProperty("commentId").GetString();
                await using var reconnected = api.WatchOrgTasksAsync(granteeWorkspace.Org.Id, ownerProject.Id, disconnectedLifetime.Token)
                    .GetAsyncEnumerator();
                Expect(await reconnected.MoveNextAsync() && reconnected.Current is null,
                    "the consumer could not establish a new watcher after a disconnect");
                var caughtUp = await api.GetTaskDetailAsync(fixture.Ready.OwnerTaskId);
                Expect(offlineCommentId is not null && caughtUp.Comments.Any(item =>
                    item.Id == offlineCommentId && item.Body == "Owner realtime comment"),
                    "a fresh read after consumer reconnect missed the change made while offline");
            }).GetAwaiter().GetResult();

            fixture.Send("prepare-membership-revalidation");
            var membership = fixture.WaitFor("membership-revalidation-ready");
            var membershipOrg = Task.Run(() => api.GetWorkspaceAsync(membership.GetProperty("slug").GetString()!))
                .GetAwaiter().GetResult();
            Expect(membershipOrg.Org.Id == membership.GetProperty("orgId").GetString() &&
                membershipOrg.Projects.Any(project => project.Id == ownerProject.Id),
                "the membership revalidation fixture did not grant the selected project");
            organisations.SelectedItem = null;
            var membershipWorkspaceView = window.GetVisualDescendants().OfType<WorkspaceView>().Single();
            var refreshedOrganisations = (Task)typeof(WorkspaceView).GetMethod("LoadOrganisationsAsync", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(membershipWorkspaceView, null)!;
            PumpUntilCompleted(refreshedOrganisations);
            Wait(() => organisations.Items.OfType<OrgView>().Any(org => org.Slug == membershipOrg.Org.Slug),
                "the native organisation picker did not reload the new revalidation membership");
            SelectOrg(organisations, membershipOrg.Org.Slug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the native workspace did not list the revalidation project");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the native board did not open the revalidation project");
            Wait(() => Find<TextBlock>(window, "Realtime status").Text == "Live updates connected.",
                "the native workspace consumer did not connect before 4401 revocation");
            var membershipOrgChannel = Task.Run(() => api.ListChatChannelsAsync(membershipOrg.Org.Slug)).GetAwaiter().GetResult()
                .Single(channel => channel.Kind == "org");
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null &&
                Find<ComboBox>(window, "Chat channel").Items.OfType<ChatChannel>().Any(channel => channel.Id == membershipOrgChannel.Id),
                "the native Chat view did not load channels for the selected membership org");
            nativeChannels = Find<ComboBox>(window, "Chat channel");
            nativeChannels.SelectedItem = nativeChannels.Items.OfType<ChatChannel>().Single(channel => channel.Id == membershipOrgChannel.Id);
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded.",
                "the native membership org channel did not load before member removal");
            var membershipRoot = Task.Run(() => api.PostChatMessageAsync(membershipOrgChannel.Id, $"{chatMarker}-membership-root"))
                .GetAwaiter().GetResult();
            var membershipReply = Task.Run(() => api.PostChatMessageAsync(membershipOrgChannel.Id,
                $"{chatMarker}-membership-reply", membershipRoot.Id)).GetAwaiter().GetResult();
            Wait(() => ContainsText(window, membershipRoot.Body), "the membership org message did not render in native Chat");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == membershipRoot.Body))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal)).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, membershipReply.Body) && ContainsText(window, $"Thread: {membershipRoot.Body}"),
                "the membership org thread did not load before member removal");
            nativeComposer = Find<TextBox>(window, "Message composer");
            nativeComposer.Text = $"{chatMarker}-membership-draft";
            nativeChatView = window.GetVisualDescendants().OfType<ChatView>().Single();
            var detachedComposer = nativeComposer;
            var detachedNewGroup = Find<Button>(window, "New group");
            var detachedSend = Find<Button>(window, "Send");
            var revokedChatChannels = Task.Run(() => api.ListChatChannelsAsync(membershipOrg.Org.Slug)).GetAwaiter().GetResult()
                .Select(channel => channel.Id).ToHashSet(StringComparer.Ordinal);
            Expect(revokedChatChannels.Contains(membershipOrgChannel.Id),
                "the selected membership org's channel was not present before revocation");
            Task.Run(async () =>
            {
                using var membershipLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(8));
                await using var membershipWatch = api.WatchOrgTasksAsync(membershipOrg.Org.Id, ownerProject.Id, membershipLifetime.Token)
                    .GetAsyncEnumerator();
                Expect(await membershipWatch.MoveNextAsync() && membershipWatch.Current is null,
                    "the membership revalidation check did not establish its socket");
                fixture.Send("remove-revalidation-member");
                fixture.WaitFor("membership-revoked");
                var accessRechecked = false;
                try { await membershipWatch.MoveNextAsync(); }
                catch (ApiException error) when (error.Kind == ApiErrorKind.Forbidden && error.Status == 403)
                {
                    accessRechecked = true;
                }
                Expect(accessRechecked, "a 4401 close did not recheck organisation and project access");
            }).GetAwaiter().GetResult();
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is null &&
                FindOrNull<TextBlock>(window, "Task inspector") is null && organisations.SelectedItem is null,
                "the native workspace kept protected task rows after its selected membership was revoked with 4401");
            Wait(() => window.GetVisualDescendants().OfType<ChatView>().SingleOrDefault() is null ||
                (bool)typeof(ChatView).GetField("disposed", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!,
                "the revoked membership left its native Chat view active");
            fixture.Send("chat-post-count");
            var chatPostsBeforeDetachedAction = fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32();
            detachedComposer.Text = "stale revoked-org draft";
            detachedNewGroup.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            detachedSend.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            fixture.Send("chat-post-count");
            Expect(fixture.WaitFor("chat-post-count").GetProperty("count").GetInt32() == chatPostsBeforeDetachedAction &&
                ((HashSet<Window>)typeof(ChatView).GetField("dialogs", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(nativeChatView)!).Count == 0,
                "detached controls from the revoked native Chat view posted or opened a retained dialog");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            var replacementChatChannels = Task.Run(() => api.ListChatChannelsAsync(fixture.Ready.GranteeSlug)).GetAwaiter().GetResult()
                .Select(channel => channel.Id).ToHashSet(StringComparer.Ordinal);
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null &&
                Find<ComboBox>(window, "Chat channel").Items.OfType<ChatChannel>().Select(channel => channel.Id)
                    .ToHashSet(StringComparer.Ordinal).SetEquals(replacementChatChannels),
                "the replacement org's native Chat picker retained channels from the revoked membership");
            Expect(!replacementChatChannels.Contains(membershipOrgChannel.Id),
                "the replacement org's Chat scope retained the removed org channel");
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the native workspace did not recover its existing organisation after 4401 cleanup");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the native board did not recover after the revoked workspace was cleared");

            using (var revalidationClient = new ApiClient($"http://localhost:{fixture.Ready.Port}"))
            {
                var email = fixture.Ready.GranteeEmail;
                Task.Run(() => revalidationClient.RequestCodeAsync(email)).GetAwaiter().GetResult();
                var code = fixture.WaitForEmailCode(email);
                Task.Run(() => revalidationClient.VerifyAsync(email, code)).GetAwaiter().GetResult();
                var revalidationOrg = Task.Run(() => revalidationClient.GetWorkspaceAsync(fixture.Ready.GranteeSlug))
                    .GetAwaiter().GetResult().Org;
                Task.Run(async () =>
                {
                    using var accessLifetime = new CancellationTokenSource(TimeSpan.FromSeconds(8));
                    await using var accessWatch = revalidationClient.WatchOrgTasksAsync(revalidationOrg.Id, ownerProject.Id, accessLifetime.Token)
                        .GetAsyncEnumerator();
                    Expect(await accessWatch.MoveNextAsync() && accessWatch.Current is null,
                        "the access revalidation check did not establish its socket");
                    await revalidationClient.LogoutAsync();
                    var accessRechecked = false;
                    try { await accessWatch.MoveNextAsync(); }
                    catch (ApiException error) when (error.Kind == ApiErrorKind.Unauthorized && error.Status == 401)
                    {
                        accessRechecked = true;
                    }
                    Expect(accessRechecked, "a 4401 close did not recheck the revoked session");
                }).GetAwaiter().GetResult();
            }

            var heldMissingTask = Task.Run(() => api.CreateTaskAsync(ownerProject.Id, "Held missing task"))
                .GetAwaiter().GetResult();
            Click(window, "Refresh tasks");
            Wait(() => FindTask(window, heldMissingTask.Title) is not null,
                "the held-response task was not loaded before deletion");
            var heldMissingList = FindListContaining(window, heldMissingTask.Title);
            heldMissingList.SelectedItem = FindTask(window, heldMissingTask.Title);
            Wait(() => Inspector(window).Text?.Contains(heldMissingTask.Title, StringComparison.Ordinal) == true,
                "the held-response task detail did not open before deletion");
            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            fixture.Send("remove-task", heldMissingTask.Id);
            var removedHeldTask = fixture.WaitFor("task-removed");
            Expect(removedHeldTask.GetProperty("taskId").GetString() == heldMissingTask.Id,
                "the fixture deleted a different held-response task");
            heldMissingList.SelectedItem = null;
            heldMissingList.SelectedItem = FindTask(window, heldMissingTask.Title);
            fixture.WaitForPumping("held-task-read");
            var firstTaskList = FindListContaining(window, fixture.Ready.OwnerTaskTitle);
            firstTaskList.SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.Contains(fixture.Ready.OwnerTaskTitle, StringComparison.Ordinal) == true,
                "the other task detail did not load while the missing task revalidation was held");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Wait(() => FindTask(window, heldMissingTask.Title) is null &&
                Find<TextBlock>(window, "Board status").Text?.EndsWith("tasks loaded.", StringComparison.Ordinal) == true,
                "the board did not render removal of the held task and settle its status");
            Expect(Inspector(window).Text?.StartsWith($"#{fixture.Ready.OwnerTaskNumber} {fixture.Ready.OwnerTaskTitle}", StringComparison.Ordinal) == true,
                "the missing task's late 404 replaced the other task detail");
            Expect(!Inspector(window).Text!.Contains("no longer available", StringComparison.OrdinalIgnoreCase),
                "the missing task's late 404 marked the other task unavailable");
            FindListContaining(window, "Seeded subtask").SelectedItem = FindTask(window, "Seeded subtask");
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.SubtaskNumber} Seeded subtask", StringComparison.Ordinal) == true,
                "the subtask detail did not load after stale 404 revalidation");
            firstTaskList.SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.Contains(fixture.Ready.OwnerTaskTitle, StringComparison.Ordinal) == true,
                "the parent task could not be selected again after the stale 404");

            var receiptFallbackTask = Task.Run(() => api.CreateTaskAsync(ownerProject.Id, "Confirmed read fallback task"))
                .GetAwaiter().GetResult();
            Click(window, "Refresh tasks");
            Wait(() => FindTask(window, receiptFallbackTask.Title) is not null,
                "the confirmed-read fallback task was not loaded before deletion");
            var confirmedList = FindListContaining(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.OwnerTaskNumber} {fixture.Ready.OwnerTaskTitle}", StringComparison.Ordinal) == true,
                "the owner task detail did not settle before the confirmed comment");
            var detailReadsBeforeConfirmedComment = fixture.Snapshot().TaskDetailReads;
            fixture.Send("hold-task-detail-responses", fixture.Ready.OwnerTaskId);
            Expect(fixture.WaitFor("armed-task-detail-responses").GetProperty("path").GetString() ==
                $"/api/tasks/{fixture.Ready.OwnerTaskId}", "the fixture armed a different task detail hold");
            Find<TextBox>(window, "Task comment draft").Text = "Confirmed before fallback inspection";
            Click(window, "Add comment");
            Wait(() => Find<TextBlock>(window, "Task action status").Text == "Comment added.",
                "the server-accepted comment action did not finish before its held inspection");
            var confirmedCommentResponse = fixture.WaitForPumping("comment-write-served",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}/comments");
            Expect(confirmedCommentResponse.GetProperty("status").GetInt32() == 201,
                "the confirmed comment did not receive a successful HTTP response");
            var heldConfirmedRead = fixture.WaitForPumping("held-task-detail-response",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}" &&
                    message.GetProperty("readCount").GetInt32() > detailReadsBeforeConfirmedComment);
            fixture.Send("remove-task", receiptFallbackTask.Id);
            Expect(fixture.WaitFor("task-removed").GetProperty("taskId").GetString() == receiptFallbackTask.Id,
                "the fixture deleted a different confirmed-read fallback task");
            fixture.Send("hold-next-task-list-response");
            fixture.WaitFor("armed-task-list-response");
            FindListContaining(window, receiptFallbackTask.Title).SelectedItem = FindTask(window, receiptFallbackTask.Title);
            var heldFallbackList = fixture.WaitForPumping("held-task-list-response",
                message => message.GetProperty("path").GetString() == $"/api/projects/{ownerProject.Id}/tasks");
            confirmedList.SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Expect((confirmedList.SelectedItem as TaskView)?.Id == fixture.Ready.OwnerTaskId,
                "the fallback task list did not select the confirmed comment target");
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "the confirmed comment target was not pending while the fallback task list was held");
            var detailReadsBeforeFallbackRelease = fixture.Snapshot().TaskDetailReads;
            fixture.Send("release-task-list-response", heldFallbackList.GetProperty("requestId").GetInt32());
            var heldConfirmedInspection = fixture.WaitForPumping("held-task-detail-response",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}" &&
                    message.GetProperty("readCount").GetInt32() > detailReadsBeforeFallbackRelease);
            var beforeConfirmedInspectionRelease = fixture.Snapshot();
            Expect(!Find<Button>(window, "Add comment").IsEnabled,
                "the selected task write was enabled before a post-confirmation detail read completed");
            Find<TextBox>(window, "Task comment draft").Text = "Must wait for the inspection";
            Click(window, "Add comment");
            Expect(fixture.Snapshot() == beforeConfirmedInspectionRelease,
                "a second comment POST started while the confirmed task inspection response was held");
            fixture.Send("release-task-detail-responses", fixture.Ready.OwnerTaskId);
            var releasedConfirmedInspections = fixture.WaitFor("released-task-detail-responses");
            Expect(releasedConfirmedInspections.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}" &&
                releasedConfirmedInspections.GetProperty("count").GetInt32() >= 2 &&
                heldConfirmedRead.GetProperty("readCount").GetInt32() > detailReadsBeforeConfirmedComment &&
                heldConfirmedInspection.GetProperty("readCount").GetInt32() > detailReadsBeforeFallbackRelease,
                "the fresh confirmed-write inspections were not released");
            Wait(() => Find<Button>(window, "Add comment").IsEnabled,
                "the confirmed write stayed blocked after its fresh task detail inspection completed");
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.OwnerTaskNumber} {fixture.Ready.OwnerTaskTitle}", StringComparison.Ordinal) == true &&
                Inspector(window).Text?.Contains("Confirmed before fallback inspection", StringComparison.Ordinal) == true,
                "the selected task lost the comment already returned by its fresh detail read");
            var beforeExplicitReceiptRetry = fixture.Snapshot();
            Find<TextBox>(window, "Task comment draft").Text = "Retry after inspected receipt";
            Click(window, "Add comment");
            WaitForAction(window, "Comment added.", "Add comment");
            var confirmedDetail = Task.Run(() => api.GetTaskDetailAsync(fixture.Ready.OwnerTaskId)).GetAwaiter().GetResult();
            Expect(fixture.Snapshot().WriteRequests == beforeExplicitReceiptRetry.WriteRequests + 1 &&
                confirmedDetail.Comments.Count(comment => comment.Body == "Confirmed before fallback inspection") == 1 &&
                confirmedDetail.Comments.Count(comment => comment.Body == "Retry after inspected receipt") == 1,
                "the confirmed comment was duplicated or its fresh-read retry did not issue exactly one POST");

            var detailList = FindListContaining(window, "Seeded subtask");
            var subtaskRow = FindTask(window, "Seeded subtask")!;
            detailList.SelectedItem = subtaskRow;
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.SubtaskNumber} Seeded subtask", StringComparison.Ordinal) == true,
                "the subtask detail did not load before the held deselection check");
            fixture.Send("hold-next-task-detail-read");
            fixture.WaitFor("armed-task-detail-read");
            var board = window.GetVisualDescendants().OfType<BoardView>().Single();
            var detailOperation = (Task)typeof(BoardView).GetMethod("LoadDetailAsync", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(board, [subtaskRow.Id])!;
            fixture.WaitForPumping("held-task-detail-read");
            var boardReadsBeforeClearedDetail = fixture.Snapshot();
            var boardStatusBeforeClearedDetail = Find<TextBlock>(window, "Board status").Text;
            fixture.Send("remove-seeded-subtask");
            fixture.WaitFor("subtask-removed");
            detailList.SelectedItem = null;
            Expect(Inspector(window).Text == "Select a task to inspect it.", "clearing the selected task did not clear its inspector");
            fixture.Send("release-task-detail-read");
            fixture.WaitFor("released-task-detail-read");
            PumpUntilCompleted(detailOperation);
            Expect(Inspector(window).Text == "Select a task to inspect it.", "a late task detail repopulated the inspector after deselection");
            Expect(Find<TextBlock>(window, "Board status").Text == boardStatusBeforeClearedDetail,
                "the stale task detail started a board refresh after deselection");
            Expect(fixture.Snapshot() == boardReadsBeforeClearedDetail,
                "the stale task detail triggered another board request after deselection");

            var realtimeStatus = Find<TextBlock>(window, "Realtime status");
            bool BoardSettled() => realtimeStatus.Text == "Live updates connected." && projects.IsEnabled &&
                refreshPumpField.GetValue(workspaceView) is not Task { IsCompleted: false } &&
                FindTask(window, fixture.Ready.OwnerTaskTitle) is not null;

            Wait(BoardSettled, "the first org board did not settle before holding its task list");
            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            var obsoleteProjectRead = (Task)typeof(WorkspaceView).GetMethod("LoadProjectAsync", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(workspaceView, [ownerProject])!;
            fixture.WaitFor("held-task-read");
            Expect(!obsoleteProjectRead.IsCompleted && !projects.IsEnabled,
                "the held project load did not keep its picker busy");
            SelectOrg(organisations, fixture.Ready.SecondarySlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == fixture.Ready.OwnerProjectId),
                "the second grantee org did not receive the shared project");
            SelectProject(projects, fixture.Ready.OwnerProjectId);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the second org board did not finish loading");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == fixture.Ready.OwnerProjectId),
                "the first grantee org did not reload its project list");
            SelectProject(projects, fixture.Ready.OwnerProjectId);
            Wait(BoardSettled, "the A to B to A board selection did not finish its initial realtime refresh");
            var currentBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            PumpUntilCompleted(obsoleteProjectRead, "the obsolete project load did not complete after its response was released");
            Expect(organisations.SelectedItem is OrgView selectedOrg && selectedOrg.Slug == fixture.Ready.GranteeSlug &&
                projects.SelectedItem is ProjectView selectedProject && selectedProject.Id == ownerProject.Id && selectedProject.OrgId == ownerProject.OrgId &&
                ReferenceEquals(window.GetVisualDescendants().OfType<BoardView>().Single(), currentBoard),
                "late project response replaced the current shared-project selection");
            Expect(!ContainsText(window, "Could not load"), "late project response left a stale error indicator");
            Expect(projects.IsEnabled, "late project response changed the busy state of the current selection");
            Console.WriteLine("WORKSPACE A-B-A response released");

            Click(window, "Account");
            fixture.Send("hold-next-workspace-read");
            fixture.WaitFor("armed-workspace-read");
            Click(window, "Workspace");
            fixture.WaitForPumping("held-workspace-read");
            Expect(!projects.IsEnabled, "project selection stayed enabled during workspace revalidation");
            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            fixture.Send("release-workspace-read");
            fixture.WaitFor("released-workspace-read");
            Wait(() => projects.IsEnabled && projects.SelectedItem is ProjectView selected && selected.Id == ownerProject.Id,
                "workspace revalidation restored a project that did not match its board");
            fixture.WaitForPumping("held-task-read");
            Expect(Find<TextBlock>(window, "Workspace status").Text == "Project selected.",
                "returning to the workspace left its status stuck on project loading");
            Expect(Find<TextBlock>(window, "Board status").Text == "Refreshing tasks…",
                "board refresh did not keep its own loading status while workspace status settled");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Wait(() => Find<TextBlock>(window, "Board status").Text?.EndsWith("tasks loaded.", StringComparison.Ordinal) == true,
                "the board refresh status did not settle after returning to the workspace");
            Console.WriteLine("WORKSPACE held project list released");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is not null,
                "workspace revalidation did not retain the selected project's board");

            Click(window, "Account");
            fixture.Send("hold-next-workspace-read");
            fixture.WaitFor("armed-workspace-read");
            Click(window, "Workspace");
            fixture.WaitForPumping("held-workspace-read");
            organisations.SelectedItem = null;
            Expect(organisations.SelectedItem is null && ProjectItems(projects).Length == 0 && !projects.IsEnabled,
                "clearing the organisation did not synchronously clear project selection");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is null,
                "clearing the organisation left protected task rows visible");
            fixture.Send("release-workspace-read");
            fixture.WaitFor("released-workspace-read");
            Thread.Sleep(150);
            Dispatcher.UIThread.RunJobs();
            Expect(organisations.SelectedItem is null && ProjectItems(projects).Length == 0 && !projects.IsEnabled,
                "a held workspace response restored projects after the organisation was cleared");
            SelectOrg(organisations, fixture.Ready.GranteeSlug);
            Wait(() => ProjectItems(projects).Any(project => project.Id == ownerProject.Id),
                "the project list did not recover after reselecting the organisation");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null,
                "the board did not recover after reselecting the organisation");

            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            Console.WriteLine("WORKSPACE preparing clear while task list held");
            var detachedRefresh = Find<Button>(window, "Refresh tasks");
            var detachedComment = Find<Button>(window, "Add comment");
            Find<TextBox>(window, "Task comment draft").Text = "Detached command must not send";
            var staleRefresh = detachedRefresh;
            projects.SelectedItem = null;
            SelectProject(projects, ownerProject.Id);
            fixture.WaitFor("held-task-read");
            projects.SelectedItem = null;
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is null,
                "clearing the project selector left protected task rows visible");
            Expect(FindOrNull<TextBlock>(window, "Task inspector") is null,
                "clearing the project selector left the task inspector mounted");
            Expect(projects.IsEnabled, "clearing a project while its task list was held left the project picker disabled");
            SelectProject(projects, ownerProject.Id);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the cleared project could not be selected again while its old response was held");
            Console.WriteLine("WORKSPACE project cleared while task list held");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            var beforeDetachedClearAction = fixture.Snapshot();
            detachedRefresh.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            detachedComment.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Thread.Sleep(150);
            Expect(beforeDetachedClearAction == fixture.Snapshot(),
                "a detached refresh or comment action issued a request after project selection was cleared");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is not null,
                "a held task response cleared rows after the same project was selected again");

            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            projects.SelectedItem = null;
            SelectProject(projects, ownerProject.Id);
            fixture.WaitFor("held-task-read");
            Click(window, "Account");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Click(window, "Workspace");
            Wait(() => ProjectItems(projects).Any(project => project.Id == fixture.Ready.OwnerProjectId) && projects.IsEnabled,
                "workspace did not recover its selected project after an inactive load completed");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is not null,
                "workspace did not restore its board after returning from Account");
            Console.WriteLine("WORKSPACE inactive view recovered");

            FindListContaining(window, fixture.Ready.OwnerTaskTitle).SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.Contains(fixture.Ready.OwnerTaskTitle, StringComparison.Ordinal) == true,
                "the project access recheck task was not selected before the revoked write");
            Find<TextBox>(window, "Task comment draft").Text = "Keep this draft until project access is confirmed";
            Dispatcher.UIThread.RunJobs();
            fixture.Send("hold-next-workspace-response");
            fixture.WaitFor("armed-workspace-response");
            Click(window, "Refresh tasks");
            var staleAllowedWorkspace = fixture.WaitForPumping("held-workspace-response");
            Expect(staleAllowedWorkspace.GetProperty("status").GetInt32() == 200,
                "the held workspace response did not contain the pre-revocation accessible project list");
            var staleWorkspaceReadId = staleAllowedWorkspace.GetProperty("readId").GetInt32();
            fixture.Send("revoke-owner-project");
            fixture.WaitFor("project-revoked");
            var beforeRevokedWrite = fixture.Snapshot();
            Click(window, "Add comment");
            var revokedWrite = fixture.WaitFor("comment-write-404");
            Expect(revokedWrite.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}/comments",
                $"the revoked native write targeted a different task: {revokedWrite}");
            var quarantinedBoard = window.GetVisualDescendants().OfType<BoardView>().Single();
            var columns = (Control)typeof(BoardView).GetField("columns", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(quarantinedBoard)!;
            var inspector = (Control)typeof(BoardView).GetField("inspector", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(quarantinedBoard)!;
            Wait(() => !columns.IsVisible && !inspector.IsVisible,
                $"the native board did not quarantine after the 404; status='{Find<TextBlock>(window, "Task action status").Text}'");
            var quarantinedWorkspace = window.GetVisualDescendants().OfType<WorkspaceView>().Single();
            var state = typeof(WorkspaceView).GetField("operationState", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(quarantinedWorkspace)!;
            Expect((bool)state.GetType().GetMethod("IsAccessQuarantined")!.Invoke(state, [fixture.Ready.OwnerProjectId])!,
                "the project 404 did not enter the workspace-owned access quarantine");
            fixture.Send("fail-workspace-read-after-current");
            fixture.WaitFor("armed-workspace-read-failure");
            fixture.Send("release-workspace-response");
            fixture.WaitFor("released-workspace-response");
            var successorWorkspaceRead = fixture.WaitForWorkspaceReadAfter(staleWorkspaceReadId);
            Expect(successorWorkspaceRead.GetProperty("path").GetString() == $"/api/orgs/{fixture.Ready.GranteeSlug}",
                "the stale pre-revocation workspace response did not trigger a current-scope recheck");
            fixture.WaitFor("workspace-read-failed");
            Wait(() => Find<TextBlock>(window, "Workspace status").Text?.Contains("Could not recheck workspace", StringComparison.Ordinal) == true,
                "the failed project access recheck did not settle to a retryable state");
            Expect(!columns.IsVisible && !inspector.IsVisible && !Find<Button>(window, "Add comment").IsEnabled &&
                Find<TextBox>(window, "Task comment draft").Text == "Keep this draft until project access is confirmed",
                "a failed access recheck left protected board content visible or discarded the private draft");
            var beforeQuarantineClick = fixture.Snapshot();
            Click(window, "Add comment");
            Expect(fixture.Snapshot() == beforeQuarantineClick && beforeQuarantineClick.WriteRequests == beforeRevokedWrite.WriteRequests + 1,
                "a quarantined task control issued a second write");
            Click(window, "Refresh tasks");
            Wait(() => ProjectItems(projects).All(project => project.Id != fixture.Ready.OwnerProjectId),
                "the revoked project remained in the accessible project list");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is null,
                "revoked project tasks remained visible after access was lost");
            Expect(FindOrNull<TextBlock>(window, "Task inspector") is null,
                "the inspector retained protected task details after project access was lost");
            Expect(FindOrNull<TextBox>(window, "Task comment draft") is null,
                "the project revocation left an unsent protected task draft mounted");
            Console.WriteLine("WORKSPACE revoked project cleared");

            SelectProject(projects, granteeProject.Id);
            Wait(() => FindTask(window, "Grantee task") is not null, "the grantee-owned project did not remain accessible");
            FindListContaining(window, "Grantee task").SelectedItem = FindTask(window, "Grantee task");
            Wait(() => Inspector(window).Text?.Contains("Grantee task", StringComparison.Ordinal) == true,
                "the grantee task did not open its editor before session replacement");
            Wait(() => Find<ComboBox>(window, "Edit task assignee").Items.Count > 1,
                "the grantee editor did not finish loading its writers before session replacement");
            var clientDetachedTitle = Find<TextBox>(window, "Edit task title");
            clientDetachedTitle.Text = "Draft before client switch";
            Wait(() => Find<Button>(window, "Save task fields").IsEnabled,
                "the editor draft was not available before replacing the client");
            var clientDetachedSave = Find<Button>(window, "Save task fields");
            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            projects.SelectedItem = null;
            SelectProject(projects, granteeProject.Id);
            fixture.WaitFor("held-task-read");
            Click(window, "Sign out");
            Wait(() => FindOrNull<TextBox>(window, "Email address") is not null, "grantee did not sign out");
            fixture.Send("fail-held-task-read");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Dispatcher.UIThread.RunJobs();
            Expect(Session(window).Phase == DesktopPhase.SignedOut && FindOrNull<TextBlock>(window, "Error") is null,
                "a late task-read failure changed the signed-out view");
            var before = fixture.Snapshot();
            staleRefresh.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Thread.Sleep(150);
            var after = fixture.Snapshot();
            Expect(before == after, "a detached workspace refresh issued an API request after account switch");

            Console.WriteLine("WORKSPACE signing in as owner");
            SignIn(window, fixture, fixture.Ready.OwnerEmail);
            fixture.Send("restore-grantee-project");
            fixture.WaitFor("grantee-project-restored");
            var dualIdentityApi = Session(window).Client!;
            var ownerIdentityWorkspace = Task.Run(() => dualIdentityApi.GetWorkspaceAsync(fixture.Ready.OwnerSlug)).GetAwaiter().GetResult();
            var granteeIdentityWorkspace = Task.Run(() => dualIdentityApi.GetWorkspaceAsync(fixture.Ready.GranteeSlug)).GetAwaiter().GetResult();
            Expect(ownerIdentityWorkspace.Me.UserId == granteeIdentityWorkspace.Me.UserId &&
                ownerIdentityWorkspace.Me.Id != granteeIdentityWorkspace.Me.Id,
                "the dual-org regression did not have distinct confirmed member IDs for one user");
            SelectOrg(Find<ComboBox>(window, "Organisation"), fixture.Ready.GranteeSlug);
            Wait(() => ProjectItems(Find<ComboBox>(window, "Project")).Any(project => project.Id == fixture.Ready.OwnerProjectId),
                "the dual-org user's shared project did not appear through its grantee workspace");
            SelectProject(Find<ComboBox>(window, "Project"), fixture.Ready.OwnerProjectId);
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null &&
                Find<ComboBox>(window, "Chat channel").Items.OfType<ChatChannel>().Any(channel => channel.ProjectId == fixture.Ready.OwnerProjectId),
                "the dual-org shared channel did not load");
            var dualIdentityChannels = Find<ComboBox>(window, "Chat channel");
            var dualIdentityChannel = dualIdentityChannels.Items.OfType<ChatChannel>().Single(channel => channel.ProjectId == fixture.Ready.OwnerProjectId);
            var dualIdentityOrgChannel = dualIdentityChannels.Items.OfType<ChatChannel>().Single(channel => channel.Kind == "org");
            dualIdentityChannels.SelectedItem = dualIdentityChannel;
            var dualIdentityView = window.GetVisualDescendants().OfType<ChatView>().Single();
            var ownerIdentityField = typeof(ChatView).GetField("ownerMemberId", BindingFlags.Instance | BindingFlags.NonPublic)!;
            Wait(() => (string?)ownerIdentityField.GetValue(dualIdentityView) == ownerIdentityWorkspace.Me.Id,
                "the shared channel did not resolve the signed-in user's owner-org actor ID");
            Expect((string)typeof(ChatView).GetField("ownMemberId", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(dualIdentityView)! == granteeIdentityWorkspace.Me.Id,
                "the dual-org channel replaced its workspace actor ID instead of retaining both confirmed identities");
            var dualIdentityRoot = Task.Run(() => dualIdentityApi.PostChatMessageAsync(dualIdentityChannel.Id, $"{chatMarker}-dual-org-root"))
                .GetAwaiter().GetResult();
            var dualIdentityReply = Task.Run(() => dualIdentityApi.PostChatMessageAsync(dualIdentityChannel.Id,
                $"{chatMarker}-dual-org-reply", dualIdentityRoot.Id)).GetAwaiter().GetResult();
            Expect(dualIdentityRoot.AuthorId == ownerIdentityWorkspace.Me.Id && dualIdentityReply.AuthorId == ownerIdentityWorkspace.Me.Id,
                "the shared-channel messages were not authored under the distinct owner-org actor ID");
            Wait(() => ContainsText(window, dualIdentityRoot.Body) && window.GetVisualDescendants().OfType<Button>()
                .Any(button => AutomationProperties.GetAutomationId(button) == $"Edit message {dualIdentityRoot.Id}"),
                "the dual-org user's own root did not offer native editing");
            var dualIdentityEditors = (HashSet<Window>)typeof(ChatView).GetField("messageEditors", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(dualIdentityView)!;
            EditButton(dualIdentityRoot.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => dualIdentityEditors.Count == 1, "the dual-org root editor did not open");
            var dualRootEditBody = $"{chatMarker}-dual-org-root-edited";
            var dualIdentityDialog = dualIdentityEditors.Single();
            Find<TextBox>(dualIdentityDialog, "Edit message body").Text = dualRootEditBody;
            Click(dualIdentityDialog, "Save message");
            Wait(() => dualIdentityEditors.Count == 0 && ContainsText(window, dualRootEditBody), "the dual-org root edit did not render");
            window.GetVisualDescendants().OfType<StackPanel>()
                .Single(panel => panel.Children.OfType<TextBlock>().Any(text => text.Text == dualRootEditBody))
                .Children.OfType<Button>().Single(button => button.Content is string label && label.StartsWith("Reply (", StringComparison.Ordinal))
                .RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => ContainsText(window, dualIdentityReply.Body), "the dual-org reply did not render");
            EditButton(dualIdentityReply.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => dualIdentityEditors.Count == 1, "the dual-org reply editor did not open");
            dualIdentityDialog = dualIdentityEditors.Single();
            var dualReplyEditBody = $"{chatMarker}-dual-org-reply-edited";
            Find<TextBox>(dualIdentityDialog, "Edit message body").Text = dualReplyEditBody;
            Click(dualIdentityDialog, "Save message");
            Wait(() => dualIdentityEditors.Count == 0 && ContainsText(window, dualReplyEditBody), "the dual-org reply edit did not render");
            var persistedDualRoot = Task.Run(() => dualIdentityApi.ListChatMessagesAsync(dualIdentityChannel.Id, limit: 200)).GetAwaiter().GetResult()
                .Single(message => message.Id == dualIdentityRoot.Id);
            var persistedDualReply = Task.Run(() => dualIdentityApi.ListChatMessagesAsync(dualIdentityChannel.Id, threadRootId: dualIdentityRoot.Id))
                .GetAwaiter().GetResult().Single(message => message.Id == dualIdentityReply.Id);
            Expect(persistedDualRoot.Body == dualRootEditBody && persistedDualRoot.AuthorId == ownerIdentityWorkspace.Me.Id && persistedDualRoot.EditedAt is not null &&
                persistedDualReply.Body == dualReplyEditBody && persistedDualReply.AuthorId == ownerIdentityWorkspace.Me.Id && persistedDualReply.EditedAt is not null &&
                persistedDualReply.ThreadRootId == dualIdentityRoot.Id,
                "the dual-org native edits changed identity or failed to persist under the owner-org actor");
            EditButton(dualIdentityReply.Id).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Wait(() => dualIdentityEditors.Count == 1, "the dual-org reply editor did not open before identity revalidation");
            var unconfirmedIdentitySave = Find<Button>(dualIdentityEditors.Single(), "Save message");
            fixture.Send("malform-next-org-list");
            var dualIdentityRefresh = (Task)typeof(ChatView).GetMethod("RefreshChannels", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(dualIdentityView, [])!;
            PumpUntilCompleted(dualIdentityRefresh);
            Wait(() => dualIdentityEditors.Count == 0 && ownerIdentityField.GetValue(dualIdentityView) is null,
                "failed author-identity revalidation retained an owner identity or open editor");
            unconfirmedIdentitySave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Expect(!window.GetVisualDescendants().OfType<Button>().Any(button => AutomationProperties.GetAutomationId(button) == $"Edit message {dualIdentityReply.Id}"),
                "failed author-identity revalidation retained an edit action for its unconfirmed owner identity");
            Click(window, "Retry chat");
            Wait(() => (string?)ownerIdentityField.GetValue(dualIdentityView) == ownerIdentityWorkspace.Me.Id,
                "retrying chat did not recover its confirmed owner-org identity");
            fixture.Send("hold-next-workspace-response");
            fixture.WaitFor("armed-workspace-response");
            var heldOwnerIdentityRefresh = (Task)typeof(ChatView).GetMethod("RefreshChannels", BindingFlags.Instance | BindingFlags.NonPublic)!
                .Invoke(dualIdentityView, [])!;
            var heldOwnerIdentity = fixture.WaitForPumping("held-workspace-response", response =>
                response.GetProperty("path").GetString() == $"/api/orgs/{fixture.Ready.OwnerSlug}");
            dualIdentityChannels.SelectedItem = dualIdentityOrgChannel;
            Wait(() => ownerIdentityField.GetValue(dualIdentityView) is null &&
                (dualIdentityChannels.SelectedItem as ChatChannel)?.Id == dualIdentityOrgChannel.Id,
                "switching from a shared channel retained its owner-org identity");
            fixture.Send("release-workspace-response");
            fixture.WaitFor("released-workspace-response");
            PumpUntilCompleted(heldOwnerIdentityRefresh);
            Expect(ownerIdentityField.GetValue(dualIdentityView) is null && dualIdentityEditors.Count == 0,
                "a stale owner-org identity response crossed its channel scope");
            Console.WriteLine("WORKSPACE dual-org own root/reply edits and identity refresh fences verified against TS backend");
            SelectOrg(Find<ComboBox>(window, "Organisation"), fixture.Ready.OwnerSlug);
            SelectProject(Find<ComboBox>(window, "Project"), fixture.Ready.OwnerProjectId);
            Wait(() => FindOrNull<ComboBox>(window, "Chat channel") is not null,
                "the owner project did not activate native Chat for the held 401 check");
            var expiryChannels = Find<ComboBox>(window, "Chat channel");
            Wait(() => expiryChannels.Items.OfType<ChatChannel>().Count() >= 2,
                "the owner org and project channels did not load for the held Chat 401 check");
            var ownerChatChannels = Task.Run(() => Session(window).Client!.ListChatChannelsAsync(fixture.Ready.OwnerSlug))
                .GetAwaiter().GetResult();
            var ownerChannelIds = ownerChatChannels.Select(channel => channel.Id).ToHashSet(StringComparer.Ordinal);
            Wait(() => expiryChannels.Items.OfType<ChatChannel>().Select(channel => channel.Id)
                    .ToHashSet(StringComparer.Ordinal).SetEquals(ownerChannelIds),
                "the native Chat picker did not load the current owner's channel list");
            var expiryOrgChannel = ownerChatChannels.Single(channel => channel.Kind == "org");
            var expiryProjectChannel = ownerChatChannels.First(channel => channel.Kind == "project");
            expiryChannels.SelectedItem = expiryOrgChannel;
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (expiryChannels.SelectedItem as ChatChannel)?.Id == expiryOrgChannel.Id,
                "the owner org channel did not load before the held Chat 401 check");
            var expiryComposer = Find<TextBox>(window, "Message composer");
            var send401Generation = Session(window).Generation;
            var send401Client = Session(window).Client;
            const string send401Body = "Held Chat response after switching channels";
            fixture.Send("hold-next-chat-unauthorized-response");
            fixture.WaitFor("armed-chat-unauthorized-response");
            expiryComposer.Text = send401Body;
            Click(window, "Send");
            var heldChatResponse = fixture.WaitForPumping("held-chat-response",
                message => message.GetProperty("channelId").GetString() == expiryOrgChannel.Id &&
                    message.GetProperty("body").GetString() == send401Body);
            Expect(heldChatResponse.GetProperty("threadRootId").ValueKind == JsonValueKind.Null,
                "the held Chat 401 request unexpectedly became a thread reply");
            expiryChannels.SelectedItem = expiryProjectChannel;
            Wait(() => Find<TextBlock>(window, "Chat status").Text == "Messages loaded." &&
                (expiryChannels.SelectedItem as ChatChannel)?.Id == expiryProjectChannel.Id,
                "the Chat scope did not switch while the send response was held");
            Expect(Session(window).Generation == send401Generation && ReferenceEquals(Session(window).Client, send401Client),
                "switching Chat channels unexpectedly changed the authenticated session before releasing the held 401");
            fixture.Send("release-chat-response");
            var injectedChatUnauthorized = fixture.WaitForPumping("chat-unauthorized-response-served",
                message => message.GetProperty("channelId").GetString() == expiryOrgChannel.Id &&
                    message.GetProperty("body").GetString() == send401Body);
            Expect(injectedChatUnauthorized.GetProperty("status").GetInt32() == 401,
                "the held Chat response was not replaced with the controlled HTTP 401");
            Wait(() => FindOrNull<TextBox>(window, "Email address") is not null &&
                FindOrNull<ComboBox>(window, "Organisation") is null,
                "the current-session Chat send 401 did not return the app to sign-in after switching channels");
            Expect(FindOrNull<ComboBox>(window, "Chat channel") is null &&
                FindOrNull<TextBlock>(window, "Task inspector") is null,
                "the signed-out app retained protected Chat or task content after the current-session send 401");
            SignIn(window, fixture, fixture.Ready.OwnerEmail);
            var ownerMe = Task.Run(() => Session(window).Client!.MeAsync()).GetAwaiter().GetResult();
            Expect(ownerMe.Session.Method == "email" && ownerMe.User.Email == fixture.Ready.OwnerEmail && ownerMe.User.Id != granteeMe.User.Id,
                "native account switch did not open a distinct owner email session");
            SelectOrg(Find<ComboBox>(window, "Organisation"), fixture.Ready.OwnerSlug);
            var ownerProjects = Find<ComboBox>(window, "Project");
            Wait(() => ProjectItems(ownerProjects).Any(project => project.Id == fixture.Ready.OwnerProjectId),
                "owner project did not appear after switching accounts");
            SelectProject(ownerProjects, fixture.Ready.OwnerProjectId);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null, "owner account could not reopen its task");
            FindListContaining(window, fixture.Ready.OwnerTaskTitle).SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.StartsWith($"#{fixture.Ready.OwnerTaskNumber} {fixture.Ready.OwnerTaskTitle}", StringComparison.Ordinal) == true,
                "the new client's owner task did not open");
            Wait(() => Find<ComboBox>(window, "Edit task assignee").Items.Count > 1,
                "the new client's editor did not finish loading its writers");
            var beforeClientDetachedSave = fixture.Snapshot();
            clientDetachedSave.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
            Dispatcher.UIThread.RunJobs();
            Expect(fixture.Snapshot() == beforeClientDetachedSave && Find<TextBox>(window, "Edit task title").Text == fixture.Ready.OwnerTaskTitle,
                "the previous client's editor saved its draft or changed the new client's editor");

            var staleWriteGeneration = Session(window).Generation;
            var staleWriteClient = Session(window).Client;
            Wait(() => ProjectItems(ownerProjects).Any(project => project.Id == fixture.Ready.OwnerAlternateProjectId),
                "the owner alternate project did not appear before the stale 401 check");
            Find<TextBox>(window, "Task comment draft").Text = "Held write after its board closes";
            fixture.Send("hold-next-comment-write");
            fixture.WaitFor("armed-comment-write");
            fixture.Send("unauthorized-next-comment-write");
            fixture.WaitFor("unauthorized-comment-write-armed");
            Click(window, "Add comment");
            var heldUnauthorizedWrite = fixture.WaitForPumping("held-comment-write",
                message => message.GetProperty("path").GetString() == $"/api/tasks/{fixture.Ready.OwnerTaskId}/comments");
            SelectProject(ownerProjects, fixture.Ready.OwnerAlternateProjectId);
            Wait(() => FindTask(window, fixture.Ready.OwnerAlternateTaskTitle) is not null &&
                ownerProjects.SelectedItem is ProjectView selected && selected.Id == fixture.Ready.OwnerAlternateProjectId,
                "the new project board did not load while the old write was held");
            Expect(Session(window).Generation == staleWriteGeneration && ReferenceEquals(Session(window).Client, staleWriteClient),
                "switching projects unexpectedly changed the authenticated session before releasing the old 401");
            fixture.Send("release-comment-write");
            fixture.WaitForPumping("released-comment-write",
                message => message.GetProperty("path").GetString() == heldUnauthorizedWrite.GetProperty("path").GetString());
            var unauthorizedWrite = fixture.WaitForPumping("unauthorized-comment-write-served",
                message => message.GetProperty("path").GetString() == heldUnauthorizedWrite.GetProperty("path").GetString());
            Expect(unauthorizedWrite.GetProperty("status").GetInt32() == 401,
                "the private fixture did not return the held write's controlled HTTP 401");
            Wait(() => FindOrNull<TextBox>(window, "Email address") is not null &&
                FindOrNull<ComboBox>(window, "Organisation") is null,
                "the current-session 401 from the disposed board did not return the app to sign-in");
            Expect(FindTask(window, fixture.Ready.OwnerAlternateTaskTitle) is null && FindOrNull<TextBlock>(window, "Task inspector") is null,
                "the current project kept protected task content after the old board's 401");

            CheckApprovals();

            void CheckApprovals()
            {
                SignIn(window, fixture, fixture.Ready.GranteeEmail);
                fixture.Send("seed-approvals");
                fixture.WaitFor("approvals-seeded");
                Click(window, "Approvals");
                Wait(() => FindOrNull<Button>(window, "Approve approval fixture-approve") is { IsEffectivelyEnabled: true },
                    "the organization owner did not receive actionable approvals");
                Expect(!HasApproval("fixture-unavailable") && FindOrNull<Button>(window, "Runs") is null,
                    "the org owner received an approval for a granted project or the instance Runs view");

                Click(window, "Approve approval fixture-approve");
                Wait(() => ApprovalStatus() == "Verify your identity before deciding." &&
                    FindOrNull<Button>(window, "Verify identity in browser") is { IsEnabled: true },
                    "the server's step-up challenge did not prompt for browser verification");
                Click(window, "Verify identity in browser");
                Wait(() => browserOpens == 1 && FindOrNull<Button>(window, "Cancel verification") is { IsVisible: true },
                    "approval verification did not offer cancellation");
                Click(window, "Cancel verification");
                Wait(() => ApprovalStatus() == "Identity verification canceled." &&
                    FindOrNull<Button>(window, "Verify identity in browser") is { IsEnabled: true },
                    "canceling approval verification did not return to the pending decision");
                Click(window, "Verify identity in browser");
                Wait(() => ApprovalStatus() == "Identity verified. Choose a decision again." &&
                    returnRequest is { IsCompleted: true }, "the browser callback did not verify the current native session");
                using (var returned = returnRequest!.GetAwaiter().GetResult()) returned.EnsureSuccessStatusCode();
                Expect(HasApproval("fixture-approve", "pending"), "verification submitted a decision without another click");
                Click(window, "Approve approval fixture-approve");
                Wait(() => ApprovalStatus() == "Approval recorded." && HasApproval("fixture-approve", "approved"),
                    "the protected approve decision did not refresh to the server's receipt");
                Click(window, "Deny approval fixture-deny");
                Wait(() => ApprovalStatus() == "Denial recorded." && HasApproval("fixture-deny", "denied"),
                    "the protected deny decision did not refresh to the server's receipt");
                Click(window, "Approve approval fixture-admin");
                Wait(() => ApprovalStatus().StartsWith("This request requires an instance administrator.", StringComparison.Ordinal) &&
                    HasApproval("fixture-admin", "pending"), "an org owner could decide an instance-admin-only approval");

                fixture.Send("decide-competing-approval");
                fixture.WaitFor("competing-approval-decided");
                Click(window, "Approve approval fixture-race");
                Wait(() => ApprovalStatus() == "This approval is no longer available for a decision." && HasApproval("fixture-race", "denied"),
                    "a concurrent server decision was not displayed after conflict");
                var previousApproval = Find<Button>(window, "Deny approval fixture-admin");
                Click(window, "Sign out");
                Wait(() => FindOrNull<TextBox>(window, "Email address") is not null, "approval session did not sign out");
                previousApproval.RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
                Dispatcher.UIThread.RunJobs();
                Expect(!HasApproval("fixture-admin") && FindOrNull<TextBlock>(window, "Approvals status") is null,
                    "a detached approval retained the previous account's requests");
                Console.WriteLine("WORKSPACE approvals scope, step-up, approve, deny and conflict verified");
            }

            string ApprovalStatus() => FindOrNull<TextBlock>(window, "Approvals status")?.Text ?? "";
            bool HasApproval(string id, string? state = null) =>
                window.GetVisualDescendants().OfType<TextBlock>().Any(label =>
                    label.Text is { } text && text.EndsWith($" · Approval {id}", StringComparison.Ordinal) &&
                    (state is null || text.StartsWith($"{state} · ", StringComparison.Ordinal)));
        }
        finally
        {
            window.Close();
            Dispatcher.UIThread.RunJobs();
        }
        using var health = new ApiClient($"http://localhost:{fixture.Ready.Port}");
        Expect(Task.Run(() => health.HealthAsync()).GetAwaiter().GetResult().Ok, "closing the native window stopped the fixture backend");
    }

    static void SignIn(MainWindow window, WorkspaceFixture fixture, string email)
    {
        Find<TextBox>(window, "Email address").Text = email;
        Wait(() => FindOrNull<Button>(window, "Request email code") is { IsEnabled: true }, "email-code request is not available");
        Click(window, "Request email code");
        fixture.WaitForEmailRequest(email);
        var response = fixture.WaitForEmailResponse(email);
        Expect(response.Status == 200,
            $"fixture rejected the email-code request with HTTP {response.Status} after {response.Attempts} attempts");
        var code = fixture.WaitForEmailCode(email);
        Wait(() => FindOrNull<Button>(window, "Request email code") is { IsEnabled: true }, "email-code request did not finish");
        Wait(() => FindOrNull<TextBox>(window, "Verification code") is not null, "email code field did not return");
        Find<TextBox>(window, "Verification code").Text = code;
        Click(window, "Verify and sign in");
        Wait(() => FindOrNull<ComboBox>(window, "Organisation") is not null ||
            FindOrNull<Button>(window, "Workspace") is not null, "email sign-in did not open the authenticated view");
        if (FindOrNull<ComboBox>(window, "Organisation") is null) Click(window, "Workspace");
        try { Wait(() => FindOrNull<ComboBox>(window, "Organisation") is not null, "email sign-in did not open the workspace"); }
        catch (TimeoutException error)
        {
            var session = Session(window);
            throw new TimeoutException($"{error.Message}; phase={session.Phase}; error={session.ErrorMessage}; notice={FindOrNull<TextBlock>(window, "Error")?.Text}", error);
        }
    }

    static DesktopSession Session(MainWindow window) =>
        (DesktopSession)(typeof(MainWindow).GetField("session", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(window)
            ?? throw new Exception("native window session was not found"));

    static void SetSessionError(DesktopSession session, string? value) =>
        typeof(DesktopSession).GetProperty(nameof(DesktopSession.ErrorMessage), BindingFlags.Instance | BindingFlags.Public)!
            .SetValue(session, value);

    static void SelectOrg(ComboBox combo, string slug)
    {
        Wait(() => combo.Items.OfType<OrgView>().Any(org => org.Slug == slug), $"organisation {slug} did not load");
        combo.SelectedItem = combo.Items.OfType<OrgView>().Single(org => org.Slug == slug);
    }

    static void SelectProject(ComboBox combo, string id)
    {
        Wait(() => combo.Items.OfType<ProjectView>().Any(project => project.Id == id), $"project {id} did not load");
        combo.SelectedItem = combo.Items.OfType<ProjectView>().Single(project => project.Id == id);
    }

    static ProjectView[] ProjectItems(ComboBox combo) => combo.Items.OfType<ProjectView>().ToArray();
    static TaskView? FindTask(Window window, string title) => window.GetVisualDescendants().OfType<ListBox>()
        .SelectMany(list => list.Items.OfType<TaskView>()).FirstOrDefault(task => task.Title == title);
    static TaskView? FindTaskById(Window window, string taskId) => window.GetVisualDescendants().OfType<ListBox>()
        .SelectMany(list => list.Items.OfType<TaskView>()).FirstOrDefault(task => task.Id == taskId);
    static ListBox FindListContaining(Window window, string title) => window.GetVisualDescendants().OfType<ListBox>()
        .Single(list => list.Items.OfType<TaskView>().Any(task => task.Title == title));
    static ListBox FindListContainingTaskId(Window window, string taskId) => window.GetVisualDescendants().OfType<ListBox>()
        .Single(list => list.Items.OfType<TaskView>().Any(task => task.Id == taskId));
    static TextBlock Inspector(Window window) => Find<TextBlock>(window, "Task inspector");
    static string DescribeBoardScope(BoardView board) =>
        $"instance={System.Runtime.CompilerServices.RuntimeHelpers.GetHashCode(board)}; project={board.ProjectId}; " +
        $"scope={typeof(BoardView).GetField("scopeVersion", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(board)}; " +
        $"selection={typeof(BoardView).GetField("selectionVersion", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(board)}; " +
        $"task={typeof(BoardView).GetField("selectedTaskId", BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(board)}";
    static bool ContainsText(Window window, string text) => window.GetVisualDescendants().OfType<TextBlock>()
        .Any(block => block.Text?.Contains(text, StringComparison.Ordinal) == true);
    static T Find<T>(Window window, string name) where T : Control => window.GetVisualDescendants().OfType<T>()
        .Single(control => AutomationProperties.GetName(control) == name);
    static T? FindOrNull<T>(Window window, string name) where T : Control => window.GetVisualDescendants().OfType<T>()
        .FirstOrDefault(control => AutomationProperties.GetName(control) == name);
    static void Click(Window window, string name) => Find<Button>(window, name).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
    static void WaitForAction(Window window, string status, string button) => Wait(() =>
        Find<TextBlock>(window, "Task action status").Text == status && Find<Button>(window, button).IsEnabled,
        $"native {button.ToLowerInvariant()} action did not finish: {Find<TextBlock>(window, "Task action status").Text}");
    static void Wait(Func<bool> condition, string message)
    {
        var timer = Stopwatch.StartNew();
        while (!condition())
        {
            Dispatcher.UIThread.RunJobs();
            if (timer.Elapsed > TimeSpan.FromSeconds(15)) throw new TimeoutException(message);
            Thread.Sleep(20);
        }
    }
    static void WaitForFallback(Func<bool> condition, string message, Stopwatch? timer = null)
    {
        timer ??= Stopwatch.StartNew();
        while (!condition())
        {
            Dispatcher.UIThread.RunJobs();
            if (timer.Elapsed > FallbackTimeout) throw new TimeoutException(message);
            Thread.Sleep(20);
        }
        Dispatcher.UIThread.RunJobs();
    }
    static void PumpUntilCompleted(Task operation, string message = "the held task detail did not complete after its response was released")
    {
        Wait(() => operation.IsCompleted, message);
        Dispatcher.UIThread.RunJobs();
        operation.GetAwaiter().GetResult();
    }
    static void Expect(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }

    static bool OperationStateFlag(BoardView board, string method, string projectId, string target)
    {
        var state = typeof(BoardView).GetField("operationState", BindingFlags.Instance | BindingFlags.NonPublic)!.GetValue(board)!;
        return (bool)state.GetType().GetMethod(method)!.Invoke(state, [projectId, target])!;
    }
}

sealed record WorkspaceSnapshot(int ProjectReads, int TaskDetailReads, int WriteRequests);

sealed record WorkspaceReady(int Port, int RedirectPort, string OwnerEmail, string GranteeEmail, string OwnerSlug, string GranteeSlug,
    string SecondarySlug, string OwnerProjectId, string OwnerAlternateProjectId, string OwnerAlternateTaskTitle, string OwnerTaskId,
    int OwnerTaskNumber, string OwnerTaskTitle, int BlockerTaskNumber, int SubtaskNumber, string GranteeProjectId, string RunRepo);

sealed class WorkspaceFixture : IDisposable
{
    readonly Process process;
    readonly Channel<JsonElement> messages = Channel.CreateUnbounded<JsonElement>();
    readonly List<JsonElement> pending = [];
    readonly string home;
    readonly Task stdoutReader;
    readonly Task stderrReader;
    readonly object stderrLock = new();
    readonly Queue<string> stderrLines = new();
    string Stderr { get { lock (stderrLock) return string.Join("\n", stderrLines); } }
    public WorkspaceReady Ready { get; private set; } = null!;

    WorkspaceFixture(Process process, string home)
    {
        this.process = process;
        this.home = home;
        stdoutReader = Task.Run(async () =>
        {
            while (await process.StandardOutput.ReadLineAsync() is { } line)
            {
                try { await messages.Writer.WriteAsync(JsonDocument.Parse(line).RootElement.Clone()); }
                catch (JsonException error)
                {
                    messages.Writer.TryComplete(new InvalidDataException("fixture emitted malformed protocol data", error));
                    return;
                }
            }
            messages.Writer.TryComplete();
        });
        stderrReader = Task.Run(async () =>
        {
            while (await process.StandardError.ReadLineAsync() is { } line)
            {
                lock (stderrLock)
                {
                    stderrLines.Enqueue(line.Length > 500 ? line[..500] : line);
                    while (stderrLines.Count > 20) stderrLines.Dequeue();
                }
            }
        });
    }

    public static WorkspaceFixture Start() => StartAsync().ConfigureAwait(false).GetAwaiter().GetResult();

    static async Task<WorkspaceFixture> StartAsync()
    {
        var root = FindRoot();
        var home = Path.Combine(Path.GetTempPath(), $"harness-native-workspace-{Guid.NewGuid():N}");
        Directory.CreateDirectory(home);
        var start = new ProcessStartInfo("bun")
        {
            UseShellExecute = false,
            RedirectStandardInput = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            WorkingDirectory = root,
        };
        start.ArgumentList.Add("run");
        start.ArgumentList.Add(Path.Combine(root, "desktop", "dotnet", "Harness.Desktop.Check", "workspace-fixture.ts"));
        start.Environment["HARNESS_DESKTOP_FIXTURE_HOME"] = home;
        var process = Process.Start(start) ?? throw new Exception("could not start the private TypeScript fixture");
        var fixture = new WorkspaceFixture(process, home);
        try
        {
            var ready = await fixture.WaitForAsync("ready", TimeSpan.FromSeconds(45)).ConfigureAwait(false);
            fixture.Ready = JsonSerializer.Deserialize<WorkspaceReady>(ready.GetRawText(), new JsonSerializerOptions(JsonSerializerDefaults.Web))
                ?? throw new Exception("fixture readiness message was empty");
            return fixture;
        }
        catch
        {
            await fixture.DisposeAsync().ConfigureAwait(false);
            throw;
        }
    }

    public string WaitForEmailCode(string email) => WaitForEmailCodeAsync(email).ConfigureAwait(false).GetAwaiter().GetResult();

    public void WaitForEmailRequest(string email) => WaitForAsync("email-request", TimeSpan.FromSeconds(15),
        item => item.GetProperty("email").GetString() == email).ConfigureAwait(false).GetAwaiter().GetResult();

    public (int Status, int Attempts) WaitForEmailResponse(string email)
    {
        var response = WaitForAsync("email-response", TimeSpan.FromSeconds(15),
            item => item.GetProperty("email").GetString() == email).ConfigureAwait(false).GetAwaiter().GetResult();
        return (response.GetProperty("status").GetInt32(), response.GetProperty("attempts").GetInt32());
    }

    async Task<string> WaitForEmailCodeAsync(string email)
    {
        var message = await WaitForAsync("email", TimeSpan.FromSeconds(15), item => item.GetProperty("email").GetString() == email).ConfigureAwait(false);
        return message.GetProperty("code").GetString() ?? throw new Exception("fixture delivered an empty email code");
    }

    public void Send(string action)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action }));
        process.StandardInput.Flush();
    }

    public void Send(string action, string taskId)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action, taskId }));
        process.StandardInput.Flush();
    }

    public void Send(string action, string taskId, string title)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action, taskId, title }));
        process.StandardInput.Flush();
    }

    public void Send(string action, int requestId)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action, requestId }));
        process.StandardInput.Flush();
    }

    public Uri ApproveDesktopStepUp(string desktopRequestId, bool staleConfirmation = false, bool grantee = false)
    {
        var action = grantee ? "approve-grantee-desktop-step-up" : "approve-desktop-step-up";
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action, desktopRequestId, staleConfirmation }));
        process.StandardInput.Flush();
        var redirect = WaitFor("desktop-step-up-approved").GetProperty("redirect").GetString();
        return new Uri(redirect ?? throw new Exception("step-up approval did not return a loopback callback"));
    }

    public void SendChatPost(string channelId, string body)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "post-chat-as-owner", channelId, body }));
        process.StandardInput.Flush();
    }

    public void SeedChatHistory(string channelId, int rootCount, int replyCount, string? memberId = null)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "seed-chat-history", channelId, rootCount, replyCount, memberId }));
        process.StandardInput.Flush();
    }

    public void SendChatReply(string channelId, string threadRootId, string body)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "post-chat-as-owner", channelId, threadRootId, body }));
        process.StandardInput.Flush();
    }

    public void HoldNextChatHistoryResponse(string channelId)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "hold-next-chat-history-response", channelId }));
        process.StandardInput.Flush();
    }

    public void RemoveChatGroupMember(string channelId, string memberId)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "remove-chat-group-member", channelId, memberId }));
        process.StandardInput.Flush();
    }

    public void SetChatMemberDisplayName(string memberId, string displayName)
    {
        process.StandardInput.WriteLine(JsonSerializer.Serialize(new { action = "set-chat-member-display-name", memberId, displayName }));
        process.StandardInput.Flush();
    }

    public WorkspaceSnapshot Snapshot()
    {
        Send("snapshot");
        var message = WaitForAsync("snapshot", TimeSpan.FromSeconds(5)).ConfigureAwait(false).GetAwaiter().GetResult();
        return new WorkspaceSnapshot(message.GetProperty("projectReadCount").GetInt32(),
            message.GetProperty("taskDetailReadCount").GetInt32(), message.GetProperty("writeRequestCount").GetInt32());
    }

    public JsonElement WaitFor(string type) => WaitForAsync(type, TimeSpan.FromSeconds(20)).ConfigureAwait(false).GetAwaiter().GetResult();

    public JsonElement WaitForTaskCreate(string title) => WaitForAsync("task-create-served", TimeSpan.FromSeconds(20),
        message => message.TryGetProperty("title", out var found) && found.GetString() == title).ConfigureAwait(false).GetAwaiter().GetResult();

    public JsonElement WaitForWorkspaceReadAfter(int readId) => WaitForPumping("workspace-read-started",
        message => message.GetProperty("readId").GetInt32() > readId);

    public JsonElement WaitForPumping(string type)
    {
        return WaitForPumping(type, _ => true);
    }

    public JsonElement WaitForPumping(string type, Func<JsonElement, bool> predicate, TimeSpan? timeout = null)
    {
        bool Matches(JsonElement element) => element.TryGetProperty("type", out var found) && found.GetString() == type && predicate(element);
        for (var index = 0; index < pending.Count; index++)
            if (Matches(pending[index])) return RemovePending(index);
        var timer = Stopwatch.StartNew();
        while (timer.Elapsed < (timeout ?? TimeSpan.FromSeconds(20)))
        {
            Dispatcher.UIThread.RunJobs();
            while (messages.Reader.TryRead(out var message))
            {
                if (Matches(message)) return message;
                pending.Add(message);
            }
            Thread.Sleep(20);
        }
        throw new TimeoutException($"fixture did not emit {type}; child exit={process.HasExited}, stderr={Stderr}");
    }

    async Task<JsonElement> WaitForAsync(string type, TimeSpan timeout, Func<JsonElement, bool>? predicate = null)
    {
        predicate ??= _ => true;
        for (var index = 0; index < pending.Count; index++)
            if (Matches(pending[index])) return RemovePending(index);
        using var cancellation = new CancellationTokenSource(timeout);
        try
        {
            while (await messages.Reader.WaitToReadAsync(cancellation.Token).ConfigureAwait(false))
                while (messages.Reader.TryRead(out var message))
                {
                    if (Matches(message)) return message;
                    pending.Add(message);
                }
        }
        catch (OperationCanceledException) when (cancellation.IsCancellationRequested)
        {
            throw new TimeoutException($"fixture did not emit {type}; child exit={process.HasExited}, stderr={Stderr}");
        }
        throw new EndOfStreamException($"fixture stopped before emitting {type}; stderr={Stderr}");

        bool Matches(JsonElement element) => element.TryGetProperty("type", out var found) && found.GetString() == type && predicate(element);
    }

    JsonElement RemovePending(int index)
    {
        var result = pending[index];
        pending.RemoveAt(index);
        return result;
    }

    public void Dispose() => DisposeAsync().ConfigureAwait(false).GetAwaiter().GetResult();

    async ValueTask DisposeAsync()
    {
        try
        {
            if (!process.HasExited)
            {
                Send("stop");
                process.StandardInput.Close();
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(5));
                try { await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false); }
                catch (OperationCanceledException) when (timeout.IsCancellationRequested)
                {
                    process.Kill(entireProcessTree: true);
                    await process.WaitForExitAsync().ConfigureAwait(false);
                }
            }
            await Task.WhenAll(stdoutReader, stderrReader).ConfigureAwait(false);
        }
        finally
        {
            process.Dispose();
            if (Directory.Exists(home)) Directory.Delete(home, recursive: true);
        }
    }

    static string FindRoot()
    {
        for (var directory = new DirectoryInfo(Environment.CurrentDirectory); directory is not null; directory = directory.Parent)
            if (File.Exists(Path.Combine(directory.FullName, "desktop", "dotnet", "Harness.Desktop.Check", "workspace-fixture.ts")))
                return directory.FullName;
        throw new DirectoryNotFoundException("could not locate the Harness workspace fixture");
    }
}
