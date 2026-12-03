// TriggerCoordinator.swift — turns machine events into parks.
//
// Three sources, deliberately not one:
//   system sleep   IOKit, because it is the only one that holds sleep open
//                  while the park finishes. NSWorkspace.willSleep would tell
//                  us sleep is happening and give us no time to act on it.
//   displays off   NSWorkspace screensDidSleep.
//   screen lock    a distributed notification. Undocumented by Apple but
//                  stable for years; if it ever stops firing the other two
//                  triggers are unaffected. Any process can post it, so it
//                  only counts once the login session says the screen is
//                  locked (ScreenLock).
//
// A park that lands in a Time Machine backup (2026-12-02). By default it asks
// Time Machine to stop and parks (Preferences.stopBackupToPark). With that
// switched off it parks every other drive, leaves the destination to its
// backup, and this file asks Time Machine every 20 s until the backup ends
// and then parks the destination too; the same wait catches a backup that
// would not stop. Before sleep there is no time, so that park always stops
// the backup. The wait ends by itself once the screen is unlocked or the
// displays come back.
//
// Auto-mount only ever undoes an auto-park, volume by volume. A drive the user
// parked by hand stays parked through a wake cycle, because they had a reason.
// AppState records what each automatic park took down
// (Preferences.triggerParkedVolumeUUIDs) and takes volumes back out of that
// record when a person parks or mounts them.

import Foundation
import AppKit
import DriveParkKit

@MainActor
final class TriggerCoordinator {
    private let powerWatch = PowerWatch()
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var distributedObservers: [NSObjectProtocol] = []
    private var pendingMount: DispatchWorkItem?
    /// Counts up whenever a wait for a backup starts or is called off, so a
    /// check that was already under way can tell it is no longer wanted.
    private var backupWaitGeneration = 0

    weak var state: AppState?

    /// Set when IOKit registration fails, so the menu can say so out loud.
    private(set) var powerWatchFailure: String?

    func start() {
        if !powerWatch.start() {
            powerWatchFailure = "Sleep trigger unavailable: could not register for system power notifications."
        }

        powerWatch.onWillSleep = { [weak self] allow in
            MainActor.assumeIsolated {
                self?.handleWillSleep(allow: allow)
            }
        }
        powerWatch.onDidWake = { [weak self] in
            MainActor.assumeIsolated {
                self?.handleWake(reason: "the Mac woke")
            }
        }

        let workspace = NSWorkspace.shared.notificationCenter
        observe(workspace, NSWorkspace.screensDidSleepNotification) { [weak self] in
            self?.fire(.displaySleep)
        }
        observe(workspace, NSWorkspace.screensDidWakeNotification) { [weak self] in
            self?.handleWake(reason: "the displays came back")
        }

        let distributed = DistributedNotificationCenter.default()
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"),
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.confirm(locked: true) { $0.fire(.screenLock) }
                }
            })
        distributedObservers.append(distributed.addObserver(
            forName: Notification.Name("com.apple.screenIsUnlocked"),
            object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.confirm(locked: false) { $0.handleWake(reason: "the screen unlocked") }
                }
            })
    }

    /// Acts on a lock or unlock notice only once the login session agrees.
    /// A post from some other process with the screen in the other state is
    /// recorded and dropped: no park, no mount.
    private func confirm(locked: Bool, attempt: Int = 0,
                         then action: @escaping (TriggerCoordinator) -> Void) {
        if ScreenLock.isLockedNow == locked {
            action(self)
            return
        }
        let times = ScreenLock.checkTimes
        guard attempt + 1 < times.count else {
            Preferences.recordDiagnostic(
                "screenLock", "\(locked ? "lock" : "unlock") notice at \(Date()), but the session said "
                    + "\(locked ? "unlocked" : "locked") for \(times.last ?? 0)s: ignored")
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + times[attempt + 1] - times[attempt]) { [weak self] in
            MainActor.assumeIsolated { self?.confirm(locked: locked, attempt: attempt + 1, then: action) }
        }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name,
                         _ action: @escaping () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { action() }
        }
        observers.append((center, token))
    }

    /// Sleep is held open until `allow` runs. Two things can call it: the park
    /// finishing, and the budget expiring. Whichever is first wins; PowerWatch
    /// makes the second call a no-op.
    private func handleWillSleep(allow: @escaping () -> Void) {
        guard Preferences.isEnabled(.systemSleep), let state, !state.volumes.isEmpty else {
            allow()
            return
        }
        pendingMount?.cancel()
        backupWaitGeneration += 1
        let budget = Preferences.sleepParkBudget
        let deadline = Date().addingTimeInterval(budget)

        // Hard backstop. If the park hangs on a dissent that never resolves,
        // the Mac still sleeps on schedule instead of stalling at the lid.
        DispatchQueue.global().asyncAfter(deadline: .now() + budget + 2) { allow() }

        Preferences.recordDiagnostic("wakeArm", "systemSleep park started")
        // Sleep cuts a backup off whatever DrivePark does, and a lid closing
        // is usually an undock. Stopped and unmounted beats cut off and still
        // mounted when the cable comes out.
        state.park(trigger: .systemSleep, deadline: deadline, backup: .stopBackupIfRunning) { _ in allow() }
    }

    /// - Parameter afterBackup: this is the park a wait for a backup ends
    ///   with. If something else has the floor right then, it goes back to
    ///   waiting; the first park of a trigger just does not run, as before.
    private func fire(_ trigger: ParkTrigger, afterBackup: Bool = false) {
        guard Preferences.isEnabled(trigger), let state, !state.volumes.isEmpty else { return }
        guard !state.nothingToPark else { return }
        pendingMount?.cancel()
        backupWaitGeneration += 1
        Preferences.recordDiagnostic("wakeArm", "\(trigger.rawValue) park started")
        let policy: BackupPolicy = Preferences.stopBackupToPark ? .stopBackupIfRunning : .parkTheRest
        state.park(trigger: trigger, deadline: nil, backup: policy) { [weak self] outcome in
            // Wait when the park left a destination to its backup, or could
            // not run at all at the end of a wait. And when a park that was
            // told to stop the backup did not come out parked while a backup
            // is still running: it did not stop in time. A park that failed
            // for any other reason is not retried here; nothing about it
            // would change in 20 s.
            var wait = outcome.map { !$0.backupInProgress.isEmpty } ?? afterBackup
            if !wait, let outcome, !outcome.parked {
                wait = SystemBackups().backupIsRunning() == true
            }
            guard wait else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.waitForBackup(trigger) }
            }
        }
    }

    /// Whether what set a trigger off is still true. A wait for a backup
    /// must not outlive it: parking the backup drive under someone who has
    /// come back to the Mac is the one thing this wait must never do.
    private func stillHolds(_ trigger: ParkTrigger) -> Bool {
        switch trigger {
        case .screenLock: return ScreenLock.isLockedNow
        case .displaySleep: return CGDisplayIsAsleep(CGMainDisplayID()) != 0
        case .systemSleep: return false
        }
    }

    /// An automatic park left a Time Machine destination mounted. Ask until
    /// the backup ends, then run the same park again: with Time Machine idle
    /// it takes the destination, and if another backup has started it comes
    /// back here.
    private func waitForBackup(_ trigger: ParkTrigger) {
        guard stillHolds(trigger) else {
            Preferences.recordDiagnostic(
                "backupWait", "\(trigger.rawValue) at \(Date()): not waiting, someone is back at the Mac")
            return
        }
        backupWaitGeneration += 1
        let generation = backupWaitGeneration
        Preferences.recordDiagnostic(
            "backupWait", "\(trigger.rawValue) park is waiting for Time Machine since \(Date())")
        askAboutBackup(trigger, generation: generation)
    }

    private func askAboutBackup(_ trigger: ParkTrigger, generation: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + Preferences.backupPollInterval) { [weak self] in
            // tmutil off the main actor: it answers slowly around sleep.
            Task.detached {
                let running = SystemBackups().backupIsRunning()
                await MainActor.run { [weak self] in
                    guard let self, self.backupWaitGeneration == generation else { return }
                    guard self.stillHolds(trigger) else {
                        self.backupWaitGeneration += 1
                        Preferences.recordDiagnostic(
                            "backupWait", "\(trigger.rawValue): called off at \(Date()), someone is back at the Mac")
                        return
                    }
                    // No answer is not "finished". Ask again.
                    guard running == false else {
                        self.askAboutBackup(trigger, generation: generation)
                        return
                    }
                    Preferences.recordDiagnostic(
                        "backupWait", "\(trigger.rawValue): Time Machine finished at \(Date()), parking what it was writing to")
                    self.fire(trigger, afterBackup: true)
                }
            }
        }
    }

    private func handleWake(reason: String) {
        // Say why nothing happened. On 2026-09-04 a real sleep parked the tower
        // and the wake mounted nothing, and there was no way to tell from
        // outside whether the notification never arrived or a guard declined
        // it. A trigger that silently does not fire is the failure this app
        // exists to refuse, so it now reports which of the three it was.
        // A park waiting on a backup is not called off here: the displays can
        // come back with the screen still locked. It checks for itself that
        // what set it off is still true (stillHolds).
        //
        // With auto-mount off, the wake still brings back a Time Machine
        // destination an automatic park took down (AppState.mountAfterWake).
        guard Preferences.autoMountOnWake || Preferences.mountTimeMachineByItself else {
            Preferences.recordDiagnostic("wake", "\(reason): auto-mount is off")
            return
        }
        guard let state else {
            Preferences.recordDiagnostic("wake", "\(reason): no app state")
            return
        }
        // An automatic park still running counts: a wake that lands during it
        // waits for it, then mounts what it took down.
        guard state.triggerParkRunning
                || !Preferences.triggerParkedVolumeUUIDs.isEmpty
                || Preferences.legacyParkedByTrigger else {
            Preferences.recordDiagnostic(
                "wake", "\(reason): nothing an automatic park took down is waiting, leaving any parked drive parked")
            return
        }
        Preferences.recordDiagnostic("wake", "\(reason): mounting in \(Int(Preferences.wakeMountDelay))s")
        pendingMount?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let state = self.state else { return }
                Preferences.recordDiagnostic("wake", "\(reason): mount running now")
                state.mountAfterWake(reason: reason)
            }
        }
        pendingMount = work
        // Docks and multi-bay bridges re-enumerate slowly. Mounting into that
        // window fails, and a failed remount reads as a broken app.
        DispatchQueue.main.asyncAfter(deadline: .now() + Preferences.wakeMountDelay,
                                      execute: work)
    }

    deinit {
        for (center, token) in observers { center.removeObserver(token) }
        for token in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(token)
        }
    }
}
