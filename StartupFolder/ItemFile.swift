//
//  ItemFile.swift
//  StartupFolder
//

import AppKit
import Foundation
import Lowtech
import System
import UniformTypeIdentifiers

/// Everything that the app reads from the file of an item.
///
/// Each read blocks for as long as the drive doesn't answer, so this is created on another thread.
struct ItemFile {
    init(url: URL, folder: FilePath.ComponentView? = nil, hasIcon: Bool = true) {
        let target = url.resolvingAliasOrSymlink
        let type = Self.type(of: url)

        self.url = url
        self.target = target
        self.folder = folder
        self.type = type
        interpreters = type == .script ? Self.interpreters(of: url) : []
        siteURL = type == .link ? Self.siteURL(in: url) : nil
        shortcutIdentifier = type == .shortcut ? Self.shortcutIdentifier(in: url) : nil
        bundleIdentifier = Bundle(url: target)?.bundleIdentifier
        icon = hasIcon ? Self.icon(of: url, target: target, type: type) : nil
    }

    let url: URL
    /// The file that a symlink or an alias points to, or the same file.
    let target: URL
    let folder: FilePath.ComponentView?
    let type: StartupItem.StartupItemType

    /// The commands that can run a script, each one followed by the path of the script, for example ["/bin/sh"].
    let interpreters: [[String]]
    let siteURL: URL?
    let shortcutIdentifier: String?
    let bundleIdentifier: String?
    /// Nil for a link, which gets the icon of its website.
    let icon: NSImage?

    var shortcutName: String {
        url.deletingPathExtension().lastPathComponent
    }

    /// The texts that `shortcuts run` takes for this shortcut.
    var shortcutNames: [String] {
        [shortcutIdentifier, shortcutName].compactMap { $0 }.filter(\.isNotEmpty)
    }

    /// The files of all the items in a folder, without the ones whose symlink or alias is broken.
    ///
    /// An icon takes longer to read than the rest, so it's left out for the items that have one already.
    static func all(in startupFolder: URL, withIcon isMissingIcon: (URL) -> Bool) -> [ItemFile] {
        let enumerator = FileManager.default.enumerator(at: startupFolder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles, .skipsPackageDescendants, .includesDirectoriesPostOrder]) {
            url, error in
            log.warning("Failed to enumerate Startup folder at \(url): \(error)")
            return true
        }
        let startupPathComponents = startupFolder.filePath?.components

        var files: [ItemFile] = []
        while let file = (enumerator?.nextObject() as? URL) {
            guard let resourceValues = try? file.resourceValues(forKeys: [.isDirectoryKey]),
                  let isDirectory = resourceValues.isDirectory, !isDirectory
            else {
                continue
            }

            guard !file.isBrokenLink else {
                log.warning("Skipping broken symlink/alias: \(file.path) -> \(file.resolvingAliasOrSymlink.path)")
                continue
            }

            log.debug("Adding item at \(file.path)")
            var folder: FilePath.ComponentView?
            if let startupPathComponents, let path = file.filePath {
                let subfolder = path.removingLastComponent().components.trimmingPrefix(startupPathComponents)
                if !subfolder.isEmpty {
                    folder = FilePath.ComponentView(subfolder)
                }
            }
            files.append(ItemFile(url: file, folder: folder, hasIcon: isMissingIcon(file)))
        }
        return files
    }

    private static func type(of url: URL) -> StartupItem.StartupItemType {
        let ext = url.pathExtension

        return if ext == "app" || (url.resolvingAliasOrSymlink).pathExtension == "app" {
            .app
        } else if ["webloc", "link", "txt", "url"].contains(ext) {
            if let _ = try? String(contentsOf: url).url {
                .link
            } else {
                .other
            }
        } else if ext == "shortcut" {
            .shortcut
        } else if url.isExecutable(), !url.isBinary() {
            .script
        } else if url.isExecutable() {
            .binary
        } else if let _ = ScriptRunner(fromExtension: ext) {
            .script
        } else {
            .other
        }
    }

    private static func shebang(of url: URL) -> String? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? fileHandle.close() }

        let firstLine = String(decoding: fileHandle.readData(ofLength: 1024), as: UTF8.self).components(separatedBy: .newlines).first
        return firstLine?.hasPrefix("#!") == true ? firstLine : nil
    }

    private static func interpreters(of url: URL) -> [[String]] {
        guard url.isExecutable() else {
            return ScriptRunner(fromExtension: url.pathExtension).map { [[$0.path]] } ?? []
        }
        guard let command = shebang(of: url)?.dropFirst(2).split(whereSeparator: \.isWhitespace).map(String.init), let program = command.first else {
            // The shells run a script without a first line for its interpreter with /bin/sh.
            return [["/bin/sh"]]
        }
        guard (program as NSString).lastPathComponent == "env" else {
            return [command]
        }
        // The env tool replaces itself with the program that comes after its options and variables.
        return [command, Array(command.dropFirst().drop { $0.hasPrefix("-") || $0.contains("=") })]
    }

    private static func siteURL(in url: URL) -> URL? {
        if url.pathExtension == "webloc" {
            guard let data = try? Data(contentsOf: url),
                  let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  let siteURLString = plist["URL"] as? String
            else {
                return nil
            }
            return URL(string: siteURLString)
        }
        guard let content = try? String(contentsOf: url).trimmed else {
            return nil
        }
        return URL(string: content)
    }

    private static func shortcutIdentifier(in url: URL) -> String? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? fileHandle.close() }

        return String(data: fileHandle.readData(ofLength: 36), encoding: .utf8)?.trimmed // UUID length
    }

    private static func icon(of url: URL, target: URL, type: StartupItem.StartupItemType) -> NSImage? {
        switch type {
        case .app, .binary:
            NSWorkspace.shared.icon(forFile: target.path)
        case .script:
            NSWorkspace.shared.icon(for: utType(ofScript: url) ?? .executable)
        case .shortcut:
            SHORTCUT_ICON
        case .link:
            nil
        case .other:
            NSImage(named: NSImage.actionTemplateName)
        }
    }

    private static func utType(ofScript url: URL) -> UTType? {
        if url.pathExtension.isEmpty {
            return shebang(of: url).map { ScriptRunner(fromShebang: $0)?.utType ?? .executable }
        }
        return (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType
    }
}

extension URL {
    /// Whether this is a symlink or an alias to a file that doesn't exist.
    var isBrokenLink: Bool {
        let target = resolvingAliasOrSymlink
        return target != self && !FileManager.default.fileExists(atPath: target.path)
    }
}
