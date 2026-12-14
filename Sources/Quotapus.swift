// Quotapus: a menu bar meter for several Claude Code accounts.
// One bar per account shows how much of its usage limit is left. Click for the details.
// Accounts are added by signing in to them in Claude Code (/login): Quotapus copies each login
// into its own Keychain item, so it can keep reading usage after you switch to another account.
// "Use in Claude Code" on an account writes that login back where Claude Code reads it, so a new
// Claude Code window starts signed in to it with no /login.
import AppKit
import SwiftUI
import ServiceManagement
import Security
import Network
import CryptoKit

let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"   // Claude Code's OAuth client
let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
let apiBase = "https://api.anthropic.com/api/oauth/"
let service = "Quotapus"
let claudeCodeService = "Claude Code-credentials"
/// What Claude Code's own /login asks for. A login with fewer scopes (older Quotapus sign-ins asked
/// only for user:profile) can read usage but cannot run Claude.
let claudeCodeScopes = ["user:profile", "user:inference", "user:mcp_servers", "user:plugins",
                        "user:file_upload", "user:sessions:claude_code"]

struct Creds: Codable, Equatable {
    var access: String; var refresh: String; var expiresAt: Double   // ms
    var scopes: [String]?                                            // nil: saved before scopes were kept
    var runsClaude: Bool { scopes?.contains("user:inference") ?? true }   // unknown = assume a Claude Code login
}

struct Limit: Identifiable {
    let id = UUID(); let name: String; let used: Double; let resets: Date?; let active: Bool
    var left: Double { max(0, 100 - used) }
}

struct Account: Identifiable {
    let email: String
    var limits: [Limit] = []
    var error: String?
    var id: String { email }
    /// Share used of the tightest limit that applies now. The menu bar and the ring show this.
    var used: Double? { left.map { 100 - $0 } }
    var left: Double? {
        let on = limits.filter(\.active)
        return (on.isEmpty ? limits : on).map(\.left).min()
    }
    /// Share used of the 5-hour session limit. The menu bar shows only this.
    var sessionUsed: Double? { limits.first { $0.name == "Current session" }?.used }
    /// Soonest weekly reset; the panel lists accounts by it.
    var weeklyReset: Date? { limits.filter { $0.name.hasPrefix("Current week") }.compactMap(\.resets).min() }
}

/// Soonest weekly reset first; accounts without one go last.
func byWeeklyReset(_ a: [Account]) -> [Account] {
    a.sorted { ($0.weeklyReset ?? .distantFuture) < ($1.weeklyReset ?? .distantFuture) }
}

enum HTTPError: Error { case status(Int) }

let logPath = ("~/Library/Logs/Quotapus.log" as NSString).expandingTildeInPath
/// One line per call to Claude. Example: "2026-11-02 01:10:00 usage eli@sociahive.com 200".
func logCall(_ what: String, _ who: String, _ status: Int) {
    let line = "\(Date().formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))) \(what) \(who) \(status)\n"
    if let h = FileHandle(forWritingAtPath: logPath) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? line.write(toFile: logPath, atomically: true, encoding: .utf8) }
}

// MARK: - Keychain

enum Keychain {
    static func query(_ email: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: email]
    }
    static func get(_ email: String) -> Creds? {
        var q = query(email); q[kSecReturnData as String] = true
        var out: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return try? JSONDecoder().decode(Creds.self, from: d)
    }
    static func set(_ email: String, _ c: Creds) {
        guard get(email) != c, let d = try? JSONEncoder().encode(c) else { return }
        SecItemDelete(query(email) as CFDictionary)
        var q = query(email); q[kSecValueData as String] = d
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    static func delete(_ email: String) { SecItemDelete(query(email) as CFDictionary) }

    /// The login Claude Code is using now. Read through /usr/bin/security, which Claude Code's
    /// Keychain item already trusts, so macOS does not ask for permission.
    static func claudeCode() -> Creds? {
        let p = Process(); let pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        // By account name: Claude Code can leave other items under this service (an ended login with
        // blank tokens under "unknown"), and without -a macOS returns whichever it finds first.
        p.arguments = ["find-generic-password", "-s", claudeCodeService, "-a", NSUserName(), "-w"]
        p.standardOutput = pipe; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        guard p.terminationStatus == 0,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let o = j["claudeAiOauth"] as? [String: Any],
              let a = o["accessToken"] as? String, let r = o["refreshToken"] as? String,
              !a.isEmpty, !r.isEmpty else { return nil }   // blank tokens = a login that ended, not a login
        return Creds(access: a, refresh: r, expiresAt: (o["expiresAt"] as? Double) ?? 0, scopes: o["scopes"] as? [String])
    }

    /// Make Claude Code use this login: the same `security add-generic-password -U` call Claude Code
    /// makes itself, so the item keeps the access rules Claude Code set on it.
    static func setClaudeCode(_ c: Creds) -> Bool {
        let o: [String: Any] = ["accessToken": c.access, "refreshToken": c.refresh, "expiresAt": c.expiresAt,
                                "scopes": c.scopes ?? claudeCodeScopes]
        // ponytail: subscriptionType and rateLimitTier are left out rather than guessed; Claude Code fills them in.
        guard let d = try? JSONSerialization.data(withJSONObject: ["claudeAiOauth": o]),
              let json = String(data: d, encoding: .utf8) else { return false }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["add-generic-password", "-U", "-s", claudeCodeService, "-a", NSUserName(), "-w", json]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return false }
        p.waitUntilExit()
        return p.terminationStatus == 0
    }
}

/// Claude Code shows the account and organization from `oauthAccount` in ~/.claude.json and does not
/// refetch them when the login changes, so a switch rewrites that record from the profile.
func writeClaudeCodeAccount(profile p: [String: Any]) {
    let path = ("~/.claude.json" as NSString).expandingTildeInPath
    guard let data = FileManager.default.contents(atPath: path),
          var j = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
          let a = p["account"] as? [String: Any], let org = p["organization"] as? [String: Any] else { return }
    var acct: [String: Any] = [
        "accountUuid": a["uuid"] ?? "", "emailAddress": a["email"] ?? "", "organizationUuid": org["uuid"] ?? "",
        "hasExtraUsageEnabled": org["has_extra_usage_enabled"] ?? false, "billingType": org["billing_type"] ?? "",
        "accountCreatedAt": a["created_at"] ?? "", "subscriptionCreatedAt": org["subscription_created_at"] ?? NSNull(),
        "ccOnboardingFlags": org["cc_onboarding_flags"] ?? [:], "claudeCodeTrialEndsAt": org["claude_code_trial_ends_at"] ?? NSNull(),
        "claudeCodeTrialDurationDays": org["claude_code_trial_duration_days"] ?? NSNull(), "seatTier": org["seat_tier"] ?? NSNull(),
        "displayName": a["display_name"] ?? "", "fullName": a["full_name"] ?? "", "profileFetchedAt": 0,
        "organizationName": org["name"] ?? "", "organizationType": org["organization_type"] ?? "",
        "userRateLimitTier": org["rate_limit_tier"] ?? NSNull(),
    ]
    if let old = j["oauthAccount"] as? [String: Any], (old["organizationUuid"] as? String) == (org["uuid"] as? String) {
        for k in ["organizationRole", "workspaceRole", "organizationRateLimitTier"] { acct[k] = old[k] }
    }
    j["oauthAccount"] = acct
    // ponytail: read-modify-write without a lock; a Claude Code write in the same instant wins, and that only
    // leaves the old name on /status until the next switch.
    guard let out = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys]) else { return }
    try? out.write(to: URL(fileURLWithPath: path), options: .atomic)
}

// MARK: - Anthropic API

func getJSON(_ path: String, _ token: String, who: String = "") async throws -> [String: Any] {
    var r = URLRequest(url: URL(string: apiBase + path)!, timeoutInterval: 20)
    r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    r.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    let (d, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    logCall(path, who, code)
    guard code == 200 else { throw HTTPError.status(code) }
    return (try JSONSerialization.jsonObject(with: d) as? [String: Any]) ?? [:]
}

/// Refresh tokens rotate: the old one stops working, so the new pair must be saved right away.
func renew(_ c: Creds, who: String) async throws -> Creds {
    var r = URLRequest(url: tokenURL, timeoutInterval: 20)
    r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
    r.httpBody = try JSONSerialization.data(withJSONObject:
        ["grant_type": "refresh_token", "refresh_token": c.refresh, "client_id": clientID])
    let (d, resp) = try await URLSession.shared.data(for: r)
    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
    logCall("renew", who, code)
    guard code == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any],
          let a = j["access_token"] as? String else { throw HTTPError.status(code == 200 ? 0 : code) }
    let expires = (j["expires_in"] as? Double) ?? 3600
    return Creds(access: a, refresh: (j["refresh_token"] as? String) ?? c.refresh,
                 expiresAt: (Date().timeIntervalSince1970 + expires) * 1000)
}

func parseLimits(_ u: [String: Any]) -> [Limit] {
    let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let iso2 = ISO8601DateFormatter()
    func date(_ v: Any?) -> Date? { (v as? String).flatMap { iso.date(from: $0) ?? iso2.date(from: $0) } }
    if let list = u["limits"] as? [[String: Any]], !list.isEmpty {
        return list.map { l in
            let kind = l["kind"] as? String ?? ""
            let model = ((l["scope"] as? [String: Any])?["model"] as? [String: Any])?["display_name"] as? String
            let weekly = (l["group"] as? String) == "weekly"
            let name = kind == "session" ? "Current session"
                : weekly ? "Current week (\(model ?? "all models"))" : kind.capitalized
            return Limit(name: name, used: (l["percent"] as? Double) ?? 0, resets: date(l["resets_at"]),
                         active: (l["is_active"] as? Bool) ?? true)
        }
    }
    // Older shape of the same answer.
    return [("five_hour", "Current session"), ("seven_day", "Current week (all models)")].compactMap { key, name in
        guard let w = u[key] as? [String: Any], let used = w["utilization"] as? Double else { return nil }
        return Limit(name: name, used: used, resets: date(w["resets_at"]), active: true)
    }
}

// MARK: - Sign in (same OAuth flow as Claude Code, with a localhost callback)

let authorizeURL = "https://claude.com/cai/oauth/authorize"

func base64url(_ d: Data) -> String {
    d.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}
func randomString() -> String {
    var b = [UInt8](repeating: 0, count: 32); _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
    return base64url(Data(b))
}

/// Opens the Claude sign-in page in the browser and waits for it to call back on localhost.
final class SignIn {
    let verifier = randomString(), state = randomString()
    var listener: NWListener?
    var done: ((Creds?) -> Void)?
    var port: UInt16 = 0

    func start(_ completion: @escaping (Creds?) -> Void) {
        done = completion
        guard let l = try? NWListener(using: .tcp, on: .any) else { return finish(nil) }
        listener = l
        l.newConnectionHandler = { [weak self] c in self?.handle(c) }
        l.stateUpdateHandler = { [weak self] s in
            guard let self else { return }
            if case .ready = s, let p = l.port?.rawValue { self.port = p; DispatchQueue.main.async { self.openBrowser() } }
            if case .failed = s { self.finish(nil) }
        }
        l.start(queue: .main)
    }

    func openBrowser() {
        let challenge = base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
        var c = URLComponents(string: authorizeURL)!
        c.queryItems = [.init(name: "code", value: "true"), .init(name: "client_id", value: clientID),
                        .init(name: "response_type", value: "code"),
                        .init(name: "redirect_uri", value: "http://localhost:\(port)/callback"),
                        .init(name: "scope", value: claudeCodeScopes.joined(separator: " ")),
                        .init(name: "code_challenge", value: challenge), .init(name: "code_challenge_method", value: "S256"),
                        .init(name: "state", value: state)]
        let url = c.url!
        // Prefer Chrome when it's installed: that's where the user's claude.ai sessions are.
        if let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") {
            NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration())
        } else { NSWorkspace.shared.open(url) }
    }

    func handle(_ conn: NWConnection) {
        conn.start(queue: .main)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, _, _ in
            guard let self else { return }
            let line = data.flatMap { String(data: $0, encoding: .utf8) }?.components(separatedBy: "\r\n").first ?? ""
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let q = URLComponents(string: "http://localhost" + path)?.queryItems ?? []
            let code = q.first { $0.name == "code" }?.value?.components(separatedBy: "#").first
            let ok = path.hasPrefix("/callback") && q.first { $0.name == "state" }?.value == self.state && code != nil
            let body = ok ? "<h2>Signed in. You can close this tab and go back to Quotapus.</h2>"
                          : "<h2>Quotapus could not sign in. Close this tab and try again.</h2>"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n"
                + "<html><body style=\"font:15px -apple-system;padding:40px\">\(body)</body></html>"
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            guard path.hasPrefix("/callback") else { return }   // ignore favicon and the like
            guard ok, let code else { return self.finish(nil) }
            Task { @MainActor in self.finish(try? await self.exchange(code)) }
        }
    }

    func exchange(_ code: String) async throws -> Creds {
        var r = URLRequest(url: tokenURL, timeoutInterval: 20)
        r.httpMethod = "POST"; r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "authorization_code", "code": code, "redirect_uri": "http://localhost:\(port)/callback",
            "client_id": clientID, "code_verifier": verifier, "state": state])
        let (d, resp) = try await URLSession.shared.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        logCall("sign-in", "", status)
        guard status == 200, let j = try JSONSerialization.jsonObject(with: d) as? [String: Any],
              let a = j["access_token"] as? String, let rt = j["refresh_token"] as? String else { throw HTTPError.status(status) }
        return Creds(access: a, refresh: rt,
                     expiresAt: (Date().timeIntervalSince1970 + ((j["expires_in"] as? Double) ?? 3600)) * 1000,
                     scopes: (j["scope"] as? String)?.split(separator: " ").map(String.init) ?? claudeCodeScopes)
    }

    func finish(_ c: Creds?) {
        listener?.cancel(); listener = nil
        let d = done; done = nil
        DispatchQueue.main.async { d?(c) }
    }
}

// MARK: - Model

@MainActor final class Model: ObservableObject {
    @AppStorage("emails") var emailsRaw = ""          // account order, comma separated
    @Published var accounts: [Account] = []
    @Published var activeEmail: String?              // the account Claude Code is signed in to
    @Published var switched: String?                 // account put into Claude Code by Quotapus; new windows use it
    @Published var updated: Date?
    @Published var loading = false
    @Published var showHint = false
    @Published var signingIn = false
    @Published var signInError: String?
    @Published var maxPanelHeight: CGFloat = .infinity   // room on the menu bar's screen, set when the panel opens
    private var signIn: SignIn?
    @Published var openAtLogin = SMAppService.mainApp.status == .enabled
    var onChange: () -> Void = {}
    private var lastSeen: Creds?                      // Claude Code's login the last time we identified it
    private var lookupRetryAt = Date.distantPast      // earliest next try after a failed lookup of that login
    /// After a failed call, leave that account alone for a while instead of retrying every cycle.
    private var pausedUntil: [String: Date] = [:]

    init() { accounts = emailsRaw.split(separator: ",").map { Account(email: String($0)) } }

    func setOpenAtLogin(_ on: Bool) {
        do { if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() } }
        catch { NSLog("Quotapus: login item change failed: \(error.localizedDescription)") }
        openAtLogin = SMAppService.mainApp.status == .enabled
    }

    func addAccount() {
        signIn?.finish(nil)
        signingIn = true; signInError = nil
        let s = SignIn(); signIn = s
        s.start { [weak self] c in
            guard let self, self.signIn === s else { return }
            self.signIn = nil
            Task { @MainActor in
                defer { self.signingIn = false }
                guard let c, let p = try? await getJSON("profile", c.access),
                      let email = (p["account"] as? [String: Any])?["email"] as? String else {
                    self.signInError = "Sign-in didn't finish. Try again."; return
                }
                Keychain.set(email, c); self.pausedUntil[email] = nil
                if !self.accounts.contains(where: { $0.email == email }) {
                    self.accounts.append(Account(email: email))
                    self.emailsRaw = self.accounts.map(\.email).joined(separator: ",")
                }
                await self.refreshAll()
            }
        }
    }
    func cancelSignIn() { signIn?.finish(nil); signIn = nil; signingIn = false }

    /// Sign Claude Code in to this account. New Claude Code windows then start on it; open ones keep theirs.
    func useInClaudeCode(_ email: String) async {
        guard let i = accounts.firstIndex(where: { $0.email == email }), var c = Keychain.get(email) else { return }
        guard c.runsClaude else {
            accounts[i].error = "Added with an older Quotapus. Remove it and add it again to use it in Claude Code"; return
        }
        do {
            // Hand Claude Code a fresh login, so its first call never has to renew one Quotapus just renewed.
            if c.expiresAt / 1000 < Date().timeIntervalSince1970 + 600 { c = try await renew(c, who: email); Keychain.set(email, c) }
            let p = try await getJSON("profile", c.access, who: email)
            guard Keychain.setClaudeCode(c) else { accounts[i].error = "Couldn't write the Claude Code login"; return }
            writeClaudeCodeAccount(profile: p)
            lastSeen = c; activeEmail = email; switched = email; pausedUntil[email] = nil
            if let j = accounts.firstIndex(where: { $0.email == email }) { accounts[j].error = nil }
            onChange()
        } catch {
            if let j = accounts.firstIndex(where: { $0.email == email }) { accounts[j].error = "Couldn't switch. Sign in to it in Claude Code (/login) instead" }
        }
    }

    func remove(_ email: String) {
        Keychain.delete(email)
        accounts.removeAll { $0.email == email }
        emailsRaw = accounts.map(\.email).joined(separator: ",")
        onChange()
    }

    /// Notice a new or renewed Claude Code login and save a copy. Returns true when an account was added.
    @discardableResult func syncClaudeCode() async -> Bool {
        guard let cc = Keychain.claudeCode() else { activeEmail = nil; switched = nil; return false }
        if cc == lastSeen { return false }
        defer { if activeEmail != switched { switched = nil } }   // Claude Code signed in elsewhere: hint is stale
        // Same login we already hold (matched by refresh token): no network needed.
        if let known = accounts.first(where: { Keychain.get($0.email)?.refresh == cc.refresh }) {
            Keychain.set(known.email, cc); activeEmail = known.email; lastSeen = cc; pausedUntil[known.email] = nil; return false
        }
        // A failed lookup is tried again, at most every 2 minutes. It used to be remembered as seen, which
        // left every account on "Open Claude Code to renew this login" until Claude Code's login changed.
        guard Date() >= lookupRetryAt else { return false }
        guard cc.expiresAt / 1000 > Date().timeIntervalSince1970 + 30,
              let p = try? await getJSON("profile", cc.access, who: "claude-code"),
              let email = (p["account"] as? [String: Any])?["email"] as? String else {
            activeEmail = nil; lookupRetryAt = Date().addingTimeInterval(120); return false
        }
        lastSeen = cc; lookupRetryAt = .distantPast
        Keychain.set(email, cc); activeEmail = email; pausedUntil[email] = nil
        guard !accounts.contains(where: { $0.email == email }) else { return false }
        accounts.append(Account(email: email))
        emailsRaw = accounts.map(\.email).joined(separator: ",")
        showHint = false
        return true
    }

    func refreshAll() async {
        guard !loading else { return }
        loading = true; defer { loading = false; updated = Date(); onChange() }
        await syncClaudeCode()
        for a in accounts { await update(a.email) }
    }

    func refreshIfStale() { if (updated.map { -$0.timeIntervalSinceNow } ?? .infinity) > 300 { Task { await refreshAll() } } }

    private func update(_ email: String) async {
        guard let i = accounts.firstIndex(where: { $0.email == email }) else { return }
        if let p = pausedUntil[email], p > Date() { return }
        guard var c = Keychain.get(email) else { accounts[i].error = "Sign in to it in Claude Code again"; return }
        do {
            if c.expiresAt / 1000 < Date().timeIntervalSince1970 + 60 {
                // Never renew a login Claude Code may still hold: renewing it would sign Claude Code out.
                // ponytail: if Claude Code's login can't be identified, every account waits; fine, it is rare.
                guard let active = activeEmail, active != email else {
                    accounts[i].error = "Open Claude Code to renew this login"; return
                }
                c = try await renew(c, who: email); Keychain.set(email, c)
            }
            let u = try await getJSON("usage", c.access, who: email)
            guard let j = accounts.firstIndex(where: { $0.email == email }) else { return }
            accounts[j].limits = parseLimits(u); accounts[j].error = nil
        } catch HTTPError.status(let code) where [400, 401, 403].contains(code) {
            pausedUntil[email] = .distantFuture   // signed out: no more calls until it is added again
            if let j = accounts.firstIndex(where: { $0.email == email }) {
                accounts[j].error = "Signed out. Sign in to it in Claude Code (/login) again"; accounts[j].limits = []
            }
        } catch {
            // Rate limited, server error or offline: wait 30 min before trying this account again.
            pausedUntil[email] = Date().addingTimeInterval(1800)
            if let j = accounts.firstIndex(where: { $0.email == email }) { accounts[j].error = "Couldn't reach Claude. Showing the last numbers" }
        }
    }
}

// MARK: - Panel

struct IconRow<Trailing: View>: View {
    let icon: String; let title: String; let action: (() -> Void)?
    @ViewBuilder var trailing: Trailing
    @State private var hover = false
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: icon).font(.system(size: 12, weight: .medium)).foregroundStyle(.secondary).frame(width: 16)
            Text(title).font(.system(size: 13))
            Spacer()
            trailing
        }
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 8).fill(hover && action != nil ? Color.primary.opacity(0.08) : .clear))
        .contentShape(Rectangle()).onHover { hover = $0 }
        .onTapGesture { action?() }
    }
}

let shadowRoom: CGFloat = 24   // transparent margin so the shadow is not clipped

/// Same steps as Claude: calm until 75% used, then orange, red from 90%.
func usedColor(_ used: Double) -> Color { used >= 90 ? .red : used >= 75 ? .orange : .blue }

func resetText(_ d: Date) -> String {
    Calendar.current.isDateInToday(d) ? "Resets " + d.formatted(date: .omitted, time: .shortened)
        : "Resets " + d.formatted(.dateTime.weekday(.abbreviated).hour().minute())
}

struct Ring: View {
    let used: Double?
    var size: CGFloat = 38
    var body: some View {
        let line: CGFloat = size < 36 ? 3.5 : 4
        ZStack {
            Circle().stroke(Color.primary.opacity(0.1), lineWidth: line)
            if let used {
                Circle().trim(from: 0, to: min(used, 100) / 100)
                    .stroke(usedColor(used), style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(used.rounded()))%")
                    .font(.system(size: size < 36 ? 9.5 : 11, weight: .semibold, design: .rounded).monospacedDigit())
            } else {
                Image(systemName: "exclamationmark").font(.system(size: 12, weight: .bold)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .animation(.easeOut(duration: 0.4), value: used)
    }
}

/// Team limits are the same on every account, so the panel shows them once, under the accounts.
func isTeam(_ l: Limit) -> Bool { l.name.hasPrefix("Team") }

/// The word under a ring: "Session", "Week", the model of a per-model week ("Fable"), "Daily", "Weekly".
func shortName(_ n: String) -> String {
    if n == "Current session" { return "Session" }
    if n == "Current week (all models)" { return "Week" }
    if n.hasPrefix("Current week ("), n.hasSuffix(")") { return String(n.dropFirst(14).dropLast()) }
    return n.replacingOccurrences(of: "Team_", with: "")
}

/// One limit as a small ring with the percent inside and its name under it. Hover shows the reset time.
struct LimitRing: View {
    let l: Limit
    var body: some View {
        VStack(spacing: 2) {
            Ring(used: l.used, size: 32)
            Text(shortName(l.name)).font(.system(size: 9, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
        }
        .opacity(l.active ? 1 : 0.6)
        .help(l.name + (l.resets.map { " · " + resetText($0) } ?? ""))
    }
}

struct AccountView: View {
    let a: Account; let active: Bool; let switched: Bool; let use: () -> Void; let remove: () -> Void
    @State private var hover = false
    var body: some View {
        let own = a.limits.filter { !isTeam($0) }
        // Session and week resets, one under the other. A per-model week resets with the week; hover its ring.
        let resets = own.filter { $0.resets != nil && ($0.name == "Current session" || $0.name == "Current week (all models)") }
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(a.email).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if active {
                        Circle().fill(.green).frame(width: 6, height: 6).help("Claude Code is signed in to this account")
                    }
                    Spacer(minLength: 0)
                    if !active {
                        Button(action: use) { Image(systemName: "arrow.right.circle.fill").font(.system(size: 12)) }
                            .buttonStyle(.plain).foregroundStyle(.tertiary).opacity(hover ? 1 : 0)
                            .help("Use in Claude Code: new Claude Code windows start signed in to this account")
                    }
                    Button(action: remove) { Image(systemName: "xmark.circle.fill").font(.system(size: 12)) }
                        .buttonStyle(.plain).foregroundStyle(.tertiary).opacity(hover ? 1 : 0)
                        .help("Remove this account from Quotapus")
                }
                if let e = a.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if a.limits.isEmpty {
                    Text("Checking…").font(.system(size: 11)).foregroundStyle(.secondary)
                } else {
                    ForEach(resets) { l in
                        Text("\(shortName(l.name)) · \(resetText(l.resets!))")
                            .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                if switched {
                    Text("Open a new Claude Code window to use it. Windows already open keep their account.")
                        .font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            ForEach(own) { LimitRing(l: $0) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(hover ? 0.07 : 0.045)))
        .onHover { hover = $0 }
    }
}

/// The team's limits, once for all accounts.
struct TeamView: View {
    let limits: [Limit]
    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Team").font(.system(size: 13, weight: .semibold))
                ForEach(limits) { l in
                    if let r = l.resets {
                        Text("\(shortName(l.name)) · \(resetText(r))").font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
            ForEach(limits) { LimitRing(l: $0) }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.045)))
    }
}

struct Panel: View {
    @ObservedObject var m: Model
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Quotapus").font(.system(size: 15, weight: .bold, design: .rounded))
                Text("Claude Code usage").font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer()
            }.padding(.horizontal, 6).padding(.top, 4)
            if m.accounts.isEmpty {
                Text("No accounts yet. Quotapus adds the account Claude Code is signed in to.")
                    .font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 6)
            }
            if !m.accounts.isEmpty {
                // Scrolls only when the accounts don't fit the screen; otherwise it takes its natural height.
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(byWeeklyReset(m.accounts)) { a in
                            AccountView(a: a, active: a.email == m.activeEmail, switched: a.email == m.switched,
                                        use: { Task { await m.useInClaudeCode(a.email) } }, remove: { m.remove(a.email) })
                        }
                    }
                }
                // Taken from the first account that has them: they are the same on all.
                if let team = m.accounts.map({ $0.limits.filter(isTeam) }).first(where: { !$0.isEmpty }) {
                    TeamView(limits: team)
                }
            }
            VStack(spacing: 0) {
                IconRow(icon: "plus.circle", title: m.signingIn ? "Waiting for sign-in in Chrome…" : "Add account…",
                        action: { m.signingIn ? m.cancelSignIn() : m.addAccount() }) {
                    if m.signingIn { Text("Cancel").font(.system(size: 11)).foregroundStyle(.secondary) }
                }
                if m.signingIn || m.signInError != nil {
                    Text(m.signInError ?? "Approve Quotapus on the Claude page. It adds the account that page is signed in to, so switch accounts on claude.ai first if needed.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .padding(.leading, 33).padding(.trailing, 8).padding(.bottom, 4)
                        .fixedSize(horizontal: false, vertical: true)
                }
                IconRow(icon: "arrow.clockwise", title: "Refresh", action: { Task { await m.refreshAll() } }) {
                    if m.loading { ProgressView().controlSize(.mini) }
                    else if let u = m.updated {
                        Text(u.formatted(date: .omitted, time: .shortened)).font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                }
                IconRow(icon: "power", title: "Open at login", action: nil) {
                    Toggle("", isOn: Binding(get: { m.openAtLogin }, set: { m.setOpenAtLogin($0) }))
                        .toggleStyle(.switch).labelsHidden().controlSize(.mini)
                }
                IconRow(icon: "xmark.square", title: "Quit Quotapus", action: { NSApp.terminate(nil) }) { EmptyView() }
            }
        }
        .padding(8)
        .frame(width: 340)
        .frame(maxHeight: m.maxPanelHeight)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .padding(shadowRoom)
    }
}

// MARK: - Panel window that stays under the menu bar item and closes on outside clicks

final class AnchoredPanel: NSPanel {
    var topRight: NSPoint = .zero
    override var canBecomeKey: Bool { true }
    override func setFrame(_ r: NSRect, display: Bool) {
        var f = r; f.origin = NSPoint(x: topRight.x - f.width, y: topRight.y - f.height)
        super.setFrame(f, display: display)
    }
    override func cancelOperation(_ sender: Any?) { orderOut(nil) }   // Esc
}

@MainActor final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let model = Model()
    var panel: AnchoredPanel!
    var outsideClick: Any?

    func applicationDidFinishLaunching(_ n: Notification) {
        let host = NSHostingController(rootView: Panel(m: model))
        host.sizingOptions = .preferredContentSize
        host.view.wantsLayer = true; host.view.layer?.backgroundColor = .clear
        panel = AnchoredPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.contentViewController = host
        panel.isOpaque = false; panel.backgroundColor = .clear; panel.hasShadow = false
        panel.level = .statusBar; panel.isMovable = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]

        item.button?.target = self; item.button?.action = #selector(toggle)
        model.onChange = { [weak self] in self?.updateButton() }
        updateButton()
        Task { await model.refreshAll() }
        // Every 30 s: look for a new Claude Code login (cheap, no network unless it changed).
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let m = self?.model else { return }
                if await m.syncClaudeCode() { await m.refreshAll() }
            }
        }
        // Every 15 min: read usage for every account (4 accounts = about 400 light calls a day).
        Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.model.refreshAll() }
        }
    }

    func updateButton() {
        guard let b = item.button else { return }
        if model.accounts.isEmpty {
            b.image = NSImage(systemSymbolName: "gauge.with.dots.needle.33percent", accessibilityDescription: "Claude usage")
            b.image?.isTemplate = true
            b.toolTip = "Quotapus: sign in to Claude Code to add an account"
            return
        }
        let sorted = byWeeklyReset(model.accounts)
        b.image = bars(sorted.map(\.sessionUsed))
        b.toolTip = sorted.map { a in
            "\(a.email): " + (a.sessionUsed.map { "session \(Int($0.rounded()))% used" } ?? (a.error ?? "checking"))
        }.joined(separator: "\n")
    }

    /// One bar per account, filled by the share used, as in Claude. Drawn on demand, so it follows light and dark menu bars.
    func bars(_ values: [Double?]) -> NSImage {
        let w: CGFloat = 4, gap: CGFloat = 2.5, h: CGFloat = 15
        let size = NSSize(width: CGFloat(values.count) * (w + gap) - gap, height: h)
        let img = NSImage(size: size, flipped: false) { _ in
            for (i, v) in values.enumerated() {
                let x = CGFloat(i) * (w + gap)
                NSColor.labelColor.withAlphaComponent(0.22).setFill()
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: w, height: h), xRadius: 1.5, yRadius: 1.5).fill()
                guard let v else { continue }
                guard v > 0 else { continue }
                (v >= 90 ? NSColor.systemRed : v >= 75 ? NSColor.systemOrange : NSColor.labelColor).setFill()
                let fill = max(1.5, h * CGFloat(v) / 100)
                NSBezierPath(roundedRect: NSRect(x: x, y: 0, width: w, height: fill), xRadius: 1.5, yRadius: 1.5).fill()
            }
            return true
        }
        img.accessibilityDescription = "Claude usage used per account"
        return img
    }

    @objc func toggle() { panel.isVisible ? close() : open() }

    func open() {
        guard let b = item.button, let w = b.window, let screen = w.screen else { return }
        model.refreshIfStale()
        let icon = w.convertToScreen(b.convert(b.bounds, to: nil))
        let width: CGFloat = 340
        let right = min(icon.midX + width / 2, screen.visibleFrame.maxX - 6) + shadowRoom
        panel.topRight = NSPoint(x: max(right, screen.visibleFrame.minX + width + 6 + shadowRoom),
                                 y: screen.visibleFrame.maxY - 4 + shadowRoom)
        model.maxPanelHeight = screen.visibleFrame.height - 8   // 4 pt clear of the menu bar and of the bottom
        panel.contentViewController!.view.layoutSubtreeIfNeeded()
        panel.setFrame(NSRect(origin: .zero, size: panel.contentViewController!.preferredContentSize), display: false)
        panel.alphaValue = 0
        panel.makeKeyAndOrderFront(nil)
        NSAnimationContext.runAnimationGroup { $0.duration = 0.15; panel.animator().alphaValue = 1 }
        outsideClick = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            DispatchQueue.main.async { self?.close() }
        }
    }

    func close() {
        if let m = outsideClick { NSEvent.removeMonitor(m); outsideClick = nil }
        let p = panel!
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.12; p.animator().alphaValue = 0 },
                                             completionHandler: { p.orderOut(nil) })
    }
}

let app = NSApplication.shared
let delegate = MainActor.assumeIsolated { App() }
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
