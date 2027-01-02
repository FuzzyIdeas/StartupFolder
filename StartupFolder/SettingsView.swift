//
//  SettingsView.swift
//  Startup Folder
//
//  Created by Alin Panaitiu on 24.01.2025.
//

import Defaults
import Lowtech
import LowtechIndie
import SwiftUI

struct SettingsView: View {
    @State var hoveringAgent = false
    @ObservedObject var updateManager = UM

    @Default(.checkForUpdates) var checkForUpdates
    @Default(.updateCheckInterval) var updateCheckInterval
    @Default(.gentleUpdateReminders) var gentleUpdateReminders
    @Default(.silentUpdates) var silentUpdates

    var body: some View {
        Form {
            HStack {
                (
                    Text("Launch agent")
                        + Text("\nLoad or unload the agent that runs items at login")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
                Spacer()
                Toggle(isOn: $loadAgent) {
                    HStack {
                        Circle()
                            .fill(hoveringAgent ? Color.orange : (loadAgent ? Color.green : Color.red))
                            .frame(width: 10, height: 10)
                        Text(hoveringAgent ? (loadAgent ? "Unload" : "Load") : (loadAgent ? "Loaded" : "Unloaded"))
                    }
                }
                .toggleStyle(.button)
                .buttonStyle(FlatButton(color: .bg.warm.opacity(0.2), textColor: .primary))
                .onHover { hovering in
                    hoveringAgent = hovering
                }
                .onChange(of: loadAgent) {
                    setupLaunchAtLogin(loadAgent: loadAgent)
                }
            }

            HStack {
                (
                    Text("Code editor")
                        + Text("\nUsed for editing scripts")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
                Spacer()
                Button(editorApp.lastPathComponent) {
                    selectEditorApp()
                }.truncationMode(.middle)
            }

            HStack {
                (
                    Text("Startup folder path")
                        + Text("\nPath where startup items are stored")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
                Spacer()
                Button(startupFolderPath.path.shellString) {
                    selectStartupFolderPath()
                }.truncationMode(.middle)
            }

            HStack {
                (
                    Text("Startup delay")
                        + Text("\nDelay in seconds before running startup items")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
                Spacer()
                TextField("", value: $startupDelay, formatter: NumberFormatter())
                    .frame(width: 100)
                    .textFieldStyle(.roundedBorder)
            }

            HStack {
                (
                    Text("Delay between items")
                        + Text("\nWait this many seconds between running each startup item")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
                Spacer()
                TextField("", value: $delayBetweenItems, formatter: NumberFormatter())
                    .frame(width: 100)
                    .textFieldStyle(.roundedBorder)
            }

            Toggle(isOn: $showWindowAtStartup) {
                (
                    Text("Show window at startup")
                        + Text("\nShow the main window when StartupFolder starts at login")
                        .round(11, weight: .regular).foregroundColor(.secondary)
                ).fixedSize()
            }

            if let updater = updateManager.updater {
                Section(header: Text("Updates *(current version: `v\(Bundle.main.version)`)*")) {
                    Toggle("Automatically check for updates", isOn: $checkForUpdates)
                    // A menu, since seven intervals as segments are wider than the Settings window.
                    Picker("Update check interval", selection: $updateCheckInterval) {
                        Text("Hourly").tag(UpdateCheckInterval.hourly.rawValue)
                        Text("Every 3 hours").tag(UpdateCheckInterval.everyThreeHours.rawValue)
                        Text("Every 6 hours").tag(UpdateCheckInterval.everySixHours.rawValue)
                        Text("Every 12 hours").tag(UpdateCheckInterval.everyTwelveHours.rawValue)
                        Text("Daily").tag(UpdateCheckInterval.daily.rawValue)
                        Text("Every 3 days").tag(UpdateCheckInterval.everyThreeDays.rawValue)
                        Text("Weekly").tag(UpdateCheckInterval.weekly.rawValue)
                    }.pickerStyle(.menu)
                    // Only checks that notify show a reminder: silent updates install without asking.
                    Picker("Update reminder", selection: $gentleUpdateReminders) {
                        Text("Gentle").tag(true)
                        Text("Dialog").tag(false)
                    }
                    .pickerStyle(.menu)
                    .disabled(!checkForUpdates || silentUpdates)

                    GentleUpdateView(updater: updater)
                }
            }

            Section(header: Text("On quit")) {
                ForEach(CleanupBehavior.allCases) { behavior in
                    Toggle(behavior.text, isOn: Binding(
                        get: { onCleanup.contains(behavior) },
                        set: { isOn in
                            if isOn {
                                onCleanup.append(behavior)
                            } else {
                                onCleanup.removeAll { $0 == behavior }
                            }
                        }
                    ))
                }
            }
        }
        .formStyle(.grouped)
        .padding()
        .alert(isPresented: $showErrorAlert) {
            Alert(title: Text("Error"), message: Text(errorMessage), dismissButton: .default(Text("OK")))
        }
    }

    @State private var showErrorAlert = false
    @State private var errorMessage = ""

    @Default(.editorApp) private var editorApp
    @Default(.startupFolderPath) private var startupFolderPath
    @Default(.onCleanup) private var onCleanup
    @Default(.startupDelay) private var startupDelay
    @Default(.delayBetweenItems) private var delayBetweenItems
    @Default(.loadAgent) private var loadAgent
    @Default(.showWindowAtStartup) private var showWindowAtStartup

    private func selectEditorApp() {
        let panel = NSOpenPanel()
        panel.title = "Select Editor App"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.directoryURL = "/Applications".fileURL

        if panel.runModal() == .OK, let url = panel.url {
            editorApp = url
        }
    }

    private func selectStartupFolderPath() {
        let panel = NSOpenPanel()
        panel.title = "Select Startup Folder Path"
        panel.subtitle = "Choose an empty folder as this will be used to store startup items."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser

        if panel.runModal() == .OK, let url = panel.url {
            guard url != startupFolderPath else {
                errorMessage = "The selected folder is the same as the current startup folder."
                showErrorAlert = true
                return
            }

            let oldURL = startupFolderPath
            Task {
                let result = await usingFiles { moveStartupFolderContents(from: oldURL, to: url) }
                if result.isUsable {
                    startupFolderPath = url
                    SM.openStartupFolder()
                }
                if let error = result.error {
                    errorMessage = error
                    showErrorAlert = true
                }
            }
        }
    }

    /// The new folder is used even if some items could not be moved to it.
    private nonisolated func moveStartupFolderContents(from oldURL: URL, to newURL: URL) -> (isUsable: Bool, error: String?) {
        let fileManager = FileManager.default

        do {
            guard try fileManager.contentsOfDirectory(atPath: newURL.path).isEmpty else {
                return (false, "The selected folder is not empty.")
            }
        } catch {
            return (false, "Failed to read the contents of the selected folder: \(error.localizedDescription)")
        }

        do {
            let contents = try fileManager.contentsOfDirectory(at: oldURL, includingPropertiesForKeys: nil, options: [])
            for item in contents {
                let destinationURL = newURL.appendingPathComponent(item.lastPathComponent)
                try fileManager.moveItem(at: item, to: destinationURL)
            }
            try fileManager.removeItem(at: oldURL)
            return (true, nil)
        } catch {
            return (true, "Failed to move contents of Startup folder: \(error.localizedDescription)")
        }
    }
}

#Preview {
    SettingsView()
}
