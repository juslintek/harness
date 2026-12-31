import Foundation

@MainActor
final class BackendUpdateOwner {
    typealias Wire = BackendUpdateWire
    typealias Retained = BackendRetainedInstallation
    enum Failure: Error { case state, identity, metadata, health, cleanup, pin, sequence }
    enum State: String {
        case stopped, starting, idle, startingCoordinator, bindingCoordinator, coordinatorReady, preparingReply
        case awaitingCommit, commitReply, quiescing, publishing, adopting, confirmingRecipient, confirmingSource, awaitingDrained
        case awaitingSourceExit, awaitingSnapshot, awaitingCandidateLaunch, startingCandidate, spawningReply, bindingCandidate
        case standby, aborting, awaitingRestore, awaitingPreviousLaunch, startingPrevious, bindingPrevious
        case activating, awaitingActiveReady, checkingHealth, confirmingActive, awaitingTerminal, completing, terminalReply
        case awaitingCleaned, awaitingCoordinatorExit, retiring, cancellingCoordinator, cancellingReply, blocked
    }

    private struct Child {
        let process: Process
        let generation: UInt64
        let epoch: String
        func matches(_ peer: BackendControlServer.Peer) -> Bool {
            process === peer.process && generation == peer.generation && epoch == peer.epoch
        }
    }

    private enum ExitKind { case previous, candidate, cancelledCoordinator, cleanedCoordinator }
    private struct ExpectedExit {
        let child: Child
        let kind: ExitKind
        var socketClosed = false
        var reaped: BackendUpdateChildren.Reaped?
    }

    private final class Transaction {
        let reservation: BackendUpdateReservation
        let previous: Retained.Pin
        let candidate: Retained.Pin
        let current: Retained.Current
        let prepare: Wire.Envelope
        var coordinator: Child?
        var candidateChild: Child?
        var previousChild: Child?
        var launch: Wire.Envelope?
        var cancel: Wire.Envelope?
        var terminal: Wire.Envelope?
        var facts: Wire.GrantFacts?
        var transferSource: Child?
        var transferRecipient: Child?
        var snapshotVersion: UInt64?
        var activeReadiness: BackendControlServer.Readiness?
        var outcome: Wire.Outcome = .done

        init(reservation: BackendUpdateReservation, previous: Retained.Pin, candidate: Retained.Pin,
             current: Retained.Current, prepare: Wire.Envelope) {
            self.reservation = reservation
            self.previous = previous
            self.candidate = candidate
            self.current = current
            self.prepare = prepare
        }

        var selectedPin: Retained.Pin { outcome == .done ? candidate : previous }
        var selectedChild: Child? { outcome == .done ? candidateChild : previousChild }
    }

    private(set) var state: State = .stopped
    var onReady: ((BackendControlServer.Readiness, Health) -> Void)?
    var onOutput: ((BackendUpdateChildren.Output, Bool) -> Void)?
    var onBlocked: ((Error) -> Void)?
    private let server: BackendControlServer
    private let children: BackendUpdateChildren
    private let guardOwner: Retained.Guard
    private var epoch: String
    private var base: Retained.Pin
    private var active: Child?
    private var transaction: Transaction?
    private var expectedExit: ExpectedExit?
    private var nextGeneration: UInt64 = 1
    private var publishedReadiness: BackendControlServer.Readiness?
    private var initialReady: BackendControlServer.Readiness?
    private var initialHealth: Health?
    private var initialCapabilities = false

    init(server: BackendControlServer, guard owner: Retained.Guard, previous: Retained.Pin, launch: BackendLaunch) throws {
        guard let endpoint = server.endpoint, previous.installation.metadata.supportsEmbeddedSelfupdate else { throw Failure.metadata }
        try owner.assertHeld()
        try previous.assertUnchanged()
        _ = try Retained.current(previous: previous)
        self.server = server
        epoch = endpoint.epoch
        guardOwner = owner
        base = previous
        children = BackendUpdateChildren(server: server, home: owner.home, launch: launch)
        children.currentRole = { [weak self] process, generation, epoch in
            self?.role(process: process, generation: generation, epoch: epoch)
        }
        children.onOutput = { [weak self] output in
            guard let self, self.state != .stopped, output.epoch == self.epoch,
                  let role = self.role(process: output.process, generation: output.generation, epoch: output.epoch),
                  role == output.role else { return }
            let serving = self.publishedReadiness.map {
                $0.process === output.process && $0.generation == output.generation
            } ?? false
            let sourceStillServing = self.transaction?.reservation.swappingAt == nil
                || self.transaction?.activeReadiness?.process === output.process
            self.onOutput?(output, serving && sourceStillServing && role != .coordinator && self.state != .blocked)
        }
        children.onExit = { [weak self] in self?.exited($0) }
        server.onCommand = { [weak self] peer, command in self?.perform { try self?.command(peer, command) } }
        server.onResponse = { [weak self] peer, response in self?.perform { try self?.response(peer, response) } }
        server.onResponseWritten = { [weak self] peer, response in self?.perform { try self?.written(peer, response) } }
        server.onCapabilities = { [weak self] peer, _ in self?.perform { try self?.capabilities(peer) } }
        server.onReady = { [weak self] in self?.ready($0) }
        server.onDrained = { [weak self] in self?.drained($0) }
        server.onFailure = { [weak self] failure in
            guard let self, self.state != .stopped else { return }
            switch failure.origin {
            case .unregisteredPeer: break
            case .listener(let epoch):
                if epoch == self.epoch { self.block(failure.error) }
            case let .registered(process, generation, epoch):
                if self.role(process: process, generation: generation, epoch: epoch) != nil { self.block(failure.error) }
            }
        }
    }

    func start() throws {
        guard state == .stopped, transaction == nil, expectedExit == nil else { throw Failure.state }
        try BackendUpdateColdStart.requireClear(home: guardOwner.home)
        try base.assertUnchanged()
        _ = try Retained.current(previous: base)
        if server.endpoint == nil { _ = try server.start() }
        guard let endpoint = server.endpoint else { throw Failure.state }
        epoch = endpoint.epoch
        publishedReadiness = nil
        initialReady = nil
        initialHealth = nil
        initialCapabilities = false
        state = .starting
        do { active = try launch(base, mode: .initialPrevious) }
        catch { block(error); throw error }
    }

    func stop() async -> Bool {
        state = .blocked
        var confirmed = true
        var reaped: [BackendUpdateChildren.ShutdownProof] = []
        for child in children.owned {
            do {
                let result = try await children.shutdownAndReap(process: child.process, generation: child.generation, epoch: child.epoch)
                confirmed = confirmed && result.outputDrained && result.processGroupGone
                reaped.append(result)
            } catch { confirmed = false }
        }
        if confirmed {
            server.shutdown()
            for child in reaped {
                do { try children.releaseReaped(process: child.process, generation: child.generation, epoch: child.epoch) }
                catch { confirmed = false }
            }
            if confirmed { active = nil; state = .stopped }
        }
        return confirmed
    }

    private func launch(_ pin: Retained.Pin, mode: BackendUpdateChildren.Mode) throws -> Child {
        guard state != .blocked, let endpoint = server.endpoint, nextGeneration <= Wire.maximumInteger else { throw Failure.state }
        try pin.assertUnchanged()
        let generation = nextGeneration
        nextGeneration += 1
        let process = try children.launch(installation: pin.installation, release: pin.release, mode: mode, generation: generation)
        return Child(process: process, generation: generation, epoch: endpoint.epoch)
    }

    private func role(process: Process, generation: UInt64, epoch: String) -> Wire.Role? {
        let matches: (Child?) -> Bool = { $0?.process === process && $0?.generation == generation && $0?.epoch == epoch }
        if matches(transaction?.coordinator) { return .coordinator }
        if matches(transaction?.candidateChild) { return .candidate }
        if matches(transaction?.previousChild) || matches(active) { return .previous }
        return nil
    }

    private func perform(_ operation: () throws -> Void) {
        guard state != .blocked, state != .stopped else { return }
        do { try operation() } catch { block(error) }
    }

    private func block(_ error: Error) {
        guard state != .blocked else { return }
        state = .blocked
        onBlocked?(error)
    }

    private func send(_ operation: Wire.Operation, _ child: Child, body: Wire.Body = .empty, tx: String? = nil) throws {
        _ = try server.send(operation, body: body, to: child.process, generation: child.generation, transaction: tx)
    }

    private func respond(_ operation: Wire.Operation, _ child: Child, to command: Wire.Envelope, body: Wire.Body = .empty) throws {
        try server.respond(operation, body: body, to: command, process: child.process, generation: child.generation)
    }

    private func participant(_ child: Child) throws -> Wire.Participant {
        try children.participant(process: child.process, generation: child.generation)
    }

    private func requireRecord(_ context: Transaction, status: String, swappingAt: UInt64? = nil) throws {
        guard let record = try BackendUpdateDatabase.read(home: guardOwner.home, id: context.reservation.plan.pin.id),
              record.pin == context.reservation.plan.pin, record.status == status,
              swappingAt == nil || record.swappingAt == swappingAt else { throw Failure.pin }
    }

    private func capabilities(_ peer: BackendControlServer.Peer) throws {
        let child: Child
        let pin: Retained.Pin
        if state == .starting, let active, active.matches(peer) { child = active; pin = base }
        else if state == .startingCoordinator, let context = transaction, let coordinator = context.coordinator, coordinator.matches(peer) {
            child = coordinator; pin = context.previous
        } else if state == .startingCandidate, let context = transaction, let candidate = context.candidateChild, candidate.matches(peer) {
            child = candidate; pin = context.candidate
        } else if state == .startingPrevious, let context = transaction, let previous = context.previousChild, previous.matches(peer) {
            child = previous; pin = context.previous
        } else { throw Failure.state }
        let hello = try server.hello(process: child.process, generation: child.generation)
        guard hello.version.utf8.elementsEqual(pin.release.version.utf8), hello.commit == pin.release.commit else { throw Failure.metadata }
        _ = try participant(child)
        if state == .starting { initialCapabilities = true; try finishInitial(); return }
        guard let context = transaction else { throw Failure.state }
        if state == .startingCoordinator {
            state = .bindingCoordinator
            try send(.bind, child, body: .bind(.init(role: .coordinator, plan: context.reservation.plan)), tx: context.reservation.transaction)
        } else {
            guard let command = context.launch, let coordinator = context.coordinator else { throw Failure.state }
            state = .spawningReply
            try respond(.spawned, coordinator, to: command, body: .spawned(.init(child: try participant(child))))
        }
    }

    private func finishInitial() throws {
        guard state == .starting, initialCapabilities, let health = initialHealth, let ready = initialReady else { return }
        try children.freezeBoundPort(ready.port)
        state = .idle
        publishedReadiness = ready
        onReady?(ready, health)
    }

    private func ready(_ readiness: BackendControlServer.Readiness) {
        let isInitial = state == .starting
        let context = isInitial ? nil : transaction
        let child = isInitial ? active : transaction?.selectedChild
        let pin = isInitial ? base : transaction?.selectedPin
        guard let child, let pin, child.process === readiness.process, child.generation == readiness.generation,
              child.epoch == server.endpoint?.epoch else { return }
        guard isInitial || state == .awaitingActiveReady else { block(Failure.state); return }
        guard readiness.version.utf8.elementsEqual(pin.release.version.utf8), readiness.commit == pin.release.commit else {
            block(Failure.metadata); return
        }
        if !isInitial {
            guard let context = transaction, readiness.port == context.reservation.plan.port,
                  readiness.instanceId == context.reservation.plan.instanceId else { block(Failure.identity); return }
            state = .checkingHealth
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let health = try await APIClient(port: Int(readiness.port)).health()
                guard self.ownsHealth(child, context: context) else { return }
                guard self.state == (isInitial ? .starting : .checkingHealth), child.process.isRunning,
                      health.ok, health.instanceId == readiness.instanceId, health.version == readiness.version else { throw Failure.health }
                _ = try self.participant(child)
                if isInitial {
                    self.initialReady = readiness; self.initialHealth = health; try self.finishInitial()
                } else {
                    guard let context, self.transaction === context, let coordinator = context.coordinator else { throw Failure.state }
                    self.state = .confirmingActive
                    try self.send(.activeConfirmed, coordinator,
                                  body: .activeConfirmed(.init(child: try self.participant(child), outcome: context.outcome)))
                    self.publishedReadiness = readiness
                    self.onReady?(readiness, health)
                }
            } catch {
                if self.ownsHealth(child, context: context), self.state != .blocked, self.state != .stopped { self.block(error) }
            }
        }
    }

    private func ownsHealth(_ child: Child, context: Transaction?) -> Bool {
        guard server.endpoint?.epoch == child.epoch else { return false }
        let current: Child?
        if let context {
            guard transaction === context else { return false }
            current = context.selectedChild
        } else {
            guard transaction == nil else { return false }
            current = active
        }
        return current?.process === child.process && current?.generation == child.generation && current?.epoch == child.epoch
    }

    private func command(_ peer: BackendControlServer.Peer, _ command: Wire.Envelope) throws {
        if command.op == .prepare { try prepare(peer, command); return }
        guard let context = transaction, command.tx == context.reservation.transaction else { throw Failure.state }
        try context.reservation.assertHeld()
        switch command.op {
        case .coordinatorReady:
            guard state == .coordinatorReady, let coordinator = context.coordinator, coordinator.matches(peer) else { throw Failure.state }
            try respond(.coordinatorReadyACK, coordinator, to: command)
        case .commit:
            guard state == .awaitingCommit, let active, active.matches(peer), case let .swapping(body) = command.body else { throw Failure.state }
            try requireRecord(context, status: "swapping", swappingAt: body.swappingAt)
            state = .commitReply
            try context.reservation.acceptCommit(swappingAt: body.swappingAt)
            try respond(.commitACK, active, to: command)
        case .cancel:
            guard state == .awaitingCommit, let active, active.matches(peer), let coordinator = context.coordinator else { throw Failure.state }
            try requireRecord(context, status: "verifying")
            context.cancel = command
            state = .cancellingCoordinator
            try send(.discard, coordinator)
        case .drained:
            guard state == .awaitingDrained, let source = context.transferSource, source.matches(peer), let facts = context.facts,
                  case let .transfer(body) = command.body, body.handoff == facts.handoff,
                  facts.handoff == .previousToCoordinator || facts.handoff == .candidateToCoordinator else { throw Failure.state }
            let kind: ExitKind = facts.handoff == .previousToCoordinator ? .previous : .candidate
            try expectExit(source, kind: kind)
            try server.expectDrain(afterRespondingTo: command, process: source.process, generation: source.generation)
            state = .awaitingSourceExit
            try respond(.drainedACK, source, to: command)
        case .launch:
            guard let coordinator = context.coordinator, coordinator.matches(peer), case let .launch(body) = command.body else { throw Failure.state }
            context.launch = command
            if state == .awaitingCandidateLaunch, body.role == .candidate {
                state = .startingCandidate
                context.candidateChild = try launch(context.candidate, mode: .candidate)
            } else if state == .awaitingPreviousLaunch, body.role == .previous {
                state = .startingPrevious
                context.previousChild = try launch(context.previous, mode: .rollbackPrevious)
            } else { throw Failure.state }
        case .terminalPropose:
            guard state == .awaitingTerminal, let coordinator = context.coordinator, coordinator.matches(peer),
                  case let .terminal(body) = command.body, body.outcome == context.outcome,
                  let child = context.selectedChild, let swappingAt = context.reservation.swappingAt else { throw Failure.state }
            context.terminal = command
            state = .completing
            try send(.complete, child, body: .complete(.init(pin: context.reservation.plan.pin, swappingAt: swappingAt, outcome: context.outcome)))
        case .activeReady:
            guard state == .awaitingActiveReady, let child = context.selectedChild, child.matches(peer),
                  case let .activeReady(body) = command.body, body.port == context.reservation.plan.port,
                  body.instanceId == context.reservation.plan.instanceId,
                  body.version.utf8.elementsEqual(context.selectedPin.release.version.utf8), body.commit == context.selectedPin.release.commit else {
                throw Failure.metadata
            }
            context.activeReadiness = BackendControlServer.Readiness(process: child.process, generation: child.generation,
                                                                    port: body.port, instanceId: body.instanceId,
                                                                    version: body.version, commit: body.commit)
            try respond(.activeReadyACK, child, to: command)
        case .cleaned:
            guard state == .awaitingCleaned, let coordinator = context.coordinator, coordinator.matches(peer) else { throw Failure.state }
            try expectExit(coordinator, kind: .cleanedCoordinator)
            try server.expectDrain(afterRespondingTo: command, process: coordinator.process, generation: coordinator.generation)
            state = .awaitingCoordinatorExit
            try respond(.cleanedACK, coordinator, to: command)
        default: throw Failure.sequence
        }
    }

    private func prepare(_ peer: BackendControlServer.Peer, _ command: Wire.Envelope) throws {
        guard let active, active.matches(peer), case let .prepare(body) = command.body else { throw Failure.identity }
        guard state == .idle, transaction == nil else {
            try respond(.prepared, active, to: command, body: .rejected(.init(result: "rejected", reason: .busy)))
            return
        }
        let record: BackendUpdateDatabase.Record?
        do { record = try BackendUpdateDatabase.read(home: guardOwner.home, id: body.pin.id) }
        catch {
            try respond(.prepared, active, to: command, body: .rejected(.init(result: "rejected", reason: .controlABI)))
            return
        }
        guard record?.pin == body.pin, record?.status == "verifying", let readiness = initialReady,
              body.candidateRef != base.release.ref else {
            try respond(.prepared, active, to: command, body: .rejected(.init(result: "rejected", reason: .ineligible)))
            return
        }
        let candidate: Retained.Pin
        do { candidate = try Retained.pin(reference: body.candidateRef, guard: guardOwner) }
        catch {
            try respond(.prepared, active, to: command, body: .rejected(.init(result: "rejected", reason: .resources)))
            return
        }
        guard candidate.release.commit == body.pin.commitSha,
              candidate.installation.metadata.freshLinuxRuns == base.installation.metadata.freshLinuxRuns else { throw Failure.metadata }
        let current = try Retained.current(previous: base)
        let reservation = try BackendUpdateReservation.create(epoch: peer.epoch, owner: guardOwner) { snapshot in
            Wire.Plan(pin: body.pin, previous: self.base.release, candidate: candidate.release,
                      homeId: .init(device: String(self.guardOwner.homeIdentity.device), inode: String(self.guardOwner.homeIdentity.inode)),
                      instanceId: readiness.instanceId, port: readiness.port, snapshotDirectoryId: snapshot, updateRequestsABI: 1)
        }
        let context = Transaction(reservation: reservation, previous: base, candidate: candidate, current: current, prepare: command)
        transaction = context
        state = .startingCoordinator
        context.coordinator = try launch(base, mode: .coordinator)
    }

    private func response(_ peer: BackendControlServer.Peer, _ response: Wire.Envelope) throws {
        guard let context = transaction, response.tx == context.reservation.transaction else { throw Failure.state }
        if response.op == .retiredACK { try guardOwner.assertHeld() }
        else { try context.reservation.assertHeld() }
        switch response.op {
        case .bound:
            if state == .bindingCoordinator, context.coordinator?.matches(peer) == true { state = .coordinatorReady }
            else if state == .bindingCandidate, context.candidateChild?.matches(peer) == true { try handoff(.coordinatorToCandidate) }
            else if state == .bindingPrevious, context.previousChild?.matches(peer) == true { try handoff(.coordinatorToPrevious) }
            else { throw Failure.state }
        case .discarded:
            guard state == .cancellingCoordinator, let coordinator = context.coordinator, coordinator.matches(peer) else { throw Failure.state }
            try expectExit(coordinator, kind: .cancelledCoordinator)
            try server.expectDrain(after: response, process: coordinator.process, generation: coordinator.generation)
            state = .awaitingCoordinatorExit
        case .quiesced:
            if state == .quiescing, active?.matches(peer) == true { try handoff(.previousToCoordinator) }
            else if state == .aborting, context.candidateChild?.matches(peer) == true { try handoff(.candidateToCoordinator) }
            else { throw Failure.state }
        case .published:
            guard state == .publishing, context.transferSource?.matches(peer) == true,
                  let recipient = context.transferRecipient, let facts = context.facts else { throw Failure.state }
            try checkHandoff(context)
            state = .adopting
            try send(.lockGranted, recipient, body: .grantFacts(facts))
        case .adopted:
            guard state == .adopting, let recipient = context.transferRecipient, recipient.matches(peer), let facts = context.facts else { throw Failure.state }
            try checkHandoff(context)
            state = .confirmingRecipient
            try send(.lockConfirmed, recipient, body: .transfer(.init(handoff: facts.handoff)))
        case .lockConfirmedACK:
            guard let facts = context.facts else { throw Failure.state }
            try checkHandoff(context)
            if state == .confirmingRecipient, context.transferRecipient?.matches(peer) == true, let source = context.transferSource {
                state = .confirmingSource
                try send(.lockConfirmed, source, body: .transfer(.init(handoff: facts.handoff)))
            } else if state == .confirmingSource, context.transferSource?.matches(peer) == true {
                if facts.handoff == .previousToCoordinator || facts.handoff == .candidateToCoordinator { state = .awaitingDrained }
                else {
                    guard let recipient = context.transferRecipient, let swappingAt = context.reservation.swappingAt else { throw Failure.state }
                    state = .standby
                    try send(.standbyPrepare, recipient, body: .swapping(.init(swappingAt: swappingAt)))
                }
            } else { throw Failure.state }
        case .snapshotReady:
            guard state == .awaitingSnapshot, context.coordinator?.matches(peer) == true, case let .snapshotReady(body) = response.body,
                  body.updateRequestsABI == 1, body.snapshotId == (try context.reservation.snapshotIdentity()) else { throw Failure.state }
            context.snapshotVersion = body.schemaVersion
            state = .awaitingCandidateLaunch
        case .restored:
            guard state == .awaitingRestore, context.coordinator?.matches(peer) == true, case let .restored(body) = response.body,
                  body.updateRequestsABI == 1, body.schemaVersion == context.snapshotVersion else { throw Failure.state }
            context.outcome = .rolledBack
            state = .awaitingPreviousLaunch
        case .standbyReady:
            guard state == .standby, let child = context.selectedChild, child.matches(peer), case let .standbyReady(body) = response.body,
                  body.instanceId == context.reservation.plan.instanceId, body.version.utf8.elementsEqual(context.selectedPin.release.version.utf8),
                  body.commit == context.selectedPin.release.commit, body.updateRequestsABI == 1 else { throw Failure.metadata }
            state = .activating
            try context.reservation.markActivationPossible()
            try context.current.publish(context.selectedPin)
            try send(.activate, child)
        case .standbyFailed:
            guard state == .standby, context.outcome == .done, let candidate = context.candidateChild, candidate.matches(peer) else { throw Failure.state }
            state = .aborting
            try send(.abort, candidate)
        case .activateACK:
            guard state == .activating, context.selectedChild?.matches(peer) == true else { throw Failure.state }
            state = .awaitingActiveReady
        case .activeConfirmedACK:
            guard state == .confirmingActive, context.coordinator?.matches(peer) == true else { throw Failure.state }
            state = .awaitingTerminal
        case .completeACK:
            guard state == .completing, context.selectedChild?.matches(peer) == true, let swappingAt = context.reservation.swappingAt,
                  let terminal = context.terminal, let coordinator = context.coordinator else { throw Failure.state }
            try requireRecord(context, status: context.outcome.rawValue, swappingAt: swappingAt)
            state = .terminalReply
            try respond(.terminalAccepted, coordinator, to: terminal)
        case .retiredACK:
            guard state == .retiring, let selected = context.selectedChild, selected.matches(peer) else { throw Failure.state }
            try context.current.requireCurrent(context.selectedPin)
            base = context.selectedPin
            active = selected
            transaction = nil
            state = .idle
        default: throw Failure.sequence
        }
    }

    private func written(_ peer: BackendControlServer.Peer, _ response: Wire.Envelope) throws {
        guard let context = transaction else { return }
        switch response.op {
        case .helloACK, .updateCapabilitiesACK: return
        case .activeReadyACK:
            guard state == .awaitingActiveReady, context.selectedChild?.matches(peer) == true,
                  let readiness = context.activeReadiness else { throw Failure.state }
            ready(readiness)
        case .coordinatorReadyACK:
            guard state == .coordinatorReady, context.coordinator?.matches(peer) == true, let active else { throw Failure.state }
            state = .preparingReply
            try respond(.prepared, active, to: context.prepare,
                        body: .reserved(.init(result: "reserved", transaction: context.reservation.transaction, plan: context.reservation.plan)))
        case .prepared:
            guard state == .preparingReply, active?.matches(peer) == true else { throw Failure.state }
            state = .awaitingCommit
        case .commitACK:
            guard state == .commitReply, let active, active.matches(peer) else { throw Failure.state }
            state = .quiescing
            try send(.quiesce, active)
        case .spawned:
            guard state == .spawningReply, context.coordinator?.matches(peer) == true, let selected = context.selectedChild else { throw Failure.state }
            let role: Wire.Role = context.outcome == .done ? .candidate : .previous
            state = context.outcome == .done ? .bindingCandidate : .bindingPrevious
            try send(.bind, selected, body: .bind(.init(role: role, plan: context.reservation.plan)), tx: context.reservation.transaction)
        case .terminalAccepted:
            guard state == .terminalReply, context.coordinator?.matches(peer) == true else { throw Failure.state }
            state = .awaitingCleaned
        case .cancelACK:
            guard state == .cancellingReply, active?.matches(peer) == true else { throw Failure.state }
            transaction = nil
            state = .idle
        case .drainedACK, .cleanedACK: break
        default: throw Failure.sequence
        }
    }

    private func handoff(_ kind: Wire.Handoff) throws {
        guard let context = transaction, let coordinator = context.coordinator else { throw Failure.state }
        let source: Child
        let recipient: Child
        switch kind {
        case .previousToCoordinator:
            guard let active else { throw Failure.state }; source = active; recipient = coordinator
        case .coordinatorToCandidate:
            guard let candidate = context.candidateChild else { throw Failure.state }; source = coordinator; recipient = candidate
        case .candidateToCoordinator:
            guard let candidate = context.candidateChild else { throw Failure.state }; source = candidate; recipient = coordinator
        case .coordinatorToPrevious:
            guard let previous = context.previousChild else { throw Failure.state }; source = coordinator; recipient = previous
        }
        context.transferSource = source
        context.transferRecipient = recipient
        context.facts = Wire.GrantFacts(handoff: kind, source: try participant(source), recipient: try participant(recipient),
                                       homeId: context.reservation.plan.homeId)
        state = .publishing
        try send(.lockTransfer, source, body: .grantFacts(context.facts!))
    }

    private func checkHandoff(_ context: Transaction) throws {
        guard let source = context.transferSource, let recipient = context.transferRecipient, let facts = context.facts,
              try participant(source) == facts.source, try participant(recipient) == facts.recipient else { throw Failure.identity }
        try context.reservation.assertHeld()
    }

    private func expectExit(_ child: Child, kind: ExitKind) throws {
        guard expectedExit == nil else { throw Failure.state }
        _ = try participant(child)
        try children.expectExit(process: child.process, generation: child.generation, epoch: child.epoch)
        expectedExit = ExpectedExit(child: child, kind: kind)
    }

    private func drained(_ peer: BackendControlServer.Peer) {
        perform {
            guard expectedExit?.child.matches(peer) == true else { throw Failure.identity }
            expectedExit?.socketClosed = true
            try finishExit()
        }
    }

    private func exited(_ exit: BackendUpdateChildren.Exit) {
        guard state != .stopped, state != .blocked else { return }
        guard let expected = expectedExit, expected.child.process === exit.process,
              expected.child.generation == exit.generation, expected.child.epoch == exit.epoch,
              exit.expected else {
            if role(process: exit.process, generation: exit.generation, epoch: exit.epoch) != nil { block(Failure.cleanup) }
            return
        }
        Task { [weak self] in
            guard let self else { return }
            do {
                let reaped = try await children.terminateAndReap(process: exit.process, generation: exit.generation, epoch: exit.epoch)
                guard state != .blocked, expectedExit?.child.process === exit.process,
                      reaped.processGroupGone, reaped.outputDrained else { throw Failure.cleanup }
                expectedExit?.reaped = reaped
                try finishExit()
            } catch { block(error) }
        }
    }

    private func finishExit() throws {
        guard let expected = expectedExit, expected.socketClosed, expected.reaped != nil, let context = transaction else { return }
        server.retire(expected.child.process, generation: expected.child.generation)
        try children.releaseReaped(process: expected.child.process, generation: expected.child.generation, epoch: expected.child.epoch)
        expectedExit = nil
        switch expected.kind {
        case .previous:
            guard state == .awaitingSourceExit, let coordinator = context.coordinator, let swappingAt = context.reservation.swappingAt else { throw Failure.state }
            active = nil
            state = .awaitingSnapshot
            try send(.oldReaped, coordinator, body: .oldReaped(.init(generation: expected.child.generation, swappingAt: swappingAt)))
        case .candidate:
            guard state == .awaitingSourceExit, let coordinator = context.coordinator else { throw Failure.state }
            context.candidateChild = nil
            state = .awaitingRestore
            try send(.candidateReaped, coordinator, body: .generation(.init(generation: expected.child.generation)))
        case .cancelledCoordinator:
            guard state == .awaitingCoordinatorExit, let cancel = context.cancel, let active else { throw Failure.state }
            context.coordinator = nil
            try context.current.requireCurrent(context.previous)
            try context.reservation.retirePrecommit {
                _ = try self.participant(active)
                try context.current.requireCurrent(context.previous)
            }
            state = .cancellingReply
            try respond(.cancelACK, active, to: cancel)
        case .cleanedCoordinator:
            guard state == .awaitingCoordinatorExit, let selected = context.selectedChild else { throw Failure.state }
            context.coordinator = nil
            try context.current.requireCurrent(context.selectedPin)
            try context.reservation.retireTerminal(outcome: context.outcome) {
                _ = try self.participant(selected)
                try context.current.requireCurrent(context.selectedPin)
            }
            state = .retiring
            try send(.retired, selected)
        }
    }
}
