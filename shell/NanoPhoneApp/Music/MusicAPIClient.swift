import Foundation
import NanoOnWatchCore
import os

/// Apple Music API (REST) for the in-app account: a developer token from the
/// Worker (cached until near expiry) plus the Music User Token. Retries and
/// sign-out follow `MusicAPIFailureAction`.
@MainActor
final class MusicAPIClient {
    static let log = Logger(subsystem: "me.aaronlau.Anachronano", category: "music-api")

    enum Failure: LocalizedError {
        case signInRequired
        case developerToken(String)
        case http(Int, String)

        var errorDescription: String? {
            switch self {
            case .signInRequired: "Apple Music 登入已過期，請重新登入。"
            case let .developerToken(m): "無法取得 Apple Music 開發者權杖：\(m)"
            case let .http(code, m): m.isEmpty ? "Apple Music 回應錯誤（\(code)）。" : m
            }
        }
    }

    let worker: URL
    var userToken: String?
    /// Called when the API refuses the user token (403): the account must sign in again.
    var onUserTokenRejected: (() -> Void)?
    private var developer: DeveloperToken?
    private var storefront: String?
    private let session = URLSession(configuration: .ephemeral)

    init(worker: URL, userToken: String?) {
        self.worker = worker
        self.userToken = userToken
    }

    /// A usable developer token, from the cache or the Worker.
    func developerToken(forceRefresh: Bool = false) async throws -> String {
        if !forceRefresh, let d = developer, d.isUsable(at: Date()) { return d.token }
        var req = URLRequest(url: MusicKitWebConfig.tokenURL(worker: worker))
        req.setValue(MusicKitWebConfig.clientHeaderValue, forHTTPHeaderField: MusicKitWebConfig.clientHeader)
        req.timeoutInterval = 15
        do {
            let (data, response) = try await session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else { throw Failure.developerToken("Worker 回應 \(status)") }
            let token = try DeveloperToken.parse(workerResponse: data)
            developer = token
            return token.token
        } catch let f as Failure {
            throw f
        } catch {
            throw Failure.developerToken(error.localizedDescription)
        }
    }

    func send(_ request: MusicAPIRequest) async throws -> Data {
        guard let userToken else { throw Failure.signInRequired }
        guard let url = request.url else { throw Failure.http(0, "網址無效") }
        var attempt = 0
        while true {
            var req = URLRequest(url: url)
            req.httpMethod = request.method
            req.httpBody = request.body
            if request.body != nil { req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            req.setValue("Bearer \(try await developerToken(forceRefresh: attempt > 0))", forHTTPHeaderField: "Authorization")
            req.setValue(userToken, forHTTPHeaderField: "Music-User-Token")
            let (data, response) = try await session.data(for: req)
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 0
            switch MusicAPIFailureAction.decide(status: status, attempt: attempt,
                                                retryAfter: http?.value(forHTTPHeaderField: "Retry-After")) {
            case nil:
                return data
            case .refreshDeveloperTokenAndRetry:
                attempt += 1
            case .developerTokenRejected:
                throw Failure.developerToken("Apple 拒絕了 Worker 簽發的權杖（檢查 Key ID、Team ID 與 .p8）")
            case .signInAgain:
                Self.log.error("Music User Token refused (403)")
                self.userToken = nil
                onUserTokenRejected?()
                throw Failure.signInRequired
            case let .rateLimited(wait):
                guard attempt < 2 else { throw Failure.http(429, "Apple Music 請求太頻繁，請稍後再試。") }
                attempt += 1
                try await Task.sleep(for: .seconds(min(wait, 10)))
            case let .failed(code):
                throw Failure.http(code, MusicAPIParser.errorMessages(data).first ?? "")
            }
        }
    }

    func page(_ request: MusicAPIRequest) async throws -> MusicAPIPage {
        try MusicAPIParser.page(try await send(request))
    }

    /// Follows `next` until `limit` items.
    func all(_ first: MusicAPIRequest, limit: Int) async throws -> [MusicEntry] {
        var items: [MusicEntry] = []
        var request: MusicAPIRequest? = first
        while let r = request, items.count < limit {
            let p = try await page(r)
            items += p.items
            request = p.next.map { MusicAPIRequest(path: $0) }
        }
        return Array(items.prefix(limit))
    }

    func currentStorefront() async throws -> String {
        if let storefront { return storefront }
        let s = try MusicAPIParser.storefront(try await send(.storefront))
        storefront = s
        return s
    }
}
