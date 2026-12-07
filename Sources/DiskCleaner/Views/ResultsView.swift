import DiskCleanerCore
import QuickLook
import SwiftUI

struct ResultsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            ResultsHeader()
            Divider()
            GeometryReader { proxy in
                HSplitView {
                    SunburstChart()
                        .frame(minWidth: 300, idealWidth: 460,
                               maxWidth: max(340, proxy.size.width * 0.46), maxHeight: .infinity)
                    Group {
                        switch model.mode {
                        case .explorer:
                            EntryTable()
                        case .largestFiles:
                            LargestFilesTable()
                        }
                    }
                    .frame(minWidth: 500, maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .quickLookPreview($model.quickLookURL)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.goUp()
                } label: {
                    Label("Вверх", systemImage: "chevron.up")
                }
                .disabled(!model.canGoUp)
                .help("На уровень вверх (⌘↑)")
            }
            ToolbarItem(placement: .principal) {
                Picker("Вид", selection: $model.mode) {
                    ForEach(ViewMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .fixedSize()
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    model.rescan()
                } label: {
                    Label("Пересканировать", systemImage: "arrow.clockwise")
                }
                .disabled(model.isBusy)
                .help("Пересканировать текущую папку (⌘R)")

                Button {
                    model.reveal()
                } label: {
                    Label("Показать в Finder", systemImage: "folder")
                }
                .help("Показать в Finder (⇧⌘R)")

                Button {
                    model.requestDeletion(permanently: false)
                } label: {
                    Label("В Корзину", systemImage: "trash")
                }
                .disabled(model.selection.isEmpty || model.isBusy)
                .help("Переместить выбранное в Корзину (⌘⌫). Удалить навсегда: ⌥⌘⌫")
            }
        }
    }
}

private struct ResultsHeader: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // The tree is not observable itself; `treeVersion` changes whenever it is modified.
        let _ = model.treeVersion
        if let current = model.current {
            VStack(alignment: .leading, spacing: 10) {
                BreadcrumbBar(current: current)

                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(Format.bytes(current.size))
                        .font(.title2.weight(.semibold).monospacedDigit())
                    Text("\(Format.plural(current.fileCount, "файл", "файла", "файлов")) · \(Format.plural(current.dirCount, "папка", "папки", "папок"))")
                        .foregroundStyle(.secondary)
                    if current.unreadableCount > 0 {
                        Label("\(Format.plural(current.unreadableCount, "папка", "папки", "папок")) без доступа",
                              systemImage: "lock.fill")
                            .foregroundStyle(.orange)
                            .help("Эти папки не удалось прочитать: их размер не учтён. Обычно помогает «Полный доступ к диску».")
                    }
                    Spacer()
                    Text("Сканирование заняло \(Format.duration(model.lastScanDuration))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                if let volume = currentVolume, let root = model.root {
                    VolumeSummary(volume: volume, scanned: root.size)
                }

                if !model.hasFullDiskAccess, (model.root?.unreadableCount ?? 0) > 0 {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.lock.fill").foregroundStyle(.orange)
                        Text("Часть папок пропущена: у приложения нет полного доступа к диску.")
                            .font(.callout)
                        Button("Открыть настройки") { model.openFullDiskAccessSettings() }
                            .controlSize(.small)
                        Spacer()
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    /// The scanned volume with fresh numbers (free space changes after deleting).
    private var currentVolume: VolumeInfo? {
        guard let target = model.target?.volume else { return nil }
        return model.volumes.first { $0.path == target.path } ?? target
    }
}

private struct VolumeSummary: View {
    let volume: VolumeInfo
    let scanned: Int64

    var body: some View {
        let hidden = max(0, volume.usedCapacity - scanned)
        VStack(alignment: .leading, spacing: 5) {
            VolumeUsageBar(volume: volume, scanned: scanned)
            HStack(spacing: 16) {
                LegendDot(color: .accentColor, label: "Просканировано \(Format.bytes(min(scanned, volume.usedCapacity)))")
                LegendDot(color: .gray.opacity(0.55), label: "Системное и скрытое \(Format.bytes(hidden))")
                    .help("Системные тома (VM, Preboot, Recovery), снимки APFS, очищаемое пространство и папки без доступа")
                LegendDot(color: .secondary.opacity(0.3), label: "Свободно \(Format.bytes(volume.availableCapacity))")
                Spacer()
                Text("Ёмкость \(Format.bytes(volume.totalCapacity))")
                    .foregroundStyle(.tertiary)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }
}

private struct BreadcrumbBar: View {
    @Environment(AppModel.self) private var model
    let current: DirNode

    var body: some View {
        let chain = current.ancestry
        // Left-aligned when it fits, scrollable (showing the deepest part) when it does not.
        ViewThatFits(in: .horizontal) {
            crumbs(chain)
                .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView(.horizontal, showsIndicators: false) {
                crumbs(chain)
            }
            .defaultScrollAnchor(.trailing)
        }
    }

    private func crumbs(_ chain: [DirNode]) -> some View {
        HStack(spacing: 2) {
            ForEach(Array(chain.enumerated()), id: \.offset) { index, node in
                if index > 0 {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
                Crumb(
                    title: index == 0 ? (model.target?.title ?? node.displayName) : node.displayName,
                    systemImage: index == 0 ? (model.target?.volume?.symbolName ?? "folder") : nil,
                    isCurrent: node === current
                ) {
                    model.navigate(to: node)
                }
            }
        }
        .fixedSize()
    }
}

private struct Crumb: View {
    let title: String
    let systemImage: String?
    let isCurrent: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage).foregroundStyle(.secondary)
                }
                Text(title)
                    .fontWeight(isCurrent ? .semibold : .regular)
                    .foregroundStyle(isCurrent ? .primary : .secondary)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(hovering ? Color.primary.opacity(0.08) : .clear, in: RoundedRectangle(cornerRadius: 5))
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
