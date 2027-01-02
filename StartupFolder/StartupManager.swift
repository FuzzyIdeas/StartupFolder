//
//  StartupManager.swift
//  StartupFolder
//
//  Created by Alin Panaitiu on 25.01.2025.
//

import Defaults
import Foundation
import Lowtech
import SwiftUI
import System

extension FilePath.ComponentView: @retroactive Comparable {
    public static func < (lhs: FilePath.ComponentView, rhs: FilePath.ComponentView) -> Bool {
        lhs.string.lowercased() < rhs.string.lowercased()
    }
}

extension StartupItem: Comparable, Equatable {
    public static func < (lhs: StartupItem, rhs: StartupItem) -> Bool {
        lhs.name.lowercased() < rhs.name.lowercased()
    }

    public static func == (lhs: StartupItem, rhs: StartupItem) -> Bool {
        lhs.url == rhs.url
    }
}

@Observable
class StartupManager {
    init() {
        startProcessCheckTimer()
        asyncNow {
            self.loadShellEnv()
        }
    }

    var windowClosed = false
    var recentlyDeletedStartupItems: [StartupItem] = []
    var appItems: [StartupItem] = []
    var scriptItems: [StartupItem] = []
    var binaryItems: [StartupItem] = []
    var linkItems: [StartupItem] = []
    var otherItems: [StartupItem] = []
    var shortcutItems: [StartupItem] = []

    @ObservationIgnored @Default(.startupFolderPath) var startupFolderPath
    var folders: [FilePath.ComponentView] = []

    var launchInProgress = false
    var stopInProgress = false

    var allLaunched = false

    /// Whether the items were read at least once.
    var isLoaded = false
    /// Whether the drive is slow to answer while the items are read.
    var isSlowToLoad = false

    var launchWorkItems: [DispatchWorkItem] = []
    var stopTask: Task<Void, Never>?

    var processCheckTimer: Timer?

    @ObservationIgnored var shellEnv: [String: String]? = nil

    var startupItems: [StartupItem] = [] {
        didSet {
            categorize()
        }
    }

    var filteredStartupItems: [StartupItem]? {
        didSet {
            categorize()
        }
    }

    func categorize() {
        folders = startupItems
            .compactMap(\.folder)
            .uniqued
            .sorted()

        let itemsToCategorize = filteredStartupItems ?? startupItems
        appItems = itemsToCategorize.filter { $0.type == .app }.sorted()
        scriptItems = itemsToCategorize.filter { $0.type == .script }.sorted()
        binaryItems = itemsToCategorize.filter { $0.type == .binary }.sorted()
        linkItems = itemsToCategorize.filter { $0.type == .link }.sorted()
        otherItems = itemsToCategorize.filter { $0.type == .other }.sorted()
        shortcutItems = itemsToCategorize.filter { $0.type == .shortcut }.sorted()
        allLaunched = itemsToCategorize.allSatisfy(\.launched)
    }

    func cleanup() {
        let onCleanup = Defaults[.onCleanup]

        if onCleanup.contains(.quitApps) {
            for item in startupItems where item.app != nil {
                item.app?.terminate()
            }
        }

        if onCleanup.contains(.terminateProcesses) {
            for item in startupItems where item.process != nil && item.type != .shortcut {
                item.process?.terminate()
            }
        }

        if onCleanup.contains(.stopShortcuts) {
            for item in startupItems where item.type == .shortcut {
                item.process?.terminate()
            }
        }

    }

    /// Load the items and watch for changes, for the first time or after another folder is chosen.
    func openStartupFolder() {
        let folder = startupFolderPath
        loadStartupItems()
        Task {
            await usingFiles { self.createStartupFolder(at: folder) }
            watchStartupFolder()
        }
    }

    /// Read the items from the Startup folder on another thread, because a read blocks for as long as the drive doesn't answer.
    ///
    /// Only one read runs at a time. A call during a read makes it run once more at the end.
    func loadStartupItems() {
        guard loadTask == nil else {
            shouldLoadAgain = true
            return
        }

        loadTask = Task {
            let progress = Task {
                try await Task.sleep(for: .milliseconds(300))
                try Task.checkCancellation()
                isSlowToLoad = true
            }
            repeat {
                shouldLoadAgain = false
                let folder = startupFolderPath
                let loadedURLs = Set(startupItems.map(\.url))
                let files = await usingFiles { ItemFile.all(in: folder) { !loadedURLs.contains($0) } }
                merge(files)
                await findRunningItems()
            } while shouldLoadAgain
            progress.cancel()
            isSlowToLoad = false
            isLoaded = true
            loadTask = nil
        }
    }

    /// Add files to the Startup folder on another thread, then load them.
    func addItems(_ add: @escaping (_ folder: URL) -> Void) {
        let folder = startupFolderPath
        Task {
            await usingFiles { add(folder) }
            loadStartupItems()
        }
    }

    func launchStartupItems(delay: TimeInterval? = nil) {
        launchInProgress = true

        launchTask = Task {
            // At login, the items are still being read at this point.
            if !isLoaded {
                await loadTask?.value
            }
            guard !Task.isCancelled else {
                return
            }

            if (delay ?? startupDelay) > 0 {
                let workItem = mainAsyncAfter(startupDelay) {
                    self.runStartupItemsWithDelay()
                }
                launchWorkItems = [workItem]
            } else {
                runStartupItemsWithDelay()
            }
        }
    }

    func cancelOperations() {
        launchTask?.cancel()
        for workItem in launchWorkItems {
            workItem.cancel()
        }
        launchWorkItems = []
        stopTask?.cancel()
        launchInProgress = false
        stopInProgress = false
    }

    func stopStartupItems() {
        stopInProgress = true
        stopTask = Task {
            await withDiscardingTaskGroup { group in
                for item in startupItems {
                    let added = group.addTaskUnlessCancelled {
                        let _ = await item.stop()
                    }
                    guard added else {
                        break
                    }
                }
            }
            stopInProgress = false
            allLaunched = false
        }
    }

    @ObservationIgnored @Default(.startupDelay) private var startupDelay
    @ObservationIgnored @Default(.delayBetweenItems) private var delayBetweenItems

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var shouldLoadAgain = false
    @ObservationIgnored private var launchTask: Task<Void, Never>?

    private nonisolated func createStartupFolder(at folder: URL) {
        let fileManager = FileManager.default
        if !fileManager.fileExists(atPath: folder.path) {
            do {
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: nil)
                log.info("Created Startup folder at \(folder)")
            } catch {
                log.error("Failed to create Startup folder: \(error)")
            }
        }
    }

    private func watchStartupFolder() {
        do {
            LowtechFSEvents.stopWatching(for: ObjectIdentifier(self))
            try LowtechFSEvents.startWatching(paths: [startupFolderPath.path], for: ObjectIdentifier(self), latency: 3) { event in
                guard let flags = event.flag, flags.hasElements(from: [.itemCreated, .itemRemoved, .itemRenamed, .itemModified]) else {
                    return
                }
                log.debug("Event: \(event)")
                SM.loadStartupItems()
            }
        } catch {
            log.error("Failed to watch Startup folder: \(error)")
        }
    }

    private func merge(_ files: [ItemFile]) {
        startupItems = files.map { file in
            guard let item = startupItems.first(where: { $0.url == file.url }) else {
                return StartupItem(file: file)
            }
            item.update(from: file)
            return item
        }
    }

    /// Track the items that are already running, such as the ones that were launched before the app was reopened.
    private func findRunningItems() async {
        let items = startupItems
        let files = items.map(\.file)
        let launchedProcesses = Defaults[.launchedProcesses]

        let found = await usingFiles { () -> [(app: NSRunningApplication?, process: ProcessID?)] in
            let processes = RunningProcess.all()
            return files.map { file in
                switch file.type {
                case .app:
                    (file.bundleIdentifier.flatMap { NSRunningApplication.runningApplications(withBundleIdentifier: $0).first }, nil)
                case .script, .binary, .shortcut:
                    (nil, runningProcess(of: file, launched: launchedProcesses[file.url.path], in: processes))
                case .link, .other:
                    (nil, nil)
                }
            }
        }

        for (item, found) in zip(items, found) {
            if let app = found.app, !app.isTerminated {
                item.trackApp(app)
            } else if let process = found.process {
                item.trackProcess(process, launched: launchedProcesses[item.path])
            }
        }
    }

    private func runStartupItemsWithDelay() {
        guard delayBetweenItems > 0 else {
            for item in startupItems.sorted() {
                item.launch()
            }
            launchInProgress = false
            allLaunched = true
            return
        }

        for appItem in startupItems.filter({ $0.type == .app }) {
            guard let id = appItem.bundleIdentifier, let app = appItem.getRunningApp() else {
                continue
            }

            log.debug("Found already running app, not launching: \(app)")
            appItem.app = app
            appItem.startTime = app.launchDate
            appItem.status = app.isTerminated ? .succeeded : .running
            if Defaults[.hideAppOnLaunch][id] == true {
                log.debug("Hiding already running app: \(app)")
                app.hide()
            }

        }

        let startupItems = startupItems.filter { !$0.hasRunningApp() }
        guard !startupItems.isEmpty else {
            launchInProgress = false
            allLaunched = true
            return
        }
        let count = startupItems.count
        for (index, item) in startupItems.sorted().enumerated() {
            let workItem = mainAsyncAfter(delayBetweenItems * index.d) {
                item.launch()
                if index == count - 1 {
                    self.launchInProgress = false
                    self.allLaunched = true
                }
            }
            launchWorkItems.append(workItem)
        }
    }

    private func startProcessCheckTimer() {
        processCheckTimer = Timer.scheduledTimer(withTimeInterval: 10.0, repeats: true) { [self] _ in
            checkRunningProcesses()
        }
        processCheckTimer?.tolerance = 60.0
    }

    private func checkRunningProcesses() {
        for item in startupItems {
            if let runningProcess = item.runningProcess, item.app == nil, item.process == nil, !runningProcess.isRunning {
                item.status = .terminated
                item.runningProcess = nil
            }
        }
    }

    private func loadShellEnv() {
        guard let userShell = ProcessInfo.processInfo.environment["SHELL"] else {
            log.error("SHELL environment variable not found")
            return
        }
        guard let envOutput = shell(userShell, args: ["-l", "-c", "/usr/bin/printenv"]).o, envOutput.isNotEmpty else {
            log.error("Failed to get environment variables from shell")
            return
        }
        let env = envOutput.split(separator: "\n").reduce(into: [String: String]()) { dict, line in
            let parts = line.split(separator: "=", maxSplits: 1)
            if parts.count == 2 {
                dict[String(parts[0])] = String(parts[1])
            }
        }

        mainAsync {
            self.shellEnv = env
        }
    }

}

@MainActor let SM = StartupManager()
