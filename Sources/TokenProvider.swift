import Foundation
import SQLite3
import Security
import CommonCrypto

enum TokenProvider {
    static let dbPath = NSString(
        string: "~/Library/Application Support/Cursor/User/globalStorage/state.vscdb"
    ).expandingTildeInPath

    private static let safeStoragePrefix = "cursor-safe-storage:v1:"
    private static let keychainService = "Cursor Safe Storage"
    private static let keychainAccount = "Cursor"

    struct Auth {
        let accessToken: String
        let sub: String

        var sessionCookie: String {
            let raw = "\(sub)::\(accessToken)"
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encoded = raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? raw
            return "WorkosCursorSessionToken=\(encoded)"
        }
    }

    static func load() throws -> Auth {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            throw AppError.noToken("не открыть state.vscdb — Cursor установлен и залогинен?")
        }
        defer { sqlite3_close(db) }

        let sql = "SELECT value FROM ItemTable WHERE key = 'cursorAuth/accessToken' LIMIT 1;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AppError.noToken("ошибка чтения токена из state.vscdb")
        }
        defer { sqlite3_finalize(stmt) }

        guard sqlite3_step(stmt) == SQLITE_ROW,
              let cStr = sqlite3_column_text(stmt, 0) else {
            throw AppError.noToken("cursorAuth/accessToken не найден — войди в Cursor")
        }
        let token = try decodeAccessToken(String(cString: cStr))
        let sub = try jwtSub(token)
        return Auth(accessToken: token, sub: sub)
    }

    /// Cursor 3.x: `cursor-safe-storage:v1:` + base64(Electron safeStorage v10).
    /// Старые сборки хранят JWT как есть.
    private static func decodeAccessToken(_ raw: String) throws -> String {
        if raw.split(separator: ".", omittingEmptySubsequences: false).count >= 3 {
            return raw
        }
        guard raw.hasPrefix(safeStoragePrefix) else {
            throw AppError.noToken("accessToken не JWT")
        }
        let b64 = String(raw.dropFirst(safeStoragePrefix.count))
        guard let blob = Data(base64Encoded: b64), blob.count > 3 else {
            throw AppError.noToken("не разобрать cursor-safe-storage (base64)")
        }
        let prefix = String(data: blob.prefix(3), encoding: .utf8) ?? ""
        guard prefix == "v10" else {
            throw AppError.noToken("неизвестный формат safeStorage (\(prefix)), нужен v10")
        }
        let password = try cursorSafeStoragePassword()
        let key = try pbkdf2SHA1(
            password: password,
            salt: Data("saltysalt".utf8),
            rounds: 1003,
            keyLength: kCCKeySizeAES128
        )
        let iv = Data(repeating: UInt8(ascii: " "), count: kCCBlockSizeAES128)
        let plain = try aes128CBCDecrypt(data: blob.dropFirst(3), key: key, iv: iv)
        guard let token = String(data: plain, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              token.split(separator: ".", omittingEmptySubsequences: false).count >= 3 else {
            throw AppError.noToken("после расшифровки не JWT")
        }
        return token
    }

    private static func cursorSafeStoragePassword() throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let password = String(data: data, encoding: .utf8), !password.isEmpty else {
            throw AppError.noToken(
                "нет пароля Keychain «\(keychainService)» (status \(status)) — открой Cursor и разреши доступ"
            )
        }
        return password
    }

    private static func pbkdf2SHA1(
        password: String,
        salt: Data,
        rounds: UInt32,
        keyLength: Int
    ) throws -> Data {
        var derived = Data(count: keyLength)
        let status: CCStatus = derived.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    password,
                    password.utf8.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                    rounds,
                    derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                    keyLength
                )
            }
        }
        guard status == kCCSuccess else {
            throw AppError.noToken("PBKDF2 failed (\(status))")
        }
        return derived
    }

    private static func aes128CBCDecrypt(data: Data, key: Data, iv: Data) throws -> Data {
        var outCount = data.count + kCCBlockSizeAES128
        var out = Data(count: outCount)
        let status: CCCryptorStatus = out.withUnsafeMutableBytes { outBytes in
            data.withUnsafeBytes { inBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBytes.baseAddress,
                            key.count,
                            ivBytes.baseAddress,
                            inBytes.baseAddress,
                            data.count,
                            outBytes.baseAddress,
                            outCount,
                            &outCount
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw AppError.noToken("AES decrypt failed (\(status))")
        }
        return out.prefix(outCount)
    }

    private static func jwtSub(_ token: String) throws -> String {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { throw AppError.noToken("accessToken не JWT") }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let pad = (4 - b64.count % 4) % 4
        b64 += String(repeating: "=", count: pad)
        guard let data = Data(base64Encoded: b64),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sub = json["sub"] as? String else {
            throw AppError.noToken("не разобрать sub из JWT")
        }
        return sub
    }
}
