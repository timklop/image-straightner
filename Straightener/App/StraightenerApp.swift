import AppKit
import SwiftUI

@main
struct StraightenerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    private let model = EditorModel.shared

    var body: some Scene {
        Window("Straightener", id: "main") {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 1320, height: 860)
        .windowToolbarStyle(.unified)
        .commands { AppCommands(model: model) }
    }
}

private struct AppCommands: Commands {
    let model: EditorModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("Open…") { model.presentOpenPanel() }
                .keyboardShortcut("o")
            Menu("Open Recent") {
                ForEach(model.recentFiles, id: \.self) { url in
                    Button(url.lastPathComponent) { model.open(url) }
                }
                if !model.recentFiles.isEmpty { Divider() }
                Button("Clear Menu") { model.clearRecentFiles() }
                    .disabled(model.recentFiles.isEmpty)
            }
        }

        CommandGroup(replacing: .saveItem) {
            Button("Export…") { model.presentExportPanel() }
                .keyboardShortcut("e")
                .disabled(!model.canExport)
        }

        CommandGroup(after: .pasteboard) {
            Divider()
            Button("Copy Straightened Image") { model.copyResult() }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(!model.canExport)
        }

        CommandMenu("Image") {
            Button("Rotate Left") { model.rotateResultCounterclockwise() }
                .keyboardShortcut("l")
            Button("Rotate Right") { model.rotateResultClockwise() }
                .keyboardShortcut("r")
            Button("Flip Horizontal") { model.flipResultHorizontally() }
            Divider()
            Button("Reset Grid") { model.resetGrid() }
                .keyboardShortcut("r", modifiers: [.command, .option])
        }

        CommandGroup(before: .toolbar) {
            Button("Zoom In") { model.zoomIn() }
                .keyboardShortcut("=")
            Button("Zoom Out") { model.zoomOut() }
                .keyboardShortcut("-")
            Button("Zoom to Fit") { model.zoomToFit() }
                .keyboardShortcut("0")
            Button("Actual Size") { model.zoomToActualSize() }
                .keyboardShortcut("1")
            Divider()
            Toggle("Show Crosshair", isOn: Binding(get: { model.showCrosshair }, set: { model.showCrosshair = $0 }))
                .keyboardShortcut("'")
            Toggle("Show Inspector", isOn: Binding(get: { model.showInspector }, set: { model.showInspector = $0 }))
                .keyboardShortcut("i", modifiers: [.command, .option])
            Divider()
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        // Compile the warp kernel while the window appears.
        Task.detached(priority: .userInitiated) { _ = WarpEngine.shared }
        installClipboardShortcuts()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { EditorModel.shared.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// ⌘V and ⌘C act on images whenever no text field is being edited, regardless of which
    /// control has keyboard focus, so pasting a photo always works.
    private func installClipboardShortcuts() {
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let model = EditorModel.shared
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  let key = event.charactersIgnoringModifiers?.lowercased(),
                  let window = event.window, window === model.canvas?.window,
                  window.attachedSheet == nil,
                  !(window.firstResponder is NSText) else { return event }
            switch key {
            case "v":
                model.pasteFromClipboard()
                return nil
            case "c" where model.canExport:
                model.copyResult()
                return nil
            default:
                return event
            }
        }
    }
}
