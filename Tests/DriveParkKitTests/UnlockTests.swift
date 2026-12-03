// UnlockTests.swift: an encrypted volume is unlocked before it is mounted.
//
// Until 2026-12-02 a mount of a locked volume went straight to Disk
// Arbitration, which refuses it, so a parked encrypted drive could not be
// mounted by DrivePark at all (VolumeLock.swift).

import XCTest
@testable import DriveParkKit

final class UnlockTests: XCTestCase {
    private let device = "disk26s1"
    private let password = "correct horse battery staple"

    /// The tower with Backup parked and locked, then the read after a mount.
    private func parkedThenMounted() -> FakeDiscovery {
        FakeDiscovery([.success(Tower.snapshot()),
                       .success(Tower.snapshot(mounted: [Tower.backup]))])
    }

    private func lockedOps() -> FakeOps {
        let ops = FakeOps()
        ops.locked = [device]
        ops.passwords = [device: password]
        return ops
    }

    func testALockedVolumeIsUnlockedThenMounted() {
        let ops = lockedOps()
        let password = self.password
        let outcome = engine(parkedThenMounted(), ops,
                             passphrase: { $0 == Tower.backup ? password : nil })
            .mount(volumeUUIDs: [Tower.backup])

        let steps = ops.events.filter { !$0.hasPrefix("veto") }
        XCTAssertEqual(steps, ["unlock \(device)", "mount \(device)"])
        XCTAssertEqual(outcome.mountedCount, 1)
        XCTAssertTrue(outcome.lockedOut.isEmpty)
    }

    /// The case that sent a parked Time Machine drive nowhere: locked, and
    /// nothing to unlock it with. Not mounted, not attempted, and the caller
    /// is told which kind of failure it is so it can ask for the password.
    func testALockedVolumeWithNoPasswordIsLeftAloneAndNamed() {
        let ops = lockedOps()
        let outcome = engine(FakeDiscovery([.success(Tower.snapshot())]), ops)
            .mount(volumeUUIDs: [Tower.backup])

        XCTAssertFalse(ops.events.contains("unlock \(device)"))
        XCTAssertFalse(ops.events.contains("mount \(device)"))
        XCTAssertEqual(outcome.mountedCount, 0)
        XCTAssertEqual(outcome.lockedOut.map(\.volume.uuid), [Tower.backup])
        XCTAssertEqual(outcome.lockedOut.map(\.problem), [.noPassword])
        XCTAssertTrue(outcome.results.first?.detail?.contains("no password") ?? false)
    }

    func testARefusedPasswordIsNotFollowedByAMount() {
        let ops = lockedOps()
        let outcome = engine(FakeDiscovery([.success(Tower.snapshot())]), ops,
                             passphrase: { _ in "an old password" })
            .mount(volumeUUIDs: [Tower.backup])

        XCTAssertTrue(ops.events.contains("unlock \(device)"))
        XCTAssertFalse(ops.events.contains("mount \(device)"))
        XCTAssertEqual(outcome.lockedOut.map(\.problem), [.passwordRefused])
    }

    /// The password goes to the unlock and nowhere else.
    func testThePasswordIsInNothingTheMountReports() {
        let ops = lockedOps()
        let secret = "an old password"
        var lines: [String] = []
        let outcome = engine(FakeDiscovery([.success(Tower.snapshot())]), ops,
                             passphrase: { _ in secret })
            .mount(volumeUUIDs: [Tower.backup], progress: { lines.append($0) })

        let said = lines + outcome.results.compactMap(\.detail) + [outcome.failure ?? ""] + ops.events
        XCTAssertFalse(said.contains { $0.contains(secret) })
        XCTAssertFalse(said.isEmpty)
    }

    /// A volume that is not locked is never asked about: no keychain read,
    /// no unlock, the mount it always got.
    func testAnUnlockedVolumeIsMountedWithoutAskingForAPassword() {
        let ops = FakeOps()
        var asked = 0
        let outcome = engine(parkedThenMounted(), ops, passphrase: { _ in asked += 1; return "x" })
            .mount(volumeUUIDs: [Tower.backup])

        XCTAssertEqual(asked, 0)
        XCTAssertEqual(ops.events.filter { !$0.hasPrefix("veto") }, ["mount \(device)"])
        XCTAssertEqual(outcome.mountedCount, 1)
    }

    /// Mount Tower with one drive locked and no password: the others mount.
    func testOneLockedDriveDoesNotStopTheOthers() {
        let ops = lockedOps()
        let discovery = FakeDiscovery([.success(Tower.snapshot()),
                                       .success(Tower.snapshot(mounted: [Tower.plex, Tower.bottomDrawer]))])
        let outcome = engine(discovery, ops).mount()

        XCTAssertEqual(Set(ops.events.filter { $0.hasPrefix("mount") }),
                       ["mount disk22s1", "mount disk24s1"])
        XCTAssertEqual(outcome.mountedCount, 2)
        XCTAssertEqual(outcome.total, 3)
        XCTAssertEqual(outcome.lockedOut.map(\.volume.uuid), [Tower.backup])
    }

    // MARK: - What diskutil said

    func testAZeroStatusIsUnlocked() {
        let result = unlockResult(.finished(status: 0, text: "Unlocking any cryptographic user on APFS Volume disk30s1\nUnlocked but did not mount APFS Volume"))
        XCTAssertTrue(result.success)
    }

    /// Word for word what diskutil printed for a wrong password, 2026-12-02.
    func testAWrongPasswordIsToldApartFromEveryOtherRefusal() {
        let result = unlockResult(.finished(status: 1, text: "Passphrase incorrect or user does not exist\nUnlocking any cryptographic user on APFS Volume disk30s1"))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.detail, wrongPasswordDetail)
    }

    func testAnyOtherRefusalKeepsDiskutilsWords() {
        let result = unlockResult(.finished(status: 1, text: "Unlocking any cryptographic user on APFS Volume disk30s1\nError: -69808: Some information was unavailable during an internal lookup"))
        XCTAssertFalse(result.success)
        XCTAssertNotEqual(result.detail, wrongPasswordDetail)
        XCTAssertTrue(result.detail?.contains("-69808") ?? false)
        XCTAssertTrue(result.detail?.contains("status 1") ?? false)
    }

    func testAnUnlockThatDoesNotAnswerIsNotAWrongPassword() {
        XCTAssertNotEqual(unlockResult(.timedOut).detail, wrongPasswordDetail)
        XCTAssertFalse(unlockResult(.timedOut).success)
        XCTAssertFalse(unlockResult(.couldNotLaunch("no such file")).success)
    }

    // MARK: - Checking a password as it is typed

    /// Word for word what diskutil printed on 2026-12-02.
    func testAPasswordIsCheckedWithoutUnlockingAnything() {
        XCTAssertEqual(passwordCheck(.finished(status: 0, text: "Verifying the specific cryptographic user 0CB8AD1A-C31D-4696-9C17-E56EE668321E on APFS Volume disk30s1\nPassphrase valid")), .valid)
        XCTAssertEqual(passwordCheck(.finished(status: 1, text: "Verifying the specific cryptographic user 0CB8AD1A-C31D-4696-9C17-E56EE668321E on APFS Volume disk30s1\nPassphrase not valid")), .notValid)
    }

    /// "not valid" contains "valid". The no must win.
    func testNotValidIsNeverReadAsValid() {
        XCTAssertEqual(passwordCheck(.finished(status: 0, text: "Passphrase not valid")), .notValid)
    }

    /// No answer is not a yes and not a no.
    func testACheckThatCouldNotRunSaysSo() {
        let refused = passwordCheck(.finished(status: 1, text: "When using -verify, a specific user must be explicitly given by UUID; try \"diskutil apfs listCryptoUsers\""))
        guard case .couldNotCheck(let why) = refused else { return XCTFail("expected couldNotCheck") }
        XCTAssertTrue(why.contains("specific user"))
        guard case .couldNotCheck = passwordCheck(.timedOut) else { return XCTFail("a timeout is not an answer") }
        // A zero status that never says valid is not a yes either.
        guard case .couldNotCheck = passwordCheck(.finished(status: 0, text: "")) else {
            return XCTFail("silence is not a yes")
        }
    }

    // MARK: - Reading the lock

    func testTheRegistryFlagsAreReadAsBooleans() {
        XCTAssertEqual(VolumeEncryption.from(encrypted: true, locked: true),
                       VolumeEncryption(encrypted: true, locked: true))
        XCTAssertEqual(VolumeEncryption.from(encrypted: true, locked: false),
                       VolumeEncryption(encrypted: true, locked: false))
        // A volume that is not encrypted carries neither property.
        XCTAssertEqual(VolumeEncryption.from(encrypted: nil, locked: nil), .none)
        // Anything that is not a boolean is not a yes.
        XCTAssertEqual(VolumeEncryption.from(encrypted: "Yes", locked: "Yes"), .none)
    }

    func testOnePasswordPerVolumeWhateverTheCaseOfItsUUID() {
        XCTAssertEqual(VolumePasswords.account("1B0AB498-7DF1-4CF6-849B-AE75FE7FD483"),
                       VolumePasswords.account("1b0ab498-7df1-4cf6-849b-ae75fe7fd483"))
        XCTAssertNotEqual(VolumePasswords.account(Tower.backup), VolumePasswords.account(Tower.plex))
    }

    // MARK: - Feeding a tool its input

    /// The real runner, against `cat`: what goes in on standard input comes
    /// back, and the tool sees end-of-file.
    func testAToolIsHandedItsInputAndThenEndOfFile() {
        guard case .finished(let status, let text) = runTool("/bin/cat", [], input: Data("handed over".utf8), timeout: 5)
        else { return XCTFail("cat did not finish") }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(text.trimmingCharacters(in: .whitespacesAndNewlines), "handed over")
    }

    /// A tool that exits without reading must not take the caller down with
    /// SIGPIPE. /usr/bin/true never reads; a megabyte does not fit the pipe.
    func testAToolThatNeverReadsItsInputDoesNotKillTheCaller() {
        let run = runTool("/usr/bin/true", [], input: Data(repeating: 0x61, count: 1 << 20), timeout: 5)
        guard case .finished(let status, _) = run else { return XCTFail("true did not finish") }
        XCTAssertEqual(status, 0)
    }
}

/// What the real drive said and the scratch image never did (2026-12-02).
final class PrivacyRefusalTests: XCTestCase {
    private let unlockRefusal = "Unlocking any cryptographic user on APFS Volume disk23s2\nError unlocking APFS Volume: This operation is restricted by Sandbox; check your settings in System Settings > Privacy & Security > Files and Folders (-69464)"
    private let checkRefusal = "Verifying the specific cryptographic user 1B0AB498-7DF1-4CF6-849B-AE75FE7FD483 on APFS Volume disk23s2\nError verifying passphrase for APFS Volume: This operation is restricted by Sandbox; check your settings in System Settings > Privacy & Security > Files and Folders (-69464)"

    func testAPrivacyRefusalIsNotAWrongPassword() {
        let result = unlockResult(.finished(status: 1, text: unlockRefusal))
        XCTAssertFalse(result.success)
        XCTAssertEqual(result.detail, notAllowedDetail)
        XCTAssertNotEqual(result.detail, wrongPasswordDetail)
    }

    func testAPrivacyRefusalOfTheCheckSaysWhatToAllow() {
        XCTAssertEqual(passwordCheck(.finished(status: 1, text: checkRefusal)), .couldNotCheck(notAllowedDetail))
    }

    /// The mount is told apart from both password problems, so nobody is
    /// asked to retype a password that was never the trouble.
    func testAMountMacOSWillNotAllowIsNamedAsThat() {
        let ops = FakeOps()
        ops.locked = ["disk26s1"]
        ops.unlockAnswers["disk26s1"] = OpResult(success: false, detail: notAllowedDetail)
        let outcome = engine(FakeDiscovery([.success(Tower.snapshot())]), ops, passphrase: { _ in "right" })
            .mount(volumeUUIDs: [Tower.backup])

        XCTAssertEqual(outcome.lockedOut.map(\.problem), [.notAllowed])
        XCTAssertFalse(ops.events.contains("mount disk26s1"))
    }
}
