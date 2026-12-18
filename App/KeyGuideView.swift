import SwiftUI

/// 一個步驟：標題、說明，和可選的官方連結
private struct GuideStep: View {
    let n: Int
    let title: String
    let detail: String
    var link: (String, String)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(n). \(title)").font(.headline)
            Text(LocalizedStringKey(detail)).font(.callout)
            if let (label, url) = link, let u = URL(string: url) {
                SwiftUI.Link(label, destination: u).font(.callout)
            }
        }
        .padding(.vertical, 4)
    }
}

/// 申請 Google Cloud Translation API 金鑰的步驟（依 Google 官方文件，2026 年 12 月）
struct GoogleKeyGuideView: View {
    var body: some View {
        Form {
            Section {
                Text("大約 10 分鐘。建議用電腦操作，比較好按。需要 Google 帳號和一張信用卡（綁付款用，每月前 50 萬字免費）。")
                    .font(.callout)
            }
            Section("步驟") {
                GuideStep(n: 1, title: "建立專案",
                          detail: "打開 Google Cloud 主控台，在上方選專案的地方按「新增專案」，取個名字（例如 pip-translate）後建立。",
                          link: ("開啟專案選擇頁", "https://console.cloud.google.com/projectselector2/home/dashboard"))
                GuideStep(n: 2, title: "開啟計費",
                          detail: "依畫面提示為這個專案連結帳單帳戶（綁信用卡）。沒開計費，翻譯 API 不能用。",
                          link: ("開啟帳單頁", "https://console.cloud.google.com/billing"))
                GuideStep(n: 3, title: "啟用 Cloud Translation API",
                          detail: "確認選的是剛建立的專案，按「啟用」。",
                          link: ("啟用 Cloud Translation API", "https://console.cloud.google.com/apis/enableflow?apiid=translate.googleapis.com"))
                GuideStep(n: 4, title: "建立 API 金鑰並限制用途",
                          detail: "到「憑證」頁按「建立憑證 → API 金鑰」。在 **API 限制** 選「限制金鑰」，只勾 **Cloud Translation API**，再按儲存。這樣金鑰就算外流，也只能拿來翻譯。",
                          link: ("開啟憑證頁", "https://console.cloud.google.com/apis/credentials"))
                GuideStep(n: 5, title: "貼到 PiP翻譯",
                          detail: "複製金鑰，回到 App 的「設定 API 金鑰」，貼上後按 **儲存金鑰**，翻譯引擎選「Google Cloud（API 金鑰）」。")
            }
            Section("建議：設定預算提醒") {
                Text("在「帳單 → 預算與快訊」建立預算（例如每月 1 美元），用到 50%、90%、100% 時會寄信通知你。注意：預算只會提醒，不會自動停止扣款。")
                    .font(.callout)
                SwiftUI.Link("開啟預算與快訊", destination: URL(string: "https://console.cloud.google.com/billing/budgets")!)
                    .font(.callout)
            }
            Section("費用（撰寫時，2026 年 12 月）") {
                Text("每月前 50 萬字免費，超過後每 100 萬字約 20 美元；空格和標點也算字數。費用由 Google 直接向你收，PiP翻譯 不收任何費用。")
                    .font(.callout)
                SwiftUI.Link("Google 官方設定說明", destination: URL(string: "https://docs.cloud.google.com/translate/docs/setup")!)
                    .font(.callout)
            }
        }
        .navigationTitle("申請 Google Cloud 金鑰")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 申請 Claude API 金鑰的步驟（依 Anthropic 官方文件，2026 年 12 月）
struct ClaudeKeyGuideView: View {
    var body: some View {
        Form {
            Section {
                Text("大約 5 分鐘。Claude API 沒有免費額度，要先儲值才能用。")
                    .font(.callout)
            }
            Section("步驟") {
                GuideStep(n: 1, title: "登入 Claude Console",
                          detail: "用 Email 或 Google 帳號註冊／登入。這是開發者用的網站，和 Claude 聊天 App 的訂閱是分開的。",
                          link: ("開啟 Claude Console", "https://platform.claude.com/"))
                GuideStep(n: 2, title: "儲值",
                          detail: "到帳單頁購買額度，最少 5 美元，用信用卡付款。",
                          link: ("開啟帳單頁", "https://platform.claude.com/spending/billing"))
                GuideStep(n: 3, title: "建立 API 金鑰",
                          detail: "到「API keys」頁按 **Create key**，取個名字。金鑰只會完整顯示一次，請馬上複製。",
                          link: ("開啟 API keys 頁", "https://platform.claude.com/keys/api-keys"))
                GuideStep(n: 4, title: "貼到 PiP翻譯",
                          detail: "回到 App 的「設定 API 金鑰」，選 Claude AI，貼上後按 **儲存金鑰**。模型建議先用 Haiku 5.5（最快、最便宜）。")
            }
            Section("費用（撰寫時，2026 年 12 月）") {
                Text("Haiku 5.5：每 100 萬 token 輸入 0.10、輸出 0.50 美元，粗估 1 美元可翻兩千多個畫面。Sonnet 5.5：輸入 2、輸出 10 美元，翻得更自然但約貴 20 倍。儲值用完就會停，不會超額扣款。費用由 Anthropic 直接向你收，PiP翻譯 不收任何費用。")
                    .font(.callout)
                SwiftUI.Link("Anthropic 官方價格說明", destination: URL(string: "https://platform.claude.com/docs/en/about-claude/pricing")!)
                    .font(.callout)
            }
        }
        .navigationTitle("申請 Claude 金鑰")
        .navigationBarTitleDisplayMode(.inline)
    }
}
