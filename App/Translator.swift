import SwiftUI
import Translation

/// 翻譯引擎：
/// - apple：iOS 內建 Translation（下載語言包後可離線）
/// - google：線上 Google 翻譯（免金鑰的公開端點，非官方）
/// - auto：先用 Google（快、口語比較通順），沒網路或失敗就改用 Apple 離線
/// - googleAPI / deepl / claude：用自己的 API 金鑰連線上服務；沒填金鑰或失敗時改用 Apple 離線
///   （要再加別家 AI，只要加一個 case、keyAccount 和一個 static 翻譯函式）
enum Engine: String, CaseIterable, Identifiable {
    case auto, apple, google, googleAPI, deepl, claude
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return "自動（Google→Apple 離線）"
        case .apple: return "Apple 離線"
        case .google: return "Google 線上（免金鑰）"
        case .googleAPI: return "Google Cloud（API 金鑰）"
        case .deepl: return "DeepL（API 金鑰）"
        case .claude: return "Claude AI（API 金鑰）"
        }
    }
    /// 需要 API 金鑰的引擎，金鑰在鑰匙圈裡的名稱
    var keyAccount: String? {
        switch self {
        case .googleAPI: return "googleCloud"
        case .deepl: return "deepl"
        case .claude: return "anthropic"
        default: return nil
        }
    }
}

/// Claude 要用哪個模型（設定裡可選）
enum ClaudeModel: String, CaseIterable, Identifiable {
    case haiku = "claude-haiku-5-5"
    case sonnet = "claude-sonnet-5-5"
    var id: String { rawValue }
    var title: String { self == .haiku ? "Haiku 5.5（最快、最便宜）" : "Sonnet 5.5（更自然、較慢較貴）" }
    static var current: ClaudeModel {
        ClaudeModel(rawValue: UserDefaults.standard.string(forKey: "claudeModel") ?? "") ?? .haiku
    }
}

/// 預設目標語言；啟動後會改成 iOS 實際支援的繁體中文代碼
let fallbackTarget = Locale.Language(identifier: "zh-TW")

@MainActor
final class Translator: ObservableObject {
    /// 只會回覆一次的 continuation 包裝（逾時或 session 結束都不會卡住）
    final class Reply {
        private var cont: CheckedContinuation<[String], Error>?
        private let lock = NSLock()
        init(_ c: CheckedContinuation<[String], Error>) { cont = c }
        func finish(_ r: Result<[String], Error>) {
            lock.lock(); let c = cont; cont = nil; lock.unlock()
            c?.resume(with: r)
        }
    }

    enum Job {
        case translate([String], Reply)
    }

    private var streams: [String: AsyncStream<Job>.Continuation] = [:]
    private var cache: [String: String] = [:]
    @Published var lastEngineUsed = ""
    @Published var lastError = ""
    /// 最近一次完全翻不出來的原因（空字串＝成功）
    @Published var lastFailure = ""
    /// 上一次全部的句子都翻過，直接用記住的結果，沒有連網
    @Published var lastFromCache = false
    /// iOS 支援的繁體中文（啟動時查詢）
    @Published var target: Locale.Language?
    /// 各來源語言的離線包狀態，例如 ["en": "已下載"]
    @Published var status: [String: String] = [:]

    func resolveTarget() async {
        let langs = await LanguageAvailability().supportedLanguages
        let t = langs.first(where: { $0.languageCode == .chinese && $0.script == .hanTraditional })
            ?? langs.first(where: { $0.languageCode == .chinese && $0.region == .taiwan })
            ?? fallbackTarget
        target = t
        await refreshStatus()
    }

    func refreshStatus() async {
        let t = target ?? fallbackTarget
        let a = LanguageAvailability()
        for s in ["en", "ja"] {
            let st = await a.status(from: Locale.Language(identifier: s), to: t)
            switch st {
            case .installed: status[s] = "已下載 ✅"
            case .supported: status[s] = "未下載"
            case .unsupported: status[s] = "不支援 ❌"
            @unknown default: status[s] = "未知"
            }
        }
    }

    // 由隱藏的 TranslationHost 呼叫
    func makeStream(for source: String) -> AsyncStream<Job> {
        let (stream, cont) = AsyncStream<Job>.makeStream()
        streams[source]?.finish()
        streams[source] = cont
        return stream
    }

    func translate(_ texts: [String], lang: String, engine: Engine) async -> [String] {
        let todo = texts.filter { cache[key($0, lang, engine)] == nil }
        lastFromCache = todo.isEmpty
        if todo.isEmpty { lastFailure = "" }
        if !todo.isEmpty {
            var result: [String]?
            // 有金鑰的線上服務優先；沒金鑰或失敗就往下用 Apple 離線
            if let acct = engine.keyAccount {
                let k = Keychain.get(acct)
                if k.isEmpty {
                    lastError = "\(engine.title) 還沒填金鑰，先用 Apple 離線翻譯"
                } else {
                    do {
                        switch engine {
                        case .deepl:
                            result = try await Self.deepl(todo, lang: lang, key: k)
                            lastEngineUsed = "DeepL"
                        case .claude:
                            result = try await Self.claude(todo, lang: lang, key: k, model: ClaudeModel.current.rawValue)
                            lastEngineUsed = "Claude（\(ClaudeModel.current.title)）"
                        default:
                            result = try await Self.googleCloud(todo, lang: lang, key: k)
                            lastEngineUsed = "Google Cloud"
                        }
                    } catch {
                        lastError = "\(engine.title) 失敗：\(error.localizedDescription)，改用 Apple 離線"
                    }
                }
            }
            // 自動：Google 優先（每段同時送出，速度約等於翻一段）
            if result == nil && (engine == .auto || engine == .google) {
                do {
                    result = try await Self.googleAll(todo)
                    lastEngineUsed = "Google"
                } catch {
                    lastError = "Google 翻譯失敗：\(error.localizedDescription)"
                }
            }
            if result == nil && engine != .google {
                do {
                    result = try await apple(todo, lang: lang)
                    lastEngineUsed = "Apple"
                } catch {
                    lastError = "Apple 翻譯失敗：\(error.localizedDescription)"
                }
            }
            lastFailure = result == nil ? (lastError.isEmpty ? "所有翻譯方式都失敗" : lastError) : ""
            if let result {
                if lastEngineUsed != "Apple" || engine == .apple { lastError = "" }
                for (s, r) in zip(todo, result) { cache[key(s, lang, engine)] = r }
                if cache.count > 500 { cache.removeAll() }
            }
        }
        return texts.map { cache[key($0, lang, engine)] ?? $0 }
    }

    private func key(_ s: String, _ l: String, _ e: Engine) -> String { e.rawValue + "|" + l + "|" + s }

    /// Google Cloud Translation（v2，API 金鑰）
    static func googleCloud(_ texts: [String], lang: String, key: String) async throws -> [String] {
        var c = URLComponents(string: "https://translation.googleapis.com/language/translate/v2")!
        c.queryItems = [.init(name: "key", value: key)]
        var req = URLRequest(url: c.url!)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "q": texts, "source": lang, "target": "zh-TW", "format": "text"])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (resp as? HTTPURLResponse)?.statusCode == 200,
              let list = (root?["data"] as? [String: Any])?["translations"] as? [[String: Any]],
              list.count == texts.count else {
            let msg = ((root?["error"] as? [String: Any])?["message"] as? String) ?? "回應格式錯誤"
            throw NSError(domain: "Translator", code: 4, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return list.map { ($0["translatedText"] as? String) ?? "" }
    }

    /// DeepL（API 金鑰；免費版金鑰結尾是 :fx，走 api-free 網址）
    static func deepl(_ texts: [String], lang: String, key: String) async throws -> [String] {
        let host = key.hasSuffix(":fx") ? "api-free.deepl.com" : "api.deepl.com"
        var req = URLRequest(url: URL(string: "https://\(host)/v2/translate")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("DeepL-Auth-Key \(key)", forHTTPHeaderField: "Authorization")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": texts, "source_lang": lang.uppercased(), "target_lang": "ZH-HANT"])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard code == 200, let list = root?["translations"] as? [[String: Any]], list.count == texts.count else {
            let msg: String
            switch code {
            case 403: msg = "金鑰無效"
            case 456: msg = "本月額度用完"
            default: msg = (root?["message"] as? String) ?? "HTTP \(code)"
            }
            throw NSError(domain: "Translator", code: 5, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        return list.map { ($0["text"] as? String) ?? "" }
    }

    private func apple(_ texts: [String], lang: String) async throws -> [String] {
        guard let c = streams[lang] else {
            throw NSError(domain: "Translator", code: 1, userInfo: [NSLocalizedDescriptionKey: "翻譯服務尚未就緒"])
        }
        return try await withCheckedThrowingContinuation { cont in
            let reply = Reply(cont)
            c.yield(.translate(texts, reply))
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                reply.finish(.failure(NSError(domain: "Translator", code: 3,
                    userInfo: [NSLocalizedDescriptionKey: "逾時（可能在背景或尚未下載語言）"])))
            }
        }
    }

    /// Claude（API 金鑰）：整個畫面的段落一次送出，要求照順序回一個 JSON 字串陣列
    static func claude(_ texts: [String], lang: String, key: String, model: String) async throws -> [String] {
        let src = lang == "ja" ? "Japanese" : "English"
        let system = """
        You translate text captured from a phone screen (forum posts, comments, chat, social media, \
        game dialogue) from \(src) into Traditional Chinese as written in Taiwan. Write the way a \
        Taiwanese reader would naturally phrase it online: fluent, casual where the original is casual, \
        with slang and memes rendered by meaning rather than word for word. Use Taiwan vocabulary \
        (for example 軟體, 網路, 影片, 訊息), not Mainland terms. Keep usernames, product names, \
        numbers, URLs and emoji unchanged. The text came from OCR, so if a word looks misread, \
        translate what was most likely meant.
        The input is a JSON array of text blocks. Reply with only a JSON array of strings: the same \
        number of items in the same order, one translation per block, with no notes or extra text.
        """
        let payload = String(data: try JSONSerialization.data(withJSONObject: texts), encoding: .utf8) ?? "[]"
        var req = URLRequest(url: URL(string: "https://api.anthropic.com/v1/messages")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 20
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue(key, forHTTPHeaderField: "x-api-key")
        req.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": model,
            "max_tokens": 8000,
            "output_config": ["effort": "low"],
            "system": system,
            "messages": [["role": "user", "content": payload]],
        ] as [String: Any])
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard code == 200 else {
            let msg: String
            switch code {
            case 401: msg = "金鑰無效"
            case 402, 403: msg = (((root?["error"] as? [String: Any])?["message"] as? String) ?? "帳戶沒有額度或沒有權限")
            case 429: msg = "請求太頻繁，稍後再試"
            case 529: msg = "Claude 目前忙碌中"
            default: msg = ((root?["error"] as? [String: Any])?["message"] as? String) ?? "HTTP \(code)"
            }
            throw NSError(domain: "Translator", code: 6, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        let text = ((root?["content"] as? [[String: Any]]) ?? [])
            .filter { ($0["type"] as? String) == "text" }
            .compactMap { $0["text"] as? String }
            .joined()
        // 從回覆裡取出 JSON 陣列（容許前後多了空白或 ``` 標記）
        guard let a = text.firstIndex(of: "["), let b = text.lastIndex(of: "]"), a < b,
              let arr = try? JSONSerialization.jsonObject(with: Data(text[a...b].utf8)) as? [Any] else {
            throw NSError(domain: "Translator", code: 7, userInfo: [NSLocalizedDescriptionKey: "回應格式錯誤"])
        }
        let out = arr.map { ($0 as? String) ?? "" }
        guard out.count == texts.count else {
            throw NSError(domain: "Translator", code: 8, userInfo: [NSLocalizedDescriptionKey: "回傳段數不符"])
        }
        return out
    }

    /// 多段同時翻譯，保持原本順序
    static func googleAll(_ texts: [String]) async throws -> [String] {
        try await withThrowingTaskGroup(of: (Int, String).self) { g in
            for (i, t) in texts.enumerated() { g.addTask { (i, try await google(t)) } }
            var out = texts
            for try await (i, r) in g { out[i] = r }
            return out
        }
    }

    static func google(_ text: String) async throws -> String {
        var c = URLComponents(string: "https://translate.googleapis.com/translate_a/single")!
        c.queryItems = [
            .init(name: "client", value: "gtx"),
            .init(name: "sl", value: "auto"),
            .init(name: "tl", value: "zh-TW"),
            .init(name: "dt", value: "t"),
            .init(name: "q", value: text),
        ]
        var req = URLRequest(url: c.url!)
        req.timeoutInterval = 8
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [Any],
              let segs = root.first as? [Any] else {
            throw NSError(domain: "Translator", code: 2, userInfo: [NSLocalizedDescriptionKey: "回應格式錯誤"])
        }
        return segs.compactMap { ($0 as? [Any])?.first as? String }.joined()
    }
}

/// 隱藏的 SwiftUI 視圖，持有 Apple TranslationSession（iOS 18 只能這樣取得 session）
struct TranslationHost: View {
    let source: String     // "en" / "ja"
    @ObservedObject var translator: Translator
    @State private var config: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(config) { session in
                let stream = await translator.makeStream(for: source)
                for await job in stream {
                    switch job {
                    case .translate(let texts, let reply):
                        do {
                            let reqs = texts.enumerated().map {
                                TranslationSession.Request(sourceText: $0.element, clientIdentifier: String($0.offset))
                            }
                            let resps = try await session.translations(from: reqs)
                            var out = texts
                            for r in resps {
                                if let id = r.clientIdentifier, let i = Int(id), i < out.count { out[i] = r.targetText }
                            }
                            reply.finish(.success(out))
                        } catch {
                            reply.finish(.failure(error))
                        }
                    }
                }
            }
            .onChange(of: translator.target, initial: true) { _, t in
                guard let t else { return }
                config = .init(source: Locale.Language(identifier: source), target: t)
            }
    }
}

/// 依序下載語言包（一次只跳一個系統下載視窗）
struct LanguageDownloader: ViewModifier {
    @ObservedObject var translator: Translator
    @Binding var queue: [String]
    @State private var config: TranslationSession.Configuration?
    @State private var current = ""

    func body(content: Content) -> some View {
        content
            .translationTask(config) { session in
                var msg = ""
                do {
                    try await session.prepareTranslation()
                } catch {
                    msg = error.localizedDescription
                }
                let m = msg
                await MainActor.run {
                    if !m.isEmpty { translator.lastError = "下載\(current)語言包失敗：\(m)" }
                }
                await translator.refreshStatus()
                await MainActor.run { next() }
            }
            .onChange(of: queue) { old, new in
                if old.isEmpty && !new.isEmpty { next() }
            }
    }

    @MainActor private func next() {
        guard !queue.isEmpty else { config = nil; return }
        let s = queue.removeFirst()
        current = s == "en" ? "英文" : "日文"
        config = .init(source: Locale.Language(identifier: s), target: translator.target ?? fallbackTarget)
    }
}
