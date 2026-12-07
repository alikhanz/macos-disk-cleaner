import DiskCleanerCore
import SwiftUI

/// Contents of the current folder, largest first.
struct EntryTable: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let parentSize = Double(max(model.current?.size ?? 1, 1))
        Table(model.entries, selection: $model.selection, sortOrder: $model.sortOrder) {
            TableColumn("Имя", value: \.name) { entry in
                NameCell(entry: entry, colorIndex: model.chartColors[entry.id])
            }
            .width(min: 160, ideal: 220)

            TableColumn("Размер", value: \.size) { entry in
                Text(Format.bytes(entry.size))
                    .monospacedDigit()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 70, ideal: 90, max: 130)

            TableColumn("Доля") { entry in
                ShareCell(fraction: Double(entry.size) / parentSize,
                          color: model.chartColors[entry.id].map { Palette.color(index: $0, depth: 0, isFile: !entry.isDirectory) })
            }
            .width(min: 90, ideal: 110, max: 220)

            TableColumn("Файлов", value: \.fileCount) { entry in
                Text(entry.isDirectory ? Format.count(entry.fileCount) : "—")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .width(min: 60, ideal: 80, max: 120)
        }
        .contextMenu(forSelectionType: Entry.ID.self) { ids in
            EntryContextMenu(ids: ids)
        } primaryAction: { ids in
            model.activate(ids)
        }
        .onKeyPress(.space) {
            model.toggleQuickLook()
            return .handled
        }
        .overlay {
            if model.entries.isEmpty {
                if model.current?.flags.contains(.unreadable) == true {
                    ContentUnavailableView("Нет доступа", systemImage: "lock",
                                           description: Text("macOS не дала прочитать эту папку. Обычно помогает «Полный доступ к диску»."))
                } else {
                    ContentUnavailableView("Папка пуста", systemImage: "folder")
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if model.totalChildren > model.entries.count {
                Text("Показаны \(Format.count(model.entries.count)) из \(Format.count(model.totalChildren)) объектов")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(6)
                    .background(.bar)
            }
        }
    }
}

/// The largest files anywhere below the current folder.
struct LargestFilesTable: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let basePath = model.current?.path ?? ""
        VStack(spacing: 0) {
            HStack {
                Text("Крупнейшие файлы в «\(model.current?.displayName ?? "")» и вложенных папках")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(Format.count(model.largestFiles.count)) шт. · \(Format.bytes(model.largestFiles.reduce(0) { $0 + $1.size }))")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            Divider()
            Table(model.largestFiles, selection: $model.selection) {
                TableColumn("Имя") { entry in
                    NameCell(entry: entry, colorIndex: nil)
                }
                .width(min: 160, ideal: 230)

                TableColumn("Размер") { entry in
                    Text(Format.bytes(entry.size))
                        .monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
                .width(min: 70, ideal: 90, max: 130)

                TableColumn("Папка") { entry in
                    Text(relativeFolder(of: entry.path, base: basePath))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                        .help((entry.path as NSString).deletingLastPathComponent)
                }
                .width(min: 120, ideal: 240)
            }
            .contextMenu(forSelectionType: Entry.ID.self) { ids in
                EntryContextMenu(ids: ids)
            } primaryAction: { ids in
                model.activate(ids)
            }
            .onKeyPress(.space) {
                model.toggleQuickLook()
                return .handled
            }
            .overlay {
                if model.largestFiles.isEmpty {
                    ContentUnavailableView("Файлов нет", systemImage: "doc")
                }
            }
        }
    }

    private func relativeFolder(of path: String, base: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        let prefix = base.hasSuffix("/") ? base : base + "/"
        if folder == base { return "—" }
        return folder.hasPrefix(prefix) ? String(folder.dropFirst(prefix.count)) : folder
    }
}

struct NameCell: View {
    let entry: Entry
    let colorIndex: Int?

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(colorIndex.map { Palette.color(index: $0, depth: 0, isFile: !entry.isDirectory) } ?? .clear)
                .frame(width: 7, height: 7)
            EntryIcon(entry: entry)
            Text(Format.visibleName(entry.name))
                .lineLimit(1)
                .truncationMode(.middle)
            if entry.isUnreadable {
                Image(systemName: "lock.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Нет доступа: содержимое не учтено")
            }
        }
        .help(entry.path)
    }
}

private struct ShareCell: View {
    let fraction: Double
    let color: Color?

    var body: some View {
        HStack(spacing: 8) {
            ShareBar(fraction: fraction, color: color ?? .accentColor.opacity(0.7))
            Text(Format.percent(fraction))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
    }
}

struct EntryContextMenu: View {
    @Environment(AppModel.self) private var model
    let ids: Set<Entry.ID>

    var body: some View {
        let items = ids.compactMap { model.entry(for: $0) }
        if !items.isEmpty {
            if items.count == 1, let node = items[0].node {
                Button("Открыть папку") {
                    model.openFolder(node)
                }
            }
            if items.contains(where: { !$0.isDirectory }) {
                Button("Быстрый просмотр") {
                    model.quickLookURL = URL(fileURLWithPath: items.first { !$0.isDirectory }!.path)
                }
            }
            Button("Открыть") { model.open(ids) }
            Button("Показать в Finder") { model.reveal(ids) }
            Button("Скопировать путь") { model.copyPaths(ids) }
            if items.count == 1, let node = items[0].node {
                Divider()
                Button("Пересканировать папку") { model.rescan(node) }
                    .disabled(model.isBusy)
            }
            Divider()
            Button("Переместить в Корзину") {
                model.requestDeletion(of: ids, permanently: false)
            }
            .disabled(model.isBusy)
            Button("Удалить навсегда…", role: .destructive) {
                model.requestDeletion(of: ids, permanently: true)
            }
            .disabled(model.isBusy)
        }
    }
}
