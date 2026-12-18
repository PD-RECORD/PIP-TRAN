import ReplayKit
import Vision
import CoreImage
import Network

/// 螢幕廣播擴充：平常只記住最新一張畫面、什麼都不做（幾乎不耗電）；
/// 按 ▶ / ⏪⏩ 時才拿那一張做 Vision OCR（英/日），連同縮圖與文字位置傳給主程式。
/// 「自動連續翻譯」模式才會定時辨識。
/// 注意：此擴充記憶體上限約 50MB，所以一次只處理一張畫面。
class SampleHandler: RPBroadcastSampleHandler {

    private let work = DispatchQueue(label: "pipxlate.ocr", qos: .userInitiated)
    private let lock = NSLock()
    private var busy = false
    private var lastOCR: CFTimeInterval = 0

    private var config = ExtConfig()
    private var lastSentText = ""
    private var lastNearDesc = ""     // 即時模式：上一次記錄的範圍，變了才寫進診斷記錄
    private var lastParagraphs: [String] = []
    private var lastVertical = false
    private var lastLang = "en"

    /// 上一次按鍵截取的畫面（JPEG），主程式用來讓使用者框自訂範圍
    private var lastCapture: Data?

    /// 最新一張畫面（ReplayKit 畫面不變時不會送新影格，所以要留著給「截取」用）
    private var latest: (CVPixelBuffer, CGImagePropertyOrientation)?

    private var client: LinkConnection?
    private var connected = false
    private var everConnected = false
    private var connectStarted: CFTimeInterval = 0
    private var broadcastStart: CFTimeInterval = 0
    private var lastLinkError = ""
    /// 最後一次收到主程式任何訊息的時間（主程式每收到一次心跳就回一個 ack）
    private var lastFromApp: CFTimeInterval = 0
    private var heartbeat: DispatchSourceTimer?
    private var frameCount = 0
    private var attempts = 0
    /// 還沒連上前的記錄，連上後一次補送給主程式的診斷頁
    private var pendingLogs: [String] = []
    private lazy var ci = CIContext(options: [.cacheIntermediates: false])

    // MARK: - Broadcast lifecycle

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        broadcastStart = CACurrentMediaTime()
        log(String(format: "擴充已啟動（記憶體 %.0f MB）", currentMemoryMB()))
        Link.queue.async { self.connect() }
        let t = DispatchSource.makeTimerSource(queue: Link.queue)
        t.schedule(deadline: .now() + 1, repeating: 1)
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        heartbeat = t
    }

    /// 每秒檢查一次：已連線就送心跳；沒連上就重連；一直連不上就用系統提示告訴使用者原因
    private func tick() {
        let now = CACurrentMediaTime()
        if connected {
            // 連線表面上還在，但主程式 5 秒沒回話：多半是主程式在背景被系統暫停、連線被收回。
            // 不等系統通知，直接關掉重連，主程式恢復後馬上就能連回來。
            if now - lastFromApp > 5 {
                pendingLogs.append("主程式 \(Int(now - lastFromApp)) 秒沒有回應，擴充重新連線")
                dropConnection()
                connect()
                return
            }
            lock.lock(); let n = frameCount; lock.unlock()
            client?.send(LinkMessage(type: "heartbeat", mem: currentMemoryMB(), frames: n))
            return
        }
        // 卡在「準備中」超過 3 秒也當作失敗，重新連
        if let c = client, now - connectStarted > 3 {
            client = nil
            c.cancel()
        }
        if client == nil { connect() }
        if !everConnected && now - broadcastStart > 20 {
            heartbeat?.cancel()
            let why = lastLinkError.isEmpty ? "沒有回應" : lastLinkError
            finishBroadcastWithError(NSError(domain: "PiPTranslator", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "連不到 PiP翻譯主程式（\(why)）。請先打開 PiP翻譯，停在主畫面，再從 App 裡的紅色按鈕開始直播。"
            ]))
        }
    }

    override func broadcastFinished() {
        Link.queue.sync { if connected { client?.send(LinkMessage(type: "log", info: "廣播已結束")) } }
        heartbeat?.cancel()
        client?.cancel()
    }

    // MARK: - Link

    /// 寫一行診斷記錄；還沒連上就先存著
    private func log(_ s: String) {
        Link.queue.async {
            if self.connected, let c = self.client {
                c.send(LinkMessage(type: "log", info: s))
            } else {
                self.pendingLogs.append(s)
                if self.pendingLogs.count > 20 { self.pendingLogs.removeFirst() }
            }
        }
    }

    /// 從任何執行緒送訊息給主程式（client 只在 Link.queue 上讀寫）
    private func sendToApp(_ m: LinkMessage) {
        Link.queue.async { self.client?.send(m) }
    }

    /// 關掉目前的連線（在 Link.queue 上呼叫）
    private func dropConnection() {
        connected = false
        let c = client
        client = nil
        c?.cancel()
    }

    private func connect() {
        connectStarted = CACurrentMediaTime()
        attempts += 1
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Link.port)!, using: .tcp)
        let lc = LinkConnection(c)
        lc.onMessage = { [weak self] m in
            self?.lastFromApp = CACurrentMediaTime()
            self?.handle(m)
        }
        lc.onState = { [weak self, weak lc] st in
            // 舊的連線晚到的狀態不要影響目前這條
            guard let self, let lc, self.client === lc else { return }
            switch st {
            case .ready:
                self.connected = true
                self.lastFromApp = CACurrentMediaTime()
                self.everConnected = true
                self.lastLinkError = ""
                self.lock.lock(); let n = self.frameCount; self.lock.unlock()
                lc.send(LinkMessage(type: "hello", mem: currentMemoryMB(), frames: n))
                let secs = Int(CACurrentMediaTime() - self.broadcastStart)
                lc.send(LinkMessage(type: "log", info: "擴充連上主程式（啟動後 \(secs) 秒、第 \(self.attempts) 次嘗試）"))
                for l in self.pendingLogs { lc.send(LinkMessage(type: "log", info: l)) }
                self.pendingLogs.removeAll()
                // 重新連上時補送最新結果
                if !self.lastParagraphs.isEmpty {
                    lc.send(LinkMessage(type: "ocr", paragraphs: self.lastParagraphs, lang: self.lastLang,
                                        vertical: self.lastVertical))
                }
            case .failed(let e), .waiting(let e):
                if self.lastLinkError != e.localizedDescription {
                    self.pendingLogs.append("擴充連不到主程式：\(e.localizedDescription)")
                }
                self.lastLinkError = e.localizedDescription
                fallthrough
            case .cancelled:
                if self.connected {
                    self.pendingLogs.append("和主程式的連線斷了，重新連線中")
                }
                self.dropConnection()
            default: break
            }
        }
        client = lc
        lc.start()
    }

    private func handle(_ m: LinkMessage) {
        switch m.type {
        case "config":
            if let c = m.config {
                lock.lock()
                let wasForeground = config.appForeground
                config = c
                lock.unlock()
                if c.appForeground && !wasForeground { sendLastCapture() }
            }
        case "requestSnapshot":
            sendLastCapture()
        case "resend":
            lastSentText = ""
        case "capture":
            captureNow(m.region, appOCR: m.appOCR ?? false, nearSize: m.nearSize ?? 0)
        default: break
        }
    }

    private func sendLastCapture() {
        lock.lock(); let d = lastCapture; lock.unlock()
        if let d { client?.send(LinkMessage(type: "snapshot", image: d)) }
    }

    /// 按鍵截取：拿最新一張畫面辨識指定範圍，回傳縮圖＋每塊文字的位置。
    /// appOCR＝true 時不在擴充裡辨識（擴充記憶體上限約 50MB），只回傳清楚的截圖給主程式辨識。
    private func captureNow(_ region: NormRect?, appOCR: Bool, nearSize: Double) {
        lock.lock()
        guard let l = latest else {
            lock.unlock()
            log("收到截取指令，但擴充還沒收到任何畫面（畫面沒變化時系統不會送畫面，動一下螢幕再試）")
            client?.send(LinkMessage(type: "captured"))
            return
        }
        guard !busy else { lock.unlock(); log("收到截取指令，但上一張還在辨識，這次略過"); return }
        let pb = l.0, o = l.1
        busy = true
        let cfg = config
        lock.unlock()
        let given = (region ?? cfg.region).clamped
        work.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let t0 = CACurrentMediaTime()
                var r = given
                if nearSize > 0 {
                    // 依子母畫面現在的位置決定範圍
                    let own = TextOCR.findOwnWindow(CIImage(cvPixelBuffer: pb).oriented(o), ci: self.ci)
                    if let near = TextOCR.regionNear(window: own, size: nearSize) {
                        r = near.rect
                        self.log(String(format: "%@：高 %.0f%%～%.0f%%、寬 %.0f%%～%.0f%%", near.name,
                                                  near.rect.y * 100, (near.rect.y + near.rect.h) * 100,
                                                  near.rect.x * 100, (near.rect.x + near.rect.w) * 100))
                    } else {
                        self.log("畫面裡找不到子母畫面（或浮窗上下都沒有空間），改翻全螢幕")
                        r = .full
                    }
                }
                if appOCR {
                    let w = min(1170, CGFloat(CVPixelBufferGetWidth(pb)))
                    let jpg = self.jpeg(pb, o, width: w, quality: 0.8)
                    self.lock.lock(); if let jpg { self.lastCapture = jpg }; self.lock.unlock()
                    self.sendToApp(LinkMessage(type: "captured", image: jpg, region: r,
                                                  mem: currentMemoryMB(), appOCR: true))
                } else {
                    // 先通知主程式「開始辨識」：如果擴充在辨識時被系統關掉，主程式才知道原因
                    self.sendToApp(LinkMessage(type: "ocrStart", mem: currentMemoryMB()))
                    var blocks: [OCRBlock] = []
                    do {
                        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: o, options: [:])
                        blocks = try TextOCR.blocks(handler: handler, image: CIImage(cvPixelBuffer: pb).oriented(o),
                                                    ci: self.ci, region: r, langHint: cfg.langHint,
                                                    log: { [weak self] in self?.log($0) })
                    } catch {
                        self.log("辨識失敗：\(error.localizedDescription)")
                    }
                    let ms = Int((CACurrentMediaTime() - t0) * 1000)
                    let jpg = self.jpeg(pb, o, width: 720, quality: 0.7)
                    let lang = TextOCR.detectLang(blocks.map(\.text).joined(separator: "\n"))
                    self.lock.lock(); if let jpg { self.lastCapture = jpg }; self.lock.unlock()
                    self.sendToApp(LinkMessage(type: "captured", lang: lang, image: jpg, region: r, blocks: blocks,
                                                  mem: currentMemoryMB(), ms: ms))
                }
            }
            self.lock.lock(); self.busy = false; self.lock.unlock()
        }
    }

    // MARK: - Frames

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video else { return }

        var orientation = CGImagePropertyOrientation.up
        if let n = CMGetAttachment(sampleBuffer, key: RPVideoSampleOrientationKey as CFString, attachmentModeOut: nil) as? NSNumber,
           let o = CGImagePropertyOrientation(rawValue: n.uint32Value) {
            orientation = o
        }
        guard let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let now = CACurrentMediaTime()
        lock.lock()
        latest = (pb, orientation)          // 只記住最新一張，不做任何處理
        frameCount += 1
        let first = frameCount == 1
        let cfg = config
        // 只有「自動連續翻譯」模式才會定時辨識
        let needOCR = !cfg.appForeground && !cfg.manual && !cfg.paused
            && now - lastOCR >= max(cfg.interval, 0.3)
        if first {
            log("擴充收到第一張畫面（\(CVPixelBufferGetWidth(pb))×\(CVPixelBufferGetHeight(pb))）")
        }
        if busy || !needOCR { lock.unlock(); return }
        busy = true
        lastOCR = now
        lock.unlock()

        work.async { [weak self] in
            guard let self else { return }
            autoreleasepool { self.recognizeAuto(pb, orientation, cfg) }
            self.lock.lock(); self.busy = false; self.lock.unlock()
        }
    }

    private func jpeg(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation, width: CGFloat, quality: CGFloat) -> Data? {
        var img = CIImage(cvPixelBuffer: pb).oriented(o)
        let scale = width / max(img.extent.width, 1)
        img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return ci.jpegRepresentation(of: img, colorSpace: cs,
                                     options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality])
    }

    /// 自動連續模式：只回傳段落文字
    private func recognizeAuto(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation, _ cfg: ExtConfig) {
        var region = cfg.region.clamped
        if cfg.nearSize > 0 {
            // 跟著子母畫面：每次都依浮窗現在的位置決定範圍；找不到浮窗就先不翻
            let own = TextOCR.findOwnWindow(CIImage(cvPixelBuffer: pb).oriented(o), ci: ci)
            guard let near = TextOCR.regionNear(window: own, size: cfg.nearSize) else {
                if lastNearDesc != "none" { lastNearDesc = "none"; log("即時模式：畫面裡找不到子母畫面，先不翻") }
                return
            }
            region = near.rect
            let desc = String(format: "%@：高 %.0f%%～%.0f%%、寬 %.0f%%～%.0f%%", near.name,
                              near.rect.y * 100, (near.rect.y + near.rect.h) * 100,
                              near.rect.x * 100, (near.rect.x + near.rect.w) * 100)
            if desc != lastNearDesc { lastNearDesc = desc; log("即時模式範圍　" + desc) }
        }
        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: o, options: [:])
        let blocks = (try? TextOCR.blocks(handler: handler, image: CIImage(cvPixelBuffer: pb).oriented(o),
                                          ci: ci, region: region, langHint: cfg.langHint)) ?? []
        let paragraphs = blocks.map(\.text)
        let joined = paragraphs.joined(separator: "\n")
        guard joined != lastSentText else { return }
        lastSentText = joined
        lastParagraphs = paragraphs
        lastVertical = TextOCR.mostlyVertical(blocks)
        lastLang = TextOCR.detectLang(joined)
        if connected {
            sendToApp(LinkMessage(type: "ocr", paragraphs: paragraphs, lang: lastLang, vertical: lastVertical))
        } else {
            lastSentText = ""   // 沒送出，下次再送
        }
    }
}
