import Foundation
import Observation
import SwiftUI

nonisolated enum LibraryStatus: Equatable, Sendable {
    case checkingAccount
    case libraryInUse
    case openFailed
    case checkingCloud
    case receiving(captures: Int)
    case upToDate
    case failed(message: String, lastSuccess: Date?)

    var text: Text {
        switch self {
        case .libraryInUse: Text("Quit the other copy of Mumla to sync your dictations")
        case .openFailed: Text("Couldn't open your dictations")
        case .checkingAccount: Text("Checking account")
        case .checkingCloud: Text("Checking iCloud")
        case .receiving(let captures): Text("Receiving from iCloud · \(captures) so far")
        case .upToDate: Text("Up to date")
        case .failed(let message, let lastSuccess):
            if let lastSuccess {
                Text("\(message) · Updated \(lastSuccess, format: .dateTime.hour().minute()) · Retrying automatically")
            } else {
                Text("\(message) · Retrying automatically")
            }
        }
    }

    var announcement: LocalizedStringResource? {
        switch self {
        case .libraryInUse, .openFailed: nil
        case .checkingAccount: "Checking account"
        case .checkingCloud, .receiving: "Receiving from iCloud"
        case .upToDate: "Up to date"
        case .failed: "iCloud check failed"
        }
    }
}

nonisolated struct VisibleRefreshSchedule: Equatable, Sendable {
    static let delays: [Duration] = [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(15), .seconds(30), .seconds(60)]
    private var step = 0

    mutating func next(changed: Bool) -> Duration {
        step = changed ? 0 : min(step + 1, Self.delays.count - 1)
        return Self.delays[step]
    }
}

@MainActor
@Observable
final class LibraryActivity {
    nonisolated static let revealDelay: Duration = .seconds(1)
    nonisolated static let completionLinger: Duration = .seconds(2)

    private enum Phase: Equatable {
        case idle, checkingAccount, checking, receiving(Int), failed(String)
    }

    private(set) var status: LibraryStatus?
    @ObservationIgnored private var phase = Phase.idle
    @ObservationIgnored private var revealed = false
    @ObservationIgnored private var lastSuccess: Date?
    @ObservationIgnored private var awaited = false
    @ObservationIgnored private var timer: Task<Void, Never>?

    func userWaiting() {
        awaited = true
        if revealed { publish() }
    }

    func checkingAccount() {
        guard phase == .idle else { return }
        begin(.checkingAccount)
    }

    func openFailed(_ error: any Error) {
        timer?.cancel()
        phase = .idle
        revealed = false
        status = (error as? POSIXError)?.code == .EWOULDBLOCK ? .libraryInUse : .openFailed
    }

    func accountSettled() {
        guard phase == .checkingAccount else { return }
        timer?.cancel()
        phase = .idle
        revealed = false
        status = nil
    }

    func handle(_ event: LibraryReceiveEvent) {
        switch event {
        case .checking:
            switch phase {
            case .checking, .receiving: break
            case .idle, .checkingAccount, .failed: begin(.checking)
            }
        case .received(let captures):
            phase = .receiving(captures)
            if revealed { publish() }
        case .caughtUp: break
        case .completed:
            lastSuccess = .now
            end()
        case .failed(let summary):
            timer?.cancel()
            phase = .failed(summary.message)
            revealed = true
            publish()
        }
    }

    private func begin(_ next: Phase) {
        timer?.cancel()
        phase = next
        revealed = false
        status = nil
        timer = Task { [weak self] in
            do { try await Task.sleep(for: Self.revealDelay) } catch { return }
            guard let self, self.phase != .idle else { return }
            self.revealed = true
            self.publish()
        }
    }

    private func end() {
        timer?.cancel()
        awaited = false
        let wasVisible = revealed && status != nil && status != .upToDate
        phase = .idle
        revealed = false
        guard wasVisible else {
            status = nil
            return
        }
        status = .upToDate
        timer = Task { [weak self] in
            do { try await Task.sleep(for: Self.completionLinger) } catch { return }
            guard let self, self.phase == .idle else { return }
            self.status = nil
        }
    }

    private func publish() {
        let next: LibraryStatus? = switch phase {
        case .idle: nil
        case .checkingAccount: .checkingAccount
        case .checking: awaited ? .checkingCloud : nil
        case .receiving(let captures): captures > 0 ? .receiving(captures: captures) : awaited ? .checkingCloud : nil
        case .failed(let message): .failed(message: message, lastSuccess: lastSuccess)
        }
        if next.map(Self.kind) != status.map(Self.kind), let announcement = next?.announcement {
            AccessibilityNotification.Announcement(AttributedString(localized: announcement)).post()
        }
        status = next
    }

    private nonisolated static func kind(_ status: LibraryStatus) -> Int {
        switch status {
        case .checkingAccount: 0
        case .checkingCloud, .receiving: 1
        case .upToDate: 2
        case .failed: 3
        case .libraryInUse, .openFailed: 4
        }
    }
}
