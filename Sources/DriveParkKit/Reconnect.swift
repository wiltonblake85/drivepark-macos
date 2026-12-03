// Reconnect.swift: telling a drive that came back from one that blinked.
//
// Asked for on 2026-12-02: when the MacBook is plugged back into the dock,
// the Time Machine drive should mount by itself and the other drives should
// stay parked, so backups run whenever the tower is connected. The veto
// holds every parked volume through an undock, which is right for the other
// drives and wrong for that one.
//
// "Came back" has to mean it. A fixed-media bridge can drop off the bus and
// return within seconds, after a spin-down or on its own (SPEC section 3,
// step 5), and a destination mounted on a blink like that, with the screen
// locked and "Safe to undock" already on the card, is how a backup drive
// gets pulled mid-write. So a volume counts as reconnected only after it was
// missing from the reads for a while. Half a minute: no undock and redock is
// that quick, and no blink seen on this tower is that slow.

import Foundation

/// Follows which volumes are attached from one successful read to the next.
/// A value with no clock and no disks of its own, so it is tested with
/// made-up times.
public struct ReconnectTracker {
    /// How long a volume must have been missing before its return counts.
    public static let minimumAbsence: TimeInterval = 30

    /// Every volume UUID seen attached since the first read. Nil until then.
    private var seen: Set<String>?
    /// When each missing volume was first found missing.
    private var absentSince: [String: Date] = [:]

    public init() {}

    /// Takes one successful read.
    ///
    /// - Parameter attached: the volume UUIDs on that read, mounted or not.
    /// - Returns: the volumes that reconnected: back after at least
    ///   `minimumAbsence`, or attached for the first time since the first
    ///   read. Nothing on the first read itself: what is attached when the
    ///   app starts did not come back from anywhere.
    public mutating func note(attached: Set<String>, at now: Date,
                              minimumAbsence: TimeInterval = ReconnectTracker.minimumAbsence) -> Set<String> {
        guard let before = seen else {
            seen = attached
            return []
        }
        for uuid in before.subtracting(attached) where absentSince[uuid] == nil {
            absentSince[uuid] = now
        }
        var back: Set<String> = []
        for uuid in attached {
            if let since = absentSince.removeValue(forKey: uuid) {
                if now.timeIntervalSince(since) >= minimumAbsence { back.insert(uuid) }
            } else if !before.contains(uuid) {
                back.insert(uuid)
            }
        }
        seen = before.union(attached)
        return back
    }
}

/// The Time Machine destinations among the volumes that just reconnected:
/// attached, not mounted, not ignored. These are what mount by themselves.
public func timeMachineVolumesToMount(reconnected: Set<String>, in snapshot: DiskSnapshot,
                                      isDestination: (Volume) -> Bool,
                                      isIgnored: (String?) -> Bool) -> [Volume] {
    snapshot.disks.flatMap(\.allVolumes).filter { volume in
        guard let uuid = volume.uuid?.lowercased(), reconnected.contains(uuid) else { return false }
        return !volume.isMounted && !isIgnored(volume.uuid) && isDestination(volume)
    }
}
