import Foundation
import CryptoKit
import CommonCrypto
import Security

struct EncryptedBackupPayload: Codable {
    var state: PersistentState
    var gatewayKey: String
    var secrets: [String: String]
}

enum BackupError: Error, LocalizedError {
    case invalidPassword
    case tooLarge
    case malformed
    case unsupportedVersion
    case authenticationFailed
    case derivationFailed
    case rollbackFailed

    var errorDescription: String? {
        switch self {
        case .invalidPassword: return "口令至少需要 12 个字符。"
        case .tooLarge: return "备份文件过大，拒绝导入。"
        case .malformed: return "备份文件格式无效。"
        case .unsupportedVersion: return "此备份版本不受支持。"
        case .authenticationFailed: return "口令错误，或备份已被篡改。"
        case .derivationFailed: return "无法安全派生备份加密密钥。"
        case .rollbackFailed: return "钥匙串回滚未能确认；请立即检查凭据并勿启动网关。"
        }
    }
}

/// Versioned, authenticated backup container. Payload and credentials are encrypted together;
/// nothing sensitive is written to a temporary plaintext file.
enum EncryptedBackup {
    private static let format = "allin-ios-encrypted-backup"
    private static let version = 1
    private static let rounds: UInt32 = 600_000
    private static let maximumBytes = 64 * 1024 * 1024
    private static let aad = Data("allin-ios-encrypted-backup|1".utf8)

    private struct Envelope: Codable {
        let format: String
        let version: Int
        let rounds: UInt32
        let salt: Data
        let nonce: Data
        let ciphertext: Data
        let tag: Data
    }

    static func seal(_ payload: EncryptedBackupPayload, passphrase: String) throws -> Data {
        try validate(passphrase)
        let encoder = JSONEncoder.allIn
        let plaintext = try encoder.encode(payload)
        guard plaintext.count <= maximumBytes else { throw BackupError.tooLarge }
        let salt = try randomData(count: 16)
        let nonceData = try randomData(count: 12)
        let key = try deriveKey(passphrase: passphrase, salt: salt)
        let nonce = try AES.GCM.Nonce(data: nonceData)
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce, authenticating: aad)
        let envelope = Envelope(format: format, version: version, rounds: rounds, salt: salt,
                                nonce: nonceData, ciphertext: box.ciphertext, tag: box.tag)
        let data = try encoder.encode(envelope)
        guard data.count <= maximumBytes else { throw BackupError.tooLarge }
        return data
    }

    static func open(_ data: Data, passphrase: String) throws -> EncryptedBackupPayload {
        try validate(passphrase)
        guard data.count <= maximumBytes else { throw BackupError.tooLarge }
        try validateJSON(data)
        guard let envelope = try? JSONDecoder.allIn.decode(Envelope.self, from: data) else {
            throw BackupError.malformed
        }
        guard envelope.format == format, envelope.version == version,
              envelope.rounds == rounds, envelope.salt.count == 16,
              envelope.nonce.count == 12, envelope.tag.count == 16,
              envelope.ciphertext.count <= maximumBytes else { throw BackupError.unsupportedVersion }
        let key = try deriveKey(passphrase: passphrase, salt: envelope.salt)
        do {
            let nonce = try AES.GCM.Nonce(data: envelope.nonce)
            let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: envelope.ciphertext, tag: envelope.tag)
            let plaintext = try AES.GCM.open(box, using: key, authenticating: aad)
            guard plaintext.count <= maximumBytes else { throw BackupError.tooLarge }
            try Self.validateJSON(plaintext)
            return try JSONDecoder.allIn.decode(EncryptedBackupPayload.self, from: plaintext)
        } catch let error as BackupError { throw error }
        catch { throw BackupError.authenticationFailed }
    }

    private static func validateJSON(_ data: Data) throws {
        var scanner = GatewayJSONScanner(bytes: Array(data), maximumFields: 1_000_000)
        try scanner.value(depth: 0)
        scanner.whitespace()
        guard scanner.index == data.count else { throw BackupError.malformed }
    }

    private static func validate(_ passphrase: String) throws {
        guard (12...1024).contains(passphrase.count), passphrase.utf8.count <= 4096 else { throw BackupError.invalidPassword }
    }

    private static func randomData(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else { throw BackupError.derivationFailed }
        return Data(bytes)
    }

    private static func deriveKey(passphrase: String, salt: Data) throws -> SymmetricKey {
        let password = Data(passphrase.utf8)
        var output = [UInt8](repeating: 0, count: kCCKeySizeAES256)
        let outputCount = output.count
        let status = password.withUnsafeBytes { passwordBuffer in
            salt.withUnsafeBytes { saltBuffer in
                output.withUnsafeMutableBytes { outputBuffer in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                        passwordBuffer.bindMemory(to: Int8.self).baseAddress, password.count,
                        saltBuffer.bindMemory(to: UInt8.self).baseAddress, salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), rounds,
                        outputBuffer.bindMemory(to: UInt8.self).baseAddress, outputCount)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError.derivationFailed }
        return SymmetricKey(data: Data(output))
    }
}
