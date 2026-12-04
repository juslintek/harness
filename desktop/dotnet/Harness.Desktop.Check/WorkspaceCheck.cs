using System.Diagnostics;
using System.Reflection;
using System.Text.Json;
using System.Threading.Channels;
using Avalonia.Automation;
using Avalonia.Controls;
using Avalonia.Interactivity;
using Avalonia.Threading;
using Avalonia.VisualTree;
using Harness.Core;
using Harness.Desktop;

static class WorkspaceCheck
{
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
        var window = new MainWindow();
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
            Expect(initialDetails.Contains("Seeded blocker", StringComparison.Ordinal), "task blocker was not shown");
            Expect(initialDetails.Contains("Seeded subtask", StringComparison.Ordinal), "task subtask was not shown");
            Expect(initialDetails.Contains("Fixture comment visible", StringComparison.Ordinal), "task comment was not shown");
            Wait(() => !String.Equals(Inspector(window).Text, "Loading task details…", StringComparison.Ordinal),
                "the initial task detail refresh did not settle");
            Console.WriteLine("WORKSPACE task inspected");

            var api = session.Client!;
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

            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            fixture.Send("remove-seeded-blocker");
            fixture.WaitFor("blocker-removed");
            var firstTaskList = FindListContaining(window, fixture.Ready.OwnerTaskTitle);
            firstTaskList.SelectedItem = FindTask(window, "Seeded blocker");
            fixture.WaitForPumping("held-task-read");
            firstTaskList.SelectedItem = FindTask(window, fixture.Ready.OwnerTaskTitle);
            Wait(() => Inspector(window).Text?.Contains(fixture.Ready.OwnerTaskTitle, StringComparison.Ordinal) == true,
                "the other task detail did not load while the missing task revalidation was held");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Wait(() => FindTask(window, "Seeded blocker") is null &&
                Find<TextBlock>(window, "Board status").Text?.EndsWith("tasks loaded.", StringComparison.Ordinal) == true,
                "the board did not render the deleted blocker removal and settle its status");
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

            fixture.Send("hold-next-task-read");
            fixture.WaitFor("armed-task-read");
            projects.SelectedItem = null;
            SelectProject(projects, ownerProject.Id);
            fixture.WaitFor("held-task-read");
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
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null && projects.IsEnabled,
                "the A to B to A board selection did not finish");
            fixture.Send("release-task-read");
            fixture.WaitFor("released-task-read");
            Dispatcher.UIThread.RunJobs();
            Expect(ProjectItems(projects).Single(project => project.Id == fixture.Ready.OwnerProjectId).OrgId == ownerProject.OrgId,
                "late project response replaced the current shared-project selection");
            Expect(!ContainsText(window, "Could not load"), "late project response left a stale error indicator");
            Expect(projects.IsEnabled, "late project response changed the busy state of the current selection");
            Console.WriteLine("WORKSPACE A-B-A response released");

            Click(window, "Account");
            fixture.Send("hold-next-workspace-read");
            fixture.WaitFor("armed-workspace-read");
            Click(window, "Workspace");
            fixture.WaitFor("held-workspace-read");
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
            fixture.WaitFor("held-workspace-read");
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
            Thread.Sleep(150);
            Expect(beforeDetachedClearAction == fixture.Snapshot(),
                "a detached board action issued a request after project selection was cleared");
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

            fixture.Send("revoke-owner-project");
            fixture.WaitFor("project-revoked");
            Click(window, "Refresh tasks");
            Wait(() => ProjectItems(projects).All(project => project.Id != fixture.Ready.OwnerProjectId),
                "the revoked project remained in the accessible project list");
            Expect(FindTask(window, fixture.Ready.OwnerTaskTitle) is null,
                "revoked project tasks remained visible after access was lost");
            Expect(FindOrNull<TextBlock>(window, "Task inspector") is null,
                "the inspector retained protected task details after project access was lost");
            Console.WriteLine("WORKSPACE revoked project cleared");

            SelectProject(projects, granteeProject.Id);
            Wait(() => FindTask(window, "Grantee task") is not null, "the grantee-owned project did not remain accessible");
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
            var ownerMe = Task.Run(() => Session(window).Client!.MeAsync()).GetAwaiter().GetResult();
            Expect(ownerMe.Session.Method == "email" && ownerMe.User.Email == fixture.Ready.OwnerEmail && ownerMe.User.Id != granteeMe.User.Id,
                "native account switch did not open a distinct owner email session");
            SelectOrg(Find<ComboBox>(window, "Organisation"), fixture.Ready.OwnerSlug);
            var ownerProjects = Find<ComboBox>(window, "Project");
            Wait(() => ProjectItems(ownerProjects).Any(project => project.Id == fixture.Ready.OwnerProjectId),
                "owner project did not appear after switching accounts");
            SelectProject(ownerProjects, fixture.Ready.OwnerProjectId);
            Wait(() => FindTask(window, fixture.Ready.OwnerTaskTitle) is not null, "owner account could not reopen its task");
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
    static ListBox FindListContaining(Window window, string title) => window.GetVisualDescendants().OfType<ListBox>()
        .Single(list => list.Items.OfType<TaskView>().Any(task => task.Title == title));
    static TextBlock Inspector(Window window) => Find<TextBlock>(window, "Task inspector");
    static bool ContainsText(Window window, string text) => window.GetVisualDescendants().OfType<TextBlock>()
        .Any(block => block.Text?.Contains(text, StringComparison.Ordinal) == true);
    static T Find<T>(Window window, string name) where T : Control => window.GetVisualDescendants().OfType<T>()
        .Single(control => AutomationProperties.GetName(control) == name);
    static T? FindOrNull<T>(Window window, string name) where T : Control => window.GetVisualDescendants().OfType<T>()
        .FirstOrDefault(control => AutomationProperties.GetName(control) == name);
    static void Click(Window window, string name) => Find<Button>(window, name).RaiseEvent(new RoutedEventArgs(Button.ClickEvent));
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
    static void PumpUntilCompleted(Task operation)
    {
        Wait(() => operation.IsCompleted, "the held task detail did not complete after its response was released");
        Dispatcher.UIThread.RunJobs();
        operation.GetAwaiter().GetResult();
    }
    static void Expect(bool condition, string message)
    {
        if (!condition) throw new Exception(message);
    }
}

sealed record WorkspaceReady(int Port, int RedirectPort, string OwnerEmail, string GranteeEmail, string OwnerSlug, string GranteeSlug,
    string SecondarySlug, string OwnerProjectId, string OwnerTaskId, int OwnerTaskNumber, string OwnerTaskTitle, int BlockerTaskNumber, int SubtaskNumber,
    string GranteeProjectId);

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

    public int Snapshot()
    {
        Send("snapshot");
        var message = WaitForAsync("snapshot", TimeSpan.FromSeconds(5)).ConfigureAwait(false).GetAwaiter().GetResult();
        return message.GetProperty("projectReadCount").GetInt32();
    }

    public JsonElement WaitFor(string type) => WaitForAsync(type, TimeSpan.FromSeconds(20)).ConfigureAwait(false).GetAwaiter().GetResult();

    public JsonElement WaitForPumping(string type)
    {
        bool Matches(JsonElement element) => element.TryGetProperty("type", out var found) && found.GetString() == type;
        for (var index = 0; index < pending.Count; index++)
            if (Matches(pending[index])) return RemovePending(index);
        var timer = Stopwatch.StartNew();
        while (timer.Elapsed < TimeSpan.FromSeconds(20))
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
