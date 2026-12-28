//
//  ApphudError.swift
//  Apphud, Inc
//
//  Created by ren6 on 31.05.2020.
//  Copyright © 2020 Apphud Inc. All rights reserved.
//

import Foundation

/**
 Custom Apphud wrapper around NSError.
 */
public let APPHUD_ERROR_NO_INTERNET = -999
public let APPHUD_NO_PRODUCTS = -998
public let APPHUD_INVALID_IDENTIFIER = -992
public let APPHUD_DEFAULT_RETRIES: Int = 3
public let APPHUD_MAX_INITIAL_LOAD_TIME: TimeInterval = 10.0
public let APPHUD_PAYWALL_SCREEN_LOAD_TIMEOUT: TimeInterval = 10.0
public let APPHUD_INFINITE_RETRIES: Int = 999_999
public let APPHUD_PAYWALL_SCREEN_NOT_FOUND: Int = -995
public let APPHUD_PAYWALL_SCREEN_INVALID: Int = -992
public let APPHUD_PAYWALL_LOAD_TIMEOUT: Int = -994
/// The purchase was for the subscription that is already active on the device and StoreKit
/// returned it unchanged: no promotional offer was applied and auto-renew was not re-enabled.
public let APPHUD_SUBSCRIPTION_ALREADY_ACTIVE: Int = -990
/// StoreKit answered the purchase with an old transaction again, after the SDK had processed it:
/// nothing was bought and the payment sheet was not shown.
public let APPHUD_OLD_TRANSACTION_RETURNED: Int = -988
/// Another receipt upload was running, so this transaction was not submitted yet.
internal let APPHUD_RECEIPT_UPLOAD_BUSY: Int = -989

public class ApphudError: NSError, @unchecked Sendable {

    private let codeDomain = "com.apphud.error"

    var attempts: Int?

    /// The `code` of the backend's first error in a 422 answer, such as `restore_link_expired`.
    var apiErrorCode: String?

    /// The `meta` of that error, when the backend sent one.
    var apiErrorMeta: [String: Any]?

    public func networkIssue() -> Bool {
        let noInternetErrors = [NSURLErrorNotConnectedToInternet, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost, APPHUD_ERROR_NO_INTERNET]
        return noInternetErrors.contains(code)
    }

    init(message: String, code: Int = 0) {
        super.init(domain: codeDomain, code: code, userInfo: [NSLocalizedDescriptionKey: message])
    }

    init(error: Error) {
        super.init(domain: (error as NSError).domain, code: (error as NSError).code, userInfo: [NSLocalizedDescriptionKey: (error as NSError).localizedDescription])
    }

    init(httpErrorCode: Int, attempts: Int) {
        super.init(domain: codeDomain, code: httpErrorCode, userInfo: [NSLocalizedDescriptionKey: "HTTP Request Failed"])
        self.attempts = attempts
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

extension NSError {
    var apphudUnderlyingErrorCode: Int {

        if let error = userInfo["NSUnderlyingError"] as? NSError {
            return error.code
        }

        return -1
    }

    var apphudUnderlyingErrorDescription: String? {

        if let error = userInfo["NSUnderlyingError"] as? NSError {
            return error.localizedFailureReason
        }

        return nil
    }
}
