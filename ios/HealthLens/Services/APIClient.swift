import Foundation
import zlib

enum APIClientError: LocalizedError {
    case invalidURL
    case serverError(status: Int, message: String)
    case unauthorized

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "服务器地址格式无效，请检查后重试"
        case .unauthorized:
            return "设备凭证已失效，请重新配对设备"
        case .serverError(_, let message):
            return message
        }
    }
}

extension Data {
    /// RFC 1952 Gzip 压缩，匹配服务端 DecompressionStream("gzip")。
    func gzipped() -> Data? {
        guard !isEmpty else { return self }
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
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }

        var output = Data(capacity: count / 2 + 64)
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        let result: Int32 = withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.bindMemory(to: Bytef.self).baseAddress else {
                return Z_DATA_ERROR
            }
            stream.next_in = UnsafeMutablePointer(mutating: base)
            stream.avail_in = uInt(count)

            var status: Int32 = Z_OK
            while status == Z_OK {
                let produced: Int = buffer.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if produced > 0 {
                    output.append(buffer, count: produced)
                }
            }
            return status
        }
        return result == Z_STREAM_END ? output : nil
    }
}

final class APIClient {
    private let session: URLSession
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(session: URLSession = .shared) {
        self.session = session
    }

    func exchangePairing(
        serverURL: String,
        request payload: PairingExchangeRequest
    ) async throws -> PairingExchangeResponse {
        guard let url = URL(string: "\(serverURL)/api/pair/exchange") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        return try await perform(req)
    }

    func patchDevice(
        credentials: PairedCredentials,
        payload: DevicePatchPayload
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/devices/current") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "PATCH"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        let _: EmptyOKResponse = try await perform(req)
    }

    func disconnectDevice(credentials: PairedCredentials) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/devices/current/disconnect") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        let _: EmptyOKResponse = try await perform(req)
    }

    func uploadBatch(
        credentials: PairedCredentials,
        batch: SyncUploadBatch
    ) async throws -> SyncUploadResponse {
        guard let url = URL(string: "\(credentials.serverURL)/api/sync/upload") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let rawJson = try encoder.encode(batch)
        if let gz = rawJson.gzipped() {
            req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            req.httpBody = gz
        } else {
            req.httpBody = rawJson
        }
        return try await perform(req)
    }

    func reportLocation(
        credentials: PairedCredentials,
        report: LocationReportRequest
    ) async throws -> LocationReportResponse {
        guard let url = URL(string: "\(credentials.serverURL)/api/location/report") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let rawJson = try encoder.encode(report)
        if let gz = rawJson.gzipped() {
            req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            req.httpBody = gz
        } else {
            req.httpBody = rawJson
        }
        return try await perform(req)
    }

    func fetchPendingSyncRequests(
        credentials: PairedCredentials
    ) async throws -> PendingSyncResponse {
        guard let url = URL(string: "\(credentials.serverURL)/api/sync/pending") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        return try await perform(req)
    }

    func reportLocked(
        credentials: PairedCredentials,
        syncRequestId: String
    ) async throws -> LockedReportResponse {
        guard let url = URL(string: "\(credentials.serverURL)/api/sync/requests/\(syncRequestId)/locked") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"reason\":\"database_inaccessible\"}".utf8)
        return try await perform(req)
    }

    func reportMotion(
        credentials: PairedCredentials,
        payload: MotionReportPayload
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/motion/report") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        let _: EmptyOKResponse = try await perform(req)
    }

    func syncSchedule(
        credentials: PairedCredentials,
        request payload: ScheduleSyncRequest
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/schedule/sync") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let rawJson = try encoder.encode(payload)
        if let gz = rawJson.gzipped() {
            req.setValue("gzip", forHTTPHeaderField: "Content-Encoding")
            req.httpBody = gz
        } else {
            req.httpBody = rawJson
        }
        let _: EmptyOKResponse = try await perform(req)
    }

    func syncAlarms(
        credentials: PairedCredentials,
        request payload: AlarmsSyncRequest
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/alarms/sync") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        let _: EmptyOKResponse = try await perform(req)
    }

    func reportSignals(
        credentials: PairedCredentials,
        request payload: SignalsReportRequest
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/signals/report") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(payload)
        let _: EmptyOKResponse = try await perform(req)
    }

    func fetchPendingCommands(
        credentials: PairedCredentials
    ) async throws -> PendingCommandsResponse {
        guard let url = URL(string: "\(credentials.serverURL)/api/commands/pending") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        return try await perform(req)
    }

    func reportCommandResult(
        credentials: PairedCredentials,
        commandId: String,
        result: CommandResultRequest
    ) async throws {
        guard let url = URL(string: "\(credentials.serverURL)/api/commands/\(commandId)/result") else {
            throw APIClientError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("Bearer \(credentials.deviceToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try encoder.encode(result)
        let _: EmptyOKResponse = try await perform(req)
    }

    private func perform<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APIClientError.serverError(status: 0, message: "网络连接异常，请稍后重试")
        }
        if http.statusCode == 401 {
            throw APIClientError.unauthorized
        }
        guard (200..<300).contains(http.statusCode) else {
            let errObj = try? decoder.decode(ServerErrorBody.self, from: data)
            throw APIClientError.serverError(
                status: http.statusCode,
                message: errObj?.message ?? errObj?.error ?? "服务端返回异常，请稍后重试"
            )
        }
        return try decoder.decode(T.self, from: data)
    }
}

private struct EmptyOKResponse: Decodable {
    let ok: Bool?
}

private struct ServerErrorBody: Decodable {
    let error: String?
    let message: String?
}
