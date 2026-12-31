//
//  NetworkConnectivityMonitor.swift
//  InternxtDesktop
//

import Foundation
import Network

final class NetworkConnectivityMonitor: ObservableObject {
    @Published private(set) var isOnline: Bool = true

    private let queue = DispatchQueue(label: "com.internxt.network.monitor")
    private var monitor: NWPathMonitor?

    deinit {
        stop()
    }

    func start() {
        guard monitor == nil else { return }
        let pathMonitor = NWPathMonitor()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isOnline != online else { return }
                self.isOnline = online
            }
        }
        pathMonitor.start(queue: queue)
        monitor = pathMonitor
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}
