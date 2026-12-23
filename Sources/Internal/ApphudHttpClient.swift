//
//  ApphudRequestManager.swift
//  Apphud, Inc
//
//  Created by ren6 on 26/06/2019.
//  Copyright © 2019 Apphud Inc. All rights reserved.
//

import Foundation

internal struct ApphudUserResponse<T: Decodable>: Decodable {
    var data: ApphudUserResultsResponse<T>
}

internal struct ApphudUserResultsResponse<T: Decodable>: Decodable {
    var results: T
}

internal struct ApphudAPIDataResponse<T: Decodable>: Decodable {
    var data: T
}

internal struct ApphudAPIArrayResponse<T: Decodable>: Decodable {
    var results: [T]
}

typealias ApphudParsedResponse = (Bool, [String: Any]?, Data?, Error?, Int)
typealias ApphudHTTPResponse = (Bool, [String: Any]?, Data?, Error?, Int, Double, Int)
typealias ApphudHTTPResponseCallback = (Bool, [String: Any]?, Data?, Error?, Int, Double, Int) -> Void
typealias ApphudStringCallback = (String?, Error?) -> Void
/**
 This is Apphud's internal class.
 */
public class ApphudHttpClient {

    enum ApphudHttpMethod: String {
        case post = "POST"
        case get = "GET"
        case put = "PUT"
    }

    /// Identity version 2 sends the anonymous identity (`installation_id`, `anonymous_id`), which only v4
    /// accepts. Version 1 sends `device_id` to each endpoint's version of SDK 4.6, see `ApphudEndpoint.v1APIVersion`.
    enum ApphudApiVersion: String {
        case APIV1 = "v1"
        case APIV2 = "v2"
        case APIV3 = "v3"
        case APIV4 = "v4"
    }

    enum ApphudEndpoint: Equatable {

        case customers, push, logs, events, screens, attribution, products, paywalls, paywall(String), subscriptions, signOffer, promotions, properties, receipt, notifications, readNotifications, rule(String), renderProductProperties, attributionDeeplink

        var value: String {
            switch self {
            case .customers:
                return "customers"
            case .push:
                return "customers/push_token"
            case .logs:
                return "logs"
            case .events:
                return "events"
            case .screens:
                return "rules/screens"
            case .attribution:
                return "customers/attribution"
            case .attributionDeeplink:
                return "customers/deeplink_attribution"
            case .products:
                return "products"
            case .paywalls:
                return "paywall_configs"
            case .paywall(let identifier):
                let safeIdentifier = identifier.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? identifier
                return "paywall_configs/\(safeIdentifier)"
            case .subscriptions:
                return "subscriptions"
            case .signOffer:
                return "sign_offer"
            case .promotions:
                return "promotions"
            case .properties:
                return "customers/properties"
            case .receipt:
                return "subscriptions/raw"
            case .notifications:
                return "notifications"
            case .readNotifications:
                return "notifications/read"
            case .rule(let ruleID):
                return "rules/\(ruleID)"
            case .renderProductProperties:
                return "paywall_configs/items/render_properties"
            }
        }

        /// The API version SDK 4.6 used for this endpoint: identity version 1 sends its requests there.
        var v1APIVersion: ApphudApiVersion {
            switch self {
            case .events, .notifications, .readNotifications, .screens, .attribution, .attributionDeeplink,
                 .renderProductProperties, .paywall:
                return .APIV2
            case .products, .logs:
                return .APIV3
            case .customers, .push, .subscriptions, .signOffer, .promotions, .properties, .receipt, .paywalls, .rule:
                return .APIV1
            }
        }

        // Only failures of these important endpoints may trigger a switch to the fallback gateway host.
        // Minor endpoints (notifications, push token, logs, etc.) must not cause a host switch.
        var canTriggerHostFallback: Bool {
            switch self {
            case .customers, .subscriptions, .attribution:
                return true
            default:
                return false
            }
        }
    }

    static let productionEndpoint = "https://gateway.apphud.com"

    public var sdkType: String = "swift"
    public var sdkVersion: String = apphud_sdk_version

    public static let shared = ApphudHttpClient()
    internal let firstRegistrationHold = ApphudFirstRegistrationHold()
    public var domainUrlString = productionEndpoint

    // Gateway host fallback state. The related logic lives in `ApphudInternal+Fallback.swift`.
    // Isolated to the main actor so the fallback flow can't race between concurrent requests.
    @MainActor internal var isLoadingFallbackHost = false

    // True when the current `domainUrlString` was set by the SDK's own fallback mechanism
    // (fetched from the remote fallback file). Used to avoid touching a host that was manually
    // overridden via the public `domainUrlString` property.
    @MainActor internal var didSwitchToApphudFallbackHost = false

    internal var apiKey: String = ""

    internal var canRetry: Bool {
        !invalidAPiKey && !unauthorized
    }

    internal var invalidAPiKey: Bool = false
    internal var unauthorized: Bool = false
    internal var suspended: Bool = false

    // Test seam: when set BEFORE the first access to `shared`, all SDK traffic is routed
    // through a session built from this configuration (lets tests intercept requests via
    // URLProtocol stubs). Always nil in production.
    internal static var testURLSessionConfiguration: URLSessionConfiguration?

    private let session: URLSession = {
        let config = ApphudHttpClient.testURLSessionConfiguration ?? URLSessionConfiguration.default
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        return URLSession.init(configuration: config)
    }()

    // Async requests go through URLSession.shared in production; the test seam redirects
    // them to the stubbed session because URLProtocol classes don't apply to `shared`.
    private var asyncSession: URLSession {
        ApphudHttpClient.testURLSessionConfiguration == nil ? URLSession.shared : session
    }

    private let GET_TIMEOUT: TimeInterval = 7.0
    public var POST_CUSTOMERS_TIMEOUT: TimeInterval = 7.0
    private let POST_TIMEOUT: TimeInterval = 20.0

    internal func requestInstance(url: URL) -> URLRequest? {
        var request = URLRequest(url: url)
        request.setValue(apiKey, forHTTPHeaderField: "APPHUD-API-KEY")
        // Read once, when the request is built: its retries keep this id.
        request.setValue(ApphudSession.shared.sessionId, forHTTPHeaderField: ApphudSession.headerName)
        return request
    }

    internal func canSwizzlePayment() -> Bool {
        if ApphudUtils.shared.storeKitObserverMode == true && ApphudUtils.shared.isFlutter {
            return false
        } else {
            return true
        }
    }

    internal func startRequest(path: ApphudEndpoint, apiVersion: ApphudApiVersion = .APIV4, params: [String: Any]?, method: ApphudHttpMethod, useDecoder: Bool = false, retry: Bool = false, requestID: String? = nil, callback: ApphudHTTPResponseCallback?) {

        let timeout = path == .customers ? POST_CUSTOMERS_TIMEOUT : nil

        guard !suspended else {
            let message = "Unable to perform API requests, because your account has been suspended."
            apphudLog(message, forceDisplay: true)
            Task { @MainActor in
                callback?(false, nil, nil, ApphudError(message: message), NSURLErrorUnknown, 0, 0)
            }
            return
        }

        let identityV1 = ApphudInternal.shared.isIdentityV1

        // Registrations and purchases carry legacy_device_id and go on; the rest waits for the first one
        // to answer, then is built and sent. Identity version 2 only.
        if !identityV1, path != .customers && path != .subscriptions, firstRegistrationHold.holdIfClosed({ [weak self] in
            self?.startRequest(path: path, apiVersion: apiVersion, params: params, method: method, useDecoder: useDecoder,
                               retry: retry, requestID: requestID, callback: callback)
        }) {
            return
        }

        let version = identityV1 ? path.v1APIVersion : apiVersion
        if let request = makeRequest(path: path.value, apiVersion: version, params: params, method: method, defaultTimeout: timeout, requestID: requestID) {
            Task(priority: .userInitiated) {

                let retries: Int
                let retryDelay: TimeInterval

                if retry {
                    retries = ApphudInternal.shared.customRegistrationAttemptsCount ?? APPHUD_DEFAULT_RETRIES
                    retryDelay = 1.0
                } else {
                    retries = 0
                    retryDelay = 0
                }

                let response = await start(request: request, useDecoder: useDecoder, retries: retries, delay: retryDelay, canTriggerHostFallback: path.canTriggerHostFallback)

                Task { @MainActor in
                    callback?(response.0, response.1, response.2, response.3, response.4, response.5, response.6)
                }
            }
        } else {
            let message = "Failed to build request for \(path.value)"
            apphudLog(message, forceDisplay: true)
            // Always answer the caller: a dropped callback leaves whoever awaits it —
            // a transaction submission, for one — waiting forever.
            Task { @MainActor in
                callback?(false, nil, nil, ApphudError(message: message), NSURLErrorUnknown, 0, 0)
            }
        }
    }

    internal func loadScreenHtmlData(screenID: String? = nil, url: URL? = nil, callback: @escaping (String?, Error?) -> Void) {
        guard screenID != nil || url != nil else {
            callback(nil, nil)
            return
        }

        let cacheId = screenID ?? url?.absoluteString ?? ""

        if let data = cachedScreenData(id: cacheId), let string = String(data: data, encoding: .utf8) {
            callback(string, nil)
            apphudLog("using cached html data for \(screenID != nil ? "screen id = \(screenID!)" : "url = \(url!)")", logLevel: .all)
            return
        }

        let request: URLRequest?
        if let screenID = screenID {
            request = makeScreenRequest(screenID: screenID)
        } else if let url = url {
            request = requestInstance(url: url)
        } else {
            request = nil
        }

        if let request = request {
            apphudLog("started loading screen html data:\(request)", logLevel: .all)

            let task = session.dataTask(with: request) { (data, response, error) in
                var string: String?
                if let data = data, let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode < 299,
                   let stringData = String(data: data, encoding: .utf8) {
                    self.cacheScreenData(id: cacheId, html: data)
                    string = stringData
                }
                DispatchQueue.main.async {
                    callback(string, error)
                }
            }
            task.resume()

        } else {
            callback(nil, nil)
        }
    }

    private func cachedScreenData(id: String) -> Data? {
        guard var url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        url = url.appendingPathComponent(id).appendingPathExtension("html")

        if FileManager.default.fileExists(atPath: url.path),
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let creationDate = attrs[.creationDate] as? Date,
           Date().timeIntervalSince(creationDate) < ApphudInternal.shared.cacheTimeout,
           let data = try? Data(contentsOf: url) {
            return data
        }

        return nil
    }

    private func cacheScreenData(id: String, html: Data) {
        guard var url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return }
        url = url.appendingPathComponent(id).appendingPathExtension("html")

        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }

        try? html.write(to: url)
    }

    internal func makeScreenRequest(screenID: String) -> URLRequest? {

        var urlString: String
        if ApphudInternal.shared.isIdentityV1 {
            let deviceID: String = ApphudInternal.shared.currentDeviceID
            urlString = "\(domainUrlString)/preview_screen/\(screenID)?api_key=\(apiKey)&locale=\(Locale.current.identifier)&device_id=\(deviceID)&v=2"
        } else {
            let identity = ApphudInternal.shared.identity
            let installationID = identity.installationID.addingPercentEncoding(withAllowedCharacters: .apphudQueryValueAllowed) ?? identity.installationID
            let anonymousID = identity.anonymousID.addingPercentEncoding(withAllowedCharacters: .apphudQueryValueAllowed) ?? identity.anonymousID
            urlString = "\(domainUrlString)/preview_screen/\(screenID)?api_key=\(apiKey)&locale=\(Locale.current.identifier)&installation_id=\(installationID)&anonymous_id=\(anonymousID)&v=2"
        }
        let customerId = ApphudInternal.shared.currentCustomerID
        if !customerId.isEmpty {
            urlString += "&customer_id=\(customerId)"
        }

        if let url = URL(string: urlString) {
            return requestInstance(url: url)
        }

        return nil
    }

    private func makeRequest(path: String, apiVersion: ApphudApiVersion, params: [String: Any]?, method: ApphudHttpMethod, defaultTimeout: TimeInterval? = nil, requestID: String? = nil) -> URLRequest? {

        var request: URLRequest?

        var url: URL?

        let urlString = "\(domainUrlString)/\(apiVersion.rawValue)/\(path)"
        let customerId = ApphudInternal.shared.currentCustomerID

        if method == .get {
            var components = URLComponents(string: urlString)
            var items: [URLQueryItem] = [URLQueryItem(name: "api_key", value: apiKey)]
            if !customerId.isEmpty {
                items.append(URLQueryItem(name: "customer_id", value: customerId))
            }
            if let requestParams = params {
                for key in requestParams.keys {
                    items.append(URLQueryItem(name: key, value: (requestParams[key] as? LosslessStringConvertible)?.description))
                }
            }
            components?.queryItems = items
            url = components?.url
        } else {
            url = URL(string: urlString)
        }
        guard let finalURL = url else {
            return nil
        }

        var platform = "ios"
        #if os(macOS)
        platform = "macos"
        #endif

        request = requestInstance(url: finalURL)
        request?.httpMethod = method.rawValue
        request?.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request?.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Accept")
        request?.setValue(platform, forHTTPHeaderField: "X-Platform")
        request?.setValue(self.sdkType, forHTTPHeaderField: "X-SDK")
        request?.setValue(requestID ?? UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
        request?.setValue(sdkVersion, forHTTPHeaderField: "X-SDK-VERSION")
        request?.setValue("Apphud \(platform) (\(self.sdkType) \(sdkVersion))", forHTTPHeaderField: "User-Agent")

        request?.timeoutInterval = defaultTimeout ?? (method == .get ? GET_TIMEOUT : POST_TIMEOUT)

        if method != .get {
            var finalParams: [String: Any] = ["api_key": apiKey]
            if !customerId.isEmpty {
                finalParams["customer_id"] = customerId
            }
            if params != nil {
                finalParams.merge(params!, uniquingKeysWith: {$1})
            }
            if let data = try? JSONSerialization.data(withJSONObject: finalParams, options: [.prettyPrinted]) {
                request?.httpBody = data
            }
        }

        if ApphudUtils.shared.logLevel == .all {
            var string: String = ""
            if let data = request?.httpBody, let str = String(data: data, encoding: .utf8) {
                string = str
            }
            apphudLog("Start \(method) request \(request?.url?.absoluteString ?? "") timeout:\(String(request?.timeoutInterval ?? 0)) params: \(ApphudHttpClient.redactingSecrets(string))", logLevel: .all)
        } else {
            apphudLog("Start \(method) request \(request?.url?.absoluteString ?? "")")
        }

        return request
    }

    internal func start(request: URLRequest, callback: @escaping ApphudStringCallback) {
        let task = session.dataTask(with: request) { (data, _, error) in
            var string: String?
            if data != nil {
                string = String(data: data!, encoding: .utf8)
            }
            DispatchQueue.main.async {
                callback(string, error)
            }
        }
        task.resume()
    }

    private func start(request: URLRequest, useDecoder: Bool = false, retries: Int, delay: TimeInterval, canTriggerHostFallback: Bool = false) async -> ApphudHTTPResponse {

        let startDate = Date()
        let method = request.httpMethod ?? ""

        do {
            let result: (Data, URLResponse, Int)
            if retries > 0 {
                result = try await asyncSession.data(for: request, retries: retries, delay: delay)
            } else {
                let resp = try await asyncSession.data(for: request)
                result = (resp.0, resp.1, 1)
            }

            guard let httpResponse = result.1 as? HTTPURLResponse else {
                return (false, nil, nil, nil, NSURLErrorUnknown, 0, 1)
            }

            let apphudResponse: ApphudParsedResponse = parseResponse(request: request, httpResponse: httpResponse, data: result.0, parseJson: !useDecoder || apphudIsSandbox())

            let requestDuration = Date().timeIntervalSince(startDate)

            let finalHttpResponse: ApphudHTTPResponse = (apphudResponse.0, apphudResponse.1, apphudResponse.2, apphudResponse.3, apphudResponse.4, requestDuration, result.2)

            return finalHttpResponse

        } catch {
            let apphudError = error as? ApphudError
            let attempts = apphudError?.attempts ?? retries

            let code = (error as NSError?)?.code ?? NSURLErrorUnknown

            if ApphudUtils.shared.logLevel == .all {
                apphudLog("Request \(method) \(request.url?.absoluteString ?? "") failed with code: \(code) after: \(attempts) attempts error: \(error.localizedDescription)", logLevel: .all)
            } else {
                apphudLog("Request \(method) \(request.url?.absoluteString ?? "") failed with code: \(code) after: \(attempts) attempts error: \(error.localizedDescription)")
            }

            // If an important request fails because the gateway host is unreachable (e.g. blocked in
            // certain regions), try to switch to an alternative host provided by the remote fallback
            // file. Subsequent requests and retries will automatically use the new host.
            let hostUnreachable = [NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorSecureConnectionFailed].contains(code)
            if hostUnreachable && canTriggerHostFallback {
                Task { await loadFallbackHostIfNeeded() }
            }

            // Handle any errors that occurred during the request
            return (false, nil, nil, error, code, 0, attempts)
        }
    }

    /// `parseJson` is for a success: a failure's body is always read, its 422 error code is the answer (the restore
    /// codes of a web paywall link, for one), also where a success goes to a decoder.
    internal func parseResponse(request: URLRequest, httpResponse: HTTPURLResponse, data: Data, parseJson: Bool) -> ApphudParsedResponse {

        let method = request.httpMethod ?? ""
        let code = httpResponse.statusCode

        let dictionary: [String: Any]?
        if parseJson || !(200..<300).contains(code) {
            dictionary = try? JSONSerialization.jsonObject(with: data, options: []) as? [String: Any]
        } else {
            dictionary = nil
        }

        if let requestID = request.allHTTPHeaderFields?["Idempotency-Key"] as? String, let responseID = httpResponse.allHeaderFields["idempotency-key"] as? String ?? httpResponse.allHeaderFields["Idempotency-Key"] as? String, !requestID.isEmpty, !responseID.isEmpty, requestID != responseID {
            apphudLog("Invalid Response for \(String(describing: request.url))", logLevel: .all)
            let error = ApphudError(message: "Invalid HTTP Response")
            return (false, nil, data, error, 400)
        }

        if code >= 200 && code < 300 {
            if let dictionary = dictionary {
                if ApphudUtils.shared.logLevel == .all,
                   let json = try? JSONSerialization.data(withJSONObject: dictionary, options: .prettyPrinted),
                   let string = String(data: json, encoding: .utf8) {
                    apphudLog("Request \(method) \(request.url?.absoluteString ?? "") success with response: \n\(string)", logLevel: .all)
                } else {
                    apphudLog("Request \(method) \(request.url?.absoluteString ?? "") success")
                }
            }
            return (true, dictionary, data, nil, code)
        }

        if ApphudUtils.shared.logLevel == .all {
            apphudLog("Request \(method) \(request.url?.absoluteString ?? "") failed with code: \(code)", logLevel: .all)
        } else {
            apphudLog("Request \(method) \(request.url?.absoluteString ?? "") failed with code: \(code)")
        }

        if code == 422 && dictionary != nil {
            let modifiedError = self.parseError(dictionary!)
            return (false, nil, data, modifiedError, code)
        } else {
            let error = ApphudError(message: "HTTP Request Failed")
            return (false, nil, data, error, code)
        }
    }

    /// A web paywall restore token is a one-time key to a paid customer: never in a log or a log file.
    internal static func redactingSecrets(_ text: String) -> String {
        // JSON (`"restore_token" : "…"`) and a query (`restore_token=…`).
        let rules: [(pattern: String, template: String)] = [
            (#"("restore_token"\s*:\s*)"[^"]*""#, #"$1"[FILTERED]""#),
            (#"(restore_token=)[^&#\s"]*"#, "$1[FILTERED]")
        ]
        return rules.reduce(text) {
            $0.replacingOccurrences(of: $1.pattern, with: $1.template, options: .regularExpression)
        }
    }

    internal func parseError(_ dictionary: [String: Any]) -> Error {
        if let errors = dictionary["errors"] as? [[String: Any]], let errorDict = errors.first,
           let errorMessage = errorDict["title"] as? String {
            let idString = errorDict["id"] as? String

            let error = ApphudError(message: (idString ?? "") + " " + errorMessage)
            error.apiErrorCode = errorDict["code"] as? String
            error.apiErrorMeta = errorDict["meta"] as? [String: Any]
            return error
        } else if let errors = dictionary["errors"] as? [[String: Any]], let errorDict = errors.first,
                  let code = errorDict["code"] as? String {
            // No title: the code still tells the answer.
            let error = ApphudError(message: "HTTP Request Failed: \(code)", code: 422)
            error.apiErrorCode = code
            error.apiErrorMeta = errorDict["meta"] as? [String: Any]
            return error
        } else {
            // A failure must never surface as a nil error: callers treat a nil error
            // as backend acknowledgement and may finish a paid transaction on it.
            return ApphudError(message: "HTTP Request Failed", code: 422)
        }
    }
}

extension URLRequest {
    public func cURL(pretty: Bool = false) -> String {
        let newLine = pretty ? "\\\n" : ""
        let method = (pretty ? "--request " : "-X ") + "\(self.httpMethod ?? "GET") \(newLine)"
        let url: String = (pretty ? "--url " : "") + "\'\(self.url?.absoluteString ?? "")\' \(newLine)"

        var cURL = "curl "
        var header = ""
        var data: String = ""

        if let httpHeaders = self.allHTTPHeaderFields, httpHeaders.keys.count > 0 {
            for (key, value) in httpHeaders {
                header += (pretty ? "--header " : "-H ") + "\'\(key): \(value)\' \(newLine)"
            }
        }

        if let bodyData = self.httpBody, let bodyString = String(data: bodyData, encoding: .utf8), !bodyString.isEmpty {
            data = "--data '\(bodyString)'"
        }

        cURL += method + url + header + data

        return cURL
    }
}

/// While `legacy_device_id` is still to be sent (the first launch after an update): on v4 the backend
/// finds this installation only once a registration has carried it, so other requests wait for the
/// launch's first registration to finish, successfully or not, for `limit` at most.
internal final class ApphudFirstRegistrationHold {
    static let limit: TimeInterval = 10

    private let lock = NSLock()
    private var closed = false
    private var generation = 0
    private var waiting: [() -> Void] = []

    var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    func close(limit: TimeInterval = ApphudFirstRegistrationHold.limit) {
        lock.lock()
        closed = true
        generation += 1
        let current = generation
        lock.unlock()
        DispatchQueue.global().asyncAfter(deadline: .now() + limit) { [weak self] in
            self?.open(generation: current)
        }
    }

    func open() {
        open(generation: nil)
    }

    /// Keeps `request` for later while closed: true when it was kept.
    func holdIfClosed(_ request: @escaping () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard closed else { return false }
        waiting.append(request)
        return true
    }

    /// `generation`: the close a limit belongs to; a later close keeps its own.
    private func open(generation expected: Int?) {
        lock.lock()
        guard closed, expected == nil || expected == generation else {
            lock.unlock()
            return
        }
        closed = false
        let released = waiting
        waiting.removeAll()
        lock.unlock()
        released.forEach { $0() }
    }
}
