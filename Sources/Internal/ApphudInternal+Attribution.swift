//
//  ApphudInternal+Attribution.swift
//  apphud
//
//  Created by Renat on 01.07.2020.
//  Copyright © 2020 Apphud Inc. All rights reserved.
//

import Foundation

extension ApphudInternal {

    // MARK: - Attribution
    internal func setAttribution(data: ApphudAttributionData?, from provider: ApphudAttributionProvider, identifer: String? = nil, callback: ((Bool, [String: Any]?) -> Void)?) {
        performWhenUserRegistered {
            Task {
                var dict: [String: any Sendable] = data?.rawData as? [String: any Sendable] ?? [:]

                switch provider {
// ---------- .custom ----------
                case .custom:
                    dict["identifier"] = identifer
// ---------- .voluum ----------
                                    case .voluum:
                    dict["identifier"] = identifer
// ---------- .singular ----------
                                    case .singular:
                    dict["identifier"] = identifer
// ---------- .tenjin ----------
                                    case .tenjin:
                    dict["identifier"] = identifer
// ---------- .tiktok ----------
                                    case .tiktok:
                    dict["identifier"] = identifer
// ---------- .branch ----------
                                    case .branch:
                    dict["identifier"] = identifer

                    // ---------- .facebook ----------
                case .facebook:
                    guard let fbIdent = identifer,
                          self.submittedFacebookAnonId != fbIdent
                    else {
                        apphudLog("Facebook Anon ID (identifer field) is nil or didn't change, exiting", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }
                    dict["fb_anon_id"] = fbIdent

                    // ---------- .firebase ----------
                case .firebase:
                    guard let firebaseId = identifer,
                          self.submittedFirebaseId != firebaseId
                    else {
                        callback?(false, nil)
                        return
                    }
                    dict["firebase_id"] = firebaseId

                    // ---------- .appsFlyer ----------
                case .appsFlyer:
                    guard let afIdent = identifer else {
                        callback?(false, nil)
                        return
                    }
                    guard !self.isSendingAppsFlyer else {
                        apphudLog("Already submitted AppsFlyer attribution, skipping", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }

                    dict["appsflyer_id"] = afIdent

                    guard await self.submittedPreviouslyAF(data: dict) else {
                        apphudLog("Already submitted AppsFlyer attribution, skipping", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }
                    self.isSendingAppsFlyer = true

                    // ---------- .adjust ----------
                case .adjust:
                    guard !self.isSendingAdjust else {
                        apphudLog("Already submitted Adjust attribution, skipping", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }
                    if let adid = identifer {
                        dict["adid"] = adid
                    }

                    guard await self.submittedPreviouslyAdjust(data: dict) else {
                        apphudLog("Already submitted Adjust attribution, skipping", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }
                    self.isSendingAdjust = true

                    // ---------- .appleAdsAttribution ----------
                case .appleAdsAttribution:
                    guard let token = identifer else {
                        callback?(false, nil)
                        return
                    }
                    guard !self.didSubmitAppleAdsAttribution else {
                        apphudLog("Already submitted Apple Ads Attribution, exiting", forceDisplay: true)
                        callback?(false, nil)
                        return
                    }

                    if let searchAdsData = await self.getAppleAttribution(token) {
                        for (key, value) in searchAdsData {
                            dict[key] = value
                        }
                    } else {
                        callback?(false, nil)
                        return
                    }

                default:
                    break
                }

                // Create Request params with raw_data
                var params: [String: Any] = self.identityParams()
                params["provider"] = provider.toString()
                params["raw_data"] = dict

                var attributionDict: [String: any Sendable] = [:]

                if let data = data {
                    if let adNetwork = data.adNetwork { attributionDict["ad_network"]    = adNetwork }
                    if let channel = data.channel { attributionDict["channel"]  = channel }
                    if let campaign = data.campaign { attributionDict["campaign"]      = campaign }
                    if let adSet = data.adSet { attributionDict["ad_set"]        = adSet }
                    if let creative = data.creative { attributionDict["creative"]      = creative }
                    if let keyword = data.keyword { attributionDict["keyword"]       = keyword }
                    if let custom1 = data.custom1 { attributionDict["custom_1"]      = custom1 }
                    if let custom2 = data.custom2 { attributionDict["custom_2"]      = custom2 }
                }
                params["attribution"] = attributionDict

                try? await Task.sleep(nanoseconds: 1_000_000_000)

                self.startAttributionRequest(params: params, apiVersion: .APIV4, provider: provider, identifer: identifer) { result in
                    Task {
                        if result {
                            switch provider {
                            case .appsFlyer:
                                await ApphudDataActor.shared.setAFData(dict)
                            case .adjust:
                                await ApphudDataActor.shared.setAdjustData(dict)
                            case .firebase:
                                self.submittedFirebaseId = identifer
                            case .facebook:
                                self.submittedFacebookAnonId = identifer
                            case .appleAdsAttribution:
                                self.didSubmitAppleAdsAttribution = true
                            default:
                                break
                            }
                        }
                    }
                    callback?(result, params)
                }
            }
        }
    }

    func submittedPreviouslyAF(data: [String: any Sendable]) async -> Bool {
        return await self.compareAttribution(first: data, second: ApphudDataActor.shared.submittedAFData ?? [:])
    }

    func submittedPreviouslyAdjust(data: [String: any Sendable]) async -> Bool {
        return await self.compareAttribution(first: data, second: ApphudDataActor.shared.submittedAdjustData ?? [:])
    }

    func compareAttribution(first: [String: any Sendable], second: [String: any Sendable]) -> Bool {
        let dictionary1 = NSDictionary(dictionary: first)
        let dictionary2 = NSDictionary(dictionary: second)

        return !dictionary1.isEqual(to: dictionary2 as! [AnyHashable: Any])
    }

    func startAttributionRequest(params: [String: Any], apiVersion: ApphudHttpClient.ApphudApiVersion = .APIV4, provider: ApphudAttributionProvider, identifer: String?, callback: ((Bool) -> Void)?) {
        self.httpClient?.startRequest(path: .attribution, apiVersion: apiVersion, params: params, method: .post, retry: true) { (result, _, _, _, _, _, _) in
            switch provider {
            case .adjust:
                // to avoid sending the same data several times in a row
                DispatchQueue.main.asyncAfter(deadline: .now()+1.0) {
                    self.isSendingAdjust = false
                }
                if result {
                    self.didSubmitAdjustAttribution = true
                }
            case .appsFlyer:
                // to avoid sending the same data several times in a row
                DispatchQueue.main.asyncAfter(deadline: .now()+5.0) {
                    self.isSendingAppsFlyer = false
                }
                if result {
                    self.didSubmitAppsFlyerAttribution = true
                }
            case .firebase:
                if result {
                    self.submittedFirebaseId = identifer
                }
            case .facebook:
                if result {
                    self.submittedFacebookAnonId = identifer
                }
            case .appleAdsAttribution:
                if result {
                    self.didSubmitAppleAdsAttribution = true
                }
            default:
                break
            }

            if result {
                apphudLog("Did send \(provider.toString()) attribution data to Apphud!")
            } else {
                let message = "Failed to send \(provider.toString()) attribution data to Apphud!"
                apphudLog(message)
            }

            callback?(result)
        }
    }

    @MainActor
    @objc internal func forceSendAttributionDataIfNeeded() {
        /* This functionality has been removed since 3.2.8
        NSObject.cancelPreviousPerformRequests(withTarget: self, selector: #selector(forceSendAttributionDataIfNeeded), object: nil)
        automaticallySubmitAppsFlyerAttributionIfNeeded()
        automaticallySubmitAdjustAttributionIfNeeded()
         */
    }

    @objc internal func getAppleAttribution(_ appleAttibutionToken: String) async -> [String: any Sendable]? {

        var request = URLRequest(url: URL(string: "https://api-adservices.apple.com/api/v1/")!)
        request.httpMethod = "POST"
        request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(appleAttibutionToken.utf8)

        let response = try? await URLSession.shared.data(for: request, retries: 5, delay: 7.0)
        if let data = response?.0,
           let result = try? JSONSerialization.jsonObject(with: data, options: .allowFragments) as? [String: any Sendable],
           let attribution = result["attribution"] as? Bool {
            if attribution {
                return result
            } else {
                return nil
            }
        } else {
            return ["token": appleAttibutionToken]
        }
    }

    @MainActor
    internal func requestDeferredDeeplinkAttribution() {
        performWhenUserRegistered {
            self.startDeeplinkAttributionRequest(url: nil) { response in
                Task { @MainActor in
                    self.notifyDeeplinkAttribution(attribution: response ?? [:], kind: .deferred, url: nil)
                }
            }
        }
    }
    
    @MainActor
    internal func setDeeplinkAttributionHandler(_ handler: ApphudDeeplinkHandler?) {
        self.deeplinkAttributionHandler = handler
    }
    
    @MainActor
    internal func notifyDeeplinkAttribution(attribution: [String: Any], kind: ApphudDeeplinkAttributionKind, url: URL?) {
        self.deeplinkAttributionHandler?(attribution, kind, url)
    }
    
    internal func handleOpenURL(_ url: URL) {
        // A web paywall return or a restore link: handled by the SDK, never sent as attribution (a restore token is
        // a secret).
        if let link = ApphudWebLink(url: url) {
            Task { @MainActor in
                self.handleWebLink(link)
            }
            return
        }
        self.forceDirectDeeplinkAttribution(url: url) { result in
            Task { @MainActor in
                self.notifyDeeplinkAttribution(attribution: result, kind: .direct, url: url)
            }
        }
    }
    
    internal func forceDirectDeeplinkAttribution(url: URL, completion: @escaping ([String: Any]) -> Void) {
        performWhenUserRegistered {
            self.startDeeplinkAttributionRequest(url: url) { response in
                completion(response ?? [:])
            }
        }
    }

    /// No `visitor_id`: fingerprinting is turned off on the backend, which matches by the registration IP.
    internal func deeplinkAttributionParams(url: URL?) -> [String: Any] {
        var params: [String: Any] = self.identityParams()
        params["bundle_id"] = Bundle.main.bundleIdentifier ?? ""
        if let url {
            params["url"] = ApphudWebLink.removingRestoreToken(from: url).absoluteString
        }
        return params
    }

    private func startDeeplinkAttributionRequest(url: URL?, completion: @escaping ([String: Any]?) -> Void) {
        let params = deeplinkAttributionParams(url: url)

        self.httpClient?.startRequest(path: .attributionDeeplink, apiVersion: .APIV4, params: params, method: .post, useDecoder: false, retry: false, requestID: nil) { _, response, _, _, _, _, _ in
            apphudLog("response: \(String(describing: response))")
            completion(response)
        }
    }
    
    /// Web attribution with its result as `(success, user)`, as `Apphud.attributeFromWeb(data:callback:)` reports it.
    @MainActor
    internal func tryWebAttribution(attributionData: [AnyHashable: Any], completion: @escaping (Bool, ApphudUser?) -> Void) {
        if let token = attributionData[ApphudWebLink.restoreTokenKey] as? String, !token.isEmpty {
            // One restore per token, whichever API takes the link.
            Task { @MainActor in
                if case .restored(let user) = await self.webRestore(attributionData: attributionData) {
                    completion(true, user)
                } else {
                    completion(false, self.currentUser)
                }
            }
            return
        }
        webAttribution(attributionData: attributionData) { success, user, _ in
            completion(success, user)
        }
    }

    /// Web attribution, also by the one-time `restore_token` of a web paywall purchase. The error is the backend's
    /// answer to a failed request: its `apiErrorCode` tells "check the email" from a failure.
    @MainActor
    internal func webAttribution(attributionData: [AnyHashable: Any], completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {
        if let token = attributionData[ApphudWebLink.restoreTokenKey] as? String, !token.isEmpty {
            restoreWebPurchase(token: token, completion: completion)
            return
        }

        if isIdentityV1 {
            tryWebAttributionV1(attributionData: attributionData, completion: completion)
            return
        }

        let userId = (attributionData["aph_user_id"] ?? attributionData["apphud_user_id"]) as? String ?? ""
        let email = (attributionData["email"] ?? attributionData["apphud_user_email"]) as? String ?? ""

        if userId.isEmpty && email.isEmpty {
            completion(false, currentUser, nil)
            return
        }

        if !userId.isEmpty && identifiedUserID == userId {
            apphudLog("Already web2web user, skipping")
            completion(true, currentUser, nil)
            return
        }

        apphudLog("Found a match from web click, updating User ID to \(userId)", forceDisplay: true)
        let generation = receiptSessionGeneration
        // Answered when registration fails or a logout clears the wait too: an awaiting caller must not hang.
        self.performWhenUserRegistered(allowFailure: true) {
            if let error = self.webRestoreCannotStart(generation: generation, needsUser: true) {
                completion(false, self.currentUser, error)
                return
            }
            if !userId.isEmpty {
                // The web user's id is known: a plain identify, no from_web2web.
                self.applyIdentify(userID: userId)
                let context = self.userResponseContext()
                self.updateUser(fields: [:], responseContext: context) { (result, _, data, error, _, _, _) in
                    self.finishWebAttribution(result: result, data: data, error: error, adoptFrom: nil, context: context, completion: completion)
                }
            } else {
                // Email only: a registration with the email and the usual ids; the response names the web user.
                let params: [String: Any] = ["from_web2web": true, "email": email]
                self.sendWebRestore(params: params, completion: completion)
            }
        }
    }

    /// A restore by the one-time link of a web paywall purchase: a registration with the token. The response is the
    /// purchase customer; the backend answers a repeat from this device the same, so a lost answer may be retried.
    @MainActor
    internal func restoreWebPurchase(token: String, completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {
        apphudLog("Restoring a web purchase by its link", forceDisplay: true)
        let params: [String: Any] = ["from_web2web": true, ApphudWebLink.restoreTokenKey: token]
        let generation = receiptSessionGeneration
        // Answered even when registration fails: the restore request then goes on its own.
        self.performWhenUserRegistered(allowFailure: true) {
            // Answered on a logout too, before `Apphud.start` or after: the link was for the user who logged out.
            if let error = self.webRestoreCannotStart(generation: generation, needsUser: false) {
                completion(false, self.currentUser, error)
                return
            }
            if self.isIdentityV1 {
                self.updateUser(fields: params) { (result, _, data, error, _, _, _) in
                    self.finishWebAttributionV1(result: result, data: data, error: error, generation: generation, completion: completion)
                }
            } else {
                self.sendWebRestore(params: params, completion: completion)
            }
        }
    }

    /// Identity version 2: a registration that names another customer (by email or by a restore token), which this
    /// device then identifies as.
    @MainActor
    private func sendWebRestore(params: [String: Any], completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {
        // In fallback mode the local user is made up: no customer id to compare against.
        let adoptFrom: (customer: String?, identity: ApphudIdentity)? = self.fallbackMode ? nil : (self.currentUser?.internalId, self.identity)
        let context = self.userResponseContext()
        self.updateUser(fields: params, responseContext: context) { (result, _, data, error, _, _, _) in
            self.finishWebAttribution(result: result, data: data, error: error, adoptFrom: adoptFrom, context: context, completion: completion)
        }
    }

    /// Identity version 1: web-to-web as SDK 4.6 did it, one registration with `from_web2web`.
    @MainActor
    private func tryWebAttributionV1(attributionData: [AnyHashable: Any], completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {

        let userId = (attributionData["aph_user_id"] ?? attributionData["apphud_user_id"]) as? String ?? ""
        let email = (attributionData["email"] ?? attributionData["apphud_user_email"]) as? String ?? ""

        if userId.isEmpty && email.isEmpty {
            completion(false, currentUser, nil)
            return
        }

        if email.isEmpty && currentUser?.userId == userId {
            apphudLog("Already web2web user, skipping")
            completion(true, currentUser, nil)
            return
        }

        var params: [String: Any] = ["from_web2web": true]
        if !userId.isEmpty {
            params["user_id"] = userId
        }
        if !email.isEmpty {
            params["email"] = email
        }

        apphudLog("Found a match from web click, updating User ID to \(userId)", forceDisplay: true)
        let generation = receiptSessionGeneration
        // Answered when registration fails or a logout clears the wait too: an awaiting caller must not hang.
        self.performWhenUserRegistered(allowFailure: true) {
            if let error = self.webRestoreCannotStart(generation: generation, needsUser: true) {
                completion(false, self.currentUser, error)
                return
            }
            self.updateUser(fields: params) { (result, _, data, error, _, _, _) in
                self.finishWebAttributionV1(result: result, data: data, error: error, generation: generation, completion: completion)
            }
        }
    }

    /// Why a web restore or web-to-web request that waited for registration must not go out: `nil` when it may.
    /// A logout since the call (a new session generation; in v1 the device id is cleared first) ends it, as does an
    /// SDK that was never started. `needsUser`: the request identifies the device, so it needs a registered user.
    @MainActor
    private func webRestoreCannotStart(generation: UUID, needsUser: Bool) -> ApphudError? {
        guard httpClient != nil else { return ApphudError(message: "Apphud SDK is not started") }
        guard isSameWebRestoreUser(generation) else { return Self.webRestoreLoggedOut }
        if needsUser && currentUser == nil { return ApphudError(message: "Web attribution failed: the user is not registered") }
        return nil
    }

    /// No logout since the web restore was asked for.
    @MainActor
    private func isSameWebRestoreUser(_ generation: UUID) -> Bool {
        receiptSessionGeneration == generation && (!isIdentityV1 || !currentDeviceID.isEmpty)
    }

    private static let webRestoreLoggedOut = ApphudError(message: "Web attribution canceled because the user logged out")

    /// Identity version 1: the response's customer becomes the current one, its user id too (`checkUserID`). A
    /// response that comes after a logout is dropped: v1 requests carry no identity context.
    private func finishWebAttributionV1(result: Bool, data: Data?, error: Error?, generation: UUID, completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {
        Task { @MainActor in
            guard result else { completion(false, self.currentUser, error); return }
            guard self.isSameWebRestoreUser(generation) else {
                completion(false, self.currentUser, Self.webRestoreLoggedOut)
                return
            }
            let changes = await self.parseUser(data: data)

            Task { @MainActor in
                self.notifyAboutUpdates(changes)
                completion(true, self.currentUser, nil)
            }
        }
    }

    /// The web user an email-only web-to-web request found: the response is another customer than
    /// before. Without a match the backend returns the same customer, possibly with another
    /// install's id as its user_id, which is no user to adopt. Read from this request's response,
    /// not `currentUser`, which another request may have replaced meanwhile; and only while the ids
    /// are those the request was sent with (no logout or identify in between).
    internal static func webUserToAdopt(customerBefore: String?, sent: ApphudIdentity, current: ApphudIdentity, responseData: Data?) -> String? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard sent.hasSameIDs(as: current), let responseData,
              let response = try? decoder.decode(ApphudUserResponse<ApphudResponseCustomer>.self, from: responseData).data.results,
              let userID = response.userId, !userID.isEmpty, userID != current.anonymousID,
              let customerID = response.id, !customerID.isEmpty, customerID != customerBefore else { return nil }
        return userID
    }

    /// `adoptFrom`: the customer id and the ids a request by email or by a restore token was sent with, `nil` for a
    /// request with the user id.
    private func finishWebAttribution(result: Bool, data: Data?, error: Error?, adoptFrom: (customer: String?, identity: ApphudIdentity)?, context: ApphudIdentityContext?, completion: @escaping (Bool, ApphudUser?, Error?) -> Void) {
        Task { @MainActor in
            guard result else { completion(false, self.currentUser, error); return }
            let changed = ApphudError(message: "Web attribution canceled because the user changed")
            guard self.isCurrentUserResponse(context) else { completion(false, self.currentUser, changed); return }
            // This response is allowed to identify the matched web user. Publish it and its
            // deferred product callbacks under that accepted identity, not the old anonymous epoch.
            if let adoptFrom,
               let userID = Self.webUserToAdopt(customerBefore: adoptFrom.customer, sent: adoptFrom.identity,
                                              current: self.identity, responseData: data) {
                self.applyIdentify(userID: userID)
            }
            let accepted = self.userResponseContext()
            let changes = await self.parseUser(data: data, context: accepted)
            guard self.isCurrentUserResponse(accepted) else { completion(false, self.currentUser, changed); return }
            self.notifyAboutUpdates(changes)
            completion(true, self.currentUser, nil)
        }
    }
}

/// The customer a `POST /v4/customers` response is about: only what the web-user check needs.
internal struct ApphudResponseCustomer: Decodable {
    let id: String?
    let userId: String?
}
