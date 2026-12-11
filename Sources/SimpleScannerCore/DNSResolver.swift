import Foundation
import Darwin

public enum DNSResolver {
    private static let queue = DispatchQueue(label: "simplescanner.dns", qos: .utility, attributes: .concurrent)

    /// Reverse lookup through the system resolver (which answers `.local` names via mDNSResponder),
    /// raced against a timeout. `getnameinfo` cannot be cancelled, so a slow lookup finishes on its own
    /// and its result is discarded.
    public static func reverseLookup(_ ip: String, timeout: Duration = .seconds(1)) async -> String? {
        guard !Task.isCancelled else { return nil }
        let state = ResumeOnce()
        final class TaskBox: @unchecked Sendable {
            private let lock = NSLock()
            private var sleepTask: Task<Void, Never>?
            private var cancelAction: (@Sendable () -> Void)?

            func setCancelAction(_ action: @escaping @Sendable () -> Void) {
                lock.withLock { cancelAction = action }
            }

            func setSleepTask(_ task: Task<Void, Never>) {
                lock.withLock { sleepTask = task }
            }

            func finishAndCancelSleep() {
                let t: Task<Void, Never>? = lock.withLock {
                    let current = sleepTask
                    sleepTask = nil
                    cancelAction = nil
                    return current
                }
                t?.cancel()
            }

            func cancel() {
                let pair: (Task<Void, Never>?, (@Sendable () -> Void)?) = lock.withLock {
                    let out = (sleepTask, cancelAction)
                    sleepTask = nil
                    cancelAction = nil
                    return out
                }
                pair.0?.cancel()
                pair.1?()
            }
        }
        let box = TaskBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                box.setCancelAction { state.fire { continuation.resume(returning: nil) } }

                if Task.isCancelled {
                    box.cancel()
                    return
                }

                Task {
                    let result = await rawLookup(ip)
                    box.finishAndCancelSleep()
                    state.fire { continuation.resume(returning: result) }
                }
                let sleepTask = Task {
                    try? await Task.sleep(for: timeout)
                    state.fire { continuation.resume(returning: nil) }
                }
                box.setSleepTask(sleepTask)
            }
        } onCancel: {
            box.cancel()
        }
    }

    private static func rawLookup(_ ip: String) async -> String? {
        await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
            queue.async {
                var sin = sockaddr_in()
                sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                sin.sin_family = sa_family_t(AF_INET)
                guard inet_pton(AF_INET, ip, &sin.sin_addr) == 1 else {
                    continuation.resume(returning: nil)
                    return
                }
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let rc = withUnsafePointer(to: &sin) { ptr -> Int32 in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPtr in
                        getnameinfo(sockaddrPtr, socklen_t(MemoryLayout<sockaddr_in>.size), &hostBuf, socklen_t(NI_MAXHOST), nil, 0, NI_NAMEREQD)
                    }
                }
                if rc == 0 {
                    let host = String(cString: hostBuf)
                    continuation.resume(returning: host.isEmpty ? nil : host)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}
