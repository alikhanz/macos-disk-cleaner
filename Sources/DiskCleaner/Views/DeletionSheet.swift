import DiskCleanerCore
import SwiftUI

struct DeletionSheet: View {
    @Environment(AppModel.self) private var model
    let request: DeletionRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: request.permanently ? "exclamationmark.triangle.fill" : "trash.fill")
                    .font(.system(size: 34))
                    .foregroundStyle(request.permanently ? Color.red : Color.accentColor)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text(title)
                        .font(.headline)
                    Text(explanation)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            List {
                // Every item, however many: this list is exactly what will be deleted.
                ForEach(request.items) { item in
                    HStack(spacing: 8) {
                        EntryIcon(entry: item)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(Format.visibleName(item.name)).lineLimit(1).truncationMode(.middle)
                            Text(Format.visibleName((item.path as NSString).deletingLastPathComponent))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.head)
                        }
                        Spacer()
                        Text(Format.bytes(item.size))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
            .frame(height: min(260, CGFloat(request.items.count) * 40 + 12))

            if unreadableInside > 0 {
                Label("Внутри выбранных папок есть \(Format.plural(unreadableInside, "папка", "папки", "папок")) без доступа: их содержимое не учтено в размере и, скорее всего, удалить его не получится.",
                      systemImage: "lock.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Отменить", role: .cancel) {
                    model.deletionRequest = nil
                }
                .keyboardShortcut(.cancelAction)

                Button(role: .destructive) {
                    model.performDeletion(request)
                } label: {
                    Text(request.permanently ? "Удалить навсегда" : "Переместить в Корзину")
                }
                .buttonStyle(.borderedProminent)
                .tint(request.permanently ? .red : .accentColor)
                // A permanent deletion must be a deliberate click, never a stray Return.
                .keyboardShortcut(request.permanently ? nil : .defaultAction)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private var unreadableInside: Int {
        request.items.compactMap(\.node).reduce(0) { $0 + $1.unreadableCount }
    }

    private var countText: String {
        if request.items.count == 1 { return "«\(Format.visibleName(request.items[0].name))»" }
        return Format.plural(request.items.count, "объект", "объекта", "объектов")
    }

    private var title: String {
        request.permanently ? "Удалить навсегда \(countText)?" : "Переместить в Корзину \(countText)?"
    }

    private var explanation: String {
        let size = Format.bytes(request.totalSize)
        if request.permanently {
            return "Будет удалено \(size) (по данным сканирования). Объекты не попадут в Корзину, восстановить их будет нельзя."
        }
        return "Всего \(size). Объекты можно будет вернуть из Корзины. Место на диске освободится после очистки Корзины."
    }
}
