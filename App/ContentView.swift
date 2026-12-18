import SwiftUI
import ReplayKit

struct ContentView: View {
    @EnvironmentObject var m: AppModel

    var body: some View {
        Inner(m: m, tr: m.translator, pip: m.pip)
    }
}

private struct Inner: View {
    @ObservedObject var m: AppModel
    @ObservedObject var tr: Translator
    @ObservedObject var pip: PiPManager
    @State private var editingRegion = false
    @State private var downloadQueue: [String] = []
    @AppStorage("introSeen") private var introSeen = false
    @State private var showIntro = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    PiPLayerView(layer: pip.displayLayer)
                        .aspectRatio(m.pipWide ? 960.0 / 400.0 : 720.0 / 540.0, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .listRowInsets(EdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8))
                    Button(pip.isActive ? "關閉子母畫面" : "開啟子母畫面") { pip.toggle() }
                        .disabled(!pip.isPossible && !pip.isActive)
                } header: { Text("子母畫面預覽") } footer: {
                    Text("開啟後也可直接回主畫面，系統會自動縮成子母畫面。")
                }

                Section {
                    NavigationLink {
                        DiagnosticsView(m: m, pip: pip, tr: tr)
                    } label: {
                        Label("診斷記錄（翻不出來時看這裡）", systemImage: "stethoscope")
                    }
                }

                Section {
                    Text("""
                    1. 下面「螢幕廣播」開始直播
                    2. 開啟子母畫面，回到任何 App
                    3. 把子母畫面拖到要翻的字「正下方」，兩指可以把浮窗拉寬到跟文字一樣寬
                    三種大小：小＝浮窗上面 1/3 螢幕高（預設，最快）、中＝浮窗上面半個螢幕、大＝全螢幕。小和中的寬度跟著浮窗。浮窗擋住的字拍不到，所以翻它上面
                    「跟著浮窗即時翻」模式：不用按鍵，浮窗上面的字一變就自動翻
                    「按鍵才翻」模式，在子母畫面上點一下叫出按鈕：
                       中間鍵（⏸ 圖示）：用目前大小翻
                       右邊（往前 10 秒圖示）：換大一級並翻譯
                       左邊（倒退 10 秒圖示）：換小一級並翻譯
                       （iOS 不讓 App 改子母畫面的按鈕圖示，浮窗下方會標出每顆的用途；按鈕幾秒後會自己消失）
                    """).font(.callout)
                } header: { Text("怎麼用（不用回到本 App）") }

                Section {
                    Text(m.broadcasting ? "● 廣播中，已連線" : "○ 尚未連線")
                        .font(.headline)
                        .foregroundStyle(m.broadcasting ? .green : .secondary)
                    if m.otherRecording {
                        Text("⚠️ iPhone 正在錄影，但一直收不到 PiP翻譯 的訊號。如果開的是控制中心的「螢幕錄影」（會存到照片），請點螢幕最上面的紅點 → 停止，再按下面的紅色按鈕。")
                            .font(.callout).foregroundStyle(.red)
                    }
                    if !BroadcastButton.hasExtension {
                        Text("❌ 這次安裝的 PiP翻譯 少了「螢幕廣播」這個部分，按紅色按鈕後清單裡不會出現 PiP翻譯。這是安裝工具把它拿掉了，要換一種會保留它的安裝方式。")
                            .font(.callout).foregroundStyle(.red)
                    }
                    HStack {
                        Button {
                            BroadcastButton.open()
                        } label: {
                            Label("開始螢幕廣播", systemImage: "record.circle")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .disabled(m.broadcasting)
                        BroadcastButton().frame(width: 44, height: 44)
                    }
                    Text("""
                    按紅色按鈕後，iPhone 會跳出「螢幕廣播」清單：
                    ① 在清單裡點「PiP翻譯」，讓它打勾（不要選「照片」，選照片只是普通錄影）
                    ② 按清單下方的「開始直播」（或「開始廣播」），等倒數 3 秒
                    ③ 點清單外面關掉它，這裡會變成綠色「廣播中，已連線」
                    """).font(.callout)
                    LabeledContent("連接埠", value: m.linkStatus)
                        .font(.caption)
                } header: { Text("1. 螢幕廣播（擷取畫面）") } footer: {
                    Text("不要用控制中心的「螢幕錄影」按鈕，那個會錄到照片，翻譯拿不到畫面。iPhone 同一時間只能有一個錄影或廣播，所以普通錄影開著時，PiP翻譯 的廣播也開不起來。連不上的話約 20 秒後系統會跳出原因。")
                }

                Section {
                    Picker("模式", selection: Binding(get: { m.manualMode }, set: { m.setManual($0) })) {
                        Text("按鍵才翻").tag(true)
                        Text("跟著浮窗即時翻").tag(false)
                    }
                    .pickerStyle(.segmented)
                    Picker("大小／範圍", selection: Binding(get: { m.presetID }, set: { m.presetID = $0; m.applyPreset(); m.refreshPiP() })) {
                        ForEach(RegionPreset.all) { Text($0.name).tag($0.id) }
                    }
                    Button("現在截取翻譯") { m.captureNow() }
                        .disabled(!m.broadcasting)
                } header: { Text("2. 截取方式與範圍") } footer: {
                    Text("在子母畫面按左右鍵就能換小／中／大，不用回到本 App。上半部、下半部、字幕區、中間、自訂只能在這裡選。")
                }

                Section {
                    RegionSelector(image: m.snapshot, region: $m.customRegion)
                        .frame(maxHeight: 360)
                        .frame(maxWidth: .infinity)
                        .onChange(of: m.customRegion) { _, _ in m.customRegionChanged() }
                    Button("全螢幕編輯範圍") { editingRegion = true }
                } header: { Text("自訂範圍（選用）") } footer: {
                    Text("截圖是你切回本 App 前最後看到的畫面。拖拉黃色框後，範圍會自動切到「自訂」。")
                }

                Section("3. 翻譯") {
                    Picker("來源語言", selection: $m.config.langHint) {
                        Text("自動").tag("auto"); Text("英文").tag("en"); Text("日文").tag("ja")
                    }
                    .onChange(of: m.config.langHint) { _, _ in m.configChanged() }
                    Picker("翻譯引擎", selection: $m.engineRaw) {
                        ForEach(Engine.allCases) { Text($0.title).tag($0.rawValue) }
                    }
                    if let acct = m.engine.keyAccount {
                        ApiKeyField(account: acct, engine: m.engine).id(acct)
                    }
                    Button("翻譯方式說明（本機／線上、費用）") { showIntro = true }
                    Button("下載 Apple 離線語言包（英、日→繁中）") {
                        tr.lastError = ""
                        downloadQueue = ["en", "ja"]
                    }
                    .disabled(!downloadQueue.isEmpty)
                    LabeledContent("英文→繁中", value: tr.status["en"] ?? "查詢中…")
                    LabeledContent("日文→繁中", value: tr.status["ja"] ?? "查詢中…")
                    if tr.status.values.contains("未下載") {
                        Text("按了沒反應的話，可到 iPhone「設定 → App → 翻譯 → 已下載的語言」手動下載英文、日文、中文（繁體），再回來按「重新檢查」。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("重新檢查語言包狀態") { Task { await tr.refreshStatus() } }
                    VStack(alignment: .leading) {
                        Text("辨識間隔：\(m.config.interval, specifier: "%.1f") 秒")
                        Slider(value: $m.config.interval, in: 0.3...3, step: 0.1, onEditingChanged: { e in if !e { m.configChanged() } })
                    }
                    if !tr.lastEngineUsed.isEmpty { Text("上次使用：\(tr.lastEngineUsed)").font(.caption) }
                    if !tr.lastError.isEmpty { Text(tr.lastError).font(.caption).foregroundStyle(.red) }
                }

                Section("4. 子母畫面外觀") {
                    VStack(alignment: .leading) {
                        Text("字級：\(Int(m.fontSize))")
                        Slider(value: $m.fontSize, in: 16...72, step: 2)
                    }
                    // 0：原文一句、譯文一句　1：只有大字譯文　2：截圖上把譯文貼在原文位置
                    Picker("顯示方式", selection: Binding(
                        get: { m.textOnly ? (m.showOriginal ? 0 : 1) : 2 },
                        set: { v in
                            m.textOnly = v != 2
                            m.showOriginal = v == 0
                        })) {
                        Text("原文＋譯文").tag(0)
                        Text("只有譯文").tag(1)
                        Text("截圖貼譯文").tag(2)
                    }
                    .pickerStyle(.segmented)
                    Toggle("原文直書時，譯文也直書", isOn: $m.verticalOut)
                    Toggle("深色背景", isOn: $m.darkPiP)
                    Toggle("寬版比例（否則 4:3）", isOn: $m.pipWide)
                }
                .onChange(of: m.fontSize) { _, _ in m.refreshPiP() }
                .onChange(of: m.showOriginal) { _, _ in m.refreshPiP() }
                .onChange(of: m.textOnly) { _, _ in m.refreshPiP() }
                .onChange(of: m.darkPiP) { _, _ in m.refreshPiP() }
                .onChange(of: m.verticalOut) { _, _ in m.refreshPiP() }
                .onChange(of: m.pipWide) { _, _ in m.applyPiPSize(); m.refreshPiP() }

                Section("最近辨識結果") {
                    Text(m.original.isEmpty ? "—" : m.original).font(.caption).textSelection(.enabled)
                    Text(m.translated.isEmpty ? "—" : m.translated).textSelection(.enabled)
                }

                Section {
                    LabeledContent("版本", value: m.versionText)
                }
            }
            .navigationTitle("PiP 翻譯")
            .modifier(LanguageDownloader(translator: tr, queue: $downloadQueue))
            .task { await tr.resolveTarget() }
            .background {
                // 隱藏的 Apple 翻譯 session（英、日各一）
                TranslationHost(source: "en", translator: tr)
                TranslationHost(source: "ja", translator: tr)
            }
            .onAppear { if !introSeen { showIntro = true } }
            .sheet(isPresented: $showIntro) {
                IntroView(m: m) {
                    introSeen = true
                    showIntro = false
                }
            }
            .fullScreenCover(isPresented: $editingRegion) {
                NavigationStack {
                    RegionSelector(image: m.snapshot, region: $m.customRegion)
                        .padding()
                        .onChange(of: m.customRegion) { _, _ in m.customRegionChanged() }
                        .toolbar { Button("完成") { editingRegion = false } }
                        .navigationTitle("拖拉選擇範圍")
                        .navigationBarTitleDisplayMode(.inline)
                }
            }
        }
    }
}

/// 系統的「開始螢幕廣播」按鈕，預先選好本 App 的擴充
struct BroadcastButton: UIViewRepresentable {
    /// 畫面上的系統按鈕；大的紅色按鈕靠它打開廣播清單
    private static weak var current: RPSystemBroadcastPickerView?
    static let hasExtension = extensionBundleID() != nil

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        v.preferredExtension = Self.extensionBundleID()
        v.showsMicrophoneButton = false
        Self.current = v
        return v
    }

    /// 打開系統的「螢幕廣播」清單（等同點系統按鈕）
    static func open() {
        Diag.log("按了「開始螢幕廣播」")
        guard let v = current,
              let b = v.subviews.compactMap({ $0 as? UIButton }).first ?? v.subviews.flatMap(\.subviews).compactMap({ $0 as? UIButton }).first
        else {
            Diag.log("找不到系統的廣播按鈕，請改按旁邊的小圓圈", .error)
            return
        }
        b.sendActions(for: .touchUpInside)
    }
    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}

    /// 從 PlugIns 找出廣播擴充的 bundle ID（側載工具改過 ID 也找得到）
    static func extensionBundleID() -> String? {
        guard let dir = Bundle.main.builtInPlugInsURL,
              let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        else { return nil }
        for u in items where u.pathExtension == "appex" {
            if let b = Bundle(url: u),
               let ext = b.infoDictionary?["NSExtension"] as? [String: Any],
               ext["NSExtensionPointIdentifier"] as? String == "com.apple.broadcast-services-upload" {
                return b.bundleIdentifier
            }
        }
        return nil
    }
}

/// 線上翻譯服務的 API 金鑰（存在 iPhone 鑰匙圈）
struct ApiKeyField: View {
    let account: String
    let engine: Engine
    @State private var text = ""
    @State private var saved = ""
    @AppStorage("claudeModel") private var claudeModel = ClaudeModel.haiku.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SecureField(engine == .deepl ? "貼上 DeepL API 金鑰" : engine == .claude ? "貼上 Claude API 金鑰" : "貼上 Google Cloud API 金鑰", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            HStack {
                Button("儲存金鑰") {
                    Keychain.set(text, for: account)
                    saved = text.isEmpty ? "已清除金鑰" : "已儲存"
                }
                Spacer()
                Text(saved).font(.caption).foregroundStyle(.secondary)
            }
            if engine == .claude {
                Picker("Claude 模型", selection: $claudeModel) {
                    ForEach(ClaudeModel.allCases) { Text($0.title).tag($0.rawValue) }
                }
            }
            if engine == .googleAPI {
                NavigationLink("怎麼申請 Google Cloud 金鑰？") { GoogleKeyGuideView() }
            } else if engine == .claude {
                NavigationLink("怎麼申請 Claude 金鑰？") { ClaudeKeyGuideView() }
            }
            Text("金鑰只存在這支 iPhone 的鑰匙圈。沒填或連線失敗時，會自動改用 Apple 離線翻譯。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear {
            text = Keychain.get(account)
            saved = text.isEmpty ? "尚未填寫" : "已儲存"
        }
    }
}
