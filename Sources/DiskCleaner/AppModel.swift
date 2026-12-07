import AppKit
import DiskCleanerCore
import SwiftUI

enum ViewMode: String, CaseIterable, Identifiable {
    case explorer
    case largestFiles

    var id: Self { self }

    var title: String {
        switch self {
        case .explorer: "Содержимое"
        case .largestFiles: "Крупные файлы"
        }
    }
}

struct ScanTarget: Equatable {
    let path: String
    let title: String
    /// Set when a whole volume is scanned: used to show what the scan could not see.
    let volume: VolumeInfo?
}

struct DeletionRequest: Identifiable {
    let id = UUID()
    /// Exactly the objects shown in the confirmation sheet and nothing else.
    let items: [Entry]
    let permanently: Bool
    /// The scan the items come from; the request is void once another scan replaces it.
    let root: DirNode
    /// Ask Finder to move the items to the Trash (it requests Touch ID or a password): used for
    /// objects macOS did not let this app change.
    var viaFinder = false
    /// For a Finder request: the user had chosen permanent deletion.
    var wasPermanent = false

    var totalSize: Int64 { items.reduce(0) { $0 + $1.size } }
}

struct AppAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable {
        case idle
        case scanning
        case ready
    }

    static let maxRows = 10_000
    static let largestFilesLimit = 500

    // MARK: State

    private(set) var volumes: [VolumeInfo] = []
    private(set) var phase: Phase = .idle
    private(set) var target: ScanTarget?
    private(set) var progress = ScanProgress()
    private(set) var scanStartedAt = Date()
    private(set) var lastScanDuration: TimeInterval = 0

    private(set) var root: DirNode?
    private(set) var current: DirNode?
    /// Bumped on every change of the tree, so views depending on it refresh.
    private(set) var treeVersion = 0

    private(set) var entries: [Entry] = []
    private(set) var totalChildren = 0
    private(set) var largestFiles: [Entry] = []
    private(set) var sunburst: SunburstLayout?
    /// Changes whenever `sunburst` is rebuilt.
    private(set) var sunburstID = 0
    /// Colour index of each top-level arc, by path; lets the table show the chart's colours.
    private(set) var chartColors: [EntryID: Int] = [:]

    var sortOrder: [KeyPathComparator<Entry>] = [KeyPathComparator(\Entry.size, order: .reverse)] {
        didSet { reloadEntries() }
    }
    var selection: Set<Entry.ID> = []
    var mode: ViewMode = .explorer {
        didSet {
            selection = []
            if mode == .largestFiles {
                reloadLargestFiles()
            } else {
                largestFiles = []
                rebuildIndex()
            }
        }
    }

    var deletionRequest: DeletionRequest?
    var alert: AppAlert?
    var quickLookURL: URL?
    private(set) var busyMessage: String?
    private(set) var hasFullDiskAccess = AppModel.checkFullDiskAccess()

    private var scanner: DiskScanner?
    private var scanTask: Task<Void, Never>?
    private var rootOptions: ScanOptions?
    /// Rows currently on screen, by exact path. Selections are resolved only through it.
    private var entryIndex: [EntryID: Entry] = [:]

    init() {
        refreshVolumes()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.hasFullDiskAccess = AppModel.checkFullDiskAccess()
                self?.refreshVolumes()
            }
        }
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshVolumes() }
            }
        }
    }

    var isBusy: Bool { busyMessage != nil }
    private(set) var isDeleting = false
    /// A confirmation sheet is open: nothing may change the tree or the selection until it closes.
    var isConfirming: Bool { deletionRequest != nil }
    var canGoUp: Bool { current?.parent != nil }

    func entry(for id: Entry.ID) -> Entry? {
        entryIndex[id]
    }

    var selectedEntries: [Entry] {
        selection.compactMap { entryIndex[$0] }.sorted { $0.size > $1.size }
    }

    func refreshVolumes() {
        volumes = Volumes.mounted()
    }

    // MARK: Scanning

    func scan(volume: VolumeInfo) {
        startScan(ScanTarget(path: volume.path, title: volume.name, volume: volume))
    }

    func scan(folder path: String) {
        let standardized = (path as NSString).standardizingPath
        if let volume = volumes.first(where: { $0.path == standardized }) {
            scan(volume: volume)
            return
        }
        let title = standardized == NSHomeDirectory()
            ? "Домашняя папка"
            : FileManager.default.displayName(atPath: standardized)
        startScan(ScanTarget(path: standardized, title: title, volume: nil))
    }

    func chooseFolder() {
        guard !isConfirming, !isDeleting else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = "Сканировать"
        panel.message = "Выберите папку или диск для анализа"
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory())
        if panel.runModal() == .OK, let url = panel.url {
            scan(folder: url.path)
        }
    }

    func startScan(_ target: ScanTarget) {
        // Never swap the tree under a pending confirmation or a running deletion.
        guard !isConfirming, !isDeleting else { return }
        scanner?.cancel()
        scanTask?.cancel()

        self.target = target
        phase = .scanning
        progress = ScanProgress()
        scanStartedAt = Date()
        resetTree()

        var options = ScanOptions.forRoot(target.path)
        #if DEBUG
        options.excludedPaths.formUnion(DebugArguments.values(for: "--debug-exclude"))
        #endif
        let scanner = DiskScanner(rootPath: target.path, options: options)
        self.scanner = scanner
        rootOptions = options

        scanTask = Task { [weak self] in
            let poller = Task { [weak self] in
                while !Task.isCancelled {
                    self?.progress = scanner.progress
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
            defer { poller.cancel() }
            do {
                let result = try await scanner.run()
                guard let self, self.scanner === scanner, !result.cancelled else { return }
                self.finishScan(result)
            } catch {
                guard let self, self.scanner === scanner else { return }
                self.phase = .idle
                self.target = nil
                self.alert = AppAlert(title: "Не удалось просканировать", message: error.localizedDescription)
            }
        }
    }

    func cancelScan() {
        scanner?.cancel()
        scanner = nil
        scanTask?.cancel()
        scanTask = nil
        phase = .idle
        target = nil
        resetTree()
    }

    private func finishScan(_ result: ScanResult) {
        progress = result.progress
        lastScanDuration = result.duration
        root = result.root
        current = result.root
        phase = .ready
        scanner = nil
        selection = []
        mode = .explorer
        treeChanged()
        refreshVolumes()
        hasFullDiskAccess = AppModel.checkFullDiskAccess()
        #if DEBUG
        applyDebugArguments()
        #endif
    }

    #if DEBUG
    /// Development aid for checking screens without clicking through them.
    private func applyDebugArguments() {
        if let path = DebugArguments.values(for: "--debug-focus").first, let node = root?.node(atPath: path) {
            openFolder(node)
        }
        if DebugArguments.values(for: "--debug-mode").first == "largest" {
            mode = .largestFiles
        }
        let selected = DebugArguments.values(for: "--debug-select")
        if !selected.isEmpty {
            selection = Set(selected.map(EntryID.init))
        }
        if let delay = DebugArguments.values(for: "--debug-rescan-after").first.flatMap(Double.init) {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                self?.rescan()
            }
        }
        if ProcessInfo.processInfo.arguments.contains("--debug-delete") {
            requestDeletion(permanently: ProcessInfo.processInfo.arguments.contains("--debug-permanent"))
            // Deleting without the sheet is only allowed inside temporary folders.
            if ProcessInfo.processInfo.arguments.contains("--debug-confirm"), let request = deletionRequest,
               let root, root.path.hasPrefix("/private/var/folders/") || root.path.hasPrefix("/private/tmp/") {
                performDeletion(request)
            }
        }
    }
    #endif

    private func resetTree() {
        root = nil
        current = nil
        entries = []
        entryIndex = [:]
        largestFiles = []
        sunburst = nil
        chartColors = [:]
        selection = []
        totalChildren = 0
    }

    /// Rescans one directory in place (the whole scan when it is the root).
    func rescan(_ node: DirNode? = nil) {
        guard phase == .ready, !isBusy, !isConfirming, let node = node ?? current else { return }
        if node.isRoot, let target {
            startScan(target)
            return
        }
        let options = rootOptions ?? .forRoot(node.root.path)
        // A folder inside the tree is rescanned at its own path: if that path now goes through a
        // symlink the rescan fails instead of silently showing another folder's contents.
        let scanner = DiskScanner(rootPath: node.path, options: options, resolvingSymlinks: false)
        busyMessage = "Пересканирование «\(node.displayName)»…"
        Task { [weak self] in
            defer { self?.busyMessage = nil }
            do {
                let result = try await scanner.run()
                guard let self, !result.cancelled else { return }
                node.replaceContents(with: result.root)
                self.treeChanged()
                self.refreshVolumes()
            } catch {
                // The folder is gone: drop it from the tree.
                if let parent = node.parent {
                    parent.remove(subdir: node)
                    if let current = self?.current, current.isDescendant(of: node) {
                        self?.current = parent
                    }
                    self?.treeChanged()
                }
            }
        }
    }

    // MARK: Navigation

    func navigate(to node: DirNode) {
        guard node !== current, !isConfirming else { return }
        current = node
        selection = []
        reloadAll()
    }

    func goUp() {
        guard !isConfirming, let parent = current?.parent else { return }
        let child = current
        navigate(to: parent)
        if let child { selection = [Entry(directory: child).id] }
    }

    /// Double-click / Return: folders are entered, files get a Quick Look preview.
    func activate(_ ids: Set<Entry.ID>) {
        let items = ids.compactMap { entryIndex[$0] }
        if items.count == 1, let node = items[0].node {
            if mode == .largestFiles { mode = .explorer }
            navigate(to: node)
        } else if let file = items.first(where: { !$0.isDirectory }) {
            quickLookURL = URL(fileURLWithPath: file.path)
        }
    }

    /// Opens a folder in the explorer (from the chart, a context menu, …).
    func openFolder(_ node: DirNode) {
        if mode != .explorer { mode = .explorer }
        navigate(to: node)
    }

    /// Shows a file that may be deeper than the current folder (clicked in the chart): opens its
    /// folder and selects it.
    func select(file name: String, in parent: DirNode) {
        openFolder(parent)
        let id = Entry(file: FileEntry(name: name, size: 0), in: parent).id
        if entryIndex[id] != nil { selection = [id] }
    }

    // MARK: Derived data

    private func treeChanged() {
        treeVersion += 1
        reloadAll()
    }

    private func reloadAll() {
        reloadEntries()
        reloadSunburst()
        if mode == .largestFiles { reloadLargestFiles() }
    }

    private func reloadEntries() {
        guard let current else {
            entries = []
            totalChildren = 0
            rebuildIndex()
            return
        }
        totalChildren = current.childCount
        let isDefaultOrder = sortOrder.first.map { $0.keyPath == \Entry.size && $0.order == .reverse } ?? true
        if isDefaultOrder {
            entries = current.entries(limit: Self.maxRows)
        } else {
            entries = Array(current.entries().sorted(using: sortOrder).prefix(Self.maxRows))
        }
        rebuildIndex()
    }

    private func reloadLargestFiles() {
        largestFiles = current?.largestFiles(limit: Self.largestFilesLimit) ?? []
        rebuildIndex()
    }

    private func rebuildIndex() {
        // Only the list that is on screen: a selection can never resolve to a hidden or stale row.
        let visible = mode == .largestFiles ? largestFiles : entries
        var index: [EntryID: Entry] = [:]
        index.reserveCapacity(visible.count)
        for entry in visible { index[entry.id] = entry }
        entryIndex = index
        selection = selection.filter { index[$0] != nil }
    }

    private func reloadSunburst() {
        guard let current else {
            sunburst = nil
            chartColors = [:]
            return
        }
        let layout = SunburstLayout(root: current, maxDepth: 5, minAngle: 0.008)
        sunburst = layout
        sunburstID += 1
        var colors: [EntryID: Int] = [:]
        for segment in layout.segments where segment.depth == 0 {
            if let path = segment.path { colors[EntryID(path)] = segment.colorIndex }
        }
        chartColors = colors
    }

    // MARK: Finder actions

    func reveal(_ ids: Set<Entry.ID>? = nil) {
        let urls = (ids ?? selection).map { URL(fileURLWithPath: $0.path) }
        if urls.isEmpty, let current {
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: current.path)])
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    func open(_ ids: Set<Entry.ID>) {
        for id in ids {
            NSWorkspace.shared.open(URL(fileURLWithPath: id.path))
        }
    }

    func copyPaths(_ ids: Set<Entry.ID>) {
        let text = ids.map(\.path).sorted().joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    func toggleQuickLook() {
        if quickLookURL != nil {
            quickLookURL = nil
        } else if let first = selectedEntries.first {
            quickLookURL = URL(fileURLWithPath: first.path)
        }
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Reading the TCC database is only allowed with Full Disk Access.
    static func checkFullDiskAccess() -> Bool {
        let probe = "/Library/Application Support/com.apple.TCC/TCC.db"
        let fd = Darwin.open(probe, O_RDONLY)
        if fd >= 0 {
            close(fd)
            return true
        }
        return errno == ENOENT
    }

    // MARK: Deletion
    //
    // Safety chain: a selection resolves only to rows currently on screen (`entryIndex`, exact
    // bytes); the confirmation sheet shows exactly `request.items`; each item is then deleted by
    // `FileRemover`, which refuses unless the object on disk is the scanned one (same inode, type
    // and volume, no symlink anywhere in its path).

    func requestDeletion(of ids: Set<Entry.ID>? = nil, permanently: Bool) {
        // A pending request is never replaced: the sheet must keep showing what it shows.
        guard phase == .ready, !isBusy, !isConfirming, let root else { return }
        let items = (ids ?? selection).compactMap { entryIndex[$0] }
        guard !items.isEmpty else { return }

        if let blocked = items.lazy.compactMap({ item in self.protectionReason(for: item.path).map { (item, $0) } }).first {
            alert = AppAlert(title: "«\(Format.visibleName(blocked.0.name))» нельзя удалить", message: blocked.1)
            return
        }
        deletionRequest = DeletionRequest(items: DeletionPolicy.removingNested(items),
                                          permanently: permanently, root: root)
    }

    /// Shown after the Finder sheet closes (two modal windows cannot be shown at once).
    private var deferredAlert: AppAlert?

    func deletionSheetDismissed() {
        if let deferred = deferredAlert {
            deferredAlert = nil
            alert = deferred
        }
    }

    func protectionReason(for path: String) -> String? {
        guard let root else { return "Нет результатов сканирования." }
        return DeletionPolicy.protectionReason(for: path, scanRoot: root.path,
                                               volumeRoots: volumes.map(\.path), home: NSHomeDirectory())
    }

    func performDeletion(_ request: DeletionRequest) {
        deletionRequest = nil
        // The tree the request was made from must still be the one on screen.
        guard phase == .ready, !isBusy, request.root === root,
              !request.items.contains(where: { protectionReason(for: $0.path) != nil }) else {
            alert = AppAlert(title: "Удаление отменено",
                             message: "Пока открывалось подтверждение, результаты сканирования изменились. Ничего не удалено; выберите объекты заново.")
            return
        }

        let targets = request.items.map(RemovalTarget.init)
        let mode: RemovalMode = request.permanently ? .deletePermanently : .moveToTrash
        let viaFinder = request.viaFinder
        busyMessage = viaFinder
            ? "Finder перемещает в Корзину…"
            : request.permanently
                ? "Удаление \(Format.plural(targets.count, "объекта", "объектов", "объектов"))…"
                : "Перемещение в Корзину…"
        quickLookURL = nil
        isDeleting = true

        Task {
            let outcomes = await Task.detached(priority: .userInitiated) {
                viaFinder ? FinderTrash.moveToTrash(targets) : targets.map { FileRemover.remove($0, mode: mode) }
            }.value
            self.apply(outcomes, to: request)
            self.isDeleting = false
            self.busyMessage = nil
        }
    }

    private func apply(_ outcomes: [RemovalOutcome], to request: DeletionRequest) {
        let items = request.items, permanently = request.permanently
        var problems: [String] = []
        var unexpected: [String] = []
        var rescans: [DirNode] = []
        var needAuthorization: [Entry] = []
        // Tree bookkeeping only for the tree the request came from.
        let sameTree = request.root === root

        for (item, outcome) in zip(items, outcomes) {
            if case .trashedUnexpected(let path) = outcome {
                unexpected.append(path)
                if let parent = item.parent { rescans.append(parent) }
                continue
            }
            guard sameTree else {
                if case .refused(let refusal) = outcome { problems.append("• \(Format.visibleName(item.name)): \(refusal.message)") }
                if case .failed(let message, _) = outcome { problems.append("• \(Format.visibleName(item.name)): \(message)") }
                if case .needsAuthorization(let message) = outcome { problems.append("• \(Format.visibleName(item.name)): \(message)") }
                continue
            }
            guard let parent = item.parent else { continue }
            switch outcome {
            case .deleted:
                parent.remove(item)
            case .trashed(let newPath):
                if let newPath, let root,
                   let destination = root.node(atPath: (newPath as NSString).deletingLastPathComponent) {
                    // The Trash is part of the scan: keep the bytes visible there, they are not freed yet.
                    parent.move(item, to: destination, as: (newPath as NSString).lastPathComponent)
                } else {
                    parent.remove(item)
                }
            case .trashedUnexpected:
                break // handled above
            case .needsAuthorization:
                needAuthorization.append(item)
            case .refused(let refusal):
                problems.append("• \(Format.visibleName(item.name)): \(refusal.message)")
                switch refusal {
                case .missing:
                    parent.remove(item)
                case .changed, .symlinkInPath:
                    rescans.append(parent) // show what is really there now
                default:
                    break
                }
            case .failed(let message, let stillExists):
                problems.append("• \(Format.visibleName(item.name)): \(message)")
                if !stillExists {
                    parent.remove(item)
                } else if permanently, let node = item.node {
                    rescans.append(node) // partially deleted
                }
            }
        }

        if let current, current !== root, current.parent == nil {
            // The folder being viewed left the tree; go back to the root.
            self.current = root
        }
        selection = []
        treeChanged()
        refreshVolumes()

        if !needAuthorization.isEmpty, let root, sameTree, !request.viaFinder {
            // Offer Finder for exactly these items, in the same kind of sheet with the full list.
            // Other problems, if any, are shown once that sheet closes.
            deferredAlert = problems.isEmpty ? nil : AppAlert(title: "Не все объекты удалены",
                                                               message: problems.prefix(10).joined(separator: "\n"))
            deletionRequest = DeletionRequest(items: needAuthorization, permanently: false, root: root,
                                              viaFinder: true, wasPermanent: permanently)
        } else if !unexpected.isEmpty {
            alert = AppAlert(
                title: "Внимание: в Корзину попал не тот объект",
                message: "Пока объект перемещался, его путь изменился, и macOS переместила в Корзину другой объект. Ничего не удалено безвозвратно. Проверьте Корзину и верните объект (Файл → Вернуть):\n" + unexpected.map { "• " + Format.visibleName($0) }.joined(separator: "\n"))
        } else if !problems.isEmpty {
            let hint = hasFullDiskAccess ? "" : "\n\nЕсли причина в правах доступа, выдайте приложению «Полный доступ к диску»."
            alert = AppAlert(title: "Не все объекты удалены",
                             message: problems.prefix(10).joined(separator: "\n") + hint)
        }
        for node in rescans { rescanQuietly(node) }
    }

    private func rescanQuietly(_ node: DirNode) {
        let options = rootOptions ?? .forRoot(node.root.path)
        Task { [weak self] in
            let scanner = DiskScanner(rootPath: node.path, options: options, resolvingSymlinks: false)
            guard let result = try? await scanner.run(), !result.cancelled,
                  let self, node.root === self.root, !self.isConfirming else { return }
            node.replaceContents(with: result.root)
            self.treeChanged()
        }
    }
}

#if DEBUG
enum DebugArguments {
    /// Every value following `flag` on the command line (the flag may repeat).
    static func values(for flag: String) -> [String] {
        let arguments = ProcessInfo.processInfo.arguments
        return arguments.indices.compactMap { i in
            arguments[i] == flag && i + 1 < arguments.count ? arguments[i + 1] : nil
        }
    }
}
#endif
