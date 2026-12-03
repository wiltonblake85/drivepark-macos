// TimeMachineDriveTests.swift: a bay of the tower is the Time Machine
// destination (2026-12-02).
//
// An automatic park parks around a backup, a park told to stop one asks Time
// Machine to stop, a wake away from the dock leaves the veto alone, and a
// destination that comes back is told from one that blinked.

import XCTest
@testable import DriveParkKit

final class TimeMachineDriveTests: XCTestCase {
    private func backingUpToBackup() -> FakeBackups {
        let backups = FakeBackups()
        backups.status = BackupStatus(running: true, destinationMountPoints: ["/Volumes/Backup"],
                                      activeMountPoint: "/Volumes/Backup")
        return backups
    }

    // MARK: - An automatic park during a backup

    func testAnAutomaticParkDuringABackupParksEverythingElse() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: Tower.all)),
                                       .success(Tower.snapshot(mounted: [Tower.backup]))])
        let ops = FakeOps()
        let backups = backingUpToBackup()
        let outcome = engine(discovery, ops, backups: backups).park(backup: .parkTheRest)

        XCTAssertEqual(Set(ops.events.filter { $0.hasPrefix("unmount") }),
                       ["unmount disk22s1", "unmount disk24s1"], "the destination is not touched")
        XCTAssertEqual(outcome.backupInProgress.map(\.uuid), [Tower.backup])
        XCTAssertTrue(outcome.parked, "everything this run took on is parked")
        XCTAssertFalse(outcome.safeToPowerOff, "and nothing is safe to unplug while the backup runs")
        XCTAssertEqual(ops.vetoedVolumeUUIDs, [Tower.bottomDrawer, Tower.plex],
                       "no veto on a volume left mounted")
        XCTAssertFalse(ops.events.contains("eject disk25"), "no spin-down under a backup")
        XCTAssertEqual(backups.stopCalls, 0, "an automatic park never stops a backup")
        XCTAssertTrue(outcome.notes.contains { $0.contains("Left mounted until the backup finishes") })
        XCTAssertFalse(outcome.notes.contains { $0.contains("Backup: Time Machine backs up here") },
                       "a destination left mounted is not described as parked")
    }

    /// Only the destination is mounted: nothing to do yet, said without a
    /// failure, and the destination is still named for whoever is waiting.
    func testWithOnlyTheDestinationMountedTheParkWaits() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: [Tower.backup]))])
        let ops = FakeOps()
        let outcome = engine(discovery, ops, backups: backingUpToBackup()).park(backup: .parkTheRest)

        XCTAssertEqual(ops.events, [], "no unmount, and no veto armed")
        XCTAssertNil(outcome.failure)
        XCTAssertFalse(outcome.didWork)
        XCTAssertEqual(outcome.backupInProgress.map(\.uuid), [Tower.backup])
        XCTAssertFalse(outcome.safeToPowerOff)
    }

    /// The same park again once Time Machine is idle takes the destination.
    func testOnceTheBackupEndsTheSameParkTakesTheDestination() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: [Tower.backup])),
                                       .success(Tower.snapshot())])
        let ops = FakeOps()
        ops.vetoedVolumeUUIDs = [Tower.bottomDrawer, Tower.plex]
        let backups = FakeBackups()
        backups.status = BackupStatus(running: false, destinationMountPoints: ["/Volumes/Backup"])
        let outcome = engine(discovery, ops, backups: backups).park(backup: .parkTheRest)

        XCTAssertTrue(ops.events.contains("unmount disk26s1"))
        XCTAssertTrue(outcome.backupInProgress.isEmpty)
        XCTAssertTrue(outcome.safeToPowerOff)
        XCTAssertEqual(ops.vetoedVolumeUUIDs, Tower.all)
    }

    // MARK: - A park told to stop the backup

    func testAParkToldToStopAsksTimeMachineBeforeTheUnmount() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: Tower.all)),
                                       .success(Tower.snapshot())])
        let ops = FakeOps()
        let backups = backingUpToBackup()
        let outcome = engine(discovery, ops, backups: backups).park(backup: .stopBackupIfRunning)

        XCTAssertEqual(backups.stopCalls, 1)
        XCTAssertTrue(ops.events.contains("unmount disk26s1"))
        XCTAssertTrue(outcome.parked)
        XCTAssertTrue(outcome.notes.contains { $0.contains("The backup was stopped") })
    }

    /// Before sleep there is no time to wait on a backup that keeps going.
    /// The park goes on, and says the backup had not stopped.
    func testABackupThatDoesNotStopBeforeSleepIsSaid() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: Tower.all)),
                                       .success(Tower.snapshot())])
        let backups = backingUpToBackup()
        backups.stopsWhenAsked = false
        let started = Date()
        let outcome = engine(discovery, FakeOps(), backups: backups)
            .park(deadline: Date().addingTimeInterval(9), backup: .stopBackupIfRunning)

        XCTAssertEqual(backups.stopCalls, 1)
        XCTAssertTrue(outcome.notes.contains { $0.contains("had not stopped") })
        XCTAssertFalse(outcome.notes.contains { $0.contains("The backup was stopped") })
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "no waiting inside the last 10 s")
    }

    func testTimeMachineThatCannotBeAskedIsNotWaitedOn() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: Tower.all)),
                                       .success(Tower.snapshot())])
        let backups = backingUpToBackup()
        backups.canBeAsked = false
        let started = Date()
        let outcome = engine(discovery, FakeOps(), backups: backups).park(backup: .stopBackupIfRunning)

        XCTAssertTrue(outcome.notes.contains { $0.contains("had not stopped") })
        XCTAssertLessThan(Date().timeIntervalSince(started), 3)
    }

    // MARK: - A wake away from the dock

    /// The MacBook woke with the tower unplugged. The mount finds nothing,
    /// and every drive stays held for when the tower comes back.
    func testAWakeMountWithTheTowerGoneKeepsTheVeto() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(bays: []))])
        let ops = FakeOps()
        ops.vetoedVolumeUUIDs = Tower.all
        let outcome = engine(discovery, ops).mount(volumeUUIDs: Tower.all)

        XCTAssertEqual(ops.vetoedVolumeUUIDs, Tower.all)
        XCTAssertEqual(outcome.mountedCount, 0)
        XCTAssertEqual(outcome.total, 3, "asked for and not there is not mounted")
    }

    func testAMountLiftsTheVetoOnlyFromWhatIsAttached() {
        let backupOnly = [Tower.bays[2]]
        let discovery = FakeDiscovery([.success(Tower.snapshot(bays: backupOnly)),
                                       .success(Tower.snapshot(mounted: [Tower.backup], bays: backupOnly))])
        let ops = FakeOps()
        ops.vetoedVolumeUUIDs = Tower.all
        _ = engine(discovery, ops).mount(volumeUUIDs: Tower.all)

        XCTAssertEqual(ops.vetoedVolumeUUIDs, [Tower.bottomDrawer, Tower.plex])
        XCTAssertTrue(ops.events.contains("mount disk26s1"))
    }

    // MARK: - Came back, or blinked

    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)
    private func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

    func testWhatIsAttachedAtTheFirstReadDidNotComeBack() {
        var tracker = ReconnectTracker()
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(0)), [])
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(300)), [])
    }

    func testADriveGoneForAWhileAndBackHasReconnected() {
        var tracker = ReconnectTracker()
        _ = tracker.note(attached: Tower.all, at: at(0))
        XCTAssertEqual(tracker.note(attached: [], at: at(10)), [])
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(41)), Tower.all)
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(50)), [], "reported once")
    }

    /// A bridge that drops off the bus and returns within seconds is not an
    /// undock. Mounting a backup drive on that, with the screen locked and
    /// "Safe to undock" already posted, is how it gets pulled mid-write.
    func testABlinkIsNotAReconnect() {
        var tracker = ReconnectTracker()
        _ = tracker.note(attached: Tower.all, at: at(0))
        XCTAssertEqual(tracker.note(attached: [], at: at(10)), [])
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(22)), [])
        // And the blink is forgotten: a real absence afterwards is counted
        // from its own start, not from the blink's.
        XCTAssertEqual(tracker.note(attached: [], at: at(100)), [])
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(120)), [])
        XCTAssertEqual(tracker.note(attached: [], at: at(200)), [])
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(230)), Tower.all)
    }

    /// Absence runs from the first read that missed the drive, however many
    /// reads miss it after that.
    func testAbsenceIsCountedFromTheFirstReadThatMissedIt() {
        var tracker = ReconnectTracker()
        _ = tracker.note(attached: [Tower.backup], at: at(0))
        _ = tracker.note(attached: [], at: at(10))
        _ = tracker.note(attached: [], at: at(35))
        XCTAssertEqual(tracker.note(attached: [Tower.backup], at: at(40)), [Tower.backup])
    }

    /// The app started with the tower unplugged, and then it was plugged in.
    func testADriveNeverSeenBeforeHasReconnected() {
        var tracker = ReconnectTracker()
        _ = tracker.note(attached: [], at: at(0))
        XCTAssertEqual(tracker.note(attached: [Tower.backup], at: at(5)), [Tower.backup])
    }

    func testOnlyTheDriveThatLeftIsReported() {
        var tracker = ReconnectTracker()
        _ = tracker.note(attached: Tower.all, at: at(0))
        _ = tracker.note(attached: [Tower.plex, Tower.bottomDrawer], at: at(10))
        XCTAssertEqual(tracker.note(attached: Tower.all, at: at(60)), [Tower.backup])
    }

    // MARK: - Which of them mounts by itself

    func testOnlyAnUnmountedDestinationThatReconnectedMountsByItself() {
        let snapshot = Tower.snapshot(mounted: [Tower.plex])
        let isDestination: (Volume) -> Bool = { $0.uuid == Tower.backup || $0.uuid == Tower.plex }
        let notIgnored: (String?) -> Bool = { _ in false }

        XCTAssertEqual(timeMachineVolumesToMount(reconnected: Tower.all, in: snapshot,
                                                 isDestination: isDestination, isIgnored: notIgnored)
            .map(\.uuid), [Tower.backup], "Plex is a destination too, and already mounted")
        XCTAssertEqual(timeMachineVolumesToMount(reconnected: [Tower.bottomDrawer], in: snapshot,
                                                 isDestination: isDestination, isIgnored: notIgnored)
            .map(\.uuid), [], "the destination did not reconnect")
        XCTAssertEqual(timeMachineVolumesToMount(reconnected: Tower.all, in: snapshot,
                                                 isDestination: { _ in false }, isIgnored: notIgnored)
            .map(\.uuid), [], "no destination, nothing mounts by itself")
        XCTAssertEqual(timeMachineVolumesToMount(reconnected: Tower.all, in: snapshot,
                                                 isDestination: isDestination,
                                                 isIgnored: { $0 == Tower.backup })
            .map(\.uuid), [], "an ignored volume is never touched")
    }

    // MARK: - What tmutil really says

    /// Captured on this Mac 2026-12-02 20:30, macOS 27.2.1, a backup in
    /// progress to the tower: `tmutil status -X` and `tmutil destinationinfo
    /// -X`, keys and types as they came, progress numbers trimmed.
    func testTheShapesCapturedFromARealBackupAreRead() {
        let status: [String: Any] = [
            "BackupPhase": "Copying",
            "ClientID": "com.apple.backupd",
            "DestinationID": "05708628-523B-41C5-90D0-34199B44FB14",
            "DestinationMountPoint": "/Volumes/Time Machine",
            "FractionOfProgressBar": 0.9,
            "Progress": ["Percent": 0.18333198669055059, "TimeRemaining": 513.6841307055538,
                         "bytes": 1_756_495_872, "files": 1769] as [String: Any],
            "Running": true,
            "attemptOptions": 1,
        ]
        let destinations: [String: Any] = ["Destinations": [[
            "Kind": "Local",
            "ID": "05708628-523B-41C5-90D0-34199B44FB14",
            "Name": "Time Machine",
            "LastDestination": 1,
            "MountPoint": "/Volumes/Time Machine",
        ] as [String: Any]]]
        let parsed = SystemBackups.parse(status: status, destinations: destinations)

        XCTAssertTrue(parsed.running)
        XCTAssertEqual(parsed.destinationMountPoints, ["/Volumes/Time Machine"])
        XCTAssertEqual(parsed.activeMountPoint, "/Volumes/Time Machine")

        let destination = Volume(device: "disk23s2", name: "Time Machine",
                                 mountPoint: "/Volumes/Time Machine",
                                 uuid: "1b0ab498-7df1-4cf6-849b-ae75fe7fd483")
        let other = Volume(device: "disk28s1", name: "Bottom Drawer",
                           mountPoint: "/Volumes/Bottom Drawer", uuid: Tower.bottomDrawer)
        XCTAssertEqual(backupCheck(toUnmount: [destination, other], status: parsed,
                                   isDestination: { _ in false }), .backingUp([destination]))
    }
}

/// What the notch card says when a park that went around a backup fails on
/// another drive: that drive, not the backup.
final class BackupCardTests: XCTestCase {
    func testAFailureBesideABackupNamesTheDriveThatFailed() {
        let discovery = FakeDiscovery([.success(Tower.snapshot(mounted: Tower.all)),
                                       .success(Tower.snapshot(mounted: [Tower.backup, Tower.plex]))])
        let ops = FakeOps()
        ops.unmountAnswers["disk24s1"] = OpResult(success: false, detail: "Resource busy", busy: true)
        let backups = FakeBackups()
        backups.status = BackupStatus(running: true, destinationMountPoints: ["/Volumes/Backup"])
        let outcome = engine(discovery, ops, backups: backups).park(backup: .parkTheRest)

        XCTAssertFalse(outcome.parked)
        XCTAssertEqual(outcome.backupInProgress.map(\.uuid), [Tower.backup])
        XCTAssertEqual(outcome.cardProblem, "Still mounted: Plex.")
        XCTAssertEqual(outcome.keptParked.map(\.uuid), [Tower.bottomDrawer],
                       "what did park stays held; the destination was never this run's")
        XCTAssertEqual(ops.vetoedVolumeUUIDs, [Tower.bottomDrawer])
    }
}

/// Time Machine keeps its backups mounted as snapshots of the destination.
/// Found on the tower 2026-12-02: 24 of them, all still mounted after the
/// park had unmounted the volume itself.
final class SnapshotMountTests: XCTestCase {
    private let folder = "/Volumes/.timemachine/5B0F3A2E-1C44-4B8E-9D0A-6F2C8E7D1A90"
    private func snapshotMount(_ date: String, on device: String = "disk26s1") -> KernelMount {
        KernelMount(source: "com.apple.TimeMachine.\(date).backup@/dev/\(device)",
                    mountPoint: "\(folder)/\(date).backup", fileSystem: "apfs")
    }

    /// The tower, everything mounted, with two backups of Backup mounted too.
    private func towerWithSnapshots() -> DiskSnapshot {
        var snapshot = Tower.snapshot(mounted: Tower.all)
        snapshot.kernelMounts = (snapshot.kernelMounts ?? [])
            + [snapshotMount("2026-12-02-160852"), snapshotMount("2026-12-02-171311")]
        return snapshot
    }

    func testOnlyTheSnapshotsOfThatVolumeAreItsSnapshots() {
        let backup = Volume(device: "disk26s1", name: "Backup", mountPoint: "/Volumes/Backup", uuid: Tower.backup)
        let mounts = [
            KernelMount(source: "/dev/disk26s1", mountPoint: "/Volumes/Backup", fileSystem: "apfs"),
            snapshotMount("2026-12-02-160852"),
            snapshotMount("2026-12-02-171311", on: "disk24s1"),
            KernelMount(source: "com.apple.TimeMachine.2026-12-02-175822.local@/dev/disk3s5",
                        mountPoint: "/Volumes/com.apple.TimeMachine.localsnapshots/x", fileSystem: "apfs"),
            KernelMount(source: "/dev/disk24s1", mountPoint: "/Volumes/Plex", fileSystem: "apfs"),
        ]
        XCTAssertEqual(Engine.snapshotMounts(of: backup, in: mounts).map(\.mountPoint),
                       ["\(folder)/2026-12-02-160852.backup"])
    }

    func testAVolumesSnapshotsComeDownBeforeIt() throws {
        let discovery = FakeDiscovery([.success(towerWithSnapshots()), .success(Tower.snapshot())])
        let ops = FakeOps()
        let outcome = engine(discovery, ops).park()

        let events = ops.events
        let volume = try XCTUnwrap(events.firstIndex(of: "unmount disk26s1"))
        let snapshots = events.indices.filter { events[$0].hasPrefix("unmount-at \(folder)/") }
        XCTAssertEqual(snapshots.count, 2)
        XCTAssertTrue(snapshots.allSatisfy { $0 < volume }, "snapshots first, then the volume")
        XCTAssertTrue(outcome.parked)
        XCTAssertTrue(outcome.notes.contains { $0.contains("Backup: 2 mounted snapshot(s) of it unmounted first") })
    }

    override func setUp() { Engine.snapshotRetryPauses = [0, 0, 0] }
    override func tearDown() { Engine.snapshotRetryPauses = [0, 1, 2] }

    /// Busy on the first pass and gone on the second, as on the tower.
    func testASnapshotThatIsBusyOnceIsAskedAgain() {
        let discovery = FakeDiscovery([.success(towerWithSnapshots()), .success(Tower.snapshot())])
        let ops = FakeOps()
        let busy = snapshotMount("2026-12-02-160852").mountPoint
        ops.unmountPathRefusals[busy] = 1
        let outcome = engine(discovery, ops).park()

        XCTAssertEqual(ops.events.filter { $0 == "unmount-at \(busy)" }.count, 2)
        XCTAssertTrue(outcome.notes.contains { $0.contains("Backup: 2 mounted snapshot(s) of it unmounted first") })
        XCTAssertTrue(outcome.safeToPowerOff)
    }

    /// A snapshot that refuses does not stop the park, and is said. The
    /// verifying read is what withholds "safe to power off" over it.
    func testASnapshotThatWillNotUnmountIsSaidAndTheParkGoesOn() {
        var after = Tower.snapshot()
        let stuck = snapshotMount("2026-12-02-160852")
        after.kernelMounts = [stuck]
        after.unaccountedMounts = [UnaccountedMount(device: "disk26s1", mountPoint: stuck.mountPoint,
                                                    why: .onDiscoveredDisk)]
        let discovery = FakeDiscovery([.success(towerWithSnapshots()), .success(after)])
        let ops = FakeOps()
        ops.unmountPathAnswers[stuck.mountPoint] = OpResult(success: false, detail: "Resource busy", busy: true)
        let outcome = engine(discovery, ops).park()

        XCTAssertTrue(ops.events.contains("unmount disk26s1"))
        XCTAssertTrue(outcome.notes.contains { $0.contains("1 of 2 mounted snapshot(s) of it would not unmount (Resource busy)") })
        XCTAssertFalse(outcome.safeToPowerOff)
    }

    /// The destination left to its backup keeps its snapshots: nothing of
    /// it is touched.
    func testTheSnapshotsOfADestinationLeftForItsBackupAreLeftToo() {
        var after = Tower.snapshot(mounted: [Tower.backup])
        after.kernelMounts = (after.kernelMounts ?? []) + [snapshotMount("2026-12-02-160852")]
        let discovery = FakeDiscovery([.success(towerWithSnapshots()), .success(after)])
        let ops = FakeOps()
        let backups = FakeBackups()
        backups.status = BackupStatus(running: true, destinationMountPoints: ["/Volumes/Backup"])
        _ = engine(discovery, ops, backups: backups).park(backup: .parkTheRest)

        XCTAssertFalse(ops.events.contains { $0.hasPrefix("unmount-at") })
        XCTAssertFalse(ops.events.contains("unmount disk26s1"))
    }
}
