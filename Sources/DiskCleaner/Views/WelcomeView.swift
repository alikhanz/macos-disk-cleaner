import DiskCleanerCore
import SwiftUI

struct WelcomeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        ScrollView {
            VStack(spacing: 30) {
                VStack(spacing: 12) {
                    Image(systemName: "chart.pie.fill")
                        .font(.system(size: 60))
                        .foregroundStyle(.tint)
                        .symbolRenderingMode(.hierarchical)
                    Text("Что занимает место на диске?")
                        .font(.largeTitle.weight(.semibold))
                    Text("Выберите диск или папку. Disk Cleaner найдёт папки и файлы, которые занимают больше всего места, и даст удалить ненужное прямо отсюда.")
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 540)
                }

                LazyVGrid(columns: [GridItem(.adaptive(minimum: 250, maximum: 320), spacing: 16)], spacing: 16) {
                    ForEach(model.volumes) { volume in
                        VolumeCard(volume: volume)
                    }
                }
                .frame(maxWidth: 860)

                HStack(spacing: 12) {
                    Button {
                        model.scan(folder: NSHomeDirectory())
                    } label: {
                        Label("Домашняя папка", systemImage: "house")
                    }
                    Button {
                        model.chooseFolder()
                    } label: {
                        Label("Выбрать папку…", systemImage: "folder")
                    }
                }
                .controlSize(.large)

                if !model.hasFullDiskAccess {
                    FullDiskAccessNote()
                        .frame(maxWidth: 620)
                }
            }
            .padding(40)
            .frame(maxWidth: .infinity)
        }
    }
}

private struct VolumeCard: View {
    @Environment(AppModel.self) private var model
    let volume: VolumeInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: volume.symbolName)
                    .font(.title2)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(volume.name).font(.headline).lineLimit(1)
                    Text(volume.path).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            ShareBar(fraction: volume.usedFraction, color: volume.usageColor, height: 8)
            HStack {
                Text("Занято \(Format.bytes(volume.usedCapacity))")
                Spacer()
                Text("Свободно \(Format.bytes(volume.availableCapacity))")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            Button {
                model.scan(volume: volume)
            } label: {
                Text("Сканировать").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.separator))
    }
}

struct FullDiskAccessNote: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "lock.shield")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                Text("Для полного анализа нужен «Полный доступ к диску»")
                    .font(.headline)
                Text("Без него macOS не даст заглянуть в почту, Safari, данные других приложений и Корзину, а при сканировании домашней папки может несколько раз спросить разрешение. Включите Disk Cleaner в «Конфиденциальность и безопасность → Полный доступ к диску» и перезапустите приложение.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Открыть настройки") { model.openFullDiskAccessSettings() }
                    .padding(.top, 2)
            }
        }
        .padding(16)
        .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.orange.opacity(0.3)))
    }
}
