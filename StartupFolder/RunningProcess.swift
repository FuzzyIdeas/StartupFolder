//
//  RunningProcess.swift
//  StartupFolder
//

import Defaults
import Foundation
import Lowtech
import System

/// A process, told apart by its start time from a later one that macOS gives the same pid.
struct ProcessID: Codable, Hashable {
    /// Nil when no process has this pid.
    init?(pid: Int32) {
        guard let info = Self.info(ofPid: pid) else {
            return nil
        }
        self.init(info)
    }

    fileprivate init(_ info: proc_bsdinfo) {
        pid = Int32(info.pbi_pid)
        startMicroseconds = info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    let pid: Int32
    let startMicroseconds: UInt64

    var startDate: Date {
        Date(timeIntervalSince1970: Double(startMicroseconds) / 1_000_000)
    }

    var isRunning: Bool {
        ProcessID(pid: pid) == self
    }

    /// Send a signal, unless the process ended and its pid can belong to another program.
    func send(signal: Int32) {
        guard isRunning else {
            return
        }
        kill(pid, signal)
    }

    fileprivate static func info(ofPid pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? info : nil
    }
}

/// The last process that the app launched for an item, kept in the settings to find it again after the app is reopened.
struct LaunchedProcess: Codable, Defaults.Serializable {
    let process: ProcessID
    let outputDir: String
}

/// A running process of this user, with its command line.
struct RunningProcess {
    private init?(pid: Int32) {
        guard let info = ProcessID.info(ofPid: pid) else {
            return nil
        }
        id = ProcessID(info)
        parentPid = Int32(info.pbi_ppid)
        arguments = commandLine(ofPid: pid)
    }

    let id: ProcessID
    let parentPid: Int32
    let arguments: [String]

    static func all() -> [RunningProcess] {
        let size = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard size > 0 else {
            return []
        }
        // Some room for the processes that start between the two calls.
        var pids = [Int32](repeating: 0, count: Int(size) / MemoryLayout<Int32>.size + 64)
        let filled = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, Int32(pids.count * MemoryLayout<Int32>.size))
        return pids.prefix(Int(max(filled, 0)) / MemoryLayout<Int32>.size).filter { $0 > 0 }.compactMap(RunningProcess.init(pid:))
    }

    /// Whether this process runs the item, with the same command line that the app launches it with.
    ///
    /// Having the path of the item in the command line is not enough. An editor with the script open has it too, and
    /// quitting that one would lose unsaved work.
    func runs(_ file: ItemFile) -> Bool {
        if file.type == .shortcut {
            return arguments.count > 2 && commandName(arguments[0]) == "shortcuts" && arguments[1] == "run" && file.shortcutNames.contains(arguments[2])
        }

        guard let pathIndex = arguments.firstIndex(where: { $0 == file.url.path || $0 == file.target.path }) else {
            return false
        }
        let interpreter = arguments[..<pathIndex]
        let isSameInterpreter = interpreter.isEmpty || file.interpreters.contains { isSameCommand($0, interpreter) }

        // The app launches items without arguments. A process that has some is another use of the same file, unless it
        // writes to the output files of the app, like the background part that a program starts before it exits.
        return isSameInterpreter && (pathIndex == arguments.count - 1 || openOutputDir(ofPid: id.pid) != nil)
    }
}

/// The process that runs an item: the one that the app launched, or else the newest one with the same command line.
///
/// The subshells of a script have its command line too, and they are newer than the script. The script is the
/// one that has to be stopped, so this looks for the first parent in the chain that still matches.
func runningProcess(of file: ItemFile, launched: LaunchedProcess?, in processes: [RunningProcess]) -> ProcessID? {
    if let launched, processes.contains(where: { $0.id == launched.process }) {
        return launched.process
    }

    let matches = processes.filter { $0.runs(file) }
    guard var process = matches.max(by: { $0.id.startMicroseconds < $1.id.startMicroseconds }) else {
        return nil
    }
    while let parent = matches.first(where: { $0.id.pid == process.parentPid }) {
        process = parent
    }
    return process.id
}

/// The name of a program without its version, since python3 runs as Python and perl can run as perl5.34.
private func commandName(_ path: String) -> String {
    let name = (path as NSString).lastPathComponent.lowercased()
    let base = name.prefix(upTo: name.lastIndex { !$0.isNumber && $0 != "." }.map { name.index(after: $0) } ?? name.endIndex)
    return String(base)
}

private func isSameCommand(_ command: [String], _ arguments: ArraySlice<String>) -> Bool {
    guard let program = command.first, let otherProgram = arguments.first else {
        return false
    }
    return commandName(program) == commandName(otherProgram) && command.dropFirst().elementsEqual(arguments.dropFirst())
}

/// The arguments of a process, with the name of the program first.
private func commandLine(ofPid pid: Int32) -> [String] {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
    var size = 0
    guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
        return []
    }
    var buffer = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
        return []
    }

    // The count of the arguments, the path of the executable padded with zeros, the arguments, then the environment.
    let count = Int(buffer.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
    return buffer[MemoryLayout<Int32>.size ..< size]
        .drop { $0 != 0 }
        .drop { $0 == 0 }
        .split(separator: 0, maxSplits: max(count, 0), omittingEmptySubsequences: false)
        .prefix(count)
        .map { String(decoding: $0, as: UTF8.self) }
}

/// The folder with the output files of the app that a process has open as its stdout or stderr.
func openOutputDir(ofPid pid: Int32) -> FilePath? {
    [STDOUT_FILENO, STDERR_FILENO]
        .compactMap { openFile(ofPid: pid, descriptor: $0)?.removingLastComponent() }
        .first { $0.removingLastComponent().lastComponent?.string == ITEM_OUTPUT_FOLDER }
}

private func openFile(ofPid pid: Int32, descriptor: Int32) -> FilePath? {
    var info = vnode_fdinfowithpath()
    let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
    guard proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, &info, size) == size else {
        return nil
    }
    return withUnsafeBytes(of: &info.pvip.vip_path) { bytes in
        bytes.baseAddress.map { FilePath(platformString: $0.assumingMemoryBound(to: CInterop.PlatformChar.self)) }
    }
}

/// The output files of a process that the app launched before it was reopened, or nil when something else launched it.
///
/// The process has these files open, unless the script redirected both outputs.
func outputFiles(of process: ProcessID, launched: LaunchedProcess?) -> (stdout: FilePath?, stderr: FilePath?)? {
    let launchedDir = launched?.process == process ? launched?.outputDir.filePath : nil
    guard let outputDir = launchedDir ?? openOutputDir(ofPid: process.pid) else {
        return nil
    }
    return (
        outputDir.appending("stdout").string.existingFilePath,
        outputDir.appending("stderr").string.existingFilePath
    )
}
