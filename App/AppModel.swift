import SwiftUI
import Vision

/// 預設翻譯範圍（在子母畫面用 ⏪ ⏩ 切換，不用回到 App）
struct RegionPreset: Identifiable, Equatable {
    let id: Int
    let name: String
    let rect: NormRect?          // nil = 使用者自訂範圍（或跟著浮窗）
    var nearSize: Double = 0     // >0：範圍是子母畫面正上方這個高度（螢幕的比例），由擴充看浮窗位置決定
    var followsWindow: Bool { nearSize > 0 }

    static let all: [RegionPreset] = [
        .init(id: 6, name: "小：浮窗上 1/3", rect: nil, nearSize: 1.0 / 3),
        .init(id: 7, name: "中：浮窗上 1/2", rect: nil, nearSize: 0.5),
        .init(id: 0, name: "大：全螢幕", rect: .full),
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
    let keepAlive = KeepAlive()

    @Published var config = ExtConfig()
    @Published var snapshot: UIImage?
    @Published var lastHeartbeat = Date.distantPast
    @Published var original = ""
    @Published var translated = ""
    @Published var now = Date()
    @Published var busy = false {
        didSet { if busy { beginBackgroundTime() } else { endBackgroundTime() } }
    }
    /// 主程式連接埠的狀態（例如「連接埠已開啟」、「連接埠開啟失敗：…」）。
    /// 有沒有連上只看 broadcasting，這裡不寫「已連上」，免得兩邊說法互相矛盾。
    @Published var linkStatus = "啟動中…" {
        didSet { if linkStatus != oldValue { Diag.log("主程式：\(linkStatus)") } }
    }
    /// App 在背景時有沒有保持執行（播放靜音中）
    @Published var keepAliveOn = false
    /// App 在背景被系統暫停過幾次（應該是 0）
    @Published var suspendCount = 0

    // 診斷頁用
    @Published var extFrames = 0
    @Published var extMem = 0.0
    @Published var lastCaptureOK: Bool?
    @Published var lastCaptureText = ""
    @Published var lastTranslateOK: Bool?
    @Published var lastTranslateText = ""
    /// 擴充在辨識時被系統關掉過（多半是記憶體超過上限）→ 之後改由主程式辨識
    @AppStorage("appOCR") var appOCR = false
    private var ocrPending = false
    private var wasBroadcasting = false
    private var lastTick = Date()
    /// iPhone 正在錄影，但這次錄影從頭到尾都沒收到我們擴充的訊號（多半是控制中心的螢幕錄影，存到照片）
    @Published var otherRecording = false
    private var capturedSince: Date?
    /// 這次錄影期間有沒有收到過我們擴充的訊號（有的話就是我們的廣播，只是連線暫時斷了）
    private var sawExtThisCapture = false
    /// 廣播訊號暫時斷掉時按的鍵：先記著，重新連上後馬上截取
    private var pendingRegion: NormRect?
    private var pendingSince: Date?
    private var lastListenerRestart = Date.distantPast
    private var bgTask: UIBackgroundTaskIdentifier = .invalid
    /// 暫時顯示在子母畫面的提示（例如還沒開始廣播）
    private var notice = ""
    /// 上一次按鍵截取並翻譯好的畫面
    private var overlay: Overlay?

    @AppStorage("engine") var engineRaw = Engine.auto.rawValue
    @AppStorage("fontSize") var fontSize = 34.0
    // 換新的 key：這版預設改成「原文一句、譯文一句」
    @AppStorage("showOriginalPairs") var showOriginal = true
    /// 子母畫面只顯示大字譯文（不放截圖）
    @AppStorage("textOnly") var textOnly = true
    @AppStorage("darkPiP") var darkPiP = true
    /// 原文是直書（漫畫）時，譯文也直書顯示
    @AppStorage("verticalOut") var verticalOut = true
    /// 最近一次辨識的原文大部分是直書
    private var sourceVertical = false
    @AppStorage("pipWide") var pipWide = true
    @AppStorage("manualMode") var manualMode = true
    // 換新的 key：舊版存的是「全螢幕」，這版預設改成最小、最快的「小」
    @AppStorage("sizePresetID") var presetID = 6
    @AppStorage("savedRegion") private var savedRegion = ""
    @AppStorage("interval") private var savedInterval = 0.8
    @AppStorage("langHint") private var savedLangHint = "auto"

    /// 使用者在截圖上框的自訂範圍
    @Published var customRegion = NormRect.default

    private var seq = 0
    private var captureSentAt = Date.distantPast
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
    /// 是否連上＝最近 6 秒內有沒有收到擴充的任何訊息。整個 App 只用這一個判斷。
    /// 用現在的時間算，不用每秒更新的 now（App 剛從背景醒來時 now 可能是舊的）
    var broadcasting: Bool { Date().timeIntervalSince(lastHeartbeat) < 6 }
    var preset: RegionPreset { RegionPreset.all.first { $0.id == presetID } ?? RegionPreset.all[0] }
    /// 目前範圍的矩形；「浮窗上方」由擴充決定，這裡先給全螢幕當備用
    var presetRegion: NormRect { preset.followsWindow ? .full : (preset.rect ?? customRegion) }

    func start() {
        guard !started else { return }
        started = true
        config.interval = savedInterval
        config.langHint = savedLangHint
        config.manual = manualMode
        config.region = presetRegion
        config.nearSize = preset.nearSize

        let dev = UIDevice.current
        Diag.log("App 啟動：\(versionText)，iOS \(dev.systemVersion)")
        if let id = BroadcastButton.extensionBundleID() {
            Diag.log("找到廣播擴充：\(id)", .ok)
        } else {
            Diag.log("App 裡找不到廣播擴充，紅色按鈕選單裡可能不會出現 PiP翻譯（安裝時擴充被拿掉了？）", .error)
        }
        server.onMessage = { [weak self] m in self?.handle(m) }
        server.onStatus = { [weak self] s in self?.linkStatus = s }
        server.onConnected = { [weak self] in self?.pushConfig(); self?.server.send(LinkMessage(type: "resend")) }
        server.onDisconnected = { [weak self] why in
            guard let self else { return }
            Diag.log("和廣播擴充的連線斷了（\(why)），等它重新連上", .warn)
        }
        server.start()

        pip.onPlay = { [weak self] in self?.playPressed() }
        pip.onPause = { [weak self] in self?.pausePressed() }
        pip.onSkip = { [weak self] d in self?.cyclePreset(d) }
        // 子母畫面一要開就先保持背景執行，避免切到別的 App 後馬上被暫停
        pip.onWillStart = { [weak self] in self?.updateKeepAlive(force: true) }
        applyPiPSize()
        pip.setup()
        // 手動模式一直報「播放中」：iOS 只有在播放中才會讓子母畫面的按鈕幾秒後自己消失，
        // 暫停中的話按鈕會一直蓋在畫面上，把譯文擋住
        pip.setPausedIcon(!manualMode && config.paused)
        refreshPiP()

        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    /// 每秒一次：更新時間、偵測廣播中斷、偵測 App 在背景被暫停
    private func tick() {
        let t = Date()
        let gap = t.timeIntervalSince(lastTick)
        if gap > 5 {
            suspendCount += 1
            Diag.log("App 有 \(Int(gap)) 秒沒有執行（在背景被系統暫停，\(keepAliveOn ? "背景保持執行中仍被暫停" : "當時沒有保持背景執行")）", .warn)
            // 暫停期間系統可能收回了連接埠，表面上看不出來，直接重開
            if !broadcasting { restartListener("App 剛從暫停中恢復") }
        }
        lastTick = t
        now = t
        let b = broadcasting
        let captured = UIScreen.main.isCaptured
        if captured {
            if capturedSince == nil { capturedSince = t }
        } else {
            capturedSince = nil
            sawExtThisCapture = false
        }
        // 螢幕正在被錄，這次錄影卻從來沒收到我們擴充的訊號 → 不是 PiP翻譯 的廣播
        let other = captured && !b && !sawExtThisCapture && (capturedSince.map { t.timeIntervalSince($0) > 8 } ?? false)
        if other != otherRecording {
            otherRecording = other
            if other {
                Diag.log("iPhone 正在錄影，但一直沒收到 PiP翻譯 擴充的訊號（多半是控制中心的螢幕錄影，存到照片）", .error)
            }
            refreshPiP()
        }
        // 螢幕在錄、但收不到擴充訊號：每 4 秒重開一次連接埠，讓擴充連得回來
        if captured && !b && t.timeIntervalSince(lastListenerRestart) > 4 {
            restartListener(nil)
        }
        // 按了鍵但當時連線斷了：等 8 秒，還是連不回來才放棄
        if let since = pendingSince, t.timeIntervalSince(since) > 8 {
            pendingSince = nil
            pendingRegion = nil
            busy = false
            failNotConnected("等了 8 秒，廣播還是沒有連回來")
        }
        updateKeepAlive(force: false)
        if b != wasBroadcasting {
            wasBroadcasting = b
            if b {
                Diag.log("螢幕廣播已連線", .ok)
            } else {
                Diag.log("螢幕廣播中斷（超過 6 秒沒收到擴充的訊號）", .error)
                if ocrPending {
                    ocrPending = false
                    busy = false
                    if !appOCR {
                        appOCR = true
                        Diag.log("擴充在辨識文字時被系統關掉，很可能超過系統給擴充的 50MB 記憶體上限。之後改由主程式辨識，請重新開始直播", .error)
                    }
                    lastCaptureOK = false
                    lastCaptureText = "辨識時廣播中斷"
                }
                refreshPiP()
            }
        }
    }

    // MARK: - 子母畫面按鈕 / 捷徑

    /// ▶：手動模式＝用目前大小翻（小／中是浮窗上方那一塊，浮窗到哪翻到哪）；自動模式＝繼續
    func playPressed() {
        Diag.log("按了子母畫面中間鍵")
        if manualMode {
            afterShrink { self.captureNow() }
            pip.setPausedIcon(false)      // 保持「播放中」，按鈕才會自己消失、不擋譯文
        } else {
            config.paused = false
            pushConfig()
            pip.setPausedIcon(false)
            refreshPiP()
        }
    }

    func pausePressed() {
        // 手動模式中間鍵顯示 ⏸，按下去一樣是用目前大小翻
        if manualMode { playPressed(); return }
        config.paused = true
        pushConfig()
        pip.setPausedIcon(true)
        refreshPiP()
    }

    /// 截取目前畫面並翻譯（子母畫面 ▶ ⏪ ⏩、App 內按鈕都走這裡）
    /// region 沒給就用目前選的大小／範圍；小、中由擴充看浮窗位置決定範圍
    func captureNow(_ region: NormRect? = nil) {
        let near = region == nil && preset.followsWindow
        let r = near ? NormRect.full : (region ?? presetRegion)
        guard broadcasting else {
            if UIScreen.main.isCaptured && !otherRecording {
                // 螢幕還在錄（廣播多半還在跑），只是訊號暫時斷了：重開連接埠，等它連回來就馬上截取
                Diag.log("按鍵時收不到廣播訊號（最後一次是 \(secondsSinceHeartbeat)），重新連線中，連上就截取", .warn)
                pendingRegion = region
                pendingSince = Date()
                restartListener(nil)
                notice = ""
                busy = true
                refreshPiP()
                return
            }
            failNotConnected(UIScreen.main.isCaptured ? "錄影中，但不是 PiP翻譯 的廣播" : "螢幕沒有在廣播")
            return
        }
        notice = ""
        busy = true
        lastTranslateOK = nil
        refreshPiP()
        Diag.log("送出截取指令（\(region == NormRect.full ? "全螢幕" : preset.name)，\(appOCR ? "主程式辨識" : "擴充辨識")）")
        captureSentAt = Date()
        server.send(LinkMessage(type: "capture", region: r, appOCR: appOCR, nearSize: near ? preset.nearSize : nil))
        // 沒回應時恢復標題，並告訴使用者
        let sent = captureSentAt
        DispatchQueue.main.asyncAfter(deadline: .now() + 12) { [weak self] in
            guard let self, self.busy, self.captureSentAt == sent else { return }
            Diag.log("截取指令送出 12 秒都沒有回應", .error)
            self.lastCaptureOK = false
            self.lastCaptureText = "沒有回應"
            self.ocrPending = false
            self.busy = false
            self.notice = "廣播沒有回應，請回到 PiP翻譯 確認「螢幕廣播」顯示已連線"
            self.refreshPiP()
        }
    }

    /// 廣播連不上時：記錄原因，在子母畫面告訴使用者怎麼做
    private func failNotConnected(_ why: String) {
        Diag.log("沒辦法截取：\(why)（最後收到擴充訊號：\(secondsSinceHeartbeat)）", .error)
        lastCaptureOK = false
        lastCaptureText = "廣播未連線"
        notice = otherRecording
            ? "iPhone 在錄影，但收不到 PiP翻譯 的訊號。如果開的是控制中心的「螢幕錄影」，點最上面的紅點停止，再回 PiP翻譯 按紅色按鈕 → 選 PiP翻譯。"
            : "螢幕廣播沒有在跑，翻不了。回到 PiP翻譯 按紅色「開始螢幕廣播」→ 在清單裡選 PiP翻譯 → 開始直播。"
        refreshPiP()
    }

    /// 例如「3 秒前」「還沒收到過」
    var secondsSinceHeartbeat: String {
        lastHeartbeat == .distantPast ? "還沒收到過" : "\(Int(Date().timeIntervalSince(lastHeartbeat))) 秒前"
    }

    private func restartListener(_ why: String?) {
        lastListenerRestart = Date()
        if let why { Diag.log("重新開啟連接埠（\(why)）") }
        server.restart()
    }

    /// 子母畫面開著、廣播在跑、或正在等截取時，讓 App 在背景繼續執行
    private func updateKeepAlive(force: Bool) {
        let need = force || pip.isActive || broadcasting || UIScreen.main.isCaptured || pendingSince != nil
        keepAlive.set(need)
        keepAliveOn = keepAlive.running
    }

    /// 截取＋翻譯期間跟系統多要一點背景時間（保險，萬一靜音播放被別的 App 打斷）
    private func beginBackgroundTime() {
        guard bgTask == .invalid else { return }
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "capture") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTime() }
        }
    }

    private func endBackgroundTime() {
        guard bgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(bgTask)
        bgTask = .invalid
    }

    /// 子母畫面輪替的三種大小：小（浮窗上 1/3）→ 中（浮窗上 1/2）→ 大（全螢幕）
    static let sizeOrder = [6, 7, 0]

    /// ⏩ 換大一級、⏪ 換小一級（到底就停在那一級）。手動模式換完馬上翻；自動模式只換大小
    func cyclePreset(_ d: Int) {
        Diag.log(d > 0 ? "按了子母畫面右邊鍵（換大一級）" : "按了子母畫面左邊鍵（換小一級）")
        let list = Self.sizeOrder
        let next: Int
        if let i = list.firstIndex(of: presetID) {
            next = list[min(max(i + d, 0), list.count - 1)]
        } else {
            // 目前是在 App 裡選的其他範圍：右鍵從「小」開始，左鍵也回到「小」
            next = list[0]
        }
        presetID = next
        applyPreset()
        if manualMode { afterShrink { self.captureNow() } } else { refreshPiP() }
    }

    func applyPreset() {
        config.region = presetRegion
        config.nearSize = preset.nearSize
        pushConfig()
    }

    func setManual(_ m: Bool) {
        manualMode = m
        if !m {
            overlay = nil
            // 即時翻譯預設跟著浮窗走
            if !preset.followsWindow { presetID = 6 }
            config.region = presetRegion
            config.nearSize = preset.nearSize
        }
        config.manual = m
        config.paused = false
        pushConfig()
        pip.setPausedIcon(false)
        refreshPiP()
    }

    // MARK: - 設定

    func setForeground(_ fg: Bool) {
        if fg != config.appForeground { Diag.log(fg ? "回到 PiP翻譯 畫面" : "PiP翻譯 進入背景") }
        config.appForeground = fg
        if fg && !broadcasting { restartListener("回到 App 時沒有連線") }
        if !fg { updateKeepAlive(force: false) }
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

    /// 平常（等待、翻譯中）用扁的小畫面；翻好後換成接近正方形的大畫面，
    /// 子母畫面會跟著變高（拉到最寬時約半個螢幕），字也比較大
    var smallPiPSize: CGSize { pipWide ? CGSize(width: 960, height: 400) : CGSize(width: 720, height: 540) }
    static let bigPiPSize = CGSize(width: 720, height: 830)
    /// 子母畫面現在是不是大畫面
    private(set) var pipIsBig = false
    /// 按鍵後先縮回小畫面、等縮好才截取，範圍才會在原本浮窗的上方
    private var shrinking = false

    func applyPiPSize() {
        pip.renderSize = pipIsBig ? Self.bigPiPSize : smallPiPSize
    }

    /// 手動模式按鍵：浮窗是大畫面時先縮回去，等 0.8 秒縮好再做
    private func afterShrink(_ action: @escaping () -> Void) {
        guard manualMode, pipIsBig else { action(); return }
        shrinking = true
        refreshPiP()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            self?.shrinking = false
            action()
        }
    }

    var header: String {
        let mode: String
        if manualMode {
            if pendingSince != nil { return "廣播訊號中斷，重新連線中…" }
            if busy { return "辨識中…" }
            if lastTranslateOK == false { return "翻譯失敗，顯示原文（詳見 App 的診斷記錄）" }
            if broadcasting { return "已連線　\(preset.name)" }
            return otherRecording ? "錄影中，但收不到 PiP翻譯 的訊號" : "螢幕廣播未連線"
        }
        mode = config.paused ? "已暫停" : "自動"
        return "\(preset.name)　\(mode)　左右鍵換大小"
    }

    func refreshPiP() {
        let placeholder = manualMode ? "把浮窗拖到要翻的字下面，點一下浮窗、按中間鍵翻譯" : ""
        // 翻好的結果用大畫面；即時模式一直用大畫面（大小一直變的話，浮窗上方的範圍也會跟著跳）
        let translating = translated.isEmpty || translated == "翻譯中…"
        let big = !manualMode || (notice.isEmpty && !busy && !shrinking && !translating)
        if big != pipIsBig {
            pipIsBig = big
            Diag.log(big ? "子母畫面放大顯示結果" : "子母畫面縮回小畫面")
        }
        applyPiPSize()
        var style = PiPManager.Style(fontSize: fontSize, showOriginal: showOriginal, dark: darkPiP, header: header)
        // 系統按鈕圖示改不了（左右是 10 秒圖示），在按鈕下方標出用途
        if manualMode { style.legend = ["換小一級", "翻「\(preset.name)」", "換大一級"] }
        // 提示文字一律橫書；只有真的翻譯結果才跟著原文直書
        style.vertical = verticalOut && sourceVertical && notice.isEmpty && !translated.isEmpty
        if notice.isEmpty, manualMode, !textOnly, let o = overlay {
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
        if UIScreen.main.isCaptured { sawExtThisCapture = true }
        switch m.type {
        case "hello", "heartbeat":
            let wasDown = !broadcasting
            lastHeartbeat = Date()
            // 回話給擴充：擴充 5 秒沒收到主程式的訊息就會自己重連
            server.send(LinkMessage(type: "ack"))
            if let f = m.frames { extFrames = f }
            if let mm = m.mem {
                if mm > 40 && extMem <= 40 { Diag.log(String(format: "擴充記憶體 %.0f MB，接近 50 MB 上限", mm), .warn) }
                extMem = mm
            }
            if m.type == "hello" { Diag.log("擴充打招呼：已收到 \(m.frames ?? 0) 張畫面", .ok) }
            if wasDown && !notice.isEmpty { notice = ""; refreshPiP() }
            if pendingSince != nil {
                let r = pendingRegion
                pendingSince = nil
                pendingRegion = nil
                Diag.log("廣播重新連上，執行剛才按的截取", .ok)
                captureNow(r)
            }
        case "log":
            if let t = m.info { Diag.log("擴充：" + t) }
        case "ocrStart":
            lastHeartbeat = Date()
            ocrPending = true
            if let mm = m.mem { extMem = mm }
        case "captured":
            lastHeartbeat = Date()
            ocrPending = false
            if let mm = m.mem { extMem = mm }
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
            sourceVertical = m.vertical ?? false
            translated = paras.isEmpty ? "" : "翻譯中…"   // 不要讓新原文配到上一次的譯文
            if paras.isEmpty {
                translated = manualMode ? "（範圍內沒有找到英文或日文）" : ""
                refreshPiP()
                return
            }
            Task {
                let t0 = Date()
                let out = await translator.translate(paras, lang: lang, engine: engine)
                guard mySeq == self.seq else { return }   // 已有更新的結果
                self.noteTranslation(start: t0)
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
            lastCaptureOK = false
            lastCaptureText = "擴充沒有畫面"
            Diag.log("截取失敗：擴充沒有可用的畫面", .error)
            notice = "還沒拿到畫面：先在要翻譯的 App 裡捲動一下，再按一次"
            refreshPiP()
            return
        }
        snapshot = img
        let crop = m.region ?? .full
        if m.appOCR == true {
            // 擴充只送截圖，由主程式辨識
            Diag.log(String(format: "收到截圖（%.0f KB），主程式辨識中…", Double(d.count) / 1024))
            let hint = config.langHint
            Task.detached(priority: .userInitiated) {
                let t0 = Date()
                var blocks: [OCRBlock] = []
                var err: String?
                if let cg = img.cgImage {
                    let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
                    do {
                        blocks = try TextOCR.blocks(handler: handler, image: CIImage(cgImage: cg), ci: CIContext(),
                                                    region: crop, langHint: hint, cpuOnly: true,
                                                    log: { Diag.log($0) })
                    } catch { err = error.localizedDescription }
                } else { err = "截圖格式無法讀取" }
                let ms = Int(Date().timeIntervalSince(t0) * 1000)
                let lang = TextOCR.detectLang(blocks.map(\.text).joined(separator: "\n"))
                await MainActor.run {
                    if let err { Diag.log("主程式辨識失敗：\(err)", .error) }
                    self.showCaptured(img: img, crop: crop, blocks: blocks, lang: lang, ms: ms, seq: mySeq)
                }
            }
            return
        }
        showCaptured(img: img, crop: crop, blocks: m.blocks ?? [], lang: m.lang, ms: m.ms, seq: mySeq)
    }

    private func showCaptured(img: UIImage, crop: NormRect, blocks raw: [OCRBlock], lang ocrLang: String?, ms: Int?, seq mySeq: Int) {
        guard mySeq == seq else { return }
        // 子母畫面已由擴充靠紫紅框排除；這裡只再擋掉明顯是我們自己顯示的字
        let blocks = raw.filter { !isOwnOutput($0.text, strict: false) }
        let msText = ms.map { "，\($0) 毫秒" } ?? ""
        Diag.log("辨識完成：找到 \(blocks.count) 段文字\(msText)", blocks.isEmpty ? .warn : .ok)
        lastCaptureOK = true
        lastCaptureText = "\(blocks.count) 段文字\(msText)"
        original = blocks.map(\.text).joined(separator: "\n")
        sourceVertical = TextOCR.mostlyVertical(blocks)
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
        if textOnly { translated = "翻譯中…" }
        refreshPiP()
        let lang = config.langHint == "auto" ? (ocrLang ?? "en") : config.langHint
        let t0 = Date()
        Task {
            let out = await translator.translate(blocks.map(\.text), lang: lang, engine: engine)
            guard mySeq == self.seq else { return }   // 已有更新的結果
            self.noteTranslation(start: t0)
            self.busy = false
            self.translated = out.joined(separator: "\n")
            var done = blocks
            for i in done.indices where i < out.count { done[i].text = out[i] }
            self.overlay = Overlay(image: img, crop: crop, blocks: done)
            self.refreshPiP()
        }
    }

    /// 記下這次翻譯用了哪個引擎、花多久、有沒有失敗
    private func noteTranslation(start: Date) {
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        let fail = translator.lastFailure
        if fail.isEmpty && translator.lastFromCache {
            Diag.log("翻譯完成：這些句子之前翻過，直接用記住的結果（沒有連網），\(ms) 毫秒", .ok)
            lastTranslateOK = true
            lastTranslateText = "之前翻過，用記住的結果"
        } else if fail.isEmpty {
            let warn = translator.lastError
            Diag.log("翻譯完成：\(translator.lastEngineUsed)，\(ms) 毫秒" + (warn.isEmpty ? "" : "（\(warn)）"), .ok)
            lastTranslateOK = true
            lastTranslateText = "\(translator.lastEngineUsed)，\(ms) 毫秒"
        } else {
            Diag.log("翻譯失敗，顯示原文：\(fail)", .error)
            lastTranslateOK = false
            lastTranslateText = fail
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
