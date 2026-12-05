import Foundation

public struct MonitorLoadToken: Equatable, Sendable {
    fileprivate let request: UInt64
    public let sessionGeneration: UInt64
}

@MainActor
public final class MonitorLoadGate {
    private var request: UInt64 = 0
    private var authorizedRequest: UInt64 = 0
    private var deniedRequest: UInt64 = 0

    public init() {}

    public func begin(sessionGeneration: UInt64) -> MonitorLoadToken {
        request &+= 1
        return MonitorLoadToken(request: request, sessionGeneration: sessionGeneration)
    }

    public func accepts(_ token: MonitorLoadToken, currentSessionGeneration: UInt64) -> Bool {
        token.request == request && token.sessionGeneration == currentSessionGeneration
    }

    public func authorize(_ token: MonitorLoadToken, currentSessionGeneration: UInt64) -> Bool {
        guard accepts(token, currentSessionGeneration: currentSessionGeneration),
              token.request > deniedRequest else { return false }
        authorizedRequest = token.request
        return true
    }

    public func deny(_ token: MonitorLoadToken, currentSessionGeneration: UInt64) -> Bool {
        guard token.sessionGeneration == currentSessionGeneration,
              token.request > authorizedRequest else { return false }
        deniedRequest = token.request
        invalidate()
        return true
    }

    public func invalidate() {
        request &+= 1
    }
}

public enum MonitorActionPolicy {
    public static func canDecide(
        _ approval: Approval,
        snapshotCurrent: Bool,
        authorized: Bool,
        busy: Bool,
        now: Date = Date()
    ) -> Bool {
        snapshotCurrent && authorized && !busy && approval.isWaiting(now: now)
    }

    public static func canStop(
        _ run: Run?,
        snapshotCurrent: Bool,
        authorized: Bool,
        busy: Bool
    ) -> Bool {
        snapshotCurrent && authorized && !busy && run?.isLive == true
    }
}

public struct RunStopLatch: Sendable {
    private var runIDsBySession: [String: Set<String>] = [:]

    public init() {}

    public mutating func acknowledge(runID: String, sessionIdentity: String) {
        runIDsBySession[sessionIdentity, default: []].insert(runID)
    }

    public mutating func observe(_ run: Run, sessionIdentity: String) -> Bool {
        guard runIDsBySession[sessionIdentity]?.contains(run.id) == true else { return false }
        guard run.isLive else {
            runIDsBySession[sessionIdentity]?.remove(run.id)
            if runIDsBySession[sessionIdentity]?.isEmpty == true {
                runIDsBySession.removeValue(forKey: sessionIdentity)
            }
            return false
        }
        return true
    }

    public mutating func isUnavailable(_ run: Run, sessionIdentity: String) -> Bool {
        let acceptedStop = observe(run, sessionIdentity: sessionIdentity)
        return !run.isLive || acceptedStop
    }

    public func isLatched(runID: String, sessionIdentity: String) -> Bool {
        runIDsBySession[sessionIdentity]?.contains(runID) == true
    }
}
