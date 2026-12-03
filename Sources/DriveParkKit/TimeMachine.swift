// TimeMachine.swift: a park must not quietly stop a backup.
//
// Unmounting a Time Machine destination in the middle of a backup ends the
// backup, and until 2026-10-07 nothing here knew a destination from any other
// volume (audit, Low). Now a park asks Time Machine first. An automatic park
// onto a backup in progress is refused; a park a person asked for comes back
// refused with the volumes named, so the menu or the CLI can ask them, and
// runs only once they say yes.
//
// Read with tmutil, which is the one public interface. Two launches per park,
// never on a refresh, so it adds nothing to the idle cost.
//
// 2026-12-02: Wekesa made a bay of the tower his Time Machine destination,
// and three things followed (SPEC section 10, "The Time Machine drive"). An
// automatic park that lands in a backup no longer leaves every drive mounted:
// it parks the rest and leaves the destination for when the backup ends
// (.parkTheRest). A park told to stop the backup now asks Time Machine to
// stop, where it used to unmount under it and hope. And the shapes below
// were captured from a real backup at last, mid-copy, and matched what the
// documentation had promised.

import Foundation

/// What Time Machine says it is doing.
public struct BackupStatus: Equatable {
    public var running: Bool
    /// Mount points of the destinations Time Machine has configured and
    /// mounted.
    public var destinationMountPoints: Set<String>
    /// The mount point of the destination the running backup writes to, when
    /// Time Machine says which.
    public var activeMountPoint: String?

    public init(running: Bool, destinationMountPoints: Set<String> = [],
                activeMountPoint: String? = nil) {
        self.running = running
        self.destinationMountPoints = destinationMountPoints
        self.activeMountPoint = activeMountPoint
    }
}

public protocol BackupReading {
    /// nil when Time Machine did not answer.
    func backupStatus() -> BackupStatus?
    /// A second signal that needs no tmutil: an APFS Time Machine destination
    /// carries the Backup role. Readable while the volume is unmounted and
    /// locked (read on the Mac 2026-12-02), which is how a parked destination
    /// is still known for one when it comes back.
    func isBackupDestination(_ volume: Volume) -> Bool
    /// Asks Time Machine to stop the backup in progress. False when it could
    /// not be asked. Stopping takes a moment: ask backupStatus() again to
    /// learn when it has.
    func stopBackup() -> Bool
}

/// What a park may do about a backup in progress.
public enum BackupPolicy: Sendable {
    /// Refuse the park and name the volumes. The first try of a park a
    /// person asked for, so they can be asked.
    case refuseWhileBackingUp
    /// Park everything else and leave the volume being backed up to mounted,
    /// named in the outcome. An automatic park with nobody to ask and no
    /// deadline: the caller parks the destination when the backup ends.
    case parkTheRest
    /// Ask Time Machine to stop, then park. A person was told a backup is
    /// running and said park anyway, or the Mac is going to sleep and the
    /// backup is about to be cut off regardless.
    case stopBackupIfRunning
}

public enum BackupCheck: Equatable {
    case clear(note: String?)
    /// A backup is running onto these volumes, which the park would unmount.
    case backingUp([Volume])
}

/// The volumes in a park that Time Machine backs up to, running or not.
/// Parking one stops backups to it until it is mounted again, which is worth
/// a line in the report even when nothing is running.
public func timeMachineDestinations(in volumes: [Volume], status: BackupStatus?,
                                    isDestination: (Volume) -> Bool) -> [Volume] {
    let known = Set((status?.destinationMountPoints ?? []).map(resolvedPath))
    return volumes.filter { volume in
        guard let point = volume.mountPoint else { return false }
        return known.contains(resolvedPath(point)) || isDestination(volume)
    }
}

/// The decision, a pure function of what was read.
public func backupCheck(toUnmount volumes: [Volume], status: BackupStatus?,
                        isDestination: (Volume) -> Bool) -> BackupCheck {
    guard let status else {
        let named = volumes.filter(isDestination)
        guard !named.isEmpty else { return .clear(note: nil) }
        return .clear(note: "Could not ask Time Machine whether it is backing up to "
                      + named.map(\.displayName).joined(separator: ", ")
                      + "; parked without knowing.")
    }
    guard status.running else { return .clear(note: nil) }
    let known = Set(status.destinationMountPoints.map(resolvedPath))
    let destinations = volumes.filter { volume in
        guard let point = volume.mountPoint else { return false }
        return known.contains(resolvedPath(point)) || isDestination(volume)
    }
    guard !destinations.isEmpty else { return .clear(note: nil) }
    // When Time Machine names the destination it is writing to, only that one
    // is in the way. When it does not, any destination might be.
    if let active = status.activeMountPoint.map(resolvedPath) {
        let writing = destinations.filter { $0.mountPoint.map(resolvedPath) == active }
        return writing.isEmpty ? .clear(note: nil) : .backingUp(writing)
    }
    return .backingUp(destinations)
}

public struct SystemBackups: BackupReading {
    public init() {}

    public func backupStatus() -> BackupStatus? {
        guard let status = runPlistTool("/usr/bin/tmutil", ["status", "-X"], timeout: 5) else {
            return nil
        }
        // Both, on every park (never on a refresh): the destinations are what
        // let a park say it is parking one, backup or not.
        let destinations = runPlistTool("/usr/bin/tmutil", ["destinationinfo", "-X"], timeout: 5)
        return Self.parse(status: status, destinations: destinations)
    }

    public func isBackupDestination(_ volume: Volume) -> Bool {
        apfsRoles(ofVolume: volume.device).contains("Backup")
    }

    /// Just whether a backup is running, for a caller that asks every few
    /// seconds: one tmutil launch, not two. Nil when it did not answer.
    public func backupIsRunning() -> Bool? {
        runPlistTool("/usr/bin/tmutil", ["status", "-X"], timeout: 5).map(Self.isRunning)
    }

    public func stopBackup() -> Bool {
        if case .finished(let status, _) = runTool("/usr/bin/tmutil", ["stopbackup"], timeout: 5) {
            return status == 0
        }
        return false
    }

    static func isRunning(_ status: [String: Any]) -> Bool {
        (status["Running"] as? NSNumber)?.boolValue
            ?? ((status["Running"] as? String) == "1")
    }

    /// `tmutil status -X` and `tmutil destinationinfo -X`. Written before the
    /// tower had a destination, so every key is optional and two spellings of
    /// the mount point are accepted. Captured from a backup in progress on
    /// 2026-12-02 (macOS 27.2.1): status carries Running, DestinationID and
    /// DestinationMountPoint, and destinationinfo carries ID and MountPoint,
    /// so the first branch below is the one that runs. Without a destination
    /// mount point the check falls back to the Backup role, and failing that
    /// to refusing on every known destination.
    static func parse(status: [String: Any], destinations: [String: Any]?) -> BackupStatus {
        var result = BackupStatus(running: isRunning(status))
        let entries = destinations?["Destinations"] as? [[String: Any]] ?? []
        func mountPoint(_ entry: [String: Any]) -> String? {
            (entry["MountPoint"] as? String) ?? (entry["Mount Point"] as? String)
        }
        result.destinationMountPoints = Set(entries.compactMap(mountPoint))
        if let id = status["DestinationID"] as? String,
           let entry = entries.first(where: { $0["ID"] as? String == id }),
           let point = mountPoint(entry) {
            result.activeMountPoint = point
        } else if let point = status["DestinationMountPoint"] as? String,
                  result.destinationMountPoints.contains(point) {
            result.activeMountPoint = point
        }
        return result
    }
}
