// Tools.swift: every external tool DrivePark runs, run the same way.
//
// Observed on the TerraMaster DAS on 2026-08-31: the bridge stopped answering
// `diskutil info` on all three bays while `diskutil list` and `df` kept
// working. Every caller blocked in read() forever. A tool whose whole promise
// is telling the truth about stuck drives must not itself hang on one, so
// every child process gets a timeout and both of its pipes drained. Reading
// stdout while leaving stderr undrained deadlocks as soon as a command is
// verbose enough to fill that buffer.

import Foundation

/// What came back from running a tool.
enum ToolRun {
    case finished(status: Int32, output: Data)
    case timedOut
    case couldNotLaunch(String)
}

func runTool(_ executable: String, _ args: [String], timeout: TimeInterval) -> ToolRun {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    do { try process.run() } catch { return .couldNotLaunch(error.localizedDescription) }

    let readers = DispatchQueue(label: "drivepark.tool.read", attributes: .concurrent)
    let group = DispatchGroup()
    let box = DataBox()
    readers.async(group: group) {
        box.set(out.fileHandleForReading.readDataToEndOfFile())
    }
    readers.async(group: group) {
        _ = err.fileHandleForReading.readDataToEndOfFile()
    }

    if group.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        if group.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
            // A process blocked in the kernel on an unresponsive USB bridge
            // does not always answer SIGTERM.
            kill(process.processIdentifier, SIGKILL)
        }
        return .timedOut
    }

    process.waitUntilExit()
    return .finished(status: process.terminationStatus, output: box.get())
}

/// What came back from a tool that was handed something on standard input.
enum ToolTextRun {
    /// Everything it printed, standard output then standard error.
    case finished(status: Int32, text: String)
    case timedOut
    case couldNotLaunch(String)
}

/// Runs a tool that reads a secret on standard input, under the same rules
/// as every other tool here: a timeout, and both pipes drained. The input is
/// written and the pipe closed before anything is read, so a tool waiting
/// for end-of-file gets it. Nothing about the input is kept or logged.
func runTool(_ executable: String, _ args: [String], input: Data,
             timeout: TimeInterval) -> ToolTextRun {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = args
    let stdin = Pipe()
    let out = Pipe()
    let err = Pipe()
    process.standardInput = stdin
    process.standardOutput = out
    process.standardError = err
    do { try process.run() } catch { return .couldNotLaunch(error.localizedDescription) }

    let readers = DispatchQueue(label: "drivepark.tool.read", attributes: .concurrent)
    let group = DispatchGroup()
    let outBox = DataBox()
    let errBox = DataBox()
    readers.async(group: group) { outBox.set(out.fileHandleForReading.readDataToEndOfFile()) }
    readers.async(group: group) { errBox.set(err.fileHandleForReading.readDataToEndOfFile()) }
    // A tool that exits before reading leaves a closed pipe behind, and a
    // write to one raises SIGPIPE, which would take the whole app down.
    // F_SETNOSIGPIPE turns that into a failed write, which is the tool's
    // answer and not ours, hence try?.
    _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
    try? stdin.fileHandleForWriting.write(contentsOf: input)
    try? stdin.fileHandleForWriting.close()

    if group.wait(timeout: .now() + timeout) == .timedOut {
        process.terminate()
        if group.wait(timeout: .now() + 2) == .timedOut, process.isRunning {
            kill(process.processIdentifier, SIGKILL)
        }
        return .timedOut
    }
    process.waitUntilExit()
    let text = [outBox.get(), errBox.get()]
        .compactMap { String(data: $0, encoding: .utf8) }
        .joined(separator: "\n")
    return .finished(status: process.terminationStatus, text: text)
}

/// A plist, or the reason there is none, in words a person can act on.
///
/// The reason matters. "Nothing came back" and "nothing is there" read the
/// same once they are both an empty array, and on 2026-10-05 the audit traced
/// exactly that confusion to a park reported as safe while three volumes were
/// still mounted.
enum PlistRead {
    case plist([String: Any])
    case failed(reason: String, timedOut: Bool)

    var plist: [String: Any]? {
        if case .plist(let value) = self { return value }
        return nil
    }
}

func readPlist(_ executable: String, _ args: [String],
               timeout: TimeInterval = 10) -> PlistRead {
    let command = ([URL(fileURLWithPath: executable).lastPathComponent] + args)
        .joined(separator: " ")
    switch runTool(executable, args, timeout: timeout) {
    case .couldNotLaunch(let why):
        return .failed(reason: "\(command) could not start: \(why)", timedOut: false)
    case .timedOut:
        return .failed(reason: "\(command) did not answer in \(Int(timeout))s", timedOut: true)
    case .finished(let status, let data):
        guard status == 0 else {
            return .failed(reason: "\(command) exited with status \(status)", timedOut: false)
        }
        guard let plist = (try? PropertyListSerialization.propertyList(
            from: data, options: [], format: nil)) as? [String: Any] else {
            return .failed(reason: "\(command) answered with something that is not a plist",
                           timedOut: false)
        }
        return .plist(plist)
    }
}

/// For callers that can only use a plist and have their own fallback.
func runPlistTool(_ executable: String, _ args: [String],
                  timeout: TimeInterval = 10) -> [String: Any]? {
    readPlist(executable, args, timeout: timeout).plist
}

func diskutil(_ args: [String], timeout: TimeInterval = 10) -> PlistRead {
    readPlist("/usr/sbin/diskutil", args, timeout: timeout)
}

private final class DataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ value: Data) { lock.lock(); data = value; lock.unlock() }
    func get() -> Data { lock.lock(); defer { lock.unlock() }; return data }
}
