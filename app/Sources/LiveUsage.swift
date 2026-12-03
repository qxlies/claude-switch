import CommonCrypto
import Foundation
import Security

/// Opt-in live usage limits.
///
/// Claude Desktop refreshes its own usage history only while its tray menu is in use, so that history goes
/// stale for hours. When the user turns this on, Claude Switch asks Anthropic's usage endpoint itself,
/// with the sign-in Claude already has (the same request Claude makes): the token is decrypted in memory
/// with the "Claude Safe Storage" Keychain key (macOS asks the user once), sent only to the Anthropic API
/// host it was issued for, and never written anywhere. Only the resulting percentages are saved, to
/// ~/.claude-switch/live-usage.json, where the script merges them with Claude's own history.
@MainActor
final class LiveUsage: ObservableObject {
    static let shared = LiveUsage()
    static let interval: TimeInterval = 120
    static let defaultsKey = "liveUsage"

    enum Phase: Equatable { case off, idle, fetching, failed(String) }

    @Published private(set) var phase: Phase = .off
    @Published private(set) var lastSuccess: Date?

    var isOn: Bool { UserDefaults.standard.bool(forKey: Self.defaultsKey) }

    private var timer: Timer?
    private var key: Data?           // derived safe-storage key, memory only
    private var pausedUntil: Date?   // after HTTP 429
    private var running = false

    func start() {
        guard isOn else { phase = .off; return }
        if phase == .off { phase = .idle }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { _ in
            Task { @MainActor in LiveUsage.shared.fetch() }
        }
        fetch()
    }

    func setOn(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: Self.defaultsKey)
        if on {
            start()
        } else {
            timer?.invalidate()
            timer = nil
            key = nil
            phase = .off
        }
    }

    /// Fetch now unless a reading is very recent (used when the panel opens).
    func fetchIfStale() {
        guard isOn else { return }
        if let lastSuccess, Date().timeIntervalSince(lastSuccess) < 45 { return }
        fetch()
    }

    func fetch() {
        guard isOn, !running else { return }
        if let pausedUntil, Date() < pausedUntil { return }
        let profiles = (Store.shared.status?.profiles ?? []).compactMap { p -> Target? in
            guard let file = p.signInFile else { return nil }
            return Target(account: p.accountUuid, org: p.orgUuid, signInFile: file, active: p.active)
        }
        guard !profiles.isEmpty, let home = Store.shared.status?.home else { return }
        running = true
        phase = .fetching
        let cachedKey = key
        Task.detached(priority: .utility) {
            let result = await LiveUsage.run(profiles, key: cachedKey, home: home)
            await MainActor.run { LiveUsage.shared.finish(result) }
        }
    }

    private func finish(_ r: RunResult) {
        running = false
        if let k = r.key { key = k }
        if r.rateLimited { pausedUntil = Date().addingTimeInterval(10 * 60) }
        if r.keychainDenied {
            // Asking again every two minutes would be a nag: turn it off until the user turns it back on
            UserDefaults.standard.set(false, forKey: Self.defaultsKey)
            timer?.invalidate()
            timer = nil
            phase = .failed("Keychain access was not allowed, so live usage is off.")
            return
        }
        if r.saved > 0 {
            lastSuccess = Date()
            phase = .idle
            Store.shared.refresh()
        } else if r.activeFailed, let msg = r.message {
            phase = .failed(msg)
        } else {
            phase = .idle
        }
    }

    // MARK: - Work off the main actor

    struct Target: Sendable {
        var account: String
        var org: String
        var signInFile: String
        var active: Bool
    }

    struct RunResult: Sendable {
        var key: Data?
        var saved = 0
        var keychainDenied = false
        var rateLimited = false
        var activeFailed = false
        var message: String?
    }

    nonisolated static func run(_ targets: [Target], key cached: Data?, home: String) async -> RunResult {
        var r = RunResult(key: cached)
        var samples: [LiveSample] = []
        for t in targets.sorted(by: { $0.active && !$1.active }) {
            let blob: Data
            do {
                guard let b = try tokenCacheBlob(file: t.signInFile) else {
                    if t.active { r.activeFailed = true; r.message = "Claude has no saved sign-in to read." }
                    continue
                }
                blob = b
            } catch {
                if t.active { r.activeFailed = true; r.message = "Could not read Claude's sign-in file." }
                continue
            }
            if r.key == nil {
                do {
                    r.key = SafeStorage.deriveKey(try SafeStorage.password())
                } catch SafeStorage.Failure.denied {
                    r.keychainDenied = true
                    return r
                } catch {
                    r.activeFailed = true
                    r.message = "Claude's Keychain key was not found. Is Claude Desktop installed and signed in?"
                    return r
                }
            }
            guard let key = r.key, let plain = try? SafeStorage.decrypt(blob, key: key) else {
                if t.active { r.activeFailed = true; r.message = "Could not decrypt Claude's sign-in." }
                continue
            }
            let candidates = TokenCache.candidates(plain, account: t.account)
            if candidates.isEmpty {
                // Saved accounts' tokens expire a few hours after switching away; that's expected
                if t.active { r.activeFailed = true; r.message = "Claude's sign-in has no current token. Open Claude once." }
                continue
            }
            var done = false
            for c in candidates.prefix(3) where !done {
                switch await UsageAPI.fetch(c) {
                case .ok(let reading):
                    samples.append(LiveSample(t: Date().timeIntervalSince1970 * 1000, acct: t.account,
                                              org: c.org ?? t.org, fh: reading.fiveHour, sd: reading.weekly,
                                              fhReset: reading.fiveHourResets, sdReset: reading.weeklyResets))
                    done = true
                case .unauthorized:
                    continue
                case .rateLimited:
                    r.rateLimited = true
                    done = true
                case .failed(let msg):
                    if t.active { r.activeFailed = true; r.message = msg }
                    done = true
                }
            }
        }
        if !samples.isEmpty {
            r.saved = LiveSample.append(samples, home: home)
        }
        return r
    }

    /// The encrypted token cache Claude keeps in config.json (or in a saved profile's copy of those keys).
    nonisolated static func tokenCacheBlob(file: String) throws -> Data? {
        let data = try Data(contentsOf: URL(fileURLWithPath: file))
        guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let b64 = obj["oauth:tokenCacheV2"] as? String else { return nil }
        return Data(base64Encoded: b64)
    }
}

// MARK: - Electron safeStorage (macOS)

/// Chromium/Electron encrypt with AES-128-CBC; the key is PBKDF2-SHA1 of the Keychain password,
/// salt "saltysalt", 1003 rounds; the IV is 16 spaces; ciphertext is prefixed with "v10".
enum SafeStorage {
    enum Failure: Error { case denied, missing(OSStatus), badFormat, decrypt }

    static let service = "Claude Safe Storage"

    static func password() throws -> Data {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &out)
        switch status {
        case errSecSuccess:
            guard let data = out as? Data, !data.isEmpty else { throw Failure.badFormat }
            return data
        case errSecUserCanceled, errSecAuthFailed, errSecInteractionNotAllowed:
            throw Failure.denied
        default:
            throw Failure.missing(status)
        }
    }

    static func deriveKey(_ password: Data) -> Data {
        let salt = Array("saltysalt".utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        password.withUnsafeBytes { p in
            _ = CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                     p.bindMemory(to: CChar.self).baseAddress, password.count,
                                     salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                     &key, key.count)
        }
        return Data(key)
    }

    static func decrypt(_ blob: Data, key: Data) throws -> Data {
        let prefix = Data("v10".utf8)
        guard blob.count > prefix.count, blob.prefix(prefix.count) == prefix else { throw Failure.badFormat }
        let cipher = [UInt8](blob.dropFirst(prefix.count))
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let keyBytes = [UInt8](key)
        var out = [UInt8](repeating: 0, count: cipher.count + kCCBlockSizeAES128)
        var moved = 0
        let status = CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             keyBytes, keyBytes.count, iv, cipher, cipher.count, &out, out.count, &moved)
        guard status == kCCSuccess else { throw Failure.decrypt }
        return Data(out.prefix(moved))
    }
}

// MARK: - Claude's OAuth token cache

enum TokenCache {
    struct Candidate: Sendable {
        var token: String
        var host: URL
        var org: String?
        var rank: Int
        var expiresAt: Double
    }

    /// Hosts a token may be sent to. Anything else in the cache is ignored.
    static func allowed(_ host: String) -> Bool {
        let h = host.lowercased()
        return ["anthropic.com", "claude.ai", "claude.com"].contains { h == $0 || h.hasSuffix("." + $0) }
    }

    /// Unexpired tokens of `account`, best first. Keys look like
    /// "acct:<accountUuid>|<clientId>:<orgId>:<apiHost>:<scope>" (older ones lack the "acct:…|" part).
    static func candidates(_ json: Data, account: String, now: Date = Date()) -> [Candidate] {
        guard let dict = (try? JSONSerialization.jsonObject(with: json)) as? [String: Any] else { return [] }
        let nowMs = now.timeIntervalSince1970 * 1000
        var out: [Candidate] = []
        for (rawKey, value) in dict {
            guard let entry = value as? [String: Any],
                  let token = entry["token"] as? String, !token.isEmpty,
                  let expiresAt = (entry["expiresAt"] as? NSNumber)?.doubleValue,
                  expiresAt > nowMs + 60_000 else { continue }
            var key = Substring(rawKey)
            var prefixed = false
            if key.hasPrefix("acct:") {
                guard let bar = key.firstIndex(of: "|") else { continue }
                let acct = key[key.index(key.startIndex, offsetBy: 5)..<bar]
                guard acct.lowercased() == account.lowercased() else { continue }
                key = key[key.index(after: bar)...]
                prefixed = true
            }
            // <clientId>:<orgId>:<apiHost>:<scope>, where apiHost itself has a colon (https://…)
            let parts = key.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { continue }
            let org = String(parts[1])
            let rest = String(parts[2])
            guard let range = rest.range(of: #"^https://[A-Za-z0-9.-]+(:\d+)?"#, options: .regularExpression),
                  let host = URL(string: String(rest[range])), let hostName = host.host, allowed(hostName) else { continue }
            let scope = rest[range.upperBound...]
            var rank = scope.contains("user:profile") ? 0 : (scope.contains("claude_code") ? 1 : 2)
            if !prefixed { rank += 3 }
            out.append(Candidate(token: token, host: host, org: org.count == 36 ? org : nil, rank: rank, expiresAt: expiresAt))
        }
        return out.sorted { ($0.rank, -$0.expiresAt) < ($1.rank, -$1.expiresAt) }
    }
}

// MARK: - Usage endpoint

enum UsageAPI {
    struct Reading: Sendable {
        var fiveHour: Double?
        var weekly: Double?
        var fiveHourResets: Double?
        var weeklyResets: Double?
    }

    enum Outcome: Sendable { case ok(Reading), unauthorized, rateLimited, failed(String) }

    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral   // no cookies, no cache on disk
        c.timeoutIntervalForRequest = 15
        c.httpCookieStorage = nil
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    static func fetch(_ c: TokenCache.Candidate) async -> Outcome {
        var req = URLRequest(url: c.host.appendingPathComponent("api/oauth/usage"))
        req.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        req.setValue("claude-switch/\(version)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            switch code {
            case 200: return parse(data).map(Outcome.ok) ?? .failed("Anthropic sent usage in a format Claude Switch doesn't know.")
            case 401, 403: return .unauthorized
            case 429: return .rateLimited
            default: return .failed("Anthropic answered \(code).")
            }
        } catch {
            return .failed("Couldn't reach Anthropic: \(error.localizedDescription)")
        }
    }

    static func parse(_ data: Data) -> Reading? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func window(_ name: String) -> (Double?, Double?) {
            guard let w = obj[name] as? [String: Any] else { return (nil, nil) }
            let u = (w["utilization"] as? NSNumber)?.doubleValue
            let reset = (w["resets_at"] as? String).flatMap(parseDate).map { $0.timeIntervalSince1970 * 1000 }
            return (u, reset)
        }
        let (fh, fhReset) = window("five_hour")
        let (sd, sdReset) = window("seven_day")
        guard fh != nil || sd != nil || obj["five_hour"] != nil || obj["seven_day"] != nil else { return nil }
        return Reading(fiveHour: fh, weekly: sd, fiveHourResets: fhReset, weeklyResets: sdReset)
    }

    /// ISO 8601 with or without fractional seconds (any number of digits).
    static func parseDate(_ s: String) -> Date? {
        let trimmed = s.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: trimmed)
    }
}

// MARK: - live-usage.json

struct LiveSample: Codable, Sendable {
    var t: Double
    var acct: String
    var org: String
    var fh: Double?
    var sd: Double?
    var fhReset: Double?
    var sdReset: Double?

    private struct File: Codable {
        var version = 1
        var samples: [LiveSample]
    }

    /// Adds readings, keeping one per org per 10 minutes and a week of history. Returns how many were saved.
    static func append(_ new: [LiveSample], home: String) -> Int {
        let url = URL(fileURLWithPath: home).appendingPathComponent("live-usage.json")
        var samples = (try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)))?.samples ?? []
        let weekAgo = Date().addingTimeInterval(-7 * 86400).timeIntervalSince1970 * 1000
        samples.removeAll { $0.t < weekAgo }
        for s in new {
            if let i = samples.lastIndex(where: { $0.org == s.org }), s.t - samples[i].t < 10 * 60 * 1000 {
                samples[i] = s
            } else {
                samples.append(s)
            }
        }
        samples.sort { $0.t < $1.t }
        do {
            try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let data = try JSONEncoder().encode(File(samples: Array(samples.suffix(3000))))
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return new.count
        } catch {
            return 0
        }
    }
}
