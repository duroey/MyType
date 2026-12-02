import AppKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct MiniCPMWindow: View {
    @StateObject private var call = MiniCPMConversation()
    @Environment(AppState.self) private var appState
    @AppStorage("tf_language") private var language = AppLanguage.systemDefault

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("MiniCPM-o 4.5").font(.title2.bold())
                Spacer()
                Text(call.phase.title(AppLanguage(rawValue: language) ?? .en)).foregroundStyle(.secondary)
            }
            if call.phase == .opening || call.phase == .pairing || call.phase == .unavailable {
                Text(L("在同一台 Mac 的浏览器里打开 Colab 笔记本，运行全部单元，再把配对码粘到最后一个单元。", "Open the Colab notebook in a browser on this Mac, run all cells, then paste the pairing code into the last cell."))
                HStack {
                    Button(L("复制配对码", "Copy pairing code")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(call.pairingCode, forType: .string)
                    }.disabled(call.pairingCode.isEmpty)
                    Button(L("导出 Colab 笔记本…", "Export Colab notebook…")) { exportNotebook() }
                }
            }
            if call.pairingCode.isEmpty == false && call.phase != .pairing {
                HStack {
                    if call.phase == .ready {
                        Button(L("开始通话", "Start call")) { call.start() }.disabled(dictationActive)
                    } else if call.phase == .connecting || call.phase == .talking {
                        Button(L("结束通话", "End call")) { call.end() }
                        if call.phase == .talking {
                            Button(L("发送图片…", "Send image…")) { selectImage() }
                        }
                    }
                    if let name = call.imageName { Text(name).lineLimit(1).foregroundStyle(.secondary) }
                }
            }
            if dictationActive {
                Text(L("当前正在口述，结束后即可通话。", "Finish the current dictation to start a call."))
            }
            if let failure = call.failure {
                Text(failure.description).foregroundStyle(.red).textSelection(.enabled)
            }
            if !call.reply.isEmpty {
                ScrollView { Text(call.reply).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: 160)
            }
        }
        .padding(24)
        .frame(minWidth: 440, idealWidth: 490, minHeight: 170)
        .onAppear { call.open() }
        .onDisappear { call.close() }
        .onChange(of: dictationActive) { _, active in
            if active && (call.phase == .talking || call.phase == .connecting) { call.end() }
        }
    }

    private var dictationActive: Bool { appState.barPhase == .preparing || appState.barPhase == .recording }

    private func exportNotebook() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "MyType-MiniCPM-o-4.5.ipynb"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let resource = Bundle.main.url(forResource: "MiniCPMDuplex", withExtension: "ipynb") else { throw CocoaError(.fileNoSuchFile) }
            try Data(contentsOf: resource).write(to: url, options: .atomic)
        } catch { call.failure = .notebook }
    }

    private func selectImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 896]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.78]) else {
            call.failure = .image
            return
        }
        call.attach(jpeg: jpeg, named: url.lastPathComponent)
    }
}
