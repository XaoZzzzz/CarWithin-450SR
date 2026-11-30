// SPDX-License-Identifier: AGPL-3.0-or-later
// SPDX-FileCopyrightText: CarWithin-450SR 二次开发
//
// LogServer：投屏运行期间提供 GET /logs，返回全量日志文本。
// 用途：测试时从手机浏览器直接打开 http://<iPhone IP>:8090/logs，
// 全选复制即可拿到完整日志（构建标识 + 车把事件 + 最近 1000 条日志），
// 不再受应用内日志窗口滚动覆盖的影响。

import Foundation
import Network

final class LogServer {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "CarWithin.LogServer")
    private var logProvider: (() -> String)?
    private(set) var isRunning = false

    func start(port: UInt16 = 8090, logProvider: @escaping () -> String) {
        stop()
        self.logProvider = logProvider
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        guard let listener = try? NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!) else { return }
        listener.newConnectionHandler = { [weak self] connection in
            self?.handle(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
        isRunning = true
    }

    func stop() {
        listener?.cancel()
        listener = nil
        logProvider = nil
        isRunning = false
    }

    private func handle(_ connection: NWConnection) {
        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] _, _, _, error in
            guard let self, error == nil else { connection.cancel(); return }
            let body = Data((self.logProvider?() ?? "").utf8)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(header.utf8) + body, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
