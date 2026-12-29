import CommonCrypto
import CryptoKit
import Foundation
import Security
import zlib

/// OPPO 健康云接口（sport.health.heytapmobi.com）XXTEA 密钥派生与 HMAC-SHA256 请求签名器。
enum OppoHealthSigner {
    static let host = "https://sport.health.heytapmobi.com/sporthealth/"
    static let appId = "M2QfBThPRpGcGovBva3ENX"
    static let appPackage = "com.heytap.health"
    static let appKeyVersion = "1732499446015"
    static let appVersion = "6093700"
    static let versionName = "6.9.37_a7d98c1_260920"
    static let userAgent = "okhttp/4.9.3.7"

    private static let dynKey = "e4f5d127-d57d-4d97-a1e7-e762a13f8793"
    private static let statKey = "a2a9725d-fb95-be34-160ad21378a1"
    private static let secretEncB64 = "BKQyb7r9VBOiFVGONfdoaFhuyDkRgxLxN7L46w=="
    private static let delta: UInt32 = 0x9E37_79B9

    static let httpSecretData: Data = deriveHttpSecret()

    static func deriveHttpSecret() -> Data {
        var interleaved = ""
        for (a, b) in zip(dynKey, statKey) {
            interleaved.append(a)
            interleaved.append(b)
        }
        var keyBytes = Array(interleaved.utf8.prefix(16))
        while keyBytes.count < 16 {
            keyBytes.append(0x20)
        }
        guard let encBytes = Data(base64Encoded: secretEncB64) else {
            return Data()
        }
        var v = bytesToWords(Array(encBytes))
        let k = bytesToWords(keyBytes)
        guard v.count >= 2, k.count >= 4 else { return Data() }

        let n = v.count - 1
        var sum = UInt32((52 / (n + 1)) + 6) &* delta
        while sum != 0 {
            let e = Int((sum >> 2) & 3)
            var y = v[0]
            var p = n
            while p > 0 {
                let z = v[p - 1]
                v[p] = v[p] &- mx(sum: sum, y: y, z: z, p: p, e: e, k: k)
                y = v[p]
                p -= 1
            }
            let z = v[n]
            v[0] = v[0] &- mx(sum: sum, y: y, z: z, p: 0, e: e, k: k)
            sum = sum &- delta
        }
        return wordsToBytes(v, includeLength: true)
    }

    static func sign(headers: [String: String], body: String) -> String {
        var map = headers
        map["os-type"] = "1"
        map["lang"] = "zh-CN"
        map["risk-sign"] = "2"
        var canonical = map.keys.sorted().map { "\($0)=\(map[$0] ?? "")" }.joined(separator: "&")
        if !body.isEmpty {
            let stripped = body
                .replacingOccurrences(of: " ", with: "")
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: "\r", with: "")
            canonical += stripped
        }
        let key = SymmetricKey(data: httpSecretData)
        let mac = HMAC<SHA256>.authenticationCode(for: Data(canonical.utf8), using: key)
        return Data(mac).base64EncodedString()
    }

    static func buildSignedHeaders(
        token: String,
        tokenAuthId: String,
        body: String,
        nonce: String? = nil,
        timestampMs: Int64? = nil
    ) -> [String: String] {
        let resolvedNonce = nonce ?? randomHex(bytes: 16)
        let resolvedTs = String(timestampMs ?? Int64(Date().timeIntervalSince1970 * 1000))
        let signBase: [String: String] = [
            "appid": appId,
            "app-package": appPackage,
            "nonce": resolvedNonce,
            "timestamp": resolvedTs,
            "token": token,
            "token-auth-id": tokenAuthId,
            "app-version": appVersion,
        ]
        let signature = sign(headers: signBase, body: body)
        return [
            "Content-Type": "application/json; charset=UTF-8",
            "User-Agent": userAgent,
            "app-key-version": appKeyVersion,
            "app-package": appPackage,
            "appid": appId,
            "app-version": appVersion,
            "versionName": versionName,
            "lang": "zh-CN",
            "os-type": "1",
            "risk-sign": "2",
            "t-route-tag": "",
            "nonce": resolvedNonce,
            "timestamp": resolvedTs,
            "token": token,
            "token-auth-id": tokenAuthId,
            "signature": signature,
        ]
    }

    static func randomHex(bytes count: Int) -> String {
        var raw = [UInt8](repeating: 0, count: count)
        _ = SecRandomCopyBytes(kSecRandomDefault, count, &raw)
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    private static func bytesToWords(_ bytes: [UInt8]) -> [UInt32] {
        let n = (bytes.count + 3) / 4
        var words = [UInt32](repeating: 0, count: n)
        for (i, b) in bytes.enumerated() {
            words[i >> 2] |= UInt32(b) << ((i & 3) << 3)
        }
        return words
    }

    private static func wordsToBytes(_ words: [UInt32], includeLength: Bool) -> Data {
        guard !words.isEmpty else { return Data() }
        let n = includeLength ? words.count - 1 : words.count
        let maxLen = n * 4
        let outLen = includeLength ? min(Int(words[words.count - 1]), maxLen) : maxLen
        guard outLen > 0 else { return Data() }
        var out = [UInt8](repeating: 0, count: outLen)
        for i in 0..<outLen {
            out[i] = UInt8((words[i >> 2] >> ((i & 3) << 3)) & 0xFF)
        }
        return Data(out)
    }

    private static func mx(sum: UInt32, y: UInt32, z: UInt32, p: Int, e: Int, k: [UInt32]) -> UInt32 {
        let left = (sum ^ y) &+ (k[(p & 3) ^ e] ^ z)
        let right = ((z >> 5) ^ (y << 2)) &+ ((y >> 3) ^ (z << 4))
        return left ^ right
    }
}

/// HeyTap 账号登录网关（uc-client-cn.heytapmobi.com）RSA-OAEP-SHA1 + AES-CTR 加密信封与请求签名器。
enum OppoAccountCrypto {
    static let ucHost = "https://uc-client-cn.heytapmobi.com"
    static let bizAppId = "30129205"
    static let bizAppKey = "07f7a77f28c14f70ac927d1dcfac85b3"
    static let accountAppId = "31288517"
    static let accountPackage = "com.oplus.account.open.sdk"
    static let accountPackageSign = "00e7ec6745698936072925f64fc2a3e8"
    static let healthPackage = "com.heytap.health"
    static let healthVersionCode = "6093700"
    static let healthVersionName = "6.9.37_a7d98c1_260920"
    static let mobileCodeLoginScene = "99m1eE15MAUPz7pEtMUw"

    static let appKey = "3cd48b0c781835478b0a1783a9eff0c9"
    static let appSecret = "dc94930b84c43e7696af9bf14bc45b65"
    static let identitySignKey = "4iAEb620alQ8s8c8ss8o0K8sS"
    static let identitySignSecret = "80620774fE983aab1E8C564e3f213b62"

    static let webUserAgent =
        "Mozilla/5.0 (Linux; Android 15; V2245A Build/V417IR; wv) " +
        "AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/110.0.5481.154 " +
        "Safari/537.36 DayNight/1 ColorOSVersion/ language/zh " +
        "AcLanguageTag/zh-Hans-CN AcLegacyLanguageTag/zh-CN locale/zh_CN_#Hans " +
        "timeZone/Asia/Shanghai model/V2245A appPackageName/com.heytap.health " +
        "appVersion/6093700 foldMode/ largeScreen/false displayWidth/1600 " +
        "displayHeight/864 realScreenWidth/1600 realScreenHeight/900 navHeight/72 " +
        "isThird/1 X-BusinessSystem/heytap hardwareType/Mobile isMagicWindow/0 " +
        "JSBridge/2 ClientType/UserCenter usercenter/6.9.37_a7d98c1_260920_ " +
        "WebFitMethod/1 switchHost/1 localstorageEncrypt/1 isTalkBackState/0 " +
        "deepThemeColor/rgba(26,140,255,1.0) themeColor/rgba(26,140,255,1.0) " +
        "themeTextColor/rgba(26,140,255,1.0) isPanel/0 regionCode/CN " +
        "Business/account SystemCountryCode/ AcLegacyLanguageTag/zh-Hans-CN " +
        "AcLanguageTag/zh deviceType/ANDROID;kyc/h5face;kyc/2.0"

    private static let rsaPubB64 =
        "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDpgSW5VkZ6/xvh+wMXezrOokNdiupu" +
        "vuMj4RVJy44byWDupl4H37z907A26RVdFzMeyLUQB4rsDIaXdxCODlljWW+/K96uF5" +
        "MsDtOFUBw7VlOclIjcYTv/YDQEul8JoXoOuy1Yf3b5sbTpTuVTcl97tAuLJ8PoGe2K" +
        "7N3B1eUQqQIDAQAB"

    private static let alphabet = Array("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")

    static func randomText(length: Int) -> String {
        var raw = [UInt8](repeating: 0, count: length)
        _ = SecRandomCopyBytes(kSecRandomDefault, length, &raw)
        return String(raw.map { alphabet[Int($0) % alphabet.count] })
    }

    static func deviceDuid(_ deviceId: String?) -> String {
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        let suffix: String
        if let deviceId, deviceId.count == 32,
           deviceId.unicodeScalars.allSatisfy({ hexChars.contains($0) }) {
            suffix = deviceId.lowercased()
        } else if let deviceId, !deviceId.isEmpty {
            let digest = SHA256.hash(data: Data(deviceId.utf8))
            suffix = digest.prefix(16).map { String(format: "%02x", $0) }.joined()
        } else {
            suffix = String(repeating: "0", count: 32)
        }
        return healthPackage + suffix
    }

    static func loadPublicKey() throws -> SecKey {
        guard let spkiDer = Data(base64Encoded: rsaPubB64) else {
            throw WearableProviderError.cryptoFailed
        }
        let pkcs1Der = stripSPKIHeader(from: spkiDer)
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits as String: 1024,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(pkcs1Der as CFData, attrs as CFDictionary, &err) else {
            throw WearableProviderError.cryptoFailed
        }
        return key
    }

    private static func stripSPKIHeader(from der: Data) -> Data {
        // 1024-bit RSA X.509 SubjectPublicKeyInfo has a fixed 24-byte ASN.1 header before PKCS#1 RSAPublicKey.
        let bytes = [UInt8](der)
        if bytes.count > 24 && bytes[0] == 0x30 && bytes[1] == 0x81 && bytes[23] == 0x00 && bytes[24] == 0x30 {
            return Data(bytes[24...])
        }
        return der
    }

    static func rsaEncryptOAEP(_ plaintext: Data) throws -> Data {
        let pubKey = try loadPublicKey()
        var err: Unmanaged<CFError>?
        guard let cipher = SecKeyCreateEncryptedData(
            pubKey,
            .rsaEncryptionOAEPSHA1,
            plaintext as CFData,
            &err
        ) as Data? else {
            throw WearableProviderError.cryptoFailed
        }
        return cipher
    }

    static func aesCTR(key: Data, iv: Data, data: Data) throws -> Data {
        guard (key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256),
              iv.count == kCCBlockSizeAES128 else {
            throw WearableProviderError.cryptoFailed
        }
        if data.isEmpty { return Data() }

        var cryptor: CCCryptorRef?
        let createStatus = iv.withUnsafeBytes { ivPtr in
            key.withUnsafeBytes { keyPtr in
                CCCryptorCreateWithMode(
                    CCOperation(kCCEncrypt),
                    CCMode(kCCModeCTR),
                    CCAlgorithm(kCCAlgorithmAES),
                    CCPadding(ccNoPadding),
                    ivPtr.baseAddress,
                    keyPtr.baseAddress,
                    key.count,
                    nil,
                    0,
                    0,
                    CCModeOptions(kCCModeOptionCTR_BE),
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptor else {
            throw WearableProviderError.cryptoFailed
        }
        defer { CCCryptorRelease(cryptor) }

        var output = Data(count: data.count)
        var moved = 0
        let updateStatus = output.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                CCCryptorUpdate(
                    cryptor,
                    inPtr.baseAddress,
                    data.count,
                    outPtr.baseAddress,
                    data.count,
                    &moved
                )
            }
        }
        guard updateStatus == kCCSuccess else {
            throw WearableProviderError.cryptoFailed
        }
        output.count = moved
        return output
    }

    static func makeEnvelope(plainText: String, keySize: Int = 16) throws -> (envelope: String, key: Data, iv: Data) {
        let key = Data(randomText(length: keySize).utf8)
        let iv = Data(randomText(length: 16).utf8)
        let encrypted = try aesCTR(key: key, iv: iv, data: Data(plainText.utf8))
        let encKey = try rsaEncryptOAEP(key).base64EncodedString()
        let encIv = try rsaEncryptOAEP(iv).base64EncodedString()
        let encBody = encrypted.base64EncodedString()
        return ("\(encKey).\(encIv).\(encBody)", key, iv)
    }

    static func openEnvelope(envelope: String, key: Data, iv: Data) throws -> Data {
        let lastPart = envelope.split(separator: ".").last.map(String.init) ?? envelope
        guard let cipher = Data(base64Encoded: lastPart.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw WearableProviderError.cryptoFailed
        }
        return try aesCTR(key: key, iv: iv, data: cipher)
    }

    static func signBody(
        plainBody: String,
        signKey: String,
        signSecret: String,
        requestTimeMs: Int64? = nil
    ) -> (signature: String, requestTime: String) {
        let requestTime = String(requestTimeMs ?? Int64(Date().timeIntervalSince1970 * 1000))
        let md5Digest = Insecure.MD5.hash(data: Data(plainBody.utf8))
        let bodyMd5 = md5Digest.map { String(format: "%02x", $0) }.joined()
        let canonical = "requestBody=\(bodyMd5)&requestTime=\(requestTime)&signAlgorithm=HMAC1_SK\(signKey)"
        let mac = HMAC<Insecure.SHA1>.authenticationCode(
            for: Data(canonical.utf8),
            using: SymmetricKey(data: Data(signSecret.utf8))
        )
        return (Data(mac).base64EncodedString(), requestTime)
    }

    static func traceId(kind: String) -> String {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        return "\(bizAppId)_\(kind)_\(ts)_\(randomText(length: 8))"
    }

    static func sdkHeaders(plainBody: String, kind: String, native: Bool = false) -> [String: String] {
        let signKey = native ? appKey : identitySignKey
        let signSecret = native ? appSecret : identitySignSecret
        let (signature, requestTime) = signBody(plainBody: plainBody, signKey: signKey, signSecret: signSecret)
        var headers: [String: String] = [
            "content-type": "application/json;charset=UTF-8",
            "accept": "application/json, text/plain, */*",
            "accept-language": "zh-CN",
            "origin": "https://muc.heytap.com",
            "referer": "https://muc.heytap.com/",
            "user-agent": webUserAgent,
            "x-app-acpackage": accountPackage,
            "x-app-acversion": native ? "30100" : "3.1.0",
            "x-app-hostpackage": healthPackage,
            "x-app-hostversion": healthVersionCode,
            "x-biz-appid": bizAppId,
            "x-biz-appkey": bizAppKey,
            "x-biz-package": healthPackage,
            "x-biz-version": healthVersionCode,
            "x-context-country": "CN",
            "x-context-locale": "zh_CN_#Hans",
            "x-context-maskregion": "CN",
            "x-context-timezone": "Asia/Shanghai",
            "x-device-brand": "heytap",
            "x-device-clienttype": "ANDROIDSDK",
            "x-device-hardwaretype": "Mobile",
            "x-device-model": "V2245A",
            "x-app-overseaclient": "false",
            "x-envelope-version": "V1",
            "x-app-acappkey": appKey,
            "x-sign-key": signKey,
            "x-sign-algorithm": "HMAC1_SK",
            "x-requesttime": requestTime,
            "x-sign": signature,
            "x-sdk-type": "open",
            "x-sdk-version": native ? "30100" : "3.1.0",
            "x-sys-androidversion": "35",
            "x-sys-romversion": "",
            "x-sys-osversion": "15",
            "x-sys-osversioncode": "0",
            "x-sys-talkbackstate": "false",
            "x-app-traceid": traceId(kind: kind),
            "x-biz-traceid": traceId(kind: kind),
        ]
        if native {
            headers["x-biz-version-code"] = healthVersionCode
        }
        return headers
    }

    static func riskEnvParam() -> String {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let uptimeMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)
        let payload: [String: Any] = [
            "SysInfo": [
                "osVersion": "V417IR",
                "romVersion": "V417IR",
                "apiVersion": 35,
                "secVersion": "2025-06-01",
                "bootloaderVersion": "unknown",
                "usbStatus": false,
                "curTime": nowMs,
                "upTime": uptimeMs,
                "activeTime": uptimeMs,
            ],
            "DevInfo": [
                "buildID": "",
                "model": "V2245A",
                "product": "V2245A",
                "brand": "heytap",
                "hwName": "mt6985",
                "platform": "phone",
            ],
            "NetInfo": [
                "networkType": "WIFI",
                "cellIP": "",
                "isVpn": false,
                "vpnIP": "",
            ],
            "EnvInfo": [
                "isRoot": false,
                "isVirtual": false,
                "vmApp": "",
                "hookFrame": false,
                "hookMethods": false,
                "isFileExist": false,
                "OSisDebuggable": false,
                "roSecure": 1,
            ],
            "HardInfo": [
                "screenSize": "1600,900",
                "screenDpi": 320,
                "cpuID": "",
                "cpuType": "arm64-v8a,armeabi-v7a,armeabi",
                "btName": "NOP",
                "btMac": NSNull(),
            ],
            "OtherInfo": [
                "batteryStatus": "discharging",
                "batteryPresent": true,
                "batteryHealth": 2,
                "sdkVersion": "1.1.0",
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: []),
              let jsonStr = String(data: data, encoding: .utf8) else {
            return ""
        }
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return jsonStr.addingPercentEncoding(withAllowedCharacters: unreserved) ?? jsonStr
    }

    static func gzipCompress(_ data: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            MAX_MEM_LEVEL,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else {
            throw WearableProviderError.cryptoFailed
        }
        defer { deflateEnd(&stream) }

        var out = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        var status: Int32 = Z_OK
        data.withUnsafeBytes { rawBuf in
            stream.next_in = UnsafeMutablePointer(mutating: rawBuf.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(data.count)
            repeat {
                buffer.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                }
                let produced = chunkSize - Int(stream.avail_out)
                if produced > 0 {
                    out.append(buffer, count: produced)
                }
            } while status == Z_OK
        }
        guard status == Z_STREAM_END else {
            throw WearableProviderError.cryptoFailed
        }
        return out
    }
}
