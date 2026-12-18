import AVKit
import UIKit
import SwiftUI

/// 用 AVSampleBufferDisplayLayer 產生「影片畫面」，交給系統子母畫面顯示翻譯文字
final class PiPManager: NSObject, ObservableObject {
    let displayLayer = AVSampleBufferDisplayLayer()
    private var controller: AVPictureInPictureController?
    private var possibleObs: NSKeyValueObservation?
    private var refresh: Timer?
    private var lastFrame: UIImage?

    @Published var isPossible = false
    @Published var isActive = false

    /// 子母畫面按鈕回呼（主執行緒）
    var onPlay: (() -> Void)?          // 按 ▶
    var onPause: (() -> Void)?         // 按 ⏸（自動模式）
    var onSkip: ((Int) -> Void)?       // ⏪ = -1, ⏩ = +1
    var onWillStart: (() -> Void)?     // 子母畫面即將開啟
    /// 目前顯示「暫停」狀態（▶ 圖示）
    var showsPaused = true

    /// 子母畫面比例（寬:高）
    var renderSize = CGSize(width: 960, height: 400)

    func setup() {
        guard controller == nil else { return }
        let s = AVAudioSession.sharedInstance()
        // mixWithOthers：不會打斷其他 App 正在播的影片/音樂
        try? s.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
        try? s.setActive(true)

        displayLayer.videoGravity = .resizeAspect
        let src = AVPictureInPictureController.ContentSource(sampleBufferDisplayLayer: displayLayer,
                                                             playbackDelegate: self)
        let c = AVPictureInPictureController(contentSource: src)
        c.delegate = self
        c.canStartPictureInPictureAutomaticallyFromInline = true   // 回主畫面時自動進入子母畫面
        c.requiresLinearPlayback = false   // 顯示 ⏪ ⏩ 按鈕，拿來切換範圍
        possibleObs = c.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] c, _ in
            let p = c.isPictureInPicturePossible
            DispatchQueue.main.async {
                if self?.isPossible != p { Diag.log(p ? "子母畫面可以開啟" : "子母畫面目前無法開啟", p ? .ok : .warn) }
                self?.isPossible = p
            }
        }
        controller = c

        // 定期重送最後一張，避免畫面被系統判定停住
        refresh = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            guard let self, let img = self.lastFrame else { return }
            self.enqueue(img)
        }
    }

    /// 更新 ▶/⏸ 圖示
    func setPausedIcon(_ paused: Bool) {
        showsPaused = paused
        controller?.invalidatePlaybackState()
    }

    func toggle() {
        guard let c = controller else { return }
        if c.isPictureInPictureActive { c.stopPictureInPicture() } else { c.startPictureInPicture() }
    }

    // MARK: - Rendering

    struct Style {
        var fontSize: CGFloat = 34
        var showOriginal = false
        var dark = true
        var header = ""     // 左上角小字：目前範圍、模式
        var legend: [String] = []   // 三顆系統按鈕（左、中、右）的用途，畫在按鈕下方
        var vertical = false        // 原文是直書：譯文也直書（由右到左一欄一欄）
    }

    /// 系統把三顆按鈕排在浮窗中間一列，約在寬度的 28%、50%、72%
    private static let buttonX: [CGFloat] = [0.28, 0.5, 0.72]

    private static func drawLegend(_ labels: [String], in rect: CGRect, totalWidth: CGFloat, dark: Bool) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping
        let colW = totalWidth * 0.22
        for (i, t) in labels.prefix(3).enumerated() {
            let cx = totalWidth * buttonX[i]
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: dark ? UIColor.systemYellow : UIColor.systemOrange, .paragraphStyle: para]
            ("↑\n" + t as NSString).draw(with: CGRect(x: cx - colW / 2, y: rect.minY, width: colW, height: rect.height),
                                         options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                         attributes: attrs, context: nil)
        }
    }

    func show(translated: String, original: String, style: Style) {
        let img = Self.render(translated: translated, original: original, size: renderSize, style: style)
        lastFrame = img
        enqueue(img)
    }

    static func render(translated: String, original: String, size: CGSize, style: Style) -> UIImage {
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            (style.dark ? UIColor(white: 0.08, alpha: 1) : UIColor.white).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            let fg: UIColor = style.dark ? .white : .black
            let pad: CGFloat = 24
            var box = CGRect(x: pad, y: pad, width: size.width - pad * 2, height: size.height - pad * 2)
            if !style.header.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
                    .foregroundColor: UIColor.systemYellow]
                (style.header as NSString).draw(at: CGPoint(x: pad, y: 10), withAttributes: attrs)
                box.origin.y += 22
                box.size.height -= 22
            }

            if !style.legend.isEmpty {
                // 中間那列留給系統按鈕，下方畫用途；文字只放在按鈕上方
                let legendTop = size.height * 0.66
                drawLegend(style.legend, in: CGRect(x: 0, y: legendTop, width: size.width,
                                                    height: size.height - legendTop - 12), totalWidth: size.width, dark: style.dark)
                box.size.height = size.height * 0.36 - box.minY
            }
            let origs = original.components(separatedBy: "\n").filter { !$0.isEmpty }
            let ts = translated.components(separatedBy: "\n")
            if style.vertical {
                // 原文是直書：譯文也直書，一段一段由右到左排；開「原文＋譯文」時原文小字排在譯文右邊
                let groups: [VGroup]
                if style.showOriginal && !origs.isEmpty && origs.count == ts.count {
                    groups = zip(origs, ts).map { VGroup(original: $0.0, text: $0.1) }
                } else {
                    groups = ts.filter { !$0.isEmpty }.map { VGroup(original: nil, text: $0) }
                }
                drawVerticalGroups(groups, in: box, maxSize: style.fontSize,
                                   minSize: max(style.fontSize * 0.6, 16), color: fg, dropOld: true)
                drawMarker(ctx.cgContext, size: size)
                return
            }
            if style.showOriginal && !origs.isEmpty && origs.count == ts.count {
                // 原文一句（小字、淡色）、譯文一句（大字），看得出翻了哪幾句
                drawPairs(Array(zip(origs, ts)), in: box, maxSize: style.fontSize, color: fg)
                drawMarker(ctx.cgContext, size: size)
                return
            }
            if style.showOriginal && !original.isEmpty {
                let oh = box.height * 0.3
                drawFit(original, in: CGRect(x: box.minX, y: box.minY, width: box.width, height: oh),
                        maxSize: style.fontSize * 0.7, color: fg.withAlphaComponent(0.55))
                box.origin.y += oh + 8
                box.size.height -= oh + 8
            }
            drawFit(translated.isEmpty ? "（等待文字…）" : translated, in: box,
                    maxSize: style.fontSize, color: fg)
            drawMarker(ctx.cgContext, size: size)
        }
    }

    /// 顯示截取的畫面，並把翻譯貼在每塊原文的位置（像相機翻譯那樣）
    func showOverlay(image: UIImage, crop: NormRect, blocks: [OCRBlock], style: Style) {
        let img = Self.renderOverlay(image: image, crop: crop, blocks: blocks, style: style)
        lastFrame = img
        enqueue(img)
    }

    static func renderOverlay(image: UIImage, crop: NormRect, blocks: [OCRBlock], style: Style) -> UIImage {
        let c = crop.clamped
        let iw = image.size.width, ih = image.size.height
        let src = CGRect(x: c.x * iw, y: c.y * ih, width: c.w * iw, height: c.h * ih)
        let outW: CGFloat = 720
        let scale = outW / max(src.width, 1)
        let headerH: CGFloat = 34
        let imgH = min(max((src.height * scale).rounded(), 120), 1600)
        let legendH: CGFloat = style.legend.isEmpty ? 0 : 64
        let size = CGSize(width: outW, height: imgH + headerH + legendH)

        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        fmt.opaque = true
        return UIGraphicsImageRenderer(size: size, format: fmt).image { ctx in
            let cg = ctx.cgContext
            (style.dark ? UIColor(white: 0.08, alpha: 1) : UIColor.white).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))

            // 截圖（只畫選的範圍）
            let area = CGRect(x: 0, y: headerH, width: outW, height: imgH)
            cg.saveGState()
            cg.clip(to: area)
            let sy = imgH / max(src.height, 1)
            image.draw(in: CGRect(x: -src.minX * scale, y: headerH - src.minY * sy,
                                  width: iw * scale, height: ih * sy))
            cg.restoreGState()

            // 每塊翻譯貼回原位
            let bg = style.dark ? UIColor(white: 0.05, alpha: 0.88) : UIColor(white: 1, alpha: 0.92)
            let fg: UIColor = style.dark ? .white : .black
            for b in blocks {
                var r = CGRect(x: (b.box.x * iw - src.minX) * scale,
                               y: headerH + (b.box.y * ih - src.minY) * sy,
                               width: b.box.w * iw * scale,
                               height: b.box.h * ih * sy).insetBy(dx: -4, dy: -3)
                r = r.intersection(area)
                guard !r.isNull, r.width > 4, r.height > 4 else { continue }
                bg.setFill()
                UIBezierPath(roundedRect: r, cornerRadius: 4).fill()
                if style.vertical && b.vertical == true {
                    // 直書的對話框：譯文也直書貼回去
                    drawVerticalGroups([VGroup(original: nil, text: b.text)], in: r.insetBy(dx: 2, dy: 2),
                                       maxSize: max(min(style.fontSize, r.width * 0.8), 12), minSize: 10,
                                       color: fg, dropOld: false)
                    continue
                }
                let maxSize = max(min(style.fontSize, r.height * 0.8), 12)
                drawFit(b.text, in: r.insetBy(dx: 2, dy: 1), maxSize: maxSize, color: fg)
            }

            if legendH > 0 {
                drawLegend(style.legend, in: CGRect(x: 0, y: headerH + imgH + 2, width: outW, height: legendH - 4),
                           totalWidth: outW, dark: style.dark)
            }

            // 上方提示列
            if !style.header.isEmpty {
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.systemFont(ofSize: 20, weight: .semibold),
                    .foregroundColor: UIColor.systemYellow]
                (style.header as NSString).draw(at: CGPoint(x: 16, y: 6), withAttributes: attrs)
            }
            drawMarker(cg, size: size)
        }
    }

    /// 四周畫紫紅色細框，讓廣播擴充認得出這是我們自己的浮窗
    private static func drawMarker(_ cg: CGContext, size: CGSize) {
        let w = OwnFrameMarker.width
        cg.setStrokeColor(UIColor(red: OwnFrameMarker.red, green: OwnFrameMarker.green,
                                  blue: OwnFrameMarker.blue, alpha: 1).cgColor)
        cg.setLineWidth(w)
        cg.stroke(CGRect(origin: .zero, size: size).insetBy(dx: w / 2, dy: w / 2))
    }

    /// 原文、譯文交錯排。字級最多縮到 3/4，還放不下就從最上面的句子開始拿掉（留下靠近浮窗、最新的句子）
    private static func drawPairs(_ all: [(String, String)], in rect: CGRect, maxSize: CGFloat, color: UIColor) {
        let minSize = max(maxSize * 0.75, 18)
        var pairs = all
        var size = maxSize
        func build(_ size: CGFloat) -> NSAttributedString {
            let s = NSMutableAttributedString()
            let pOrig = NSMutableParagraphStyle()
            pOrig.lineBreakMode = .byWordWrapping
            pOrig.paragraphSpacingBefore = size * 0.35
            let pTrans = NSMutableParagraphStyle()
            pTrans.lineBreakMode = .byWordWrapping
            pTrans.paragraphSpacing = 2
            for (i, (o, t)) in pairs.enumerated() {
                if i > 0 { s.append(NSAttributedString(string: "\n")) }
                s.append(NSAttributedString(string: o + "\n", attributes: [
                    .font: UIFont.systemFont(ofSize: max(size * 0.6, 14), weight: .regular),
                    .foregroundColor: color.withAlphaComponent(0.55), .paragraphStyle: pOrig]))
                s.append(NSAttributedString(string: t, attributes: [
                    .font: UIFont.systemFont(ofSize: size, weight: .semibold),
                    .foregroundColor: color, .paragraphStyle: pTrans]))
            }
            return s
        }
        func height(_ a: NSAttributedString) -> CGFloat {
            a.boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                           options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
        }
        var text = build(size)
        while height(text) > rect.height {
            if size > minSize { size = max(size - 2, minSize) }
            else if pairs.count > 1 { pairs.removeFirst() }
            else { break }
            text = build(size)
        }
        text.draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
    }

    // MARK: - 直書

    struct VGroup {
        var original: String?
        var text: String
    }

    /// 直書時標點換成直排用的字形
    static let verticalForms: [Character: Character] = [
        "，": "︐", ",": "︐", "、": "︑", "。": "︒", "：": "︓", ":": "︓", "；": "︔", ";": "︔",
        "！": "︕", "!": "︕", "?": "？",   // 蘋方沒有直排的「︖」，問號用全形的就好
        "「": "﹁", "」": "﹂", "『": "﹃", "』": "﹄", "“": "﹁", "”": "﹂", "‘": "﹃", "’": "﹄",
        "（": "︵", "）": "︶", "(": "︵", ")": "︶", "【": "︻", "】": "︼", "《": "︽", "》": "︾",
        "〈": "︿", "〉": "﹀", "…": "︙", "⋯": "︙", "—": "︱", "―": "︱", "ー": "︱", "－": "︱",
        "～": "︴", "~": "︴",
    ]

    /// 一段文字切成直書的欄：每欄最多 n 個字，遇到換行就換欄
    static func vColumns(_ text: String, perCol n: Int) -> [[Character]] {
        var cols: [[Character]] = []
        var cur: [Character] = []
        for ch in text {
            if ch == "\n" { if !cur.isEmpty { cols.append(cur); cur = [] }; continue }
            if ch.isWhitespace && cur.isEmpty { continue }
            cur.append(verticalForms[ch] ?? ch)
            if cur.count >= n { cols.append(cur); cur = [] }
        }
        if !cur.isEmpty { cols.append(cur) }
        return cols
    }

    private struct VItem {
        var cols: [[Character]]
        var size: CGFloat
        var color: UIColor
        var weight: UIFont.Weight
        var gapAfter: CGFloat
    }

    /// 直書：每段由上往下寫，寫滿一欄換到左邊一欄，段落由右到左排。
    /// 放不下時先縮小字（最小到 minSize），再放不下就從最前面（最右邊）的段落拿掉（dropOld）
    private static func drawVerticalGroups(_ all: [VGroup], in rect: CGRect, maxSize: CGFloat, minSize: CGFloat,
                                           color: UIColor, dropOld: Bool) {
        guard rect.width > 4, rect.height > 4 else { return }
        var groups = all
        var size = maxSize
        func layout(_ s: CGFloat) -> (width: CGFloat, items: [VItem]) {
            var items: [VItem] = []
            var w: CGFloat = 0
            for (gi, g) in groups.enumerated() {
                if let o = g.original, !o.isEmpty {
                    let os = max(s * 0.6, 11)
                    let cols = vColumns(o, perCol: max(1, Int(rect.height / (os * 1.05))))
                    items.append(VItem(cols: cols, size: os, color: color.withAlphaComponent(0.55),
                                       weight: .regular, gapAfter: s * 0.15))
                    w += CGFloat(cols.count) * os * 1.2 + s * 0.15
                }
                let cols = vColumns(g.text, perCol: max(1, Int(rect.height / (s * 1.05))))
                let gap = gi == groups.count - 1 ? 0 : s * 0.6
                items.append(VItem(cols: cols, size: s, color: color, weight: .semibold, gapAfter: gap))
                w += CGFloat(cols.count) * s * 1.2 + gap
            }
            return (w, items)
        }
        var l = layout(size)
        while l.width > rect.width {
            if size > minSize { size = max(size - 2, minSize) }
            else if dropOld && groups.count > 1 { groups.removeFirst() }
            else { break }
            l = layout(size)
        }
        var x = rect.maxX
        for it in l.items {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: it.size, weight: it.weight), .foregroundColor: it.color]
            let colW = it.size * 1.2, cell = it.size * 1.05
            for col in it.cols {
                x -= colW
                if x < rect.minX - 1 { return }   // 放不下的欄不畫
                for (k, ch) in col.enumerated() {
                    let s = String(ch) as NSString
                    let sz = s.size(withAttributes: attrs)
                    s.draw(at: CGPoint(x: x + (colW - sz.width) / 2,
                                       y: rect.minY + CGFloat(k) * cell + (cell - sz.height) / 2),
                           withAttributes: attrs)
                }
            }
            x -= it.gapAfter
        }
    }

    /// 自動縮小字級直到放得下
    private static func drawFit(_ text: String, in rect: CGRect, maxSize: CGFloat, color: UIColor) {
        let para = NSMutableParagraphStyle()
        para.lineBreakMode = .byWordWrapping
        para.lineSpacing = 4
        var size = maxSize
        var attrs: [NSAttributedString.Key: Any] = [:]
        while true {
            attrs = [.font: UIFont.systemFont(ofSize: size, weight: .medium),
                     .foregroundColor: color, .paragraphStyle: para]
            let need = (text as NSString).boundingRect(with: CGSize(width: rect.width, height: .greatestFiniteMagnitude),
                                                       options: [.usesLineFragmentOrigin, .usesFontLeading],
                                                       attributes: attrs, context: nil)
            if need.height <= rect.height || size <= 12 { break }
            size -= 2
        }
        (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
                                attributes: attrs, context: nil)
    }

    private func enqueue(_ image: UIImage) {
        guard let sb = Self.sampleBuffer(from: image) else { return }
        let r = displayLayer.sampleBufferRenderer
        if r.status == .failed { r.flush() }
        r.enqueue(sb)
    }

    static func sampleBuffer(from image: UIImage) -> CMSampleBuffer? {
        guard let cg = image.cgImage else { return nil }
        let w = cg.width, h = cg.height
        var pbOut: CVPixelBuffer?
        let attrs: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA,
                                  attrs as CFDictionary, &pbOut) == kCVReturnSuccess, let pb = pbOut else { return nil }
        CVPixelBufferLockBaseAddress(pb, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(pb), width: w, height: h, bitsPerComponent: 8,
                               bytesPerRow: CVPixelBufferGetBytesPerRow(pb), space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])

        var fmt: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb, formatDescriptionOut: &fmt)
        guard let fmt else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid,
                                        presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
                                        decodeTimeStamp: .invalid)
        var sb: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pb,
                                                 formatDescription: fmt, sampleTiming: &timing, sampleBufferOut: &sb)
        if let sb, let arr = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
           CFArrayGetCount(arr) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(arr, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        return sb
    }
}

extension PiPManager: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
        // 先當作已開啟，讓 App 馬上開始保持背景執行
        DispatchQueue.main.async { self.isActive = true; self.onWillStart?() }
    }
    func pictureInPictureControllerDidStartPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = true }
        Diag.log("子母畫面已開啟", .ok)
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        DispatchQueue.main.async { self.isActive = false }
        Diag.log("子母畫面開不起來：\(error.localizedDescription)", .error)
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
        DispatchQueue.main.async { self.isActive = false }
        Diag.log("子母畫面已關閉")
    }
}

extension PiPManager: AVPictureInPictureSampleBufferPlaybackDelegate {
    func pictureInPictureController(_ c: AVPictureInPictureController, setPlaying playing: Bool) {
        DispatchQueue.main.async {
            if playing { self.onPlay?() } else { self.onPause?() }
        }
    }
    func pictureInPictureControllerTimeRangeForPlayback(_ c: AVPictureInPictureController) -> CMTimeRange {
        // 有限長度才會出現 ⏪ ⏩ 按鈕。
        // 「現在」的播放時間是手機開機到現在的秒數，可能超過一天；範圍要包住現在，
        // 不然系統以為已經播到結尾，⏩ 會變灰、按了沒反應。
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let day = CMTime(seconds: 86_400, preferredTimescale: 1)
        return CMTimeRange(start: CMTimeSubtract(now, day), duration: CMTimeAdd(day, day))
    }
    func pictureInPictureControllerIsPlaybackPaused(_ c: AVPictureInPictureController) -> Bool { showsPaused }
    func pictureInPictureController(_ c: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Diag.log("子母畫面大小變成 \(newRenderSize.width)×\(newRenderSize.height)")
    }
    func pictureInPictureController(_ c: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
                                    completion completionHandler: @escaping () -> Void) {
        let dir = CMTimeGetSeconds(skipInterval) >= 0 ? 1 : -1
        DispatchQueue.main.async { self.onSkip?(dir) }
        completionHandler()
    }
}

/// 把 displayLayer 放進畫面（子母畫面要求圖層必須在視圖階層中）
struct PiPLayerView: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    final class V: UIView {
        var l: CALayer?
        override func layoutSubviews() { super.layoutSubviews(); l?.frame = bounds }
    }
    func makeUIView(context: Context) -> V {
        let v = V()
        v.backgroundColor = .black
        v.layer.addSublayer(layer)
        v.l = layer
        return v
    }
    func updateUIView(_ uiView: V, context: Context) {}
}
