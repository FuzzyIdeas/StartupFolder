//
//  ItemProcess.swift
//  StartupFolder
//

import Foundation
import Lowtech
import System

/// The folder inside the temporary one that holds the output of each launch.
let ITEM_OUTPUT_FOLDER = "startup-folder-output"

/// One queue for all the launches, so that the items still start in the order in which they were launched.
private let launchQueue = DispatchQueue(label: "com.lowtechguys.StartupFolder.launch", qos: .userInitiated)

/// Launch a startup item with its stdout and stderr going to files that outlive the app.
///
/// `shellProc` deletes the output of previous app runs. Startup items can keep running after the
/// app quits or updates, and their output is still shown once the app is launched again.
///
/// The files are created on another thread, because that blocks for as long as the drive doesn't answer.
/// `onExit` gets the exit code. It can be called before this returns, if the process ends right away.
///
/// It runs on the main actor up to the queue, because a hop to another thread would mix up the order of the launches.
@MainActor func launchItemProcess(_ launchPath: String, args: [String], env: [String: String]? = nil, onExit: @escaping @Sendable (Int32) -> Void) async -> Process? {
    await withCheckedContinuation { continuation in
        launchQueue.async {
            continuation.resume(returning: runItemProcess(launchPath, args: args, env: env, onExit: onExit))
        }
    }
}

private func runItemProcess(_ launchPath: String, args: [String], env: [String: String]?, onExit: @escaping @Sendable (Int32) -> Void) -> Process? {
    let outputDir = fm.temporaryDirectory
        .appendingPathComponent(ITEM_OUTPUT_FOLDER, isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let stdoutURL = outputDir.appendingPathComponent("stdout")
    let stderrURL = outputDir.appendingPathComponent("stderr")

    do {
        try fm.createDirectory(at: outputDir, withIntermediateDirectories: true)
        try Data().write(to: stdoutURL)
        try Data().write(to: stderrURL)

        // The child gets its own descriptors, so these can be closed once it is launched.
        let stdout = try FileHandle(forWritingTo: stdoutURL)
        defer { try? stdout.close() }
        let stderr = try FileHandle(forWritingTo: stderrURL)
        defer { try? stderr.close() }

        // The output paths are read back from the environment of processes that are already running.
        var env = env ?? ProcessInfo.processInfo.environment
        env["__swift_stdout"] = stdoutURL.path
        env["__swift_stderr"] = stderrURL.path

        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath)
        process.arguments = args
        process.environment = env
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = stderr
        process.terminationHandler = { onExit($0.terminationStatus) }
        try process.run()
        return process
    } catch {
        log.error("Failed to launch \(launchPath) \(args): \(error)")
        try? fm.removeItem(at: outputDir)
        return nil
    }
}

/// Run a read of the output files on another thread, because it blocks for as long as the drive doesn't answer.
///
/// The queue is a new serial one, because such a queue always gets a thread, even when other reads are blocked.
func readingOutput<T>(_ read: @escaping () -> T) async -> T {
    await withCheckedContinuation { continuation in
        DispatchQueue(label: "com.lowtechguys.StartupFolder.output", qos: .utility).async {
            continuation.resume(returning: read())
        }
    }
}

/// The size of each file in bytes, 0 for a missing one.
///
/// `fileSize()` stops waiting after 5 seconds and leaves its read running, so calling it again would add one more
/// blocked thread each time. This one returns only when the drive answers.
func fileSizes(of paths: [FilePath?]) async -> [Int] {
    await readingOutput {
        paths.map { path in
            guard let path, let attributes = try? fm.attributesOfItem(atPath: path.string) else {
                return 0
            }
            return (attributes[.size] as? Int) ?? 0
        }
    }
}

/// The part of a file after the bytes that were already read, or the whole file if it got shorter meanwhile.
func newOutput(in path: FilePath, after readCount: Int) async -> (start: Int, data: Data) {
    await readingOutput {
        guard let file = try? FileHandle(forReadingFrom: path.url) else {
            return (0, Data())
        }
        defer { try? file.close() }

        let size = (try? file.seekToEnd()) ?? 0
        let start = size < UInt64(readCount) ? 0 : readCount
        try? file.seek(toOffset: UInt64(start))
        return (start, (try? file.readToEnd()) ?? Data())
    }
}
