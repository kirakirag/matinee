import CryptoKit
import Foundation
import Security

/// Pairing secrets and the keys derived from them for TLS-PSK device sync.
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

    /// Generates the random 256-bit secret the pairing QR code carries instead of the 6-digit code.
    public static func generatePairingSecret() -> String {
        SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }.base64EncodedString()
    }

    private static let pairSalt = Data("matinee-pair-v2".utf8)

    /// The one-time TLS-PSK, used only for the short-lived pairing listener, and its identity. `secret` is the QR
    /// code's secret or the 6-digit code.
    static func pairingPSK(secret: String) -> (identity: Data, key: Data) {
        let identity = Data((secret.count == 6 ? "matinee-pair-v2-code" : "matinee-pair-v2-qr").utf8)
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(secret.utf8)), salt: pairSalt,
                                         info: identity, outputByteCount: 32)
        return (identity, key.withUnsafeBytes { Data($0) })
    }

    /// The permanent 256-bit key, which both devices derive from their own private key and the other's public one, so
    /// it's never sent. Nil if `other` isn't a valid public key.
    static func sharedKey(_ own: Curve25519.KeyAgreement.PrivateKey, with other: Data) -> Data? {
        guard let key = try? Curve25519.KeyAgreement.PublicKey(rawRepresentation: other),
              let secret = try? own.sharedSecretFromKeyAgreement(with: key) else { return nil }
        let publicKeys = [own.publicKey.rawRepresentation, other].sorted { $0.lexicographicallyPrecedes($1) }
        return secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: pairSalt, sharedInfo: publicKeys[0] + publicKeys[1],
                                              outputByteCount: 32).withUnsafeBytes { Data($0) }
    }

    public static func peerIdentity(deviceId: String) -> Data {
        Data("peer:\(deviceId)".utf8)
    }
}
