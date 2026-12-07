import DiskCleanerCore
import SwiftUI

struct SidebarView: View {
    @Environment(AppModel.self) private var model

    private struct Place: Identifiable {
        let title: String
        let symbol: String
        let path: String
        var id: String { path }
    }

    private var places: [Place] {
        let home = NSHomeDirectory()
        let candidates = [
            Place(title: "Домашняя папка", symbol: "house", path: home),
            Place(title: "Загрузки", symbol: "arrow.down.circle", path: home + "/Downloads"),
            Place(title: "Документы", symbol: "doc", path: home + "/Documents"),
            Place(title: "Рабочий стол", symbol: "menubar.dock.rectangle", path: home + "/Desktop"),
            Place(title: "Библиотека", symbol: "building.columns", path: home + "/Library"),
            Place(title: "Программы", symbol: "square.grid.3x3", path: "/Applications"),
        ]
        return candidates.filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    var body: some View {
        List(selection: selection) {
            Section("Диски") {
                ForEach(model.volumes) { volume in
                    VolumeRow(volume: volume)
                        .tag(volume.path)
                }
            }
            Section("Папки") {
                ForEach(places) { place in
                    Label(place.title, systemImage: place.symbol)
                        .tag(place.path)
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                if !model.hasFullDiskAccess {
                    Button {
                        model.openFullDiskAccessSettings()
                    } label: {
                        Label("Нет полного доступа к диску", systemImage: "exclamationmark.lock")
                            .foregroundStyle(.orange)
                    }
                    .buttonStyle(.borderless)
                    .help("Без полного доступа часть папок будет пропущена. Нажмите, чтобы открыть настройки.")
                }
                Button {
                    model.chooseFolder()
                } label: {
                    Label("Выбрать папку…", systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderless)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
    }

    /// Picking a row starts a scan of it.
    private var selection: Binding<String?> {
        Binding(
            get: { model.target?.path },
            set: { path in
                guard let path, path != model.target?.path else { return }
                if let volume = model.volumes.first(where: { $0.path == path }) {
                    model.scan(volume: volume)
                } else {
                    model.scan(folder: path)
                }
            }
        )
    }
}

private struct VolumeRow: View {
    let volume: VolumeInfo

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: volume.symbolName)
                .foregroundStyle(.secondary)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 4) {
                Text(volume.name)
                    .lineLimit(1)
                ShareBar(fraction: volume.usedFraction, color: volume.usageColor, height: 5)
                Text("\(Format.bytes(volume.availableCapacity)) свободно из \(Format.bytes(volume.totalCapacity))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 3)
    }
}
