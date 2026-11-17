import AppKit
import AuthenticationServices
import CryptoKit
import DootCore
import Foundation
import Security

/// One Doot account as `GET /v1/account` returns it. An unknown `status` or `access` value
/// decodes as "no plan", so a newer server cannot crash the app.
struct Account: Decodable, Equatable {
  enum Status: String, Decodable {
    case active, revoked
    case canceledUntilPeriodEnd = "canceled_until_period_end"
    case pastDue = "past_due"
  }
  enum Access: String, Decodable {
    case ok
    case noPlan = "no_plan"
    case minutesUsedUp = "minutes_used_up"
  }
  /// A plan that the user can buy.
  struct Plan: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    let minutes: Int
    let price: String?
  }

  let email: String
  let plan: String?
  let status: Status?
  let periodEnd: Date?
  let allowanceSeconds: Int
  let usedSeconds: Int
  let access: Access
  let plans: [Plan]

  private enum CodingKeys: String, CodingKey {
    case email, plan, status, periodEnd, allowanceSeconds, usedSeconds, access, plans
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    email = try values.decode(String.self, forKey: .email)
    plan = try values.decodeIfPresent(String.self, forKey: .plan)
    allowanceSeconds = try values.decode(Int.self, forKey: .allowanceSeconds)
    usedSeconds = try values.decode(Int.self, forKey: .usedSeconds)
    plans = try values.decodeIfPresent([Plan].self, forKey: .plans) ?? []
    periodEnd = try values.decodeIfPresent(String.self, forKey: .periodEnd).flatMap(Self.date)
    let rawStatus = try values.decodeIfPresent(String.self, forKey: .status)
    let knownStatus = rawStatus.flatMap(Status.init(rawValue:))
    if let access = Access(rawValue: try values.decode(String.self, forKey: .access)), rawStatus == nil || knownStatus != nil {
      status = knownStatus
      self.access = access
    } else {
      status = nil
      access = .noPlan
    }
  }

  /// Reads ISO-8601 with or without fractional seconds. A date that does not parse is `nil`.
  private static func date(_ text: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: text) { return date }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: text)
  }

  /// True when a plan exists that the user can manage in the billing page. A plan with a failed
  /// payment (`pastDue`) gives no access, but the user repairs it there.
  var hasPlan: Bool { plan != nil && status != nil && status != .revoked }

  /// The plan's display name. The server may send a plan id, so the list of plans names it.
  var planName: String {
    guard hasPlan, let plan else { return "No plan" }
    return plans.first { $0.id == plan }?.name ?? plan
  }

  var minutesText: String { "\(usedSeconds / 60) of \(allowanceSeconds / 60) minutes used" }

  /// When the minutes reset, or when a canceled plan ends.
  var periodText: String? {
    guard hasPlan, status != .pastDue, let periodEnd else { return nil }
    let day = periodEnd.formatted(date: .long, time: .omitted)
    return status == .canceledUntilPeriodEnd ? "The plan ends on \(day)." : "Minutes reset on \(day)."
  }

  /// At least 80% of the minutes are used and captions still work.
  var nearLimit: Bool { access == .ok && allowanceSeconds > 0 && usedSeconds * 5 >= allowanceSeconds * 4 }

  /// The warning for `nearLimit`, for Settings and the overlay. `nil` below 80%.
  var limitNote: String? { nearLimit ? "Few minutes are left in this period: \(minutesText)." : nil }

  /// Plans are offered when captions cannot run on this account.
  var offersPlans: Bool { access != .ok && !plans.isEmpty }
}

/// What can go wrong with a call to the Doot server. The texts are for the UI and never hold the token.
enum AccountError: LocalizedError, Equatable {
  /// HTTP 401: the stored sign-in no longer works.
  case signedOut
  case offline(String)
  case failed(String)
  /// The server sent a billing link that is not `https`.
  case unsafeLink

  var errorDescription: String? {
    switch self {
    case .signedOut: return EventJournal.accountMessage(.signInNeeded)
    case .offline(let reason): return "Could not reach Doot. \(reason)"
    case .failed(let message): return message
    case .unsafeLink: return "Doot sent a link that is not secure, so it was not opened."
    }
  }
}

/// Calls the Doot account server. `transport` is injected, so tests need no network.
struct AccountClient: Sendable {
  typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

  /// The server for the whole app: Info.plist `DootServerURL`, from the `DOOT_SERVER_URL` build setting.
  static let defaultBase = (Bundle.main.object(forInfoDictionaryKey: "DootServerURL") as? String)
    .flatMap(URL.init(string:)) ?? URL(string: "http://localhost:8787")!

  var base = Self.defaultBase
  var transport: Transport = { try await URLSession.shared.data(for: $0) }

  func signInURL(challenge: String) -> URL {
    base.appending(path: "v1/auth/google/start").appending(queryItems: [URLQueryItem(name: "challenge", value: challenge)])
  }

  /// Trades the one-time code for a session token. The token must have no spaces, as the core requires.
  func exchange(code: String, verifier: String) async throws -> String {
    struct Answer: Decodable { let token: String }
    let token = try decode(Answer.self, from: try await send("v1/auth/exchange", method: "POST", body: ["code": code, "verifier": verifier])).token
    guard !token.isEmpty, !token.contains(where: { $0.isWhitespace || $0.isNewline }) else { throw Self.unreadable }
    return token
  }

  func account(token: String) async throws -> Account {
    try decode(Account.self, from: try await send("v1/account", token: token))
  }

  func signOut(token: String) async throws {
    _ = try await send("v1/auth/signout", method: "POST", token: token)
  }

  func checkout(token: String, plan: String) async throws -> URL {
    try await link("v1/billing/checkout", token: token, body: ["plan": plan])
  }

  func portal(token: String) async throws -> URL {
    try await link("v1/billing/portal", token: token, body: nil)
  }

  /// Only an `https` link opens in the browser.
  static func safeLink(_ text: String) throws -> URL {
    guard let url = URL(string: text), url.scheme?.lowercased() == "https", url.host() != nil else { throw AccountError.unsafeLink }
    return url
  }

  private func link(_ path: String, token: String, body: [String: String]?) async throws -> URL {
    struct Answer: Decodable { let url: String }
    return try Self.safeLink(decode(Answer.self, from: try await send(path, method: "POST", token: token, body: body)).url)
  }

  private static let unreadable = AccountError.failed("Doot sent an answer that this app cannot read. Try again later.")

  private func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
    do { return try JSONDecoder().decode(type, from: data) } catch { throw Self.unreadable }
  }

  /// Sends one request and maps refusals: 401 is `signedOut`, 5xx a server problem, other codes the server's sentence.
  private func send(_ path: String, method: String = "GET", token: String? = nil, body: [String: String]? = nil) async throws -> Data {
    var request = URLRequest(url: base.appending(path: path))
    request.httpMethod = method
    request.timeoutInterval = 20
    if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
    if let body {
      request.httpBody = try JSONEncoder().encode(body)
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    }
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await transport(request)
    } catch let error as URLError {
      if error.code == .cancelled { throw CancellationError() }
      throw AccountError.offline(error.localizedDescription)
    }
    guard let http = response as? HTTPURLResponse else { throw Self.unreadable }
    struct Refusal: Decodable { let message: String? }
    switch http.statusCode {
    case 200..<300: return data
    case 401: throw AccountError.signedOut
    case 500...: throw AccountError.failed("The Doot server has a problem. Try again later.")
    default:
      let message = (try? JSONDecoder().decode(Refusal.self, from: data))?.message
      throw AccountError.failed(message ?? "Doot refused the request. Try again later.")
    }
  }
}

/// Proof Key for Code Exchange (RFC 7636, S256): the server gets the challenge at the start
/// and the verifier at the exchange, so a stolen one-time code is useless alone.
enum PKCE {
  /// 32 random bytes as base64url without padding.
  static func makeVerifier() throws -> String {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      throw AccountError.failed("Could not start the sign-in. Try again.")
    }
    return base64url(Data(bytes))
  }

  static func challenge(for verifier: String) -> String {
    base64url(Data(SHA256.hash(data: Data(verifier.utf8))))
  }

  private static func base64url(_ data: Data) -> String {
    data.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }
}

/// The end of the browser sign-in: `doot://auth?code=…` or `doot://auth?error=…`.
enum SignInResult: Equatable {
  case code(String)
  /// The user said no to Google (`access_denied`).
  case refused
  case failed

  init(callback url: URL) {
    guard url.scheme?.lowercased() == "doot", url.host() == "auth",
      let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { self = .failed; return }
    if let error = items.first(where: { $0.name == "error" }) {
      self = error.value == "access_denied" ? .refused : .failed
    } else if let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty {
      self = .code(code)
    } else {
      self = .failed
    }
  }
}

/// signedOut → signingIn → signedIn(loading) → loaded ⇄ failed. A 401, an account event, or
/// Sign Out goes back to signedOut. Only `signedIn` holds a token.
enum AccountState: Equatable {
  /// `problem` explains a failed sign-in. A closed sign-in window has none.
  case signedOut(problem: String? = nil)
  case signingIn
  case signedIn(token: String, details: AccountDetails)

  var token: String? {
    if case .signedIn(let token, _) = self { return token }
    return nil
  }

  var loaded: Account? {
    if case .signedIn(_, .loaded(let account)) = self { return account }
    return nil
  }
}

enum AccountDetails: Equatable {
  case loading, loaded(Account), failed(String)
}

/// What the account flow needs from the outside world. Tests replace each part with a fake.
struct AccountServices {
  var client = AccountClient()
  /// The stored session token; "" when none.
  var readToken: () throws -> String = { try Keychain.read("doot") }
  /// Saving "" deletes the token.
  var saveToken: (String) throws -> Void = { try Keychain.save($0, account: "doot") }
  /// Opens the sign-in page and returns the `doot://` callback URL.
  var webSignIn: @MainActor (URL) async throws -> URL
  var openLink: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

  @MainActor static var live: AccountServices {
    #if DEBUG
    if let path = ProcessInfo.processInfo.environment["DOOT_DEV_TOKEN_FILE"] {
      return development(tokenFile: URL(fileURLWithPath: path))
    }
    #endif
    let session = WebSignIn()
    return AccountServices(webSignIn: { try await session.start($0) })
  }

  #if DEBUG
  /// Uses a local token file only in Debug builds. Sign out clears it without touching the Keychain.
  @MainActor static func development(tokenFile: URL, base: URL = AccountClient.defaultBase) -> AccountServices {
    let local = base.scheme == "http" && ["localhost", "127.0.0.1"].contains(base.host ?? "")
      && base.port == 8787 && base.user == nil && base.password == nil
      && ["", "/"].contains(base.path) && base.query == nil && base.fragment == nil
    var services = AccountServices(webSignIn: { _ in
      throw AccountError.failed("To sign in to the local test account again, restart scripts/dev.sh.")
    })
    // Match the dev server's IPv4 listener, even when the build setting uses localhost.
    services.client.base = URL(string: "http://127.0.0.1:8787")!
    services.readToken = {
      guard local else { throw AccountError.failed("Local test sign-in requires http://localhost:8787.") }
      guard FileManager.default.fileExists(atPath: tokenFile.path) else { return "" }
      let token = try String(contentsOf: tokenFile, encoding: .utf8)
      guard token.hasPrefix("doot_"), !token.contains(where: { $0.isWhitespace || $0.isNewline }) else {
        throw AccountError.failed("The local test token is invalid. Restart scripts/dev.sh.")
      }
      return token
    }
    services.saveToken = { token in
      guard local else { throw AccountError.failed("Local test sign-in requires http://localhost:8787.") }
      if token.isEmpty {
        if FileManager.default.fileExists(atPath: tokenFile.path) { try FileManager.default.removeItem(at: tokenFile) }
      } else {
        try Data(token.utf8).write(to: tokenFile, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tokenFile.path)
      }
    }
    return services
  }
  #endif
}

/// Runs `ASWebAuthenticationSession` with the `doot` callback scheme. It keeps the session alive until it ends.
@MainActor
final class WebSignIn: NSObject, ASWebAuthenticationPresentationContextProviding {
  private var session: ASWebAuthenticationSession?

  func start(_ url: URL) async throws -> URL {
    defer { session = nil }
    return try await withCheckedThrowingContinuation { continuation in
      let session = ASWebAuthenticationSession(url: url, callbackURLScheme: "doot") { callback, error in
        if let callback { continuation.resume(returning: callback) } else {
          continuation.resume(throwing: error ?? AccountError.failed("Sign-in did not finish. Try again."))
        }
      }
      session.presentationContextProvider = self
      self.session = session
      if !session.start() { continuation.resume(throwing: AccountError.failed("Could not open the sign-in window.")) }
    }
  }

  nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? ASPresentationAnchor() }
  }
}
