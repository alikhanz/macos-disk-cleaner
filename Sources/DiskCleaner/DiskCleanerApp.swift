import AppKit
import SwiftUI

@main
struct DiskCleanerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Disk Cleaner", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 620)
        }
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Сканировать папку…") { model.chooseFolder() }
                    .keyboardShortcut("o")
                    .disabled(model.isConfirming || model.isDeleting)
            }
            CommandMenu("Навигация") {
                Button("На уровень вверх") { model.goUp() }
                    .keyboardShortcut(.upArrow, modifiers: .command)
                    .disabled(!model.canGoUp || model.isConfirming)
                Button("Пересканировать папку") { model.rescan() }
                    .keyboardShortcut("r")
                    .disabled(model.phase != .ready || model.isBusy || model.isConfirming)
                Divider()
                Button("Содержимое папки") { model.mode = .explorer }
                    .keyboardShortcut("1")
                    .disabled(model.phase != .ready || model.isConfirming)
                Button("Крупные файлы") { model.mode = .largestFiles }
                    .keyboardShortcut("2")
                    .disabled(model.phase != .ready || model.isConfirming)
            }
            CommandMenu("Объект") {
                Button("Быстрый просмотр") { model.toggleQuickLook() }
                    .keyboardShortcut("y")
                    .disabled(model.selection.isEmpty)
                Button("Показать в Finder") { model.reveal() }
                    .keyboardShortcut("r", modifiers: [.command, .shift])
                    .disabled(model.phase != .ready)
                Button("Скопировать путь") { model.copyPaths(model.selection) }
                    .keyboardShortcut("c", modifiers: [.command, .option])
                    .disabled(model.selection.isEmpty)
                Divider()
                Button("Переместить в Корзину") { model.requestDeletion(permanently: false) }
                    .keyboardShortcut(.delete, modifiers: .command)
                    .disabled(model.selection.isEmpty || model.isBusy || model.isConfirming)
                Button("Удалить навсегда…") { model.requestDeletion(permanently: true) }
                    .keyboardShortcut(.delete, modifiers: [.command, .option])
                    .disabled(model.selection.isEmpty || model.isBusy || model.isConfirming)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        #if DEBUG
        scheduleSnapshotsIfRequested()
        #endif
    }

    #if DEBUG
    /// Development aid: `--snapshot <file.png> [--snapshot-delay <seconds>]` renders the main window
    /// into a PNG, so the UI can be checked without screen-recording permission.
    private func scheduleSnapshotsIfRequested() {
        let arguments = ProcessInfo.processInfo.arguments
        func value(after flag: String) -> String? {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { return nil }
            return arguments[i + 1]
        }
        guard let output = value(after: "--snapshot") else { return }
        let delay = value(after: "--snapshot-delay").flatMap(Double.init) ?? 5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            // Main window first, then any sheet: <name>.png, <name>-1.png, …
            let windows = NSApp.windows.filter { $0.isVisible && $0.contentView != nil && $0.frame.width > 200 }
            for (index, window) in windows.enumerated() {
                guard let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { continue }
                view.cacheDisplay(in: view.bounds, to: rep)
                let path = index == 0 ? output : (output as NSString).deletingPathExtension + "-\(index).png"
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
    }
    #endif

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
