// VolumeLock.swift: an encrypted volume locks again the moment it unmounts.
//
// Measured 2026-12-02 on a scratch FileVault APFS volume, macOS 27.2.1 (SPEC
// section 10, "The Time Machine drive"): after a plain unmount the volume
// reads Locked. DADiskMount on it is refused in 0.06 s with status 0xc04d
// and no dissenter string, and `diskutil mount` says to unlock it first.
// Neither consults the keychain, including with the item macOS itself saves
// in place ("Encrypted Volume Password", service and account both the volume
// UUID). So DrivePark could park an encrypted volume and never mount it
// again: not from the menu, not on a wake, not from the command line. A Time
// Machine destination parked at a screen lock stayed down until it was
// replugged.
//
// Now a mount unlocks first. `diskutil apfs unlockVolume <device> -nomount
// -stdinpassphrase` answered "Unlocked but did not mount" with status 0, and
// the ordinary Disk Arbitration mount then succeeded in 0.07 s. A wrong
// password answered status 1, "Passphrase incorrect or user does not exist".
//
// The password is one a person typed into DrivePark once, kept in the login
// keychain as DrivePark's own item (Keychain.swift). It reaches diskutil on
// standard input: never in the arguments, where `ps` would show it, and
// never in a log, a note or a message.

import Foundation
import IOKit

/// Whether a volume is encrypted, and whether it is locked right now.
public struct VolumeEncryption: Equatable, Sendable {
    public var encrypted: Bool
    public var locked: Bool

    public init(encrypted: Bool, locked: Bool) {
        self.encrypted = encrypted
        self.locked = locked
    }

    public static let none = VolumeEncryption(encrypted: false, locked: false)

    /// From the two IORegistry properties of an APFS volume. Read on the Mac
    /// 2026-12-02: both are booleans, both present on an encrypted volume
    /// mounted or not, both absent on a volume that is not encrypted.
    static func from(encrypted: Any?, locked: Any?) -> VolumeEncryption {
        VolumeEncryption(encrypted: (encrypted as? Bool) ?? false,
                         locked: (locked as? Bool) ?? false)
    }
}

/// Read from IOKit in this process, the way apfsRoles is: no process launch,
/// nothing asked of diskarbitrationd, and nothing asked of the drive, so a
/// sleeping or stalled enclosure cannot make it wait.
public func volumeEncryption(ofVolume bsdName: String) -> VolumeEncryption {
    let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                              IOBSDNameMatching(kIOMainPortDefault, 0, bsdName))
    guard service != IO_OBJECT_NULL else { return .none }
    defer { IOObjectRelease(service) }
    func property(_ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue()
    }
    return .from(encrypted: property("Encrypted"), locked: property("Locked"))
}

/// Why a locked volume was not mounted.
public enum LockProblem: Equatable, Sendable {
    /// DrivePark has no password for it.
    case noPassword
    /// macOS refused the password DrivePark has.
    case passwordRefused
    /// macOS would not let this process unlock a volume on an external
    /// drive at all, whatever the password (notAllowedDetail).
    case notAllowed
}

/// The passwords of encrypted volumes DrivePark is allowed to mount, one
/// keychain item per volume UUID.
///
/// Only the app reads them. The command line never does: its item would be
/// the app's, macOS would put an "allow access" dialog in front of it, and a
/// `park mount` run from a script has nobody there to answer.
public enum VolumePasswords {
    static func account(_ uuid: String) -> String { "volume-password." + uuid.lowercased() }

    public static func read(volumeUUID uuid: String) -> String? {
        Keychain.read(account: account(uuid))
    }

    /// Asks whether the item exists without reading the password out of it.
    public static func has(volumeUUID uuid: String) -> Bool {
        Keychain.exists(account: account(uuid))
    }

    /// - Returns: true when the keychain took it.
    @discardableResult
    public static func save(_ password: String, volumeUUID uuid: String, volumeName: String) -> Bool {
        Keychain.write(password, account: account(uuid),
                       label: "DrivePark: password for \(volumeName)") == errSecSuccess
    }

    @discardableResult
    public static func forget(volumeUUID uuid: String) -> Bool {
        Keychain.delete(account: account(uuid))
    }
}

/// Whether a password is the right one for a volume, asked without locking,
/// unlocking or unmounting anything.
public enum PasswordCheck: Equatable, Sendable {
    case valid
    case notValid
    /// macOS did not give a yes or a no. The reason, in its words.
    case couldNotCheck(String)
}

/// What `diskutil apfs unlockVolume -verify` came to. Word for word on
/// 2026-12-02: "Passphrase valid" with status 0, "Passphrase not valid" with
/// status 1, and without a user UUID a refusal to check at all.
func passwordCheck(_ run: ToolTextRun) -> PasswordCheck {
    switch run {
    case .couldNotLaunch(let why): return .couldNotCheck("diskutil could not start: \(why)")
    case .timedOut: return .couldNotCheck("the drive did not answer in time")
    case .finished(let status, let text):
        if text.localizedCaseInsensitiveContains("passphrase not valid") { return .notValid }
        if status == 0, text.localizedCaseInsensitiveContains("passphrase valid") { return .valid }
        if isPrivacyRefusal(text) { return .couldNotCheck(notAllowedDetail) }
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.hasPrefix("Verifying the specific cryptographic user") && !$0.isEmpty }
        return .couldNotCheck(printable(lines.first ?? "no reason given") + " (status \(status))")
    }
}

/// Checks a password against a volume's disk user, whose UUID is the
/// volume's own on a disk encrypted as a whole, a Time Machine destination
/// included (`diskutil apfs listCryptoUsers`, read 2026-12-02). Changes
/// nothing: run on a mounted, unlocked volume it left it mounted and
/// unlocked. A volume with other crypto users answers couldNotCheck.
public func checkPassword(_ password: String, forVolume bsdName: String, uuid: String) -> PasswordCheck {
    let check = passwordCheck(runTool("/usr/sbin/diskutil",
                                      ["apfs", "unlockVolume", bsdName, "-user", uuid.uppercased(),
                                       "-verify", "-stdinpassphrase"],
                                      input: Data(password.utf8), timeout: 30))
    // What macOS said, where `defaults read` can find it: the unified log
    // keeps a note private, and "it did not work" is not a diagnosis.
    switch check {
    case .valid: Preferences.recordDiagnostic("passwordCheck", "\(bsdName): valid at \(Date())")
    case .notValid: Preferences.recordDiagnostic("passwordCheck", "\(bsdName): not valid at \(Date())")
    case .couldNotCheck(let why):
        Preferences.recordDiagnostic("passwordCheck", "\(bsdName): could not check at \(Date()): \(why)")
    }
    return check
}

/// What `diskutil apfs unlockVolume` came to, as an OpResult. A pure function
/// of the exit status and what it printed, so the wording is tested without
/// a locked volume.
func unlockResult(_ run: ToolTextRun) -> OpResult {
    switch run {
    case .couldNotLaunch(let why):
        return OpResult(success: false, detail: "diskutil could not start: \(why)")
    case .timedOut:
        return OpResult(success: false, detail: "the unlock did not answer in time")
    case .finished(let status, let text):
        if status == 0 { return OpResult(success: true) }
        if text.localizedCaseInsensitiveContains("passphrase incorrect") {
            return OpResult(success: false, detail: wrongPasswordDetail)
        }
        if isPrivacyRefusal(text) { return OpResult(success: false, detail: notAllowedDetail) }
        // diskutil's own words, minus the progress line it prints first.
        let lines = text.split(whereSeparator: \.isNewline).map(String.init)
            .filter { !$0.hasPrefix("Unlocking any cryptographic user") && !$0.isEmpty }
        let said = printable(lines.first ?? "no reason given")
        return OpResult(success: false, detail: "diskutil would not unlock it: \(said) (status \(status))")
    }
}

let wrongPasswordDetail = "macOS refused the password DrivePark has for it"

/// Found on the tower 2026-12-02, and not on the scratch disk image: on a
/// real external drive, diskutil answered the unlock and the password check
/// alike with "This operation is restricted by Sandbox; check your settings
/// in System Settings > Privacy & Security > Files and Folders (-69464)",
/// status 1, in 0.15 s. It is no verdict on the password, and no password
/// prompt can fix it.
///
/// macOS's message points at the wrong pane. The unlock opens the raw
/// device, and the kernel's own line that night was "sandboxd rejected
/// approval request from diskutil for kTCCServiceSystemPolicyAllFiles
/// (/dev/disk23s2): denied", with DrivePark as the responsible process and
/// Removable Volumes already switched on for it. That service is Full Disk
/// Access, granted to the app that started diskutil.
let notAllowedDetail = "macOS would not let DrivePark unlock a volume on an external drive. "
    + "Unlocking needs Full Disk Access: System Settings > Privacy & Security > Full Disk Access, DrivePark on"

func isPrivacyRefusal(_ text: String) -> Bool {
    text.localizedCaseInsensitiveContains("restricted by Sandbox") || text.contains("-69464")
}

/// Unlocks an encrypted APFS volume and leaves it unmounted, so the mount
/// that follows goes through Disk Arbitration like every other mount.
///
/// 30 s: a drive that spun down after its park has to spin up before it can
/// answer, about 12 s on the slowest bay.
func unlockAPFSVolume(bsdName: String, passphrase: String) -> OpResult {
    let result = unlockResult(runTool("/usr/sbin/diskutil",
                                      ["apfs", "unlockVolume", bsdName, "-nomount", "-stdinpassphrase"],
                                      input: Data(passphrase.utf8), timeout: 30))
    // Never the password: the detail is diskutil's own words or ours.
    Preferences.recordDiagnostic("unlock", result.success
        ? "\(bsdName): unlocked at \(Date())"
        : "\(bsdName): failed at \(Date()): \(result.detail ?? "no reason given")")
    return result
}
