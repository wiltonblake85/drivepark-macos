// PasswordPrompt.swift: the password of an encrypted drive, typed once.
//
// An encrypted volume locks when it unmounts, and nothing mounts it again
// without its password (VolumeLock.swift). Only ever shown to a person who
// just asked for something: Mount from the menu, or Set Password. A mount
// DrivePark starts by itself never puts this in front of anyone; it says
// what it needs and waits to be asked.

import AppKit

enum PasswordPrompt {
    enum Reason {
        /// A mount was asked for and the drive is locked.
        case locked
        /// macOS refused the password DrivePark had, or the one just typed.
        case refused
        /// Asked for from the menu, ahead of any mount.
        case settingUp
    }

    /// - Returns: the password typed, or nil when cancelled or left empty.
    ///   Never trimmed: a space can be part of a password.
    static func ask(volume: String, reason: Reason) -> String? {
        let alert = NSAlert()
        switch reason {
        case .locked:
            alert.messageText = "\(volume) is locked"
            alert.informativeText = "It is encrypted, so it locks whenever it is unmounted. "
        case .refused:
            alert.messageText = "That password did not unlock \(volume)"
            alert.informativeText = "macOS refused it. "
        case .settingUp:
            alert.messageText = "Password for \(volume)"
            alert.informativeText = "It is encrypted, so it locks whenever it is unmounted, and DrivePark "
                + "needs its password to mount it again. "
        }
        alert.informativeText += "Type the disk's password once. It is kept in your login keychain "
            + "and goes only to macOS's own unlock, on this Mac."

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Disk password"
        alert.accessoryView = field
        alert.addButton(withTitle: reason == .settingUp ? "Save" : "Unlock and Mount")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let typed = field.stringValue
        return typed.isEmpty ? nil : typed
    }
}
