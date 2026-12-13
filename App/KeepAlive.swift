import AVFoundation

/// 讓 PiP翻譯 切到別的 App 時不會被系統暫停。
///
/// iOS 會把在背景的 App 暫停（計時器停、網路連線被系統收回），
/// 子母畫面顯示「暫停中」的畫面並不會讓 App 繼續執行。
/// 暫停時，廣播擴充送來的訊號沒人收、連線也會被系統關掉，按子母畫面的鍵就會顯示「廣播沒有連線」。
///
/// 做法：子母畫面開著或廣播在跑時，播放一段聽不到的靜音（和其他 App 的聲音混在一起，不會打斷遊戲或影片），
/// 有在播放聲音的 App 系統不會暫停。Info.plist 已經有 UIBackgroundModes = audio。
@MainActor
final class KeepAlive {
    private var player: AVAudioPlayer?
    private(set) var running = false
    private var observers: [NSObjectProtocol] = []
    private var lastRetry = Date.distantPast

    init() {
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] n in
            let raw = n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            MainActor.assumeIsolated {
                guard let self else { return }
                if raw == AVAudioSession.InterruptionType.ended.rawValue {
                    if self.running {
                        Diag.log("聲音被別的 App 打斷後恢復，重新保持背景執行")
                        self.play()
                    }
                } else if raw == AVAudioSession.InterruptionType.began.rawValue, self.running {
                    Diag.log("聲音被別的 App 打斷（來電或其他 App 獨占聲音），背景執行可能會停", .warn)
                }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.running else { return }
                Diag.log("系統聲音服務重新啟動，重新保持背景執行", .warn)
                self.player = nil
                self.play()
            }
        })
    }

    /// 需要時開、不需要時關（每秒由 AppModel 呼叫）
    func set(_ on: Bool) {
        if on == running {
            // 開著但播放器被系統停掉了（例如被打斷），補播
            if on, player?.isPlaying != true, Date().timeIntervalSince(lastRetry) > 5 {
                lastRetry = Date()
                Diag.log("靜音播放停了，重新播放", .warn)
                play()
            }
            return
        }
        running = on
        if on {
            play()
            Diag.log("開始在背景保持執行（播放聽不到的靜音，不影響其他 App 的聲音）", .ok)
        } else {
            player?.stop()
            Diag.log("不需要在背景執行了，停止播放靜音")
        }
    }

    private func play() {
        let s = AVAudioSession.sharedInstance()
        do {
            // mixWithOthers：和遊戲、影片的聲音混在一起，不會讓它們停掉
            try s.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try s.setActive(true)
        } catch {
            Diag.log("聲音設定失敗，App 在背景可能會被暫停：\(error.localizedDescription)", .error)
        }
        if player == nil {
            do {
                let p = try AVAudioPlayer(data: Self.silentWAV)
                p.numberOfLoops = -1
                p.volume = 1   // 資料本身全是 0，音量多少都聽不到
                p.prepareToPlay()
                player = p
            } catch {
                Diag.log("無法建立靜音播放器，App 在背景可能會被暫停：\(error.localizedDescription)", .error)
                return
            }
        }
        if player?.play() != true {
            Diag.log("靜音播放沒有開始，App 在背景可能會被暫停", .error)
        }
    }

    /// 1 秒、8 kHz、16 位元單聲道的全零 WAV
    private static let silentWAV: Data = {
        let rate: UInt32 = 8000
        let samples = rate
        let dataBytes = samples * 2
        var d = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; d.append(Data(bytes: &x, count: 2)) }
        d.append(contentsOf: Array("RIFF".utf8)); u32(36 + dataBytes)
        d.append(contentsOf: Array("WAVE".utf8))
        d.append(contentsOf: Array("fmt ".utf8)); u32(16); u16(1); u16(1); u32(rate); u32(rate * 2); u16(2); u16(16)
        d.append(contentsOf: Array("data".utf8)); u32(dataBytes)
        d.append(Data(count: Int(dataBytes)))
        return d
    }()
}
