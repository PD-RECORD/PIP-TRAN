// 直書日文辨識的自我測試（只在 GitHub 編譯時於 Mac 上跑，不會放進 app）
// 用法：ocrtest 圖檔 期待的字1 期待的字2 …
import Foundation
import Vision
import CoreImage

let args = CommandLine.arguments
guard args.count >= 2, let img = CIImage(contentsOf: URL(fileURLWithPath: args[1])) else {
    print("讀不到測試圖"); exit(2)
}
let ci = CIContext()
guard let cg = ci.createCGImage(img, from: img.extent) else { print("轉不成 CGImage"); exit(2) }
let handler = VNImageRequestHandler(cgImage: cg, orientation: .up, options: [:])
let t0 = Date()
let blocks = try TextOCR.blocks(handler: handler, image: CIImage(cgImage: cg), ci: ci,
                                region: .full, langHint: "auto", cpuOnly: true, log: { print($0) })
print(String(format: "共 %.0f 毫秒", Date().timeIntervalSince(t0) * 1000))
for b in blocks { print("段落：", b.text) }
let all = blocks.map(\.text).joined(separator: "\n")
var ok = true
for want in args.dropFirst(2) where !all.contains(want) { print("缺少：", want); ok = false }
print(ok ? "自我測試通過" : "自我測試失敗")
exit(ok ? 0 : 1)
