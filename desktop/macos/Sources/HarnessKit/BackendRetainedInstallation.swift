import CoreFoundation
import CryptoKit
import Darwin
import Foundation

enum BackendRetainedInstallation {
    enum Failure: Error, Equatable {
        case system(String, Int32)
        case unsafeResource(String)
        case changed(String)
        case metadata
        case busy
        case pending
        case existing
    }

    struct Identity: Equatable, Sendable {
        let device: UInt64
        let inode: UInt64

        init(_ value: stat) {
            device = UInt64(bitPattern: Int64(value.st_dev))
            inode = UInt64(value.st_ino)
        }
    }

    struct Metadata: Equatable, Sendable {
        let version: String
        let commit: String
        let freshLinuxRuns: Bool
        let supportsEmbeddedSelfupdate: Bool

        init(version: String, commit: String, freshLinuxRuns: Bool, supportsEmbeddedSelfupdate: Bool = false) {
            self.version = version
            self.commit = commit
            self.freshLinuxRuns = freshLinuxRuns
            self.supportsEmbeddedSelfupdate = supportsEmbeddedSelfupdate
        }

        init(captured bytes: Data) throws {
            guard bytes.count <= 131_072,
                  let fields = try? BackendControlJSON.object(bytes),
                  fields["backend"] as? String == "zig",
                  let version = fields["version"] as? String,
                  !version.isEmpty, version.unicodeScalars.count <= 128, !version.contains("\0"),
                  let commit = fields["commit"] as? String,
                  [40, 64].contains(commit.utf8.count),
                  commit.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  let fresh = fields["freshLinuxRuns"] as? NSNumber,
                  CFGetTypeID(fresh) == CFBooleanGetTypeID(),
                  let control = fields["controlProtocol"] as? NSNumber,
                  CFGetTypeID(control) != CFBooleanGetTypeID(), control.stringValue == "1" else {
                throw Failure.metadata
            }
            let baseKeys: Set<String> = ["backend", "version", "commit", "freshLinuxRuns", "controlProtocol"]
            let fullKeys = baseKeys.union(["embeddedSelfupdate", "updateRequestsABI"])
            let supportsEmbeddedSelfupdate = Set(fields.keys) == fullKeys
            guard Set(fields.keys) == baseKeys || supportsEmbeddedSelfupdate else { throw Failure.metadata }
            if supportsEmbeddedSelfupdate {
                for name in ["embeddedSelfupdate", "updateRequestsABI"] {
                    guard let number = fields[name] as? NSNumber,
                          CFGetTypeID(number) != CFBooleanGetTypeID(), number.stringValue == "1" else {
                        throw Failure.metadata
                    }
                }
            }
            self.init(version: version, commit: commit, freshLinuxRuns: fresh.boolValue,
                      supportsEmbeddedSelfupdate: supportsEmbeddedSelfupdate)
        }

        static func == (left: Self, right: Self) -> Bool {
            left.version.utf8.elementsEqual(right.version.utf8)
                && left.commit.utf8.elementsEqual(right.commit.utf8)
                && left.freshLinuxRuns == right.freshLinuxRuns
                && left.supportsEmbeddedSelfupdate == right.supportsEmbeddedSelfupdate
        }
    }

    struct Installation {
        let reference: String
        let directory: URL
        let executable: URL
        let metadata: Metadata
        let directoryIdentity: Identity
        let reused: Bool
    }

    final class Guard {
        let home: URL
        let directoryFD: Int32
        let homeIdentity: Identity
        private let lockFD: Int32
        private let lockIdentity: Identity
        private var held = true

        private init(home: URL, directoryFD: Int32, lockFD: Int32) throws {
            self.home = home
            self.directoryFD = directoryFD
            self.lockFD = lockFD
            homeIdentity = Identity(try descriptorStat(directoryFD))
            lockIdentity = Identity(try descriptorStat(lockFD))
        }

        static func acquire(home: URL) throws -> Guard {
            guard home.isFileURL, home.path.hasPrefix("/"), !home.path.contains("\0") else {
                throw Failure.unsafeResource("home")
            }
            let homeFD = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard homeFD >= 0 else { throw system("open home") }
            var keep = false
            defer { if !keep { close(homeFD) } }
            let lockFD = openat(homeFD, ".embedded-bootstrap.lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard lockFD >= 0 else { throw system("open bootstrap guard") }
            defer { if !keep { close(lockFD) } }
            let homeStat = try descriptorStat(homeFD)
            let lockStat = try descriptorStat(lockFD)
            guard homeStat.st_uid == geteuid(), homeStat.st_mode & 0o022 == 0,
                  lockStat.st_mode & S_IFMT == S_IFREG,
                  lockStat.st_uid == geteuid(), lockStat.st_nlink == 1,
                  lockStat.st_mode & 0o7777 == 0o600 else {
                throw Failure.unsafeResource("bootstrap guard")
            }
            guard flock(lockFD, LOCK_EX | LOCK_NB) == 0 else {
                if errno == EWOULDBLOCK { throw Failure.busy }
                throw system("lock bootstrap guard")
            }
            let owner = try Guard(home: home, directoryFD: homeFD, lockFD: lockFD)
            keep = true
            try owner.assertHeld()
            try sync(homeFD)
            return owner
        }

        func assertHeld() throws {
            guard held else { throw Failure.changed("released bootstrap guard") }
            let actualHome = try pathStat(home.path)
            let namedLock = try entryStat(directoryFD, ".embedded-bootstrap.lock")
            let openLock = try descriptorStat(lockFD)
            guard homeIdentity == Identity(actualHome),
                  actualHome.st_mode & S_IFMT == S_IFDIR,
                  actualHome.st_uid == geteuid(), actualHome.st_mode & 0o022 == 0,
                  homeIdentity == Identity(try descriptorStat(directoryFD)),
                  lockIdentity == Identity(namedLock), lockIdentity == Identity(openLock),
                  openLock.st_nlink == 1, openLock.st_uid == geteuid(),
                  openLock.st_mode & 0o7777 == 0o600 else {
                throw Failure.changed("bootstrap guard")
            }
        }

        func release() throws {
            try assertHeld()
            guard flock(lockFD, LOCK_UN) == 0 else { throw system("unlock bootstrap guard") }
            held = false
        }

        deinit {
            close(lockFD)
            close(directoryFD)
        }
    }

    private struct Entry: Equatable {
        let identity: Identity
        let mode: mode_t
        let owner: uid_t
        let links: nlink_t
        let size: off_t
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
        let changedSeconds: Int
        let changedNanoseconds: Int
        let digest: Data?
        let link: String?

        init(_ status: stat, digest: Data? = nil, link: String? = nil) {
            identity = Identity(status)
            mode = status.st_mode
            owner = status.st_uid
            links = status.st_nlink
            size = status.st_size
            modifiedSeconds = status.st_mtimespec.tv_sec
            modifiedNanoseconds = status.st_mtimespec.tv_nsec
            changedSeconds = status.st_ctimespec.tv_sec
            changedNanoseconds = status.st_ctimespec.tv_nsec
            self.digest = digest
            self.link = link
        }

        func sameContents(as other: Entry) -> Bool {
            let linksMatch: Bool
            switch (link, other.link) {
            case (nil, nil): linksMatch = true
            case let (.some(left), .some(right)): linksMatch = left.utf8.elementsEqual(right.utf8)
            default: linksMatch = false
            }
            return mode == other.mode && digest == other.digest && linksMatch
        }
    }

    final class Pin {
        let installation: Installation
        let release: BackendUpdateWire.Release
        fileprivate let owner: Guard
        fileprivate let bin: Int32
        fileprivate let binIdentity: Identity
        private let retained: Int32
        private let root: Entry
        private let entries: [String: Entry]
        private let metadataBytes: Data

        fileprivate init(reference: String, owner: Guard, bin: Int32, retained: Int32) throws {
            self.owner = owner
            self.bin = bin
            self.retained = retained
            binIdentity = Identity(try descriptorStat(bin))
            try privateDirectory(retained)
            root = Entry(try descriptorStat(retained))
            entries = try inventory(retained, selected: false)
            metadataBytes = try readFile(retained, "version.json", limit: 131_072)
            let metadata = try Metadata(captured: metadataBytes)
            guard metadata.supportsEmbeddedSelfupdate else { throw Failure.metadata }
            var resources: [String: Entry] = [:]
            let binaries: Set<String> = ["bin/harness", "bin/harness-hook", "bin/harness-mcp-stdio"]
            for (path, entry) in entries where path != "bin" && path != "version.json" {
                guard binaries.contains(path) || path == "ui" || path.hasPrefix("ui/")
                    || path == "adapters" || path.hasPrefix("adapters/") else {
                    throw Failure.unsafeResource(path)
                }
                let name = path.hasPrefix("bin/") ? String(path.dropFirst(4)) : path
                resources[name] = entry
                guard entry.mode & S_IFMT == S_IFLNK || entry.mode & 0o022 == 0 else {
                    throw Failure.unsafeResource(path)
                }
            }
            try validateRetained(entries, source: resources, metadata: metadataBytes)
            installation = BackendRetainedInstallation.installation(owner, reference, metadata, root.identity, reused: true)
            release = .init(ref: reference, version: metadata.version, commit: metadata.commit,
                            directoryId: .init(device: String(root.identity.device), inode: String(root.identity.inode)))
        }

        func assertUnchanged() throws {
            try assertBin(owner, binIdentity)
            let binStatus = try descriptorStat(bin)
            guard binStatus.st_uid == geteuid(), binStatus.st_mode & 0o022 == 0 else {
                throw Failure.changed("pinned bin")
            }
            try privateDirectory(retained)
            guard root == Entry(try descriptorStat(retained)),
                  root == Entry(try entryStat(bin, installation.reference)),
                  try inventory(retained, selected: false) == entries,
                  try readFile(retained, "version.json", limit: 131_072) == metadataBytes else {
                throw Failure.changed("pinned installation")
            }
        }

        deinit { close(retained); close(bin) }
    }

    final class Current {
        private let previous: Pin
        private var selected: Pin
        private var pointer: Entry
        private var uncertain = false
        private var published = false

        fileprivate init(previous: Pin) throws {
            try previous.assertUnchanged()
            self.previous = previous
            selected = previous
            pointer = Entry(try entryStat(previous.bin, "current"))
            guard pointer.mode & S_IFMT == S_IFLNK, pointer.owner == geteuid(), pointer.links == 1 else {
                throw Failure.unsafeResource("current")
            }
            try requireCurrent(previous)
        }

        func requireCurrent(_ target: Pin) throws {
            guard !uncertain, target === selected else { throw Failure.changed("current selection") }
            try previous.assertUnchanged()
            try target.assertUnchanged()
            guard pointer == Entry(try entryStat(previous.bin, "current")),
                  try readLink(previous.bin, "current").utf8.elementsEqual("\(target.installation.reference)/bin/harness".utf8) else {
                throw Failure.changed("current")
            }
        }

        func publish(_ target: Pin) throws {
            guard target.owner === previous.owner, target.binIdentity == previous.binIdentity else {
                throw Failure.unsafeResource("current home")
            }
            try requireCurrent(selected)
            try target.assertUnchanged()
            guard !published else { throw Failure.changed("current already published") }
            let stage = ".update-current-\(UUID().uuidString.lowercased())"
            let destination = "\(target.installation.reference)/bin/harness"
            guard symlinkat(destination, previous.bin, stage) == 0 else { throw system("stage current") }
            let staged = Entry(try entryStat(previous.bin, stage))
            try requireCurrent(selected)
            try target.assertUnchanged()
            uncertain = true
            published = true
            guard renameatx_np(previous.bin, stage, previous.bin, "current", UInt32(RENAME_SWAP)) == 0 else {
                throw system("publish update current")
            }
            let displaced = Entry(try entryStat(previous.bin, stage))
            guard displaced.identity == pointer.identity, displaced.mode == pointer.mode,
                  displaced.owner == pointer.owner, displaced.links == pointer.links,
                  try readLink(previous.bin, stage).utf8.elementsEqual("\(selected.installation.reference)/bin/harness".utf8),
                  staged.identity == Identity(try entryStat(previous.bin, "current")),
                  try readLink(previous.bin, "current").utf8.elementsEqual(destination.utf8) else {
                throw Failure.changed("displaced current")
            }
            try previous.assertUnchanged()
            try target.assertUnchanged()
            guard displaced == Entry(try entryStat(previous.bin, stage)) else { throw Failure.changed("displaced current") }
            guard unlinkat(previous.bin, stage, 0) == 0 else { throw system("remove displaced current") }
            try sync(previous.bin)
            pointer = Entry(try entryStat(previous.bin, "current"))
            guard pointer.identity == staged.identity else { throw Failure.changed("published current") }
            selected = target
            uncertain = false
            try requireCurrent(target)
        }
    }

    static func pin(reference: String, guard owner: Guard) throws -> Pin {
        guard validReference(reference) else { throw Failure.unsafeResource("reference") }
        try owner.assertHeld()
        let bin = openat(owner.directoryFD, "bin", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard bin >= 0 else { throw system("open pinned bin") }
        var retained: Int32 = -1
        var keep = false
        defer { if !keep { if retained >= 0 { close(retained) }; close(bin) } }
        let binStatus = try descriptorStat(bin)
        guard binStatus.st_uid == geteuid(), binStatus.st_mode & 0o022 == 0 else {
            throw Failure.unsafeResource("bin")
        }
        retained = openat(bin, reference, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard retained >= 0 else { throw system("open pinned installation") }
        let pin = try Pin(reference: reference, owner: owner, bin: bin, retained: retained)
        keep = true
        try pin.assertUnchanged()
        return pin
    }

    static func current(previous: Pin) throws -> Current { try Current(previous: previous) }

    static func selected(guard owner: Guard) throws -> Pin? {
        try owner.assertHeld()
        guard try optionalStat(owner.directoryFD, "bin") != nil else { return nil }
        let bin = openat(owner.directoryFD, "bin", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard bin >= 0 else { throw system("open selected bin") }
        defer { close(bin) }
        let identity = Identity(try descriptorStat(bin))
        try assertBin(owner, identity)
        guard let status = try optionalStat(bin, "current") else { return nil }
        let pointer = Entry(status)
        guard pointer.mode & S_IFMT == S_IFLNK, pointer.owner == geteuid(), pointer.links == 1 else {
            throw Failure.unsafeResource("current")
        }
        let destination = try readLink(bin, "current")
        let components = destination.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 3, components[1] == "bin", components[2] == "harness",
              validReference(String(components[0])) else { throw Failure.unsafeResource("current destination") }
        let selected = try pin(reference: String(components[0]), guard: owner)
        guard selected.binIdentity == identity, pointer == Entry(try entryStat(bin, "current")),
              try readLink(bin, "current").utf8.elementsEqual(destination.utf8) else { throw Failure.changed("current") }
        _ = try current(previous: selected)
        try assertBin(owner, identity)
        return selected
    }


    final class OwnedDirectory {
        let parent: Int32
        let name: String
        let fd: Int32
        let identity: Identity
        var files: [String: Identity] = [:]
        var directories: [OwnedDirectory] = []

        init(parent: Int32, name: String) throws {
            self.parent = parent
            self.name = name
            guard mkdirat(parent, name, 0o700) == 0 else { throw system("create retained directory") }
            let opened = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard opened >= 0 else { throw system("open retained directory") }
            var keep = false
            defer { if !keep { close(opened) } }
            let ownedIdentity = Identity(try descriptorStat(opened))
            guard ownedIdentity == Identity(try entryStat(parent, name)) else { throw Failure.changed(name) }
            fd = opened
            identity = ownedIdentity
            keep = true
        }

        func cleanup() {
            guard let named = try? entryStat(parent, name), identity == Identity(named) else { return }
            for directory in directories { directory.cleanup() }
            for (name, identity) in files {
                if let named = try? entryStat(fd, name), identity == Identity(named) {
                    _ = unlinkat(fd, name, 0)
                }
            }
            if let named = try? entryStat(parent, name), identity == Identity(named) {
                _ = unlinkat(parent, name, AT_REMOVEDIR)
            }
        }

        deinit { close(fd) }
    }

    static func bootstrap(resources: URL, home: URL, reference: String, capturedMetadata: Data,
                          expectedMetadata: Metadata) throws -> Installation {
        let owner = try Guard.acquire(home: home)
        let installation = try bootstrap(resources: resources, reference: reference, capturedMetadata: capturedMetadata,
                                         expectedMetadata: expectedMetadata, guard: owner)
        try owner.release()
        return installation
    }

    static func bootstrap(resources: URL, reference: String, capturedMetadata: Data,
                          expectedMetadata: Metadata, guard owner: Guard) throws -> Installation {
        guard validReference(reference), resources.isFileURL, !resources.path.contains("\0") else {
            throw Failure.unsafeResource("reference or resources")
        }
        let metadata = try Metadata(captured: capturedMetadata)
        guard metadata == expectedMetadata else { throw Failure.metadata }
        try owner.assertHeld()
        try noPending(owner)
        let source = open(resources.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard source >= 0 else { throw system("open resources") }
        defer { close(source) }
        let sourceIdentity = Identity(try descriptorStat(source))
        let sourceInventory = try inventory(source, selected: true)
        try validate(sourceInventory)
        if sourceInventory["version.json"] != nil {
            guard try readFile(source, "version.json", limit: 131_072) == capturedMetadata else { throw Failure.metadata }
        }
        try verifySource(source, resources, sourceIdentity, sourceInventory)
        let bin = try openBin(owner)
        defer { close(bin) }
        let binIdentity = Identity(try descriptorStat(bin))
        try assertBin(owner, binIdentity)
        if let currentIdentity = try optionalStat(bin, "current").map(Identity.init) {
            guard try readLink(bin, "current") == "\(reference)/bin/harness" else { throw Failure.existing }
            let retained = openat(bin, reference, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard retained >= 0 else { throw Failure.existing }
            defer { close(retained) }
            try privateDirectory(retained)
            let retainedInventory = try inventory(retained, selected: false)
            try validateRetained(retainedInventory, source: sourceInventory, metadata: capturedMetadata)
            let retainedIdentity = Identity(try descriptorStat(retained))
            try verifySource(source, resources, sourceIdentity, sourceInventory)
            guard try inventory(retained, selected: false) == retainedInventory,
                  retainedIdentity == Identity(try entryStat(bin, reference)),
                  try readLink(bin, "current") == "\(reference)/bin/harness",
                  currentIdentity == Identity(try entryStat(bin, "current")) else {
                throw Failure.changed("retained installation")
            }
            try noPending(owner)
            try assertBin(owner, binIdentity)
            return installation(owner, reference, metadata, retainedIdentity, reused: true)
        }
        guard try optionalStat(bin, reference) == nil else { throw Failure.existing }
        let stageName = ".bootstrap-\(UUID().uuidString.lowercased())"
        let stage = try OwnedDirectory(parent: bin, name: stageName)
        var published = false
        defer { if !published { stage.cleanup() } }
        let binaries = try OwnedDirectory(parent: stage.fd, name: "bin")
        stage.directories.append(binaries)
        for name in ["harness", "harness-hook", "harness-mcp-stdio"] {
            try copyFile(source, name, binaries, name)
        }
        for name in ["ui", "adapters"] {
            try copyDirectory(source, name, stage, depth: 0)
        }
        try writeMetadata(capturedMetadata, stage)
        try sync(binaries.fd)
        try sync(stage.fd)
        try privateDirectory(stage.fd)
        try verifySource(source, resources, sourceIdentity, sourceInventory)
        let stagedInventory = try inventory(stage.fd, selected: false)
        try validateRetained(stagedInventory, source: sourceInventory, metadata: capturedMetadata)
        try noPending(owner)
        try assertBin(owner, binIdentity)
        guard stage.identity == Identity(try entryStat(bin, stageName)),
              try optionalStat(bin, "current") == nil else { throw Failure.existing }
        guard renameatx_np(bin, stageName, bin, reference, UInt32(RENAME_EXCL)) == 0 else {
            throw system("publish retained installation")
        }
        published = true
        try sync(bin)
        try privateDirectory(stage.fd)
        guard stage.identity == Identity(try entryStat(bin, reference)),
              try inventory(stage.fd, selected: false) == stagedInventory else {
            throw Failure.changed("published installation")
        }
        try noPending(owner)
        try assertBin(owner, binIdentity)
        guard symlinkat("\(reference)/bin/harness", bin, "current") == 0 else { throw system("publish current") }
        let currentIdentity = Identity(try entryStat(bin, "current"))
        try sync(bin)
        try noPending(owner)
        try assertBin(owner, binIdentity)
        guard try readLink(bin, "current") == "\(reference)/bin/harness",
              currentIdentity == Identity(try entryStat(bin, "current")),
              stage.identity == Identity(try entryStat(bin, reference)) else {
            throw Failure.changed("current")
        }
        return installation(owner, reference, metadata, stage.identity, reused: false)
    }

    private static func installation(_ owner: Guard, _ reference: String, _ metadata: Metadata,
                                     _ identity: Identity, reused: Bool) -> Installation {
        let directory = owner.home.appendingPathComponent("bin").appendingPathComponent(reference)
        return Installation(reference: reference, directory: directory,
                            executable: directory.appendingPathComponent("bin/harness"), metadata: metadata,
                            directoryIdentity: identity, reused: reused)
    }

    private static func validReference(_ name: String) -> Bool {
        let bytes = Array(name.utf8)
        let alphanumeric: (UInt8) -> Bool = { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) }
        return !bytes.isEmpty && bytes.count <= 128 && name != "current" && alphanumeric(bytes[0])
            && bytes.allSatisfy { alphanumeric($0) || [45, 46, 95].contains($0) }
    }

    private static func noPending(_ owner: Guard) throws {
        try owner.assertHeld()
        guard let status = try optionalStat(owner.directoryFD, ".embedded-update") else { return }
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_uid == geteuid(),
              status.st_mode & 0o7777 == 0o700 else { throw Failure.pending }
        let pending = openat(owner.directoryFD, ".embedded-update", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard pending >= 0 else { throw Failure.pending }
        defer { close(pending) }
        guard Identity(status) == Identity(try descriptorStat(pending)),
              try children(pending).isEmpty,
              Entry(status) == Entry(try descriptorStat(pending)),
              Identity(status) == Identity(try entryStat(owner.directoryFD, ".embedded-update")) else {
            throw Failure.pending
        }
    }

    private static func openBin(_ owner: Guard) throws -> Int32 {
        if try optionalStat(owner.directoryFD, "bin") == nil {
            guard mkdirat(owner.directoryFD, "bin", 0o700) == 0 else { throw system("create bin") }
            try sync(owner.directoryFD)
        }
        let fd = openat(owner.directoryFD, "bin", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw system("open bin") }
        var keep = false
        defer { if !keep { close(fd) } }
        let status = try descriptorStat(fd)
        guard status.st_uid == geteuid(), status.st_mode & 0o022 == 0 else {
            throw Failure.unsafeResource("bin")
        }
        keep = true
        return fd
    }

    private static func privateDirectory(_ fd: Int32) throws {
        let status = try descriptorStat(fd)
        guard status.st_mode & S_IFMT == S_IFDIR, status.st_mode & 0o7777 == 0o700,
              status.st_uid == geteuid() else { throw Failure.unsafeResource("retained directory") }
    }

    private static func assertBin(_ owner: Guard, _ identity: Identity) throws {
        try owner.assertHeld()
        guard identity == Identity(try entryStat(owner.directoryFD, "bin")) else { throw Failure.changed("bin") }
    }

    private static func verifySource(_ source: Int32, _ resources: URL, _ identity: Identity,
                                     _ expected: [String: Entry]) throws {
        guard identity == Identity(try pathStat(resources.path)),
              try inventory(source, selected: true) == expected else { throw Failure.changed("source resources") }
    }

    private static func inventory(_ root: Int32, selected: Bool) throws -> [String: Entry] {
        var entries: [String: Entry] = [:]
        let names = selected ? ["harness", "harness-hook", "harness-mcp-stdio", "ui", "adapters"] : try children(root)
        for name in names { try scan(root, name, path: name, entries: &entries, depth: 0) }
        if selected, try optionalStat(root, "version.json") != nil {
            try scan(root, "version.json", path: "version.json", entries: &entries, depth: 0)
        }
        return entries
    }

    private static func scan(_ parent: Int32, _ name: String, path: String, entries: inout [String: Entry], depth: Int) throws {
        guard depth <= 128 else { throw Failure.unsafeResource(path) }
        let before = try entryStat(parent, name)
        switch before.st_mode & S_IFMT {
        case S_IFDIR:
            let directory = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw system("scan directory") }
            defer { close(directory) }
            guard Identity(before) == Identity(try descriptorStat(directory)) else { throw Failure.changed(path) }
            let names = try children(directory)
            for child in names { try scan(directory, child, path: path + "/" + child, entries: &entries, depth: depth + 1) }
            guard names == (try children(directory)), Entry(before) == Entry(try descriptorStat(directory)) else {
                throw Failure.changed(path)
            }
            entries[path] = Entry(before)
        case S_IFREG:
            let file = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            guard file >= 0 else { throw system("scan file") }
            defer { close(file) }
            guard Entry(before) == Entry(try descriptorStat(file)) else { throw Failure.changed(path) }
            let digest = try hash(file)
            guard Entry(before) == Entry(try descriptorStat(file)) else { throw Failure.changed(path) }
            entries[path] = Entry(before, digest: digest)
        case S_IFLNK:
            let link = try readLink(parent, name)
            guard !link.isEmpty, !link.hasPrefix("/"), !link.contains("\0") else { throw Failure.unsafeResource(path) }
            entries[path] = Entry(before, link: link)
        default:
            throw Failure.unsafeResource(path)
        }
        guard Entry(before) == Entry(try entryStat(parent, name)) else { throw Failure.changed(path) }
    }

    private static func validate(_ entries: [String: Entry]) throws {
        for name in ["harness", "harness-hook", "harness-mcp-stdio"] {
            guard let entry = entries[name], entry.mode & S_IFMT == S_IFREG,
                  entry.size > 0, entry.mode & 0o100 != 0, entry.mode & 0o7000 == 0 else {
                throw Failure.unsafeResource(name)
            }
        }
        for directory in ["ui", "adapters"] {
            guard (entries[directory]?.mode ?? 0) & S_IFMT == S_IFDIR else { throw Failure.unsafeResource(directory) }
        }
        guard let index = entries["ui/index.html"], index.mode & S_IFMT == S_IFREG, index.size > 0 else {
            throw Failure.unsafeResource("ui/index.html")
        }
        for (path, entry) in entries where entry.link != nil { _ = try resolve(path, entries) }
        for name in ["claude-agent-acp", "codex-acp"] {
            let path = "adapters/.bin/" + name
            let target = try resolve(path, entries)
            guard target.hasPrefix("adapters/"), let entry = entries[target],
                  entry.mode & S_IFMT == S_IFREG, entry.size > 0,
                  entry.mode & 0o100 != 0, entry.mode & 0o7000 == 0 else {
                throw Failure.unsafeResource(path)
            }
        }
    }

    private static func resolve(_ path: String, _ entries: [String: Entry]) throws -> String {
        var pending = path.split(separator: "/").map(String.init)
        var resolved: [String] = []
        var links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                guard !resolved.isEmpty else { throw Failure.unsafeResource(path) }
                resolved.removeLast()
                continue
            }
            let prefix = (resolved + [component]).joined(separator: "/")
            guard let entry = entries[prefix] else { throw Failure.unsafeResource(path) }
            if let link = entry.link {
                links += 1
                guard links <= 40, !link.hasPrefix("/") else { throw Failure.unsafeResource(path) }
                pending = link.split(separator: "/").map(String.init) + pending
            } else {
                if !pending.isEmpty, entry.mode & S_IFMT != S_IFDIR { throw Failure.unsafeResource(path) }
                resolved.append(component)
            }
        }
        guard !resolved.isEmpty else { throw Failure.unsafeResource(path) }
        return resolved.joined(separator: "/")
    }

    private static func validateRetained(_ entries: [String: Entry], source: [String: Entry], metadata: Data) throws {
        var expectedNames = Set(["bin", "version.json"])
        var resources: [String: Entry] = [:]
        for (name, entry) in source where name != "version.json" {
            let target = name.hasPrefix("ui/") || name == "ui" || name.hasPrefix("adapters/") || name == "adapters"
                ? name : "bin/" + name
            expectedNames.insert(target)
            guard let actual = entries[target], actual.sameContents(as: entry) else { throw Failure.existing }
            resources[name] = actual
        }
        guard Set(entries.keys) == expectedNames, entries["bin"]?.mode == (S_IFDIR | 0o700),
              let receipt = entries["version.json"], receipt.mode & S_IFMT == S_IFREG,
              receipt.mode & 0o7777 == 0o600, receipt.digest == Data(SHA256.hash(data: metadata)) else {
            throw Failure.existing
        }
        for (path, entry) in entries {
            guard entry.owner == geteuid(), entry.mode & S_IFMT == S_IFDIR || entry.links == 1 else {
                throw Failure.unsafeResource(path)
            }
        }
        try validate(resources)
        for (path, entry) in entries where entry.link != nil { _ = try resolve(path, entries) }
    }

    private static func copyDirectory(_ source: Int32, _ name: String, _ destination: OwnedDirectory, depth: Int) throws {
        guard depth <= 128 else { throw Failure.unsafeResource(name) }
        let origin = openat(source, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard origin >= 0 else { throw system("copy directory") }
        defer { close(origin) }
        let before = try descriptorStat(origin)
        let directory = try OwnedDirectory(parent: destination.fd, name: name)
        destination.directories.append(directory)
        for child in try children(origin) {
            let status = try entryStat(origin, child)
            switch status.st_mode & S_IFMT {
            case S_IFDIR: try copyDirectory(origin, child, directory, depth: depth + 1)
            case S_IFREG: try copyFile(origin, child, directory, child)
            case S_IFLNK:
                let target = try readLink(origin, child)
                guard symlinkat(target, directory.fd, child) == 0 else { throw system("copy symlink") }
                directory.files[child] = Identity(try entryStat(directory.fd, child))
            default: throw Failure.unsafeResource(child)
            }
        }
        guard Entry(before) == Entry(try descriptorStat(origin)),
              Identity(before) == Identity(try entryStat(source, name)) else { throw Failure.changed(name) }
        guard fchmod(directory.fd, before.st_mode & 0o777) == 0 else { throw system("copy directory mode") }
        try sync(directory.fd)
    }

    private static func copyFile(_ source: Int32, _ name: String, _ destination: OwnedDirectory, _ target: String) throws {
        let input = openat(source, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard input >= 0 else { throw system("copy file") }
        defer { close(input) }
        let before = try descriptorStat(input)
        guard before.st_mode & S_IFMT == S_IFREG, before.st_mode & 0o7000 == 0 else { throw Failure.unsafeResource(name) }
        let output = openat(destination.fd, target, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard output >= 0 else { throw system("create retained file") }
        defer { close(output) }
        destination.files[target] = Identity(try descriptorStat(output))
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(input, &buffer, buffer.count)
            if count == 0 { break }
            if count < 0 { if errno == EINTR { continue }; throw system("read resource") }
            try buffer.withUnsafeBytes { bytes in try writeAll(output, bytes.baseAddress!, count) }
        }
        guard Entry(before) == Entry(try descriptorStat(input)),
              Identity(before) == Identity(try entryStat(source, name)) else { throw Failure.changed(name) }
        guard fchmod(output, before.st_mode & 0o777) == 0 else { throw system("copy file mode") }
        try sync(output)
    }

    private static func writeMetadata(_ bytes: Data, _ destination: OwnedDirectory) throws {
        let fd = openat(destination.fd, "version.json", O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw system("create metadata") }
        defer { close(fd) }
        destination.files["version.json"] = Identity(try descriptorStat(fd))
        try bytes.withUnsafeBytes { bytes in try writeAll(fd, bytes.baseAddress!, bytes.count) }
        try sync(fd)
    }

    private static func writeAll(_ fd: Int32, _ bytes: UnsafeRawPointer, _ count: Int) throws {
        var written = 0
        while written < count {
            let amount = write(fd, bytes.advanced(by: written), count - written)
            if amount < 0, errno == EINTR { continue }
            guard amount > 0 else { throw system("write retained file") }
            written += amount
        }
    }

    private static func hash(_ fd: Int32) throws -> Data {
        var digest = SHA256()
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { return Data(digest.finalize()) }
            if count < 0 { if errno == EINTR { continue }; throw system("hash resource") }
            digest.update(data: buffer.withUnsafeBytes { Data(bytes: $0.baseAddress!, count: count) })
        }
    }

    private static func readFile(_ parent: Int32, _ name: String, limit: Int) throws -> Data {
        let fd = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw system("read metadata") }
        defer { close(fd) }
        let status = try descriptorStat(fd)
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size <= limit else { throw Failure.metadata }
        var bytes = [UInt8](repeating: 0, count: limit + 1)
        let count = read(fd, &bytes, bytes.count)
        guard count >= 0, count <= limit, Entry(status) == Entry(try descriptorStat(fd)) else { throw Failure.metadata }
        return Data(bytes.prefix(count))
    }

    private static func children(_ fd: Int32) throws -> [String] {
        let duplicate = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard duplicate >= 0 else { throw system("duplicate directory") }
        guard let stream = fdopendir(duplicate) else { close(duplicate); throw system("enumerate directory") }
        defer { closedir(stream) }
        var names: [String] = []
        errno = 0
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
            errno = 0
        }
        guard errno == 0 else { throw system("enumerate directory") }
        return names.sorted()
    }

    private static func readLink(_ parent: Int32, _ name: String) throws -> String {
        let status = try entryStat(parent, name)
        guard status.st_mode & S_IFMT == S_IFLNK else { throw Failure.existing }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = readlinkat(parent, name, &bytes, bytes.count)
        guard count > 0, count < bytes.count, let link = String(bytes: bytes.prefix(count), encoding: .utf8),
              Entry(status) == Entry(try entryStat(parent, name)) else { throw Failure.unsafeResource(name) }
        return link
    }

    private static func sync(_ fd: Int32) throws {
        guard fsync(fd) == 0 else { throw system("sync retained resources") }
    }

    private static func descriptorStat(_ fd: Int32) throws -> stat {
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw system("stat descriptor") }
        return status
    }

    private static func entryStat(_ parent: Int32, _ name: String) throws -> stat {
        var status = stat()
        guard fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 else { throw system("stat entry") }
        return status
    }

    private static func optionalStat(_ parent: Int32, _ name: String) throws -> stat? {
        var status = stat()
        if fstatat(parent, name, &status, AT_SYMLINK_NOFOLLOW) == 0 { return status }
        if errno == ENOENT { return nil }
        throw system("stat optional entry")
    }

    private static func pathStat(_ path: String) throws -> stat {
        var status = stat()
        guard lstat(path, &status) == 0 else { throw system("stat trusted path") }
        return status
    }

    private static func system(_ operation: String) -> Failure { .system(operation, errno) }
}
