import Foundation
import Vision
import CoreImage
import CoreGraphics

/// 直書日文（漫畫對話框）。
/// Apple 的 Vision 文字辨識讀不了直書，所以這裡先在畫面裡找出白底上一欄一欄的字，
/// 一個字一個字剪下來，由右到左排成一行橫書，再交給 Vision 用日文辨識。
/// 只用到點陣圖運算，廣播擴充（記憶體上限約 50MB）也能用：最多處理 800×1500 的灰階圖。
enum VerticalJA {

    struct Box {
        var x0: Int, y0: Int, x1: Int, y1: Int
        var w: Int { x1 - x0 + 1 }
        var h: Int { y1 - y0 + 1 }
        var size: Int { max(w, h) }
        func union(_ o: Box) -> Box {
            Box(x0: min(x0, o.x0), y0: min(y0, o.y0), x1: max(x1, o.x1), y1: max(y1, o.y1))
        }
        func touches(_ o: Box, gap e: Int) -> Bool { touches(o, gapX: e, gapY: e) }
        func touches(_ o: Box, gapX ex: Int, gapY ey: Int) -> Bool {
            x0 - ex <= o.x1 && o.x0 - ex <= x1 && y0 - ey <= o.y1 && o.y0 - ey <= y1
        }
    }

    /// 簡單的併查集
    struct UF {
        var p: [Int]
        init(_ n: Int) { p = Array(0..<n) }
        mutating func find(_ i: Int) -> Int {
            var i = i
            while p[i] != i { p[i] = p[p[i]]; i = p[i] }
            return i
        }
        mutating func join(_ a: Int, _ b: Int) { p[find(a)] = find(b) }
    }

    /// 一塊直書文字（通常是一個對話框）：由右到左、由上到下的每個字的位置
    struct Column { var glyphs: [Box]; var cw: Int }
    struct TextBlock { var box: Box; var glyphs: [(Box, Int)] }

    /// 灰階圖（第一列是畫面最上方）
    struct Gray {
        var w: Int, h: Int
        var px: [UInt8]
        subscript(x: Int, y: Int) -> UInt8 { px[y * w + x] }
    }

    /// region：要找的範圍（整個畫面 0~1、左上原點）；exclude：子母畫面自己（同樣的座標）
    static func read(image: CIImage, ci: CIContext, region r: NormRect, exclude: CGRect?,
                     cpuOnly: Bool, log: ((String) -> Void)? = nil) -> [OCRBlock] {
        let t0 = Date()
        guard let rendered = render(image: image, ci: ci, region: r, exclude: exclude) else { return [] }
        let (gray, screenW) = rendered
        let blocks = findBlocks(gray, screenW: screenW)
        guard !blocks.isEmpty else { return [] }
        let t1 = Date()
        let texts = recognize(gray, blocks: blocks, cpuOnly: cpuOnly)
        var out: [OCRBlock] = []
        for (b, t) in zip(blocks, texts) {
            guard let t, looksJapanese(t) else { continue }
            out.append(OCRBlock(text: t, box: NormRect(
                x: r.x + Double(b.box.x0) / Double(gray.w) * r.w,
                y: r.y + Double(b.box.y0) / Double(gray.h) * r.h,
                w: Double(b.box.w) / Double(gray.w) * r.w,
                h: Double(b.box.h) / Double(gray.h) * r.h), vertical: true))
        }
        log?(String(format: "直書日文：找到 %d 塊可能的直書字、讀出 %d 段（找字 %d 毫秒，辨識 %d 毫秒）",
                    blocks.count, out.count,
                    Int(t1.timeIntervalSince(t0) * 1000), Int(Date().timeIntervalSince(t1) * 1000)))
        return out
    }

    // MARK: - 取出灰階圖

    static func render(image: CIImage, ci: CIContext, region r: NormRect, exclude: CGRect?) -> (Gray, Double)? {
        let ext = image.extent
        guard ext.width > 10, ext.height > 10 else { return nil }
        let crop = CGRect(x: ext.minX + r.x * ext.width, y: ext.minY + (1 - r.y - r.h) * ext.height,
                          width: r.w * ext.width, height: r.h * ext.height).integral.intersection(ext)
        guard crop.width > 20, crop.height > 20 else { return nil }
        let s = min(1.0, 800.0 / crop.width, 1500.0 / crop.height)
        let img = image.cropped(to: crop)
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY))
            .transformed(by: CGAffineTransform(scaleX: s, y: s))
        let e = CGRect(x: 0, y: 0, width: floor(crop.width * s), height: floor(crop.height * s))
        let W = Int(e.width), H = Int(e.height)
        guard W > 20, H > 20 else { return nil }
        var px = [UInt8](repeating: 255, count: W * H)
        do {
            var rgba = [UInt8](repeating: 0, count: W * H * 4)
            ci.render(img, toBitmap: &rgba, rowBytes: W * 4, bounds: e, format: .RGBA8,
                      colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
            for i in 0..<(W * H) {
                let j = i * 4
                px[i] = UInt8((Int(rgba[j]) * 299 + Int(rgba[j + 1]) * 587 + Int(rgba[j + 2]) * 114) / 1000)
            }
        }
        // 子母畫面自己塗白，不要把自己的字當成漫畫的字
        if let ex = exclude {
            let x0 = Int(((Double(ex.minX) - r.x) / r.w * Double(W)).rounded(.down))
            let x1 = Int(((Double(ex.maxX) - r.x) / r.w * Double(W)).rounded(.up))
            let y0 = Int(((Double(ex.minY) - r.y) / r.h * Double(H)).rounded(.down))
            let y1 = Int(((Double(ex.maxY) - r.y) / r.h * Double(H)).rounded(.up))
            let a0 = max(0, y0), a1 = min(H - 1, y1), b0 = max(0, x0), b1 = min(W - 1, x1)
            if a0 <= a1 && b0 <= b1 {
                for y in a0...a1 { for x in b0...b1 { px[y * W + x] = 255 } }
            }
        }
        return (Gray(w: W, h: H, px: px), Double(ext.width) * s)
    }

    // MARK: - 找出直書的字

    static func findBlocks(_ g: Gray, screenW: Double) -> [TextBlock] {
        let W = g.w, H = g.h
        // 1. 深色的點連成一塊一塊（筆畫）
        var lab = [Int32](repeating: 0, count: W * H)
        var comps: [Box] = [Box(x0: 0, y0: 0, x1: 0, y1: 0)]   // 0 號不用
        var stack: [Int] = []
        stack.reserveCapacity(4096)
        for start in 0..<(W * H) where lab[start] == 0 && g.px[start] < 120 {
            let id = Int32(comps.count)
            var b = Box(x0: start % W, y0: start / W, x1: start % W, y1: start / W)
            lab[start] = id
            stack.append(start)
            while let i = stack.popLast() {
                let x = i % W, y = i / W
                if x < b.x0 { b.x0 = x }; if x > b.x1 { b.x1 = x }
                if y < b.y0 { b.y0 = y }; if y > b.y1 { b.y1 = y }
                for dy in -1...1 {
                    let ny = y + dy
                    if ny < 0 || ny >= H { continue }
                    for dx in -1...1 {
                        let nx = x + dx
                        if nx < 0 || nx >= W { continue }
                        let j = ny * W + nx
                        if lab[j] == 0 && g.px[j] < 120 { lab[j] = id; stack.append(j) }
                    }
                }
            }
            comps.append(b)
        }

        // 2. 只留下白底上、大小像字的筆畫（網點、畫面的線條通常不在白底上）
        let G = Int(screenW * 0.06)
        var keepComp = [Bool](repeating: false, count: comps.count)
        var kept: [Int] = []
        for id in 1..<comps.count {
            let b = comps[id]
            if b.w > G || b.h > G || (b.w < 3 && b.h < 3) { continue }
            let m = 3
            let a0 = max(0, b.y0 - m), a1 = min(H, b.y1 + m + 1), c0 = max(0, b.x0 - m), c1 = min(W, b.x1 + m + 1)
            var n = 0, mid = 0, white = 0
            func add(_ v: UInt8) { n += 1; if v > 200 { white += 1 } else if v > 60 { mid += 1 } }
            for x in c0..<c1 { add(g[x, a0]); add(g[x, a1 - 1]) }
            for y in a0..<a1 { add(g[c0, y]); add(g[c1 - 1, y]) }
            guard n > 0 else { continue }
            if Double(mid) / Double(n) > 0.3 || Double(white) / Double(n) < 0.4 { continue }
            keepComp[id] = true
            kept.append(id)
        }
        guard !kept.isEmpty else { return [] }

        // 3. 筆畫併成字（外框擴 2 點有重疊的算同一個字）
        kept.sort { comps[$0].x0 < comps[$1].x0 }
        var uf = UF(kept.count)
        for i in 0..<kept.count {
            let a = comps[kept[i]]
            var j = i + 1
            while j < kept.count {
                let b = comps[kept[j]]
                if b.x0 - 2 > a.x1 { break }
                if a.touches(b, gap: 2) { uf.join(i, j) }
                j += 1
            }
        }
        var blobOf = [Int](repeating: -1, count: kept.count)
        var blobs: [Box] = []
        var rootIndex: [Int: Int] = [:]
        for i in 0..<kept.count {
            let root = uf.find(i)
            if let k = rootIndex[root] {
                blobs[k] = blobs[k].union(comps[kept[i]]); blobOf[i] = k
            } else {
                rootIndex[root] = blobs.count; blobOf[i] = blobs.count; blobs.append(comps[kept[i]])
            }
        }

        // 4. 拿掉橫書的一長串（例如英文標題）：高度相近、上下對齊、左右緊貼，連續 4 個以上
        var drop = [Bool](repeating: false, count: blobs.count)
        let order = blobs.indices.sorted { blobs[$0].x0 < blobs[$1].x0 }
        var next = [Int](repeating: -1, count: blobs.count)
        var hasPrev = [Bool](repeating: false, count: blobs.count)
        for (oi, i) in order.enumerated() {
            let a = blobs[i]
            let ha = Double(a.h)
            if a.h < 6 { continue }
            for j in order[(oi + 1)...] {
                let b = blobs[j]
                if Double(b.x0) > Double(a.x1) + 0.3 * ha { break }
                if b.x0 <= a.x1 { continue }
                if abs(Double(b.h) - ha) <= 0.25 * ha && abs(Double(b.y0 - a.y0)) <= 0.2 * ha
                    && abs(Double(b.y1 - a.y1)) <= 0.2 * ha {
                    next[i] = j; hasPrev[j] = true; break
                }
            }
        }
        for i in blobs.indices where !hasPrev[i] {
            var chain = [i]
            while next[chain.last!] >= 0 && chain.count <= blobs.count { chain.append(next[chain.last!]) }
            if chain.count >= 4 { for c in chain { drop[c] = true } }
        }

        // 5. 相近的字併成一塊
        let d = Int(screenW * 0.012)
        let live = blobs.indices.filter { !drop[$0] }.sorted { blobs[$0].x0 < blobs[$1].x0 }
        guard !live.isEmpty else { return [] }
        var uf2 = UF(blobs.count)
        for (li, i) in live.enumerated() {
            let a = blobs[i]
            for j in live[(li + 1)...] {
                let b = blobs[j]
                if b.x0 - 2 * d > a.x1 { break }
                if a.touches(b, gap: 2 * d) { uf2.join(i, j) }
            }
        }
        var groups0: [Int: [Int]] = [:]
        for i in live { groups0[uf2.find(i), default: []].append(i) }
        // 同一個對話框裡相鄰的兩欄可能離得比較開：字一樣大、高度重疊、
        // 左右距離不到一個字寬的兩塊併成一塊
        func typical(_ ms: [Int]) -> Int {
            let sz = ms.map { blobs[$0].size }.sorted()
            return sz.count > 1 ? sz[Int(Double(sz.count) * 0.8)] : sz[0]
        }
        let keys = Array(groups0.keys)
        let gbox: [Box] = keys.map { k in groups0[k]!.dropFirst().reduce(blobs[groups0[k]![0]]) { $0.union(blobs[$1]) } }
        let gcw: [Int] = keys.map { typical(groups0[$0]!) }
        for a in 0..<keys.count {
            for b in (a + 1)..<max(a + 1, keys.count) {
                let A = gbox[a], B = gbox[b]
                let ca = Double(gcw[a]), cb = Double(gcw[b])
                guard min(ca, cb) >= 0.7 * max(ca, cb) else { continue }
                let cw = max(ca, cb)
                let gapX = Double(max(A.x0, B.x0) - min(A.x1, B.x1) - 1)
                let overlapY = Double(min(A.y1, B.y1) - max(A.y0, B.y0) + 1)
                if gapX <= 0.9 * cw && overlapY >= 0.5 * Double(min(A.h, B.h)) { uf2.join(keys[a], keys[b]) }
            }
        }
        var groups: [Int: [Int]] = [:]
        for i in live { groups[uf2.find(i), default: []].append(i) }
        // 每個筆畫屬於哪一塊
        var compBlock = [Int32](repeating: -1, count: comps.count)
        for (ki, id) in kept.enumerated() where !drop[blobOf[ki]] {
            compBlock[id] = Int32(uf2.find(blobOf[ki]))
        }

        var result: [TextBlock] = []
        for (gid, members) in groups {
            var box = blobs[members[0]]
            for m in members { box = box.union(blobs[m]) }
            let sizes = members.map { blobs[$0].size }.sorted()
            let cw0 = sizes.count > 1 ? sizes[Int(Double(sizes.count) * 0.8)] : sizes[0]
            // 欄：只看正常大小的字（旁邊的小字假名不算）
            var colp = [Int](repeating: 0, count: box.w)
            for m in members where Double(blobs[m].size) >= 0.6 * Double(cw0) {
                for x in blobs[m].x0...blobs[m].x1 { colp[x - box.x0] += 1 }
            }
            var cols: [(Int, Int)] = []
            var s = -1
            for x in 0..<colp.count {
                if colp[x] > 0 && s < 0 { s = x }
                if colp[x] == 0 && s >= 0 { cols.append((s, x - 1)); s = -1 }
            }
            if s >= 0 { cols.append((s, colp.count - 1)) }
            guard let mw = cols.map({ $0.1 - $0.0 + 1 }).max(), Double(mw) >= screenW * 0.012 else { continue }
            cols = cols.filter { Double($0.1 - $0.0 + 1) >= 0.55 * Double(mw) }
            var glyphs: [(Box, Int)] = []
            for (ca, cb) in cols.sorted(by: { $0.0 > $1.0 }) {
                let a = box.x0 + ca, b = box.x0 + cb, cw = b - a + 1
                var segs: [(Int, Int)] = []
                var st = -1
                for y in box.y0...box.y1 {
                    var on = false
                    for x in a...b {
                        let id = Int(lab[y * W + x])
                        if id > 0 && keepComp[id] && compBlock[id] == Int32(gid) { on = true; break }
                    }
                    if on && st < 0 { st = y }
                    if !on && st >= 0 { segs.append((st, y - 1)); st = -1 }
                }
                if st >= 0 { segs.append((st, box.y1)) }
                // 合併成接近正方形的字（「言」「三」這種上下分開的字）
                var cells: [(Int, Int)] = []
                for sg in segs {
                    if let last = cells.last, Double(sg.1 - last.0 + 1) <= 1.15 * Double(cw) {
                        cells[cells.count - 1].1 = sg.1
                    } else { cells.append(sg) }
                }
                for c in cells { glyphs.append((Box(x0: a, y0: c.0, x1: b, y1: c.1), cw)) }
            }
            // 兩個字以下的通常是畫面裡的雜點
            if glyphs.count >= 3 { result.append(TextBlock(box: box, glyphs: glyphs)) }
        }
        // 閱讀順序：由上到下，差不多高度時由右到左
        let band = max(Int(screenW * 0.15), 1)
        result.sort { ($0.box.y0 / band, -$0.box.x0) < ($1.box.y0 / band, -$1.box.x0) }
        return Array(result.prefix(16))
    }

    // MARK: - 排成橫書，交給 Vision

    static let cell = 48
    static let perLine = 40

    /// 回傳每一塊讀出的字（讀不出來是 nil）
    static func recognize(_ g: Gray, blocks: [TextBlock], cpuOnly: Bool) -> [String?] {
        let S = cell
        // 每一塊一行或幾行（太長就換行）
        var lines: [(block: Int, glyphs: ArraySlice<(Box, Int)>)] = []
        for (bi, b) in blocks.enumerated() {
            var i = 0
            while i < b.glyphs.count {
                lines.append((bi, b.glyphs[i..<min(i + perLine, b.glyphs.count)]))
                i += perLine
            }
        }
        lines = Array(lines.prefix(30))
        guard !lines.isEmpty else { return blocks.map { _ in nil } }
        let CW = S * ((lines.map { $0.glyphs.count }.max() ?? 1) + 1)
        let CH = S * 2 * lines.count
        var canvas = [UInt8](repeating: 255, count: CW * CH)
        for (li, line) in lines.enumerated() {
            for (k, (gb, cw)) in line.glyphs.enumerated() {
                draw(g, gb, cw: cw, into: &canvas, CW, ox: S / 2 + k * S, oy: li * 2 * S + S / 2)
            }
        }
        guard let provider = CGDataProvider(data: Data(canvas) as CFData),
              let cg = CGImage(width: CW, height: CH, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: CW,
                               space: CGColorSpaceCreateDeviceGray(),
                               bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return blocks.map { _ in nil } }

        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.usesLanguageCorrection = true
        req.recognitionLanguages = ["ja-JP"]
        if cpuOnly { req.usesCPUOnly = true }
        do { try VNImageRequestHandler(cgImage: cg, options: [:]).perform([req]) } catch { return blocks.map { _ in nil } }

        var perLineText: [[(Double, String)]] = Array(repeating: [], count: lines.count)
        for obs in req.results ?? [] {
            guard let c = obs.topCandidates(1).first, c.confidence >= 0.3 else { continue }
            let midY = (1 - Double(obs.boundingBox.midY)) * Double(CH)
            let li = Int(midY / Double(2 * S))
            guard li >= 0 && li < lines.count else { continue }
            perLineText[li].append((Double(obs.boundingBox.minX), c.string))
        }
        var texts: [String?] = blocks.map { _ in nil }
        for (li, line) in lines.enumerated() {
            let t = perLineText[li].sorted { $0.0 < $1.0 }.map { $0.1 }.joined()
                .replacingOccurrences(of: " ", with: "")
            guard !t.isEmpty else { continue }
            texts[line.block] = (texts[line.block] ?? "") + t
        }
        return texts
    }

    /// 把一個字縮放到 S×S 的格子裡；細長的直線（直書的「ー」）轉 90 度
    static func draw(_ g: Gray, _ b: Box, cw: Int, into canvas: inout [UInt8], _ CW: Int, ox: Int, oy: Int) {
        let S = Double(cell)
        let rot = b.h > 2 * b.w
        let w = rot ? b.h : b.w, h = rot ? b.w : b.h
        let sc = S * 0.85 / max(Double(w), Double(h), Double(cw) * 0.9)
        let tw = max(1, Int(Double(w) * sc)), th = max(1, Int(Double(h) * sc))
        let dx = ox + (cell - tw) / 2, dy = oy + (cell - th) / 2
        for v in 0..<th {
            for u in 0..<tw {
                // 縮放後的格子 → 原圖（雙線性）
                let fx = min(max((Double(u) + 0.5) / sc - 0.5, 0), Double(w - 1))
                let fy = min(max((Double(v) + 0.5) / sc - 0.5, 0), Double(h - 1))
                func src(_ x: Int, _ y: Int) -> Double {
                    // 轉 90 度（逆時針）：轉後的 (x, y) 是原圖的 (b.w-1-y, x)
                    let sx = rot ? b.w - 1 - y : x, sy = rot ? x : y
                    return Double(g[b.x0 + sx, b.y0 + sy])
                }
                let x0 = Int(fx), y0 = Int(fy)
                let x1 = min(x0 + 1, w - 1), y1 = min(y0 + 1, h - 1)
                let ax = fx - Double(x0), ay = fy - Double(y0)
                let val = (src(x0, y0) * (1 - ax) + src(x1, y0) * ax) * (1 - ay)
                        + (src(x0, y1) * (1 - ax) + src(x1, y1) * ax) * ay
                let px = dx + u, py = dy + v
                if px >= 0 && px < CW && py >= 0 { canvas[py * CW + px] = UInt8(max(0, min(255, val))) }
            }
        }
    }

    /// 至少兩個假名或漢字，而且大部分是日文字（雜點常被讀成英文字母或符號）
    static func looksJapanese(_ s: String) -> Bool {
        var ja = 0, other = 0
        for u in s.unicodeScalars {
            switch u.value {
            case 0x3040...0x30FF, 0x3400...0x9FFF: ja += 1
            case 0x41...0x5A, 0x61...0x7A, 0x30...0x39: other += 1
            default: break
            }
        }
        return ja >= 2 && ja >= other * 2
    }
}
