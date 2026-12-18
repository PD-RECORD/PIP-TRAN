import Foundation
import CoreGraphics
import Network

/// 主程式與「螢幕廣播擴充」之間透過本機 127.0.0.1 TCP 溝通。
/// 不使用 App Group，免得側載工具（Sideloadly 等）處理 entitlement 出問題。
enum Link {
    static let port: UInt16 = 47_321
    static let queue = DispatchQueue(label: "pipxlate.link")
}

/// 正規化矩形（0~1，左上角為原點，以「螢幕直立後」的畫面為準）
struct NormRect: Codable, Equatable {
    var x: Double
    var y: Double
    var w: Double
    var h: Double

    static let `default` = NormRect(x: 0.05, y: 0.35, w: 0.9, h: 0.3)
    static let full = NormRect(x: 0, y: 0, w: 1, h: 1)

    var clamped: NormRect {
        var r = self
        r.w = min(max(r.w, 0.02), 1)
        r.h = min(max(r.h, 0.02), 1)
        r.x = min(max(r.x, 0), 1 - r.w)
        r.y = min(max(r.y, 0), 1 - r.h)
        return r
    }
}

struct ExtConfig: Codable, Equatable {
    var region: NormRect = .default
    var interval: Double = 0.8        // OCR 最短間隔（秒）
    var langHint: String = "auto"     // auto / en / ja
    var appForeground: Bool = true    // 主程式在前景時暫停 OCR
    var manual: Bool = true           // true：只在按 ▶ / 捷徑時截取；false：持續自動翻譯
    var paused: Bool = false          // 自動模式下暫停
    var nearSize: Double = 0          // 自動模式：>0＝範圍跟著子母畫面，翻浮窗上方這個高度（螢幕的比例）
}

/// 一塊辨識出來的文字與它在整個螢幕上的位置（左上角為原點，0~1）
struct OCRBlock: Codable, Equatable {
    var text: String
    var box: NormRect
    var vertical: Bool? = nil         // true：原文是直書（漫畫對話框），譯文也可以直書顯示
}

struct LinkMessage: Codable {
    var type: String                  // hello / heartbeat / ocr / snapshot / config / requestSnapshot / capture / captured / log / ocrStart
    var paragraphs: [String]? = nil
    var lang: String? = nil
    var image: Data? = nil            // JPEG（JSON 內會自動 base64）
    var config: ExtConfig? = nil
    var region: NormRect? = nil       // capture：要辨識的範圍；captured：實際辨識的範圍
    var blocks: [OCRBlock]? = nil     // captured：每塊文字與位置（用來把翻譯貼回原位）
    var info: String? = nil           // log：擴充寫給診斷頁的一行記錄
    var mem: Double? = nil            // hello / heartbeat / captured：擴充用掉的記憶體（MB）
    var frames: Int? = nil            // hello / heartbeat：擴充至今收到幾張畫面
    var ms: Int? = nil                // captured：辨識花了幾毫秒
    var appOCR: Bool? = nil           // capture：true＝只回傳清楚的截圖，由主程式辨識
    var vertical: Bool? = nil         // ocr：大部分原文是直書
    var nearSize: Double? = nil       // capture：>0＝範圍由擴充依子母畫面的位置決定，翻浮窗上方這個高度
}

/// 子母畫面四周畫的紫紅色細框。廣播錄到整個螢幕時，靠這個顏色找出浮窗位置，
/// 把浮窗裡自己的翻譯排除，不會被當成要翻的字。
enum OwnFrameMarker {
    static let width: CGFloat = 12
    static let red: CGFloat = 1, green: CGFloat = 0, blue: CGFloat = 1
}

/// 以換行分隔 JSON 的雙向連線包裝
final class LinkConnection {
    let conn: NWConnection
    var onMessage: ((LinkMessage) -> Void)?
    var onState: ((NWConnection.State) -> Void)?
    private var buffer = Data()
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(_ conn: NWConnection) { self.conn = conn }

    func start() {
        conn.stateUpdateHandler = { [weak self] st in self?.onState?(st) }
        conn.start(queue: Link.queue)
        receive()
    }

    func cancel() { conn.cancel() }

    func send(_ msg: LinkMessage) {
        guard var data = try? encoder.encode(msg) else { return }
        data.append(0x0A)
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = self.buffer.subdata(in: self.buffer.startIndex..<nl)
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    if let m = try? self.decoder.decode(LinkMessage.self, from: line) {
                        self.onMessage?(m)
                    }
                }
                if self.buffer.count > 8 << 20 { self.buffer.removeAll() }
            }
            if done || err != nil {
                self.conn.cancel()
                return
            }
            self.receive()
        }
    }
}
