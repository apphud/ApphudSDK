//
//  ApphudPaywall.swift
//  ApphudSDK
//
//  Created by Renat Kurbanov on 29.04.2021.
//
import Foundation
#if canImport(WebKit)
import WebKit
#endif

#if os(iOS)
import UIKit
import ObjectiveC
#endif

/**
 An enumeration for commonly used paywall identifiers in Apphud. Ensure that the identifiers used here match those in the Apphud Mission control -> Paywalls section. This enum facilitates the retrieval of specific paywall configurations in your code.
 ```swift
 let paywall = await Apphud.paywall(ApphudPaywallID.onboarding.rawValue)
 ```
 */
public enum ApphudPaywallID: String {
    case main
    case home
    case onboarding
    case settings
    case content
    case toolbar
    case banner
}

/**
 An object associated with purchases container (Paywall).
 
 Paywalls configured in Apphud Dashboard > Mission control > Paywalls. Each paywall contains an array of `ApphudProduct` objects that you use for purchase. A paywall is a product array with custom JSON. The array is ordered and may be used to display products on your in-app purchase screen.
 
 #### Related Articles:
 To get paywall by identifier :
  ```swift
 let paywall = await Apphud.paywall(ApphudPaywallID.onboarding.rawValue)
  ```
 
 - Note: An alternative way of getting ``Apphud/paywalls()``

 - Important: For more information  - [Paywalls Documentation](https://docs.apphud.com/docs/paywalls)
 */

public class ApphudPaywall: NSObject, Codable, ObservableObject {

    /**
     Array of products
     */
    @Published @objc public internal(set) var products: [ApphudProduct]

    /**
     Your custom paywall identifier from Apphud Dashboard
     */
    @objc public internal(set) var identifier: String

    /**
     It's possible to make a paywall default – it's a special alias name, that can be assigned to only ONE paywall at a time. There can be no default paywalls at all. It's up to you whether you want to have them or not.
     */
    @objc public internal(set) var isDefault: Bool

    /**
     A/B test name, if this paywall and its parent placement are part of an A/B test.
     */
    @objc public var experimentName: String? {
        paywallExperimentName
    }

    /**
     A/B test variation name, if this paywall and its parent placement are part of an A/B test.
     */
    @objc public var variationName: String? {
        paywallVariationName
    }

    /**
     Name of the paywall's visual Screen as set in the Apphud Dashboard, if the paywall has one.
     */
    @objc public var screenName: String? {
        screen?.name
    }

    /**
     True when the paywall's Screen is a web paywall: a page that Apphud hosts, where the user pays with Stripe or Paddle.

     Open it in the external browser with the URL from `Apphud.webPaywallURL(placement:debug:)`. The SDK does not show it
     in a web view and does not send `paywall_shown` for it: the page sends its own events.
     */
    @objc public var isWebPaywall: Bool {
        screen?.isWebPaywall ?? false
    }

    private var paywallExperimentName: String?
    private var paywallVariationName: String?

    /**
     Represents the identifier of a parent paywall from which an experiment variation was derived in A/B Experiments. This property is populated only if the 'Use existing paywall' option was selected during the setup of the experiment variation.
    */
    @objc public var parentPaywallIdentifier: String?

    /**
     Current paywall's placement identifier, if available.
     */
    @objc public internal(set) var placementIdentifier: String?

    /**
     Insert any parameters you need into custom JSON. It could be titles, descriptions, localisations, font, background and color parameters, URLs to media content, etc. Parameters count are not limited.
     */
    @objc public var json: [String: Any]? {

        guard let string = jsonString, let data = string.data(using: .utf8) else {
            return [:]
        }

        do {
            let dict = try JSONSerialization.jsonObject(with: data, options: .allowFragments) as? [String: Any]
            return dict
        } catch {
            apphudLog("Failed to decode paywall JSON. Identifier: \(identifier), json: \(jsonString ?? "")")
        }

        return [:]
    }

#if os(iOS)
    /**
     Use this function to know whether paywall has a valid visual Screen.
     */
    public func hasVisualPaywall() -> Bool {
        screen?.paywallURL != nil
    }

    /**
     Use this function to know whether Screen is ready to be displayed immediately.
     */
    @MainActor
    public func isVisualPaywallPreloaded() -> Bool {
        let vc = ApphudScreensManager.shared.pendingPaywallControllers[identifier] as? ApphudPaywallScreenController

        return vc?.state == .ready
    }
#endif

    internal var id: String
    private var jsonString: String?
    internal var name: String
    internal var placementId: String?
    internal var variationIdentifier: String?
    internal var experimentId: String?
    public var screen: ApphudPaywallScreen?

    internal var renderedProductProperties: Bool = false

    public func update(json: String) {
        self.jsonString = json
    }

    internal func itemsToRender() -> [[String: any Sendable]] {
        var items = [[String: any Sendable]]()
        for product in products {
            if product.hasMacros() == false {
                apphudLog("Product \(product.productId) has no macros, skipping")
                continue
            }
            var info: [String: Any] = [:]
            info["item_id"] = product.itemId
            let productInfo = product.skProduct?.screenProperties() ?? [:]
            info["product_info"] = productInfo
            items.append(info)
        }

        return items
    }

    internal func renderPropertiesIfNeeded() async {
        if self.renderedProductProperties { return }

        self.renderedProductProperties = true

        let items = itemsToRender()
        if items.isEmpty {
            apphudLog("No products macros to render, skipping")
            return
        }

        return await withUnsafeContinuation { continuation in

            ApphudInternal.shared.getRenderedProperties(self, items: items, locale: Locale.current.apphudLanguageCode()) { error in

                if error != nil {
                    self.renderedProductProperties = false
                }

                continuation.resume()
            }
        }
    }

    @MainActor
    internal func update(placementId: String?, placementIdentifier: String?) {
        objectWillChange.send()
        self.placementId = placementId
        self.placementIdentifier = placementIdentifier
        products.forEach({ product in
            product.paywallId = id
            product.paywall = self
            product.paywallIdentifier = identifier
            product.placementId = placementId
            product.placementIdentifier = placementIdentifier
            product.experimentId = experimentId
            product.variationIdentifier = variationIdentifier
            product.skProduct = ApphudStoreKitWrapper.shared.products.first(where: { $0.productIdentifier == product.productId })
        })
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case identifier
        case name
        case experimentName
        case experimentId
        case variationIdentifier
        case variationName
        case screen
        case isDefault = "default"
        case jsonString = "json"
        case products = "items"
        case parentPaywallIdentifier = "fromPaywall"
    }

    required public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        paywallExperimentName = try? values.decode(String.self, forKey: .experimentName)
        paywallVariationName = try? values.decode(String.self, forKey: .variationName)
        variationIdentifier = try? values.decode(String.self, forKey: .variationIdentifier)
        experimentId = try? values.decode(String.self, forKey: .experimentId)
        parentPaywallIdentifier = try? values.decode(String.self, forKey: .parentPaywallIdentifier)
        identifier = try values.decode(String.self, forKey: .identifier)
        jsonString = try? values.decode(String.self, forKey: .jsonString)
        isDefault = try values.decode(Bool.self, forKey: .isDefault)
        products = try values.decode([ApphudProduct].self, forKey: .products)
        screen = try? values.decode(ApphudPaywallScreen.self, forKey: .screen)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try? container.encode(paywallExperimentName, forKey: .experimentName)
        try? container.encode(paywallVariationName, forKey: .variationName)
        try? container.encode(variationIdentifier, forKey: .variationIdentifier)
        try? container.encode(experimentId, forKey: .experimentId)
        try? container.encode(parentPaywallIdentifier, forKey: .parentPaywallIdentifier)
        try container.encode(name, forKey: .name)
        try container.encode(identifier, forKey: .identifier)
        try? container.encode(jsonString, forKey: .jsonString)
        try container.encode(isDefault, forKey: .isDefault)
        try container.encode(products, forKey: .products)
        try? container.encode(screen, forKey: .screen)
    }
    
    init(products: [ApphudProduct], identifier: String, screen: ApphudPaywallScreen) {
        self.identifier = identifier
        self.id = UUID().uuidString
        self.name = identifier
        self.isDefault = false
        self.products = products
        self.screen = screen
    }
    
    static public func createWithCustomData(products: [ApphudProduct], identifier: String, screenURL: String) -> ApphudPaywall {
        let s = ApphudPaywallScreen(id: UUID().uuidString)
        s.defaultURL = screenURL
        s.urls = [:]
        let p = ApphudPaywall.init(products: products, identifier: identifier, screen: s)
        return p
    }
}
