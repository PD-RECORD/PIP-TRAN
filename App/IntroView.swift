import SwiftUI

/// 第一次開啟時的說明：本機翻譯 vs 線上翻譯（API 金鑰），讓使用者決定要不要填金鑰。
/// 之後可從「3. 翻譯 → 翻譯方式說明」再打開。
struct IntroView: View {
    @ObservedObject var m: AppModel
    var done: () -> Void
    @State private var setupKey = false
    @State private var keyEngine: Engine = .googleAPI

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("PiP翻譯 會把畫面上的英文、日文翻成繁體中文。翻譯有兩種方式，可以先用免費的，之後隨時到設定改。")
                }

                Section("免費（不用設定）") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("**自動（預設）**：先用 Google 免金鑰翻譯，速度快、口語比較通順；沒網路或失敗時改用 Apple 本機。文字會送到 Google，而且是非官方方式，偶爾可能失效。")
                        Text("**Apple 本機翻譯**：可離線、文字不離開手機。口語、網路用語、遊戲術語有時比較生硬，App 在背景時也可能翻不了。")
                    }
                    .font(.callout)
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("用你自己申請的 API 金鑰，費用由你直接付給該服務，PiP翻譯 不收任何費用。金鑰只存在這支 iPhone；沒填或連線失敗時會改用 Apple 本機。")
                        Text("**Google Cloud 翻譯**：每月前 50 萬字免費，超過後每 100 萬字約 20 美元，空格和標點也算字數。要先在 Google Cloud 綁付款方式。")
                        Text("**DeepL**：通常比 Google 自然。免費方案每月 50 萬字，但 DeepL 說明頁寫免費方案可能已不開放新申請。")
                        Text("**Claude AI**：最懂論壇口語、迷因和上下文，翻出來最像台灣網友寫的；要等 AI 想一下，通常比 Google 慢一些。沒有免費額度，要先在 Claude Console 儲值（最少 5 美元）。預設用 Haiku 5.5：每 100 萬 token 輸入 0.10、輸出 0.50 美元，粗估 1 美元可翻兩千多個畫面；Sonnet 5.5 更自然，但約貴 20 倍。")
                        Text("價格是撰寫時（2026 年 12 月）的資料，以官方網站為準。")
                            .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                } header: { Text("線上翻譯（API 金鑰）") }

                if setupKey {
                    Section("設定 API 金鑰") {
                        Picker("服務", selection: $keyEngine) {
                            Text("Google Cloud").tag(Engine.googleAPI)
                            Text("DeepL").tag(Engine.deepl)
                            Text("Claude AI").tag(Engine.claude)
                        }
                        .pickerStyle(.segmented)
                        if keyEngine == .googleAPI {
                            NavigationLink("第一次用？看怎麼申請 Google Cloud 金鑰") { GoogleKeyGuideView() }
                        } else if keyEngine == .claude {
                            NavigationLink("第一次用？看怎麼申請 Claude 金鑰") { ClaudeKeyGuideView() }
                        }
                        if let acct = keyEngine.keyAccount {
                            ApiKeyField(account: acct, engine: keyEngine).id(acct)
                        }
                        Button("用這個服務開始") {
                            m.engineRaw = keyEngine.rawValue
                            done()
                        }
                    }
                }

                Section {
                    Button("先用免費的開始") {
                        m.engineRaw = Engine.auto.rawValue
                        done()
                    }
                    if !setupKey {
                        Button("現在設定 API 金鑰") { setupKey = true }
                    }
                }
            }
            .navigationTitle("選擇翻譯方式")
            .navigationBarTitleDisplayMode(.inline)
        }
        .interactiveDismissDisabled()
    }
}
