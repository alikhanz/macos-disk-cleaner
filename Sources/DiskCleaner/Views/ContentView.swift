import DiskCleanerCore
import SwiftUI

struct ContentView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 230, ideal: 260, max: 340)
        } detail: {
            Group {
                switch model.phase {
                case .idle:
                    WelcomeView()
                case .scanning:
                    ScanProgressView()
                case .ready:
                    ResultsView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(model.target?.title ?? "Disk Cleaner")
        .sheet(item: $model.deletionRequest, onDismiss: { model.deletionSheetDismissed() }) { request in
            DeletionSheet(request: request)
        }
        .alert(item: $model.alert) { alert in
            Alert(title: Text(alert.title), message: Text(alert.message), dismissButton: .default(Text("OK")))
        }
        .overlay(alignment: .bottom) {
            if let message = model.busyMessage {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(message)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .shadow(radius: 8, y: 2)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy, value: model.busyMessage)
        .task {
            // `open -a "Disk Cleaner" --args --scan <path>` starts scanning right away.
            let arguments = ProcessInfo.processInfo.arguments
            if let index = arguments.firstIndex(of: "--scan"), index + 1 < arguments.count {
                model.scan(folder: (arguments[index + 1] as NSString).expandingTildeInPath)
            }
        }
    }
}
