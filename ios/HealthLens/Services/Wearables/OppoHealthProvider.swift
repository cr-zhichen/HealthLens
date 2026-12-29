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
        for item in items {
            let startMs = normalizeEpochMs(item["startTimestamp"] ?? item["startTime"] ?? item["dataCreatedTimestamp"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard startMs > 0 else { continue }
            let defaultSpan: Int64 = item["date"] != nil && item["startTimestamp"] == nil ? 86_399_000 : 60_000
            let rawEnd = normalizeEpochMs(item["endTimestamp"] ?? item["endTime"])
            let endMs = max(startMs + 60_000, rawEnd ?? (startMs + defaultSpan))

            let key = BucketKey(startMs: startMs, endMs: endMs)
            var acc = buckets[key] ?? BucketAccum()
            if let steps = doubleValue(item["steps"] ?? item["stepCount"] ?? item["step"] ?? item["totalSteps"]), steps > 0 {
                acc.steps += steps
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
        return out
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
        var out: [WearableQuantityRecord] = []
        var seen = Set<Int64>()
        let unit = HKUnit.secondUnit(with: .milli)

        for item in items {
            let tsMs = normalizeEpochMs(item["measurementTime"] ?? item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["timestamp"]) ?? 0
            guard tsMs > 0, !seen.contains(tsMs) else { continue }
            guard let val = doubleValue(item["heartRateVarValue"] ?? item["hrv"] ?? item["sdnn"] ?? item["value"]),
                  val > 0, val < 500 else { continue }
            seen.insert(tsMs)
            let date = Date(timeIntervalSince1970: Double(tsMs) / 1000.0)
            out.append(WearableQuantityRecord(
                syncIdentifier: "oppo:hrv:\(tsMs)",
                identifier: .heartRateVariabilitySDNN,
                value: (val * 10).rounded() / 10,
                unit: unit,
                start: date
            ))
        }

        // 部分 OPPO 手表将 HRV 嵌入 physical_mental_detail.dataList[].hrv 中
        for outer in physicalMentalItems {
            let baseMs = normalizeEpochMs(outer["startTimestamp"] ?? outer["modifiedTimestamp"]) ?? 0
            guard baseMs > 0, let dataList = outer["dataList"] as? [[String: Any]] else { continue }
            for point in dataList {
                guard let val = doubleValue(point["hrv"]), val > 0, val < 500 else { continue }
                let offsetSec = int64Value(point["startTimeOffset"]) ?? 0
                let tsMs = baseMs + offsetSec * 1000
                guard !seen.contains(tsMs) else { continue }
                seen.insert(tsMs)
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

    static func parseSleep(
        statusItems: [[String: Any]],
        dayStatItems: [[String: Any]]
    ) -> [WearableCategoryRecord] {
        var out: [WearableCategoryRecord] = []
        var coveredDays = Set<String>()
        let fmt = ymdFormatter()

        // 优先解析精细睡眠阶段明细
        for item in statusItems {
            let stages = (item["sleepStatusList"] as? [[String: Any]])
                ?? (item["detailList"] as? [[String: Any]])
                ?? (item["dataList"] as? [[String: Any]])
                ?? (item["recordList"] as? [[String: Any]])
                ?? [item]
            for seg in stages {
                let startMs = normalizeEpochMs(seg["startTimestamp"] ?? seg["startTime"] ?? seg["bedTime"] ?? seg["fallAsleepTime"]) ?? 0
                let endMs = normalizeEpochMs(seg["endTimestamp"] ?? seg["endTime"] ?? seg["wakeTime"] ?? seg["wakeUpTime"]) ?? 0
                guard startMs > 0, endMs > startMs else { continue }
                let rawState = intValue(seg["sleepStatus"] ?? seg["sleepState"] ?? seg["status"] ?? seg["type"]) ?? 2
                let hkStage = mapOppoSleepStage(rawState)
                let start = Date(timeIntervalSince1970: Double(startMs) / 1000.0)
                let end = Date(timeIntervalSince1970: Double(endMs) / 1000.0)
                coveredDays.insert(fmt.string(from: end))
                out.append(WearableCategoryRecord(
                    syncIdentifier: "oppo:sleep:\(startMs):\(endMs):\(rawState)",
                    identifier: .sleepAnalysis,
                    value: hkStage.rawValue,
                    start: start,
                    end: end
                ))
            }
        }

        // 无阶段明细的天，回退使用每日睡眠统计（同日按最大总睡眠时长去重）构造连续阶段分段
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
            let totalMin = rawTotal > 1440 ? (rawTotal / 60) : rawTotal
            guard totalMin > 0 else { continue }

            let explicitBed = normalizeEpochMs(
                stat["bedTime"] ?? stat["fallAsleepTime"] ?? stat["sleepStartTime"]
                    ?? stat["goToBedTime"] ?? stat["inBedTime"] ?? stat["startTimestamp"]
            )
            let explicitWake = normalizeEpochMs(
                stat["wakeTime"] ?? stat["wakeUpTime"] ?? stat["sleepEndTime"]
                    ?? stat["outBedTime"] ?? stat["endTimestamp"]
            )
            let dateStartMs = parseYmdStartMs(stat["date"])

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
            if coveredDays.contains(dayKey) { continue }

            func normMin(_ raw: Int?) -> Int {
                guard let v = raw, v > 0 else { return 0 }
                return v > 1440 ? (v / 60) : v
            }
            let deepMin = normMin(intValue(stat["totalDeepSleepTime"] ?? stat["deepSleepTime"]))
            let remMin = normMin(intValue(stat["totalREMSleepTime"] ?? stat["remSleepTime"]))
            let awakeMin = normMin(intValue(stat["totalAwakeTime"] ?? stat["awakeTime"]))
            let lightRaw = normMin(intValue(stat["totalLightSleepTime"] ?? stat["lightSleepTime"]))
            let coreMin = lightRaw > 0 ? lightRaw : max(0, totalMin - deepMin - remMin)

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

        for dayKey in bestByDay.keys.sorted() {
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

    static func parseStress(
        detailItems: [[String: Any]],
        statItems: [[String: Any]],
        physicalMentalItems: [[String: Any]] = []
    ) -> (daily: [DailyMetricPayload], samples: [HealthSamplePayload]) {
        let fmt = ymdFormatter()
        var readingsByDay: [String: [(tsMs: Int64, score: Double)]] = [:]

        for item in detailItems {
            let tsMs = normalizeEpochMs(item["dataCreatedTimestamp"] ?? item["startTimestamp"] ?? item["measurementTime"]) ?? 0
            guard tsMs > 0 else { continue }
            guard let val = doubleValue(item["stressValue"] ?? item["stress"] ?? item["value"]),
                  val >= 1, val <= 100 else { continue }
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
            readingsByDay[day, default: []].append((tsMs, val))
        }

        for outer in physicalMentalItems {
            let baseMs = normalizeEpochMs(outer["startTimestamp"] ?? outer["modifiedTimestamp"]) ?? 0
            guard baseMs > 0, let dataList = outer["dataList"] as? [[String: Any]] else { continue }
            for point in dataList {
                guard let val = doubleValue(point["stress"]), val >= 1, val <= 100 else { continue }
                let offsetSec = int64Value(point["startTimeOffset"]) ?? 0
                let tsMs = baseMs + offsetSec * 1000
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

    static func parseWristTemperature(_ items: [[String: Any]]) -> (daily: [DailyMetricPayload], sleepSupplements: [String: WearableSleepSupplement]) {
        let fmt = ymdFormatter()
        var rawEntries: [(day: String, val: Double)] = []
        for item in items {
            let tsMs = normalizeEpochMs(item["startTimestamp"] ?? item["statTime"] ?? item["dataCreatedTimestamp"] ?? item["modifiedTimestamp"])
                ?? parseYmdStartMs(item["date"])
                ?? 0
            guard tsMs > 0 else { continue }
            guard let raw = doubleValue(
                item["wristTemperatureValue"] ?? item["temperatureValue"] ?? item["temperatureDelta"]
                    ?? item["tempDelta"] ?? item["avgWristTemperature"] ?? item["avgTemperature"]
                    ?? item["wristTemperature"] ?? item["temperature"] ?? item["value"]
            ) else { continue }
            let day = fmt.string(from: Date(timeIntervalSince1970: Double(tsMs) / 1000.0))
            rawEntries.append((day, raw))
        }
        guard !rawEntries.isEmpty else { return ([], [:]) }

        // 若源数据为绝对腕温（> 20°C），减去窗口个人均值得到相对温差；若已是相对温差（-5 ~ +5°C）则直接使用
        let absoluteVals = rawEntries.map(\.val).filter { $0 > 20.0 }
        let baselineMean = absoluteVals.isEmpty ? nil : (absoluteVals.reduce(0, +) / Double(absoluteVals.count))

        var daily: [DailyMetricPayload] = []
        var supps: [String: WearableSleepSupplement] = [:]
        var seenDays = Set<String>()
        for entry in rawEntries.reversed() {
            guard !seenDays.contains(entry.day) else { continue }
            seenDays.insert(entry.day)
            let delta: Double
            if entry.val > 20.0, let mean = baselineMean {
                delta = ((entry.val - mean) * 100).rounded() / 100
            } else if entry.val >= -5.0 && entry.val <= 5.0 {
                delta = (entry.val * 100).rounded() / 100
            } else {
                continue
            }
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
            let tsMs = int64Value(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["modifiedTimestamp"]) ?? 0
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
            let tsMs = int64Value(item["measurementTime"] ?? item["startTimestamp"] ?? item["dataCreatedTimestamp"]) ?? 0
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
            let tsMs = int64Value(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["timestamp"]) ?? 0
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
            let tsMs = int64Value(item["startTimestamp"] ?? item["dataCreatedTimestamp"] ?? item["timestamp"]) ?? 0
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
            let tsMs = int64Value(item["tumbleTime"] ?? item["startTimestamp"] ?? item["timestamp"]) ?? 0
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

    private static func mapOppoSleepStage(_ code: Int) -> HKCategoryValueSleepAnalysis {
        switch code {
        case 1: return .asleepDeep
        case 2: return .asleepCore
        case 3: return .asleepREM
        case 4, 0: return .awake
        default: return .asleepUnspecified
        }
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
final class OppoHealthProvider: WearableCloudProvider {
    let descriptor: WearableProviderDescriptor = .oppo
    private let store: OppoKeychainSessionStore
    private let urlSession: URLSession
    private var lastAutoPullAt: Date?
    private var cachedSupplements: WearableSyncOutput?
    private var pullSuccessfulResponses = 0
    private var pullLastCloudError: (code: Int, message: String)?

    init(store: OppoKeychainSessionStore = OppoKeychainSessionStore()) {
        self.store = store
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        self.urlSession = URLSession(configuration: config)
    }

    var connectionState: WearableConnectionState {
        store.loadSession()?.status ?? .disconnected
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

    func disconnect() {
        store.clearSession()
        lastAutoPullAt = nil
        cachedSupplements = nil
    }

    /// 执行可选云端接口拉取：忽略单接口瞬态异常，但绝不吞掉 sessionExpired（10101）。
    private func pullOptional<T>(
        fallback: T,
        _ work: () async throws -> T
    ) async throws -> T {
        do {
            return try await work()
        } catch let err as WearableProviderError {
            if case .sessionExpired = err {
                throw err
            }
            return fallback
        } catch {
            return fallback
        }
    }

    func pullData(
        categories: Set<HealthCategory>,
        days: Int,
        force: Bool
    ) async throws -> WearableSyncOutput {
        guard var session = store.loadSession() else {
            throw WearableProviderError.notConnected
        }
        if session.status == .expired {
            throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
        }
        if !force, let last = lastAutoPullAt, Date().timeIntervalSince(last) < 10 * 60 {
            if let cached = cachedSupplements {
                var replay = WearableSyncOutput.empty(for: descriptor)
                replay.supplementDailyMetrics = cached.supplementDailyMetrics
                replay.supplementSleepFields = cached.supplementSleepFields
                replay.supplementSamples = cached.supplementSamples
                return replay
            }
            return .empty(for: descriptor)
        }

        let clampedDays = max(1, min(30, days))
        let sinceMs = dayStartMs(daysAgo: clampedDays - 1)
        var output = WearableSyncOutput.empty(for: descriptor)
        pullSuccessfulResponses = 0
        pullLastCloudError = nil

        // 预先拉取 physical_mental_detail（可能同时包含 HRV 与压力数据）
        var physicalMentalItems: [[String: Any]] = []
        if categories.contains(.heart) || categories.contains(.mindfulness) {
            physicalMentalItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v4/c2s/health/physical/mental/queryPhysicalMentalHealthDetailVersion",
                    dataPath: "v5/c2s/health/physical/mental/queryPhysicalMentalHealthDetailData",
                    sinceMs: sinceMs,
                    queryFlag: 1,
                    session: &session
                )
            }
        }

        // 1. 活动与步数（Path A：优先按日明细，空时回退版本明细与日统计）
        if categories.contains(.activity) {
            let stepItems = try await pullOptional(fallback: []) {
                try await fetchDailyPull(
                    path: "v5/c2s/sport/steps/pullStepsDetailData",
                    days: clampedDays,
                    session: &session
                )
            }
            var parsedSteps = OppoPayloadParser.parseSteps(stepItems)
            if parsedSteps.isEmpty {
                let detailItems = try await pullOptional(fallback: []) {
                    try await fetchVersionedDetails(
                        versionPath: "v3/c2s/sport/steps/queryStepsDetailVersionList",
                        dataPath: "v5/c2s/sport/steps/queryStepsDetailData",
                        sinceMs: sinceMs,
                        detailField: "modifiedTime",
                        session: &session
                    )
                }
                parsedSteps = OppoPayloadParser.parseSteps(detailItems)
            }
            if parsedSteps.isEmpty {
                let statItems = try await pullOptional(fallback: []) {
                    try await fetchVersionedStats(
                        versionPath: "v2/c2s/sport/steps/queryStepsStatVersionList",
                        dataPath: "v1/c2s/sport/steps/pullStatVersionPageData",
                        sinceMs: sinceMs,
                        session: &session
                    )
                }
                parsedSteps = OppoPayloadParser.parseSteps(statItems)
            }
            output.quantityRecords.append(contentsOf: parsedSteps)
        }

        // 2. 心脏与心率（Path A + Path B）
        if categories.contains(.heart) {
            let hrItems = try await pullOptional(fallback: []) {
                try await fetchDailyPull(
                    path: "v5/c2s/health/heartRate/pullHeartRateDetailData",
                    days: clampedDays,
                    session: &session
                )
            }
            var parsedHr = OppoPayloadParser.parseHeartRates(hrItems)
            if parsedHr.isEmpty {
                let hrDetail = try await pullOptional(fallback: []) {
                    try await fetchVersionedDetails(
                        versionPath: "v3/c2s/health/heartRate/queryHeartRateDetailVersionList",
                        dataPath: "v5/c2s/health/heartRate/queryHeartRateDetailData",
                        sinceMs: sinceMs,
                        session: &session
                    )
                }
                parsedHr = OppoPayloadParser.parseHeartRates(hrDetail)
            }
            output.quantityRecords.append(contentsOf: parsedHr)

            let hrStats = try await pullOptional(fallback: []) {
                try await fetchVersionedStats(
                    versionPath: "v3/c2s/health/heartRate/queryHeartRateStatVersionList",
                    dataPath: "v5/c2s/health/heartRate/pullStatVersionPageData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.quantityRecords.append(contentsOf: OppoPayloadParser.parseRestingHeartRateStats(hrStats))

            let hrvItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v2/c2s/health/heartRateVar/queryHeartRateVarDetailVersion",
                    dataPath: "v5/c2s/health/heartRateVar/queryHeartRateVarDetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.quantityRecords.append(contentsOf: OppoPayloadParser.parseHrv(hrvItems, physicalMentalItems: physicalMentalItems))

            // Path B: 心电图摘要与心率/房颤预警
            let ecgItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v2/c2s/health/cardiogram/queryCardiogramDataVersion",
                    dataPath: "v3/c2s/health/cardiogram/queryCardiogramData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.supplementSamples.append(contentsOf: OppoPayloadParser.parseEcg(ecgItems))

            let hrWarns = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v3/c2s/health/heartRate/queryHeartRateWarningDetailVersionList",
                    dataPath: "v5/c2s/health/heartRate/queryHeartRateWarningDetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let afibWarns = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v1/c2s/health/atrialFibril/queryAtrialWarningDetailVersion",
                    dataPath: "v5/c2s/health/atrialFibril/queryAtrialWarningDetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.supplementSamples.append(contentsOf: OppoPayloadParser.parseHeartWarnings(hrWarnings: hrWarns, afibWarnings: afibWarns))
        }

        // 3. 生命体征（Path A）
        if categories.contains(.vitals) {
            let spo2Items = try await pullOptional(fallback: []) {
                try await fetchDailyPull(
                    path: "v5/c2s/health/bloodOxygen/pullBloodOxygenDetailData",
                    days: clampedDays,
                    session: &session
                )
            }
            var parsedSpo2 = OppoPayloadParser.parseBloodOxygen(spo2Items)
            if parsedSpo2.isEmpty {
                let spo2Detail = try await pullOptional(fallback: []) {
                    try await fetchVersionedDetails(
                        versionPath: "v3/c2s/health/bloodOxygen/queryBloodOxygenDetailVersionList",
                        dataPath: "v5/c2s/health/bloodOxygen/queryBloodOxygenDetailData",
                        sinceMs: sinceMs,
                        session: &session
                    )
                }
                parsedSpo2 = OppoPayloadParser.parseBloodOxygen(spo2Detail)
            }
            output.quantityRecords.append(contentsOf: parsedSpo2)

            let rrItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v3/c2s/health/breathRate/queryBreathRateDetailVersion",
                    dataPath: "v5/c2s/health/breathRate/queryBreathRateDetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.quantityRecords.append(contentsOf: OppoPayloadParser.parseBreathRate(rrItems))

            let bpItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v1/c2s/health/bloodPressure/queryBloodPressureDetailVersion",
                    dataPath: "v5/c2s/health/bloodPressure/queryBloodPressureDetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.bloodPressureRecords.append(contentsOf: OppoPayloadParser.parseBloodPressure(bpItems))

            let bgItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v4/c2s/health/glucose/queryGlucoseDetailVersion",
                    dataPath: "v5/c2s/health/glucose/queryGlucoseDetail",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.quantityRecords.append(contentsOf: OppoPayloadParser.parseBloodGlucose(bgItems))
        }

        // 4. 睡眠与恢复（Path A 阶段/日统计/睡眠统计 + Path B 腕温与鼾声/OSA）
        if categories.contains(.sleep) {
            let statusItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v3/c2s/health/sleep/querySleepStatusVersionList",
                    dataPath: "v5/c2s/health/sleep/querySleepStatusData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let dayStatItems = try await pullOptional(fallback: []) {
                try await fetchSleepDayStats(sinceMs: sinceMs, session: &session)
            }
            let sleepStatItems = try await pullOptional(fallback: []) {
                try await fetchVersionedStats(
                    versionPath: "v3/c2s/health/sleep/querySleepStatVersionList",
                    dataPath: "v5/c2s/health/sleep/pullStatVersionPageData",
                    sinceMs: 0,
                    session: &session
                )
            }
            output.categoryRecords.append(contentsOf: OppoPayloadParser.parseSleep(
                statusItems: statusItems,
                dayStatItems: dayStatItems + sleepStatItems
            ))

            let wristItems = try await pullOptional(fallback: []) {
                try await fetchWristTemperatureStats(session: &session)
            }
            let parsedWrist = OppoPayloadParser.parseWristTemperature(wristItems)
            output.supplementDailyMetrics.append(contentsOf: parsedWrist.daily)
            for (date, supp) in parsedWrist.sleepSupplements {
                output.supplementSleepFields[date] = mergeSleepSupplement(output.supplementSleepFields[date], supp)
            }

            let osaSum = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v3/c2s/health/snore/queryOsaModelSumVersion",
                    dataPath: "v5/c2s/health/snore/queryOsaModelSumData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let snoreStat = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v2/c2s/health/snore/querySnoreStatVersion",
                    dataPath: "v5/c2s/health/snore/querySnoreStatData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let sensorOsa = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v3/c2s/health/SensorOSA/querySensorOSADetailVersion",
                    dataPath: "v5/c2s/health/SensorOSA/querySensorOSADetailData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let parsedOsa = OppoPayloadParser.parseSnoreAndOsa(osaSum + snoreStat + sensorOsa)
            output.supplementSamples.append(contentsOf: parsedOsa.samples)
            for (date, supp) in parsedOsa.sleepSupplements {
                output.supplementSleepFields[date] = mergeSleepSupplement(output.supplementSleepFields[date], supp)
            }
        }

        // 5. 身体测量（Path A）
        if categories.contains(.body) {
            let weightResp = try await pullOptional(fallback: [:]) {
                try await postCloud(
                    path: "v1/c2s/health/weight/querySignedWeight",
                    body: [
                        "userTagId": session.ssoid,
                        "pageSize": 100,
                        "modifiedTime": 0,
                        "order": 1,
                    ],
                    session: &session
                )
            }
            let items = OppoPayloadParser.extractRecords(from: weightResp["body"])
            output.quantityRecords.append(contentsOf: OppoPayloadParser.parseWeight(items))
        }

        // 6. 运动记录（Path A 摘要）
        if categories.contains(.workouts) {
            let sportItems = try await pullOptional(fallback: []) {
                try await fetchSportStats(sinceMs: sinceMs, session: &session)
            }
            output.workoutDrafts.append(contentsOf: OppoPayloadParser.parseWorkouts(sportItems))
        }

        // 7. 身心状态：压力指数（Path B）
        if categories.contains(.mindfulness) {
            let stressDetails = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v2/c2s/health/stress/queryStressDetailVersion",
                    dataPath: "v5/c2s/health/stress/queryStressDetailData",
                    sinceMs: sinceMs,
                    queryFlag: 1,
                    session: &session
                )
            }
            let stressStats = try await pullOptional(fallback: []) {
                try await fetchVersionedStats(
                    versionPath: "v2/c2s/health/stress/queryStressStatVersion",
                    dataPath: "v5/c2s/health/stress/pullStatVersionPageData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            let parsedStress = OppoPayloadParser.parseStress(
                detailItems: stressDetails,
                statItems: stressStats,
                physicalMentalItems: physicalMentalItems
            )
            output.supplementDailyMetrics.append(contentsOf: parsedStress.daily)
            output.supplementSamples.append(contentsOf: parsedStress.samples)
        }

        // 8. 生理周期（Path A）
        if categories.contains(.cycle) {
            let cycleItems = try await pullOptional(fallback: []) {
                try await fetchVersionedDetails(
                    versionPath: "v4/c2s/health/physiological/queryPhysiologicalCycleVersion",
                    dataPath: "v5/c2s/health/physiological/pullPhysiologicalCycleData",
                    sinceMs: sinceMs,
                    session: &session
                )
            }
            output.categoryRecords.append(contentsOf: OppoPayloadParser.parseCycle(cycleItems))
        }

        // 9. 听力与步态：跌倒检测事件（Path B）
        if categories.contains(.hearingMobility) {
            var fallItems: [[String: Any]] = []
            for offset in 0..<clampedDays {
                let ts = dayStartMs(daysAgo: offset)
                let resp = try await pullOptional(fallback: [:]) {
                    try await postCloud(
                        path: "v5/c2s/health/tumble/pullTumbleRecordData",
                        body: ["timestamp": ts],
                        session: &session
                    )
                }
                fallItems.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
            }
            output.supplementSamples.append(contentsOf: OppoPayloadParser.parseFallEvents(fallItems))
        }

        guard session.status != .expired else {
            throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
        }
        if output.pathACount == 0 && output.pathBCount == 0 && pullSuccessfulResponses == 0 && pullLastCloudError != nil {
            throw WearableProviderError.authFailed("OPPO 健康云暂未返回数据，请确认已在 OPPO 健康 App 开启健康云同步后重试")
        }
        let now = Date()
        session.lastSyncAtMs = Int64(now.timeIntervalSince1970 * 1000)
        session.status = .connected
        try? store.saveSession(session)
        lastAutoPullAt = now
        cachedSupplements = output
        return output
    }

    // MARK: - Cloud Transport Helpers

    private func fetchDailyPull(
        path: String,
        days: Int,
        session: inout OppoStoredSession
    ) async throws -> [[String: Any]] {
        var all: [[String: Any]] = []
        for offset in 0..<days {
            let startMs = dayStartMs(daysAgo: offset)
            let endMs = startMs + 86_400_000 - 1
            let resp = try await postCloud(
                path: path,
                body: ["startTimestamp": startMs, "endTimestamp": endMs],
                session: &session
            )
            all.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
        }
        return all
    }

    private func fetchVersionedDetails(
        versionPath: String,
        dataPath: String,
        sinceMs: Int64,
        queryFlag: Int? = nil,
        detailField: String = "modifiedTimestamp",
        session: inout OppoStoredSession
    ) async throws -> [[String: Any]] {
        let versions = try await fetchVersions(path: versionPath, sinceMs: sinceMs, session: &session)
        guard !versions.isEmpty else { return [] }
        var items: [[String: Any]] = []
        for ver in versions.suffix(60) {
            var body: [String: Any] = [detailField: ver]
            if let queryFlag { body["queryFlag"] = queryFlag }
            let resp = try await postCloud(path: dataPath, body: body, session: &session)
            items.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
        }
        return items
    }

    private func fetchVersionedStats(
        versionPath: String,
        dataPath: String,
        sinceMs: Int64,
        session: inout OppoStoredSession
    ) async throws -> [[String: Any]] {
        let versions = try await fetchVersions(path: versionPath, sinceMs: sinceMs, session: &session)
        guard let minVer = versions.min(), let maxVer = versions.max() else { return [] }
        let resp = try await postCloud(
            path: dataPath,
            body: [
                "queryFlag": 0,
                "startModifiedTimestamp": minVer,
                "endModifiedTimestamp": maxVer,
            ],
            session: &session
        )
        var records = OppoPayloadParser.extractRecords(from: resp["body"])
        if !OppoPayloadParser.isApiOk(response: resp) || records.isEmpty {
            // 部分统计接口仅接受 0/0 游标（与 cloud_mcp.py 对齐）
            let fallbackResp = try await postCloud(
                path: dataPath,
                body: [
                    "queryFlag": 0,
                    "startModifiedTimestamp": 0,
                    "endModifiedTimestamp": 0,
                ],
                session: &session
            )
            records = OppoPayloadParser.extractRecords(from: fallbackResp["body"])
        }
        return records
    }

    private func fetchSleepDayStats(sinceMs: Int64, session: inout OppoStoredSession) async throws -> [[String: Any]] {
        let allVersions = try await fetchVersions(
            path: "v3/c2s/health/sleep/querySleepDayStatVersion",
            sinceMs: 0,
            session: &session
        )
        let recent = allVersions.filter { $0 >= sinceMs }
        let targetVersions = recent.isEmpty ? Array(allVersions.suffix(35)) : Array(recent.suffix(35))
        var items: [[String: Any]] = []
        for ver in targetVersions {
            let resp = try await postCloud(
                path: "v5/c2s/health/sleep/querySleepDayStatData",
                body: ["queryFlag": 1, "modifiedTimestamp": ver],
                session: &session
            )
            items.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
        }
        return items
    }

    private func fetchWristTemperatureStats(session: inout OppoStoredSession) async throws -> [[String: Any]] {
        let versions = try await fetchVersions(
            path: "v4/c2s/health/wrist/temperature/queryWristTemperatureStatVersion",
            sinceMs: 0,
            session: &session
        )
        guard let minVer = versions.min(), let maxVer = versions.max() else { return [] }
        let resp = try await postCloud(
            path: "v5/c2s/health/wrist/temperature/pullStatVersionPageData",
            body: [
                "startModifiedTimestamp": minVer,
                "endModifiedTimestamp": maxVer,
            ],
            session: &session
        )
        return OppoPayloadParser.extractRecords(from: resp["body"])
    }

    private func fetchSportStats(sinceMs: Int64, session: inout OppoStoredSession) async throws -> [[String: Any]] {
        var versions: [Int64] = []
        var cursor = sinceMs
        for _ in 0..<20 {
            let resp = try await postCloud(
                path: "v3/c2s/sport/data/querySportStatVersion",
                body: ["modifiedTime": cursor, "queryFlag": 0],
                session: &session
            )
            let page = OppoPayloadParser.extractVersionValues(from: resp["body"])
            if page.isEmpty { break }
            versions.append(contentsOf: page)
            let maxVal = page.max() ?? cursor
            let hasMore = (resp["body"] as? [String: Any])?["hasMore"] as? Bool ?? false
            if maxVal <= cursor || !hasMore { break }
            cursor = maxVal
        }
        var items: [[String: Any]] = []
        for ts in Set(versions).sorted().suffix(40) {
            let resp = try await postCloud(
                path: "v3/c2s/sport/data/querySportStatData",
                body: ["modifiedTime": ts],
                session: &session
            )
            items.append(contentsOf: OppoPayloadParser.extractRecords(from: resp["body"]))
        }
        return items
    }

    private func fetchVersions(
        path: String,
        sinceMs: Int64,
        session: inout OppoStoredSession
    ) async throws -> [Int64] {
        var values: [Int64] = []
        var cursor = sinceMs
        for _ in 0..<20 {
            let resp = try await postCloud(
                path: path,
                body: ["modifiedTimestamp": cursor, "queryFlag": 0],
                session: &session
            )
            let page = OppoPayloadParser.extractVersionValues(from: resp["body"])
            if page.isEmpty { break }
            values.append(contentsOf: page)
            let maxVal = page.max() ?? cursor
            let hasMore = (resp["body"] as? [String: Any])?["hasMore"] as? Bool ?? false
            if maxVal <= cursor || !hasMore { break }
            cursor = maxVal
        }
        return Array(Set(values)).sorted()
    }

    private func postCloud(
        path: String,
        body: [String: Any],
        session: inout OppoStoredSession
    ) async throws -> [String: Any] {
        guard let url = URL(string: OppoHealthSigner.host + path),
              let bodyData = try? JSONSerialization.data(withJSONObject: body, options: []),
              let bodyStr = String(data: bodyData, encoding: .utf8) else {
            throw WearableProviderError.networkUnavailable
        }
        let headers = OppoHealthSigner.buildSignedHeaders(
            token: session.token,
            tokenAuthId: session.tokenAuthId,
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
            throw WearableProviderError.networkUnavailable
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        if OppoPayloadParser.isTokenExpired(response: json) {
            session.status = .expired
            try? store.saveSession(session)
            throw WearableProviderError.sessionExpired(sourceName: descriptor.displayName)
        }
        if OppoPayloadParser.isApiOk(response: json) {
            pullSuccessfulResponses += 1
        } else {
            let code = (json["errorCode"] as? NSNumber)?.intValue ?? -1
            let msg = (json["message"] as? String) ?? (json["errorMsg"] as? String) ?? ""
            pullLastCloudError = (code, msg)
        }
        return json
    }

    private func dayStartMs(daysAgo: Int) -> Int64 {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .current
        let todayStart = cal.startOfDay(for: Date())
        let target = cal.date(byAdding: .day, value: -daysAgo, to: todayStart) ?? todayStart
        return Int64(target.timeIntervalSince1970 * 1000)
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
            provider: existing.provider,
            sourceName: existing.sourceName
        )
    }
}
