import Foundation
import Network

/// 主程式端：在 127.0.0.1 監聽，等廣播擴充連進來
final class LinkServer {
    var onMessage: ((LinkMessage) -> Void)?     // 主執行緒呼叫
    var onConnected: (() -> Void)?             // 主執行緒呼叫
    /// 監聽狀態（顯示在主畫面，方便判斷是哪一端出問題）
    var onStatus: ((String) -> Void)?          // 主執行緒呼叫
    private var listener: NWListener?
    private var current: LinkConnection?

    func start() {
        if let l = listener, l.state == .ready || l.state == .setup { return }
        listener?.cancel()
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
                    self.status("等待廣播連線（連接埠 \(Link.port)）")
                case .waiting(let e):
                    self.status("連接埠等待中：\(e.localizedDescription)")
                    Link.queue.asyncAfter(deadline: .now() + 2) { [weak self] in self?.restart() }
                case .failed(let e):
                    self.status("連接埠開啟失敗：\(e.localizedDescription)")
                    Link.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restart() }
                default: break
                }
            }
            l.start(queue: Link.queue)
            listener = l
        } catch {
            status("連接埠開啟失敗：\(error.localizedDescription)")
            Link.queue.asyncAfter(deadline: .now() + 1) { [weak self] in self?.restart() }
        }
    }

    func restart() {
        listener?.cancel()
        listener = nil
        start()
    }

    private func status(_ s: String) {
        DispatchQueue.main.async { [weak self] in self?.onStatus?(s) }
    }

    private func accept(_ c: NWConnection) {
        current?.cancel()
        let lc = LinkConnection(c)
        lc.onMessage = { [weak self] m in DispatchQueue.main.async { self?.onMessage?(m) } }
        lc.onState = { [weak self] st in
            switch st {
            case .ready:
                self?.status("廣播已連上")
                DispatchQueue.main.async { self?.onConnected?() }
            case .failed(let e):
                self?.status("廣播連線中斷：\(e.localizedDescription)")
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
