import Foundation
import HealthKit
import Security

struct OppoStoredSession: Codable, Equatable {
    var token: String
    var tokenAuthId: String
    var ssoid: String
    var sdkDeviceId: String
    var maskedPhone: String?
    var status: WearableConnectionState
    var connectedAtMs: Int64
    var lastSyncAtMs: Int64?
    var accessTokenExpMs: Int64
}

/// 在本机 Keychain 持久化 OPPO 健康会话与固定设备标识，锁屏后台仍可读取。
final class OppoKeychainSessionStore {
    private let service = "cn.ccrui.healthlens.wearable.oppo"
    private let sessionAccount = "session"
    private let deviceIdAccount = "stable_device_id"

    func loadSession() -> OppoStoredSession? {
        guard let data = readRaw(account: sessionAccount) else { return nil }
        return try? JSONDecoder().decode(OppoStoredSession.self, from: data)
    }

    func saveSession(_ session: OppoStoredSession) throws {
        let data = try JSONEncoder().encode(session)
        try writeRaw(data, account: sessionAccount)
    }

    func clearSession() {
        deleteRaw(account: sessionAccount)
    }

    /// 跨重新登录保持固定 32 位十六进制设备标识，避免每次重新验证都被识别为新设备。
    func stableDeviceId() -> String {
        if let data = readRaw(account: deviceIdAccount),
           let id = String(data: data, encoding: .utf8),
           id.count == 32 {
            return id
        }
        let generated = OppoHealthSigner.randomHex(bytes: 16)
        try? writeRaw(Data(generated.utf8), account: deviceIdAccount)
        return generated
    }

    private func readRaw(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return data
    }

    private func writeRaw(_ data: Data, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw NSError(domain: NSOSStatusErrorDomain, code: Int(status))
        }
    }

    private func deleteRaw(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum OppoSecondaryMethod: Equatable, Sendable {
    case idCardLast6
    case password

    var wireValue: String {
        switch self {
        case .idCardLast6: return "SUFFIX_ID_NUMBER"
        case .password: return "PASSWORD"
        }
    }

    var title: String {
        switch self {
        case .idCardLast6: return "身份证后 6 位"
        case .password: return "OPPO 账号密码"
        }
    }

    var prompt: String {
        switch self {
        case .idCardLast6: return "请输入绑定的身份证号后 6 位以完成安全验证"
        case .password: return "请输入 OPPO 账号密码以完成安全验证"
        }
    }
}

enum OppoVerifyOutcome: Equatable {
    case completed(WearableSourceStatusPayload)
    case needsSecondary(OppoSecondaryMethod)
}

/// 有状态的 OPPO 手机号 + 短信验证码（含可选二次校验）登录会话。
final class OppoAuthSession {
    private let urlSession: URLSession
    private let store: OppoKeychainSessionStore
    private var deviceId: String
    private let sdkDeviceId: String
    private var processToken: String = ""
    private var verifyProcessToken: String = ""
    private var ticket: String = ""
    private var pendingSecondaryMethod: OppoSecondaryMethod?
    private var maskedPhone: String?

    init(store: OppoKeychainSessionStore = OppoKeychainSessionStore()) {
        self.store = store
        let stableId = store.stableDeviceId()
        self.deviceId = stableId
        self.sdkDeviceId = stableId
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.httpCookieAcceptPolicy = .always
        config.httpShouldSetCookies = true
        self.urlSession = URLSession(configuration: config)
    }

    func sendVerificationCode(phone: String, countryCode: String = "+86") async throws {
        let cleanPhone = phone.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanPhone.count >= 6 else {
            throw WearableProviderError.invalidInput("请输入有效的手机号")
        }
        let cleanCode = countryCode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedCountry = cleanCode.isEmpty ? "+86" : (cleanCode.hasPrefix("+") ? cleanCode : "+\(cleanCode)")
        self.maskedPhone = Self.maskPhone(cleanPhone)

        let checkBody: [String: Any] = [
            "accountId": cleanPhone,
            "countryCallingCode": normalizedCountry,
            "sceneId": OppoAccountCrypto.mobileCodeLoginScene,
            "fromRegisterPage": false,
            "deviceToken": "{}",
            "captchaCode": "",
            "captchaAppId": NSNull(),
        ]
        let checkData = try await sdkPost(
            path: "/identity/v1/authn/check",
            body: checkBody,
            kind: "check",
            extraHeaders: [
                "X-Validation-Method": "phone",
                "X-Validation-Type": "verificationCode",
            ]
        )
        guard let token = checkData["processToken"] as? String, !token.isEmpty else {
            throw WearableProviderError.authFailed("未能发起账号验证，请检查手机号后重试")
        }
        self.processToken = token

        let sendBody: [String: Any] = [
            "captchaType": "SMS",
            "captchaCode": "",
            "captchaAppId": NSNull(),
            "processToken": token,
        ]
        _ = try await sdkPost(
            path: "/identity/v1/authn/send-verification-code",
            body: sendBody,
            kind: "send-code"
        )
    }

    func verifyCode(_ code: String) async throws -> OppoVerifyOutcome {
        let cleanCode = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanCode.count >= 4 else {
            throw WearableProviderError.invalidInput("请输入短信验证码")
        }
        guard !processToken.isEmpty else {
            throw WearableProviderError.authFailed("请先获取短信验证码")
        }

        let validateData = try await sdkPost(
            path: "/identity/v1/authn/validate",
            body: [
                "validateParam": ["verificationCode": cleanCode],
                "processToken": processToken,
            ],
            kind: "validate",
            extraHeaders: [
                "X-Validation-Method": "phone",
                "X-Validation-Type": "verificationCode",
            ]
        )
        self.ticket = (validateData["ticket"] as? String) ?? ""
        let verificationUrl = validateData["verificationUrl"] as? String

        if let method = try await probeSecondaryVerification(verificationUrl: verificationUrl) {
            self.pendingSecondaryMethod = method
            return .needsSecondary(method)
        }
        guard !ticket.isEmpty else {
            throw WearableProviderError.authFailed("短信验证码校验未通过，请核对后重试")
        }
        let status = try await finishLoginAndPersist()
        return .completed(status)
    }

    func submitSecondaryVerification(_ input: String) async throws -> WearableSourceStatusPayload {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, let method = pendingSecondaryMethod else {
            throw WearableProviderError.invalidInput("请输入完整的安全验证信息")
        }
        let tokenForVerify = verifyProcessToken.isEmpty ? processToken : verifyProcessToken
        let data = try await sdkPost(
            path: "/api/verification/validate-data",
            body: [
                "verMethod": method.wireValue,
                "validateData": value,
                "processToken": tokenForVerify,
            ],
            kind: "verify-validate"
        )
        guard let nextTicket = data["ticket"] as? String, !nextTicket.isEmpty else {
            throw WearableProviderError.authFailed("安全验证未通过，请核对后重试")
        }
        self.ticket = nextTicket

        let judgeData = try await sdkPost(
            path: "/completion/v1/redirect-judge",
            body: [
                "processToken": tokenForVerify,
                "reRegister": false,
                "ticket": nextTicket,
            ],
            kind: "redirect-judge"
        )
        if let completionUrl = judgeData["completionUrl"] as? String, !completionUrl.isEmpty {
            throw WearableProviderError.unsupportedVerification
        }
        return try await finishLoginAndPersist()
    }

    private func probeSecondaryVerification(verificationUrl: String?) async throws -> OppoSecondaryMethod? {
        var targetToken = processToken
        var sceneId = OppoAccountCrypto.mobileCodeLoginScene
        if let verificationUrl, let comps = URLComponents(string: verificationUrl) {
            if let pt = comps.queryItems?.first(where: { $0.name == "processToken" })?.value, !pt.isEmpty {
                targetToken = pt
            }
            if let sc = comps.queryItems?.first(where: { $0.name == "sceneId" })?.value, !sc.isEmpty {
                sceneId = sc
            }
        }
        self.verifyProcessToken = targetToken

        let envInfoObj: [String: Any] = [
            "sceneId": sceneId,
            "thirdPartyAppInfo": "",
            "enableFinger": false,
            "enablePin": false,
        ]
        let envInfoStr = Self.compactJson(envInfoObj)
        _ = try await sdkPost(
            path: "/api/verification/check",
            body: [
                "envInfo": envInfoStr,
                "processToken": targetToken,
                "captchaCode": "",
                "deviceToken": [
                    "X-Safety-DeviceName": "V2245A",
                    "X-Safety-MarketName": "V2245A",
                ],
            ],
            kind: "verify-check"
        )

        let rawList = try await sdkPostRaw(
            path: "/api/verification/list",
            body: ["processToken": targetToken],
            kind: "verify-list"
        )
        let dataDict = rawList["data"] as? [String: Any]
        let methods = dataDict?["verMethodList"] as? [[String: Any]] ?? []
        if methods.isEmpty {
            if verificationUrl != nil {
                throw WearableProviderError.unsupportedVerification
            }
            return nil
        }
        for item in methods {
            let m = item["verMethod"] as? String
            if m == "SUFFIX_ID_NUMBER" { return .idCardLast6 }
            if m == "PASSWORD" { return .password }
        }
        throw WearableProviderError.unsupportedVerification
    }

    private func finishLoginAndPersist() async throws -> WearableSourceStatusPayload {
        let loginData = try await sdkPost(
            path: "/identity/v1/authn/login",
            body: [
                "packages": [OppoAccountCrypto.healthPackage],
                "processToken": processToken,
                "ticket": ticket,
            ],
            kind: "login"
        )
        if let serverDeviceId = loginData["deviceId"] as? String, !serverDeviceId.isEmpty {
            self.deviceId = serverDeviceId
        }
        guard let accountToken = Self.findAccountToken(in: loginData) else {
            throw WearableProviderError.authFailed("账号登录成功但未获得授权令牌，请重试")
        }

        let accountTokenDict = loginData["accountToken"] as? [String: Any] ?? [:]
        let envInfoObj: [String: Any] = [
            "appId": OppoAccountCrypto.accountAppId,
            "deviceId": deviceId,
            "envParam": OppoAccountCrypto.riskEnvParam(),
            "pkgName": OppoAccountCrypto.accountPackage,
            "pkgNameSign": OppoAccountCrypto.accountPackageSign,
        ]
        let authData = try await sdkPost(
            path: "/authorization/v1/token/authorize",
            body: ["envInfo": Self.compactJson(envInfoObj)],
            kind: "authorize",
            native: true,
            extraHeaders: [
                "x-token": accountToken,
                "x-acidtoken": (accountTokenDict["idToken"] as? String) ?? "",
                "x-app-deviceid": deviceId,
                "x-sys-duid": OppoAccountCrypto.deviceDuid(sdkDeviceId),
                "user-agent": OppoHealthSigner.userAgent,
                "x-biz-version": OppoAccountCrypto.healthVersionName,
                "x-device-ht": "900",
                "x-device-wd": "1600",
                "x-device-lsd": "false",
                "x-sys-osbuildtime": "1791966484000",
                "x-sys-rpname": "PD2245",
                "x-sys-rotaver": "",
                "x-app-foldmode": "",
                "x-safety-devicename": "",
                "x-safety-marketname": "",
            ],
            compressBody: true
        )
        let bizToken = authData["v3BizTokenResp"] as? [String: Any] ?? [:]
        guard let accessToken = bizToken["accessToken"] as? String, !accessToken.isEmpty else {
            throw WearableProviderError.authFailed("未能获取 OPPO 健康数据授权，请重试")
        }
        let tokenAuthId = (authData["deviceId"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? deviceId
        let accessExp = Self.int64Value(bizToken["accessTokenExp"]) ?? 0

        let ssoid = try await exchangeHealthLogin(token: accessToken, tokenAuthId: tokenAuthId)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        let stored = OppoStoredSession(
            token: accessToken,
            tokenAuthId: tokenAuthId,
            ssoid: ssoid,
            sdkDeviceId: sdkDeviceId,
            maskedPhone: maskedPhone,
            status: .connected,
            connectedAtMs: nowMs,
            lastSyncAtMs: nil,
            accessTokenExpMs: accessExp
        )
        try store.saveSession(stored)
        return WearableSourceStatusPayload(
            provider: WearableProviderDescriptor.oppo.id,
            sourceName: WearableProviderDescriptor.oppo.displayName,
            accountLabel: maskedPhone,
            status: WearableConnectionState.connected.rawValue,
            connectedAt: nowMs,
            lastSyncAt: nil
        )
    }

    private func exchangeHealthLogin(token: String, tokenAuthId: String) async throws -> String {
        guard let url = URL(string: OppoHealthSigner.host + "v1/c2s/account/login") else {
            throw WearableProviderError.networkUnavailable
        }
        let bodyStr = Self.compactJson([
            "appPackage": OppoAccountCrypto.healthPackage,
            "token": token,
        ])
        let headers = OppoHealthSigner.buildSignedHeaders(
            token: token,
            tokenAuthId: tokenAuthId,
            body: bodyStr
        )
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = Data(bodyStr.utf8)
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, _) = try await performRequest(req)
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw WearableProviderError.authFailed("OPPO 健康服务响应异常，请稍后重试")
        }
        let code = Self.intValue(json["errorCode"]) ?? -1
        guard code == 0 else {
            let msg = (json["message"] as? String) ?? (json["errorMsg"] as? String) ?? "无法登录 OPPO 健康"
            throw WearableProviderError.authFailed(msg)
        }
        let bodyDict = json["body"] as? [String: Any]
        guard let ssoid = bodyDict?["ssoid"] as? String, !ssoid.isEmpty else {
            throw WearableProviderError.authFailed("未能读取 OPPO 健康账号标识，请重试")
        }
        return ssoid
    }

    private func sdkPost(
        path: String,
        body: [String: Any],
        kind: String,
        native: Bool = false,
        extraHeaders: [String: String] = [:],
        compressBody: Bool = false
    ) async throws -> [String: Any] {
        let json = try await sdkPostRaw(
            path: path,
            body: body,
            kind: kind,
            native: native,
            extraHeaders: extraHeaders,
            compressBody: compressBody
        )
        let code = Self.intValue(json["code"]) ?? -1
        if code == 200, let data = json["data"] as? [String: Any] {
            return data
        }
        let errDict = json["error"] as? [String: Any]
        let msg = (errDict?["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        throw WearableProviderError.authFailed(msg?.isEmpty == false ? msg! : "验证失败，请检查输入后重试")
    }

    private func sdkPostRaw(
        path: String,
        body: [String: Any],
        kind: String,
        native: Bool = false,
        extraHeaders: [String: String] = [:],
        compressBody: Bool = false
    ) async throws -> [String: Any] {
        guard let url = URL(string: OppoAccountCrypto.ucHost + path) else {
            throw WearableProviderError.networkUnavailable
        }
        let plain = Self.compactJson(body)
        let (envelope, aesKey, iv) = try OppoAccountCrypto.makeEnvelope(
            plainText: plain,
            keySize: native ? 32 : 16
        )
        var headers = OppoAccountCrypto.sdkHeaders(plainBody: plain, kind: kind, native: native)
        headers["x-requested-with"] = OppoAccountCrypto.healthPackage
        headers["x-sys-duid"] = OppoAccountCrypto.deviceDuid(sdkDeviceId)
        if compressBody {
            headers["content-encoding"] = "gzip"
        }
        for (k, v) in extraHeaders {
            headers[k] = v
        }
        let rawBody = Data(envelope.utf8)
        let payload = compressBody ? try OppoAccountCrypto.gzipCompress(rawBody) : rawBody

        for _ in 0..<2 {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = payload
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            let (data, httpResp) = try await performRequest(req)
            if httpResp.statusCode == 222 {
                continue
            }
            guard httpResp.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else {
                throw WearableProviderError.networkUnavailable
            }
            let decrypted = try OppoAccountCrypto.openEnvelope(envelope: text, key: aesKey, iv: iv)
            guard let json = try? JSONSerialization.jsonObject(with: decrypted) as? [String: Any] else {
                throw WearableProviderError.authFailed("账号服务响应格式异常，请稍后重试")
            }
            return json
        }
        throw WearableProviderError.networkUnavailable
    }

    private func performRequest(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await urlSession.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw WearableProviderError.networkUnavailable
            }
            return (data, http)
        } catch let err as WearableProviderError {
            throw err
        } catch {
            throw WearableProviderError.networkUnavailable
        }
    }

    private static func compactJson(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: []),
              let str = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return str
    }

    private static func findAccountToken(in value: Any) -> String? {
        if let dict = value as? [String: Any] {
            for key in ["xToken", "token", "accessToken", "idToken", "primaryToken"] {
                if let tok = dict[key] as? String, !tok.isEmpty {
                    return tok
                }
            }
            for item in dict.values {
                if let tok = findAccountToken(in: item) { return tok }
            }
        } else if let arr = value as? [Any] {
            for item in arr {
                if let tok = findAccountToken(in: item) { return tok }
            }
        }
        return nil
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        if let n = raw as? Int64 { return n }
        if let n = raw as? NSNumber { return n.int64Value }
        if let s = raw as? String { return Int64(s) }
        return nil
    }

    static func maskPhone(_ phone: String) -> String {
        let digits = phone.filter(\.isNumber)
        guard digits.count >= 7 else { return phone }
        return "\(digits.prefix(3))****\(digits.suffix(4))"
    }
}

/// 纯函数 OPPO 云端响应解析器（无网络/HealthKit 依赖，便于单元测试直接覆盖换算与去重逻辑）。
enum OppoPayloadParser {
    private static let debugSensitiveKeyTokens: [String] = [
        "ssoid", "usertagid", "deviceid", "token", "mac", "imei",
        "serial", "phone", "mobile", "account", "userid", "openid", "encryptkey",
    ]

    static func sanitizeDebugValue(_ value: Any, maxArrayItems: Int = 3) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict {
                let normalized = k.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "")
                if debugSensitiveKeyTokens.contains(where: { normalized.contains($0) }) {
                    out[k] = "<redacted>"
                } else {
                    out[k] = sanitizeDebugValue(v, maxArrayItems: maxArrayItems)
                }
            }
            return out
        }
        if let arr = value as? [Any] {
            var out = arr.prefix(maxArrayItems).map { sanitizeDebugValue($0, maxArrayItems: maxArrayItems) }
            if arr.count > maxArrayItems {
                out.append("<truncated \(arr.count - maxArrayItems) more items>")
            }
            return out
        }
        return value
    }

    static func collectDebugKeys(from items: [[String: Any]]) -> [String] {
        var keys = Set<String>()
        for item in items {
            for (k, v) in item {
                keys.insert(k)
                if let subArr = v as? [[String: Any]], let first = subArr.first {
                    for subKey in first.keys {
                        keys.insert("\(k)[].\(subKey)")
                    }
                } else if let subDict = v as? [String: Any] {
                    for subKey in subDict.keys {
                        keys.insert("\(k).\(subKey)")
                    }
                }
            }
        }
        return keys.sorted()
    }

    static let providerId = WearableProviderDescriptor.oppo.id
    static let sourceName = WearableProviderDescriptor.oppo.displayName

    static func isTokenExpired(response: [String: Any]) -> Bool {
        intValue(response["errorCode"]) == 10101
    }

    static func isApiOk(response: [String: Any]) -> Bool {
        intValue(response["errorCode"]) == 0
    }

    static func extractRecords(from body: Any?) -> [[String: Any]] {
        if let arr = body as? [[String: Any]] {
            return arr
        }
        if let arr = body as? [Any] {
            let dicts = arr.compactMap { $0 as? [String: Any] }
            if !dicts.isEmpty { return dicts }
        }
        guard let dict = body as? [String: Any] else { return [] }
        for key in [
            "dataList", "recordList", "resultList", "detailList",
            "list", "records", "tumbleRecordList", "sleepDataList", "sportRecordList",
        ] {
            if let arr = dict[key] as? [[String: Any]] {
                return arr
            }
            if let arr = dict[key] as? [Any] {
                let dicts = arr.compactMap { $0 as? [String: Any] }
                if !dicts.isEmpty { return dicts }
            }
        }
        // 兼容 OPPO pull*DetailData 返回任意自定义列表键（如 stepsDetailList / heartRateDataList）
        var scanned: [[String: Any]] = []
        for key in dict.keys.sorted() {
            if let arr = dict[key] as? [[String: Any]] {
                scanned.append(contentsOf: arr)
            } else if let arr = dict[key] as? [Any] {
                scanned.append(contentsOf: arr.compactMap { $0 as? [String: Any] })
            }
        }
        if !scanned.isEmpty {
            return scanned
        }
        let recordMarkers = [
            "startTimestamp", "dataCreatedTimestamp", "measurementTime",
            "timestamp", "date", "bedTime", "totalSleepTime",
        ]
        if recordMarkers.contains(where: { dict[$0] != nil }) {
            return [dict]
        }
        return []
    }

    static func extractVersionValues(from body: Any?) -> [Int64] {
        if let arr = body as? [Any] {
            return arr.compactMap(int64Value)
        }
        guard let dict = body as? [String: Any] else { return [] }
        for key in [
            "modifiedTimestampList", "modifiedTime", "modifiedTimeList",
            "versionList", "dataList", "recordList", "list",
        ] {
            if let arr = dict[key] as? [Any] {
                var out: [Int64] = []
                for item in arr {
                    if let n = int64Value(item) {
                        out.append(n)
                    } else if let obj = item as? [String: Any] {
                        if let ts = int64Value(obj["modifiedTimestamp"] ?? obj["modifiedTime"]) {
                            out.append(ts)
                        }
                    }
                }
                if !out.isEmpty { return out }
            }
        }
        return []
    }

    /// 规范化 OPPO 时间戳：10 位 Unix 秒（< 100_000_000_000）自动乘以 1000 转为毫秒。
    static func normalizeEpochMs(_ raw: Any?) -> Int64? {
        guard let rawVal = int64Value(raw), rawVal > 0 else { return nil }
        return rawVal < 100_000_000_000 ? rawVal * 1000 : rawVal
    }

    static func boolValue(_ raw: Any?) -> Bool {
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.intValue != 0 }
        if let s = raw as? String {
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return low == "true" || low == "1"
        }
        return false
    }

    static func beijingYmd(fromEpochMs ms: Int64) -> String {
        beijingYmd(from: Date(timeIntervalSince1970: Double(ms) / 1000.0))
    }

    static func beijingYmd(from date: Date) -> String {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt.string(from: date)
    }

    /// 将 YYYYMMDD（数字/字符串）或 YYYY-MM-DD 解析为北京时间当日 00:00:00 毫秒时间戳。
    static func parseYmdStartMs(_ raw: Any?) -> Int64? {
        guard let raw else { return nil }
        let s: String
        if let n = raw as? Int {
            s = String(n)
        } else if let n = raw as? NSNumber {
            s = String(n.int64Value)
        } else if let str = raw as? String {
            s = str.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            return nil
        }
        let digits = s.filter(\.isNumber)
        guard digits.count == 8,
              let y = Int(digits.prefix(4)),
              let m = Int(digits.dropFirst(4).prefix(2)),
              let d = Int(digits.suffix(2)) else {
            return nil
        }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        guard let dt = cal.date(from: DateComponents(year: y, month: m, day: d, hour: 0, minute: 0, second: 0)) else {
            return nil
        }
        return Int64(dt.timeIntervalSince1970 * 1000)
    }

    // MARK: - Path A Parsers

    static func parseSteps(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        parseStepsWithDays(items, excludingDays: []).records
    }

    static func parseStepsWithDays(
        _ items: [[String: Any]],
        excludingDays: Set<String>
    ) -> (records: [WearableQuantityRecord], coveredDays: Set<String>) {
        struct BucketKey: Hashable {
            let startMs: Int64
            let endMs: Int64
        }
        struct BucketAccum {
            var steps: Double = 0
            var distance: Double = 0
            var kcal: Double = 0
        }

        var buckets: [BucketKey: BucketAccum] = [:]
        var coveredDays = Set<String>()
        for item in items {
            let startMs = normalizeEpochMs(item["startTimestamp"] ?? item["startTime"] ?? item["dataCreatedTimestamp"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard startMs > 0 else { continue }
            let day = beijingYmd(fromEpochMs: startMs)
            if excludingDays.contains(day) { continue }
            let defaultSpan: Int64 = item["date"] != nil && item["startTimestamp"] == nil ? 86_399_000 : 60_000
            let rawEnd = normalizeEpochMs(item["endTimestamp"] ?? item["endTime"])
            let endMs = max(startMs + 60_000, rawEnd ?? (startMs + defaultSpan))

            let key = BucketKey(startMs: startMs, endMs: endMs)
            var acc = buckets[key] ?? BucketAccum()
            if let steps = doubleValue(item["steps"] ?? item["stepCount"] ?? item["step"] ?? item["totalSteps"]), steps > 0 {
                acc.steps += steps
                coveredDays.insert(day)
            }
            if let distM = doubleValue(item["distance"] ?? item["totalDistance"]), distM > 0 {
                acc.distance += distM
            }
            // OPPO 步数明细中的 calories 单位为毫千卡（milli-kcal）
            if let rawCal = doubleValue(item["calories"] ?? item["calorie"] ?? item["totalCalories"]), rawCal > 0 {
                acc.kcal += rawCal / 1000.0
            }
            buckets[key] = acc
        }

        var out: [WearableQuantityRecord] = []
        for key in buckets.keys.sorted(by: { $0.startMs < $1.startMs || ($0.startMs == $1.startMs && $0.endMs < $1.endMs) }) {
            guard let acc = buckets[key] else { continue }
            let start = Date(timeIntervalSince1970: Double(key.startMs) / 1000.0)
            let end = Date(timeIntervalSince1970: Double(key.endMs) / 1000.0)

            if acc.steps > 0 {
                out.append(WearableQuantityRecord(
                    syncIdentifier: "oppo:steps:\(key.startMs):\(key.endMs)",
                    identifier: .stepCount,
                    value: acc.steps.rounded(),
                    unit: .count(),
                    start: start,
                    end: end
                ))
            }
            if acc.distance > 0 {
                out.append(WearableQuantityRecord(
                    syncIdentifier: "oppo:dist:\(key.startMs):\(key.endMs)",
                    identifier: .distanceWalkingRunning,
                    value: (acc.distance * 10).rounded() / 10,
                    unit: .meter(),
                    start: start,
                    end: end
                ))
            }
            if acc.kcal > 0.01 {
                out.append(WearableQuantityRecord(
                    syncIdentifier: "oppo:kcal:\(key.startMs):\(key.endMs)",
                    identifier: .activeEnergyBurned,
                    value: (acc.kcal * 100).rounded() / 100,
                    unit: .kilocalorie(),
                    start: start,
                    end: end
                ))
            }
        }
        return (out, coveredDays)
    }

    static func parseHeartRates(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var out: [WearableQuantityRecord] = []
        var seen = Set<String>()
        for item in items {
            let tsMs = normalizeEpochMs(item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["measurementTime"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            guard let hr = doubleValue(item["heartRateValue"] ?? item["heartRate"] ?? item["hr"] ?? item["value"]),
                  hr >= 25, hr <= 250 else { continue }
            let hrType = intValue(item["heartRateType"]) ?? 0
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            let syncId = hrType == 1 ? "oppo:rhr:\(tsMs)" : "oppo:hr:\(tsMs)"
            guard !seen.contains(syncId) else { continue }
            seen.insert(syncId)
            out.append(WearableQuantityRecord(
                syncIdentifier: syncId,
                identifier: hrType == 1 ? .restingHeartRate : .heartRate,
                value: hr.rounded(),
                unit: bpm,
                start: date
            ))
        }
        return out
    }

    static func parseRestingHeartRateStats(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        let bpm = HKUnit.count().unitDivided(by: .minute())
        var out: [WearableQuantityRecord] = []
        for item in items {
            guard let rhr = doubleValue(item["restHeartRate"] ?? item["restingHeartRate"] ?? item["avgRestHeartRate"]),
                  rhr >= 30, rhr <= 160 else { continue }
            let tsMs = normalizeEpochMs(item["startTimestamp"] ?? item["statTime"] ?? item["modifiedTimestamp"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard tsMs > 0 else { continue }
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:rhr_stat:\(tsMs)",
                identifier: .restingHeartRate,
                value: rhr.rounded(),
                unit: bpm,
                start: date
            ))
        }
        return out
    }

    static func parseHrv(_ items: [[String: Any]], physicalMentalItems: [[String: Any]] = []) -> [WearableQuantityRecord] {
        var seen = Set<Int64>()
        return parseHrv(items, physicalMentalItems: physicalMentalItems, seenTimestamps: &seen)
    }

    static func parseHrv(
        _ items: [[String: Any]],
        physicalMentalItems: [[String: Any]] = [],
        seenTimestamps: inout Set<Int64>
    ) -> [WearableQuantityRecord] {
        var out: [WearableQuantityRecord] = []
        let unit = HKUnit.secondUnit(with: .milli)
        let nowMaxMs = Int64(Date().timeIntervalSince1970 * 1000) + 15 * 60_000

        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0, tsMs <= nowMaxMs, !seenTimestamps.contains(tsMs) else { continue }
            guard let val = doubleValue(item["heartRateVarValue"] ?? item["hrv"] ?? item["sdnn"] ?? item["value"]),
                  val > 0, val < 500 else { continue }
            seenTimestamps.insert(tsMs)
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:hrv:\(tsMs)",
                identifier: .heartRateVariabilitySDNN,
                value: (val * 10).rounded() / 10,
                unit: unit,
                start: date
            ))
        }

        // 部分 OPPO 手表将 HRV 嵌入 physical_mental_detail.dataList[].hrv 中（startTimeOffset 单位为毫秒）
        for outer in physicalMentalItems {
            let baseMs = normalizeEpochMs(outer["startTimestamp"] ?? outer["modifiedTimestamp"]) ?? 0
            guard baseMs > 0, let dataList = outer["dataList"] as? [[String: Any]] else { continue }
            for point in dataList {
                guard let val = doubleValue(point["hrv"]), val > 0, val < 500 else { continue }
                let offsetMs = int64Value(point["startTimeOffset"]) ?? 0
                guard offsetMs >= 0 else { continue }
                let tsMs = baseMs + offsetMs
                guard tsMs <= nowMaxMs, !seenTimestamps.contains(tsMs) else { continue }
                seenTimestamps.insert(tsMs)
                let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
                out.append(WearableQuantityRecord(
                    syncIdentifier: "oppo:hrv:\(tsMs)",
                    identifier: .heartRateVariabilitySDNN,
                    value: (val * 10).rounded() / 10,
                    unit: unit,
                    start: date
                ))
            }
        }
        return out
    }

    static func parseBloodOxygen(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        var out: [WearableQuantityRecord] = []
        var seen = Set<Int64>()
        for item in items {
            let tsMs = normalizeEpochMs(item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["measurementTime"]) ?? 0
            guard tsMs > 0, !seen.contains(tsMs) else { continue }
            guard let raw = doubleValue(item["bloodOxygenSaturationValue"] ?? item["bloodOxygenValue"] ?? item["bloodOxygen"] ?? item["spo2"] ?? item["value"]) else { continue }
            let fraction = raw > 1.0 ? (raw / 100.0) : raw
            guard fraction >= 0.50, fraction <= 1.00 else { continue }
            seen.insert(tsMs)
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:spo2:\(tsMs)",
                identifier: .oxygenSaturation,
                value: (fraction * 1000).rounded() / 1000,
                unit: .percent(),
                start: date
            ))
        }
        return out
    }

    static func parseBreathRate(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        let unit = HKUnit.count().unitDivided(by: .minute())
        var out: [WearableQuantityRecord] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["measurementTime"]) ?? 0
            guard tsMs > 0 else { continue }
            guard let val = doubleValue(item["breathRateValue"] ?? item["breathRate"] ?? item["respiratoryRate"] ?? item["value"]),
                  val >= 4, val <= 60 else { continue }
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:rr:\(tsMs)",
                identifier: .respiratoryRate,
                value: (val * 10).rounded() / 10,
                unit: unit,
                start: date
            ))
        }
        return out
    }

    static func parseBloodPressure(_ items: [[String: Any]]) -> [WearableBloodPressureRecord] {
        var out: [WearableBloodPressureRecord] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["startTimestamp"] ?? item["dataCreatedTimestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            guard let sys = doubleValue(item["systolicPressure"] ?? item["highPressure"] ?? item["systolicValue"] ?? item["sbp"] ?? item["systolic"]),
                  let dia = doubleValue(item["diastolicPressure"] ?? item["lowPressure"] ?? item["diastolicValue"] ?? item["dbp"] ?? item["diastolic"]),
                  sys >= 50, sys <= 260, dia >= 30, dia <= 180 else { continue }
            out.append(WearableBloodPressureRecord(
                syncIdentifier: "oppo:bp:\(tsMs)",
                systolicMmHg: sys.rounded(),
                diastolicMmHg: dia.rounded(),
                date: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            ))
        }
        return out
    }

    static func parseBloodGlucose(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        let mmolPerL = HKUnit.moleUnit(with: .milli, molarMass: HKUnitMolarMassBloodGlucose).unitDivided(by: .liter())
        var out: [WearableQuantityRecord] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["startTimestamp"] ?? item["dataCreatedTimestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            guard let val = doubleValue(item["bloodGlucoseValue"] ?? item["glucoseValue"] ?? item["bloodSugarValue"] ?? item["bloodSugar"] ?? item["value"]),
                  val >= 1.0, val <= 40.0 else { continue }
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:glucose:\(tsMs)",
                identifier: .bloodGlucose,
                value: (val * 10).rounded() / 10,
                unit: mmolPerL,
                start: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            ))
        }
        return out
    }

    static func parseWeight(_ items: [[String: Any]]) -> [WearableQuantityRecord] {
        var out: [WearableQuantityRecord] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["dataCreatedTimestamp"] ?? item["modifiedTime"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)

            // OPPO 体重记录常见以克（g）存储，例如 68500 表示 68.5 kg
            if let rawWeight = doubleValue(item["weight"] ?? item["bodyMass"]) {
                let kg = rawWeight > 500 ? (rawWeight / 1000.0) : rawWeight
                if kg >= 15, kg <= 300 {
                    out.append(WearableQuantityRecord(
                        syncIdentifier: "oppo:weight:\(tsMs)",
                        identifier: .bodyMass,
                        value: (kg * 100).rounded() / 100,
                        unit: .gramUnit(with: .kilo),
                        start: date
                    ))
                }
            }
            if let rawFat = doubleValue(item["bodyFatRate"] ?? item["bodyFat"]), rawFat > 0 {
                let frac = rawFat > 1.0 ? (rawFat / 100.0) : rawFat
                if frac >= 0.02, frac <= 0.75 {
                    out.append(WearableQuantityRecord(
                        syncIdentifier: "oppo:bodyfat:\(tsMs)",
                        identifier: .bodyFatPercentage,
                        value: (frac * 1000).rounded() / 1000,
                        unit: .percent(),
                        start: date
                    ))
                }
            }
            if let bmi = doubleValue(item["bmi"]), bmi >= 10, bmi <= 70 {
                out.append(WearableQuantityRecord(
                    syncIdentifier: "oppo:bmi:\(tsMs)",
                    identifier: .bodyMassIndex,
                    value: (bmi * 10).rounded() / 10,
                    unit: .count(),
                    start: date
                ))
            }
        }
        return out
    }

    struct SleepSegment: Hashable {
        let startMs: Int64
        let endMs: Int64
        let code: Int

        func record(stage: Int) -> WearableCategoryRecord {
            WearableCategoryRecord(
                syncIdentifier: "oppo:sleep:\(startMs):\(endMs):\(code)",
                syncVersion: 2,
                identifier: .sleepAnalysis,
                value: stage,
                start: Date(timeIntervalSince1970: Double(startMs) / 1000),
                end: Date(timeIntervalSince1970: Double(endMs) / 1000)
            )
        }
    }

    static func sleepSegments(_ statusItems: [[String: Any]]) -> [SleepSegment] {
        var out: [SleepSegment] = []
        // 优先解析精细睡眠阶段明细
        for item in statusItems {
            var nestedStages: [[String: Any]]?
            for key in [
                "sleepStatusList", "statusList", "sleepStageList", "stageList",
                "detailList", "dataList", "recordList",
            ] {
                if let arr = item[key] as? [[String: Any]], !arr.isEmpty {
                    nestedStages = arr
                    break
                }
            }
            if nestedStages == nil {
                for key in item.keys.sorted() {
                    if let arr = item[key] as? [[String: Any]], !arr.isEmpty {
                        nestedStages = arr
                        break
                    }
                }
            }
            let stages: [[String: Any]]
            if let nestedStages {
                stages = nestedStages
            } else {
                // 仅当条目显式包含阶段状态字段且非汇总字典时才按单段解析，避免把整晚汇总误转为核心睡眠
                let hasStageKey = item["sleepStatus"] != nil || item["sleepState"] != nil
                    || item["status"] != nil || item["stage"] != nil || item["sleepType"] != nil
                guard hasStageKey, item["totalSleepTime"] == nil else { continue }
                stages = [item]
            }
            for seg in stages {
                let startMs = normalizeEpochMs(seg["startTimestamp"] ?? seg["startTime"] ?? seg["bedTime"] ?? seg["fallAsleepTime"]) ?? 0
                let endMs = normalizeEpochMs(seg["endTimestamp"] ?? seg["endTime"] ?? seg["wakeTime"] ?? seg["wakeUpTime"]) ?? 0
                guard startMs > 0, endMs > startMs else { continue }
                guard let rawState = intValue(
                    seg["sleepStatus"] ?? seg["sleepState"] ?? seg["status"] ?? seg["stage"] ?? seg["sleepType"] ?? seg["type"]
                ) else { continue }
                out.append(SleepSegment(startMs: startMs, endMs: endMs, code: rawState))
            }
        }
        return out
    }

    static func hasCalibratedCoreSleepStages(_ stageMap: [Int: Int]) -> Bool {
        let stages = Set(stageMap.values)
        return stages.contains(HKCategoryValueSleepAnalysis.asleepDeep.rawValue)
            && stages.contains(HKCategoryValueSleepAnalysis.asleepCore.rawValue)
            && stages.contains(HKCategoryValueSleepAnalysis.asleepREM.rawValue)
    }

    static func parseSleep(
        segments: [SleepSegment] = [],
        dayStatItems: [[String: Any]],
        excludingCoveredDays: Set<String> = [],
        stageMap: inout [Int: Int]
    ) -> [WearableCategoryRecord] {
        var out: [WearableCategoryRecord] = []
        var coveredDays = excludingCoveredDays
        let fmt = ymdFormatter()
        struct SleepDaySummary {
            let dayKey: String
            let bedMs: Int64
            let totalMin: Int
            let deepMin: Int
            let remMin: Int
            let coreMin: Int
            let awakeMin: Int
        }
        var bestByDay: [String: SleepDaySummary] = [:]

        for stat in dayStatItems {
            let rawTotal = intValue(stat["totalSleepTime"] ?? stat["asleepTime"] ?? stat["sleepDuration"]) ?? 0
            guard rawTotal > 0 else { continue }

            let rawDeep = intValue(stat["totalDeepSleepTime"] ?? stat["deepSleepTime"])
            let rawRem = intValue(stat["totalREMSleepTime"] ?? stat["remSleepTime"])
            let rawAwake = intValue(stat["totalAwakeTime"] ?? stat["awakeTime"])
            let rawLight = intValue(stat["totalLightSleepTime"] ?? stat["lightSleepTime"])

            let explicitBed = normalizeEpochMs(
                stat["bedTime"] ?? stat["fallAsleepTime"] ?? stat["sleepStartTime"]
                    ?? stat["goToBedTime"] ?? stat["inBedTime"] ?? stat["startTimestamp"]
            )
            let explicitWake = normalizeEpochMs(
                stat["wakeTime"] ?? stat["wakeUpTime"] ?? stat["sleepEndTime"]
                    ?? stat["outBedTime"] ?? stat["endTimestamp"]
            )
            let dateStartMs = parseYmdStartMs(stat["date"])

            // 整条记录统一判断秒或分钟单位：避免 totalSleepTime=26040s 被除以 60 而 awakeTime=259s 误当 259 分钟，
            // 也避免 20 分钟午休（1200s）因 <=1440 被误当 20 小时。
            let prelimSpanMin: Int = if let b = explicitBed, let w = explicitWake, w > b {
                Int((w - b) / 60_000)
            } else {
                0
            }
            let rawStageSum = max(0, rawDeep ?? 0) + max(0, rawRem ?? 0) + max(0, rawLight ?? 0) + max(0, rawAwake ?? 0)
            let isSeconds = rawTotal > 1440
                || rawStageSum > 1440
                || (prelimSpanMin > 0 && Double(max(rawTotal, rawStageSum)) > Double(prelimSpanMin) * 2.5)

            func normMin(_ raw: Int?) -> Int {
                guard let v = raw, v > 0 else { return 0 }
                return isSeconds ? Int((Double(v) / 60.0).rounded()) : v
            }

            let totalMin = normMin(rawTotal)
            guard totalMin > 0 else { continue }

            let bedMs: Int64
            let wakeMs: Int64
            if let b = explicitBed {
                bedMs = b
                wakeMs = (explicitWake != nil && explicitWake! > b) ? explicitWake! : (b + Int64(totalMin) * 60_000)
            } else if let w = explicitWake {
                wakeMs = w
                bedMs = w - Int64(totalMin) * 60_000
            } else if let d0 = dateStartMs {
                // 仅返回 YYYYMMDD + 各阶段分钟数时，默认以当日 07:30 为醒来时间反推入睡窗口
                wakeMs = d0 + 7 * 3_600_000 + 30 * 60_000
                bedMs = wakeMs - Int64(totalMin) * 60_000
            } else {
                continue
            }

            let endDate = Date(timeIntervalSince1970: Double(wakeMs) / 1000.0)
            let dayKey = fmt.string(from: endDate)

            let deepMin = normMin(rawDeep)
            let remMin = normMin(rawRem)
            let lightRaw = normMin(rawLight)
            let coreMin = lightRaw > 0 ? lightRaw : max(0, totalMin - deepMin - remMin)
            var awakeMin = normMin(rawAwake)
            if explicitBed != nil && explicitWake != nil && prelimSpanMin > 0 {
                let maxAllowedAwake = max(0, prelimSpanMin - (deepMin + remMin + coreMin) + 5)
                awakeMin = min(awakeMin, maxAllowedAwake)
            }

            let candidate = SleepDaySummary(
                dayKey: dayKey,
                bedMs: bedMs,
                totalMin: totalMin,
                deepMin: deepMin,
                remMin: remMin,
                coreMin: coreMin,
                awakeMin: awakeMin
            )
            if let existing = bestByDay[dayKey], existing.totalMin >= candidate.totalMin {
                continue
            }
            bestByDay[dayKey] = candidate
        }

        // 分段可能跨午夜或跨请求批次。按睡眠窗口汇总，午睡不并入夜间分期。
        let ordered = Set(segments).sorted { $0.startMs < $1.startMs }
        var votes: [Int: [Int: Set<String>]] = [:]
        var first = 0
        for i in ordered.indices {
            if i + 1 < ordered.count, ordered[i + 1].startMs - ordered[i].endMs < 3_600_000 { continue }
            let session = ordered[first...i]
            first = i + 1
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(ordered[i].endMs) / 1000))
            coveredDays.insert(day)
            guard let stat = bestByDay[day], stat.deepMin > 0, stat.remMin > 0, stat.coreMin > 0 else { continue }
            var durations: [Int: Int64] = [:]
            for seg in session { durations[seg.code, default: 0] += seg.endMs - seg.startMs }
            // 核心分期（深睡/浅睡/REM）在合理舍入容差内双向唯一匹配即可投票，不被额外状态码（如短暂清醒/辅助态）或微小舍入差整晚拒收。
            let coreTargets: [(HKCategoryValueSleepAnalysis, Int)] = [
                (.asleepDeep, stat.deepMin),
                (.asleepCore, stat.coreMin),
                (.asleepREM, stat.remMin),
            ]
            var coreMatches: [Int: Int] = [:]
            var coreStages = Set<Int>()
            for (stage, minutes) in coreTargets {
                let targetMs = Int64(minutes) * 60_000
                let tolMs = max(Int64(180_000), Int64(Double(targetMs) * 0.03))
                let codes = durations.filter { abs($0.value - targetMs) <= tolMs }
                if codes.count == 1, let code = codes.keys.first, coreMatches[code] == nil {
                    coreMatches[code] = stage.rawValue
                    coreStages.insert(stage.rawValue)
                }
            }
            guard coreMatches.count == 3, coreStages.count == 3 else { continue }
            for (code, value) in coreMatches { votes[code, default: [:]][value, default: []].insert(day) }
            // 清醒独立在剩余状态码中匹配，未命中不影响深/浅/REM 校准。
            if stat.awakeMin >= 3 {
                let targetMs = Int64(stat.awakeMin) * 60_000
                let tolMs = max(Int64(120_000), Int64(Double(targetMs) * 0.05))
                let remaining = durations.filter { coreMatches[$0.key] == nil }
                let codes = remaining.filter { abs($0.value - targetMs) <= tolMs }
                if codes.count == 1, let code = codes.keys.first {
                    votes[code, default: [:]][HKCategoryValueSleepAnalysis.awake.rawValue, default: []].insert(day)
                }
            }
        }
        // 至少两个不同日期独立确认；有歧义的编码不写入健康。
        for (code, counts) in votes {
            if counts.count == 1, let (value, days) = counts.first, days.count >= 2 {
                stageMap[code] = value
            } else if let prior = stageMap[code], counts.keys.contains(where: { $0 != prior }) {
                stageMap.removeValue(forKey: code)
            }
        }
        for seg in ordered {
            if let stage = stageMap[seg.code] { out.append(seg.record(stage: stage)) }
        }

        // 无阶段明细的天，回退使用每日睡眠统计。
        for dayKey in bestByDay.keys.sorted() where !coveredDays.contains(dayKey) {
            guard let summary = bestByDay[dayKey] else { continue }
            var cursor = Date(timeIntervalSince1970: Double(summary.bedMs) / 1000.0)
            let blocks: [(HKCategoryValueSleepAnalysis, Int, String)] = [
                (.asleepDeep, summary.deepMin, "deep"),
                (.asleepREM, summary.remMin, "rem"),
                (.asleepCore, summary.coreMin, "core"),
                (.awake, summary.awakeMin, "awake"),
            ]
            for (stage, mins, tag) in blocks where mins > 0 {
                let next = cursor.addingTimeInterval(Double(mins) * 60.0)
                out.append(WearableCategoryRecord(
                    syncIdentifier: "oppo:sleep_stat:\(dayKey):\(tag)",
                    identifier: .sleepAnalysis,
                    value: stage.rawValue,
                    start: cursor,
                    end: next
                ))
                cursor = next
            }
        }

        return out
    }

    static func parseWorkouts(_ items: [[String: Any]]) -> [WearableWorkoutDraft] {
        var out: [WearableWorkoutDraft] = []
        for item in items {
            let startMs = normalizeEpochMs(item["startTimestamp"] ?? item["startTime"] ?? item["sportStartTime"]) ?? 0
            let durSec = doubleValue(item["totalTime"] ?? item["duration"] ?? item["sportTime"]) ?? 0
            let endMs = normalizeEpochMs(item["endTimestamp"] ?? item["endTime"] ?? item["sportEndTime"])
                ?? (startMs + Int64(durSec * 1000))
            guard startMs > 0, endMs > startMs else { continue }
            let resolvedDur = durSec > 0 ? durSec : Double(endMs - startMs) / 1000.0
            guard resolvedDur >= 60 else { continue }

            let sportType = intValue(item["sportType"] ?? item["type"]) ?? 0
            let rawCal = doubleValue(item["totalCalories"] ?? item["calories"] ?? item["calorie"])
            let kcal = rawCal.map { $0 > 5000 ? ($0 / 1000.0) : $0 }
            let distM = doubleValue(item["totalDistance"] ?? item["distance"])

            out.append(WearableWorkoutDraft(
                syncIdentifier: "oppo:workout:\(startMs):\(sportType)",
                activityType: mapOppoSportType(sportType),
                start: Date(timeIntervalSince1970: Double(startMs) / 1000.0),
                end: Date(timeIntervalSince1970: Double(endMs) / 1000.0),
                durationSec: resolvedDur.rounded(),
                activeEnergyKcal: kcal.map { ($0 * 10).rounded() / 10 },
                totalDistanceM: distM.map { ($0 * 10).rounded() / 10 }
            ))
        }
        return out
    }

    static func parseCycle(_ items: [[String: Any]]) -> [WearableCategoryRecord] {
        var out: [WearableCategoryRecord] = []
        for item in items {
            let startMs = normalizeEpochMs(item["startTimestamp"] ?? item["menstrualStartTime"] ?? item["recordDate"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard startMs > 0 else { continue }
            let endMs = max(startMs + 3600_000, normalizeEpochMs(item["endTimestamp"] ?? item["menstrualEndTime"]) ?? (startMs + 3600_000))
            let flowValue: Int
            if #available(iOS 18.0, *) {
                flowValue = HKCategoryValueVaginalBleeding.unspecified.rawValue
            } else {
                flowValue = HKCategoryValueMenstrualFlow.unspecified.rawValue
            }
            out.append(WearableCategoryRecord(
                syncIdentifier: "oppo:cycle:\(startMs)",
                identifier: .menstrualFlow,
                value: flowValue,
                start: Date(timeIntervalSince1970: Double(startMs) / 1000.0),
                end: Date(timeIntervalSince1970: Double(endMs) / 1000.0)
            ))
        }
        return out
    }

    // MARK: - Path B Parsers (Direct Supplement for Apple-Locked & Private Metrics)

    /// 按自然日聚合 OPPO RMSSD 心率变异性为独立指标 hrv_rmssd，并计算各醒来日的夜间 HRV 均值。
    static func aggregateDailyHrvRmssd(
        _ records: [WearableQuantityRecord]
    ) -> (daily: [DailyMetricPayload], sleepAvgByDate: [String: Double]) {
        guard !records.isEmpty else { return ([], [:]) }
        let fmt = ymdFormatter()
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone.current

        var byDay: [String: [(date: Date, val: Double)]] = [:]
        var overnightByWakeDay: [String: [Double]] = [:]

        for rec in records {
            let day = fmt.string(from: rec.start)
            byDay[day, default: []].append((rec.start, rec.value))

            let hour = cal.component(.hour, from: rec.start)
            let minute = cal.component(.minute, from: rec.start)
            if hour < 9 || (hour == 9 && minute <= 30) {
                overnightByWakeDay[day, default: []].append(rec.value)
            } else if hour >= 22 {
                if let nextDay = cal.date(byAdding: .day, value: 1, to: rec.start) {
                    overnightByWakeDay[fmt.string(from: nextDay), default: []].append(rec.value)
                }
            }
        }

        var daily: [DailyMetricPayload] = []
        var sleepAvgByDate: [String: Double] = [:]

        for day in byDay.keys.sorted() {
            guard let list = byDay[day], !list.isEmpty else { continue }
            let sorted = list.sorted { $0.date < $1.date }
            let vals = sorted.map(\.val)
            let mean = (vals.reduce(0, +) / Double(vals.count) * 100).rounded() / 100
            let minVal = ((vals.min() ?? mean) * 10).rounded() / 10
            let maxVal = ((vals.max() ?? mean) * 10).rounded() / 10
            let latest = ((sorted.last?.val ?? mean) * 10).rounded() / 10

            daily.append(DailyMetricPayload(
                date: day,
                metric: "hrv_rmssd",
                category: HealthCategory.heart.rawValue,
                unit: "ms",
                sum: nil,
                avg: mean,
                min: minVal,
                max: maxVal,
                latest: latest,
                sampleCount: vals.count,
                sourceProvider: providerId,
                sourceName: sourceName
            ))

            if let nightVals = overnightByWakeDay[day], !nightVals.isEmpty {
                let nightMean = (nightVals.reduce(0, +) / Double(nightVals.count)).rounded()
                sleepAvgByDate[day] = nightMean
            } else {
                sleepAvgByDate[day] = mean.rounded()
            }
        }

        return (daily, sleepAvgByDate)
    }

    static func parseStress(
        detailItems: [[String: Any]],
        statItems: [[String: Any]],
        physicalMentalItems: [[String: Any]] = []
    ) -> (daily: [DailyMetricPayload], samples: [HealthSamplePayload]) {
        let fmt = ymdFormatter()
        let nowMaxMs = Int64(Date().timeIntervalSince1970 * 1000) + 15 * 60_000
        var seenTimestamps = Set<Int64>()
        var readingsByDay: [String: [(tsMs: Int64, score: Double)]] = [:]

        for item in detailItems {
            let tsMs = normalizeEpochMs(item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["measurementTime"]) ?? 0
            guard tsMs > 0, tsMs <= nowMaxMs, !seenTimestamps.contains(tsMs) else { continue }
            guard let val = doubleValue(item["stressValue"] ?? item["stress"] ?? item["value"]),
                  val >= 1, val <= 100 else { continue }
            seenTimestamps.insert(tsMs)
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
            readingsByDay[day, default: []].append((tsMs, val))
        }

        // physical_mental_detail.dataList[].startTimeOffset 单位为毫秒，且与 stress_detail 按时间戳去重
        for outer in physicalMentalItems {
            let baseMs = normalizeEpochMs(outer["startTimestamp"] ?? outer["modifiedTimestamp"]) ?? 0
            guard baseMs > 0, let dataList = outer["dataList"] as? [[String: Any]] else { continue }
            for point in dataList {
                guard let val = doubleValue(point["stress"]), val >= 1, val <= 100 else { continue }
                let offsetMs = int64Value(point["startTimeOffset"]) ?? 0
                guard offsetMs >= 0 else { continue }
                let tsMs = baseMs + offsetMs
                guard tsMs <= nowMaxMs, !seenTimestamps.contains(tsMs) else { continue }
                seenTimestamps.insert(tsMs)
                let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
                readingsByDay[day, default: []].append((tsMs, val))
            }
        }

        var dailyMap: [String: DailyMetricPayload] = [:]
        var samples: [HealthSamplePayload] = []

        for (day, rawReadings) in readingsByDay {
            let sorted = rawReadings.sorted { $0.tsMs < $1.tsMs }
            let values = sorted.map(\.score)
            guard !values.isEmpty else { continue }
            let avg = (values.reduce(0, +) / Double(values.count)).rounded()
            let minVal = (values.min() ?? avg).rounded()
            let maxVal = (values.max() ?? avg).rounded()
            let latest = (sorted.last?.score ?? avg).rounded()

            dailyMap[day] = DailyMetricPayload(
                date: day,
                metric: "stress_score",
                category: HealthCategory.mindfulness.rawValue,
                unit: "分",
                sum: nil,
                avg: avg,
                min: minVal,
                max: maxVal,
                latest: latest,
                sampleCount: values.count,
                sourceProvider: providerId,
                sourceName: sourceName
            )

            // 每天保留最多 3 条代表性读数（最高压力、最低压力与最新读数）
            var chosen: [(tsMs: Int64, score: Double)] = []
            if let peak = sorted.max(by: { $0.score < $1.score }) { chosen.append(peak) }
            if let last = sorted.last, !chosen.contains(where: { $0.tsMs == last.tsMs }) { chosen.append(last) }
            if let low = sorted.min(by: { $0.score < $1.score }), !chosen.contains(where: { $0.tsMs == low.tsMs }) { chosen.append(low) }
            for pt in chosen.prefix(3) {
                samples.append(HealthSamplePayload(
                    id: "oppo_stress_\(pt.tsMs)",
                    category: HealthCategory.mindfulness.rawValue,
                    type: "stress_reading",
                    startAt: pt.tsMs,
                    endAt: pt.tsMs,
                    localDate: day,
                    valueNum: pt.score.rounded(),
                    valueNum2: nil,
                    valueText: stressLevelLabel(pt.score),
                    unit: "分",
                    sourceName: sourceName,
                    sourceProvider: providerId,
                    payload: ["level": .string(stressLevelLabel(pt.score))]
                ))
            }
        }

        // 若某天无明细但有日统计，用日统计补齐
        for stat in statItems {
            guard let avg = doubleValue(stat["avgStress"] ?? stat["averageStress"] ?? stat["stressAvg"]),
                  avg >= 1, avg <= 100 else { continue }
            let tsMs = normalizeEpochMs(stat["startTimestamp"] ?? stat["statTime"] ?? stat["modifiedTimestamp"])
                ?? parseYmdStartMs(stat["date"])
                ?? 0
            guard tsMs > 0 else { continue }
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
            if dailyMap[day] != nil { continue }
            let minVal = doubleValue(stat["minStress"])?.rounded()
            let maxVal = doubleValue(stat["maxStress"])?.rounded()
            dailyMap[day] = DailyMetricPayload(
                date: day,
                metric: "stress_score",
                category: HealthCategory.mindfulness.rawValue,
                unit: "分",
                sum: nil,
                avg: avg.rounded(),
                min: minVal,
                max: maxVal,
                latest: avg.rounded(),
                sampleCount: 1,
                sourceProvider: providerId,
                sourceName: sourceName
            )
        }

        let daily = dailyMap.keys.sorted().compactMap { dailyMap[$0] }
        return (daily, samples)
    }

    private static func normalizeCelsius(_ raw: Double?) -> Double? {
        guard let raw, raw.isFinite else { return nil }
        if raw > 1000.0 && raw < 5000.0 { return raw / 100.0 }
        if raw > 20.0 && raw < 50.0 { return raw }
        return nil
    }

    static func parseWristTemperature(_ items: [[String: Any]]) -> (daily: [DailyMetricPayload], sleepSupplements: [String: WearableSleepSupplement]) {
        let fmt = ymdFormatter()
        struct RawEntry {
            let day: String
            let tempC: Double?
            let baselineC: Double?
            let directDelta: Double?
        }

        var rawEntries: [RawEntry] = []
        for item in items {
            let tsMs = parseYmdStartMs(item["date"])
                ?? normalizeEpochMs(item["startTimestamp"] ?? item["statTime"] ?? item["dataCreatedTimestamp"] ?? item["modifiedTimestamp"])
                ?? 0
            guard tsMs > 0 else { continue }
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))

            if let deltaVal = doubleValue(item["temperatureDelta"] ?? item["tempDelta"]),
               deltaVal >= -5.0 && deltaVal <= 5.0 {
                rawEntries.append(RawEntry(day: day, tempC: nil, baselineC: nil, directDelta: deltaVal))
                continue
            }

            if let tempC = normalizeCelsius(doubleValue(
                item["wristTemperature"] ?? item["wristTemperatureValue"] ?? item["temperatureValue"]
                    ?? item["avgWristTemperature"] ?? item["avgTemperature"]
                    ?? item["temperature"] ?? item["value"]
            )) {
                let baselineC = normalizeCelsius(doubleValue(
                    item["dateBaseLineWristTemperature"] ?? item["baseLineWristTemperature"] ?? item["baselineWristTemperature"]
                ))
                rawEntries.append(RawEntry(day: day, tempC: tempC, baselineC: baselineC, directDelta: nil))
                continue
            }

            if let nested = item["wristTemperatures"] as? [[String: Any]] {
                var temps: [Double] = []
                var baselines: [Double] = []
                for sub in nested {
                    if let conf = intValue(sub["confidence"]), conf <= 0 { continue }
                    if let t = normalizeCelsius(doubleValue(sub["wristTemperature"])) {
                        temps.append(t)
                    }
                    if let b = normalizeCelsius(doubleValue(sub["baseLineWristTemperature"])) {
                        baselines.append(b)
                    }
                }
                if !temps.isEmpty {
                    let avgTemp = temps.reduce(0, +) / Double(temps.count)
                    let avgBase = baselines.isEmpty ? nil : (baselines.reduce(0, +) / Double(baselines.count))
                    rawEntries.append(RawEntry(day: day, tempC: avgTemp, baselineC: avgBase, directDelta: nil))
                }
            }
        }
        guard !rawEntries.isEmpty else { return ([], [:]) }

        // 优先使用 OPPO 官方基线 dateBaseLineWristTemperature；无基线时回退到同批次均值
        let allTemps = rawEntries.compactMap(\.tempC)
        let fallbackMean = allTemps.isEmpty ? nil : (allTemps.reduce(0, +) / Double(allTemps.count))

        var daily: [DailyMetricPayload] = []
        var supps: [String: WearableSleepSupplement] = [:]
        var seenDays = Set<String>()
        for entry in rawEntries.reversed() {
            guard !seenDays.contains(entry.day) else { continue }
            let rawDelta: Double
            if let d = entry.directDelta {
                rawDelta = d
            } else if let temp = entry.tempC, let base = entry.baselineC ?? fallbackMean {
                rawDelta = temp - base
            } else {
                continue
            }
            guard rawDelta >= -5.0 && rawDelta <= 5.0 else { continue }
            seenDays.insert(entry.day)
            let delta = (rawDelta * 100).rounded() / 100
            daily.append(DailyMetricPayload(
                date: entry.day,
                metric: "sleeping_wrist_temperature",
                category: HealthCategory.sleep.rawValue,
                unit: "°C",
                sum: nil,
                avg: delta,
                min: delta,
                max: delta,
                latest: delta,
                sampleCount: 1,
                sourceProvider: providerId,
                sourceName: sourceName
            ))
            supps[entry.day] = WearableSleepSupplement(
                date: entry.day,
                wristTempDelta: delta,
                breathingDisturbances: nil,
                provider: providerId,
                sourceName: sourceName
            )
        }
        return (daily.sorted { $0.date < $1.date }, supps)
    }

    static func parseSnoreAndOsa(_ items: [[String: Any]]) -> (sleepSupplements: [String: WearableSleepSupplement], samples: [HealthSamplePayload]) {
        let fmt = ymdFormatter()
        var supps: [String: WearableSleepSupplement] = [:]
        var samples: [HealthSamplePayload] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["modifiedTimestamp"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard tsMs > 0 else { continue }
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
            let ahi = doubleValue(item["ahi"] ?? item["osaIndex"] ?? item["apneaIndex"] ?? item["disturbanceIndex"])
            let snoreMin = doubleValue(item["snoreDuration"] ?? item["snoreTime"])
            let riskLevel = (item["riskLevel"] as? String) ?? (item["osaRiskLevel"] as? String)
            if let ahi, ahi >= 0, ahi <= 120 {
                supps[day] = WearableSleepSupplement(
                    date: day,
                    wristTempDelta: nil,
                    breathingDisturbances: (ahi * 10).rounded() / 10,
                    provider: providerId,
                    sourceName: sourceName
                )
            }
            var payload: [String: AnyCodableValue] = [:]
            if let ahi { payload["ahi"] = .number((ahi * 10).rounded() / 10) }
            if let snoreMin { payload["snoreMinutes"] = .number(snoreMin.rounded()) }
            if let riskLevel, !riskLevel.isEmpty { payload["riskLevel"] = .string(riskLevel) }
            guard !payload.isEmpty else { continue }
            samples.append(HealthSamplePayload(
                id: "oppo_osa_\(day)_\(tsMs)",
                category: HealthCategory.sleep.rawValue,
                type: "snore_osa_summary",
                startAt: tsMs,
                endAt: tsMs,
                localDate: day,
                valueNum: ahi.map { ($0 * 10).rounded() / 10 },
                valueNum2: snoreMin?.rounded(),
                valueText: riskLevel ?? "snore_osa",
                unit: ahi != nil ? "次/时" : "min",
                sourceName: sourceName,
                sourceProvider: providerId,
                payload: payload
            ))
        }
        return (supps, samples)
    }

    static func parseEcg(_ items: [[String: Any]]) -> [HealthSamplePayload] {
        let fmt = ymdFormatter()
        var out: [HealthSamplePayload] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["startTimestamp"] ?? item["dataCreatedTimestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            let avgHr = doubleValue(item["averageHeartRate"] ?? item["avgHeartRate"] ?? item["heartRate"])
            let cls = (item["diagnosisResult"] as? String)
                ?? (item["ecgResult"] as? String)
                ?? (item["resultDesc"] as? String)
                ?? "ecg_record"
            var detail: [String: AnyCodableValue] = ["classification": .string(cls)]
            if let avgHr { detail["avgHeartRateBpm"] = .number(avgHr.rounded()) }
            out.append(HealthSamplePayload(
                id: "oppo_ecg_\(tsMs)",
                category: HealthCategory.heart.rawValue,
                type: "ecg",
                startAt: tsMs,
                endAt: tsMs + 30_000,
                localDate: fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)),
                valueNum: avgHr?.rounded(),
                valueNum2: nil,
                valueText: cls,
                unit: "bpm",
                sourceName: sourceName,
                sourceProvider: providerId,
                payload: detail
            ))
        }
        return out
    }

    static func parseHeartWarnings(hrWarnings: [[String: Any]], afibWarnings: [[String: Any]]) -> [HealthSamplePayload] {
        let fmt = ymdFormatter()
        var out: [HealthSamplePayload] = []
        for item in hrWarnings {
            let tsMs = normalizeEpochMs(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            let warnType = intValue(item["warningType"] ?? item["type"]) ?? 1
            let hrVal = doubleValue(item["heartRate"] ?? item["value"])
            let sampleType = warnType == 2 ? "low_heart_rate_event" : "high_heart_rate_event"
            out.append(HealthSamplePayload(
                id: "oppo_hrwarn_\(tsMs)_\(warnType)",
                category: HealthCategory.heart.rawValue,
                type: sampleType,
                startAt: tsMs,
                endAt: tsMs,
                localDate: fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)),
                valueNum: hrVal?.rounded(),
                valueNum2: nil,
                valueText: sampleType,
                unit: "bpm",
                sourceName: sourceName,
                sourceProvider: providerId
            ))
        }
        for item in afibWarnings {
            let tsMs = normalizeEpochMs(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            out.append(HealthSamplePayload(
                id: "oppo_afib_\(tsMs)",
                category: HealthCategory.heart.rawValue,
                type: "irregular_heart_rhythm_event",
                startAt: tsMs,
                endAt: tsMs,
                localDate: fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)),
                valueNum: 1,
                valueNum2: nil,
                valueText: "atrial_fibrillation_warning",
                unit: "",
                sourceName: sourceName,
                sourceProvider: providerId
            ))
        }
        return out
    }

    static func parseFallEvents(_ items: [[String: Any]]) -> [HealthSamplePayload] {
        let fmt = ymdFormatter()
        var out: [HealthSamplePayload] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["tumbleTime"] ?? item["startTimestamp"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0 else { continue }
            out.append(HealthSamplePayload(
                id: "oppo_fall_\(tsMs)",
                category: HealthCategory.hearingMobility.rawValue,
                type: "fall_event",
                startAt: tsMs,
                endAt: tsMs,
                localDate: fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0)),
                valueNum: 1,
                valueNum2: nil,
                valueText: "fall_detected",
                unit: "",
                sourceName: sourceName,
                sourceProvider: providerId
            ))
        }
        return out
    }

    private static func mapOppoSportType(_ code: Int) -> HKWorkoutActivityType {
        switch code {
        case 1, 2, 1001, 1002: return .running
        case 3, 4, 1003: return .walking
        case 5, 6, 1005: return .cycling
        case 7, 8, 1007: return .swimming
        case 9, 1009: return .hiking
        case 10, 1010: return .badminton
        case 11, 1011: return .yoga
        case 12, 1012: return .traditionalStrengthTraining
        case 13, 1013: return .rowing
        case 14, 1014: return .elliptical
        case 15, 1015: return .basketball
        case 16, 1016: return .tennis
        default: return .other
        }
    }

    private static func stressLevelLabel(_ score: Double) -> String {
        if score < 30 { return "放松" }
        if score < 60 { return "正常" }
        if score < 80 { return "偏高" }
        return "较高"
    }

    private static func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? Int { return n }
        if let n = raw as? NSNumber { return n.intValue }
        if let s = raw as? String { return Int(s) }
        return nil
    }

    private static func int64Value(_ raw: Any?) -> Int64? {
        if let n = raw as? Int64 { return n }
        if let n = raw as? NSNumber { return n.int64Value }
        if let s = raw as? String { return Int64(s) }
        return nil
    }

    private static func doubleValue(_ raw: Any?) -> Double? {
        if let n = raw as? Double { return n.isFinite ? n : nil }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        if let s = raw as? String, let d = Double(s) {
            return d.isFinite ? d : nil
        }
        return nil
    }

    private static func ymdFormatter() -> DateFormatter {
        let fmt = DateFormatter()
        fmt.calendar = Calendar.current
        fmt.timeZone = TimeZone.current
        fmt.dateFormat = "yyyy-MM-dd"
        return fmt
    }
}

/// OPPO 健康云数据提供方实现（遵循通用 WearableCloudProvider 协议）。
/// 支持从游标 0 完整拉取全部云端历史、按版本水位断点续传与增量同步，并以受控并发分块写入 HealthKit。
final class OppoHealthProvider: WearableCloudProvider {
    let descriptor: WearableProviderDescriptor = .oppo
    private let store: OppoKeychainSessionStore
    private let stateStore: SyncStateStore
    private let urlSession: URLSession
    private var lastAutoPullAt: Date?

    private static let detailChunkSize = 40
    private static let maxDetailConcurrency = 6

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return true }
        let nsErr = error as NSError
        return nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
    }

    init(
        store: OppoKeychainSessionStore = OppoKeychainSessionStore(),
        stateStore: SyncStateStore = SyncStateStore()
    ) {
        self.store = store
        self.stateStore = stateStore
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 25
        self.urlSession = URLSession(configuration: config)
    }

    var connectionState: WearableConnectionState {
        store.loadSession()?.status ?? .disconnected
    }

    var isHistorySyncComplete: Bool {
        stateStore.loadWearableCursorState(providerId: descriptor.id).historyComplete
    }

    func currentStatus() -> WearableSourceStatusPayload? {
        guard let session = store.loadSession() else { return nil }
        return WearableSourceStatusPayload(
            provider: descriptor.id,
            sourceName: descriptor.displayName,
            accountLabel: session.maskedPhone,
            status: session.status.rawValue,
            connectedAt: session.connectedAtMs,
            lastSyncAt: session.lastSyncAtMs
        )
    }

    func resetHistoryCursors() {
        stateStore.clearWearableState(providerId: descriptor.id)
        lastAutoPullAt = nil
    }

    func resetHrvCursors() {
        var cursorState = stateStore.loadWearableCursorState(providerId: descriptor.id)
        cursorState.versionWatermarks.removeValue(forKey: "hrv")
        cursorState.versionWatermarks.removeValue(forKey: "physical_mental_detail")
        cursorState.completedDatasets.remove("hrv")
        cursorState.completedDatasets.remove("physical_mental_detail")
        cursorState.historyComplete = false
        stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
        lastAutoPullAt = nil
    }

    func resetSleepCursors() {
        var cursorState = stateStore.loadWearableCursorState(providerId: descriptor.id)
        for key in ["sleep_status", "sleep_day_stat", "sleep_stat"] {
            cursorState.versionWatermarks.removeValue(forKey: key)
            cursorState.completedDatasets.remove(key)
        }
        cursorState.coveredSleepDays.removeAll()
        cursorState.historyComplete = false
        stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
        lastAutoPullAt = nil
    }

    func resetStressCursors() {
        var cursorState = stateStore.loadWearableCursorState(providerId: descriptor.id)
        for key in ["stress_detail", "stress_stat", "physical_mental_detail"] {
            cursorState.versionWatermarks.removeValue(forKey: key)
            cursorState.completedDatasets.remove(key)
        }
        cursorState.historyComplete = false
        stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
        lastAutoPullAt = nil
    }

    func disconnect() {
        store.clearSession()
        resetHistoryCursors()
    }

    private struct GroupStats {
        let id: WearableMetricGroupId
        let destination: String
        var fetchedCount = 0
        var writtenCount = 0
        var unauthorizedCount = 0
        var earliestDate: String?
        var latestDate: String?

        mutating func addDates(_ dates: [String]) {
            for d in dates where !d.isEmpty {
                if let cur = earliestDate {
                    if d < cur { earliestDate = d }
                } else {
                    earliestDate = d
                }
                if let cur = latestDate {
                    if d > cur { latestDate = d }
                } else {
                    latestDate = d
                }
            }
        }

        func toSummary() -> WearableMetricGroupSummary {
            WearableMetricGroupSummary(
                id: id.rawValue,
                title: id.title,
                destination: destination,
                fetchedCount: fetchedCount,
                writtenCount: writtenCount,
                unauthorizedCount: unauthorizedCount,
                earliestDate: earliestDate,
                latestDate: latestDate
            )
        }
    }

    func pullData(
        categories: Set<HealthCategory>,
        recentDays: Int,
        force: Bool,
        forceFullHistory: Bool,
        bridgeHrvToHealthKit: Bool,
        onProgress: @escaping @Sendable @MainActor (WearableSyncProgress) -> Void,
        onFlushPathA: @escaping @Sendable (WearableSyncOutput) async -> WearableWriteSummary
    ) async throws -> WearablePullSessionResult {
        guard var session = store.loadSession() else {
            throw WearableProviderError.notConnected
        }
        if session.status == .expired {
            throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
        }

        if forceFullHistory {
            stateStore.clearWearableState(providerId: descriptor.id)
        }
        var cursorState = stateStore.loadWearableCursorState(providerId: descriptor.id)
        let hadCompletedAnyDatasetBefore = !cursorState.completedDatasets.isEmpty

        // 自动后台增量同步在历史已完成且 10 分钟内已同步过时直接复用缓存，减少重复请求
        if !force, !forceFullHistory, cursorState.historyComplete,
           let last = lastAutoPullAt, Date().timeIntervalSince(last) < 10 * 60 {
            let cached = stateStore.loadWearableCachedSupplements(providerId: descriptor.id)
            var replay = WearableSyncOutput.empty(for: descriptor)
            if let cached {
                replay.supplementDailyMetrics = cached.dailyMetrics
                replay.supplementSleepFields = cached.sleepFields
                replay.supplementSamples = cached.samples
            }
            let existingReport = stateStore.loadWearableSyncReport(providerId: descriptor.id)
                ?? WearableSyncReport(
                    providerId: descriptor.id,
                    sourceName: descriptor.displayName,
                    syncedAtMs: Int64(Date().timeIntervalSince1970 * 1000),
                    historyComplete: true,
                    earliestDate: nil,
                    latestDate: nil,
                    totalWrittenToHealthKit: 0,
                    totalDirectSupplements: replay.pathBCount,
                    totalUnauthorizedSkipped: 0,
                    lastRunWrittenCount: 0,
                    lastRunSupplementCount: 0,
                    groups: []
                )
            return WearablePullSessionResult(
                supplementOutput: replay,
                report: existingReport,
                earliestSyncedDate: nil
            )
        }

        let token = session.token
        let tokenAuthId = session.tokenAuthId
        let ssoid = session.ssoid
        let isFullRun = forceFullHistory || !cursorState.historyComplete
        let liveDays = isFullRun ? max(3, min(7, recentDays)) : (force ? max(2, min(7, recentDays)) : 2)

        var supplementOutput = WearableSyncOutput.empty(for: descriptor)
        var pullOkCount = 0
        var pullLastCloudError: (code: Int, message: String)?
        var totalFetchedSoFar = 0
        var totalWrittenSoFar = 0
        var earliestYmdInRun: String?
        var latestYmdInRun: String?
        var earliestNewlySyncedYmd: String?
        var deferredPathBWatermarks: [String: Int64] = [:]
        var deferredPathBCompleted = Set<String>()

        var groupMap: [WearableMetricGroupId: GroupStats] = [:]
        func ensureGroup(_ id: WearableMetricGroupId) {
            if groupMap[id] == nil {
                groupMap[id] = GroupStats(id: id, destination: id.destination(bridgeHrvToHealthKit: bridgeHrvToHealthKit))
            }
        }
        if categories.contains(.activity) { ensureGroup(.activity) }
        if categories.contains(.heart) {
            ensureGroup(.heartRate)
            ensureGroup(.hrv)
        }
        if categories.contains(.sleep) { ensureGroup(.sleep) }
        if categories.contains(.vitals) { ensureGroup(.vitals) }
        if categories.contains(.body) { ensureGroup(.body) }
        if categories.contains(.workouts) { ensureGroup(.workouts) }
        if categories.contains(.cycle) { ensureGroup(.cycle) }
        if categories.contains(.heart) || categories.contains(.sleep)
            || categories.contains(.mindfulness) || categories.contains(.hearingMobility) {
            ensureGroup(.supplements)
        }

        let enabledPhaseOrder: [HealthCategory] = [
            .activity, .heart, .vitals, .sleep, .body, .workouts, .mindfulness, .cycle, .hearingMobility,
        ].filter { categories.contains($0) }
        let totalPhases = max(1, enabledPhaseOrder.count)

        func emitProgress(phaseIndex: Int, subProgress: Double, title: String) async {
            let clampedSub = max(0.0, min(1.0, subProgress))
            let fraction = min(0.99, (Double(phaseIndex) + clampedSub) / Double(totalPhases))
            await onProgress(WearableSyncProgress(
                providerId: descriptor.id,
                sourceName: descriptor.displayName,
                phaseTitle: title,
                fractionCompleted: fraction,
                fetchedSoFar: totalFetchedSoFar,
                writtenSoFar: totalWrittenSoFar
            ))
        }

        func recordDates(_ dates: [String]) {
            for d in dates where !d.isEmpty {
                if let cur = earliestYmdInRun {
                    if d < cur { earliestYmdInRun = d }
                } else {
                    earliestYmdInRun = d
                }
                if let cur = latestYmdInRun {
                    if d > cur { latestYmdInRun = d }
                } else {
                    latestYmdInRun = d
                }
            }
        }

        func recordNewDates(_ dates: [String]) {
            for d in dates where !d.isEmpty {
                if let cur = earliestNewlySyncedYmd {
                    if d < cur { earliestNewlySyncedYmd = d }
                } else {
                    earliestNewlySyncedYmd = d
                }
            }
        }

        func flushAndRecord(
            group: WearableMetricGroupId,
            chunk: WearableSyncOutput,
            recordDatesList: [String],
            countsAsNewHistory: Bool = true
        ) async -> WearableWriteSummary {
            let fetched = chunk.pathACount
            guard fetched > 0 else {
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            let summary = await onFlushPathA(chunk)
            totalFetchedSoFar += fetched
            totalWrittenSoFar += summary.writtenCount
            ensureGroup(group)
            groupMap[group]?.fetchedCount += fetched
            groupMap[group]?.writtenCount += summary.writtenCount
            groupMap[group]?.unauthorizedCount += summary.skippedUnauthorizedCount
            groupMap[group]?.addDates(recordDatesList)
            recordDates(recordDatesList)
            if countsAsNewHistory && summary.writtenCount > 0 {
                recordNewDates(recordDatesList)
            }
            return summary
        }

        func handleSessionExpiredIfNeeded(_ error: Error) throws {
            if Self.isCancellation(error) {
                throw CancellationError()
            }
            if let wErr = error as? WearableProviderError, case .sessionExpired = wErr {
                session.status = .expired
                try? store.saveSession(session)
                throw wErr
            }
        }

        func effectiveSince(for datasetKey: String) -> Int64 {
            if forceFullHistory { return 0 }
            return cursorState.versionWatermarks[datasetKey] ?? 0
        }

        /// 流式分块并发拉取版本化明细：每 40 个版本一批（并发上限 6），立即解析写入并持久化水位游标。
        /// 对仅内存累加的 Path B / 统计回退数据集，可开启 deferWatermarkCommit 延后到真正落盘后提交水位，避免中断丢数。
        @discardableResult
        func streamVersionedDataset(
            datasetKey: String,
            versionPath: String,
            dataPath: String,
            versionField: String = "modifiedTimestamp",
            detailField: String = "modifiedTimestamp",
            queryFlag: Int? = nil,
            phaseIndex: Int,
            phaseBase: Double,
            phaseSpan: Double,
            label: String,
            deferWatermarkCommit: Bool = false,
            onChunk: ([[String: Any]]) async -> WearableWriteSummary
        ) async throws -> (maxVersion: Int64?, completed: Bool) {
            let since = effectiveSince(for: datasetKey)
            let versions: [Int64]
            do {
                let res = try await fetchVersions(
                    path: versionPath,
                    sinceMs: since,
                    field: versionField,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += res.okCount
                if let err = res.lastError { pullLastCloudError = err }
                versions = res.versions
            } catch {
                try handleSessionExpiredIfNeeded(error)
                return (nil, false)
            }

            if versions.isEmpty {
                if !deferWatermarkCommit {
                    cursorState.completedDatasets.insert(datasetKey)
                    stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
                }
                return (nil, true)
            }

            let totalChunks = (versions.count + Self.detailChunkSize - 1) / Self.detailChunkSize
            var datasetUnauthOrFailed = 0
            var reachedMaxVer: Int64?

            for chunkIdx in 0..<totalChunks {
                try Task.checkCancellation()
                let startIdx = chunkIdx * Self.detailChunkSize
                let endIdx = min(versions.count, startIdx + Self.detailChunkSize)
                let slice = Array(versions[startIdx..<endIdx])

                let sub = phaseBase + phaseSpan * (Double(chunkIdx) / Double(max(1, totalChunks)))
                let batchHint = totalChunks > 1 ? "（第 \(chunkIdx + 1) / \(totalChunks) 批）" : ""
                await emitProgress(
                    phaseIndex: phaseIndex,
                    subProgress: sub,
                    title: "正在同步\(label)\(batchHint)"
                )

                let fetched: (items: [[String: Any]], okCount: Int, lastError: (Int, String)?)
                do {
                    fetched = try await fetchVersionBatchConcurrently(
                        dataPath: dataPath,
                        versions: slice,
                        detailField: detailField,
                        queryFlag: queryFlag,
                        token: token,
                        tokenAuthId: tokenAuthId,
                        maxConcurrency: Self.maxDetailConcurrency
                    )
                } catch {
                    try handleSessionExpiredIfNeeded(error)
                    datasetUnauthOrFailed += 1
                    break
                }

                pullOkCount += fetched.okCount
                if let err = fetched.lastError { pullLastCloudError = err }

                let summary = await onChunk(fetched.items)
                if summary.skippedUnauthorizedCount == 0 && summary.failedCount == 0 {
                    if let maxVer = slice.last {
                        reachedMaxVer = max(reachedMaxVer ?? 0, maxVer)
                        if !deferWatermarkCommit {
                            cursorState.versionWatermarks[datasetKey] = max(
                                cursorState.versionWatermarks[datasetKey] ?? 0,
                                maxVer
                            )
                            stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
                        }
                    }
                } else {
                    datasetUnauthOrFailed += summary.skippedUnauthorizedCount + summary.failedCount
                }
            }

            let allDone = datasetUnauthOrFailed == 0
            if allDone && !deferWatermarkCommit {
                cursorState.completedDatasets.insert(datasetKey)
                stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
            }
            return (reachedMaxVer, allDone)
        }

        func recordDeferredPathB(datasetKey: String, result: (maxVersion: Int64?, completed: Bool)) {
            if let maxVer = result.maxVersion {
                deferredPathBWatermarks[datasetKey] = max(deferredPathBWatermarks[datasetKey] ?? 0, maxVer)
            }
            if result.completed {
                deferredPathBCompleted.insert(datasetKey)
            }
        }

        // 用于复用 physical_mental_detail 中的嵌入式压力记录（同时包含 HRV 与压力）
        var accumulatedPhysicalMentalItems: [[String: Any]] = []
        var physicalMentalFetched = false
        var seenHrvTimestamps = Set<Int64>()
        var allHrvRecords: [WearableQuantityRecord] = []

        func handleHrvChunk(_ hrvRecs: [WearableQuantityRecord]) async -> WearableWriteSummary {
            guard !hrvRecs.isEmpty else {
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            allHrvRecords.append(contentsOf: hrvRecs)
            if bridgeHrvToHealthKit {
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = hrvRecs
                return await flushAndRecord(
                    group: .hrv,
                    chunk: out,
                    recordDatesList: hrvRecs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }
            totalFetchedSoFar += hrvRecs.count
            let dates = hrvRecs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
            recordDates(dates)
            recordNewDates(dates)
            return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
        }

        func runPhysicalMentalIfNeeded(phaseIndex: Int, phaseBase: Double, phaseSpan: Double) async throws {
            guard !physicalMentalFetched else { return }
            physicalMentalFetched = true
            let deferCommit = !bridgeHrvToHealthKit || categories.contains(.mindfulness)
            let res = try await streamVersionedDataset(
                datasetKey: "physical_mental_detail",
                versionPath: "v4/c2s/health/physical/mental/queryPhysicalMentalHealthDetailVersion",
                dataPath: "v5/c2s/health/physical/mental/queryPhysicalMentalHealthDetailData",
                queryFlag: 1,
                phaseIndex: phaseIndex,
                phaseBase: phaseBase,
                phaseSpan: phaseSpan,
                label: "心率变异性与身心明细",
                deferWatermarkCommit: deferCommit
            ) { chunkItems in
                if categories.contains(.mindfulness) {
                    accumulatedPhysicalMentalItems.append(contentsOf: chunkItems)
                }
                guard categories.contains(.heart) else {
                    return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
                }
                let hrvRecs = OppoPayloadParser.parseHrv([], physicalMentalItems: chunkItems, seenTimestamps: &seenHrvTimestamps)
                return await handleHrvChunk(hrvRecs)
            }
            if deferCommit {
                recordDeferredPathB(datasetKey: "physical_mental_detail", result: res)
            }
        }

        var requiredDatasets = Set<String>()
        var phaseCursor = 0

        // 1. 活动与步数（近数日实时明细 + 全量版本明细 + 历史日统计兜底，按北京时间日期去重防双计）
        if categories.contains(.activity) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.formUnion(["steps_detail", "steps_stat"])
            await emitProgress(phaseIndex: pIdx, subProgress: 0.05, title: "正在同步步数与活动")

            var liveStepDays = Set<String>()
            var coveredStepDays = cursorState.coveredStepDays
            do {
                let liveRes = try await fetchDailyPull(
                    path: "v5/c2s/sport/steps/pullStepsDetailData",
                    days: liveDays,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += liveRes.okCount
                if let err = liveRes.lastError { pullLastCloudError = err }
                let parsed = OppoPayloadParser.parseStepsWithDays(liveRes.items, excludingDays: [])
                liveStepDays.formUnion(parsed.coveredDays)
                coveredStepDays.formUnion(parsed.coveredDays)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = parsed.records
                _ = await flushAndRecord(
                    group: .activity,
                    chunk: out,
                    recordDatesList: parsed.records.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            let excludedFromLive = liveStepDays
            try await streamVersionedDataset(
                datasetKey: "steps_detail",
                versionPath: "v3/c2s/sport/steps/queryStepsDetailVersionList",
                dataPath: "v5/c2s/sport/steps/queryStepsDetailData",
                detailField: "modifiedTime",
                phaseIndex: pIdx,
                phaseBase: 0.15,
                phaseSpan: 0.65,
                label: "步数历史明细"
            ) { chunkItems in
                let parsed = OppoPayloadParser.parseStepsWithDays(chunkItems, excludingDays: excludedFromLive)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = parsed.records
                let summary = await flushAndRecord(
                    group: .activity,
                    chunk: out,
                    recordDatesList: parsed.records.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
                if summary.skippedUnauthorizedCount == 0 && summary.failedCount == 0 {
                    coveredStepDays.formUnion(parsed.coveredDays)
                    cursorState.coveredStepDays.formUnion(parsed.coveredDays)
                }
                return summary
            }

            await emitProgress(phaseIndex: pIdx, subProgress: 0.85, title: "正在补齐步数历史日统计")
            do {
                let statSince = effectiveSince(for: "steps_stat")
                let statRes = try await fetchVersionedStats(
                    versionPath: "v2/c2s/sport/steps/queryStepsStatVersionList",
                    dataPath: "v1/c2s/sport/steps/pullStatVersionPageData",
                    sinceMs: statSince,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += statRes.okCount
                if let err = statRes.lastError { pullLastCloudError = err }
                let parsed = OppoPayloadParser.parseStepsWithDays(statRes.items, excludingDays: coveredStepDays)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = parsed.records
                let summary = await flushAndRecord(
                    group: .activity,
                    chunk: out,
                    recordDatesList: parsed.records.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
                if summary.skippedUnauthorizedCount == 0 && summary.failedCount == 0 {
                    if let maxVer = statRes.maxVersion {
                        cursorState.versionWatermarks["steps_stat"] = max(
                            cursorState.versionWatermarks["steps_stat"] ?? 0,
                            maxVer
                        )
                    }
                    cursorState.completedDatasets.insert("steps_stat")
                    stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
                }
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }
        }

        // 2. 心脏、心率、心率变异性（HRV）与心电预警
        if categories.contains(.heart) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.formUnion([
                "heart_rate_detail", "heart_rate_stat", "hrv",
                "physical_mental_detail", "ecg", "heart_rate_warning", "atrial_fibril_warning",
            ])
            await emitProgress(phaseIndex: pIdx, subProgress: 0.04, title: "正在同步心率与静息心率")

            do {
                let liveHr = try await fetchDailyPull(
                    path: "v5/c2s/health/heartRate/pullHeartRateDetailData",
                    days: liveDays,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += liveHr.okCount
                if let err = liveHr.lastError { pullLastCloudError = err }
                let recs = OppoPayloadParser.parseHeartRates(liveHr.items)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                _ = await flushAndRecord(
                    group: .heartRate,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            try await streamVersionedDataset(
                datasetKey: "heart_rate_detail",
                versionPath: "v3/c2s/health/heartRate/queryHeartRateDetailVersionList",
                dataPath: "v5/c2s/health/heartRate/queryHeartRateDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.10,
                phaseSpan: 0.30,
                label: "心率历史明细"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseHeartRates(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                return await flushAndRecord(
                    group: .heartRate,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }

            do {
                let rhrSince = effectiveSince(for: "heart_rate_stat")
                let rhrRes = try await fetchVersionedStats(
                    versionPath: "v3/c2s/health/heartRate/queryHeartRateStatVersionList",
                    dataPath: "v5/c2s/health/heartRate/pullStatVersionPageData",
                    sinceMs: rhrSince,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += rhrRes.okCount
                if let err = rhrRes.lastError { pullLastCloudError = err }
                let recs = OppoPayloadParser.parseRestingHeartRateStats(rhrRes.items)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                let summary = await flushAndRecord(
                    group: .heartRate,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
                if summary.skippedUnauthorizedCount == 0 && summary.failedCount == 0 {
                    if let maxVer = rhrRes.maxVersion {
                        cursorState.versionWatermarks["heart_rate_stat"] = max(
                            cursorState.versionWatermarks["heart_rate_stat"] ?? 0,
                            maxVer
                        )
                    }
                    cursorState.completedDatasets.insert("heart_rate_stat")
                    stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
                }
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            let hrvRes = try await streamVersionedDataset(
                datasetKey: "hrv",
                versionPath: "v2/c2s/health/heartRateVar/queryHeartRateVarDetailVersion",
                dataPath: "v5/c2s/health/heartRateVar/queryHeartRateVarDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.45,
                phaseSpan: 0.20,
                label: "心率变异性（HRV）",
                deferWatermarkCommit: !bridgeHrvToHealthKit
            ) { chunkItems in
                let recs = OppoPayloadParser.parseHrv(chunkItems, physicalMentalItems: [], seenTimestamps: &seenHrvTimestamps)
                return await handleHrvChunk(recs)
            }
            if !bridgeHrvToHealthKit {
                recordDeferredPathB(datasetKey: "hrv", result: hrvRes)
            }

            try await runPhysicalMentalIfNeeded(phaseIndex: pIdx, phaseBase: 0.65, phaseSpan: 0.25)

            // Path B: 心电图与心率/房颤预警
            let ecgRes = try await streamVersionedDataset(
                datasetKey: "ecg",
                versionPath: "v2/c2s/health/cardiogram/queryCardiogramDataVersion",
                dataPath: "v3/c2s/health/cardiogram/queryCardiogramData",
                phaseIndex: pIdx,
                phaseBase: 0.90,
                phaseSpan: 0.04,
                label: "心电图记录",
                deferWatermarkCommit: true
            ) { chunkItems in
                let parsed = OppoPayloadParser.parseEcg(chunkItems)
                supplementOutput.supplementSamples.append(contentsOf: parsed)
                recordNewDates(parsed.map(\.localDate))
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "ecg", result: ecgRes)

            let hrWarnRes = try await streamVersionedDataset(
                datasetKey: "heart_rate_warning",
                versionPath: "v3/c2s/health/heartRate/queryHeartRateWarningDetailVersionList",
                dataPath: "v5/c2s/health/heartRate/queryHeartRateWarningDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.94,
                phaseSpan: 0.03,
                label: "心率预警记录",
                deferWatermarkCommit: true
            ) { chunkItems in
                let parsed = OppoPayloadParser.parseHeartWarnings(hrWarnings: chunkItems, afibWarnings: [])
                supplementOutput.supplementSamples.append(contentsOf: parsed)
                recordNewDates(parsed.map(\.localDate))
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "heart_rate_warning", result: hrWarnRes)

            let afibRes = try await streamVersionedDataset(
                datasetKey: "atrial_fibril_warning",
                versionPath: "v1/c2s/health/atrialFibril/queryAtrialWarningDetailVersion",
                dataPath: "v5/c2s/health/atrialFibril/queryAtrialWarningDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.97,
                phaseSpan: 0.03,
                label: "房颤预警记录",
                deferWatermarkCommit: true
            ) { chunkItems in
                let parsed = OppoPayloadParser.parseHeartWarnings(hrWarnings: [], afibWarnings: chunkItems)
                supplementOutput.supplementSamples.append(contentsOf: parsed)
                recordNewDates(parsed.map(\.localDate))
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "atrial_fibril_warning", result: afibRes)
        }

        // 3. 生命体征（血氧 / 呼吸频率 / 血压 / 血糖）
        if categories.contains(.vitals) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.formUnion(["blood_oxygen_detail", "breath_rate", "blood_pressure", "blood_sugar"])
            await emitProgress(phaseIndex: pIdx, subProgress: 0.05, title: "正在同步血氧与生命体征")

            do {
                let liveSpo2 = try await fetchDailyPull(
                    path: "v5/c2s/health/bloodOxygen/pullBloodOxygenDetailData",
                    days: liveDays,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += liveSpo2.okCount
                if let err = liveSpo2.lastError { pullLastCloudError = err }
                let recs = OppoPayloadParser.parseBloodOxygen(liveSpo2.items)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                _ = await flushAndRecord(
                    group: .vitals,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            try await streamVersionedDataset(
                datasetKey: "blood_oxygen_detail",
                versionPath: "v3/c2s/health/bloodOxygen/queryBloodOxygenDetailVersionList",
                dataPath: "v5/c2s/health/bloodOxygen/queryBloodOxygenDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.15,
                phaseSpan: 0.45,
                label: "血氧历史明细"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseBloodOxygen(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                return await flushAndRecord(
                    group: .vitals,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }

            try await streamVersionedDataset(
                datasetKey: "breath_rate",
                versionPath: "v3/c2s/health/breathRate/queryBreathRateDetailVersion",
                dataPath: "v5/c2s/health/breathRate/queryBreathRateDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.60,
                phaseSpan: 0.15,
                label: "呼吸频率"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseBreathRate(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                return await flushAndRecord(
                    group: .vitals,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }

            try await streamVersionedDataset(
                datasetKey: "blood_pressure",
                versionPath: "v1/c2s/health/bloodPressure/queryBloodPressureDetailVersion",
                dataPath: "v5/c2s/health/bloodPressure/queryBloodPressureDetailData",
                phaseIndex: pIdx,
                phaseBase: 0.75,
                phaseSpan: 0.13,
                label: "血压记录"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseBloodPressure(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.bloodPressureRecords = recs
                return await flushAndRecord(
                    group: .vitals,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.date) }
                )
            }

            try await streamVersionedDataset(
                datasetKey: "blood_sugar",
                versionPath: "v4/c2s/health/glucose/queryGlucoseDetailVersion",
                dataPath: "v5/c2s/health/glucose/queryGlucoseDetail",
                phaseIndex: pIdx,
                phaseBase: 0.88,
                phaseSpan: 0.12,
                label: "血糖记录"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseBloodGlucose(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                return await flushAndRecord(
                    group: .vitals,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }
        }

        // 4. 睡眠阶段、睡眠历史日统计 + 腕温与鼾声/OSA
        if categories.contains(.sleep) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.formUnion([
                "sleep_status", "sleep_day_stat", "sleep_stat",
                "wrist_temperature_stat", "snore_osa_sum", "snore_stat", "sensor_osa",
            ])
            await emitProgress(phaseIndex: pIdx, subProgress: 0.05, title: "正在同步睡眠历史数据")

            // 旧水位对应错误分期。只重读睡眠，不删除已有样本；同一标识用更高版本覆盖。
            if cursorState.oppoSleepStages == nil {
                for key in ["sleep_status", "sleep_day_stat", "sleep_stat"] {
                    cursorState.versionWatermarks.removeValue(forKey: key)
                    cursorState.completedDatasets.remove(key)
                }
            }
            var segments: [OppoPayloadParser.SleepSegment] = []
            let statusResult = try await streamVersionedDataset(
                datasetKey: "sleep_status",
                versionPath: "v3/c2s/health/sleep/querySleepStatusVersionList",
                dataPath: "v5/c2s/health/sleep/querySleepStatusData",
                phaseIndex: pIdx,
                phaseBase: 0.05,
                phaseSpan: 0.35,
                label: "睡眠阶段明细",
                deferWatermarkCommit: true
            ) { chunkItems in
                segments.append(contentsOf: OppoPayloadParser.sleepSegments(chunkItems))
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }

            var accumulatedSleepDayStats: [[String: Any]] = []
            var sleepStatMaxVer: Int64?
            let sleepDayStatRes = try await streamVersionedDataset(
                datasetKey: "sleep_day_stat",
                versionPath: "v3/c2s/health/sleep/querySleepDayStatVersion",
                dataPath: "v5/c2s/health/sleep/querySleepDayStatData",
                queryFlag: 1,
                phaseIndex: pIdx,
                phaseBase: 0.40,
                phaseSpan: 0.25,
                label: "睡眠历史日统计",
                deferWatermarkCommit: true
            ) { chunkItems in
                accumulatedSleepDayStats.append(contentsOf: chunkItems)
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }

            var sleepStatItems: [[String: Any]] = []
            do {
                let statSince = effectiveSince(for: "sleep_stat")
                let statRes = try await fetchVersionedStats(
                    versionPath: "v3/c2s/health/sleep/querySleepStatVersionList",
                    dataPath: "v5/c2s/health/sleep/pullStatVersionPageData",
                    sinceMs: statSince,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += statRes.okCount
                if let err = statRes.lastError { pullLastCloudError = err }
                sleepStatItems = statRes.items
                sleepStatMaxVer = statRes.maxVersion
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            var stageMap = cursorState.oppoSleepStages ?? [:]
            let sleepRecords = OppoPayloadParser.parseSleep(
                segments: segments,
                dayStatItems: accumulatedSleepDayStats + sleepStatItems,
                excludingCoveredDays: cursorState.coveredSleepDays,
                stageMap: &stageMap
            )
            var sleepOutput = WearableSyncOutput.empty(for: descriptor)
            sleepOutput.categoryRecords = sleepRecords
            let localYmd = HealthKitManager.ymdFormatter()
            let sleepSummary = await flushAndRecord(
                group: .sleep,
                chunk: sleepOutput,
                recordDatesList: sleepRecords.map { localYmd.string(from: $0.end) }
            )
            // 有分段但尚未校准出核心分期（深/浅/REM）时暂不推进水位；已校准后允许跳过非四分期码（如独立午睡码）；
            // 首次同步无分段时不固化空映射，待后续出现分段时再拉齐日统计校准。
            let hasCalibratedCoreStages = OppoPayloadParser.hasCalibratedCoreSleepStages(stageMap)
            if !segments.isEmpty && !hasCalibratedCoreStages {
                cursorState.completedDatasets.remove("sleep_status")
            } else if sleepSummary.skippedUnauthorizedCount == 0 && sleepSummary.failedCount == 0 && statusResult.completed {
                if hasCalibratedCoreStages {
                    cursorState.oppoSleepStages = stageMap
                }
                if let maxVer = statusResult.maxVersion { cursorState.versionWatermarks["sleep_status"] = maxVer }
                cursorState.completedDatasets.insert("sleep_status")
                for rec in sleepRecords where rec.syncIdentifier.hasPrefix("oppo:sleep:") {
                    cursorState.coveredSleepDays.insert(localYmd.string(from: rec.end))
                }
                if let maxVer = sleepDayStatRes.maxVersion {
                    cursorState.versionWatermarks["sleep_day_stat"] = max(
                        cursorState.versionWatermarks["sleep_day_stat"] ?? 0,
                        maxVer
                    )
                }
                if sleepDayStatRes.completed {
                    cursorState.completedDatasets.insert("sleep_day_stat")
                }
                if let maxVer = sleepStatMaxVer {
                    cursorState.versionWatermarks["sleep_stat"] = max(
                        cursorState.versionWatermarks["sleep_stat"] ?? 0,
                        maxVer
                    )
                }
                cursorState.completedDatasets.insert("sleep_stat")
                stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
            }

            // 睡眠腕温（按版本分段拉取统计数据，每条记录自带官方基线）
            await emitProgress(phaseIndex: pIdx, subProgress: 0.72, title: "正在同步睡眠腕温与鼾声数据")
            do {
                let wristSince = effectiveSince(for: "wrist_temperature_stat")
                let verRes = try await fetchVersions(
                    path: "v4/c2s/health/wrist/temperature/queryWristTemperatureStatVersion",
                    sinceMs: wristSince,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += verRes.okCount
                if let err = verRes.lastError { pullLastCloudError = err }

                var wristItems: [[String: Any]] = []
                var wristMaxVer: Int64? = verRes.versions.max()
                var wristCompleted = verRes.okCount > 0 && verRes.lastError == nil

                if !verRes.versions.isEmpty {
                    let batchSize = 30
                    var idx = 0
                    while idx < verRes.versions.count {
                        let endIdx = min(idx + batchSize, verRes.versions.count)
                        let batch = verRes.versions[idx..<endIdx]
                        let batchFirst = batch.first!
                        let batchLast = batch.last!
                        var start = max(0, batchFirst - 1)
                        for _ in 0..<10 {
                            if start > batchLast { break }
                            let resp = try await postCloudRaw(
                                path: "v5/c2s/health/wrist/temperature/pullStatVersionPageData",
                                body: [
                                    "startModifiedTimestamp": start,
                                    "endModifiedTimestamp": batchLast,
                                ],
                                token: token,
                                tokenAuthId: tokenAuthId
                            )
                            if OppoPayloadParser.isApiOk(response: resp) {
                                pullOkCount += 1
                            } else if let err = extractCloudError(resp) {
                                pullLastCloudError = err
                                wristCompleted = false
                                break
                            }
                            let page = OppoPayloadParser.extractRecords(from: resp["body"])
                            wristItems.append(contentsOf: page)
                            let bodyDict = resp["body"] as? [String: Any]
                            let hasMore = OppoPayloadParser.boolValue(bodyDict?["hasMore"])
                            if !hasMore || page.isEmpty { break }
                            let pageVersions: [Int64] = page.compactMap { row in
                                if let n = row["modifiedTimestamp"] as? Int64 { return n }
                                if let n = row["modifiedTimestamp"] as? NSNumber { return n.int64Value }
                                if let n = row["modifiedTime"] as? Int64 { return n }
                                if let n = row["modifiedTime"] as? NSNumber { return n.int64Value }
                                return nil
                            }
                            guard let maxPageVer = pageVersions.max(), maxPageVer > start else { break }
                            start = maxPageVer
                        }
                        idx = endIdx
                    }
                }

                if wristItems.isEmpty && wristSince == 0 {
                    let detailVersions = try await fetchVersions(
                        path: "v4/c2s/health/wrist/temperature/queryWristTemperatureDetailVersion",
                        sinceMs: 0,
                        token: token,
                        tokenAuthId: tokenAuthId
                    )
                    pullOkCount += detailVersions.okCount
                    if !detailVersions.versions.isEmpty {
                        let detailBatch = try await fetchVersionBatchConcurrently(
                            dataPath: "v5/c2s/health/wrist/temperature/queryWristTemperatureDetailData",
                            versions: detailVersions.versions,
                            detailField: "modifiedTimestamp",
                            queryFlag: nil,
                            token: token,
                            tokenAuthId: tokenAuthId,
                            maxConcurrency: Self.maxDetailConcurrency
                        )
                        pullOkCount += detailBatch.okCount
                        wristItems = detailBatch.items
                        wristMaxVer = wristMaxVer ?? detailVersions.versions.max()
                    }
                }

                let parsedWrist = OppoPayloadParser.parseWristTemperature(wristItems)
                supplementOutput.supplementDailyMetrics.append(contentsOf: parsedWrist.daily)
                for (date, supp) in parsedWrist.sleepSupplements {
                    supplementOutput.supplementSleepFields[date] = mergeSleepSupplement(
                        supplementOutput.supplementSleepFields[date],
                        supp
                    )
                }
                if !parsedWrist.daily.isEmpty {
                    recordNewDates(parsedWrist.daily.map(\.date))
                }
                recordDeferredPathB(datasetKey: "wrist_temperature_stat", result: (wristMaxVer, wristCompleted))
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            var osaItems: [[String: Any]] = []
            let osaSumRes = try await streamVersionedDataset(
                datasetKey: "snore_osa_sum",
                versionPath: "v3/c2s/health/snore/queryOsaModelSumVersion",
                dataPath: "v5/c2s/health/snore/queryOsaModelSumData",
                phaseIndex: pIdx,
                phaseBase: 0.80,
                phaseSpan: 0.07,
                label: "睡眠呼吸评估",
                deferWatermarkCommit: true
            ) { chunkItems in
                osaItems.append(contentsOf: chunkItems)
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "snore_osa_sum", result: osaSumRes)
            let snoreStatRes = try await streamVersionedDataset(
                datasetKey: "snore_stat",
                versionPath: "v2/c2s/health/snore/querySnoreStatVersion",
                dataPath: "v5/c2s/health/snore/querySnoreStatData",
                phaseIndex: pIdx,
                phaseBase: 0.87,
                phaseSpan: 0.06,
                label: "鼾声统计",
                deferWatermarkCommit: true
            ) { chunkItems in
                osaItems.append(contentsOf: chunkItems)
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "snore_stat", result: snoreStatRes)
            let sensorOsaRes = try await streamVersionedDataset(
                datasetKey: "sensor_osa",
                versionPath: "v3/c2s/health/SensorOSA/querySensorOSADetailVersion",
                dataPath: "v5/c2s/health/SensorOSA/querySensorOSADetailData",
                phaseIndex: pIdx,
                phaseBase: 0.93,
                phaseSpan: 0.07,
                label: "呼吸暂停评估",
                deferWatermarkCommit: true
            ) { chunkItems in
                osaItems.append(contentsOf: chunkItems)
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "sensor_osa", result: sensorOsaRes)
            let parsedOsa = OppoPayloadParser.parseSnoreAndOsa(osaItems)
            supplementOutput.supplementSamples.append(contentsOf: parsedOsa.samples)
            for (date, supp) in parsedOsa.sleepSupplements {
                supplementOutput.supplementSleepFields[date] = mergeSleepSupplement(
                    supplementOutput.supplementSleepFields[date],
                    supp
                )
            }
            recordNewDates(parsedOsa.samples.map(\.localDate) + Array(parsedOsa.sleepSupplements.keys))
        }

        // 5. 身体测量（分页拉取全部体重/体脂/BMI 记录）
        if categories.contains(.body) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.insert("weight")
            await emitProgress(phaseIndex: pIdx, subProgress: 0.2, title: "正在同步体重与体脂历史")

            do {
                let weightRes = try await fetchSignedWeights(ssoid: ssoid, token: token, tokenAuthId: tokenAuthId)
                pullOkCount += weightRes.okCount
                if let err = weightRes.lastError { pullLastCloudError = err }
                let recs = OppoPayloadParser.parseWeight(weightRes.items)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.quantityRecords = recs
                let summary = await flushAndRecord(
                    group: .body,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) },
                    countsAsNewHistory: isFullRun || forceFullHistory
                )
                if summary.skippedUnauthorizedCount == 0 && summary.failedCount == 0 {
                    cursorState.completedDatasets.insert("weight")
                    stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)
                }
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }
        }

        // 6. 运动记录（全量历史版本，不截断）
        if categories.contains(.workouts) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.insert("sport_stat")
            try await streamVersionedDataset(
                datasetKey: "sport_stat",
                versionPath: "v3/c2s/sport/data/querySportStatVersion",
                dataPath: "v3/c2s/sport/data/querySportStatData",
                versionField: "modifiedTime",
                detailField: "modifiedTime",
                phaseIndex: pIdx,
                phaseBase: 0.0,
                phaseSpan: 1.0,
                label: "运动历史记录"
            ) { chunkItems in
                let drafts = OppoPayloadParser.parseWorkouts(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.workoutDrafts = drafts
                return await flushAndRecord(
                    group: .workouts,
                    chunk: out,
                    recordDatesList: drafts.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }
        }

        // 7. 身心状态：压力指数（全量版本明细 + 分页日统计 + 身心明细兜底）
        if categories.contains(.mindfulness) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.formUnion(["stress_detail", "stress_stat", "physical_mental_detail"])

            if !physicalMentalFetched {
                try await runPhysicalMentalIfNeeded(phaseIndex: pIdx, phaseBase: 0.0, phaseSpan: 0.45)
            }

            var stressDetails: [[String: Any]] = []
            let stressDetailRes = try await streamVersionedDataset(
                datasetKey: "stress_detail",
                versionPath: "v2/c2s/health/stress/queryStressDetailVersion",
                dataPath: "v5/c2s/health/stress/queryStressDetailData",
                queryFlag: 1,
                phaseIndex: pIdx,
                phaseBase: 0.45,
                phaseSpan: 0.35,
                label: "压力历史明细",
                deferWatermarkCommit: true
            ) { chunkItems in
                stressDetails.append(contentsOf: chunkItems)
                return WearableWriteSummary(writtenCount: 0, skippedUnauthorizedCount: 0, failedCount: 0)
            }
            recordDeferredPathB(datasetKey: "stress_detail", result: stressDetailRes)

            var stressStats: [[String: Any]] = []
            do {
                let statSince = effectiveSince(for: "stress_stat")
                let statRes = try await fetchVersionedStats(
                    versionPath: "v2/c2s/health/stress/queryStressStatVersion",
                    dataPath: "v5/c2s/health/stress/pullStatVersionPageData",
                    sinceMs: statSince,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                pullOkCount += statRes.okCount
                if let err = statRes.lastError { pullLastCloudError = err }
                stressStats = statRes.items
                recordDeferredPathB(datasetKey: "stress_stat", result: (statRes.maxVersion, true))
            } catch {
                try handleSessionExpiredIfNeeded(error)
            }

            let parsedStress = OppoPayloadParser.parseStress(
                detailItems: stressDetails,
                statItems: stressStats,
                physicalMentalItems: accumulatedPhysicalMentalItems
            )
            supplementOutput.supplementDailyMetrics.append(contentsOf: parsedStress.daily)
            supplementOutput.supplementSamples.append(contentsOf: parsedStress.samples)
            recordNewDates(parsedStress.daily.map(\.date) + parsedStress.samples.map(\.localDate))
        }

        // 8. 生理周期
        if categories.contains(.cycle) {
            let pIdx = phaseCursor
            phaseCursor += 1
            requiredDatasets.insert("physiological_cycle")
            try await streamVersionedDataset(
                datasetKey: "physiological_cycle",
                versionPath: "v4/c2s/health/physiological/queryPhysiologicalCycleVersion",
                dataPath: "v5/c2s/health/physiological/pullPhysiologicalCycleData",
                phaseIndex: pIdx,
                phaseBase: 0.0,
                phaseSpan: 1.0,
                label: "生理周期历史"
            ) { chunkItems in
                let recs = OppoPayloadParser.parseCycle(chunkItems)
                var out = WearableSyncOutput.empty(for: descriptor)
                out.categoryRecords = recs
                return await flushAndRecord(
                    group: .cycle,
                    chunk: out,
                    recordDatesList: recs.map { OppoPayloadParser.beijingYmd(from: $0.start) }
                )
            }
        }

        // 9. 听力与步态：近期跌倒检测事件（无版本列表接口，按近 30 / 7 天查询）
        if categories.contains(.hearingMobility) {
            let pIdx = phaseCursor
            phaseCursor += 1
            await emitProgress(phaseIndex: pIdx, subProgress: 0.3, title: "正在检查跌倒检测事件")
            let tumbleDays = isFullRun ? 30 : min(7, max(1, recentDays))
            var fallItems: [[String: Any]] = []
            for offset in 0..<tumbleDays {
                let ts = dayStartMs(daysAgo: offset)
                do {
                    let resp = try await postCloudRaw(
                        path: "v5/c2s/health/tumble/pullTumbleRecordData",
                        body: ["timestamp": ts],
                        token: token,
                        tokenAuthId: tokenAuthId
                    )
                    if OppoPayloadParser.isApiOk(response: resp) {
                        pullOkCount += 1
                    }
                    fallItems.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
                } catch {
                    try handleSessionExpiredIfNeeded(error)
                }
            }
            supplementOutput.supplementSamples.append(contentsOf: OppoPayloadParser.parseFallEvents(fallItems))
        }

        // 聚合 OPPO HRV (RMSSD) 日统计与夜间均值，始终走 hrv_rmssd 独立口径直传健康透镜，不与 Apple Watch SDNN 混算
        if !allHrvRecords.isEmpty {
            let hrvAgg = OppoPayloadParser.aggregateDailyHrvRmssd(allHrvRecords)
            supplementOutput.supplementDailyMetrics.append(contentsOf: hrvAgg.daily)
            for (day, nightHrv) in hrvAgg.sleepAvgByDate {
                let incoming = WearableSleepSupplement(
                    date: day,
                    wristTempDelta: nil,
                    breathingDisturbances: nil,
                    avgHrv: nightHrv,
                    provider: descriptor.id,
                    sourceName: descriptor.displayName
                )
                supplementOutput.supplementSleepFields[day] = mergeSleepSupplement(
                    supplementOutput.supplementSleepFields[day],
                    incoming
                )
            }
        }

        // 汇总并持久化 Path B 第三方补充指标缓存（支持主引擎 30 天分片回填历史）
        let prevCache = forceFullHistory ? nil : stateStore.loadWearableCachedSupplements(providerId: descriptor.id)
        let baseCache = prevCache ?? WearableCachedSupplements(
            providerId: descriptor.id,
            sourceName: descriptor.displayName,
            dailyMetrics: [],
            sleepFields: [:],
            samples: []
        )
        let mergedCache = baseCache.merging(supplementOutput)
        stateStore.saveWearableCachedSupplements(mergedCache, providerId: descriptor.id)

        // Path B 缓存落盘后，再统一提交延迟的 Path B 数据集水位与完成标记，确保中断续传不丢数
        for (datasetKey, maxVer) in deferredPathBWatermarks {
            cursorState.versionWatermarks[datasetKey] = max(
                cursorState.versionWatermarks[datasetKey] ?? 0,
                maxVer
            )
        }
        cursorState.completedDatasets.formUnion(deferredPathBCompleted)

        let cachedHrvDaily = mergedCache.dailyMetrics.filter { $0.metric == "hrv_rmssd" }
        let cachedNonHrvDaily = mergedCache.dailyMetrics.filter { $0.metric != "hrv_rmssd" }
        let cachedNonHrvSleepDates = mergedCache.sleepFields.values
            .filter { $0.wristTempDelta != nil || $0.breathingDisturbances != nil }
            .map(\.date)

        if !bridgeHrvToHealthKit, groupMap[.hrv] != nil {
            let hrvSampleTotal = cachedHrvDaily.reduce(0) { $0 + max(1, $1.sampleCount) }
            groupMap[.hrv]?.fetchedCount = hrvSampleTotal
            groupMap[.hrv]?.writtenCount = hrvSampleTotal
            groupMap[.hrv]?.addDates(cachedHrvDaily.map(\.date))
        }

        let nonHrvDirectCount = cachedNonHrvDaily.count + cachedNonHrvSleepDates.count + mergedCache.samples.count
        let nonHrvDirectDates = cachedNonHrvDaily.map(\.date) + cachedNonHrvSleepDates + mergedCache.samples.map(\.localDate)
        if groupMap[.supplements] != nil {
            groupMap[.supplements]?.fetchedCount = nonHrvDirectCount
            groupMap[.supplements]?.writtenCount = nonHrvDirectCount
            groupMap[.supplements]?.addDates(nonHrvDirectDates)
        }

        let directDates = supplementOutput.supplementDailyMetrics.map(\.date)
            + Array(supplementOutput.supplementSleepFields.keys)
            + supplementOutput.supplementSamples.map(\.localDate)
        recordDates(directDates)
        recordDates(cachedHrvDaily.map(\.date))
        recordDates(nonHrvDirectDates)

        let orderedGroups: [WearableMetricGroupSummary] = WearableMetricGroupId.allCases.compactMap { gid in
            groupMap[gid]?.toSummary()
        }
        let totalUnauthorized = orderedGroups.reduce(0) { $0 + $1.unauthorizedCount }
        let totalDirectCount = orderedGroups
            .filter { $0.destination == "direct" }
            .reduce(0) { $0 + $1.writtenCount }

        if totalFetchedSoFar == 0 && supplementOutput.pathBCount == 0 && pullOkCount == 0 && pullLastCloudError != nil {
            throw WearableProviderError.authFailed("OPPO 健康云暂未返回数据，请确认已在 OPPO 健康 App 开启健康云同步后重试")
        }

        let now = Date()
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        cursorState.historyComplete = requiredDatasets.isSubset(of: cursorState.completedDatasets) && totalUnauthorized == 0
        if cursorState.historyComplete && cursorState.lastFullSyncCompletedAtMs == nil {
            cursorState.lastFullSyncCompletedAtMs = nowMs
        }
        stateStore.saveWearableCursorState(cursorState, providerId: descriptor.id)

        let runReport = WearableSyncReport(
            providerId: descriptor.id,
            sourceName: descriptor.displayName,
            syncedAtMs: nowMs,
            historyComplete: cursorState.historyComplete,
            earliestDate: earliestYmdInRun,
            latestDate: latestYmdInRun,
            totalWrittenToHealthKit: totalWrittenSoFar,
            totalDirectSupplements: totalDirectCount,
            totalUnauthorizedSkipped: totalUnauthorized,
            lastRunWrittenCount: totalWrittenSoFar,
            lastRunSupplementCount: supplementOutput.pathBCount,
            groups: orderedGroups
        )
        let previousReport = forceFullHistory ? nil : stateStore.loadWearableSyncReport(providerId: descriptor.id)
        let finalReport = WearableSyncReport.merging(
            previous: previousReport,
            currentRun: runReport,
            resetHistory: forceFullHistory || !hadCompletedAnyDatasetBefore
        )
        stateStore.saveWearableSyncReport(finalReport, providerId: descriptor.id)

        session.lastSyncAtMs = nowMs
        session.status = .connected
        try? store.saveSession(session)
        lastAutoPullAt = now

        await onProgress(WearableSyncProgress(
            providerId: descriptor.id,
            sourceName: descriptor.displayName,
            phaseTitle: "OPPO 健康同步完成",
            fractionCompleted: 1.0,
            fetchedSoFar: totalFetchedSoFar,
            writtenSoFar: totalWrittenSoFar
        ))

        let earliestDateObj: Date? = earliestNewlySyncedYmd.flatMap { ymd in
            OppoPayloadParser.parseYmdStartMs(ymd).map { Date(timeIntervalSince1970: Double($0) / 1000.0) }
        }
        return WearablePullSessionResult(
            supplementOutput: supplementOutput,
            report: finalReport,
            earliestSyncedDate: earliestDateObj
        )
    }

    // MARK: - Cloud Transport Helpers

    private func fetchDailyPull(
        path: String,
        days: Int,
        token: String,
        tokenAuthId: String
    ) async throws -> (items: [[String: Any]], okCount: Int, lastError: (Int, String)?) {
        var all: [[String: Any]] = []
        var okCount = 0
        var lastError: (Int, String)?
        for offset in 0..<days {
            let startMs = dayStartMs(daysAgo: offset)
            let endMs = startMs + 86_400_000 - 1
            let resp = try await postCloudRaw(
                path: path,
                body: ["startTimestamp": startMs, "endTimestamp": endMs],
                token: token,
                tokenAuthId: tokenAuthId
            )
            if OppoPayloadParser.isApiOk(response: resp) {
                okCount += 1
            } else if let err = extractCloudError(resp) {
                lastError = err
            }
            all.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
        }
        return (all, okCount, lastError)
    }

    private func fetchVersionBatchConcurrently(
        dataPath: String,
        versions: [Int64],
        detailField: String,
        queryFlag: Int?,
        token: String,
        tokenAuthId: String,
        maxConcurrency: Int
    ) async throws -> (items: [[String: Any]], okCount: Int, lastError: (Int, String)?) {
        guard !versions.isEmpty else { return ([], 0, nil) }
        try Task.checkCancellation()
        guard let url = URL(string: OppoHealthSigner.host + dataPath) else {
            throw WearableProviderError.networkUnavailable
        }

        let requests: [(Int, URLRequest)] = versions.enumerated().compactMap { idx, ver in
            var body: [String: Any] = [detailField: ver]
            if let queryFlag { body["queryFlag"] = queryFlag }
            guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []),
                  let bodyStr = String(data: bodyData, encoding: .utf8) else {
                return nil
            }
            let headers = OppoHealthSigner.buildSignedHeaders(
                token: token,
                tokenAuthId: tokenAuthId,
                body: bodyStr
            )
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.httpBody = bodyData
            for (k, v) in headers {
                req.setValue(v, forHTTPHeaderField: k)
            }
            return (idx, req)
        }

        var packetsByIndex: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data).self) { group in
            var nextIdx = 0
            let limit = max(1, min(maxConcurrency, requests.count))

            func enqueueNext() {
                guard nextIdx < requests.count else { return }
                let (orderIndex, request) = requests[nextIdx]
                nextIdx += 1
                let sessionRef = self.urlSession
                group.addTask {
                    let (data, _) = try await sessionRef.data(for: request)
                    return (orderIndex, data)
                }
            }

            for _ in 0..<limit {
                enqueueNext()
            }

            while let (orderIndex, data) = try await group.next() {
                packetsByIndex[orderIndex] = data
                enqueueNext()
            }
        }

        var items: [[String: Any]] = []
        var okCount = 0
        var lastError: (Int, String)?
        for idx in 0..<requests.count {
            guard let data = packetsByIndex[idx],
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                continue
            }
            if OppoPayloadParser.isTokenExpired(response: json) {
                throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
            }
            if OppoPayloadParser.isApiOk(response: json) {
                okCount += 1
            } else if let err = extractCloudError(json) {
                lastError = err
            }
            items.append(contentsOf: OppoPayloadParser.extractRecords(from: json["body"]))
        }
        return (items, okCount, lastError)
    }

    private func fetchVersionedStats(
        versionPath: String,
        dataPath: String,
        sinceMs: Int64,
        includeQueryFlag: Bool = true,
        token: String,
        tokenAuthId: String
    ) async throws -> (items: [[String: Any]], maxVersion: Int64?, okCount: Int, lastError: (Int, String)?) {
        let verRes = try await fetchVersions(
            path: versionPath,
            sinceMs: sinceMs,
            token: token,
            tokenAuthId: tokenAuthId
        )
        var okCount = verRes.okCount
        var lastError = verRes.lastError
        guard let minVer = verRes.versions.min(), let maxVer = verRes.versions.max() else {
            return ([], nil, okCount, lastError)
        }

        var allItems: [[String: Any]] = []
        var start = minVer
        let end = maxVer
        var zeroCursor = false

        for _ in 0..<50 {
            if !zeroCursor && start > end { break }
            var body: [String: Any] = [
                "startModifiedTimestamp": start,
                "endModifiedTimestamp": zeroCursor ? 0 : end,
            ]
            if includeQueryFlag {
                body["queryFlag"] = 0
            }
            let resp = try await postCloudRaw(
                path: dataPath,
                body: body,
                token: token,
                tokenAuthId: tokenAuthId
            )
            let isOk = OppoPayloadParser.isApiOk(response: resp)
            if isOk {
                okCount += 1
            } else if let err = extractCloudError(resp) {
                lastError = err
            }

            let page = OppoPayloadParser.extractRecords(from: resp["body"])
            if (!isOk || page.isEmpty) && !zeroCursor && allItems.isEmpty {
                // 部分统计接口仅接受 0/0 游标（与 cloud_mcp.py 对齐）
                zeroCursor = true
                start = 0
                continue
            }
            allItems.append(contentsOf: page)

            let bodyDict = resp["body"] as? [String: Any]
            let hasMore = OppoPayloadParser.boolValue(bodyDict?["hasMore"])
            if !hasMore || page.isEmpty { break }

            let pageVersions: [Int64] = page.compactMap { row in
                if let n = row["modifiedTimestamp"] as? Int64 { return n }
                if let n = row["modifiedTimestamp"] as? NSNumber { return n.int64Value }
                if let n = row["modifiedTime"] as? Int64 { return n }
                if let n = row["modifiedTime"] as? NSNumber { return n.int64Value }
                return nil
            }
            guard let maxPageVer = pageVersions.max(), maxPageVer + 1 > start else { break }
            start = maxPageVer + 1
        }

        return (allItems, maxVer, okCount, lastError)
    }

    private func fetchSignedWeights(
        ssoid: String,
        token: String,
        tokenAuthId: String
    ) async throws -> (items: [[String: Any]], okCount: Int, lastError: (Int, String)?) {
        var allItems: [[String: Any]] = []
        var seenTs = Set<Int64>()
        var cursor: Int64 = 0
        var okCount = 0
        var lastError: (Int, String)?

        for _ in 0..<20 {
            let resp = try await postCloudRaw(
                path: "v1/c2s/health/weight/querySignedWeight",
                body: [
                    "userTagId": ssoid,
                    "pageSize": 200,
                    "modifiedTime": cursor,
                    "order": 1,
                ],
                token: token,
                tokenAuthId: tokenAuthId
            )
            if OppoPayloadParser.isApiOk(response: resp) {
                okCount += 1
            } else if let err = extractCloudError(resp) {
                lastError = err
            }
            let page = OppoPayloadParser.extractRecords(from: resp["body"])
            if page.isEmpty { break }

            var addedAny = false
            var pageMaxModified: Int64 = cursor
            for row in page {
                let ts = OppoPayloadParser.normalizeEpochMs(
                    row["measurementTime"] ?? row["dataCreatedTimestamp"] ?? row["modifiedTime"] ?? row["timestamp"]
                ) ?? 0
                if ts > 0 && !seenTs.contains(ts) {
                    seenTs.insert(ts)
                    allItems.append(row)
                    addedAny = true
                }
                if let mod = (row["modifiedTime"] as? NSNumber)?.int64Value ?? (row["modifiedTimestamp"] as? NSNumber)?.int64Value,
                   mod > pageMaxModified {
                    pageMaxModified = mod
                }
            }
            if page.count < 200 || !addedAny || pageMaxModified <= cursor {
                break
            }
            cursor = pageMaxModified
        }
        return (allItems, okCount, lastError)
    }

    private func fetchVersions(
        path: String,
        sinceMs: Int64,
        field: String = "modifiedTimestamp",
        token: String,
        tokenAuthId: String
    ) async throws -> (versions: [Int64], okCount: Int, lastError: (Int, String)?) {
        var values: [Int64] = []
        var cursor = max(0, sinceMs)
        var okCount = 0
        var lastError: (Int, String)?

        for _ in 0..<100 {
            let resp = try await postCloudRaw(
                path: path,
                body: [field: cursor, "queryFlag": 0],
                token: token,
                tokenAuthId: tokenAuthId
            )
            if OppoPayloadParser.isApiOk(response: resp) {
                okCount += 1
            } else if let err = extractCloudError(resp) {
                lastError = err
            }
            let page = OppoPayloadParser.extractVersionValues(from: resp["body"])
            if page.isEmpty { break }
            values.append(contentsOf: page)
            let maxVal = page.max() ?? cursor
            let bodyDict = resp["body"] as? [String: Any]
            let hasMore = OppoPayloadParser.boolValue(bodyDict?["hasMore"])
            if maxVal <= cursor || !hasMore { break }
            cursor = maxVal
        }
        let filtered = Array(Set(values)).filter { sinceMs <= 0 ? $0 > 0 : $0 > sinceMs }.sorted()
        return (filtered, okCount, lastError)
    }

    private func postCloudRaw(
        path: String,
        body: [String: Any],
        token: String,
        tokenAuthId: String
    ) async throws -> [String: Any] {
        guard let url = URL(string: OppoHealthSigner.host + path),
              let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            throw WearableProviderError.networkUnavailable
        }
        let headers = OppoHealthSigner.buildSignedHeaders(
            token: token,
            tokenAuthId: tokenAuthId,
            body: bodyStr
        )
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = bodyData
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let data: Data
        do {
            (data, _) = try await urlSession.data(for: req)
        } catch {
            if Self.isCancellation(error) {
                throw CancellationError()
            }
            throw WearableProviderError.networkUnavailable
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        if OppoPayloadParser.isTokenExpired(response: json) {
            throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
        }
        return json
    }

    private func extractCloudError(_ resp: [String: Any]) -> (Int, String)? {
        guard !OppoPayloadParser.isApiOk(response: resp) else { return nil }
        let code = (resp["errorCode"] as? NSNumber)?.intValue ?? -1
        let msg = (resp["message"] as? String) ?? (resp["errorMsg"] as? String) ?? ""
        return (code, msg)
    }

    private func dayStartMs(daysAgo: Int) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let todayStart = cal.startOfDay(for: Date())
        let target = cal.date(byAdding: .day, value: -daysAgo, to: todayStart) ?? todayStart
        return Int64(target.timeIntervalSince1970 * 1000)
    }

    struct DebugDatasetSummary: Identifiable, Sendable {
        let id: String
        let title: String
        let versionCount: Int
        let sampleCount: Int
        let keys: [String]
        let errorNote: String?
    }

    struct DebugSampleDump: Sendable {
        let jsonText: String
        let fileURL: URL
        let summaries: [DebugDatasetSummary]
    }

    /// 开发调试：按需拉取 OPPO 云端关键指标的最新 1–2 条原始脱敏样例与字段键名，导出为 JSON 文件。
    func exportDebugSampleDump(onProgress: (@Sendable (String) -> Void)? = nil) async throws -> DebugSampleDump {
        guard var session = store.loadSession(),
              !session.token.isEmpty,
              !session.tokenAuthId.isEmpty else {
            throw WearableProviderError.notConnected
        }
        let token = session.token
        let tokenAuthId = session.tokenAuthId

        var payloadDatasets: [String: Any] = [:]
        var summaries: [DebugDatasetSummary] = []

        func recordDataset(
            key: String,
            title: String,
            versionCount: Int,
            items: [[String: Any]],
            rawBody: Any?,
            error: (Int, String)?
        ) {
            let sliced = Array(items.prefix(2))
            let keys = OppoPayloadParser.collectDebugKeys(from: sliced)
            var entry: [String: Any] = [
                "title": title,
                "versionCount": versionCount,
                "sampleCount": items.count,
                "keys": keys,
                "samples": sliced.map { OppoPayloadParser.sanitizeDebugValue($0) },
            ]
            if sliced.isEmpty, let rawBody {
                entry["rawBody"] = OppoPayloadParser.sanitizeDebugValue(rawBody)
            }
            var errorNote: String?
            if let error {
                let msg = error.1.isEmpty ? "code=\(error.0)" : "code=\(error.0) \(error.1)"
                entry["error"] = msg
                errorNote = msg
            }
            payloadDatasets[key] = entry
            summaries.append(DebugDatasetSummary(
                id: key,
                title: title,
                versionCount: versionCount,
                sampleCount: items.count,
                keys: keys,
                errorNote: errorNote
            ))
        }

        // 1. 腕温统计（优先最新窗口，空则回退 0/0 游标）
        onProgress?("正在抓取腕温统计…")
        do {
            let verRes = try await fetchVersions(
                path: "v4/c2s/health/wrist/temperature/queryWristTemperatureStatVersion",
                sinceMs: 0,
                token: token,
                tokenAuthId: tokenAuthId
            )
            var items: [[String: Any]] = []
            var rawBody: Any?
            var lastErr = verRes.lastError
            if let maxVer = verRes.versions.max() {
                let minRecent = verRes.versions.suffix(2).first ?? maxVer
                var resp = try await postCloudRaw(
                    path: "v5/c2s/health/wrist/temperature/pullStatVersionPageData",
                    body: ["startModifiedTimestamp": minRecent, "endModifiedTimestamp": maxVer],
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                rawBody = resp["body"]
                if OppoPayloadParser.isApiOk(response: resp) {
                    items = OppoPayloadParser.extractRecords(from: resp["body"])
                } else {
                    lastErr = extractCloudError(resp)
                }
                if items.isEmpty {
                    resp = try await postCloudRaw(
                        path: "v5/c2s/health/wrist/temperature/pullStatVersionPageData",
                        body: ["startModifiedTimestamp": 0, "endModifiedTimestamp": 0],
                        token: token,
                        tokenAuthId: tokenAuthId
                    )
                    rawBody = resp["body"]
                    if OppoPayloadParser.isApiOk(response: resp) {
                        items = OppoPayloadParser.extractRecords(from: resp["body"])
                    } else {
                        lastErr = extractCloudError(resp)
                    }
                }
            }
            recordDataset(
                key: "wrist_temperature_stat",
                title: "腕温统计",
                versionCount: verRes.versions.count,
                items: items,
                rawBody: rawBody,
                error: lastErr
            )
        } catch {
            if let wErr = error as? WearableProviderError, case .sessionExpired = wErr {
                session.status = .expired
                try? store.saveSession(session)
                throw wErr
            }
            recordDataset(key: "wrist_temperature_stat", title: "腕温统计", versionCount: 0, items: [], rawBody: nil, error: (-1, error.localizedDescription))
        }

        // 2. 其他版本化详情数据集（仅拉最新 2 个版本）
        let detailSpecs: [(key: String, title: String, verPath: String, dataPath: String, queryFlag: Int?)] = [
            ("wrist_temperature_detail", "腕温明细", "v4/c2s/health/wrist/temperature/queryWristTemperatureDetailVersion", "v5/c2s/health/wrist/temperature/queryWristTemperatureDetailData", nil),
            ("ecg", "心电图 ECG", "v2/c2s/health/cardiogram/queryCardiogramDataVersion", "v3/c2s/health/cardiogram/queryCardiogramData", nil),
            ("sleep_status", "睡眠阶段明细", "v3/c2s/health/sleep/querySleepStatusVersionList", "v5/c2s/health/sleep/querySleepStatusData", nil),
            ("sleep_day_stat", "睡眠日统计", "v3/c2s/health/sleep/querySleepDayStatVersion", "v5/c2s/health/sleep/querySleepDayStatData", 1),
            ("snore_osa_sum", "鼾声 OSA 汇总", "v3/c2s/health/snore/queryOsaModelSumVersion", "v5/c2s/health/snore/queryOsaModelSumData", nil),
            ("snore_stat", "鼾声统计", "v5/c2s/health/snore/querySnoreStatVersion", "v5/c2s/health/snore/querySnoreStatData", nil),
            ("heart_rate_warning", "心率预警", "v3/c2s/health/heartRate/queryHeartRateWarningDetailVersionList", "v5/c2s/health/heartRate/queryHeartRateWarningDetailData", nil),
            ("atrial_fibril_warning", "房颤预警", "v1/c2s/health/atrialFibril/queryAtrialWarningDetailVersion", "v5/c2s/health/atrialFibril/queryAtrialWarningDetailData", nil),
            ("physical_mental_detail", "身心/压力/HRV 明细", "v4/c2s/health/physical/mental/queryPhysicalMentalHealthDetailVersion", "v5/c2s/health/physical/mental/queryPhysicalMentalHealthDetailData", 1),
        ]

        for spec in detailSpecs {
            try Task.checkCancellation()
            onProgress?("正在抓取\(spec.title)…")
            do {
                let verRes = try await fetchVersions(
                    path: spec.verPath,
                    sinceMs: 0,
                    token: token,
                    tokenAuthId: tokenAuthId
                )
                let recentVersions = Array(verRes.versions.suffix(2))
                var items: [[String: Any]] = []
                var rawBody: Any?
                var lastErr = verRes.lastError
                for ver in recentVersions.reversed() {
                    var reqBody: [String: Any] = ["modifiedTimestamp": ver]
                    if let qf = spec.queryFlag { reqBody["queryFlag"] = qf }
                    let resp = try await postCloudRaw(
                        path: spec.dataPath,
                        body: reqBody,
                        token: token,
                        tokenAuthId: tokenAuthId
                    )
                    if rawBody == nil { rawBody = resp["body"] }
                    if OppoPayloadParser.isApiOk(response: resp) {
                        items.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
                    } else {
                        lastErr = extractCloudError(resp)
                    }
                }
                recordDataset(
                    key: spec.key,
                    title: spec.title,
                    versionCount: verRes.versions.count,
                    items: items,
                    rawBody: rawBody,
                    error: lastErr
                )
            } catch {
                if let wErr = error as? WearableProviderError, case .sessionExpired = wErr {
                    session.status = .expired
                    try? store.saveSession(session)
                    throw wErr
                }
                recordDataset(key: spec.key, title: spec.title, versionCount: 0, items: [], rawBody: nil, error: (-1, error.localizedDescription))
            }
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let root: [String: Any] = [
            "generatedAt": iso.string(from: Date()),
            "provider": descriptor.id,
            "note": "仅用于字段键名与单位调试，敏感标识已自动脱敏。",
            "datasets": payloadDatasets,
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        let jsonText = String(data: data, encoding: .utf8) ?? "{}"

        let stampFmt = DateFormatter()
        stampFmt.dateFormat = "yyyyMMdd-HHmmss"
        stampFmt.locale = Locale(identifier: "en_US_POSIX")
        let fileName = "oppo-debug-sample-\(stampFmt.string(from: Date())).json"
        let fileURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
        try data.write(to: fileURL, options: .atomic)

        return DebugSampleDump(jsonText: jsonText, fileURL: fileURL, summaries: summaries)
    }

    private func mergeSleepSupplement(
        _ existing: WearableSleepSupplement?,
        _ incoming: WearableSleepSupplement
    ) -> WearableSleepSupplement {
        guard let existing else { return incoming }
        return WearableSleepSupplement(
            date: existing.date,
            wristTempDelta: existing.wristTempDelta ?? incoming.wristTempDelta,
            breathingDisturbances: existing.breathingDisturbances ?? incoming.breathingDisturbances,
            avgHrv: existing.avgHrv ?? incoming.avgHrv,
            provider: existing.provider,
            sourceName: existing.sourceName
        )
    }
}
