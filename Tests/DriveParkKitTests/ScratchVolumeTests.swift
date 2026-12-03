// ScratchVolumeTests.swift: the real unlock, against a real locked volume.
//
// Skipped unless a scratch volume is named, so an ordinary `swift test`
// touches no disk. The fakes prove the engine's decisions; this proves that
// IOKit, diskutil and Disk Arbitration answer the way VolumeLock.swift says
// they do, on this Mac and this macOS.
//
// The recipe, non-destructive, on the internal disk (2026-12-02):
//
//   hdiutil create -size 100m -type SPARSE -fs APFS -volname DPScratch /tmp/dp/scratch.sparseimage
//   hdiutil attach /tmp/dp/scratch.sparseimage -nobrowse        # note the APFS volume, e.g. disk30s1
//   diskutil apfs encryptVolume disk30s1 -user disk -passphrase 'a throwaway'
//   DRIVEPARK_SCRATCH_VOLUME=disk30s1 DRIVEPARK_SCRATCH_PASSWORD='a throwaway' \
//       swift test --filter ScratchVolumeTests
//   hdiutil detach disk29 && rm /tmp/dp/scratch.sparseimage
//
// Never point it at a drive with anything on it: it unmounts the volume.

import XCTest
@testable import DriveParkKit

final class ScratchVolumeTests: XCTestCase {
    func testALockedVolumeIsUnlockedAndMountedForReal() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let device = environment["DRIVEPARK_SCRATCH_VOLUME"],
              let password = environment["DRIVEPARK_SCRATCH_PASSWORD"] else {
            throw XCTSkip("no scratch volume named; see the recipe at the top of this file")
        }
        let ops = try XCTUnwrap(DiskOps())
        guard let info = diskutil(["info", "-plist", device]).plist,
              let uuid = info["VolumeUUID"] as? String else {
            return XCTFail("diskutil could not describe \(device)")
        }
        XCTAssertTrue(volumeEncryption(ofVolume: device).encrypted, "the scratch volume must be encrypted")

        // Checking a password changes nothing, mounted or not.
        XCTAssertEqual(checkPassword(password, forVolume: device, uuid: uuid), .valid)
        XCTAssertEqual(checkPassword(password + "x", forVolume: device, uuid: uuid), .notValid)

        // An unmount locks it.
        if (info["MountPoint"] as? String).map({ !$0.isEmpty }) ?? false {
            XCTAssertTrue(ops.unmount(volumeBSDName: device, force: false).success)
        }
        XCTAssertTrue(ops.isLocked(volumeBSDName: device), "locked once unmounted")
        XCTAssertEqual(volumeEncryption(ofVolume: device), VolumeEncryption(encrypted: true, locked: true))

        // Locked, Disk Arbitration refuses the mount outright.
        XCTAssertFalse(ops.mount(volumeBSDName: device).success)

        // The wrong password is told apart, and leaves it locked.
        let refused = ops.unlock(volumeBSDName: device, passphrase: password + "x")
        XCTAssertFalse(refused.success)
        XCTAssertEqual(refused.detail, wrongPasswordDetail)
        XCTAssertTrue(ops.isLocked(volumeBSDName: device))
        XCTAssertEqual(checkPassword(password, forVolume: device, uuid: uuid), .valid,
                       "a check works on a locked volume too, and does not unlock it")
        XCTAssertTrue(ops.isLocked(volumeBSDName: device))

        // The right one unlocks without mounting, and then the mount works.
        XCTAssertTrue(ops.unlock(volumeBSDName: device, passphrase: password).success)
        XCTAssertFalse(ops.isLocked(volumeBSDName: device))
        XCTAssertNil(diskutil(["info", "-plist", device]).plist.flatMap { $0["MountPoint"] as? String }
            .flatMap { $0.isEmpty ? nil : $0 }, "unlocked, not yet mounted")
        XCTAssertTrue(ops.mount(volumeBSDName: device).success)
        let mounted = diskutil(["info", "-plist", device]).plist?["MountPoint"] as? String
        XCTAssertFalse(mounted?.isEmpty ?? true, "mounted by Disk Arbitration after the unlock")

        // And the whole path through the engine's own function.
        XCTAssertTrue(ops.unmount(volumeBSDName: device, force: false).success)
        let volume = Volume(device: device, name: "scratch", mountPoint: nil, uuid: uuid.lowercased())
        let (result, problem) = Engine.unlockThenMount(volume, device: device, ops: ops,
                                                       passphrase: { _ in password })
        XCTAssertTrue(result.success, result.detail ?? "")
        XCTAssertNil(problem)
        let (none, why) = { () -> (OpResult, LockProblem?) in
            _ = ops.unmount(volumeBSDName: device, force: false)
            return Engine.unlockThenMount(volume, device: device, ops: ops, passphrase: { _ in nil })
        }()
        XCTAssertFalse(none.success)
        XCTAssertEqual(why, .noPassword)
        // Left mounted, the way it was found.
        _ = Engine.unlockThenMount(volume, device: device, ops: ops, passphrase: { _ in password })
    }
}
