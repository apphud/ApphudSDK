//
//  ApphudWebPaywall.swift
//  ApphudSDK
//

import Foundation

/**
 The result of a return from a web paywall to the app: `Apphud.handleWebPaywallReturn(url:completion:)`, or a return link
 that `Apphud.handleOpen(url:)` or `Apphud.continueUserActivity(_:)` received.
 */
public enum ApphudWebPaywallReturnResult {
    /// The user has premium access (`Apphud.hasPremiumAccess()` is `true`).
    case success(ApphudUser)
    /// The customer was updated, but the purchase is not in Apphud yet. It comes with a later update:
    /// `ApphudDelegate.apphudSubscriptionsUpdated(_:)` tells about it.
    case pending
    /// The customer could not be updated, for example without a network connection.
    case failed(Error)
}

/**
 The result of a web purchase restore: by the one-time link from the purchase email, by email, or by the web user ID.
 */
public enum ApphudWebRestoreResult {
    /// The purchase is restored on this device. Check `Apphud.hasPremiumAccess()` for the access.
    case restored(ApphudUser)
    /**
     The link has expired or was already used, or the restore was by email: Apphud sent a new link to the purchase
     email. Tell the user to open it on this device. `email` is the address it went to, masked when it comes from the
     link (`j***@gmail.com`).
     */
    case checkEmail(email: String?)
    /// The purchase belongs to another user who signed in to your app. Nothing changed on this device.
    case belongsToOtherUser
    /// The restore failed: an invalid link, no connection, or nobody to restore.
    case failed(Error)
}
