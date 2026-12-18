import SwiftUI
import UIKit

/// 診斷記錄：廣播連線、截圖、辨識、翻譯每一步成功或失敗都記一行。
/// 使用者截圖或複製給開發者，就知道卡在哪一步。只存在這支手機裡，不含金鑰。
@MainActor
final class Diag: ObservableObject {
    static let shared = Diag()

    enum Kind: String, Codable { case info, ok, warn, error }
    struct Entry: Codable, Identifiable {
        var id = UUID()
        var date: Date
        var text: String
        var kind: Kind
    }

    @Published private(set) var entries: [Entry] = []
    private let key = "diagLog"

    private init() {
        if let d = UserDefaults.standard.data(forKey: key),
           let e = try? JSONDecoder().decode([Entry].self, from: d) {
            entries = e
        }
    }

    /// 任何執行緒都可以呼叫
    nonisolated static func log(_ text: String, _ kind: Kind = .info) {
        let now = Date()
        Task { @MainActor in shared.add(Entry(date: now, text: text, kind: kind)) }
    }

    private func add(_ e: Entry) {
        entries.append(e)
        if entries.count > 300 { entries.removeFirst(entries.count - 300) }
        if let d = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(d, forKey: key) }
    }

    func clear() {
        entries.removeAll()
        UserDefaults.standard.removeObject(forKey: key)
    }

    static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM/dd HH:mm:ss"
        return f
    }()

    func text(header: String) -> String {
        header + "\n" + entries.map { "\(Self.timeFmt.string(from: $0.date)) \(Self.mark($0.kind)) \($0.text)" }
            .joined(separator: "\n")
    }

    static func mark(_ k: Kind) -> String {
        switch k {
        case .info: return "・"
        case .ok: return "✅"
        case .warn: return "⚠️"
        case .error: return "❌"
        }
    }
}

/// 診斷頁：上面是目前每一步的狀態，下面是記錄（最新的在上面）
struct DiagnosticsView: View {
    @ObservedObject var m: AppModel
    @ObservedObject var pip: PiPManager
    @ObservedObject var tr: Translator
    @ObservedObject var diag = Diag.shared
    @State private var copied = false

    var body: some View {
        List {
            Section {
                row("子母畫面", pip.isActive ? .ok : (pip.isPossible ? .info : .error),
                    pip.isActive ? "開著" : (pip.isPossible ? "可開啟，目前關著" : "無法開啟"))
                row("螢幕廣播", m.broadcasting ? .ok : .error,
                    m.broadcasting ? "已連線" : "未連線（最後收到訊號：\(m.secondsSinceHeartbeat)）")
                row("主程式連接埠", m.linkStatus.contains("失敗") ? .error : .info, m.linkStatus)
                row("背景保持執行", m.keepAliveOn ? .ok : .info,
                    m.keepAliveOn ? "開著（播放聽不到的靜音）" : "關著（子母畫面和廣播都沒開時不需要）")
                row("在背景被暫停", m.suspendCount == 0 ? .ok : .warn,
                    m.suspendCount == 0 ? "沒有" : "\(m.suspendCount) 次")
                row("擴充收到畫面", m.extFrames > 0 ? .ok : .warn,
                    m.extFrames > 0 ? "\(m.extFrames) 張" : "還沒有")
                if m.extMem > 0 {
                    row("擴充記憶體", m.extMem > 40 ? .warn : .ok,
                        String(format: "%.0f MB（上限約 50 MB）", m.extMem))
                }
                row("辨識方式", .info, m.appOCR ? "主程式辨識" : "擴充內辨識")
                row("上次截取", m.lastCaptureOK == nil ? .info : (m.lastCaptureOK! ? .ok : .error),
                    m.lastCaptureText.isEmpty ? "還沒按過" : m.lastCaptureText)
                row("上次翻譯", m.lastTranslateOK == nil ? .info : (m.lastTranslateOK! ? .ok : .error),
                    m.lastTranslateText.isEmpty ? "還沒翻過" : m.lastTranslateText)
            } header: { Text("目前狀態") } footer: {
                Text("有問題時，截這一頁的圖，或按「複製全部記錄」貼給開發者。記錄只存在這支手機，不含 API 金鑰。")
            }

            Section {
                Button(copied ? "已複製" : "複製全部記錄") {
                    UIPasteboard.general.string = diag.text(header: summary)
                    copied = true
                }
                Button("清除記錄", role: .destructive) { diag.clear(); copied = false }
            }

            Section("記錄（最新的在上面）") {
                if diag.entries.isEmpty {
                    Text("還沒有記錄").foregroundStyle(.secondary)
                }
                ForEach(diag.entries.reversed()) { e in
                    HStack(alignment: .top, spacing: 6) {
                        Text(Diag.mark(e.kind))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(e.text).font(.callout)
                            Text(Diag.timeFmt.string(from: e.date)).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("診斷記錄")
    }

    private var summary: String {
        "PiP翻譯 \(m.versionText)｜iOS \(UIDevice.current.systemVersion)｜子母畫面 \(pip.isActive ? "開" : "關")｜廣播 \(m.broadcasting ? "已連線" : "未連線，最後訊號 \(m.secondsSinceHeartbeat)")｜背景執行 \(m.keepAliveOn ? "開" : "關")｜被暫停 \(m.suspendCount) 次｜引擎 \(m.engine.title)"
    }

    private func row(_ title: String, _ k: Diag.Kind, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(Diag.mark(k))
            Text(title)
            Spacer()
            Text(value).foregroundStyle(.secondary).multilineTextAlignment(.trailing)
        }
        .font(.callout)
    }
}
