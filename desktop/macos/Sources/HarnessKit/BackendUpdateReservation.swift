import Darwin
import Foundation

@MainActor
final class BackendUpdateReservation {
    enum Failure: Error, Equatable { case invalid, changed, state, system(Int32) }
    enum Phase: String, Encodable { case reserved, commitAccepted, activationPossible, retired }

    private struct Receipt: Encodable {
        let version = 1
        let epoch: String
        let transaction: String
        let phase: Phase
        let swappingAt: UInt64?
        let plan: BackendUpdateWire.Plan
    }

    let epoch: String
    let transaction: String
    let plan: BackendUpdateWire.Plan
    private(set) var phase: Phase = .reserved
    private(set) var swappingAt: UInt64?
    private let owner: BackendRetainedInstallation.Guard
    private let rootFD: Int32
    private let directoryFD: Int32
    private let receiptFD: Int32
    private let rootIdentity: BackendRetainedInstallation.Identity
    private let directoryIdentity: BackendRetainedInstallation.Identity
    private let receiptIdentity: BackendRetainedInstallation.Identity

    private init(epoch: String, transaction: String, plan: BackendUpdateWire.Plan,
                 owner: BackendRetainedInstallation.Guard, rootFD: Int32, directoryFD: Int32, receiptFD: Int32) throws {
        self.epoch = epoch
        self.transaction = transaction
        self.plan = plan
        self.owner = owner
        self.rootFD = rootFD
        self.directoryFD = directoryFD
        self.receiptFD = receiptFD
        rootIdentity = try Self.identity(rootFD)
        directoryIdentity = try Self.identity(directoryFD)
        receiptIdentity = try Self.identity(receiptFD)
    }

    static func create(epoch: String, owner: BackendRetainedInstallation.Guard,
                       makePlan: (BackendUpdateWire.FsID) throws -> BackendUpdateWire.Plan) throws -> BackendUpdateReservation {
        guard epoch.utf8.count == 32, epoch.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw Failure.invalid
        }
        try owner.assertHeld()
        try BackendUpdateColdStart.requireClear(home: owner.home)
        if mkdirat(owner.directoryFD, ".embedded-update", 0o700) != 0, errno != EEXIST { throw Failure.system(errno) }
        let root = openat(owner.directoryFD, ".embedded-update", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw Failure.system(errno) }
        var keep = false
        defer { if !keep { close(root) } }
        try requirePrivate(root)
        let transaction = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        guard mkdirat(root, transaction, 0o700) == 0 else { throw Failure.system(errno) }
        let directory = openat(root, transaction, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw Failure.system(errno) }
        defer { if !keep { close(directory) } }
        try requirePrivate(directory)
        let directoryIdentity = try identity(directory)
        let snapshotID = BackendUpdateWire.FsID(device: String(directoryIdentity.device), inode: String(directoryIdentity.inode))
        let plan = try makePlan(snapshotID)
        try BackendUpdateWire.validatePlan(plan)
        guard plan.snapshotDirectoryId == snapshotID,
              plan.homeId == BackendUpdateWire.FsID(device: String(owner.homeIdentity.device), inode: String(owner.homeIdentity.inode)) else {
            throw Failure.invalid
        }
        let receipt = openat(directory, "receipt.json", O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard receipt >= 0 else { throw Failure.system(errno) }
        defer { if !keep { close(receipt) } }
        let reservation = try BackendUpdateReservation(epoch: epoch, transaction: transaction, plan: plan,
                                                      owner: owner, rootFD: root, directoryFD: directory, receiptFD: receipt)
        keep = true
        try reservation.persist()
        return reservation
    }

    func acceptCommit(swappingAt: UInt64) throws {
        guard phase == .reserved, (1...BackendUpdateWire.maximumInteger).contains(swappingAt) else { throw Failure.state }
        phase = .commitAccepted
        self.swappingAt = swappingAt
        try persist()
    }

    func markActivationPossible() throws {
        guard phase == .commitAccepted else { throw Failure.state }
        phase = .activationPossible
        try persist()
    }

    func assertHeld() throws { try assertOwned() }

    func snapshotIdentity() throws -> BackendUpdateWire.FsID {
        try assertOwned()
        var attributes = stat()
        guard fstatat(directoryFD, "rollback.db", &attributes, AT_SYMLINK_NOFOLLOW) == 0,
              attributes.st_mode & S_IFMT == S_IFREG, attributes.st_uid == geteuid(), attributes.st_nlink == 1,
              attributes.st_mode & 0o7777 == 0o600 else { throw Failure.changed }
        let identity = BackendRetainedInstallation.Identity(attributes)
        return BackendUpdateWire.FsID(device: String(identity.device), inode: String(identity.inode))
    }

    func retirePrecommit(revalidate: () throws -> Void) throws {
        guard phase == .reserved,
              let record = try BackendUpdateDatabase.read(home: owner.home, id: plan.pin.id),
              record.pin == plan.pin, record.status == "verifying" else { throw Failure.state }
        try retire(revalidate: revalidate)
    }

    func retireTerminal(outcome: BackendUpdateWire.Outcome, revalidate: () throws -> Void) throws {
        guard phase == .activationPossible, let swappingAt,
              let record = try BackendUpdateDatabase.read(home: owner.home, id: plan.pin.id),
              record.pin == plan.pin, record.status == outcome.rawValue, record.swappingAt == swappingAt else { throw Failure.state }
        try retire(revalidate: revalidate)
    }

    private func retire(revalidate: () throws -> Void) throws {
        try assertOwned()
        let duplicate = dup(directoryFD)
        guard duplicate >= 0 else { throw Failure.system(errno) }
        guard let directory = fdopendir(duplicate) else {
            close(duplicate)
            throw Failure.system(errno)
        }
        defer { closedir(directory) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw Failure.system(errno) }
                break
            }
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
        guard names == ["receipt.json"] else { throw Failure.state }
        try assertOwned()
        try revalidate()
        try assertOwned()
        guard unlinkat(directoryFD, "receipt.json", 0) == 0 else { throw Failure.system(errno) }
        guard fsync(directoryFD) == 0 else { throw Failure.system(errno) }
        try owner.assertHeld()
        try Self.requireEntry(owner.directoryFD, ".embedded-update", rootIdentity, kind: S_IFDIR)
        try Self.requireEntry(rootFD, transaction, directoryIdentity, kind: S_IFDIR)
        guard unlinkat(rootFD, transaction, AT_REMOVEDIR) == 0 else { throw Failure.system(errno) }
        guard fsync(rootFD) == 0, fsync(owner.directoryFD) == 0 else { throw Failure.system(errno) }
        phase = .retired
    }

    private func persist() throws {
        try assertOwned()
        let receipt = Receipt(epoch: epoch, transaction: transaction, phase: phase, swappingAt: swappingAt, plan: plan)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let bytes = try encoder.encode(receipt)
        guard bytes.count <= BackendUpdateWire.maximumFrameBytes else { throw Failure.invalid }
        guard ftruncate(receiptFD, 0) == 0, lseek(receiptFD, 0, SEEK_SET) == 0 else { throw Failure.system(errno) }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(receiptFD, buffer.baseAddress!.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Failure.system(errno) }
                offset += count
            }
        }
        for descriptor in [receiptFD, directoryFD, rootFD, owner.directoryFD] {
            guard fsync(descriptor) == 0 else { throw Failure.system(errno) }
        }
        try assertOwned()
    }

    private func assertOwned() throws {
        try owner.assertHeld()
        try Self.requirePrivate(rootFD)
        try Self.requirePrivate(directoryFD)
        try Self.requireEntry(owner.directoryFD, ".embedded-update", rootIdentity, kind: S_IFDIR)
        try Self.requireEntry(rootFD, transaction, directoryIdentity, kind: S_IFDIR)
        try Self.requireEntry(directoryFD, "receipt.json", receiptIdentity, kind: S_IFREG)
        guard try Self.identity(rootFD) == rootIdentity,
              try Self.identity(directoryFD) == directoryIdentity,
              try Self.identity(receiptFD) == receiptIdentity else { throw Failure.changed }
        var attributes = stat()
        guard fstat(receiptFD, &attributes) == 0, attributes.st_uid == geteuid(), attributes.st_nlink == 1,
              attributes.st_mode & 0o7777 == 0o600 else { throw Failure.changed }
    }

    private static func requireEntry(_ parent: Int32, _ name: String, _ expected: BackendRetainedInstallation.Identity,
                                     kind: mode_t) throws {
        var attributes = stat()
        guard fstatat(parent, name, &attributes, AT_SYMLINK_NOFOLLOW) == 0,
              BackendRetainedInstallation.Identity(attributes) == expected,
              attributes.st_mode & S_IFMT == kind else { throw Failure.changed }
    }

    private static func identity(_ fd: Int32) throws -> BackendRetainedInstallation.Identity {
        var attributes = stat()
        guard fstat(fd, &attributes) == 0 else { throw Failure.system(errno) }
        return BackendRetainedInstallation.Identity(attributes)
    }

    private static func requirePrivate(_ fd: Int32) throws {
        var attributes = stat()
        guard fstat(fd, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFDIR,
              attributes.st_uid == geteuid(), attributes.st_mode & 0o7777 == 0o700 else { throw Failure.changed }
    }

    deinit {
        close(receiptFD)
        close(directoryFD)
        close(rootFD)
    }
}
