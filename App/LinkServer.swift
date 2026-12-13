import Foundation
import Network

/// 主程式端：在 127.0.0.1 監聽，等廣播擴充連進來。
///
/// 「有沒有連上」不看這裡，只看 AppModel.broadcasting（最近 6 秒內有沒有收到擴充的訊號），
/// 這裡只回報「連接埠」本身的狀態，兩邊才不會互相矛盾。
final class LinkServer {
    var onMessage: ((LinkMessage) -> Void)?     // 主執行緒呼叫
    var onConnected: (() -> Void)?             // 主執行緒呼叫
    /// 連線斷掉（主執行緒呼叫，參數是原因）
    var onDisconnected: ((String) -> Void)?
    /// 連接埠狀態（主執行緒呼叫）
    var onStatus: ((String) -> Void)?
    private var listener: NWListener?
    private var current: LinkConnection?

    /// 已經在聽就不動
    func start() {
        Link.queue.async { [weak self] in self?.startLocked(force: false) }
    }

    /// 不管現在狀態，關掉重開監聽。App 在背景被暫停過時，系統可能已經把監聽收回，表面上看不出來。
    /// 已經連上的連線不受影響。
    func restart() {
        Link.queue.async { [weak self] in self?.startLocked(force: true) }
    }

    private func startLocked(force: Bool) {
        if !force, let l = listener, l.state == .ready || l.state == .setup { return }
        listener?.cancel()
        listener = nil
        do {
            // 直接綁定 127.0.0.1，不限制介面類型（requiredInterfaceType = .loopback 在部分 iOS 版本會一直等不到可用介面）
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Link.port)!)
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.stateUpdateHandler = { [weak self, weak l] st in
                guard let self, let l, self.listener === l else { return }
                switch st {
                case .ready:
                    self.status("連接埠已開啟，等廣播連進來")
                case .waiting(let e):
                    self.status("連接埠等待中：\(e.localizedDescription)")
                    Link.queue.asyncAfter(deadline: .now() + 2) { [weak self, weak l] in
                        guard let self, let l, self.listener === l else { return }
                        self.startLocked(force: true)
                    }
                case .failed(let e):
                    self.status("連接埠開啟失敗：\(e.localizedDescription)")
                    Link.queue.asyncAfter(deadline: .now() + 1) { [weak self, weak l] in
                        guard let self, let l, self.listener === l else { return }
                        self.startLocked(force: true)
                    }
                default: break
                }
            }
            listener = l
            l.start(queue: Link.queue)
        } catch {
            status("連接埠開啟失敗：\(error.localizedDescription)")
            Link.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.startLocked(force: true) }
        }
    }

    private func status(_ s: String) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(s) }
    }

    private func accept(_ c: NWConnection) {
        current?.cancel()
        let lc = LinkConnection(c)
        lc.onMessage = { [weak self] m in DispatchQueue.main.async { self?.onMessage?(m) } }
        lc.onState = { [weak self, weak lc] st in
            guard let self else { return }
            switch st {
            case .ready:
                DispatchQueue.main.async { self.onConnected?() }
            case .failed(let e):
                if self.current === lc { self.current = nil }
                let why = e.localizedDescription
                DispatchQueue.main.async { self.onDisconnected?(why) }
            case .cancelled:
                // 被新的連線取代時也會走到這裡，那種不用回報
                if let lc, self.current === lc {
                    self.current = nil
                    DispatchQueue.main.async { self.onDisconnected?("連線已關閉") }
                }
            default: break
            }
        }
        current = lc
        lc.start()
    }

    func send(_ m: LinkMessage) {
        Link.queue.async { [weak self] in self?.current?.send(m) }
    }
}
