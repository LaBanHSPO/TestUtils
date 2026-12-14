import CoreFoundation
import Foundation

/// Bridges a Darwin notification (the extension -> app "something changed"
/// signal) into a main-queue closure.
final class DarwinObserver {
    private let name: String
    private let handler: () -> Void
    private var isObserving = false

    init(name: String, handler: @escaping () -> Void) {
        self.name = name
        self.handler = handler
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            Unmanaged.passUnretained(self).toOpaque(),
            { _, observer, _, _, _ in
                guard let observer else { return }
                let instance = Unmanaged<DarwinObserver>.fromOpaque(observer).takeUnretainedValue()
                instance.fire()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
        isObserving = true
    }

    deinit {
        if isObserving {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(name as CFString),
                nil
            )
        }
    }

    fileprivate func fire() {
        DispatchQueue.main.async { [weak self] in
            self?.handler()
        }
    }
}
