//
//  OutputView.swift
//  StartupFolder
//

import Defaults
import Foundation
import Lowtech
import SwiftUI
import System

/// A sheet with the text of an output file, which grows while the item writes to it.
struct OutputView: View {
    @Environment(\.dismiss) var dismiss

    /// This changes when the item is launched again while the sheet is open.
    var path: FilePath?

    var body: some View {
        VStack(spacing: 5) {
            HStack {
                Button(action: {
                    dismiss()
                }) {
                    Image(systemName: "xmark")
                        .font(.heavy(7))
                        .foregroundColor(.bg.warm)
                }
                .buttonStyle(FlatButton(color: .fg.warm.opacity(0.6), circle: true, horizontalPadding: 5, verticalPadding: 5))
                .padding(.top, 8).padding(.leading, 8)
                Spacer()
            }
            ScrollView {
                VStack {
                    Text(text)
                        .lineLimit(nil)
                        .multilineTextAlignment(.leading)
                        .monospaced()
                        .fill(.topLeading)
                }.frame(maxWidth: .infinity)
            }
            .padding(.bottom).padding(.horizontal, 25)
            if let path {
                Button("Open in editor") {
                    NSWorkspace.shared.open([path.url], withApplicationAt: Defaults[.editorApp], configuration: .init())
                }
                .padding(4)
            }
        }
        .frame(width: 600, height: 300, alignment: .topLeading)
        .task(id: path) {
            await followOutput()
        }
    }

    /// Show what the file holds, then read only what is added to it.
    func followOutput() async {
        text = ""
        guard let path else {
            return
        }

        var output = Data()
        while !Task.isCancelled {
            let (start, data) = await newOutput(in: path, after: output.count)
            guard !Task.isCancelled else {
                return
            }
            if start < output.count {
                output = data
                text = String(decoding: output, as: UTF8.self)
            } else if !data.isEmpty {
                output += data
                text = String(decoding: output, as: UTF8.self)
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    @State private var text = ""
}
