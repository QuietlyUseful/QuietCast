#if os(Android)
import Foundation
import Synchronization

/// The transfer engine port's Android half: the bridge's engine over
/// user-initiated data transfer jobs, once installed. Before that, every
/// transfer fails at once with a sentence a listener can read, through the
/// same path a real failure takes, so nothing downstream needs to know.
public enum PlatformTransfers {
    /// The bridge's engine (user-initiated data transfer jobs), installed at
    /// startup. Until then, and in the shared tests, `UnavailableTransferEngine`.
    public static func install(_ make: @escaping @Sendable (String, PinnedHosts, any TransferEngineDelegate) -> any TransferEngine) {
        installed.withLock { $0 = make }
    }

    public static func engine(identifier: String, pins: PinnedHosts, delegate: any TransferEngineDelegate) -> any TransferEngine {
        installed.withLock { $0 }?(identifier, pins, delegate) ?? UnavailableTransferEngine(delegate: delegate)
    }

    private static let installed = Mutex<(@Sendable (String, PinnedHosts, any TransferEngineDelegate) -> any TransferEngine)?>(nil)
}

final class UnavailableTransferEngine: TransferEngine, @unchecked Sendable {
    private weak var delegate: (any TransferEngineDelegate)?
    private let nextID = Mutex(1)

    init(delegate: any TransferEngineDelegate) { self.delegate = delegate }

    var allowsCellularAccess: Bool { true }

    func prepare(_ request: URLRequest, label: String) -> any TransferTask { task(label) }
    func prepare(resumingFrom resumeData: Data, label: String) -> any TransferTask { task(label) }
    func transfers() async -> [any TransferTask] { [] }

    private func task(_ label: String) -> any TransferTask {
        let id = nextID.withLock { id in defer { id += 1 }; return id }
        return Refused(transferID: id, label: label, engine: self)
    }

    fileprivate func refuse(_ task: Refused) {
        delegate?.transferFailed(
            task.transferID,
            label: task.label,
            reason: CoreStrings.text("Downloads aren't available on Android yet."),
            resumeData: nil
        )
    }

    final class Refused: TransferTask, @unchecked Sendable {
        let transferID: Int
        let label: String?
        private weak var engine: UnavailableTransferEngine?
        init(transferID: Int, label: String, engine: UnavailableTransferEngine) {
            self.transferID = transferID
            self.label = label
            self.engine = engine
        }
        var isLive: Bool { false }
        func begin() { engine?.refuse(self) }
        func cancel() {}
        func cancelKeepingResumeData() async -> Data? { nil }
    }
}
#endif
