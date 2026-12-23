//
//  ApphudScreensManager.swift
//  apphudTestApp
//
//  Created by ren6 on 22/08/2019.
//  Copyright © 2019 Apphud Inc. All rights reserved.
//

import Foundation
import UserNotifications
#if canImport(UIKit)
import UIKit
#endif

#if os(iOS)
@MainActor
internal class ApphudScreensManager {
    static let shared = ApphudScreensManager()

    var pendingController: UIViewController?

    var pendingPaywallControllers: [String: UIViewController] = [:]

    private var handledRules = [String]()

    private var apsInfo: [AnyHashable: Any]?

    internal func preloadPlacements(identifiers: [String]) {
        ApphudInternal.shared.fetchOfferingsFull(maxAttempts: APPHUD_DEFAULT_RETRIES) { _ in
            for placement in ApphudInternal.shared.placements {
                // A web paywall opens in the browser: nothing to preload.
                if identifiers.contains(placement.identifier), let p = placement.paywall, !p.isWebPaywall {
                    self.preloadPaywall(p)
                }
            }
        }
    }

    @MainActor
    internal func preloadPaywall(_ paywall: ApphudPaywall) {
        _ = try? requestPaywallController(paywall: paywall)
    }

    internal func unloadPaywalls(_ identifier: String? = nil) {
        if let identifier {
            pendingPaywallControllers.removeValue(forKey: identifier)
        } else {
            pendingPaywallControllers.removeAll()
        }
    }

    internal func requestPaywallcontroller(_ paywall: ApphudPaywall, cachePolicy: ApphudPaywallCachePolicy? = nil, maxTimeout: TimeInterval = APPHUD_PAYWALL_SCREEN_LOAD_TIMEOUT, completion: @escaping (ApphudPaywallScreenFetchResult) -> Void) {
        do {
            let controller = try requestPaywallController(paywall: paywall, cachePolicy: cachePolicy)
            switch controller.state {
            case .error(let error):
                completion(.error(error: error))
            case .loading:
                controller.onLoad(maxTimeout: maxTimeout) { error in
                    completion(error != nil ? .error(error: error!) : .success(controller: controller))
                }
            case .ready:
                completion(.success(controller: controller))
            }
        } catch {
            completion(.error(error: error as? ApphudError ?? ApphudError(error: error)))
        }
    }

    @MainActor
    internal func requestPaywallController(paywall: ApphudPaywall, cachePolicy: ApphudPaywallCachePolicy? = nil) throws -> ApphudPaywallScreenController {

        if let vc = ApphudScreensManager.shared.pendingPaywallControllers[paywall.identifier] as? ApphudPaywallScreenController {

            switch vc.state {
            case .error(let e):
                unloadPaywalls(paywall.identifier)
                throw e
            case .loading, .ready:
                apphudLog("Using preloaded paywall \(paywall.identifier)")
                return vc
            }
        }

        guard paywall.hasVisualPaywall() else {
            let message = paywall.isWebPaywall
                ? "Paywall \(paywall.identifier) is a web paywall: open Apphud.webPaywallURL(placement:debug:) in the external browser"
                : "Paywall \(paywall.identifier) has no visual URL"
            let e = ApphudError(message: message, code: APPHUD_PAYWALL_SCREEN_NOT_FOUND)
            apphudLog(e.localizedDescription, forceDisplay: true)
            throw e
        }

        let vc = ApphudPaywallScreenController(paywall: paywall)
        if let cachePolicy {
            vc.cachePolicy = cachePolicy == .sandboxAndProduction ? .returnCacheDataElseLoad : Apphud.isSandbox() ? .reloadIgnoringCacheData : .returnCacheDataElseLoad
        }
        
        ApphudScreensManager.shared.pendingPaywallControllers[paywall.identifier] = vc
        vc.load()

        return vc
    }

    @discardableResult internal func handleNotification(_ apsInfo: [AnyHashable: Any]) -> Bool {

        guard let rule_id = apsInfo["rule_id"] as? String else {
            return false
        }

        guard !handledRules.contains(rule_id) else {
            return true
        }

        self.apsInfo = apsInfo
        self.handledRules.append(rule_id)

        self.handlePendingAPSInfo()

        return true
    }

    @objc internal func handlePendingAPSInfo() {

        guard UIApplication.shared.applicationState == .active else {
            apphudLog("Got APS info, but app is not yet active, waiting for app to be active, then will handle push notification.", forceDisplay: true)
            return
        }

        guard let rule_id = apsInfo?["rule_id"] as? String else {
            return
        }

        apphudLog("handle push notification: \(apsInfo as AnyObject)")

        ApphudInternal.shared.trackEvent(params: ["rule_id": rule_id, "name": "$push_opened"]) {}

        if apsInfo?["screen_id"] != nil || apsInfo?["paywall_id"] != nil || apsInfo?["paywall_identifier"] != nil {
            handleRule(ruleID: rule_id, data: apsInfo as? [String: Any])
        }

        self.apsInfo = nil
        // allow handling the same push notification rule after 5 seconds. This is needed for testing rules from Apphud dashboard
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
            self.handledRules.removeAll()
        }
    }

    internal func handleRule(ruleID: String, data: [String: Any]?) {
        let dict = ["id": ruleID].merging(data ?? [:], uniquingKeysWith: {_, new in new})
        let rule = ApphudRule(dictionary: dict)
        self.handleRule(rule: rule)
    }

    internal func handleRule(rule: ApphudRule) {

        guard self.pendingController == nil else { return }
        
        guard ApphudInternal.shared.uiDelegate?.apphudShouldPerformRule?(rule: rule) ?? true else {
            ApphudInternal.shared.readAllNotifications(for: rule.id)
            apphudLog("apphudShouldPerformRule returned false for rule \(rule.rule_name), exiting", forceDisplay: true)
            return
        }

        // A new Rule screen is identified by the presence of either paywall_id or paywall_identifier.
        // When both are missing this is a legacy screen and must be handled via screen_id.
        if let paywallID = rule.preferredPaywallID {
            ApphudInternal.shared.fetchPaywall(identifier: paywallID, forceRefresh: false) { paywall, error in
                guard let paywall else {
                    apphudLog("Failed to handle rule with paywall: \(paywallID), error: \(error?.localizedDescription ?? "paywall not found")")
                    return
                }

                guard paywall.hasVisualPaywall() else {
                    apphudLog("Rule \(rule.rule_name) paywall \(paywallID) has no visual screen, calling apphudRuleWithoutPaywallScreen")
                    ApphudInternal.shared.uiDelegate?.apphudRuleWithoutPaywallScreen?(rule: rule, paywall: paywall)
                    return
                }

                Apphud.fetchPaywallScreen(paywall) { result in
                    switch result {
                    case .error(let error):
                        apphudLog("Failed to handle rule with paywall: \(paywallID), error: \(error.localizedDescription)")
                    case .success(let controller):
                        controller.rule = rule
                        self.pendingController = controller
                        self.handlePendingControllerReady(rule: rule)
                    }
                }
            }
        } else {
            guard rule.screen_id.count > 0 else { return }
            
            let controller = ApphudScreenController(rule: rule, screenID: rule.screen_id) {_ in}
            controller.loadScreenPage()

            let nc = ApphudNavigationController(rootViewController: controller)
            nc.setNavigationBarHidden(true, animated: false)
            self.pendingController = nc
            self.handlePendingControllerReady(rule: rule)
        }
    }
    
    internal func handlePendingControllerReady(rule: ApphudRule) {
        if ApphudInternal.shared.uiDelegate?.apphudShouldShowScreen?(screenName: rule.screen_name) ?? true {
             showPendingScreen()
        } else {
            ApphudInternal.shared.readAllNotifications(for: rule.id)
            apphudLog("apphudShouldShowScreen returned false for screen \(rule.screen_name), exiting", forceDisplay: true)
        }
        
    }

    internal func showPendingScreen() {

        guard self.pendingController != nil else { return }

        if let style = ApphudInternal.shared.uiDelegate?.apphudScreenPresentationStyle?(controller: pendingController!) {
            pendingController!.modalPresentationStyle = style
            if style == .fullScreen || style == .overFullScreen {
                pendingController!.modalPresentationCapturesStatusBarAppearance = true
            }
        }
        let parent = ApphudInternal.shared.uiDelegate?.apphudParentViewController?(controller: pendingController!) ?? apphudVisibleViewController()
        parent?.present(pendingController!, animated: true, completion: nil)
    }

    internal func pendingRule() -> ApphudRule? {
        if let nc = self.pendingController as? ApphudNavigationController, let screenController = nc.viewControllers.first as? ApphudScreenController {
            return screenController.rule
        } else if let paywallController = self.pendingController as? ApphudPaywallScreenController {
            return paywallController.rule
        } else {
            return nil
        }
    }

    internal func cacheActiveScreens() {
        ApphudInternal.shared.getActiveRuleScreens { ids in
            ids.forEach { id in
                ApphudHttpClient.shared.loadScreenHtmlData(screenID: id) { _, _ in }
            }
        }
    }
}
#endif
