# PiP 翻譯（iOS 私人用）

把螢幕上**自己框選的範圍**裡的英文／日文，即時翻成**繁體中文**，顯示在子母畫面（PiP）浮動視窗裡。
不上架 App Store、不需要 Mac、不需要付費開發者帳號。

## 運作方式

```
[螢幕廣播擴充]  ReplayKit 擷取整個螢幕
      │  只裁切你框的範圍 → Vision OCR（英/日）
      ▼  127.0.0.1 本機連線
[主程式]  翻譯（Apple 離線 或 Google 線上）
      ▼
[子母畫面]  顯示繁中翻譯（可拖到螢幕任何位置、可縮放）
```

## 一、在 GitHub 上編譯（只要瀏覽器）

1. 打開此 repo 的 **Actions** → 左邊選 **Build PiPTranslator IPA** → **Run workflow**。
   （可改 Bundle ID，例如 `tw.你的名字.pipxlate`，避免和別人重複）
2. 約 3～5 分鐘後，點進該次執行，最下方 **Artifacts** 下載 `PiPTranslator-ipa`（zip，解開得到 `PiPTranslator.ipa`）。

> 每次 push 到 `PiPTranslator/` 也會自動重新編譯。

## 二、在 Windows 11 安裝到 iPhone（Sideloadly）

1. 安裝 **iTunes**（Apple 官網版，非 Microsoft Store 版較穩）與 **Sideloadly**。
2. iPhone 用 USB 接電腦，信任此電腦。
3. 把 `PiPTranslator.ipa` 拖進 Sideloadly，輸入你的 Apple ID（建議用小帳），按 Start。
4. iPhone：**設定 → 一般 → VPN 與裝置管理** → 信任你的 Apple ID。
5. iOS 16 以上需開 **設定 → 隱私權與安全性 → 開發者模式**（重開機後確認）。

**免費 Apple ID 的限制**
- 7 天後簽章過期，要再用 Sideloadly 重簽一次（資料會保留）。Sideloadly 可開啟自動更新簽章（電腦需開著、同網路）。
- 本 App 含 1 個擴充，會佔用 2 個 App ID（免費帳號每 7 天最多 10 個）。

## 三、使用步驟

1. 開啟「PiP翻譯」。第一次可按 **下載 Apple 離線語言包**（英→繁中、日→繁中）。
2. 按 **螢幕廣播按鈕** → 選「PiP翻譯」→ 開始直播。狀態變成「● 廣播中，已連線」。
3. 按 **開啟子母畫面**（或直接回主畫面，會自動縮成子母畫面）。
4. 切到你要翻譯的 App，在子母畫面上點一下叫出按鈕：
   - **中間鍵（⏸ 圖示）**：全螢幕拍一張並翻譯。按鈕幾秒後會自己消失，不會擋住譯文
   - **右邊（往前 10 秒圖示）**：換下一個範圍（上半／下半／字幕區／中間／自訂）並翻譯
   - **左邊（倒退 10 秒圖示）**：用目前範圍再翻一次
   - iOS 不讓 App 改子母畫面的按鈕圖示，浮窗下方會標出每顆按鈕的用途。
   - iPhone 同一時間只能有一個螢幕錄影或廣播，用「螢幕錄影」錄影時翻譯會連不上。
   - 翻不出來時，打開 App 裡的「診斷記錄」，會列出廣播、截圖、辨識、翻譯哪一步失敗，可以截圖或複製給開發者。
5. 子母畫面會顯示那張畫面的縮圖，翻譯貼在原文的位置。

平常廣播只記住最新一張畫面、不做辨識，只有按鍵時才處理，所以幾乎不耗電。
子母畫面或廣播開著時，PiP翻譯 會播放聽不到的靜音，讓 iPhone 不要在背景把它暫停（暫停了就收不到廣播的畫面）。這段靜音會和其他 App 的聲音混在一起，不會讓遊戲或影片停掉。
「自訂」範圍：回到 PiP翻譯，在上一次截取的畫面上拖拉黃色框，會記住。

結束：點螢幕左上角紅色錄影指示 → 停止。

## 設定說明

| 項目 | 說明 |
|---|---|
| 來源語言 | 自動判斷，或固定英文／日文（固定較準） |
| 翻譯引擎 | **自動**（預設）：先用 Google 免金鑰（快、口語通順），沒網路或失敗改用 Apple 離線<br>**Apple 離線**：不上網、隱私最好<br>**Google 線上（免金鑰）**：非官方端點<br>**Google Cloud／DeepL／Claude AI（API 金鑰）**：在 App 裡貼上自己的金鑰，存在 iPhone 鑰匙圈，費用由使用者直接付給該服務；沒填或失敗時改用 Apple 離線。App 內有申請金鑰的步驟說明 |
| 截取方式 | 按鍵才截取（預設），或自動連續翻譯（適合影片字幕，較耗電） |
| 字級／原文／深色／比例 | 子母畫面外觀 |

## 已知限制

- 這不是 iOS 的「疊加層」——iOS 不允許第三方 App 在別的 App 上畫透明框，所以範圍是在截圖上框選，子母畫面是不透明的獨立視窗。
- 只支援**橫書**；漫畫的直書日文 Vision 辨識效果差。
- 有些 App（Netflix 等 DRM 影片）在螢幕錄影時畫面會是黑的，無法辨識。
- 廣播擴充記憶體上限約 50MB，所以範圍太大＋間隔太短時，系統可能中止廣播；縮小範圍或拉長間隔即可。
- 轉向（直/橫）後範圍是依「畫面比例」換算，轉向後建議重新框一次。
- 需要 iOS 18 以上（Apple Translation 框架）。
- 如果別的 App 獨占聲音（例如來電），PiP翻譯 在背景還是可能被暫停；之後按子母畫面的鍵時，App 會自己重新連上廣播（最多等 8 秒）再截取。

## 專案結構

```
PiPTranslator/
├─ project.yml                 XcodeGen 專案設定（CI 上自動產生 .xcodeproj）
├─ App/                        主程式（SwiftUI）
│  ├─ AppModel.swift           狀態、收 OCR、送設定
│  ├─ LinkServer.swift         本機 TCP 伺服器
│  ├─ Translator.swift         Apple / Google 翻譯
│  ├─ PiPManager.swift         子母畫面（AVSampleBufferDisplayLayer）
│  ├─ RegionSelector.swift     拖拉選範圍
│  └─ ContentView.swift        主畫面
├─ BroadcastExtension/
│  └─ SampleHandler.swift      螢幕擷取 + OCR
└─ Shared/Link.swift           兩邊共用的通訊格式
```
