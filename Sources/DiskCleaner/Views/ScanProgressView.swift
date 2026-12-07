import DiskCleanerCore
import SwiftUI

struct ScanProgressView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let progress = model.progress
        VStack(spacing: 24) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 54))
                .foregroundStyle(.tint)
                .symbolEffect(.pulse, options: .repeating)

            Text("Сканирование «\(model.target?.title ?? "")»")
                .font(.title2.weight(.semibold))

            VStack(spacing: 6) {
                if let volume = model.target?.volume, volume.usedCapacity > 0 {
                    let fraction = min(1, Double(progress.bytes) / Double(volume.usedCapacity))
                    ProgressView(value: fraction)
                    Text("≈ \(Format.percent(fraction)) от занятого места")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                }
            }
            .frame(width: 440)

            HStack(spacing: 12) {
                StatTile(value: Format.count(progress.files), label: "файлов")
                StatTile(value: Format.count(progress.directories), label: "папок")
                StatTile(value: Format.bytes(progress.bytes), label: "найдено")
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    StatTile(value: Format.duration(context.date.timeIntervalSince(model.scanStartedAt)),
                             label: "прошло")
                }
            }

            Text(progress.currentPath.isEmpty ? " " : progress.currentPath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 600)

            Button("Отменить") { model.cancelScan() }
                .keyboardShortcut(.cancelAction)
                .controlSize(.large)
        }
        .padding(40)
    }
}

private struct StatTile: View {
    let value: String
    let label: String

    var body: some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.title3.weight(.semibold).monospacedDigit())
                .contentTransition(.numericText())
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(minWidth: 110)
        .padding(.vertical, 10)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }
}
