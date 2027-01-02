//
//  StartupItem.swift
//  StartupFolder
//
//  Created by Alin Panaitiu on 25.01.2025.
//

import Combine
import Defaults
import FaviconFinder
import Foundation
import Lowtech
import SwiftUI
import System
import UniformTypeIdentifiers

extension URL {
    var resolvingAliasOrSymlink: URL {
        (try? URL(resolvingAliasFileAt: self)) ?? resolvingSymlinksInPath()
    }
}

/// StartupManager is main-actor isolated (Defaults 9's @Default wrapper is), and every item
/// method that touches SM or drives the UI runs there anyway.
@Observable @MainActor
class StartupItem: Identifiable, CustomStringConvertible {
    init(file: ItemFile) {
        self.file = file
        url = file.url
        folder = file.folder
        name = file.url.lastPathComponent
        type = file.type
        icon = file.icon
        if type == .shortcut {
            shortcut = findShortcut()
        }
        if type == .link {
            icon = getFavicon(for: file.siteURL) ?? NSImage(named: NSImage.networkName)!
        }
    }

    enum StartupItemType: CaseIterable {
        case app
        case script
        case binary
        case other
        case link
        case shortcut

        var text: String {
            switch self {
            case .app:
                "App"
            case .script:
                "Script"
            case .binary:
                "Binary"
            case .other:
                "Other"
            case .link:
                "Link"
            case .shortcut:
                "Shortcut"
            }
        }
    }

    enum ExecutionStatus: CaseIterable {
        case notStarted
        case running
        case succeeded
        case terminated
        case failed

        var text: String {
            switch self {
            case .notStarted:
                "Not started"
            case .running:
                "Running"
            case .succeeded:
                "Succeeded"
            case .failed:
                "Failed"
            case .terminated:
                "Terminated"
            }
        }

        var color: Color {
            switch self {
            case .notStarted:
                .gray
            case .running:
                .orange
            case .succeeded:
                if #available(macOS 15.0, *) {
                    .green.mix(with: .primary, by: 0.2)
                } else {
                    .green
                }
            case .failed:
                .red
            case .terminated:
                .blue
            }
        }
    }

    /// What was read from the file the last time when the Startup folder was loaded.
    private(set) var file: ItemFile

    var folder: FilePath.ComponentView?

    var stdoutFilePath: FilePath?
    var stderrFilePath: FilePath?

    /// Sizes of the output files in bytes, as of the last `updateOutputSizes()`.
    var stdoutSize = 0
    var stderrSize = 0

    var name: String
    var type: StartupItemType
    var exitCode: Int32?
    var startTime: Date?
    var endTime: Date?
    var isTrashed = false
    var shortcut: Shortcut?
    var isTerminating = false
    var icon: NSImage?

    /// Whether the app launched `runningProcess` before it was reopened.
    @ObservationIgnored var isLaunchedByApp = false

    var launching = false

    @ObservationIgnored lazy var path: String = url.path
    @ObservationIgnored lazy var ext: String = url.pathExtension
    @ObservationIgnored lazy var id = "\(path)-\(type)"
    @ObservationIgnored var appTerminatedObserver: AnyCancellable?

    var ignoreKeepAlive: ExpiringBool = false

    /// The process of an item that was already running when it was found, since the app has no `process` for it.
    var runningProcess: ProcessID? {
        didSet {
            guard runningProcess != oldValue else {
                return
            }
            exitWatcher?.cancel()
            exitWatcher = runningProcess.map(watchExit)
        }
    }

    var bundleIdentifier: String? {
        file.bundleIdentifier
    }

    var siteURL: URL? {
        file.siteURL
    }

    var url: URL {
        didSet {
            path = url.path
            ext = url.pathExtension
            id = "\(path)-\(type)"
        }
    }

    var status: ExecutionStatus = .notStarted {
        didSet {
            guard !ignoreKeepAlive.value, !isStopped, canBeKeptAlive else {
                return
            }
            if status == .failed, (Defaults[.keepAliveMode][bundleIdentifier ?? path] ?? .onFail) != .onSuccess {
                handleKeepAlive()
            }
            if status == .succeeded, (Defaults[.keepAliveMode][bundleIdentifier ?? path] ?? .onFail) != .onFail {
                handleKeepAlive()
            }
            if status == .terminated, oldValue == .running, type == .app {
                handleKeepAlive()
            }
        }
    }
    var canBeKeptAlive: Bool {
        type == .app || type == .binary || type == .script
    }

    var description: String {
        "\(name) - \(type.text) - \(status.text)"
    }

    var launched: Bool {
        status != .notStarted
    }

    var isNetLink: Bool {
        type == .link && (siteURL?.scheme?.starts(with: "http") ?? false)
    }

    var process: Process? {
        didSet {
            stdoutFilePath = process?.stdoutFilePath?.filePath
            stderrFilePath = process?.stderrFilePath?.filePath
        }
    }

    var shouldShowExtension: Bool {
        switch type {
        case .app, .link, .shortcut:
            false
        default:
            true
        }
    }

    var isRunning: Bool {
        status == .running
    }

    var canTerminate: Bool {
        status == .running && (app.map { !$0.isTerminated } ?? process?.isRunning ?? (runningProcess != nil))
    }

    var app: NSRunningApplication? {
        willSet {
            appTerminatedObserver?.cancel()
            appTerminatedObserver = nil
        }
        didSet {
            appTerminatedObserver = app?.publisher(for: \.isTerminated)
                .drop(while: { terminated in !terminated })
                .sink { [weak self] _ in
                    self?.appTerminatedObserver?.cancel()
                    self?.appTerminatedObserver = nil
                    self?.setAppTerminated()
                }
        }
    }

    /// Use what was read from the file when the Startup folder was loaded again.
    func update(from file: ItemFile) {
        self.file = file
        name = file.url.lastPathComponent
        type = file.type
        folder = file.folder
    }

    func setAppTerminated() {
        if status != .terminated {
            status = .terminated
            endTime = Date()
        }
        app = nil
    }

    func hasRunningApp() -> Bool {
        getRunningApp() != nil
    }
    func getRunningApp() -> NSRunningApplication? {
        guard let bundleID = bundleIdentifier else {
            return nil
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    }

    /// Track an app that was found running.
    func trackApp(_ runningApp: NSRunningApplication) {
        startTime = runningApp.launchDate
        app = runningApp
        status = .running
    }

    /// Track a process that was found running. The one that this app launched is tracked already, for as long as it runs.
    func trackProcess(_ found: ProcessID, launched: LaunchedProcess?) {
        guard process?.isRunning != true, launchTask == nil else {
            return
        }

        let endedProcess = process
        if endedProcess == nil {
            status = .running
            guard runningProcess != found else {
                return
            }
            runningProcess = found
            isLaunchedByApp = launched?.process == found
            startTime = found.startDate
        }

        Task {
            let output = await usingFiles { outputFiles(of: found, launched: launched) }
            guard process === endedProcess, launchTask == nil else {
                return
            }

            if endedProcess != nil {
                // The launched process ended, but a part of it can still run in the background, with the same output files.
                guard output != nil else {
                    return
                }
                process = nil
                runningProcess = found
                startTime = found.startDate
                endTime = nil
                status = .running
            }
            guard runningProcess == found else {
                return
            }
            isLaunchedByApp = output != nil
            stdoutFilePath = output?.stdout
            stderrFilePath = output?.stderr
            updateOutputSizes()
        }
    }

    /// Show that the process that was found running has ended, and start the item again if it's always kept alive.
    ///
    /// Only the parent of a process gets its exit code, so the app can't tell whether this one failed, and the
    /// other modes of keep alive depend on that.
    func runningProcessExited(_ exited: ProcessID) {
        guard runningProcess == exited else {
            return
        }
        let isKeptAlive = isLaunchedByApp && !isStopped && canBeKeptAlive && Defaults[.keepAliveMode][path] == .always

        runningProcess = nil
        endTime = Date()
        status = .terminated
        if isKeptAlive {
            handleKeepAlive(unlessRunning: true)
        }
    }

    /// Read the sizes of the output files on another thread, because the read blocks for as long as the drive doesn't answer.
    ///
    /// Only one read runs at a time for each item. A call during a read makes it run once more at the end, so that the
    /// last output of an item that just finished is still counted.
    func updateOutputSizes() {
        guard !isReadingOutputSizes else {
            shouldReadOutputSizesAgain = true
            return
        }
        isReadingOutputSizes = true

        Task {
            repeat {
                shouldReadOutputSizesAgain = false
                let (stdoutPath, stderrPath) = (stdoutFilePath, stderrFilePath)
                let sizes = await fileSizes(of: [stdoutPath, stderrPath])

                // The item can get new output files during the read, and an equal value would still redraw its row.
                if stdoutPath == stdoutFilePath, stdoutSize != sizes[0] {
                    stdoutSize = sizes[0]
                }
                if stderrPath == stderrFilePath, stderrSize != sizes[1] {
                    stderrSize = sizes[1]
                }
            } while shouldReadOutputSizesAgain
            isReadingOutputSizes = false
        }
    }

    func trash() {
        let (url, id) = (url, id)
        Task {
            let trashURL = await usingFiles { () -> URL? in
                var trashURL: NSURL?
                do {
                    try FileManager.default.trashItem(at: url, resultingItemURL: &trashURL)
                } catch {
                    log.error("Failed to trash \(url): \(error)")
                }
                return trashURL as URL?
            }
            guard let trashURL else {
                return
            }

            keepAliveTask?.cancel()
            SM.startupItems.removeAll { $0.id == id }
            self.url = trashURL
            isTrashed = true
            SM.recentlyDeletedStartupItems = SM.recentlyDeletedStartupItems.without(id: id) + [self]
            SM.loadStartupItems()
        }
    }

    func putBack() {
        guard isTrashed else {
            return
        }

        let (url, id, name, startupFolder) = (url, id, name, SM.startupFolderPath)
        let subfolder = folder.map { startupFolder.appendingPathComponent($0.string, isDirectory: true) }
        Task {
            let restoredURL = await usingFiles { () -> URL? in
                let folder = subfolder.flatMap { $0.isDir() ? $0 : nil } ?? startupFolder
                let restoredURL = folder.appendingPathComponent(name)
                do {
                    try FileManager.default.moveItem(at: url, to: restoredURL)
                } catch {
                    log.error("Failed to put back \(url): \(error)")
                    return nil
                }
                return restoredURL
            }
            guard let restoredURL else {
                return
            }

            SM.recentlyDeletedStartupItems.removeAll { $0.id == id }
            self.url = restoredURL
            isTrashed = false
            SM.startupItems = SM.startupItems.filter { $0.url != restoredURL } + [self]
            SM.loadStartupItems()
        }
    }

    func launch() {
        guard !isRunning, !isTerminating, launchTask == nil else {
            return
        }

        keepAliveTask?.cancel()
        endTime = nil
        if type == .app {
            status = .running
        }

        launchTask = Task {
            // A launch takes a few milliseconds, so its progress is shown only when the drive is slow to answer.
            let progress = Task {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
                launching = true
            }
            switch type {
            case .app:
                await launchApp()
            case .script, .binary, .shortcut:
                await launchExecutable()
            case .link, .other:
                await launchWithWorkspace()
            }
            progress.cancel()
            launching = false
            launchTask = nil
        }
    }

    func stop() async -> Bool {
        keepAliveTask?.cancel()
        if let launchTask {
            // There is no process to stop until the launch is done, which can take long when the drive doesn't answer.
            await launchTask.value
            guard !Task.isCancelled else {
                return false
            }
        }
        guard canTerminate else {
            status = .notStarted
            return true
        }
        return await terminate()
    }

    func terminate() async -> Bool {
        guard !isTerminating else {
            return false
        }

        isTerminating = true
        defer { isTerminating = false }

        ignoreKeepAlive.set(true, expireAfter: 7)

        requestQuit()

        if await (waitUntilTerminated(for: 3)) {
            withoutKeepAlive {
                status = .terminated
            }
            return true
        }
        return false
    }

    func withoutKeepAlive(action: () -> Void) {
        ignoreKeepAlive.set(true, expireAfter: nil)
        action()
        ignoreKeepAlive.set(false, expireAfter: nil)
    }

    func restart() async -> Bool {
        guard !isTerminating else {
            return false
        }

        isTerminating = true
        defer { isTerminating = false }

        ignoreKeepAlive.set(true, expireAfter: 7)

        requestQuit()

        if await !waitUntilTerminated(for: 3) {
            forceTerminate()
            if await !waitUntilTerminated(for: 3) {
                return false
            }
        }
        isTerminating = false
        status = .notStarted
        launch()
        return true
    }

    func waitUntilTerminated(for timeout: TimeInterval) async -> Bool {
        let isRunning: () -> Bool = {
            if let process = self.process {
                process.isRunning
            } else if let app = self.app {
                !app.isTerminated
            } else if let runningProcess = self.runningProcess {
                runningProcess.isRunning
            } else {
                false
            }
        }

        for _ in 0 ..< Int(timeout * 10) {
            if isRunning() {
                try? await Task.sleep(nanoseconds: 100_000_000) // 0.1 seconds
            } else {
                return true
            }
        }
        return false
    }

    func forceTerminate() {
        withoutKeepAlive {
            if let app {
                app.forceTerminate()
                status = .terminated
            } else if let process {
                isStopped = true
                let pid = process.processIdentifier
                kill(pid, SIGKILL)
                status = .terminated
            } else if let runningProcess {
                isStopped = true
                runningProcess.send(signal: SIGKILL)
                status = .terminated
            }
        }
        isTerminating = false
    }

    /// Ask the process of the item to quit if this app launched it, now or before it was reopened.
    func terminateLaunchedProcess() {
        if let process {
            isStopped = true
            process.terminate()
        } else if isLaunchedByApp {
            isStopped = true
            runningProcess?.send(signal: SIGTERM)
        }
    }

    /// The launch that still waits for the drive.
    @ObservationIgnored private var launchTask: Task<Void, Never>?

    /// Waits a few seconds, then starts the item again.
    @ObservationIgnored private var keepAliveTask: Task<Void, Never>?

    /// Whether the app asked the process of the item to quit. That one is never brought back by keep alive, no matter
    /// how long it takes to quit.
    @ObservationIgnored private var isStopped = false

    @ObservationIgnored private var exitWatcher: DispatchSourceProcess?

    @ObservationIgnored private var isReadingOutputSizes = false
    @ObservationIgnored private var shouldReadOutputSizesAgain = false

    private var terminationTimestamps: [Date] = []

    /// Ask the item to quit, as an app, as a process that this app launched, or as one that was already running.
    private func requestQuit() {
        if let app {
            app.terminate()
        } else if let process {
            isStopped = true
            process.terminate()
        } else if let runningProcess {
            isStopped = true
            runningProcess.send(signal: SIGTERM)
        }
    }

    /// Get told when a process that isn't a child of this app ends.
    private func watchExit(of process: ProcessID) -> DispatchSourceProcess {
        let watcher = DispatchSource.makeProcessSource(identifier: process.pid, eventMask: .exit, queue: .main)
        watcher.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.runningProcessExited(process)
            }
        }
        watcher.activate()
        return watcher
    }

    /// Start the item again after a few seconds, if keep alive is on.
    ///
    /// With `unlessRunning`, another process that runs the item is tracked instead, such as a part of the script that
    /// continues in the background.
    private func handleKeepAlive(unlessRunning: Bool = false) {
        terminationTimestamps.append(Date())
        terminationTimestamps = terminationTimestamps.filter { $0.timeIntervalSinceNow > -30 }

        if terminationTimestamps.count > 5 {
            log.error("Crash loop detected for \(name). Not restarting.")
            return
        }

        let url = url
        keepAliveTask?.cancel()
        keepAliveTask = Task { [weak self] in
            let exists = await usingFiles { FileManager.default.fileExists(atPath: url.path) && !url.isBrokenLink }
            guard let self, !Task.isCancelled else {
                return
            }
            guard exists else {
                log.error("File does not exist: \(url)")
                SM.startupItems.removeAll { $0.id == id }
                return
            }

            guard Defaults[.keepAlive][bundleIdentifier ?? path] == true else {
                return
            }
            log.info("Restarting \(name) in 3 seconds due to keep alive setting.")
            try? await Task.sleep(for: .seconds(3))

            if unlessRunning, !Task.isCancelled {
                let (file, launched) = (file, Defaults[.launchedProcesses][path])
                if let found = await usingFiles({ StartupFolder.runningProcess(of: file, launched: launched, in: RunningProcess.all()) }) {
                    guard !Task.isCancelled else {
                        return
                    }
                    trackProcess(found, launched: launched)
                    return
                }
            }
            guard !Task.isCancelled else {
                return
            }
            launch()
        }
    }

    private func launchApp() async {
        let config = NSWorkspace.OpenConfiguration()
        if let id = bundleIdentifier {
            config.activates = Defaults[.hideAppOnLaunch][id] != true
            config.hides = Defaults[.hideAppOnLaunch][id] == true
        }

        log.info("Launching app \(path) with config \(config)")
        let url = url
        let isLaunched = await onLaunchQueue {
            guard !self.isMissingTarget(of: url) else {
                return false
            }
            NSWorkspace.shared.openApplication(at: url, configuration: config) { app, error in
                mainAsync {
                    self.appLaunched(app, error: error)
                }
            }
            return true
        }
        if !isLaunched {
            status = .failed
        }
    }

    private func appLaunched(_ launchedApp: NSRunningApplication?, error: Error?) {
        if let error {
            status = .failed
            log.error("Failed to open app \(url): \(error)")
            return
        }
        guard let launchedApp else {
            status = .failed
            return
        }

        status = launchedApp.isTerminated ? .succeeded : .running
        startTime = launchedApp.launchDate
        endTime = launchedApp.isTerminated ? Date() : nil
        app = launchedApp

        guard let bundleIdentifier else {
            log.warning("No bundle ID for \(path), cannot hide app")
            return
        }
        if Defaults[.hideAppOnLaunch][bundleIdentifier] == true, launchedApp.activationPolicy == .regular {
            launchedApp.hide()
            mainAsyncAfter(1) { launchedApp.hide() }
            mainAsyncAfter(2) { launchedApp.hide() }
            mainAsyncAfter(3) { launchedApp.hide() }
        }
    }

    private func launchExecutable() async {
        if type == .shortcut, shortcut == nil {
            log.error("Failed to extract shortcut from \(url)")
            return
        }

        // The stream keeps the exit code of a process that ends before it is assigned below.
        let (exitCodes, exit) = AsyncStream.makeStream(of: Int32.self)
        let (url, path, ext, type, shortcut, shellEnv) = (url, path, ext, type, shortcut, SM.shellEnv)

        let launch = await onLaunchQueue { () -> (process: Process, launched: LaunchedProcess?)? in
            let onExit: @Sendable (Int32) -> Void = { code in
                exit.yield(code)
                exit.finish()
            }
            guard !self.isMissingTarget(of: url) else {
                return nil
            }
            if let shortcut {
                return launchItemProcess("/usr/bin/shortcuts", args: ["run", shortcut.identifier ?! shortcut.name], onExit: onExit)
            }
            if type == .script, !url.isExecutable(), let scriptRunner = ScriptRunner(fromExtension: ext) {
                return launchItemProcess(scriptRunner.path, args: [path], env: shellEnv, onExit: onExit)
            }
            return launchItemProcess(path, args: [], env: shellEnv, onExit: onExit)
        }

        process = launch?.process
        runningProcess = nil
        // A restart also turns keep alive off for a few seconds, but the new process can already fail in that time.
        ignoreKeepAlive.set(false, expireAfter: nil)
        isStopped = false
        guard let launchedProcess = launch?.process else {
            status = .failed
            log.error("Failed to launch process for \(url)")
            return
        }

        Defaults[.launchedProcesses][path] = launch?.launched
        status = .running
        startTime = Date()
        // The previous process can report its exit during the launch.
        endTime = nil

        Task { [weak self] in
            for await code in exitCodes {
                self?.processExited(launchedProcess, code: code)
            }
        }
    }

    /// Whether the item is a symlink or an alias to a file that doesn't exist.
    private nonisolated func isMissingTarget(of url: URL) -> Bool {
        guard url.isBrokenLink else {
            return false
        }
        log.error("Cannot launch \(url.lastPathComponent): symlink target does not exist at \(url.resolvingAliasOrSymlink.path)")
        return true
    }

    private func processExited(_ exited: Process, code: Int32) {
        guard process === exited else {
            return
        }
        exitCode = code
        endTime = Date()
        if status != .terminated, !isTerminating {
            status = code == 0 ? .succeeded : .failed
        }
    }

    private func launchWithWorkspace() async {
        let (url, siteURL) = (url, siteURL)
        let isOpened = await onLaunchQueue {
            !self.isMissingTarget(of: url) && NSWorkspace.shared.open(siteURL ?? url)
        }
        status = isOpened ? .succeeded : .failed
    }

    private func findShortcut() -> Shortcut {
        let name = file.shortcutName
        guard let identifier = file.shortcutIdentifier, !identifier.isEmpty else {
            return SHM.shortcuts.first { $0.name == name } ?? Shortcut(name: name, identifier: "")
        }
        return SHM.shortcuts.first { $0.identifier == identifier } ?? Shortcut(name: name, identifier: identifier)
    }

    private func getFavicon(for url: URL?) -> NSImage? {
        guard let url else {
            return nil
        }
        if let image = FAVICON_CACHE.object(forKey: url as NSURL) {
            return image
        }

        guard url.scheme?.starts(with: "http") ?? false else {
            if let appURL = LSCopyDefaultApplicationURLForURL(url as CFURL, .all, nil)?.takeRetainedValue() as URL? {
                let appIcon = NSWorkspace.shared.icon(forFile: appURL.path)
                FAVICON_CACHE.setObject(appIcon, forKey: url as NSURL)
                return appIcon
            }
            return nil
        }

        Task { [weak self] in
            if let image = await downloadFavicon(for: url) {
                mainAsync {
                    FAVICON_CACHE.setObject(image, forKey: url as NSURL)
                    self?.icon = image
                }
            }

        }
        return nil
    }

}

let SHORTCUT_ICON = NSWorkspace.shared.icon(forFile: "/System/Applications/Shortcuts.app")
let FAVICON_CACHE_DIR = FilePath.dir(
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        .first?
        .appendingPathComponent("startup-folder-favicons")
        .filePath ?? "/tmp/startup-folder-favicons".filePath!
)
let FAVICON_CACHE = NSCache<NSURL, NSImage>()

func downloadFavicon(for url: URL) async -> NSImage? {
    guard let domain = url.host else {
        return nil
    }

    let cacheFilePath = FAVICON_CACHE_DIR / "\(domain.safeFilename).png"
    if cacheFilePath.exists, let image = NSImage(contentsOf: cacheFilePath.url) {
        return image
    }

    do {
        let favicon = try await FaviconFinder(url: url)
            .fetchFaviconURLs()
            .download()
            .smallest()

        guard let image = favicon.image?.image else {
            log.error("Failed to retrieve favicon for \(url)")
            return nil
        }

        if let tiff = image.tiffRepresentation, let tiffData = NSBitmapImageRep(data: tiff),
           let imageData = tiffData.representation(using: .png, properties: [:])
        {
            try imageData.write(to: cacheFilePath.url)
        } else {
            log.error("Failed to save favicon for \(url)")
        }

        return image
    } catch {
        log.error("Failed to retrieve or save favicon with error: \(String(describing: error))")
        return nil
    }
}
