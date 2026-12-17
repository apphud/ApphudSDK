//
//  ApphudInternal+WebPaywall.swift
//  ApphudSDK
//

import Foundation
#if os(iOS) || os(visionOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// A service link of an app's deeplink subdomain, `https://<subdomain>.<landing domain>/_apphud/…` (or the app's
/// URI scheme on Android). Known by its path only: every app has its own host.
internal enum ApphudWebLink: Equatable {
    /// `/_apphud/return?status=success`: the web paywall page sends the buyer back to the app.
    case paywallReturn
    /// `/_apphud/open/<store key>?restore_token=…`: the one-time restore link of a web purchase email.
    case restore(token: String)

    static let restoreTokenKey = "restore_token"
    static let returnPath = "/_apphud/return"
    static let openPathPrefix = "/_apphud/open/"

    /// `nil` for any other link, an `/_apphud/open/` link without a token too: Flows links take that path, and they
    /// keep going to deep link attribution.
    init?(url: URL) {
        var path = url.path
        while path.count > 1 && path.hasSuffix("/") { path.removeLast() }

        if path == Self.returnPath {
            self = .paywallReturn
        } else if path.hasPrefix(Self.openPathPrefix), let token = Self.restoreToken(in: url) {
            self = .restore(token: token)
        } else {
            return nil
        }
    }

    static func restoreToken(in url: URL) -> String? {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        guard let token = items.first(where: { $0.name == restoreTokenKey })?.value, !token.isEmpty else { return nil }
        return token
    }

    /// The link without its `restore_token`: a link the SDK does not know as a restore (another path) still never
    /// takes the secret to deep link attribution.
    static func removingRestoreToken(from url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.percentEncodedQueryItems,
              items.contains(where: { $0.name == restoreTokenKey }) else { return url }
        let kept = items.filter { $0.name != restoreTokenKey }
        components.percentEncodedQueryItems = kept.isEmpty ? nil : kept
        return components.url ?? url
    }
}

/// The outcome of one customer update after a web paywall.
internal enum ApphudWebPaywallRefresh {
    case updated
    case failed(Error)
    /// A logout or an identify came in between: the response is not this user's.
    case userChanged(Error)
}

extension ApphudInternal {

    static let webPaywallURLIssuedKey = "com.apphud.web_paywall_url_issued_at"
    /// How long after the SDK built a web paywall URL it refreshes the customer when the app becomes active.
    static let webPaywallRefreshWindow: TimeInterval = 3600
    /// The least time between two refreshes on becoming active.
    static let webPaywallForegroundRefreshInterval: TimeInterval = 10

    // MARK: - URL

    /// The web paywall page of the placement with the ids the page sells by; `nil` without a web paywall or a
    /// registered customer. Built anew each time: the customer id changes on logout and on a restore.
    @MainActor
    internal func webPaywallURL(placement: ApphudPlacement, debug: Bool) -> URL? {
        guard let paywall = placement.paywall, let page = paywall.screen?.webPageURL else {
            apphudLog("Placement \(placement.identifier) has no web paywall", forceDisplay: true)
            return nil
        }
        guard !fallbackMode, let customerID = currentUser?.internalId, !customerID.isEmpty else {
            apphudLog("A web paywall URL needs the customer from Apphud: try again once the user is loaded", forceDisplay: true)
            return nil
        }
        guard let url = Self.webPaywallURL(page: page, customerID: customerID, paywallID: paywall.id,
                                           placementID: placement.id, variationID: paywall.variationIdentifier,
                                           debug: debug) else {
            apphudLog("Invalid web paywall address of placement \(placement.identifier)", forceDisplay: true)
            return nil
        }
        webPaywallURLIssuedAt = Date()
        return url
    }

    /// `variationID` is the experiment variation of the placement's paywall: a UUID, which only `placements` carry
    /// (the flat `paywalls` list has the paywall's string identifier there). The page's own query stays.
    internal static func webPaywallURL(page: URL, customerID: String, paywallID: String, placementID: String,
                                       variationID: String?, debug: Bool) -> URL? {
        guard var components = URLComponents(url: page, resolvingAgainstBaseURL: false) else { return nil }

        var params: [(String, String)] = [
            ("apphud_internal_id", customerID),
            ("paywall_id", paywallID),
            ("placement_id", placementID)
        ]
        if let variationID, !variationID.isEmpty {
            params.append(("variation_id", variationID))
        }
        if debug {
            params.append(("debug", "true"))
        }

        // URLQueryItem leaves `&`, `=` and `+` in a value as they are: encode them too.
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#/")
        let names = Set(params.map(\.0))
        var items = (components.percentEncodedQueryItems ?? []).filter { !names.contains($0.name) }
        items += params.map { name, value in
            URLQueryItem(name: name, value: value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
        }
        components.percentEncodedQueryItems = items
        return components.url
    }

    // MARK: - Show

    /// The default browser. Not a web view, nor `SFSafariViewController`: Apple Pay and the return link need the
    /// browser itself.
    static var systemWebPaywallOpener: (@MainActor (URL) async -> Bool)? {
        #if os(iOS) || os(visionOS)
        return { url in await UIApplication.shared.open(url) }
        #elseif os(macOS)
        return { url in NSWorkspace.shared.open(url) }
        #else
        return nil
        #endif
    }

    /// Opens the web paywall of the placement in the external browser; `nil` when it opened.
    @MainActor
    internal func showWebPaywall(placement: ApphudPlacement, debug: Bool) async -> ApphudError? {
        guard let opener = webPaywallOpener else {
            return ApphudError(message: "Web paywalls open in the browser, which this platform does not have")
        }
        guard placement.isWebPaywall else {
            apphudLog("Placement \(placement.identifier) has no web paywall", forceDisplay: true)
            return ApphudError(message: "Placement \(placement.identifier) has no web paywall")
        }
        let issuedBefore = webPaywallURLIssuedAt
        guard let url = webPaywallURL(placement: placement, debug: debug) else {
            return ApphudError(message: "No web paywall URL for placement \(placement.identifier): the user is not loaded yet")
        }
        guard await opener(url) else {
            // Nothing opened: no refresh window for it.
            webPaywallURLIssuedAt = issuedBefore
            apphudLog("The system did not open the web paywall of placement \(placement.identifier)", forceDisplay: true)
            return ApphudError(message: "The system did not open the web paywall page")
        }
        apphudLog("Opened the web paywall of placement \(placement.identifier)")
        return nil
    }

    /// The placement from those loaded, else from the placements loaded now, as `Apphud.placement(_:)` does.
    @MainActor
    internal func showWebPaywall(placementIdentifier: String, debug: Bool) async -> ApphudError? {
        var placement = placements.first { $0.identifier == placementIdentifier }
        if placement == nil {
            placement = await withCheckedContinuation { continuation in
                fetchOfferingsFull { _ in
                    Task { @MainActor in
                        continuation.resume(returning: self.placements.first { $0.identifier == placementIdentifier })
                    }
                }
            }
        }
        guard let placement else {
            apphudLog("No placement \(placementIdentifier)", forceDisplay: true)
            return ApphudError(message: "No placement \(placementIdentifier)")
        }
        return await showWebPaywall(placement: placement, debug: debug)
    }

    // MARK: - Refresh after the browser

    /// When the SDK last built a web paywall URL: until the window passes, a launch does not skip registration and
    /// becoming active refreshes the customer, so a purchase shows even if the user came back without the return link.
    internal var webPaywallURLIssuedAt: Date? {
        get { webPaywallDefaults.object(forKey: Self.webPaywallURLIssuedKey) as? Date }
        set {
            if let newValue {
                webPaywallDefaults.set(newValue, forKey: Self.webPaywallURLIssuedKey)
            } else {
                webPaywallDefaults.removeObject(forKey: Self.webPaywallURLIssuedKey)
            }
        }
    }

    internal var needsWebPaywallRefresh: Bool {
        guard let issuedAt = webPaywallURLIssuedAt else { return false }
        let age = Date().timeIntervalSince(issuedAt)
        return age >= 0 && age <= Self.webPaywallRefreshWindow
    }

    /// `firstActivation`: the launch registers the customer anyway, not skipped while `needsWebPaywallRefresh`.
    @MainActor
    internal func refreshAfterWebPaywallIfNeeded(firstActivation: Bool) {
        guard needsWebPaywallRefresh else {
            if webPaywallURLIssuedAt != nil { webPaywallURLIssuedAt = nil }
            return
        }
        guard !firstActivation, webPaywallReturnTask == nil, currentUser != nil, !isRegisteringUser else { return }
        if let last = webPaywallForegroundRefreshAt,
           Date().timeIntervalSince(last) < Self.webPaywallForegroundRefreshInterval { return }
        webPaywallForegroundRefreshAt = Date()

        apphudLog("Back from a web paywall: updating the customer")
        Task { @MainActor in
            if case .updated = await self.refreshCustomerForWebPaywall(), self.isPremium {
                self.webPaywallURLIssuedAt = nil
            }
        }
    }

    // MARK: - Return link

    /// `true` when the link is a web paywall return: the SDK then updates the customer and reports the result to
    /// `completion` and to the delegate.
    @MainActor
    internal func handleWebPaywallReturn(url: URL, completion: ((ApphudWebPaywallReturnResult) -> Void)?) -> Bool {
        guard ApphudWebLink(url: url) == .paywallReturn else { return false }
        Task { @MainActor in
            let result = await self.handleWebPaywallReturn()
            completion?(result)
        }
        return true
    }

    /// One return at a time: a second return link (a double tap) gets the result of the one in progress.
    @MainActor
    internal func handleWebPaywallReturn() async -> ApphudWebPaywallReturnResult {
        if let task = webPaywallReturnTask {
            return await task.value
        }
        let task = Task { @MainActor in
            await self.runWebPaywallReturn()
        }
        webPaywallReturnTask = task
        let result = await task.value
        if webPaywallReturnTask == task {
            webPaywallReturnTask = nil
        }
        return result
    }

    /// Updates the customer until the user has premium access: the page may have shown success before the purchase
    /// reached Apphud, which a webhook then finishes. Pauses: `webPaywallReturnDelays`; no update starts after
    /// `webPaywallReturnTimeout`. A logout or another user ends it with `.failed`.
    @MainActor
    private func runWebPaywallReturn() async -> ApphudWebPaywallReturnResult {
        apphudLog("Back from a web paywall by its return link", forceDisplay: true)
        // Taken before the wait: a logout while waiting answers the wait and is caught.
        let generation = receiptSessionGeneration
        await waitForUserRegistration()
        let context = userResponseContext()
        let started = Date()

        var updated = false
        var lastError: Error?
        var result: ApphudWebPaywallReturnResult?

        for delay in [0] + webPaywallReturnDelays {
            if delay > 0 {
                guard Date().timeIntervalSince(started) + delay <= webPaywallReturnTimeout else { break }
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
            guard isSameWebPaywallUser(generation: generation, context: context) else {
                result = .failed(Self.webPaywallUserChanged)
                break
            }
            // The loop is the retry: one attempt per update keeps the return near the time it waits for.
            switch await refreshCustomerForWebPaywall(retry: false) {
            case .updated:
                updated = true
                if isPremium, let user = currentUser {
                    result = .success(user)
                }
            case .failed(let error):
                lastError = error
            case .userChanged(let error):
                result = .failed(error)
            }
            if result == nil, !isSameWebPaywallUser(generation: generation, context: context) {
                result = .failed(Self.webPaywallUserChanged)
            }
            if result != nil { break }
        }

        let final = result ?? (updated ? .pending : .failed(lastError ?? ApphudError(message: "Failed to update the customer")))
        if case .success = final {
            webPaywallURLIssuedAt = nil
        }
        apphudLog("Web paywall return finished: \(final)")
        delegate?.apphudDidFinishWebPaywallReturn(final)
        return final
    }

    static var webPaywallUserChanged: ApphudError {
        ApphudError(message: "The user changed while the customer was updated after a web paywall")
    }

    /// No logout and no other user since `generation` and `context` were taken. Identity version 1 has no context:
    /// the generation changes at the end of its logout, the device id goes at its start.
    @MainActor
    private func isSameWebPaywallUser(generation: UUID, context: ApphudIdentityContext?) -> Bool {
        receiptSessionGeneration == generation && isCurrentUserResponse(context) &&
            (!isIdentityV1 || !currentDeviceID.isEmpty)
    }

    /// One `POST /customers` whose response replaces the customer, as a registration does.
    @MainActor
    internal func refreshCustomerForWebPaywall(retry: Bool? = nil) async -> ApphudWebPaywallRefresh {
        // Before `Apphud.start` an update is never sent nor answered.
        guard httpClient != nil else { return .failed(ApphudError(message: "Apphud SDK is not started")) }
        let generation = receiptSessionGeneration
        let context = userResponseContext()
        guard isSameWebPaywallUser(generation: generation, context: context) else {
            return .userChanged(Self.webPaywallUserChanged)
        }
        let response: (Bool, Data?, Error?) = await withCheckedContinuation { continuation in
            updateUser(fields: [:], responseContext: context, retry: retry) { done, _, data, error, _, _, _ in
                continuation.resume(returning: (done, data, error))
            }
        }
        guard isSameWebPaywallUser(generation: generation, context: context) else {
            return .userChanged(Self.webPaywallUserChanged)
        }
        guard response.0 else { return .failed(response.2 ?? ApphudError(message: "Failed to update the customer")) }

        let changes = await parseUser(data: response.1, context: context)
        guard isSameWebPaywallUser(generation: generation, context: context) else {
            return .userChanged(Self.webPaywallUserChanged)
        }
        notifyAboutUpdates(changes)
        return .updated
    }

    /// Answered when registration succeeds or gives up, and on logout.
    @MainActor
    private func waitForUserRegistration() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            performWhenUserRegistered(allowFailure: true) {
                continuation.resume()
            }
        }
    }

    // MARK: - Restore

    /// A link `handleOpen(url:)` took: no deep link attribution for it, the restore token is a secret.
    @MainActor
    internal func handleWebLink(_ link: ApphudWebLink) {
        switch link {
        case .paywallReturn:
            Task { @MainActor in
                _ = await self.handleWebPaywallReturn()
            }
        case .restore(let token):
            // The app restores the link itself, with `attributeFromWeb(url:)`, when it is ready: after its own
            // login, for one. The link still gets no attribution: its token is a secret.
            guard autoRestoreWebPurchases else {
                apphudLog("A web purchase restore link is left to the app: automatic restore is off")
                return
            }
            Task { @MainActor in
                _ = await self.webRestore(attributionData: [ApphudWebLink.restoreTokenKey: token])
            }
        }
    }

    /// The restore of a link: its `restore_token`, or the `aph_user_id` / `email` of a Flows link.
    @MainActor
    internal func webRestore(url: URL) async -> ApphudWebRestoreResult {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        var data = [AnyHashable: Any]()
        for item in items {
            if let value = item.value, data[item.name] == nil { data[item.name] = value }
        }
        return await webRestore(attributionData: data)
    }

    /// A restore by token reports its result to the delegate too, once: the same token restored again while the
    /// first restore runs gets its result.
    @MainActor
    internal func webRestore(attributionData: [AnyHashable: Any]) async -> ApphudWebRestoreResult {
        guard let token = attributionData[ApphudWebLink.restoreTokenKey] as? String, !token.isEmpty else {
            return await runWebRestore(attributionData: attributionData)
        }
        if let task = webRestoreTasks[token] {
            return await task.value
        }
        let task = Task { @MainActor in
            let result = await self.runWebRestore(attributionData: attributionData)
            self.delegate?.apphudDidFinishWebRestore(result)
            return result
        }
        webRestoreTasks[token] = task
        let result = await task.value
        if webRestoreTasks[token] == task {
            webRestoreTasks[token] = nil
        }
        return result
    }

    @MainActor
    private func runWebRestore(attributionData: [AnyHashable: Any]) async -> ApphudWebRestoreResult {
        let email = (attributionData["email"] ?? attributionData["apphud_user_email"]) as? String

        let response: (Bool, ApphudUser?, Error?) = await withCheckedContinuation { continuation in
            webAttribution(attributionData: attributionData) { success, user, error in
                continuation.resume(returning: (success, user, error))
            }
        }

        let result: ApphudWebRestoreResult
        if response.0, let user = response.1 {
            result = .restored(user)
        } else {
            result = Self.webRestoreResult(error: response.2, email: email)
        }
        return result
    }

    /// The backend's answer to a failed restore. `email`: the one the restore was by, if any.
    internal static func webRestoreResult(error: Error?, email: String?) -> ApphudWebRestoreResult {
        let apphudError = error as? ApphudError
        let maskedEmail = (apphudError?.apiErrorMeta?["email"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        switch apphudError?.apiErrorCode {
        case "restore_link_expired":
            // Without the email, no new link went out (the store's emails are off): nothing to check.
            if let maskedEmail { return .checkEmail(email: maskedEmail) }
        case "restore_link_sent":
            return .checkEmail(email: maskedEmail ?? email.flatMap { $0.isEmpty ? nil : $0 })
        case "restore_belongs_to_other_user":
            return .belongsToOtherUser
        default:
            break
        }
        return .failed(error ?? ApphudError(message: "Nothing to restore from the web"))
    }
}
