// Fakes.swift: stand-ins for the disks, so the engine's decisions run where a
// stalled enclosure can be produced on cue.
//
// Nothing here touches Disk Arbitration, diskutil or the preferences of the
// Mac running the tests. The engine reaches all three through what it is
// given in its initializer.

import Foundation
@testable import DriveParkKit

/// A read that did not finish, the way diskutil fails on a stalled bridge.
struct StalledRead: Error, CustomStringConvertible {
    var description: String { "diskutil list -plist external physical did not answer in 10s" }
}

/// Answers each `discover()` with the next scripted read; the last one repeats.
final class FakeDiscovery: DiskDiscovering {
    private let lock = NSLock()
    private let reads: [Result<DiskSnapshot, Error>]
    private var count = 0
    var images: [AttachedImage]? = []
    /// Kernel mount tables, answered in order; the last one repeats. Left
    /// empty, the table is the one the last successful read kept, which is
    /// to say nothing has mounted since: the usual case after a park.
    var mountTables: [[KernelMount]?] = []
    private var tableCount = 0
    private var lastSeenTable: [KernelMount]?

    init(_ reads: [Result<DiskSnapshot, Error>]) {
        self.reads = reads
    }

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    var mountTableCalls: Int {
        lock.lock(); defer { lock.unlock() }
        return tableCount
    }

    func discover() throws -> DiskSnapshot {
        lock.lock()
        let read = reads[min(count, reads.count - 1)]
        count += 1
        if case .success(let snapshot) = read { lastSeenTable = snapshot.kernelMounts }
        lock.unlock()
        return try read.get()
    }

    func attachedImages() -> [AttachedImage]? { images }

    func kernelMounts() -> [KernelMount]? {
        lock.lock(); defer { lock.unlock() }
        let index = tableCount
        tableCount += 1
        guard !mountTables.isEmpty else { return lastSeenTable }
        return mountTables[min(index, mountTables.count - 1)]
    }
}

/// Records every operation in order. Succeeds unless told otherwise.
final class FakeOps: DiskOperating {
    private let lock = NSLock()
    private var log: [String] = []
    private var veto: Set<String> = []
    /// Unmount answers by device, for refusals.
    var unmountAnswers: [String: OpResult] = [:]
    /// Who lsof would name, by mount point.
    var holders: [String: [String]] = [:]
    /// Devices that no longer hold the volume the engine read there.
    var movedAway: Set<String> = []
    /// Wake answers by mount point. Anything not listed was already awake.
    var wakeAnswers: [String: WakeResult] = [:]
    /// The timeout each wake was given, in the order asked.
    private var wakeTimeouts: [TimeInterval] = []
    var wakeBudgets: [TimeInterval] {
        lock.lock(); defer { lock.unlock() }
        return wakeTimeouts
    }

    var events: [String] {
        lock.lock(); defer { lock.unlock() }
        return log
    }

    private func record(_ event: String) {
        lock.lock(); log.append(event); lock.unlock()
    }

    func unmount(volumeBSDName: String, force: Bool) -> OpResult {
        record("unmount \(volumeBSDName)\(force ? " force" : "")")
        lock.lock(); defer { lock.unlock() }
        return unmountAnswers[volumeBSDName] ?? OpResult(success: true)
    }

    /// Answers for an unmount by path, for refusals.
    var unmountPathAnswers: [String: OpResult] = [:]

    /// How many more times an unmount by path answers busy before it works.
    var unmountPathRefusals: [String: Int] = [:]

    func unmount(mountPoint: String, force: Bool) -> OpResult {
        record("unmount-at \(mountPoint)\(force ? " force" : "")")
        lock.lock(); defer { lock.unlock() }
        if let left = unmountPathRefusals[mountPoint], left > 0 {
            unmountPathRefusals[mountPoint] = left - 1
            return OpResult(success: false, detail: "Resource busy", busy: true)
        }
        return unmountPathAnswers[mountPoint] ?? OpResult(success: true)
    }

    func mount(volumeBSDName: String) -> OpResult {
        record("mount \(volumeBSDName)")
        return OpResult(success: true)
    }

    /// Devices holding an encrypted volume that is locked. A successful
    /// unlock takes the device out.
    var locked: Set<String> = []
    /// The password each locked device accepts.
    var passwords: [String: String] = [:]
    /// An unlock answer by device that has nothing to do with the password.
    var unlockAnswers: [String: OpResult] = [:]

    func isLocked(volumeBSDName: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return locked.contains(volumeBSDName)
    }

    /// Never records the password, like the real one.
    func unlock(volumeBSDName: String, passphrase: String) -> OpResult {
        record("unlock \(volumeBSDName)")
        lock.lock(); defer { lock.unlock() }
        if let answer = unlockAnswers[volumeBSDName] { return answer }
        guard passwords[volumeBSDName] == passphrase else {
            return OpResult(success: false, detail: wrongPasswordDetail)
        }
        locked.remove(volumeBSDName)
        return OpResult(success: true)
    }

    func eject(diskBSDName: String) -> OpResult {
        record("eject \(diskBSDName)")
        return OpResult(success: true)
    }

    /// Fixed media: an eject never detaches.
    func isAttached(diskBSDName: String) -> Bool { true }

    func identifies(_ volume: Volume, atBSDName bsdName: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return !movedAway.contains(bsdName)
    }

    func blockers(mountPoint: String) -> [String] {
        lock.lock(); defer { lock.unlock() }
        return holders[mountPoint] ?? []
    }

    func wake(mountPoint: String, timeout: TimeInterval) -> WakeResult {
        record("wake \(mountPoint)")
        lock.lock(); defer { lock.unlock() }
        wakeTimeouts.append(timeout)
        return wakeAnswers[mountPoint] ?? .woke(seconds: 0.02)
    }

    var vetoedVolumeUUIDs: Set<String> {
        get { lock.lock(); defer { lock.unlock() }; return veto }
        set {
            lock.lock()
            veto = newValue
            log.append("veto [\(newValue.sorted().joined(separator: ","))]")
            lock.unlock()
        }
    }
}

/// Time Machine, idle unless told otherwise. Counts how often it is asked.
final class FakeBackups: BackupReading {
    private let lock = NSLock()
    private var asked = 0
    var status: BackupStatus? = BackupStatus(running: false)
    /// Devices that carry the APFS Backup role.
    var backupRole: Set<String> = []

    var calls: Int {
        lock.lock(); defer { lock.unlock() }
        return asked
    }

    func backupStatus() -> BackupStatus? {
        lock.lock(); asked += 1; lock.unlock()
        return status
    }

    func isBackupDestination(_ volume: Volume) -> Bool { backupRole.contains(volume.device) }

    /// How often it was asked to stop.
    private(set) var stopCalls = 0
    /// False makes Time Machine impossible to ask.
    var canBeAsked = true
    /// False leaves the backup running after it was asked to stop.
    var stopsWhenAsked = true

    func stopBackup() -> Bool {
        lock.lock(); defer { lock.unlock() }
        stopCalls += 1
        guard canBeAsked else { return false }
        if stopsWhenAsked, var now = status { now.running = false; status = now }
        return true
    }
}

/// The tower's three APFS bays as captured on 2026-10-06, each its own
/// container, with the device names they had that day. Bottom Drawer's UUID
/// is its real one; the other two stand in. Lowercased, the way discovery
/// stores them.
enum Tower {
    static let bottomDrawer = "c79bdc4e-55a9-48ce-be31-dae64c36bc15"
    static let plex = "9e47a6a5-7f41-406f-821d-eca483c3dcb1"
    static let backup = "5b0f3a2e-1c44-4b8e-9d0a-6f2c8e7d1a90"

    struct Bay {
        var disk: String
        var container: String
        var volume: String
        var name: String
        var uuid: String
    }

    static let bays = [
        Bay(disk: "disk21", container: "disk22", volume: "disk22s1", name: " Bottom Drawer", uuid: bottomDrawer),
        Bay(disk: "disk23", container: "disk24", volume: "disk24s1", name: "Plex", uuid: plex),
        Bay(disk: "disk25", container: "disk26", volume: "disk26s1", name: "Backup", uuid: backup),
    ]

    /// The tower with the named volumes mounted at /Volumes/<name>, and the
    /// kernel mount table that read would have kept.
    static func snapshot(mounted: Set<String> = [], bays: [Bay] = bays,
                         unaccounted: [UnaccountedMount] = []) -> DiskSnapshot {
        let disks = bays.map { bay -> PhysicalDisk in
            var disk = PhysicalDisk(device: bay.disk)
            let point = mounted.contains(bay.uuid) ? mountPoint(bay) : nil
            disk.containers = [Container(device: bay.container, physicalStore: bay.disk + "s2",
                                         volumes: [Volume(device: bay.volume, name: bay.name,
                                                          mountPoint: point, uuid: bay.uuid)])]
            return disk
        }
        let table = bays.filter { mounted.contains($0.uuid) }.map(kernelMount)
            + unaccounted.map { KernelMount(source: "/dev/\($0.device)", mountPoint: $0.mountPoint) }
        return DiskSnapshot(disks: disks, unaccountedMounts: unaccounted, kernelMounts: table)
    }

    static func mountPoint(_ bay: Bay) -> String {
        "/Volumes/\(bay.name.trimmingCharacters(in: .whitespaces))"
    }

    /// The kernel's entry for this bay's volume, mounted.
    static func kernelMount(_ bay: Bay) -> KernelMount {
        KernelMount(source: "/dev/\(bay.volume)", mountPoint: mountPoint(bay), fileSystem: "apfs")
    }

    static let all: Set<String> = [bottomDrawer, plex, backup]
}

func engine(_ discovery: FakeDiscovery, _ ops: FakeOps,
            backups: FakeBackups = FakeBackups(),
            ignored: @escaping (String?) -> Bool = { _ in false },
            passphrase: @escaping (String) -> String? = { _ in nil }) -> Engine {
    Engine(discovery: discovery, ops: ops, backups: backups, isIgnored: ignored,
           passphrase: passphrase, retryDelays: [0])
}
