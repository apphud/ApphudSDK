//
//  ApphudPaywallScreen.swift
//  Pods
//
//  Created by Renat Kurbanov on 19.06.2025.
//
import Foundation

public class ApphudPaywallScreen: Codable {

    public var id: String

    /**
     Screen name as set in the Apphud Dashboard.
     */
    public var name: String?

    public var defaultURL: String?
    public var urls: [String: String]

    /**
     Web paywall only: the address of the hosted web paywall page. `nil` for any other screen.

     Do not open this address as is. Use `Apphud.webPaywallURL(placement:debug:)`, which adds the customer,
     paywall, placement and experiment variation to it.
     */
    public var url: String?

    /// True when the screen is a web paywall, which opens in the external browser.
    internal var isWebPaywall: Bool {
        webPageURL != nil
    }

    /// The web paywall page address without the SDK's query parameters.
    internal var webPageURL: URL? {
        guard let url, !url.isEmpty, let pageURL = URL(string: url), pageURL.scheme != nil else { return nil }
        return pageURL
    }

    internal var paywallURL: URL? {

        let langCode: String?
        if #available(iOS 16, *) {
            langCode = Locale.current.language.languageCode?.identifier
        } else {
            langCode = Locale.current.languageCode
        }

        var finalURLString: String?

        if let langCode {
            finalURLString = urls[langCode]
        }

        if finalURLString == nil {
            finalURLString = defaultURL ?? urls["en"] ?? urls.first?.value
        }

        guard let finalURLString, var url = URL(string: finalURLString) else {
            return nil
        }

        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        var queryItems = components?.queryItems ?? []
        queryItems.append(URLQueryItem(name: "live", value: "true"))
        components?.queryItems = queryItems

        if let newURL = components?.url {
            url = newURL
        }

        return url
    }

    // The payload and the placements cache go through `convertFromSnakeCase` / `convertToSnakeCase`:
    // `default_url` reads as `defaultUrl`, so the key is spelled that way, not after the property.
    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case defaultURL = "defaultUrl"
        case urls
        case url
    }

    required public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        name = try? values.decodeIfPresent(String.self, forKey: .name)
        defaultURL = try? values.decodeIfPresent(String.self, forKey: .defaultURL)
        // A web paywall screen has no stored urls: `{}`, which an older payload may leave out or send as null.
        urls = (try? values.decodeIfPresent([String: String].self, forKey: .urls)) ?? [:]
        url = try? values.decodeIfPresent(String.self, forKey: .url)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(defaultURL, forKey: .defaultURL)
        try container.encode(urls, forKey: .urls)
        try container.encodeIfPresent(url, forKey: .url)
    }

    init(id: String) {
        self.id = id
        self.urls = [:]
    }
}
