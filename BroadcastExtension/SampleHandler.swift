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
    private var lastParagraphs: [String] = []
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
    private var heartbeat: DispatchSourceTimer?
    private lazy var ci = CIContext(options: [.cacheIntermediates: false])

    // MARK: - Broadcast lifecycle

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        broadcastStart = CACurrentMediaTime()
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
            client?.send(LinkMessage(type: "heartbeat"))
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
        heartbeat?.cancel()
        client?.cancel()
    }

    // MARK: - Link

    private func connect() {
        connectStarted = CACurrentMediaTime()
        let c = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Link.port)!, using: .tcp)
        let lc = LinkConnection(c)
        lc.onMessage = { [weak self] m in self?.handle(m) }
        lc.onState = { [weak self, weak lc] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.connected = true
                self.everConnected = true
                self.lastLinkError = ""
                lc?.send(LinkMessage(type: "hello"))
                // 重新連上時補送最新結果
                if !self.lastParagraphs.isEmpty {
                    lc?.send(LinkMessage(type: "ocr", paragraphs: self.lastParagraphs, lang: self.lastLang))
                }
            case .failed(let e), .waiting(let e):
                self.lastLinkError = e.localizedDescription
                fallthrough
            case .cancelled:
                self.connected = false
                if self.client === lc {
                    self.client = nil
                    lc?.cancel()
                }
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
            captureNow(m.region)
        default: break
        }
    }

    private func sendLastCapture() {
        lock.lock(); let d = lastCapture; lock.unlock()
        if let d { client?.send(LinkMessage(type: "snapshot", image: d)) }
    }

    /// 按鍵截取：拿最新一張畫面辨識指定範圍，回傳縮圖＋每塊文字的位置
    private func captureNow(_ region: NormRect?) {
        lock.lock()
        guard let l = latest, !busy else { lock.unlock(); return }
        let pb = l.0, o = l.1
        busy = true
        let cfg = config
        lock.unlock()
        let r = (region ?? cfg.region).clamped
        work.async { [weak self] in
            guard let self else { return }
            autoreleasepool {
                let blocks = self.ocrBlocks(pb, o, region: r, langHint: cfg.langHint)
                let jpg = self.jpeg(pb, o, width: 720)
                let lang = Self.detectLang(blocks.map(\.text).joined(separator: "\n"))
                self.lock.lock(); if let jpg { self.lastCapture = jpg }; self.lock.unlock()
                self.client?.send(LinkMessage(type: "captured", lang: lang, image: jpg, region: r, blocks: blocks))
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
        let cfg = config
        // 只有「自動連續翻譯」模式才會定時辨識
        let needOCR = !cfg.appForeground && !cfg.manual && !cfg.paused
            && now - lastOCR >= max(cfg.interval, 0.3)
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

    private func jpeg(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation, width: CGFloat) -> Data? {
        var img = CIImage(cvPixelBuffer: pb).oriented(o)
        let scale = width / max(img.extent.width, 1)
        img = img.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        return ci.jpegRepresentation(of: img, colorSpace: cs,
                                     options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.7])
    }

    /// 自動連續模式：只回傳段落文字
    private func recognizeAuto(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation, _ cfg: ExtConfig) {
        let blocks = ocrBlocks(pb, o, region: cfg.region.clamped, langHint: cfg.langHint)
        let paragraphs = blocks.map(\.text)
        let joined = paragraphs.joined(separator: "\n")
        guard joined != lastSentText else { return }
        lastSentText = joined
        lastParagraphs = paragraphs
        lastLang = Self.detectLang(joined)
        if connected {
            client?.send(LinkMessage(type: "ocr", paragraphs: paragraphs, lang: lastLang))
        } else {
            lastSentText = ""   // 沒送出，下次再送
        }
    }

    // MARK: - OCR

    /// 辨識範圍內的文字，排除子母畫面自己（紫紅框內），合併成段落，位置換成整個螢幕座標（左上為原點）
    private func ocrBlocks(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation,
                           region r: NormRect, langHint: String) -> [OCRBlock] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        switch langHint {
        case "en": req.recognitionLanguages = ["en-US"]
        default:   req.recognitionLanguages = ["ja-JP", "en-US"]
        }
        // Vision 座標原點在左下
        req.regionOfInterest = CGRect(x: r.x, y: 1 - r.y - r.h, width: r.w, height: r.h)

        let handler = VNImageRequestHandler(cvPixelBuffer: pb, orientation: o, options: [:])
        do { try handler.perform([req]) } catch { return [] }

        let own = findOwnWindow(pb, o)
        let lines: [(String, CGRect)] = (req.results ?? []).compactMap { obs in
            guard let c = obs.topCandidates(1).first, c.confidence > 0.3 else { return nil }
            // boundingBox 是相對於 regionOfInterest、左下原點 → 換成整個畫面、左上原點
            let b = obs.boundingBox
            let x = r.x + Double(b.minX) * r.w
            let w = Double(b.width) * r.w
            let h = Double(b.height) * r.h
            let y = r.y + (1 - Double(b.maxY)) * r.h
            let box = CGRect(x: x, y: y, width: w, height: h)
            if let own, own.contains(CGPoint(x: box.midX, y: box.midY)) { return nil }
            return (c.string, box)
        }
        return Self.group(lines)
    }

    /// 在縮小的畫面裡找紫紅色細框（子母畫面），回傳它的範圍（0~1、左上原點）
    private func findOwnWindow(_ pb: CVPixelBuffer, _ o: CGImagePropertyOrientation) -> CGRect? {
        var img = CIImage(cvPixelBuffer: pb).oriented(o)
        let w = 160.0
        let s = w / max(img.extent.width, 1)
        img = img.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let e = img.extent.integral
        let W = Int(e.width), H = Int(e.height)
        guard W > 0, H > 0, W * H < 1_000_000 else { return nil }
        var buf = [UInt8](repeating: 0, count: W * H * 4)
        ci.render(img, toBitmap: &buf, rowBytes: W * 4, bounds: e, format: .RGBA8,
                  colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        var minX = W, minY = H, maxX = -1, maxY = -1, n = 0
        for y in 0..<H {
            for x in 0..<W {
                let i = (y * W + x) * 4
                let rr = buf[i], g = buf[i + 1], b = buf[i + 2]
                if rr > 180 && b > 180 && g < 90 {
                    n += 1
                    minX = min(minX, x); maxX = max(maxX, x)
                    minY = min(minY, y); maxY = max(maxY, y)
                }
            }
        }
        guard n >= 12, maxX > minX, maxY > minY else { return nil }
        // CIImage 的點陣圖第一列是畫面最上方
        let pad = 2.0
        return CGRect(x: (Double(minX) - pad) / Double(W), y: (Double(minY) - pad) / Double(H),
                      width: (Double(maxX - minX) + pad * 2) / Double(W),
                      height: (Double(maxY - minY) + pad * 2) / Double(H))
    }

    // MARK: - Text helpers

    /// 把上下相鄰、左右有重疊的行合併成一塊（段落），位置取聯集
    static func group(_ lines: [(String, CGRect)]) -> [OCRBlock] {
        let sorted = lines.sorted { $0.1.minY < $1.1.minY }
        var blocks: [(lines: [String], box: CGRect, last: CGRect)] = []
        for (text, box) in sorted {
            if let i = blocks.lastIndex(where: { b in
                let gap = box.minY - b.last.maxY
                let h = max(b.last.height, box.height)
                let overlap = box.minX < b.last.maxX && box.maxX > b.last.minX
                return overlap && gap < h * 0.9 && gap > -h * 0.5
            }) {
                blocks[i].lines.append(text)
                blocks[i].box = blocks[i].box.union(box)
                blocks[i].last = box
            } else {
                blocks.append((lines: [text], box: box, last: box))
            }
        }
        return blocks.compactMap { b in
            let t = joinLines(b.lines)
            guard !t.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return OCRBlock(text: t, box: NormRect(x: Double(b.box.minX), y: Double(b.box.minY),
                                                   w: Double(b.box.width), h: Double(b.box.height)))
        }
    }

    static func joinLines(_ ls: [String]) -> String {
        var out = ""
        for l in ls {
            let t = l.trimmingCharacters(in: .whitespaces)
            if out.isEmpty { out = t; continue }
            if out.hasSuffix("-") { out.removeLast(); out += t }
            else if isCJK(out.last) || isCJK(t.first) { out += t }
            else { out += " " + t }
        }
        return out
    }

    static func isCJK(_ c: Character?) -> Bool {
        guard let s = c?.unicodeScalars.first?.value else { return false }
        return (0x3000...0x30FF).contains(s) || (0x3400...0x9FFF).contains(s) || (0xFF00...0xFFEF).contains(s)
    }

    static func detectLang(_ s: String) -> String {
        var kana = 0, han = 0, latin = 0
        for u in s.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF: kana += 1
            case 0x3400...0x9FFF: han += 1
            case 0x41...0x5A, 0x61...0x7A: latin += 1
            default: break
            }
        }
        if kana > 0 || han > latin { return "ja" }
        return "en"
    }
}
