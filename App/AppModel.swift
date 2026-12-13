import SwiftUI

/// 預設翻譯範圍（在子母畫面用 ⏪ ⏩ 切換，不用回到 App）
struct RegionPreset: Identifiable, Equatable {
    let id: Int
    let name: String
    let rect: NormRect?          // nil = 使用者自訂範圍

    static let all: [RegionPreset] = [
        .init(id: 0, name: "全螢幕", rect: .full),
        .init(id: 1, name: "上半部", rect: NormRect(x: 0, y: 0, w: 1, h: 0.5)),
        .init(id: 2, name: "下半部", rect: NormRect(x: 0, y: 0.5, w: 1, h: 0.5)),
        .init(id: 3, name: "字幕區", rect: NormRect(x: 0, y: 0.7, w: 1, h: 0.3)),
        .init(id: 4, name: "中間", rect: NormRect(x: 0, y: 0.3, w: 1, h: 0.4)),
        .init(id: 5, name: "自訂", rect: nil),
    ]
}

/// 按鍵截取的結果：整個畫面的縮圖、辨識範圍、每塊文字（翻好後換成中文）
struct Overlay {
    var image: UIImage
    var crop: NormRect
    var blocks: [OCRBlock]
}

@MainActor
final class AppModel: ObservableObject {
    static weak var shared: AppModel?

    let server = LinkServer()
    let translator = Translator()
    let pip = PiPManager()

    @Published var config = ExtConfig()
    @Published var snapshot: UIImage?
    @Published var lastHeartbeat = Date.distantPast
    @Published var original = ""
    @Published var translated = ""
    @Published var now = Date()
    @Published var busy = false
    /// 主程式這端的連線狀態（例如「等待廣播連線」、「連接埠開啟失敗：…」）
    @Published var linkStatus = "啟動中…"
    /// 暫時顯示在子母畫面的提示（例如還沒開始廣播）
    private var notice = ""
    /// 上一次按鍵截取並翻譯好的畫面
    private var overlay: Overlay?

    @AppStorage("engine") var engineRaw = Engine.auto.rawValue
    @AppStorage("fontSize") var fontSize = 34.0
    @AppStorage("showOriginal") var showOriginal = false
    @AppStorage("darkPiP") var darkPiP = true
    @AppStorage("pipWide") var pipWide = true
    @AppStorage("manualMode") var manualMode = true
    @AppStorage("presetID") var presetID = 0
    @AppStorage("savedRegion") private var savedRegion = ""
    @AppStorage("interval") private var savedInterval = 0.8
    @AppStorage("langHint") private var savedLangHint = "auto"

    /// 使用者在截圖上框的自訂範圍
    @Published var customRegion = NormRect.default

    private var seq = 0
    private var started = false

    init() {
        if let d = savedRegion.data(using: .utf8), let r = try? JSONDecoder().decode(NormRect.self, from: d) {
            customRegion = r
        }
        AppModel.shared = self
    }

    /// 例如「1.1（第 15 版）」；版號由 GitHub Actions 的編譯次數自動帶入
    var versionText: String {
        let i = Bundle.main.infoDictionary
        let v = i?["CFBundleShortVersionString"] as? String ?? "?"
        let b = i?["CFBundleVersion"] as? String ?? "?"
        return "\(v)（第 \(b) 版）"
    }

    var engine: Engine { Engine(rawValue: engineRaw) ?? .auto }
    var broadcasting: Bool { now.timeIntervalSince(lastHeartbeat) < 6 }
    var preset: RegionPreset { RegionPreset.all.first { $0.id == presetID } ?? RegionPreset.all[0] }

    func start() {
        guard !started else { return }
        started = true
        config.interval = savedInterval
        config.langHint = savedLangHint
        config.manual = manualMode
        config.region = preset.rect ?? customRegion

        server.onMessage = { [weak self] m in self?.handle(m) }
        server.onStatus = { [weak self] s in self?.linkStatus = s }
        server.onConnected = { [weak self] in self?.pushConfig(); self?.server.send(LinkMessage(type: "resend")) }
        server.start()

        pip.onPlay = { [weak self] in self?.playPressed() }
        pip.onPause = { [weak self] in self?.pausePressed() }
        pip.onSkip = { [weak self] d in self?.cyclePreset(d) }
        applyPiPSize()
        pip.setup()
        pip.setPausedIcon(manualMode || config.paused)
        refreshPiP()

        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.now = Date() }
        }
    }

    // MARK: - 子母畫面按鈕 / 捷徑

    /// ▶：手動模式＝全螢幕截取翻譯；自動模式＝繼續
    func playPressed() {
        if manualMode {
            captureNow(.full)
            pip.setPausedIcon(true)       // 保持 ▶ 圖示，方便下一次再按
        } else {
            config.paused = false
            pushConfig()
            pip.setPausedIcon(false)
            refreshPiP()
        }
    }

    func pausePressed() {
        if manualMode { pip.setPausedIcon(true); return }
        config.paused = true
        pushConfig()
        pip.setPausedIcon(true)
        refreshPiP()
    }

    /// 截取目前畫面並翻譯（子母畫面 ▶ ⏪ ⏩、App 內按鈕都走這裡）
    /// region 沒給就用目前選的範圍
    func captureNow(_ region: NormRect? = nil) {
        guard broadcasting else {
            notice = "螢幕廣播沒有在跑，翻不了。回到 PiP翻譯 按紅色按鈕 → 選 PiP翻譯 → 開始直播。iPhone 的「螢幕錄影」開著時不能同時廣播，要先停掉。"
            refreshPiP()
            return
        }
        notice = ""
        busy = true
        refreshPiP()
        server.send(LinkMessage(type: "capture", region: region ?? preset.rect ?? customRegion))
        // 沒回應時恢復標題，並告訴使用者
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, self.busy else { return }
            self.busy = false
            self.notice = "廣播沒有回應，請回到 PiP翻譯 確認「螢幕廣播」顯示已連線"
            self.refreshPiP()
        }
    }

    /// 手動模式：⏩ 換到下一個範圍並翻譯，⏪ 用目前範圍再翻一次
    /// 自動模式：⏪ ⏩ 切換範圍
    func cyclePreset(_ d: Int) {
        if manualMode {
            if d > 0 {
                // ▶ 已經是全螢幕，所以 ⏩ 只在其他範圍之間輪流
                let list = RegionPreset.all.filter { $0.id != 0 }
                let i = list.firstIndex { $0.id == presetID } ?? -1
                presetID = list[(i + 1) % list.count].id
                applyPreset()
            }
            captureNow()
            return
        }
        let n = RegionPreset.all.count
        let i = RegionPreset.all.firstIndex { $0.id == presetID } ?? 0
        presetID = RegionPreset.all[((i + d) % n + n) % n].id
        applyPreset()
        refreshPiP()
    }

    func applyPreset() {
        config.region = preset.rect ?? customRegion
        pushConfig()
    }

    func setManual(_ m: Bool) {
        manualMode = m
        if !m { overlay = nil }
        config.manual = m
        config.paused = false
        pushConfig()
        pip.setPausedIcon(m)
        refreshPiP()
    }

    // MARK: - 設定

    func setForeground(_ fg: Bool) {
        config.appForeground = fg
        if fg { server.start() }
        pushConfig()
    }

    /// 使用者在截圖上拖拉框選 → 切到「自訂」
    func customRegionChanged() {
        if let d = try? JSONEncoder().encode(customRegion) { savedRegion = String(data: d, encoding: .utf8) ?? "" }
        presetID = 5
        applyPreset()
    }

    func configChanged() {
        savedInterval = config.interval
        savedLangHint = config.langHint
        pushConfig()
    }

    func pushConfig() {
        server.send(LinkMessage(type: "config", config: config))
    }

    func requestSnapshot() { server.send(LinkMessage(type: "requestSnapshot")) }

    func applyPiPSize() {
        pip.renderSize = pipWide ? CGSize(width: 960, height: 400) : CGSize(width: 720, height: 540)
    }

    var header: String {
        let mode: String
        if manualMode {
            if busy { return "辨識中…" }
            return broadcasting ? "已連線　範圍：\(preset.name)" : "螢幕廣播未連線"
        }
        mode = config.paused ? "已暫停" : "自動"
        return "範圍：\(preset.name)　\(mode)　⏪⏩ 換範圍"
    }

    func refreshPiP() {
        let placeholder = manualMode ? "點一下浮窗叫出按鈕，按中間 ▶ 翻譯整個畫面" : ""
        var style = PiPManager.Style(fontSize: fontSize, showOriginal: showOriginal, dark: darkPiP, header: header)
        // 系統按鈕圖示改不了（左右是 10 秒圖示），在按鈕下方標出用途
        if manualMode { style.legend = ["再翻「\(preset.name)」", "全螢幕翻譯", "換範圍翻譯"] }
        if notice.isEmpty, manualMode, let o = overlay {
            pip.showOverlay(image: o.image, crop: o.crop, blocks: o.blocks, style: style)
            return
        }
        let text = !notice.isEmpty ? notice : (translated.isEmpty ? placeholder : translated)
        // 文字畫面只有在提示／等待時才畫按鈕說明，有譯文時把空間留給譯文
        if notice.isEmpty && !translated.isEmpty { style.legend = [] }
        pip.show(translated: text, original: notice.isEmpty ? original : "",
                 style: style)
    }

    // MARK: - 收到擴充的資料

    private func handle(_ m: LinkMessage) {
        switch m.type {
        case "hello", "heartbeat":
            let wasDown = !broadcasting
            lastHeartbeat = Date()
            if wasDown && !notice.isEmpty { notice = ""; refreshPiP() }
        case "captured":
            lastHeartbeat = Date()
            handleCaptured(m)
        case "snapshot":
            lastHeartbeat = Date()
            if let d = m.image, let img = UIImage(data: d) { snapshot = img }
        case "ocr":
            lastHeartbeat = Date()
            busy = false
            notice = ""
            let paras = (m.paragraphs ?? []).filter { !isOwnOutput($0) }
            let lang = config.langHint == "auto" ? (m.lang ?? "en") : config.langHint
            seq += 1
            let mySeq = seq
            original = paras.joined(separator: "\n")
            if paras.isEmpty {
                translated = manualMode ? "（範圍內沒有找到英文或日文）" : ""
                refreshPiP()
                return
            }
            Task {
                let out = await translator.translate(paras, lang: lang, engine: engine)
                guard mySeq == self.seq else { return }   // 已有更新的結果
                self.translated = out.joined(separator: "\n")
                self.refreshPiP()
            }
        default: break
        }
    }

    /// 按鍵截取的結果：先顯示縮圖，翻好後把中文貼回每塊原文的位置
    private func handleCaptured(_ m: LinkMessage) {
        seq += 1
        let mySeq = seq
        guard let d = m.image, let img = UIImage(data: d) else {
            busy = false
            notice = "截取失敗，請再按一次"
            refreshPiP()
            return
        }
        snapshot = img
        let crop = m.region ?? .full
        // 子母畫面已由擴充靠紫紅框排除；這裡只再擋掉明顯是我們自己顯示的字
        let blocks = (m.blocks ?? []).filter { !isOwnOutput($0.text, strict: false) }
        original = blocks.map(\.text).joined(separator: "\n")
        if blocks.isEmpty {
            busy = false
            overlay = Overlay(image: img, crop: crop, blocks: [])
            notice = "（範圍內沒有找到英文或日文）"
            refreshPiP()
            return
        }
        notice = ""
        busy = true
        overlay = Overlay(image: img, crop: crop, blocks: blocks)   // 翻譯好之前先顯示原文
        refreshPiP()
        let lang = config.langHint == "auto" ? (m.lang ?? "en") : config.langHint
        Task {
            let out = await translator.translate(blocks.map(\.text), lang: lang, engine: engine)
            guard mySeq == self.seq else { return }   // 已有更新的結果
            self.busy = false
            self.translated = out.joined(separator: "\n")
            var done = blocks
            for i in done.indices where i < out.count { done[i].text = out[i] }
            self.overlay = Overlay(image: img, crop: crop, blocks: done)
            self.refreshPiP()
        }
    }

    /// 子母畫面本身也會被錄到；把「看起來是我們自己顯示的中文」濾掉
    private func isOwnOutput(_ p: String, strict: Bool = true) -> Bool {
        if p.contains("範圍：") || p.contains("⏪") || p.contains("⏩") { return true }
        var kana = 0, han = 0, latin = 0
        for u in p.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF: kana += 1
            case 0x3400...0x9FFF: han += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        guard kana == 0, han > 0, han > latin * 2 else { return false }
        // 純漢字：如果大部分字都出現在目前翻譯結果裡，就是我們自己的輸出
        let mine = Set(translated)
        let chars = p.filter { !$0.isWhitespace && !$0.isPunctuation }
        guard !chars.isEmpty else { return true }
        let hit = chars.filter { mine.contains($0) }.count
        if !strict && translated.isEmpty { return false }
        return Double(hit) / Double(chars.count) > 0.6 || translated.isEmpty
    }
}
