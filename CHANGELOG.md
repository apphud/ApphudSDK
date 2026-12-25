# Changelog

## 4.9.1

- Buying an expired subscription again now shows the payment sheet on the first call. Before, StoreKit 2 could answer the purchase with an old unfinished renewal and show no sheet, and the SDK reported it as a purchase, so `purchase()` returned without an error while nothing was bought. The SDK now sends such renewals to Apphud, finishes them and purchases again. If an old renewal cannot be sent, the purchase returns that error. If StoreKit returns an old transaction again, it returns the new `APPHUD_OLD_TRANSACTION_RETURNED` (-988).
- Renewals that arrive together, for example at launch, are now all processed. Before, those that arrived while another one was being sent stayed unfinished until the next launch.

## 4.9.0

- Web paywalls are now supported. A web paywall is a page that Apphud hosts, where the user pays with Stripe or Paddle. Use `ApphudPlacement.isWebPaywall` to recognize one. Open it in the default browser with `Apphud.showWebPaywall(placementIdentifier:debug:)` or `showWebPaywall(placement:debug:)`, or get the address with `Apphud.webPaywallURL(placement:debug:)` and open it yourself. Do not open it in a web view: Apple Pay does not work there. The page sends its own paywall events, so the SDK does not send `paywall_shown` for it. For an hour after it builds the address, the SDK refreshes the customer each time the app becomes active, so the purchase shows even when the user comes back without the return link.
- The return link of a web paywall (`/_apphud/return` on your deeplink subdomain) is handled by `Apphud.handleOpen(url:)` and `continueUserActivity(_:)`. The SDK refreshes the customer until the user has premium access (up to about 20 seconds) and reports `ApphudWebPaywallReturnResult` (`.success`, `.pending` or `.failed`) to the new `ApphudDelegate.apphudDidFinishWebPaywallReturn(_:)`. If you route links yourself, call `Apphud.handleWebPaywallReturn(url:completion:)`.
- A web purchase can be restored with the one-time link from the purchase email (`/_apphud/open/…?restore_token=…`). `handleOpen(url:)` and `continueUserActivity(_:)` restore it automatically and report `ApphudWebRestoreResult` (`.restored`, `.checkEmail`, `.belongsToOtherUser` or `.failed`) to the new `ApphudDelegate.apphudDidFinishWebRestore(_:)`. To choose when the restore happens, for example after your own login, call `Apphud.setAutoRestoreWebPurchases(false)`, recognize the link with `Apphud.isWebRestoreLink(_:)`, and restore it with `Apphud.attributeFromWeb(url:)`. The new `Apphud.attributeFromWeb(data:) async` returns the same result for a restore by email or by web user ID. `attributeFromWeb(data:callback:)` accepts `restore_token` too.
- Web paywall links get no deep link attribution. A restore token is removed from any link the SDK sends as attribution, and it never appears in the SDK logs.
- `attributeFromWeb(data:callback:)` now returns `false` when the user registration fails or the user logs out before the request finishes. Before, the callback waited until a later registration succeeded, and after a logout it could stay uncalled.
- New `ApphudSubscription.managementURL`: for Stripe and Paddle subscriptions, a link to the payment provider's customer portal, where the user can cancel the subscription or change the plan or the card. `nil` for App Store subscriptions.
- A subscription whose product is in no permission group is no longer dropped from the user. The backend sends such web subscriptions with `group_id: null`.

## 4.8.0

- A subscription bought again after it expired or was refunded is now sent to Apphud, so premium access comes at once. Before, the SDK finished the new transaction without sending it while a cached subscription had the same original transaction id, and access waited for the App Store server notification. On-time renewals are still not sent.
- Expired permission groups are now refreshed after registration. Before, `permissionGroups()` kept returning the first cached list after the groups changed in the dashboard. The cached list still loads at once, `permissionGroups()` returns it until the refresh finishes, and a failed refresh is retried at the next launch. The cache lifetime is the one set by `setPaywallsCacheTimeout(_:)`. With identity version 1, an expired cache also requests the products at launch.

## 4.7.4

- `Apphud.platform`, `PlatformProtocol` and `PlatformUserPropertyKeyDescribing` are now available to platform integrations through `@_spi(Platform) import ApphudSDK`. A plain `import ApphudSDK` sees no change.

## 4.7.3

- A purchase of the subscription that is already active on the device (for example a promotional offer on the same product after the user turned off auto-renew) is no longer reported as successful when StoreKit 2 returns the existing transaction without contacting the App Store. It now fails with `APPHUD_SUBSCRIPTION_ALREADY_ACTIVE` (-990) and the transaction is not submitted again. StoreKit 2 answers this way in the same app session that bought the product; in a later session the purchase reaches the App Store.
- When the App Store does apply such a purchase (a new transaction, auto-renew turned back on, or the promotional offer scheduled for the next renewal), it is reported as successful once the device reflects the change, up to 10 seconds after the payment sheet closes.

## 4.7.2

- Deferred deep link attribution (`requestDeferredDeeplinkAttribution()`) no longer creates a hidden web view or sends `visitor_id`. This avoids a rare crash on first launch on iOS 27 (`NSInternalInconsistencyException` in Screen Time's `webBrowserSettings.hasPasscode` observer).
- The deferred result now arrives right after registration, without the web view's delay. Set the deep link handler (in `start(...)` or with `setDeeplinkHandler(_:)`) before calling `requestDeferredDeeplinkAttribution()`: a result that arrives while no handler is set is not delivered.

## 4.7.1

- Fix subscription purchases being skipped when the device clock is set ahead.
