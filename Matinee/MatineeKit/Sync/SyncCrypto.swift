import CryptoKit
import Foundation
import Security

/// Pairing code generation and HKDF-SHA256 key derivation for TLS-PSK device sync.
public enum SyncCrypto {
    /// Generates a 6-digit pairing code using the OS cryptographic RNG.
    public static func generatePairingCode() -> String {
        var value: UInt32 = 0
        _ = SecRandomCopyBytes(kSecRandomDefault, MemoryLayout<UInt32>.size, &value)
        return String(format: "%06d", Int(value % 1_000_000))
    }

    /// Formats a 6-digit code as `123 456` for display.
    public static func formatPairingCode(_ code: String) -> String {
        let digits = normalizePairingCode(code)
        guard digits.count == 6 else { return digits }
        let mid = digits.index(digits.startIndex, offsetBy: 3)
        return "\(digits[..<mid]) \(digits[mid...])"
    }

    /// Strips spaces/dashes and keeps digits only.
    public static func normalizePairingCode(_ raw: String) -> String {
        String(raw.filter(\.isNumber))
    }

    /// Derives the one-time 32-byte TLS-PSK used only for the short-lived pairing listener.
    public static func derivePairingKey(code: String) -> Data {
        let digits = normalizePairingCode(code)
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: Data(digits.utf8)),
            salt: Data("matinee-pair-v1".utf8),
            info: Data("tls-psk-v1".utf8),
            outputByteCount: 32
        )
        return key.withUnsafeBytes { Data($0) }
    }

    /// Generates a random 256-bit pre-shared key stored in Keychain after pairing completes.
    public static func generateSharedKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
    }

    public static let pairIdentity = Data("matinee-pair-v1".utf8)

    public static func peerIdentity(deviceId: String) -> Data {
        Data("peer:\(deviceId)".utf8)
    }
}
