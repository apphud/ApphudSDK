import XCTest
@testable import ApphudSDK

/// Answers customer requests from a queue (the last answer repeats); every other request succeeds empty.
private final class WebHTTPClient: ApphudHttpClient {
    struct Request {
        let path: ApphudEndpoint
        let params: [String: Any]
        let retry: Bool
    }
    struct Answer {
        let success: Bool
        let data: Data?
        let error: Error?
    }
    @MainActor var requests: [Request] = []
    @MainActor var answers: [Answer] = []
    /// `true`: what waits for the registration keeps waiting, as when the registration is retried.
    nonisolated(unsafe) var registrationRetries = false
    override var canRetry: Bool { registrationRetries }
    /// `true`: customer answers wait in `heldAnswers` until the test lets them go.
    @MainActor var holdsAnswers = false
    @MainActor var heldAnswers: [() -> Void] = []

    @MainActor var customerRequests: [Request] { requests.filter { $0.path == .customers } }

    override func startRequest(path: ApphudEndpoint, apiVersion: ApphudApiVersion = .APIV4,
                               params: [String: Any]?, method: ApphudHttpMethod,
                               useDecoder: Bool = false, retry: Bool = false,
                               requestID: String? = nil, callback: ApphudHTTPResponseCallback?) {
        Task { @MainActor in
            requests.append(Request(path: path, params: params ?? [:], retry: retry))
            guard path == .customers, let answer = answers.count > 1 ? answers.removeFirst() : answers.first else {
                callback?(true, nil, nil, nil, 200, 0, 0)
                return
            }
            let send: () -> Void = { callback?(answer.success, nil, answer.data, answer.error, answer.success ? 201 : 422, 0, 0) }
            if holdsAnswers { heldAnswers.append(send) } else { send() }
        }
    }
}

private final class WebDelegate: ApphudDelegate {
    var returns: [ApphudWebPaywallReturnResult] = []
    var restores: [ApphudWebRestoreResult] = []
    func apphudDidFinishWebPaywallReturn(_ result: ApphudWebPaywallReturnResult) { returns.append(result) }
    func apphudDidFinishWebRestore(_ result: ApphudWebRestoreResult) { restores.append(result) }
}

private final class WebKeychain: ApphudKeychainStoring {
    func read(_ key: ApphudKeychainKey) -> ApphudKeychainRead { .notFound }
    func write(_ key: ApphudKeychainKey, value: String) -> Bool { true }
    func delete(_ key: ApphudKeychainKey) {}
}

private final class WebInstallRecords: ApphudInstallRecordStoring {
    private var record: ApphudInstallRecord?
    func read() -> ApphudInstallRecordRead { record.map { .found($0) } ?? .missing }
    func write(_ record: ApphudInstallRecord) -> Bool { self.record = record; return true }
}

@MainActor
final class ApphudWebPaywallTests: XCTestCase {

    private let pageURL = "https://pay.example.com/3f2c0f6e-1b7a-4c2e-9d0a-5f8b7c6d5e4f"
    private let variationID = "7c9e6679-7425-40de-944b-e07fc1f90ae7"

    // MARK: - Payload

    func testWebPaywallScreenDecodesWithoutStoredURLs() throws {
        let placement = try decodePlacement(screen: ["id": "screen", "name": "Web", "url": pageURL, "default_url": NSNull(), "urls": [String: String]()])

        XCTAssertTrue(placement.isWebPaywall)
        XCTAssertTrue(try XCTUnwrap(placement.paywall).isWebPaywall)
        XCTAssertEqual(placement.paywall?.screen?.url, pageURL)
        XCTAssertNil(placement.paywall?.screen?.paywallURL, "a web paywall never opens in the SDK's web view")
    }

    func testVisualScreenIsNoWebPaywall() throws {
        let placement = try decodePlacement(screen: ["id": "screen", "name": "Figma", "default_url": "https://screens.example.com/a", "urls": ["en": "https://screens.example.com/en"]])

        XCTAssertFalse(placement.isWebPaywall)
        XCTAssertEqual(placement.paywall?.screen?.defaultURL, "https://screens.example.com/a", "default_url decodes")
        XCTAssertNotNil(placement.paywall?.screen?.paywallURL)
    }

    func testScreenSurvivesThePlacementsCache() throws {
        let placement = try decodePlacement(screen: ["id": "screen", "url": pageURL, "default_url": "https://screens.example.com/a", "urls": [String: String]()])
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        let cached = try decoder.decode([ApphudPlacement].self, from: encoder.encode([placement]))

        XCTAssertEqual(cached.first?.paywall?.screen?.url, pageURL)
        XCTAssertEqual(cached.first?.paywall?.screen?.defaultURL, "https://screens.example.com/a")
        XCTAssertEqual(cached.first?.paywall?.variationIdentifier, variationID)
    }

    func testSubscriptionWithoutGroupAndWithManagementURLIsKept() throws {
        let user = try decodeUser(subscriptions: [subscription(groupID: nil, managementURL: "https://api.example.com/w/subscriptions/1/billing")])

        let subscription = try XCTUnwrap(user.subscriptions.first, "a web product outside every group still gives access")
        XCTAssertTrue(subscription.isActive())
        XCTAssertEqual(subscription.groupId, "")
        XCTAssertEqual(subscription.managementURL?.absoluteString, "https://api.example.com/w/subscriptions/1/billing")

        let cached = try JSONDecoder().decode(ApphudSubscription.self, from: JSONEncoder().encode(subscription))
        XCTAssertEqual(cached.managementURL, subscription.managementURL)
    }

    func testAppStoreSubscriptionHasNoManagementURL() throws {
        let user = try decodeUser(subscriptions: [subscription(groupID: "group", managementURL: nil)])

        XCTAssertNil(user.subscriptions.first?.managementURL)
        XCTAssertEqual(user.subscriptions.first?.groupId, "group")
    }

    // MARK: - URL

    func testURLCarriesTheIdsOfThePurchase() throws {
        let url = try XCTUnwrap(ApphudInternal.webPaywallURL(page: URL(string: pageURL)!, customerID: "8b1e", paywallID: "a1b2",
                                                             placementID: "e5f6", variationID: variationID, debug: false))
        let items = try queryItems(url)

        XCTAssertEqual(items["apphud_internal_id"], "8b1e")
        XCTAssertEqual(items["paywall_id"], "a1b2")
        XCTAssertEqual(items["placement_id"], "e5f6")
        XCTAssertEqual(items["variation_id"], variationID)
        XCTAssertNil(items["debug"])
        XCTAssertNil(items["apphud_user_id"], "the SDK names the customer by its internal id only")
        XCTAssertTrue(url.absoluteString.hasPrefix(pageURL + "?"))
    }

    func testURLKeepsThePageQueryAndEncodesValues() throws {
        let page = URL(string: pageURL + "?lang=en&paywall_id=stale")!
        let url = try XCTUnwrap(ApphudInternal.webPaywallURL(page: page, customerID: "a&b=c+d", paywallID: "p", placementID: "pl",
                                                             variationID: nil, debug: true))
        let items = try queryItems(url)

        XCTAssertEqual(items["lang"], "en")
        XCTAssertEqual(items["paywall_id"], "p", "the SDK's value replaces the page's")
        XCTAssertEqual(items["apphud_internal_id"], "a&b=c+d")
        XCTAssertEqual(items["debug"], "true")
        XCTAssertNil(items["variation_id"], "no variation outside an experiment")
        XCTAssertTrue(url.absoluteString.contains("a%26b%3Dc%2Bd"), url.absoluteString)
    }

    func testURLNeedsTheCustomerAndRemembersItWasBuilt() async throws {
        let (sdk, _, _) = try makeSDK()
        sdk.webPaywallURLIssuedAt = nil
        let placement = try decodePlacement(screen: ["id": "screen", "url": pageURL, "urls": [String: String]()])

        sdk.fallbackMode = true
        XCTAssertNil(sdk.webPaywallURL(placement: placement, debug: false), "fallback mode has no customer")
        sdk.fallbackMode = false
        let url = try XCTUnwrap(sdk.webPaywallURL(placement: placement, debug: false))

        XCTAssertEqual(try queryItems(url)["apphud_internal_id"], "customer-anon")
        XCTAssertEqual(try queryItems(url)["placement_id"], "placement-id")
        XCTAssertTrue(sdk.needsWebPaywallRefresh)

        let native = try decodePlacement(screen: ["id": "screen", "default_url": "https://screens.example.com/a", "urls": [String: String]()])
        XCTAssertNil(sdk.webPaywallURL(placement: native, debug: false))
    }

    func testShowOpensThePageOfThePlacement() async throws {
        let (sdk, _, _) = try makeSDK()
        sdk.webPaywallURLIssuedAt = nil
        var opened: [URL] = []
        sdk.webPaywallOpener = { opened.append($0); return true }
        sdk.placements = [try decodePlacement(screen: ["id": "screen", "url": pageURL, "urls": [String: String]()])]

        let error = await sdk.showWebPaywall(placementIdentifier: "onboarding", debug: true)

        XCTAssertNil(error)
        let url = try XCTUnwrap(opened.first)
        XCTAssertEqual(try queryItems(url)["placement_id"], "placement-id")
        XCTAssertEqual(try queryItems(url)["debug"], "true")
        XCTAssertTrue(sdk.needsWebPaywallRefresh)
    }

    func testShowRefusesWhatItCannotOpen() async throws {
        let (sdk, _, _) = try makeSDK()
        sdk.webPaywallURLIssuedAt = nil
        var opened = 0
        sdk.webPaywallOpener = { _ in opened += 1; return false }
        let web = try decodePlacement(screen: ["id": "screen", "url": pageURL, "urls": [String: String]()])
        let native = try decodePlacement(screen: ["id": "screen", "default_url": "https://screens.example.com/a", "urls": [String: String]()])

        let nativeError = await sdk.showWebPaywall(placement: native, debug: false)
        XCTAssertNotNil(nativeError)
        XCTAssertEqual(opened, 0, "a native paywall never opens in the browser")

        let notOpened = await sdk.showWebPaywall(placement: web, debug: false)
        XCTAssertNotNil(notOpened)
        XCTAssertEqual(opened, 1)
        XCTAssertNil(sdk.webPaywallURLIssuedAt, "nothing opened: no refresh window")

        sdk.webPaywallOpener = nil
        let noBrowser = await sdk.showWebPaywall(placement: web, debug: false)
        XCTAssertNotNil(noBrowser, "tvOS and watchOS have no browser")
    }

    func testRefreshWindowEnds() throws {
        let (sdk, _, _) = try makeSDK()
        sdk.webPaywallURLIssuedAt = Date().addingTimeInterval(-ApphudInternal.webPaywallRefreshWindow - 1)
        XCTAssertFalse(sdk.needsWebPaywallRefresh)
        sdk.webPaywallURLIssuedAt = Date().addingTimeInterval(60)
        XCTAssertFalse(sdk.needsWebPaywallRefresh, "a clock set back does not keep it forever")
    }

    // MARK: - Links

    func testLinksAreKnownByTheirPath() {
        XCTAssertEqual(ApphudWebLink(url: URL(string: "https://app.aphd.cc/_apphud/return?status=success")!), .paywallReturn)
        XCTAssertEqual(ApphudWebLink(url: URL(string: "https://other.example.com/_apphud/return/")!), .paywallReturn)
        XCTAssertEqual(ApphudWebLink(url: URL(string: "myapp://app.aphd.cc/_apphud/return?status=success")!), .paywallReturn)
        XCTAssertEqual(ApphudWebLink(url: URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=abc--def")!), .restore(token: "abc--def"))
        XCTAssertNil(ApphudWebLink(url: URL(string: "https://app.aphd.cc/_apphud/open/key?aph_user_id=web")!), "a Flows link stays attribution")
        XCTAssertNil(ApphudWebLink(url: URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=")!))
        XCTAssertNil(ApphudWebLink(url: URL(string: "https://app.aphd.cc/promo?restore_token=abc")!))
        XCTAssertNil(ApphudWebLink(url: URL(string: "https://app.aphd.cc/_apphud/returns")!))
    }

    func testRestoreTokenNeverReachesALog() {
        let body = #"{"from_web2web" : true, "restore_token" : "eyJhbGciOi--abc123", "api_key" : "key"}"#
        let redacted = ApphudHttpClient.redactingSecrets(body)
        XCTAssertFalse(redacted.contains("eyJhbGciOi"), redacted)
        XCTAssertTrue(redacted.contains(#""restore_token" : "[FILTERED]""#), redacted)
        XCTAssertTrue(redacted.contains(#""api_key" : "key""#))

        let link = ApphudHttpClient.redactingSecrets("https://a.b/_apphud/open/k?restore_token=eyJ--x&x=1")
        XCTAssertEqual(link, "https://a.b/_apphud/open/k?restore_token=[FILTERED]&x=1")
    }

    // MARK: - Return

    func testReturnUpdatesTheCustomerUntilPremiumAppears() async throws {
        let (sdk, client, delegate) = try makeSDK()
        sdk.webPaywallURLIssuedAt = Date()
        client.answers = [answer(premium: false), answer(premium: true)]

        let result = await sdk.handleWebPaywallReturn()

        guard case .success(let user) = result else { return XCTFail("\(result)") }
        XCTAssertFalse(user.subscriptions.isEmpty)
        XCTAssertTrue(sdk.isPremium)
        XCTAssertEqual(client.customerRequests.count, 2)
        XCTAssertEqual(delegate.returns.count, 1)
        XCTAssertNil(sdk.webPaywallURLIssuedAt, "the purchase is there: no more refreshes on becoming active")
    }

    func testReturnIsPendingWhenThePurchaseIsNotInApphudYet() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: false)]

        let result = await sdk.handleWebPaywallReturn()

        guard case .pending = result else { return XCTFail("\(result)") }
        XCTAssertEqual(client.customerRequests.count, 1 + sdk.webPaywallReturnDelays.count)
        XCTAssertEqual(delegate.returns.count, 1)
    }

    func testReturnFailsWhenNoUpdateGoesThrough() async throws {
        let (sdk, client, _) = try makeSDK()
        client.answers = [WebHTTPClient.Answer(success: false, data: nil, error: ApphudError(message: "offline"))]

        let result = await sdk.handleWebPaywallReturn()

        guard case .failed = result else { return XCTFail("\(result)") }
    }

    func testADoubleTapJoinsTheReturnInProgress() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: false), answer(premium: true)]

        async let first = sdk.handleWebPaywallReturn()
        async let second = sdk.handleWebPaywallReturn()
        let results = await [first, second]

        for result in results {
            guard case .success = result else { return XCTFail("\(result)") }
        }
        XCTAssertEqual(client.customerRequests.count, 2)
        XCTAssertEqual(delegate.returns.count, 1)
    }

    func testOpenedReturnLinkIsNoAttribution() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true)]

        sdk.handleOpenURL(URL(string: "https://app.aphd.cc/_apphud/return?status=success")!)
        let finished = await until { delegate.returns.count == 1 }

        XCTAssertTrue(finished)
        XCTAssertFalse(client.requests.contains { $0.path == .attributionDeeplink })
        XCTAssertTrue(sdk.handleWebPaywallReturn(url: URL(string: "https://app.aphd.cc/_apphud/return")!, completion: nil))
        XCTAssertFalse(sdk.handleWebPaywallReturn(url: URL(string: "https://app.aphd.cc/promo")!, completion: nil))
    }

    func testBecomingActiveAfterTheBrowserUpdatesTheCustomer() async throws {
        let (sdk, client, _) = try makeSDK()
        client.answers = [answer(premium: true)]

        sdk.refreshAfterWebPaywallIfNeeded(firstActivation: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(client.customerRequests.isEmpty, "no web paywall was opened")

        sdk.webPaywallURLIssuedAt = Date()
        sdk.refreshAfterWebPaywallIfNeeded(firstActivation: true)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(client.customerRequests.isEmpty, "a launch registers the customer itself")

        sdk.refreshAfterWebPaywallIfNeeded(firstActivation: false)
        let refreshed = await until { sdk.isPremium }
        XCTAssertTrue(refreshed)
        let windowClosed = await until { sdk.webPaywallURLIssuedAt == nil }
        XCTAssertTrue(windowClosed, "the purchase is there: no more refreshes on becoming active")
        sdk.refreshAfterWebPaywallIfNeeded(firstActivation: false)
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(client.customerRequests.count, 1, "at most one update every few seconds")
    }

    func testReturnEndsOnALogout() async throws {
        let (sdk, client, delegate) = try makeSDK()
        sdk.webPaywallReturnDelays = [0.3, 0.3]
        client.answers = [answer(premium: false)]

        let task = Task { await sdk.handleWebPaywallReturn() }
        let firstSent = await until { client.customerRequests.count == 1 }
        XCTAssertTrue(firstSent)
        sdk.receiptSessionGeneration = UUID() // what a logout does
        let result = await task.value

        guard case .failed = result else { return XCTFail("\(result)") }
        XCTAssertEqual(client.customerRequests.count, 1, "no update for the user after the logout")
        XCTAssertEqual(delegate.returns.count, 1)
    }

    func testReturnEndsOnALogoutOfIdentityVersion1() async throws {
        let (sdk, client, _) = try makeSDK()
        sdk.identityVersion = .v1
        sdk.currentDeviceID = "DEVICE-1"
        sdk.webPaywallReturnDelays = [0.3, 0.3]
        client.answers = [answer(premium: false)]

        let task = Task { await sdk.handleWebPaywallReturn() }
        let firstSent = await until { client.customerRequests.count == 1 }
        XCTAssertTrue(firstSent)
        XCTAssertEqual(client.customerRequests.first?.params["device_id"] as? String, "DEVICE-1")
        sdk.currentDeviceID = "" // the start of a version 1 logout
        let result = await task.value

        guard case .failed = result else { return XCTFail("\(result)") }
        XCTAssertEqual(client.customerRequests.count, 1)
    }

    func testReturnOfIdentityVersion1FindsThePurchase() async throws {
        let (sdk, client, _) = try makeSDK()
        sdk.identityVersion = .v1
        sdk.currentDeviceID = "DEVICE-1"
        client.answers = [answer(premium: false), answer(premium: true)]

        let result = await sdk.handleWebPaywallReturn()

        guard case .success = result else { return XCTFail("\(result)") }
        XCTAssertEqual(client.customerRequests.count, 2)
    }

    func testReturnStopsAtItsTimeoutAndDoesNotRetryEachUpdate() async throws {
        let (sdk, client, _) = try makeSDK()
        sdk.webPaywallReturnTimeout = 0
        client.answers = [answer(premium: false)]

        let result = await sdk.handleWebPaywallReturn()

        guard case .pending = result else { return XCTFail("\(result)") }
        XCTAssertEqual(client.customerRequests.count, 1)
        XCTAssertEqual(client.customerRequests.first?.retry, false, "the loop is the retry")
    }

    func testNotStartedSDKAnswersAtOnce() async throws {
        let (sdk, _, delegate) = try makeSDK()
        sdk.httpClient = nil

        guard case .failed = await sdk.refreshCustomerForWebPaywall() else { return XCTFail("a refresh") }
        let result = await sdk.webRestore(attributionData: ["restore_token": "token"])
        XCTAssertEqual(describe(result), "failed")
        XCTAssertEqual(delegate.restores.count, 1)
    }

    // MARK: - Restore

    func testOneLinkTakenTwiceRestoresOnce() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]
        let link = URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=secret-token")!

        sdk.handleOpenURL(link)
        let result = await sdk.webRestore(url: link)
        let callback: Bool = await withCheckedContinuation { continuation in
            sdk.tryWebAttribution(attributionData: ["restore_token": "other-token"]) { success, _ in continuation.resume(returning: success) }
        }

        XCTAssertEqual(describe(result), "restored")
        XCTAssertTrue(callback)
        let tokens = client.customerRequests.compactMap { $0.params["restore_token"] as? String }
        XCTAssertEqual(tokens, ["secret-token", "other-token"], "one request per token")
        XCTAssertEqual(delegate.restores.map(describe), ["restored", "restored"], "one result per token, no failure")
    }

    func testAppTakesTheLinkWhenAutomaticRestoreIsOff() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]
        sdk.autoRestoreWebPurchases = false
        let link = URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=secret-token")!

        sdk.handleOpenURL(link)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(client.requests.isEmpty, "no restore and no attribution")
        XCTAssertTrue(delegate.restores.isEmpty)

        let result = await sdk.webRestore(url: link)
        XCTAssertEqual(describe(result), "restored")
        XCTAssertEqual(client.customerRequests.compactMap { $0.params["restore_token"] as? String }, ["secret-token"])
    }

    func testALinkBeforeStartWaitsForTheRegistration() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]
        let user = sdk.currentUser
        sdk.currentUser = nil
        sdk.httpClient = nil

        sdk.handleOpenURL(URL(string: "apphudtestapp://app.aphd.cc/_apphud/open/key?restore_token=secret-token")!)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertTrue(client.requests.isEmpty)
        XCTAssertTrue(delegate.restores.isEmpty, "the link waits, it does not fail")

        // `Apphud.start` registered the user.
        sdk.httpClient = client
        sdk.currentUser = user
        sdk.performAllUserRegisteredBlocks()

        let restored = await until { delegate.restores.count == 1 }
        XCTAssertTrue(restored)
        XCTAssertEqual(delegate.restores.map(describe), ["restored"])
        XCTAssertEqual(client.customerRequests.compactMap { $0.params["restore_token"] as? String }, ["secret-token"])
    }

    func testRestoreWaitingForTheRegistrationEndsOnALogout() async throws {
        let (sdk, client, _) = try makeSDK()
        client.registrationRetries = true
        sdk.currentUser = nil // the registration of `Apphud.start` goes on

        let restore = Task { await sdk.webRestore(attributionData: ["restore_token": "token"]) }
        let waits = await until { sdk.pendingUserRegistrationCallbackCount == 1 }
        XCTAssertTrue(waits)
        await sdk.logout(anonymousID: "anon-2")
        let result = await restore.value

        XCTAssertEqual(describe(result), "failed")
        XCTAssertTrue(client.customerRequests.isEmpty, "the link was for the user who logged out")
    }

    func testRestoreWaitingForTheRegistrationEndsOnALogoutOfIdentityVersion1() async throws {
        let (sdk, client, _) = try makeSDK()
        client.registrationRetries = true
        sdk.identityVersion = .v1
        sdk.currentDeviceID = "DEVICE-1"
        sdk.currentUser = nil

        let restore = Task { await sdk.webRestore(attributionData: ["restore_token": "token"]) }
        let waits = await until { sdk.pendingUserRegistrationCallbackCount == 1 }
        XCTAssertTrue(waits)
        // A version 1 logout, without its Keychain reset: the device id goes, then what waits is answered.
        sdk.currentDeviceID = ""
        sdk.performAllUserFailedBlocks()
        let result = await restore.value

        XCTAssertEqual(describe(result), "failed")
        XCTAssertTrue(client.customerRequests.isEmpty)
    }

    func testRestoreAnsweredAfterALogoutOfIdentityVersion1IsNotApplied() async throws {
        let (sdk, client, _) = try makeSDK()
        sdk.identityVersion = .v1
        sdk.currentDeviceID = "DEVICE-1"
        sdk.v1UserID = "USER-1"
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]
        client.holdsAnswers = true

        let restore = Task { await sdk.webRestore(attributionData: ["restore_token": "token"]) }
        let sent = await until { client.heldAnswers.count == 1 }
        XCTAssertTrue(sent)
        sdk.currentDeviceID = "" // the start of a version 1 logout
        sdk.receiptSessionGeneration = UUID()
        client.heldAnswers.removeFirst()()
        let result = await restore.value

        XCTAssertEqual(describe(result), "failed")
        XCTAssertNotEqual(sdk.currentUser?.userId, "buyer", "the customer of the restore is not taken")
        XCTAssertNotEqual(sdk.v1UserID, "buyer")
    }

    func testRestoreByEmailIsAnsweredOnALogout() async throws {
        for version in [ApphudIdentityVersion.v2, .v1] {
            let (sdk, client, _) = try makeSDK()
            client.registrationRetries = true
            sdk.identityVersion = version
            sdk.currentDeviceID = "DEVICE-1"
            sdk.currentUser = nil
            let box = ResultBox()

            Task { @MainActor in box.result = await sdk.webRestore(attributionData: ["email": "buyer@example.com"]) }
            let waits = await until { sdk.pendingUserRegistrationCallbackCount == 1 }
            XCTAssertTrue(waits, "\(version)")
            if version == .v2 {
                await sdk.logout(anonymousID: "anon-2")
            } else {
                sdk.currentDeviceID = ""
                sdk.performAllUserFailedBlocks()
            }
            let answered = await until { box.result != nil }

            XCTAssertTrue(answered, "an awaiting caller must not hang: \(version)")
            XCTAssertEqual(box.result.map(describe), "failed", "\(version)")
            XCTAssertTrue(client.customerRequests.isEmpty, "\(version)")
        }
    }

    func testTellsARestoreLink() {
        XCTAssertTrue(Apphud.isWebRestoreLink(URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=t")!))
        XCTAssertTrue(Apphud.isWebRestoreLink(URL(string: "app://app.aphd.cc/_apphud/open/key/?restore_token=t")!))
        XCTAssertFalse(Apphud.isWebRestoreLink(URL(string: "https://app.aphd.cc/_apphud/open/key?aph_user_id=u")!))
        XCTAssertFalse(Apphud.isWebRestoreLink(URL(string: "https://app.aphd.cc/_apphud/return?status=success")!))
    }

    func testAttributionNeverGetsARestoreToken() throws {
        let (sdk, _, _) = try makeSDK()

        let params = sdk.deeplinkAttributionParams(url: URL(string: "https://app.aphd.cc/_apphud/open?restore_token=secret&utm=a%20b")!)
        XCTAssertEqual(params["url"] as? String, "https://app.aphd.cc/_apphud/open?utm=a%20b")

        let only = sdk.deeplinkAttributionParams(url: URL(string: "myapp://_apphud/open/key?restore_token=secret")!)
        XCTAssertEqual(only["url"] as? String, "myapp://_apphud/open/key")

        let plain = sdk.deeplinkAttributionParams(url: URL(string: "https://app.aphd.cc/promo?aph_user_id=web")!)
        XCTAssertEqual(plain["url"] as? String, "https://app.aphd.cc/promo?aph_user_id=web")
    }

    func testRestoreByTokenAdoptsThePurchaseCustomer() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]

        let result = await sdk.webRestore(url: URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=secret-token")!)

        guard case .restored(let user) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(user.userId, "buyer")
        XCTAssertEqual(sdk.identity.userID, "buyer")
        let params = try XCTUnwrap(client.customerRequests.first?.params)
        XCTAssertEqual(params["from_web2web"] as? Bool, true)
        XCTAssertEqual(params["restore_token"] as? String, "secret-token")
        XCTAssertNil(params["email"])
        XCTAssertEqual(delegate.restores.count, 1)
    }

    func testOpenedRestoreLinkRestoresWithoutAttribution() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [answer(premium: true, customerID: "buyer-customer", userID: "buyer")]

        sdk.handleOpenURL(URL(string: "https://app.aphd.cc/_apphud/open/key?restore_token=secret-token")!)
        let finished = await until { delegate.restores.count == 1 }

        XCTAssertTrue(finished)
        XCTAssertFalse(client.requests.contains { $0.path == .attributionDeeplink }, "the token is a secret")
    }

    func testRestoreAnswersOfTheBackend() async throws {
        let cases: [(code: String, meta: [String: Any]?, expected: String)] = [
            ("restore_link_expired", ["email": "j***@gmail.com"], "checkEmail(j***@gmail.com)"),
            ("restore_link_expired", nil, "failed"),
            ("restore_link_invalid", nil, "failed"),
            ("restore_belongs_to_other_user", nil, "belongsToOtherUser")
        ]
        for testCase in cases {
            let (sdk, client, _) = try makeSDK()
            client.answers = [failure(code: testCase.code, meta: testCase.meta)]

            let result = await sdk.webRestore(attributionData: ["restore_token": "token"])

            XCTAssertEqual(describe(result), testCase.expected, testCase.code)
            XCTAssertNil(sdk.identity.userID, "nothing changed on this device")
        }
    }

    func testRestoreByEmailAsksToCheckTheEmail() async throws {
        let (sdk, client, delegate) = try makeSDK()
        client.answers = [failure(code: "restore_link_sent", meta: nil, id: "email")]

        let result = await sdk.webRestore(attributionData: ["email": "buyer@example.com"])

        XCTAssertEqual(describe(result), "checkEmail(buyer@example.com)")
        XCTAssertEqual(client.customerRequests.first?.params["email"] as? String, "buyer@example.com")
        XCTAssertTrue(delegate.restores.isEmpty, "the delegate hears about restore links only")
    }

    func testCallbackAPITakesARestoreToken() async throws {
        let (sdk, client, _) = try makeSDK()
        client.answers = [failure(code: "restore_link_expired", meta: ["email": "j***@gmail.com"])]

        let success: Bool = await withCheckedContinuation { continuation in
            sdk.tryWebAttribution(attributionData: ["restore_token": "token"]) { success, _ in continuation.resume(returning: success) }
        }

        XCTAssertFalse(success)
        XCTAssertEqual(client.customerRequests.first?.params["restore_token"] as? String, "token")
    }

    func testIdentityVersion1SendsTheTokenWithTheDeviceID() async throws {
        let (sdk, client, _) = try makeSDK()
        sdk.identityVersion = .v1
        sdk.currentDeviceID = "DEVICE-1"
        sdk.v1UserID = "USER-1"
        client.answers = [failure(code: "restore_belongs_to_other_user", meta: nil)]

        let result = await sdk.webRestore(attributionData: ["restore_token": "token"])

        XCTAssertEqual(describe(result), "belongsToOtherUser")
        let params = try XCTUnwrap(client.customerRequests.first?.params)
        XCTAssertEqual(params["device_id"] as? String, "DEVICE-1")
        XCTAssertEqual(params["restore_token"] as? String, "token")
        XCTAssertEqual(params["from_web2web"] as? Bool, true)
    }

    func testBackendErrorKeepsItsCodeAndMeta() throws {
        let error = ApphudHttpClient.shared.parseError(["errors": [["id": "restore_token", "title": "expired",
                                                                    "code": "restore_link_expired", "meta": ["email": "j***@gmail.com"]]]])
        let apphudError = try XCTUnwrap(error as? ApphudError)

        XCTAssertEqual(apphudError.apiErrorCode, "restore_link_expired")
        XCTAssertEqual(apphudError.apiErrorMeta?["email"] as? String, "j***@gmail.com")
        XCTAssertEqual(apphudError.localizedDescription, "restore_token expired")
    }

    /// An App Store build hands a customer response to the decoder, not to JSON: a 422 still keeps its code.
    func testFailureKeepsItsCodeWhereASuccessGoesToTheDecoder() throws {
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1/customers"))
        let request = URLRequest(url: url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 422, httpVersion: nil, headerFields: nil))
        let body = try JSONSerialization.data(withJSONObject: ["errors": [["id": "restore_token", "title": "expired", "code": "restore_link_expired",
                                                                         "meta": ["email": "j***@gmail.com"]]]])

        let parsed = ApphudHttpClient.shared.parseResponse(request: request, httpResponse: response, data: body, parseJson: false)

        let error = try XCTUnwrap(parsed.3 as? ApphudError)
        XCTAssertEqual(error.apiErrorCode, "restore_link_expired")
        XCTAssertEqual(describe(ApphudInternal.webRestoreResult(error: error, email: nil)), "checkEmail(j***@gmail.com)")

        let untitled = try JSONSerialization.data(withJSONObject: ["errors": [["code": "restore_belongs_to_other_user"]]])
        let second = ApphudHttpClient.shared.parseResponse(request: request, httpResponse: response, data: untitled, parseJson: false)
        XCTAssertEqual((second.3 as? ApphudError)?.apiErrorCode, "restore_belongs_to_other_user", "no title, the code still counts")
    }

    // MARK: - Helpers

    @MainActor private final class ResultBox {
        var result: ApphudWebRestoreResult?
    }

    private func makeSDK() throws -> (ApphudInternal, WebHTTPClient, WebDelegate) {
        let fileNames = [ApphudUserCacheKey, ApphudPaywallsCacheKey, ApphudPlacementsCacheKey]
        let base = try XCTUnwrap(FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first)
        let files = fileNames.map { base.appendingPathComponent($0) }.map { ($0, try? Data(contentsOf: $0)) }
        let standardKeys = ["swizzlePaymentDisabledKey", "lastUserUpdatedAt"]
        let savedDefaults = standardKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        let originalSession = ApphudSession.shared

        let name = "ApphudWebPaywallTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        ApphudSession.shared = ApphudSession(defaults: defaults, notificationCenter: NotificationCenter(), canPersist: { false })

        let sdk = ApphudInternal()
        sdk.didHandleBecomeActive = true
        sdk.identityVersion = .v2
        sdk.identityStore = ApphudIdentityStore(defaults: defaults, keychain: WebKeychain(), installRecords: WebInstallRecords())
        sdk.identity = try XCTUnwrap(sdk.identityStore.resolve(ApphudSuppliedIDs(anonymousID: "anon", installationID: "install"))).identity
        sdk.identityStore.markSynced()
        sdk.webPaywallDefaults = defaults
        sdk.webPaywallReturnDelays = [0.01, 0.01, 0.01, 0.01]
        sdk.currentUser = try decodeUser(subscriptions: [])
        let client = WebHTTPClient()
        sdk.httpClient = client
        let delegate = WebDelegate()
        sdk.delegate = delegate

        addTeardownBlock { @MainActor in
            NSObject.cancelPreviousPerformRequests(withTarget: sdk)
            for (url, data) in files {
                if let data { try? data.write(to: url, options: .atomic) } else { try? FileManager.default.removeItem(at: url) }
            }
            savedDefaults.forEach { key, value in
                if let value { UserDefaults.standard.set(value, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
            }
            ApphudSession.shared = originalSession
            defaults.removePersistentDomain(forName: name)
        }
        return (sdk, client, delegate)
    }

    private func decodePlacement(screen: [String: Any]) throws -> ApphudPlacement {
        let paywall: [String: Any] = ["id": "paywall-id", "name": "Web", "identifier": "web", "default": false,
                                      "variation_identifier": variationID, "items": [Any](), "screen": screen]
        let placement: [String: Any] = ["id": "placement-id", "identifier": "onboarding", "paywalls": [paywall]]
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(ApphudPlacement.self, from: JSONSerialization.data(withJSONObject: placement))
    }

    private func subscription(groupID: String?, managementURL: String?) -> [String: Any] {
        [
            "id": UUID().uuidString, "kind": "autorenewable", "status": "regular", "product_id": "web.monthly",
            "expires_at": Date().addingTimeInterval(86_400).apphudIsoString, "started_at": Date().apphudIsoString,
            "cancelled_at": NSNull(), "in_retry_billing": false, "autorenew_enabled": true,
            "introductory_activated": false, "environment": "sandbox", "local": false,
            "group_id": groupID ?? NSNull(), "management_url": managementURL ?? NSNull(), "platform": "web"
        ]
    }

    private func customerJSON(premium: Bool, customerID: String = "customer-anon", userID: String = "anon") -> [String: Any] {
        ["id": customerID, "user_id": userID,
         "subscriptions": premium ? [subscription(groupID: nil, managementURL: "https://api.example.com/w/subscriptions/1/billing")] : []]
    }

    private func decodeUser(subscriptions: [[String: Any]]) throws -> ApphudUser {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let json: [String: Any] = ["id": "customer-anon", "user_id": "anon", "subscriptions": subscriptions]
        return try decoder.decode(ApphudUser.self, from: JSONSerialization.data(withJSONObject: json))
    }

    private func answer(premium: Bool, customerID: String = "customer-anon", userID: String = "anon") -> WebHTTPClient.Answer {
        let json: [String: Any] = ["data": ["results": customerJSON(premium: premium, customerID: customerID, userID: userID)]]
        return WebHTTPClient.Answer(success: true, data: try? JSONSerialization.data(withJSONObject: json), error: nil)
    }

    private func failure(code: String, meta: [String: Any]?, id: String = "restore_token") -> WebHTTPClient.Answer {
        var error: [String: Any] = ["id": id, "title": "title", "code": code]
        if let meta { error["meta"] = meta }
        return WebHTTPClient.Answer(success: false, data: nil, error: ApphudHttpClient.shared.parseError(["errors": [error]]))
    }

    private func queryItems(_ url: URL) throws -> [String: String] {
        let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
    }

    private func describe(_ result: ApphudWebRestoreResult) -> String {
        switch result {
        case .restored: return "restored"
        case .checkEmail(let email): return "checkEmail(\(email ?? "nil"))"
        case .belongsToOtherUser: return "belongsToOtherUser"
        case .failed: return "failed"
        }
    }

    private func until(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 10_000_000) }
        return condition()
    }
}
