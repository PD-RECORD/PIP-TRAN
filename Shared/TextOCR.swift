import Foundation
import Vision
import CoreImage

/// 文字辨識（廣播擴充和主程式共用）：辨識範圍內的英文／日文，排除子母畫面自己，合併成段落。
/// 座標一律換成整個畫面、左上為原點、0~1。
enum TextOCR {

    /// handler：已經設好方向的 Vision handler；image：同一張畫面（已轉正），用來找子母畫面的紫紅框
    static func blocks(handler: VNImageRequestHandler, image: CIImage, ci: CIContext,
                       region r: NormRect, langHint: String, cpuOnly: Bool = false,
                       log: ((String) -> Void)? = nil) throws -> [OCRBlock] {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        // 主程式在背景時不能用 GPU，只用 CPU 比較保險
        if cpuOnly { req.usesCPUOnly = true }
        switch langHint {
        case "en": req.recognitionLanguages = ["en-US"]
        default:   req.recognitionLanguages = ["ja-JP", "en-US"]
        }
        // Vision 座標原點在左下
        req.regionOfInterest = CGRect(x: r.x, y: 1 - r.y - r.h, width: r.w, height: r.h)
        try handler.perform([req])

        let own = findOwnWindow(image, ci: ci)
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
        // 直書日文（漫畫）：Vision 直接讀會讀成亂碼，另外排成橫書再讀。
        // 讀到的直書範圍內，原本那次辨識的結果丟掉。
        guard langHint != "en" else { return group(lines) }
        let vertical = VerticalJA.read(image: image, ci: ci, region: r, exclude: own, cpuOnly: cpuOnly, log: log)
        guard !vertical.isEmpty else { return group(lines) }
        let vBoxes = vertical.map { CGRect(x: $0.box.x, y: $0.box.y, width: $0.box.w, height: $0.box.h) }
        let rest = lines.filter { l in
            let area = max(Double(l.1.width * l.1.height), 1e-9)
            return !vBoxes.contains { v in
                let i = v.intersection(l.1)
                return !i.isNull && Double(i.width * i.height) / area > 0.3
            }
        }
        return group(rest) + vertical
    }

    /// 「浮窗上方」範圍：子母畫面正上方、寬度跟著浮窗的一塊，高度＝螢幕的 size（例如 1/3）。
    /// 子母畫面是不透明的，蓋住的字拍不到，所以翻緊貼在它上面的那一段。
    /// 浮窗上方空間不夠時改翻它下方。找不到浮窗回傳 nil。
    static func regionNear(window w: CGRect?, size: Double) -> (rect: NormRect, name: String)? {
        guard let w else { return nil }
        // 寬度＝浮窗左右各多留一點；太窄（不到半個螢幕）時以浮窗為中心放寬到一半，免得句子被切斷
        let margin = 0.06
        var x0 = max(0, Double(w.minX) - margin), x1 = min(1, Double(w.maxX) + margin)
        if x1 - x0 < 0.5 {
            let c = (x0 + x1) / 2
            x0 = min(max(0, c - 0.25), 0.5); x1 = x0 + 0.5
        }
        let band = min(max(size, 0.1), 1)
        let top = Double(w.minY), bottom = Double(w.maxY)
        // 上方至少要有一半的高度可用，不然改翻下方（浮窗貼在最上面時）
        if top >= min(band / 2, 0.08) || top >= 1 - bottom {
            let y0 = max(0, top - band)
            guard top - y0 > 0.03 else { return nil }
            return (NormRect(x: x0, y: y0, w: x1 - x0, h: top - y0), "浮窗上方")
        }
        let h = min(band, 1 - bottom)
        guard h > 0.03 else { return nil }
        return (NormRect(x: x0, y: bottom, w: x1 - x0, h: h), "浮窗下方")
    }

    /// 在縮小的畫面裡找紫紅色細框（子母畫面），回傳它的範圍（0~1、左上原點）
    static func findOwnWindow(_ src: CIImage, ci: CIContext) -> CGRect? {
        // 320 寬：浮窗縮小時外框很細，太小的圖會漏掉
        let w = 320.0
        let s = w / max(src.extent.width, 1)
        let img = src.transformed(by: CGAffineTransform(scaleX: s, y: s))
        let e = img.extent.integral
        let W = Int(e.width), H = Int(e.height)
        guard W > 0, H > 0, W * H < 1_000_000 else { return nil }
        var buf = [UInt8](repeating: 0, count: W * H * 4)
        ci.render(img, toBitmap: &buf, rowBytes: W * 4, bounds: e, format: .RGBA8,
                  colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        // 先標出紫紅色的點。Discord 頭像等粉紅色也可能被標到，所以不能直接取所有點的外框
        var hit = [Bool](repeating: false, count: W * H)
        var rowCount = [Int](repeating: 0, count: H)
        for y in 0..<H {
            for x in 0..<W {
                let i = (y * W + x) * 4
                let rr = buf[i], g = buf[i + 1], b = buf[i + 2]
                // 子母畫面的按鈕出現時，系統會把整個浮窗調暗，紫紅色會變暗，所以亮度門檻放寬；
                // 但綠色要很低、紅藍要接近，才不會把粉紅色當成外框
                if rr > 100 && b > 100 && g < 60 && abs(Int(rr) - Int(b)) < 50 {
                    hit[y * W + x] = true
                    rowCount[y] += 1
                }
            }
        }
        // 外框的上下兩條邊是長長的橫線：同一列至少有畫面寬度 20% 的紫紅點
        let lineRows = (0..<H).filter { rowCount[$0] >= max(W / 5, 8) }
        guard let minY = lineRows.first, let maxY = lineRows.last, maxY - minY >= 4 else { return nil }
        // 左右兩條邊：在上下邊之間，同一行至少有一半高度是紫紅點
        let need = max((maxY - minY) / 2, 3)
        var lineCols: [Int] = []
        for x in 0..<W {
            var c = 0
            for y in minY...maxY where hit[y * W + x] { c += 1 }
            if c >= need { lineCols.append(x) }
        }
        guard let minX = lineCols.first, let maxX = lineCols.last, maxX - minX >= 8 else { return nil }
        // CIImage 的點陣圖第一列是畫面最上方
        let pad = 2.0
        return CGRect(x: (Double(minX) - pad) / Double(W), y: (Double(minY) - pad) / Double(H),
                      width: (Double(maxX - minX) + pad * 2) / Double(W),
                      height: (Double(maxY - minY) + pad * 2) / Double(H))
    }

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
            // 只有數字、符號或一兩個字母的（例如表情旁的「2」）不值得翻
            guard t.unicodeScalars.filter({ CharacterSet.letters.contains($0) }).count >= 3 else { return nil }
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

    /// 大部分文字是直書（以字數計）
    static func mostlyVertical(_ blocks: [OCRBlock]) -> Bool {
        let v = blocks.filter { $0.vertical == true }.reduce(0) { $0 + $1.text.count }
        let all = blocks.reduce(0) { $0 + $1.text.count }
        return all > 0 && v * 2 > all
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

/// 目前程序用掉的記憶體（MB），診斷用。廣播擴充的上限約 50MB。
func currentMemoryMB() -> Double {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let kr = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
}
