//
//  ItemProcess.swift
//  StartupFolder
//

import Foundation
import Lowtech

/// Launch a startup item with its stdout and stderr going to files that outlive the app.
///
/// `shellProc` deletes the output of previous app runs. Startup items can keep running after the
/// app quits or updates, and their output is still shown once the app is launched again.
func launchItemProcess(_ launchPath: String, args: [String], env: [String: String]? = nil) -> Process? {
    let outputDir = fm.temporaryDirectory
        .appendingPathComponent("startup-folder-output", isDirectory: true)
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
        try process.run()
        return process
    } catch {
        log.error("Failed to launch \(launchPath) \(args): \(error)")
        try? fm.removeItem(at: outputDir)
        return nil
    }
}
