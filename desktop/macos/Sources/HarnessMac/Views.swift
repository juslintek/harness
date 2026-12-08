import HarnessKit
import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRestart = false

    var body: some View {
        Group {
            if !model.onboardingCompleted {
                OnboardingWizardView()
            } else if model.serverMode == .remote {
                if model.me == nil { SignInView() } else { MainView() }
            } else {
                switch model.backend.state {
                case .stopped, .starting:
                    VStack(spacing: 12) {
                        ProgressView().accessibilityLabel("Starting backend")
                        Text("Starting backend…")
                        LogView(lines: Array(model.backend.log.suffix(12)))
                            .frame(maxHeight: 200)
                    }
                    .padding()
                case .failed(let reason), .exited(let reason):
                    VStack(spacing: 12) {
                        Label(reason, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                        HStack {
                            Button("Retry") { confirmRestart = true }
                                .keyboardShortcut(.defaultAction)
                            Button("Setup Wizard") { model.reopenOnboarding() }
                        }
                        LogView(lines: Array(model.backend.log.suffix(20)))
                    }
                    .padding()
                case .running:
                    if model.me == nil { SignInView() } else { MainView() }
                }
            }
        }
        .task(id: "\(model.onboardingCompleted)-\(model.serverMode)") { await model.boot() }
        .confirmationDialog("Restart backend?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Restart Backend", role: .destructive) { Task { await model.restartBackend() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active agent runs will stop while the backend restarts.")
        }
    }
}

struct LogView: View {
    let lines: [String]

    var body: some View {
        ScrollView {
            Text(lines.joined(separator: "\n"))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
        }
        .defaultScrollAnchor(.bottom)
        .background(.quaternary.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityLabel("Backend log")
    }
}

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openURL) private var openURL
    @State private var email = ""
    @State private var code = ""
    @State private var codeSent = false
    @State private var busy = false
    @State private var error: String?
    @State private var deliveryFailureCountAtRequest = 0
    @State private var cloudflareStatus: CloudflareStatus?
    @State private var oidcProviders: [OidcPublicProvider] = []
    @FocusState private var focus: Field?

    private enum Field { case email, code }

    var body: some View {
        Form {
            TextField("Email", text: $email)
                .disabled(codeSent || busy)
                .onSubmit(sendCode)
                .focused($focus, equals: .email)
            if codeSent {
                TextField(model.backend.emailCodeDeliveryMode == .developmentConsole ? "Code from email or Backend Log" : "Code from email", text: $code)
                    .onSubmit(verify)
                    .accessibilityLabel("Sign-in code")
                    .focused($focus, equals: .code)
            }
            if model.backend.emailCodeDeliveryMode == .developmentConsole {
                Text("In development mode, codes without SMTP appear in Backend Log.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Show Backend Log") { openWindow(id: "backend-log") }
                    .buttonStyle(.link)
            } else {
                Text("Sign-in codes need working SMTP. For first administrator setup, use harness enroll in Terminal.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
            }
            if let message = model.errorMessage {
                Text(message).foregroundStyle(.red).textSelection(.enabled)
            }
            HStack {
                if codeSent {
                    Button("Use Another Email") { codeSent = false; code = ""; error = nil }
                        .disabled(busy)
                    Button("Sign In", action: verify)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || code.isEmpty)
                } else {
                    Button("Send Code", action: sendCode)
                        .keyboardShortcut(.defaultAction)
                        .disabled(busy || email.isEmpty)
                }
                if busy { ProgressView().controlSize(.small).accessibilityLabel("Working") }
            }
            if cloudflareStatus?.enabled == true || !oidcProviders.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 6) {
                    if let cf = cloudflareStatus, cf.enabled {
                        Button(cf.name == "Cloudflare Access" ? "Sign in with Cloudflare" : "Sign in with \(cf.name)") {
                            openBrowserSSO(path: "/api/auth/cloudflare/start")
                        }
                    }
                    ForEach(oidcProviders) { provider in
                        Button("Sign in with \(provider.name)") {
                            openBrowserSSO(path: "/api/auth/oidc/\(provider.id)/start")
                        }
                    }
                }
            }
        }
        .frame(width: 360)
        .padding()
        .task {
            focus = .email
            await loadSSOOptions()
        }
        .onChange(of: codeSent) { focus = codeSent ? .code : .email }
        .onChange(of: model.backend.emailCodeDeliveryFailureCount) { _, count in
            guard codeSent, count > deliveryFailureCountAtRequest else { return }
            codeSent = false
            code = ""
            error = model.backend.emailCodeDeliveryFailureMessage
        }
    }

    private func sendCode() {
        guard !busy, !email.isEmpty, let client = model.client else { return }
        deliveryFailureCountAtRequest = model.backend.emailCodeDeliveryFailureCount
        run {
            try await client.requestCode(email: email)
            if model.backend.emailCodeDeliveryFailureCount > deliveryFailureCountAtRequest {
                error = model.backend.emailCodeDeliveryFailureMessage
            } else {
                codeSent = true
            }
        }
    }

    private func verify() {
        guard !busy, !code.isEmpty, let client = model.client else { return }
        let generation = model.sessionGeneration
        busy = true
        error = nil
        Task {
            do {
                _ = try await client.verify(email: email, code: code)
                guard model.isCurrent(client, generation: generation) else { busy = false; return }
                await model.refresh(ifCurrent: client, generation: generation)
            } catch APIError.unauthorized {
                guard model.isCurrent(client, generation: generation) else { busy = false; return }
                error = "Server error 401: wrong or expired code"
            } catch {
                guard model.isCurrent(client, generation: generation) else { busy = false; return }
                self.error = error.localizedDescription
            }
            busy = false
        }
    }

    private func run(_ work: @escaping () async throws -> Void) {
        busy = true
        error = nil
        Task {
            do { try await work() } catch { self.error = error.localizedDescription }
            busy = false
        }
    }

    private func loadSSOOptions() async {
        guard let client = model.client else { return }
        if let cf = try? await client.cloudflareStatus() {
            cloudflareStatus = cf
        }
        if let providers = try? await client.oidcPublicProviders() {
            oidcProviders = providers
        }
    }

    private func openBrowserSSO(path: String) {
        guard let client = model.client,
              let url = URL(string: "\(client.origin)\(path)") else { return }
        openURL(url)
    }
}

enum Pane: Hashable { case account, backend, chat, runs, approvals, board(String) }
enum MonitorPane: Hashable { case approvals, runs }

struct MonitorSelectionState {
    var pane: Pane?
    var runSelection: String?

    mutating func clearMonitorSelection(_ monitor: MonitorPane? = nil) {
        if monitor == nil || monitor == .runs { runSelection = nil }
        if (monitor == nil && (pane == .runs || pane == .approvals)) ||
            (monitor == .approvals && pane == .approvals) ||
            (monitor == .runs && pane == .runs) {
            pane = nil
        }
    }
}

struct MainView: View {
    @Environment(AppModel.self) private var model
    @State private var monitorSelection = MonitorSelectionState(pane: nil, runSelection: nil)
    @State private var orgSlug: String?
    @State private var projects: [Project] = []
    @State private var projectsPhase = Phase.loading
    @State private var projectsOrgSlug: String?
    @State private var showNewOrg = false
    @State private var showNewProject = false
    @State private var approvals: [Approval] = []
    @State private var approvalsPhase = Phase.loading
    @State private var approvalActionSnapshot = ApprovalActionSnapshot()
    @State private var approvalsLoadGate = MonitorLoadGate()
    @State private var deniedMonitors: Set<MonitorPane> = []
    @State private var runStopLatch = RunStopLatch()

    private var isInstanceAdmin: Bool { model.me?.user.instanceAdmin == true }
    /// The same gate as the server's: an instance admin, or an owner or admin of any org.
    private var canDecide: Bool { isInstanceAdmin || model.orgs.contains { $0.role == "owner" || $0.role == "admin" } }
    private var waitingCount: Int { approvals.filter { $0.isWaiting() }.count }

    private var pane: Pane? {
        get { monitorSelection.pane }
        nonmutating set { monitorSelection.pane = newValue }
    }

    private var runSelection: String? {
        get { monitorSelection.runSelection }
        nonmutating set { monitorSelection.runSelection = newValue }
    }

    private var org: Org? { model.orgs.first { $0.slug == orgSlug } ?? model.orgs.first }

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { pane }, set: { pane = $0 })) {
                Section("Work") {
                    ForEach(projects) { project in
                        Label(project.name, systemImage: "rectangle.3.group").tag(Pane.board(project.id))
                            .help("Board of \(project.name)")
                    }
                    Label("Chat", systemImage: "bubble.left.and.bubble.right").tag(Pane.chat)
                    if projectsPhase == .unavailable {
                        Text("Not available on this backend").foregroundStyle(.secondary)
                    } else if case .failed(let message) = projectsPhase {
                        Text(message).foregroundStyle(.red)
                        Button("Retry") { Task { await loadProjects() } }
                    }
                }
                if canOpenMonitor(.approvals) || canOpenMonitor(.runs) {
                    Section("Monitor") {
                        if canOpenMonitor(.approvals) {
                            Label("Approvals", systemImage: "checkmark.shield").badge(waitingCount).tag(Pane.approvals)
                        }
                        if canOpenMonitor(.runs) { Label("Runs", systemImage: "play.circle").tag(Pane.runs) }
                    }
                }
                Section {
                    Label("Account", systemImage: "person.crop.circle").tag(Pane.account)
                    Label("Backend", systemImage: "server.rack").tag(Pane.backend)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
            .safeAreaInset(edge: .top) {
                if !model.orgs.isEmpty {
                    Picker("Organisation", selection: Binding(get: { org?.slug }, set: { orgSlug = $0 })) {
                        ForEach(model.orgs) { org in Text(org.role.map { "\(org.name) · \($0)" } ?? org.name).tag(Optional(org.slug)) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)
                }
            }
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Button("Organisation", systemImage: "plus") { showNewOrg = true }
                        .help("New organisation")
                    if org != nil {
                        Button("Project", systemImage: "plus.rectangle") { showNewProject = true }
                            .help("New project")
                    }
                }
                .lineLimit(1)
                .buttonStyle(.borderless)
                .labelStyle(.titleAndIcon)
                .padding(8)
            }
        } detail: {
            detail
        }
        .task(id: org?.id) { await loadProjects() }
        .task(id: "\(model.sessionGeneration):\(canDecide):\(deniedMonitors.contains(.approvals))") {
            guard canDecide, !deniedMonitors.contains(.approvals), let client = model.client else { return }
            await loadApprovals()
            if isInstanceAdmin {
                await client.watch(topic: "approvals", onEvent: { _ in await loadApprovals() }, onDisconnect: { await loadApprovals() })
            } else {
                // Only instance admins may subscribe to the approvals topic, so an org admin polls.
                while (try? await Task.sleep(for: .seconds(15))) != nil { await loadApprovals() }
            }
        }
        .onChange(of: model.sessionGeneration) { _, _ in
            clearMonitorState()
            if !canDecide {
                deniedMonitors.remove(.approvals)
            }
            if !isInstanceAdmin {
                deniedMonitors.remove(.runs)
            }
        }
        .sheet(isPresented: $showNewOrg) {
            TwoFieldSheet(title: "New Organisation", first: "Name", second: "Slug (lowercase letters, digits, - and _)") { name, slug in
                guard let client = model.client else { return }
                let generation = model.sessionGeneration
                let created = try await model.createOrg(name: name, slug: slug, client: client, generation: generation)
                orgSlug = created.slug
            }
        }
        .sheet(isPresented: $showNewProject) {
            TwoFieldSheet(title: "New Project", first: "Key (for example WEB)", second: "Name") { key, name in
                guard let client = model.client, let org else { return }
                let created = try await client.createProject(orgSlug: org.slug, key: key, name: name)
                await loadProjects()
                pane = .board(created.id)
            }
        }
    }

    @ViewBuilder private var detail: some View {
        switch pane {
        case .account: AccountView()
        case .backend: BackendView()
        case .chat:
            if let client = model.client, let org {
                ChatView(client: client, org: org)
            } else {
                ContentUnavailableView("Select an organisation", systemImage: "building.2")
            }
        case .runs:
            if let client = model.client, canOpenMonitor(.runs) {
                let generation = model.sessionGeneration
                let sessionIdentity = "\(ObjectIdentifier(client)):\(model.me?.session.id ?? "")"
                RunsView(client: client, selection: Binding(get: { runSelection }, set: { runSelection = $0 }),
                         stopLatch: $runStopLatch, sessionGeneration: generation, sessionIdentity: sessionIdentity,
                         canActNow: { model.client === client && model.sessionGeneration == generation && model.me?.user.instanceAdmin == true && !deniedMonitors.contains(.runs) },
                         onAuthorizationFailure: { failure in await monitorAuthorizationFailed(failure, monitor: .runs, client: client, generation: generation) })
                    .id(generation)
            } else {
                ContentUnavailableView("Runs require an instance admin session", systemImage: "lock.shield")
            }
        case .approvals:
            if let client = model.client, canOpenMonitor(.approvals) {
                let generation = model.sessionGeneration
                ApprovalsView(client: client, approvals: approvals, phase: approvalsPhase,
                              actionsEnabled: approvalsPhase == .ready && approvalActionSnapshot.isCurrent && canOpenMonitor(.approvals),
                              canActNow: { model.client === client && model.sessionGeneration == generation && canOpenMonitor(.approvals) },
                              reload: loadApprovals,
                              applyDecision: { decided in
                                  guard model.client === client, model.sessionGeneration == generation else { return }
                                  approvalsLoadGate.invalidate()
                                  approvalActionSnapshot.applyDecision(decided)
                                  if let index = approvals.firstIndex(where: { $0.id == decided.id }) { approvals[index] = decided }
                              },
                              invalidateSnapshot: { status in
                                  guard model.client === client, model.sessionGeneration == generation else { return }
                                  guard approvalActionSnapshot.invalidateAfterConflict(status: status) else { return }
                                  approvalsLoadGate.invalidate()
                                  approvalsPhase = .loading
                              },
                              resolveApproval: { id in approvalActionSnapshot.resolve(id) },
                              onAuthorizationFailure: { failure in await monitorAuthorizationFailed(failure, monitor: .approvals, client: client, generation: generation) },
                              openRun: isInstanceAdmin ? { runSelection = $0; pane = .runs } : nil)
                    .id(generation)
            } else {
                ContentUnavailableView("Approvals require an authorized monitor session", systemImage: "lock.shield")
            }
        case .board(let id):
            if let client = model.client, let org, let project = projects.first(where: { $0.id == id }) {
                BoardView(client: client, org: org, project: project)
            } else {
                ContentUnavailableView("Select a project", systemImage: "rectangle.3.group")
            }
        case nil:
            if !deniedMonitors.isEmpty {
                ContentUnavailableView {
                    Label("Monitor access was refused", systemImage: "lock.shield")
                } description: {
                    Text("The backend denied this monitor request. Check the current account and try again.")
                } actions: {
                    Button("Check account and retry") {
                        Task {
                            await model.refresh()
                            deniedMonitors.removeAll()
                            if canDecide { await loadApprovals() }
                        }
                    }
                }
            } else if model.orgs.isEmpty {
                ContentUnavailableView {
                    Label("No organisation yet", systemImage: "building.2")
                } actions: {
                    Button("Create Organisation") { showNewOrg = true }
                }
            } else if projectsPhase == .ready && projects.isEmpty {
                ContentUnavailableView {
                    Label("No projects yet", systemImage: "rectangle.3.group")
                } actions: {
                    Button("New Project") { showNewProject = true }
                }
            } else {
                PhaseView(phase: projectsPhase) { Task { await loadProjects() } }
            }
        }
    }

    private func loadApprovals() async {
        guard !deniedMonitors.contains(.approvals), canDecide, let client = model.client else {
            approvals = []
            return
        }
        let request = approvalsLoadGate.begin(sessionGeneration: model.sessionGeneration)
        do {
            let fetched = try await client.approvals()
            guard model.client === client,
                  approvalsLoadGate.authorize(request, currentSessionGeneration: model.sessionGeneration) else { return }
            approvals = fetched
            approvalActionSnapshot.confirm(fetched)
            approvalsPhase = .ready
            deniedMonitors.remove(.approvals)
        } catch let failure as APIError where failure == .unauthorized || failure == .forbidden {
            guard model.client === client,
                  approvalsLoadGate.deny(request, currentSessionGeneration: model.sessionGeneration) else { return }
            if failure == .unauthorized {
                clearMonitorState()
                deniedMonitors = [.approvals, .runs]
            } else {
                approvalActionSnapshot.invalidate()
                approvals = []
                approvalsPhase = Phase(failure)
                clearMonitorSelection(.approvals)
                deniedMonitors.insert(.approvals)
            }
            await model.refresh()
        } catch {
            guard !Task.isCancelled, model.client === client,
                  approvalsLoadGate.accepts(request, currentSessionGeneration: model.sessionGeneration) else { return }
            approvalActionSnapshot.invalidate()
            approvalsPhase = Phase(error)
        }
    }

    private func canOpenMonitor(_ monitor: MonitorPane) -> Bool {
        guard !deniedMonitors.contains(monitor) else { return false }
        switch monitor {
        case .approvals: return canDecide
        case .runs: return isInstanceAdmin
        }
    }

    private func clearMonitorSelection(_ monitor: MonitorPane? = nil) {
        monitorSelection.clearMonitorSelection(monitor)
    }

    private func clearMonitorState() {
        approvalsLoadGate.invalidate()
        approvalActionSnapshot.invalidate()
        approvals = []
        approvalsPhase = .loading
        clearMonitorSelection()
    }

    private func monitorAuthorizationFailed(_ failure: APIError, monitor: MonitorPane, client: APIClient, generation: UInt64) async {
        guard model.client === client, model.sessionGeneration == generation else { return }
        if failure == .unauthorized {
            clearMonitorState()
            deniedMonitors = [.approvals, .runs]
        } else {
            deniedMonitors.insert(monitor)
            if monitor == .approvals {
                approvalsLoadGate.invalidate()
                approvalActionSnapshot.invalidate()
                approvals = []
                approvalsPhase = Phase(failure)
            }
            if monitor == .runs { runSelection = nil }
            clearMonitorSelection(monitor)
        }
        await model.refresh()
    }

    private func loadProjects() async {
        guard let client = model.client, let org else {
            projects = []
            return
        }
        let requestedOrgID = org.id
        projectsPhase = .loading
        // Rows from another org must not stay clickable if this fetch fails.
        if projectsOrgSlug != org.slug {
            projects = []
            if case .board = pane { pane = nil }
        }
        do {
            let fetched = try await client.projects(orgSlug: org.slug)
            guard model.client === client, self.org?.id == requestedOrgID else { return }
            projects = fetched
            projectsOrgSlug = org.slug
            projectsPhase = .ready
            // Only a missing or vanished selection falls back to the first board; Chat, Runs and the rest stay put.
            if case .board(let id) = pane, !projects.contains(where: { $0.id == id }) { pane = nil }
            if pane == nil { pane = projects.first.map { .board($0.id) } }
        } catch {
            // Same-org reload keeps its rows: a failed refresh must not make the sidebar entries vanish.
            guard !Task.isCancelled, model.client === client, self.org?.id == requestedOrgID else { return }
            projectsPhase = Phase(error)
        }
    }
}

struct AccountView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let me = model.me {
                Form {
                    LabeledContent("Name", value: me.user.name)
                    LabeledContent("Email", value: me.user.email)
                    LabeledContent("Sign-in method", value: me.session.method)
                }
            }
            Text("Sessions").font(.headline)
            Table(model.sessions) {
                TableColumn("Device") { Text($0.userAgent ?? "Unknown").lineLimit(1).help($0.userAgent ?? "") }
                    .width(min: 120, ideal: 220)
                TableColumn("Method") { Text($0.method) }.width(60)
                TableColumn("Created") { Text($0.created, format: .dateTime.day().month().year().hour().minute()) }
                TableColumn("Last seen") { Text($0.lastSeen, format: .dateTime.day().month().year().hour().minute()) }
                TableColumn("") { session in
                    if session.current {
                        Text("This session").foregroundStyle(.secondary)
                    } else {
                        Button("Revoke", role: .destructive) { Task { await model.revoke(session) } }
                            .accessibilityLabel("Revoke session from \(session.userAgent ?? "unknown device")")
                    }
                }
                .width(90)
            }
            .overlay {
                if let message = model.errorMessage {
                    ContentUnavailableView("Could not load sessions", systemImage: "exclamationmark.triangle", description: Text(message))
                } else if model.loading && model.sessions.isEmpty {
                    ProgressView().accessibilityLabel("Loading sessions")
                } else if model.sessions.isEmpty {
                    ContentUnavailableView("No sessions", systemImage: "person.crop.circle.badge.questionmark")
                }
            }
        }
        .padding()
        .navigationTitle("Account")
        .toolbar {
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refresh() } }
                .disabled(model.loading)
        }
    }
}

struct BackendView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmRestart = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Form {
                LabeledContent("Instance", value: model.backend.health?.instanceId ?? "-")
                LabeledContent("Version", value: model.backend.health?.version ?? "-")
                if case .running(let port) = model.backend.state {
                    LabeledContent("Port", value: String(port))
                }
                LabeledContent("State", value: Self.describe(model.backend.state))
            }
            if let warning = model.backend.shutdownWarning {
                Notice(title: "Backend shutdown warning", message: warning, isError: true)
            }
            LogView(lines: model.backend.log)
        }
        .padding()
        .navigationTitle("Backend")
        .toolbar {
            Button("Restart Backend", systemImage: "arrow.clockwise") { confirmRestart = true }
                .help("Restarting uses a new port, so you have to sign in again")
        }
        .confirmationDialog("Restart backend?", isPresented: $confirmRestart, titleVisibility: .visible) {
            Button("Restart Backend", role: .destructive) { Task { await model.restartBackend() } }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Active agent runs will stop while the backend restarts.")
        }
    }

    private static func describe(_ state: BackendState) -> String {
        switch state {
        case .stopped: "Stopped"
        case .starting: "Starting"
        case .running(let port): "Running on port \(port)"
        case .failed(let reason): "Failed: \(reason)"
        case .exited(let reason): "Stopped unexpectedly: \(reason)"
        }
    }
}
