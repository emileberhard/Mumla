import CryptoKit
import Foundation

nonisolated extension Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
