import AuthenticationServices
import DootCore
import XCTest

@testable import Doot

/// Checks sign-in, the account answer, and the account state without a network or the real Keychain.
@MainActor
final class AccountTests: XCTestCase {
  #if DEBUG
  /// Creates private throwaway credentials. Tests never read the developer's real Keychain.
  private func developmentTokenFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
      attributes: [.posixPermissions: 0o700])
    addTeardownBlock { try FileManager.default.removeItem(at: directory) }
    return directory.appending(path: "token")
  }

  func testDevelopmentCredentialsReadSaveAndSignOutThroughTheTokenFile() throws {
    let file = try developmentTokenFile()
    let services = AccountServices.development(tokenFile: file)
    XCTAssertEqual(services.client.base.absoluteString, "http://127.0.0.1:8787")
    XCTAssertEqual(try services.readToken(), "")
    try services.saveToken("doot_local_test")
    XCTAssertEqual(try services.readToken(), "doot_local_test")
    let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
    XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    try services.saveToken("")
    XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    XCTAssertEqual(try services.readToken(), "")
  }

  func testDevelopmentCredentialsRejectRemoteServersAndMalformedTokens() throws {
    let file = try developmentTokenFile()
    try Data("doot_local_test".utf8).write(to: file)
    for address in ["https://relay.example.com", "http://localhost:9999", "http://localhost.evil:8787", "http://user@localhost:8787"] {
      let services = AccountServices.development(tokenFile: file, base: try XCTUnwrap(URL(string: address)))
      XCTAssertThrowsError(try services.readToken(), address)
      XCTAssertThrowsError(try services.saveToken(""), address)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    try Data("doot_bad token\n".utf8).write(to: file)
    XCTAssertThrowsError(try AccountServices.development(tokenFile: file).readToken())
  }

  func testDevelopmentSignInExplainsHowToRestoreTheLocalAccount() async throws {
    let services = AccountServices.development(tokenFile: try developmentTokenFile())
    do {
      _ = try await services.webSignIn(try XCTUnwrap(URL(string: "http://localhost:8787")))
      XCTFail("The local account must not open Google sign-in.")
    } catch {
      XCTAssertTrue(error.localizedDescription.contains("restart scripts/dev.sh"))
    }
  }
  #endif

  private func until(_ what: String, _ condition: () -> Bool) async throws {
    let deadline = Date().addingTimeInterval(3)
    while !condition() {
      guard Date() < deadline else { return XCTFail("Timed out waiting for \(what).") }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  private func decode(_ json: String) throws -> Account {
    try JSONDecoder().decode(Account.self, from: Data(json.utf8))
  }

  func testChallengeMatchesTheRFC7636Vector() throws {
    XCTAssertEqual(PKCE.challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"), "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    let verifier = try PKCE.makeVerifier()
    XCTAssertEqual(verifier.count, 43, "32 bytes as base64url without padding.")
    XCTAssertTrue(verifier.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" })
    XCTAssertNotEqual(verifier, try PKCE.makeVerifier())
  }

  func testCallbackParsing() throws {
    let cases: [(String, SignInResult)] = [
      ("doot://auth?code=abc123", .code("abc123")),
      ("DOOT://auth?code=abc123", .code("abc123")),
      ("doot://auth?error=access_denied", .refused),
      ("doot://auth?error=failed", .failed),
      ("doot://auth?error=access_denied&code=abc", .refused),
      ("doot://auth?code=", .failed),
      ("doot://auth", .failed),
      ("doot://other?code=abc", .failed),
      ("https://auth?code=abc", .failed),
      ("evil://auth?code=abc", .failed),
    ]
    for (text, expected) in cases {
      XCTAssertEqual(SignInResult(callback: try XCTUnwrap(URL(string: text))), expected, text)
    }
  }

  func testAccountDecodesFullAnswerWithFractionalDate() throws {
    let account = try decode(AccountFixture.json(plan: "\"pro\"", status: "\"canceled_until_period_end\"",
      periodEnd: "\"2026-12-01T00:00:00.000Z\""))
    XCTAssertEqual(account.email, "a@example.com")
    XCTAssertEqual(account.status, .canceledUntilPeriodEnd)
    XCTAssertEqual(account.access, .ok)
    XCTAssertEqual(account.plans.map(\.id), ["pro"])
    XCTAssertEqual(account.planName, "Pro", "A plan id is shown with its name.")
    XCTAssertEqual(account.periodEnd, Date(timeIntervalSince1970: 1_796_083_200))
    XCTAssertTrue(account.periodText?.hasPrefix("The plan ends on") == true)
    XCTAssertEqual(account.minutesText, "1 of 5 minutes used", "Seconds show as whole minutes.")
    XCTAssertTrue(account.hasPlan)
  }

  func testAccountWithoutPlansOrPlanDecodes() throws {
    let account = try decode(#"{"email":"a@example.com","plan":null,"status":null,"periodEnd":null,"allowanceSeconds":0,"usedSeconds":0,"access":"no_plan"}"#)
    XCTAssertEqual(account.plans, [], "An older server sends no plans.")
    XCTAssertEqual(account.planName, "No plan")
    XCTAssertFalse(account.hasPlan)
    XCTAssertFalse(account.offersPlans, "No plans to offer.")
    XCTAssertNil(account.periodText)
  }

  func testUnknownStatusOrAccessReadsAsNoPlan() throws {
    for (status, access) in [("\"frozen\"", "ok"), ("\"active\"", "suspended")] {
      let account = try decode(AccountFixture.json(plan: "\"pro\"", status: status, access: access))
      XCTAssertEqual(account.access, .noPlan, "\(status) \(access)")
      XCTAssertNil(account.status)
      XCTAssertEqual(account.planName, "No plan")
      XCTAssertTrue(account.offersPlans)
    }
  }

  func testPlanWithFailedPaymentCanBeManaged() throws {
    let account = try decode(AccountFixture.json(status: "\"past_due\"", periodEnd: "\"2026-12-01T00:00:00Z\"", access: "no_plan"))
    XCTAssertTrue(account.hasPlan, "Manage Plan must show, so the user can repair the payment.")
    XCTAssertEqual(account.planName, "Pro")
    XCTAssertNil(account.periodText, "The minutes do not reset while the payment fails.")
  }

  func testWarningStartsAtEightyPercentWhileAccessIsOk() throws {
    XCTAssertFalse(try decode(AccountFixture.json(used: 239)).nearLimit, "79.7% of 300 s")
    XCTAssertTrue(try decode(AccountFixture.json(used: 240)).nearLimit, "80%")
    XCTAssertNotNil(try decode(AccountFixture.json(used: 240)).limitNote)
    XCTAssertFalse(try decode(AccountFixture.json(used: 300, access: "minutes_used_up")).nearLimit)
    XCTAssertFalse(try decode(AccountFixture.json(allowance: 0)).nearLimit, "No allowance, no warning.")
  }

  func testBillingLinkMustBeHTTPS() async throws {
    XCTAssertEqual(try AccountClient.safeLink("https://pay.example.com/x").host(), "pay.example.com")
    for text in ["http://pay.example.com/x", "javascript:alert(1)", "file:///etc/passwd", "https://", "not a url"] {
      XCTAssertThrowsError(try AccountClient.safeLink(text), text) { XCTAssertEqual($0 as? AccountError, .unsafeLink) }
    }
    let server = FakeAccountServer()
    server.token = "doot_t"
    server.answer("POST /v1/billing/portal", #"{"url":"http://pay.example.com"}"#)
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    model.managePlan()
    try await until("refusal") { model.message != nil }
    XCTAssertEqual(server.opened, [], "A link that is not https never opens.")
    XCTAssertEqual(model.message, "Could not open the plan page. Doot sent a link that is not secure, so it was not opened.")
  }

  func testCheckoutSendsThePlanAndOpensTheLink() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    server.answer("POST /v1/billing/checkout", #"{"url":"https://pay.example.com/c"}"#)
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    model.buyPlan(try decode(AccountFixture.json()).plans[0])
    try await until("opened") { !server.opened.isEmpty }
    let request = try XCTUnwrap(server.request("POST /v1/billing/checkout"))
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer doot_t")
    XCTAssertEqual(request.httpBody, Data(#"{"plan":"pro"}"#.utf8))
  }

  func testSignInStoresTheTokenAndLoadsTheAccount() async throws {
    let server = FakeAccountServer()
    server.answer("POST /v1/auth/exchange", #"{"token":"doot_new","email":"a@example.com"}"#)
    server.answer("GET /v1/account", AccountFixture.json())
    let started = URLBox()
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services { url in
      started.url = url
      return URL(string: "doot://auth?code=one-time")!
    })
    model.signIn()
    XCTAssertEqual(model.account, .signingIn)
    try await until("loaded") { model.account.loaded != nil }
    XCTAssertEqual(server.token, "doot_new")
    let start = try XCTUnwrap(started.url)
    XCTAssertEqual(start.path(), "/v1/auth/google/start")
    let challenge = try XCTUnwrap(URLComponents(url: start, resolvingAgainstBaseURL: false)?.queryItems?.first?.value)
    let body = try XCTUnwrap(server.request("POST /v1/auth/exchange")?.httpBody)
    let sent = try JSONDecoder().decode([String: String].self, from: body)
    XCTAssertEqual(sent["code"], "one-time")
    XCTAssertEqual(PKCE.challenge(for: sent["verifier"] ?? ""), challenge, "The exchange proves the start's challenge.")
    XCTAssertEqual(server.request("GET /v1/account")?.value(forHTTPHeaderField: "Authorization"), "Bearer doot_new")
  }

  func testClosingOrRefusingSignInReturnsToSignedOutWithoutAMessage() async throws {
    let windows: [@MainActor (URL) async throws -> URL] = [
      { _ in throw ASWebAuthenticationSessionError(.canceledLogin) },
      { _ in URL(string: "doot://auth?error=access_denied")! },
    ]
    for web in windows {
      let server = FakeAccountServer()
      let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services(web: web))
      model.signIn()
      try await until("signed out") { model.account != .signingIn }
      XCTAssertEqual(model.account, .signedOut())
      XCTAssertEqual(server.token, "")
    }
  }

  func testFailedSignInExplainsItself() async throws {
    let server = FakeAccountServer()
    server.answer("POST /v1/auth/exchange", status: 400, #"{"error":"bad_request","message":"The sign-in code is old."}"#)
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services { _ in URL(string: "doot://auth?code=old")! })
    model.signIn()
    try await until("signed out") { model.account != .signingIn }
    XCTAssertEqual(model.account, .signedOut(problem: "The sign-in code is old."))
    XCTAssertEqual(server.token, "")
  }

  func testSignOutDeletesTheTokenEvenWhenTheCallFails() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    model.signOut()
    XCTAssertEqual(model.account, .signedOut())
    XCTAssertEqual(server.token, "")
    try await until("sign-out call") { server.request("POST /v1/auth/signout") != nil }
    XCTAssertEqual(server.request("POST /v1/auth/signout")?.value(forHTTPHeaderField: "Authorization"), "Bearer doot_t")
  }

  func testUnauthorizedDeletesTheTokenAndANetworkErrorKeepsIt() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    let model = AppModel(defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    try await until("failed") { if case .signedIn(_, .failed) = model.account { true } else { false } }
    XCTAssertEqual(server.token, "doot_t", "A network error keeps the sign-in.")
    server.answer("GET /v1/account", status: 401, #"{"error":"unauthorized","message":"x"}"#)
    model.refreshAccount()
    try await until("signed out") { model.account == .signedOut() }
    XCTAssertEqual(server.token, "")
  }

  func testAccountProblemsFromTheCoreUseOneMessageEach() {
    XCTAssertEqual(EventJournal.accountMessage(.signInNeeded), "Sign in to Doot to use cloud captions.")
    XCTAssertEqual(EventJournal.accountMessage(.noPlan), "This account has no plan.")
    XCTAssertEqual(EventJournal.accountMessage(.minutesUsedUp), "The minutes of this period are used up.")
    XCTAssertEqual(EventJournal.accountMessage(.replaced), "Captions started on another device with this account.")
    XCTAssertEqual(AccountError.signedOut.localizedDescription, EventJournal.accountMessage(.signInNeeded))
  }

  func testSignInNeededSignsOutAndUsedUpMinutesReloadTheAccount() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    server.answer("GET /v1/account", AccountFixture.json())
    let seen = JournalHolder()
    let model = AppModel(runner: { _, journal, ready, _ in
      seen.journal = journal
      try ready()
      while true { try journal.checkCancellation(); Thread.sleep(forTimeInterval: 0.005) }
    }, defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    try await until("loaded") { model.account.loaded != nil }
    model.toggleCapture()
    try await until("capturing") { model.snapshot.phase == .capturing }
    let loads = server.count("GET /v1/account")
    seen.journal?.onEvent(event: .account(problem: .minutesUsedUp))
    try await until("reload") { server.count("GET /v1/account") > loads }
    XCTAssertEqual(model.snapshot.banner, CaptionFailure(message: "The minutes of this period are used up."))
    XCTAssertNotNil(model.account.token, "Used-up minutes keep the sign-in.")
    seen.journal?.onEvent(event: .account(problem: .signInNeeded))
    try await until("signed out") { model.account == .signedOut() }
    XCTAssertEqual(server.token, "")
    XCTAssertEqual(model.snapshot.banner?.message, "Sign in to Doot to use cloud captions.")
    XCTAssertNil(model.snapshot.banner?.recovery, "The overlay offers its Settings button.")
    model.stop()
    try await until("ended") { !model.snapshot.phase.isActive }
  }

  func testNearLimitShowsOneNoteAtTheStartOfACloudSession() async throws {
    let server = FakeAccountServer()
    server.token = "doot_t"
    server.answer("GET /v1/account", AccountFixture.json(used: 250))
    let seen = JournalHolder()
    let model = AppModel(runner: { _, journal, ready, _ in
      seen.journal = journal
      try ready()
      while true { try journal.checkCancellation(); Thread.sleep(forTimeInterval: 0.005) }
    }, defaults: try AccountFixture.defaults(self), accounts: server.services())
    model.restoreAccount()
    try await until("loaded") { model.account.loaded != nil }
    model.toggleCapture()
    try await until("note") { model.snapshot.notice == "Few minutes are left in this period: 4 of 5 minutes used." }
    let journal = try XCTUnwrap(seen.journal)
    journal.onEvent(event: .sourceFinal(segment: 1, text: "hola"))
    journal.onEvent(event: .translation(segment: 1, committed: "hello", tentative: "", status: .final, revision: 1))
    try await until("cleared") { model.snapshot.notice == nil }
    journal.onEvent(event: .status(message: connectedStatus()))
    try await Task.sleep(for: .milliseconds(30))
    XCTAssertNil(model.snapshot.notice, "The note shows once per session.")
    model.stop()
    try await until("ended") { !model.snapshot.phase.isActive }
  }
}

/// Answers account calls from a table and stands in for the Keychain and the browser.
final class FakeAccountServer: @unchecked Sendable {
  private let lock = NSLock()
  private var answers: [String: (Int, String)] = [:]
  private var sent: [URLRequest] = []
  private var storedToken = ""
  private var openedLinks: [URL] = []

  var token: String {
    get { lock.withLock { storedToken } }
    set { lock.withLock { storedToken = newValue } }
  }
  var opened: [URL] { lock.withLock { openedLinks } }

  /// `route` is "METHOD /path". A route without an answer fails like a network that is down.
  func answer(_ route: String, status: Int = 200, _ body: String) {
    lock.withLock { answers[route] = (status, body) }
  }

  func request(_ route: String) -> URLRequest? {
    lock.withLock { sent.last { Self.route($0) == route } }
  }

  func count(_ route: String) -> Int {
    lock.withLock { sent.filter { Self.route($0) == route }.count }
  }

  private static func route(_ request: URLRequest) -> String {
    "\(request.httpMethod ?? "GET") \(request.url?.path() ?? "")"
  }

  @MainActor
  func services(web: @escaping @MainActor (URL) async throws -> URL = { _ in throw ASWebAuthenticationSessionError(.canceledLogin) }) -> AccountServices {
    let client = AccountClient(base: URL(string: "http://localhost:8787")!) { [self] request in
      let answer = lock.withLock { () -> (Int, String)? in
        sent.append(request)
        return answers[Self.route(request)]
      }
      guard let (status, body) = answer, let url = request.url,
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
      else { throw URLError(.notConnectedToInternet) }
      return (Data(body.utf8), response)
    }
    return AccountServices(
      client: client, readToken: { [self] in token }, saveToken: { [self] in token = $0 },
      webSignIn: web, openLink: { [self] url in lock.withLock { openedLinks.append(url) } })
  }
}

enum AccountFixture {
  /// An account answer; 300 s allowance and 60 s used unless changed.
  static func json(plan: String = "\"pro\"", status: String = "\"active\"", periodEnd: String = "null",
    allowance: Int = 300, used: Int = 60, access: String = "ok") -> String {
    #"{"email":"a@example.com","plan":\#(plan),"status":\#(status),"periodEnd":\#(periodEnd),"allowanceSeconds":\#(allowance),"usedSeconds":\#(used),"access":"\#(access)","plans":[{"id":"pro","name":"Pro","minutes":300,"price":"$9"}]}"#
  }

  static func defaults(_ test: XCTestCase) throws -> UserDefaults {
    let name = "doot-account-\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    test.addTeardownBlock { defaults.removePersistentDomain(forName: name) }
    return defaults
  }
}

final class JournalHolder: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: EventJournal?
  var journal: EventJournal? {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}

private final class URLBox: @unchecked Sendable {
  private let lock = NSLock()
  private var stored: URL?
  var url: URL? {
    get { lock.withLock { stored } }
    set { lock.withLock { stored = newValue } }
  }
}
