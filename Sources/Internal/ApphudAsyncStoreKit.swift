//
//  ApphudAsyncStoreKit.swift
//  ApphudSDK
//
//  Created by Renat Kurbanov on 27.01.2023.
//

import Foundation
import StoreKit
import SwiftUI

#if os(visionOS)
import UIKit
#endif

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, visionOS 1.0, *)
internal class ApphudAsyncStoreKit {

    static let shared = ApphudAsyncStoreKit()
    var isPurchasing: Bool = false
    var transactionsListener = ApphudAsyncTransactionObserver()
    var purchaseIntentsListener = ApphudPurchaseIntentsObserver()
    var productsLoaded = false

    /// The options of the last StoreKit 2 purchase, kept for tests.
    internal var lastPurchaseOptions = Set<Product.PurchaseOption>()

    /// The StoreKit call that shows the payment sheet; tests replace it, because StoreKitTest never
    /// answers a purchase with an old transaction as the App Store does.
    @MainActor internal var startPurchase: (Product, Any?, Set<Product.PurchaseOption>) async throws -> Product.PurchaseResult = { product, scene, options in
        #if os(iOS) || os(tvOS) || os(macOS) || os(watchOS)
        return try await product.purchase(options: options)
        #else
        return try await product.purchase(confirmIn: (scene as! UIScene), options: options)
        #endif
    }

    /// Touching this method forces the lazy singleton (and both listeners) to start.
    func startObserving() {}

    private var productsStorage = ApphudProductsStorage()

    func products() async -> [Product] {
        let prs = await productsStorage.readProducts()
        return Array(prs)
    }

    func fetchProducts() async throws -> [Product] {
        let ids = await ApphudInternal.shared.fetchAllAvailableProductIDs()
        return try await fetchProducts(ids, isLoadingAllAvailable: true)
    }

    func fetchProductIfNeeded(_ id: String) async throws {
        _ = try await fetchProduct(id, discardable: true)
    }

    func fetchProduct(_ id: String, discardable: Bool = false) async throws -> Product? {

        if let product = await productsStorage.readProducts().first(where: { $0.id == id }) {
            return product
        }

        if await productsStorage.isRequested(id) && discardable {
            apphudLog("Product [\(id)] is already requested, skipping")
            return nil
        }

        do {
            await productsStorage.request(id)
            let products = try await fetchProducts([id], isLoadingAllAvailable: false)
            await productsStorage.finishRequest(id)
            return products.first
        } catch {
            await productsStorage.finishRequest(id)
            throw error
        }
    }

    func fetchProducts(_ ids: Set<String>, isLoadingAllAvailable: Bool) async throws -> [Product] {
        do {
            apphudLog("Requesting products from the App Store: \(ids)")
            let loadedProducts = try await Product.products(for: ids)
            if loadedProducts.count > 0 {
                apphudLog("Successfully fetched Products from the App Store:\n \(loadedProducts.map { $0.id })")
            }

            await productsStorage.append(loadedProducts)

            if isLoadingAllAvailable { productsLoaded = true }

            return loadedProducts
        } catch {
            apphudLog("Failed to request Products from the App Store with error: \(error)")
            throw error
        }
    }

    /// - parameter addsCurrentAppAccountToken: `false` when `extraOptions` already holds the token the
    ///   purchase must send (or deliberately none): a promotional offer is signed for one token.
    /// - parameter promotionalOfferID: the promotional offer `extraOptions` carries, if any.
    @MainActor
    internal func purchaseResult(product: Product, _ scene: Any? = nil, commitmentPlan: Bool, apphudProduct: ApphudProduct?, fromScreen: Bool = false, isPurchasing: Binding<Bool>? = nil, extraOptions: Set<Product.PurchaseOption> = [], addsCurrentAppAccountToken: Bool = true, promotionalOfferID: String? = nil) async -> ApphudAsyncPurchaseResult {
        self.isPurchasing = true
        await productsStorage.append(product)
        isPurchasing?.wrappedValue = true

        var options = Set<Product.PurchaseOption>()
        options.formUnion(extraOptions)

        if #available(iOS 26.4, macOS 26.4, tvOS 26.4, watchOS 26.4, visionOS 26.4, *) {
            let isSupported = await product.isCommitmentPlanSupported()
            if commitmentPlan && isSupported {
                options.insert(.billingPlanType(.monthly))
            }
        }

        if addsCurrentAppAccountToken, let token = ApphudStoreKitWrapper.shared.appAccountToken() {
            options.insert(.appAccountToken(token))
            if !ApphudInternal.shared.isIdentityV1 {
                ApphudStoreKitWrapper.rememberPurchaseToken(token, identity: ApphudInternal.shared.identity)
            }
        }
        lastPurchaseOptions = options

        // StoreKit 2 may answer a purchase of the subscription already active on the device by
        // itself, so the result is judged against the state before the purchase.
        var before = await Self.stateBeforePurchase(of: product)
        var purchaseStart = Date()

        do {

            ApphudLoggerService.shared.paywallCheckoutInitiated(apphudProduct: apphudProduct, productId: product.id, screenId: nil)
            apphudLog("Starting StoreKit2 purchase of \(product.id), options: \(options.count)", forceDisplay: true)
            var result = try await startPurchase(product, scene, options)
            apphudLog("StoreKit2 purchase returned for \(product.id)", forceDisplay: true)

            var transaction: StoreKit.Transaction?
            var transactionJws: String?
            var purchaseError: Error?
            var isPendingPurchase = false

            // While an expired period of the subscription is unfinished, StoreKit answers a purchase
            // with it and shows no payment sheet. Process what is left, then really purchase.
            var returnedOld = false
            if let old = await Self.oldTransaction(in: result, of: product, before: before, purchaseStart: purchaseStart, promotionalOfferID: promotionalOfferID) {
                apphudLog("StoreKit2 returned the old transaction [\(old.unsafePayloadValue.id), \(product.id)] instead of a purchase, processing it and purchasing again", forceDisplay: true)
                // An upload takes and clears the product being purchased. It belongs to the purchase
                // below, not to the old transactions.
                let purchasingProduct = ApphudInternal.shared.purchasingProduct
                ApphudInternal.shared.purchasingProduct = nil
                if let error = await Self.processOldTransactions(of: product, returned: old) {
                    throw error
                }
                ApphudInternal.shared.purchasingProduct = purchasingProduct
                // StoreKit may have delivered more periods during the uploads.
                before = await Self.stateBeforePurchase(of: product)
                purchaseStart = Date()
                result = try await startPurchase(product, scene, options)
                apphudLog("StoreKit2 repeated purchase returned for \(product.id)", forceDisplay: true)
                returnedOld = await Self.oldTransaction(in: result, of: product, before: before, purchaseStart: purchaseStart, promotionalOfferID: promotionalOfferID) != nil
            }

            var returnedUnchanged = false
            if let activeBefore = before.active, case .success(.verified(let trx)) = result, trx.id == activeBefore.transactionID {
                returnedUnchanged = !(await Self.awaitAppliedChange(product: product, before: activeBefore,
                                                                    returnedTransactionID: trx.id, promotionalOfferID: promotionalOfferID,
                                                                    wait: ApphudActiveSubscriptionPurchase.renewalWait(purchaseDuration: Date().timeIntervalSince(purchaseStart))))
            }

            switch result {
            case .success(let verificationResult):
                switch verificationResult {
                case .verified(let trx) where returnedOld:
                    apphudLog("StoreKit2 returned the old transaction [\(trx.id), \(trx.productID)] again; nothing was purchased", forceDisplay: true)
                    let notProcessed = ApphudError(message: "StoreKit returned an old transaction of \(trx.productID) and did not process the purchase", code: APPHUD_OLD_TRANSACTION_RETURNED)
                    ApphudLoggerService.shared.paywallPaymentError(paywallId: apphudProduct?.paywallId, placementId: apphudProduct?.placementId, productId: product.id, error: notProcessed.apphudErrorMessage())
                    purchaseError = notProcessed
                case .verified(let trx) where returnedUnchanged:
                    // The existing transaction came back without the App Store being contacted:
                    // nothing was bought, so it is neither submitted nor reported as a purchase.
                    apphudLog("StoreKit2 returned the active subscription [\(trx.id), \(trx.productID)] unchanged, offer: \(promotionalOfferID ?? "none"); nothing was purchased", forceDisplay: true)
                    let notProcessed = ApphudError(message: "Subscription \(trx.productID) is already active; StoreKit did not process the purchase", code: APPHUD_SUBSCRIPTION_ALREADY_ACTIVE)
                    ApphudLoggerService.shared.paywallPaymentError(paywallId: apphudProduct?.paywallId, placementId: apphudProduct?.placementId, productId: product.id, error: notProcessed.apphudErrorMessage())
                    purchaseError = notProcessed
                case .verified(let trx):
                    if !ApphudInternal.shared.isIdentityV1 {
                        ApphudInternal.shared.observedTransactions.recordSDKPurchase(trx.id)
                    }
                    transaction = trx
                    transactionJws = verificationResult.jwsRepresentation
                case .unverified(let trx, let verificationError):
                    // An unverified transaction is never submitted: it is left unfinished
                    // and re-checked, so StoreKit can redeliver a verified copy later.
                    apphudLog("Received unverified transaction [\(trx.id), \(trx.productID)] from StoreKit2: \(verificationError)", forceDisplay: true)
                    ApphudInternal.shared.setNeedToCheckTransactions()
                    purchaseError = ApphudError(message: "Transaction failed StoreKit verification: \(verificationError.localizedDescription)")
                }
            case .pending:
                isPendingPurchase = true
                apphudLog("Purchase of \(product.id) is pending (e.g. Ask to Buy)", forceDisplay: true)
            case .userCancelled:
                ApphudLoggerService.shared.paywallPaymentCancelled(paywallId: apphudProduct?.paywallId, placementId: apphudProduct?.placementId, product: product)
                purchaseError = StoreKitError.userCancelled
            default:
                apphudLog("Purchase of \(product.id) returned unknown result: \(result)", forceDisplay: true)
                purchaseError = ApphudError(message: "Unknown StoreKit purchase result")
            }

            if let transaction {
                // Master parity: a purchase that went through StoreKit but whose
                // submission the backend rejected must surface that error — clients
                // gating on `result.error == nil` would otherwise unlock without a
                // validated purchase. The transaction stays unfinished and retried.
                let submitError = await Self.processWhenIdle(transaction, jws: transactionJws, fromScreen: fromScreen,
                                                             session: ApphudInternal.shared.receiptSessionGeneration)
                if purchaseError == nil {
                    purchaseError = submitError
                }
            }

            self.isPurchasing = false
            isPurchasing?.wrappedValue = false
            ApphudInternal.shared.runDeferredTransactionCheckIfNeeded()

            return ApphudInternal.shared.asyncPurchaseResult(product: product, transaction: transaction, error: purchaseError, isPending: isPendingPurchase)

        } catch {
            // Some iOS versions do send the purchase of the active subscription to the App Store,
            // which re-enables auto-renew (and schedules the offer) yet throws `unknown`, as
            // StoreKit 1 failed with `SKError.unknown`. Judge such a purchase by what changed.
            if case StoreKitError.unknown = error, let activeBefore = before.active,
               await Self.awaitAppliedChange(product: product, before: activeBefore, returnedTransactionID: nil, promotionalOfferID: promotionalOfferID,
                                             wait: ApphudActiveSubscriptionPurchase.renewalWait(purchaseDuration: Date().timeIntervalSince(purchaseStart))) {
                apphudLog("StoreKit2 purchase of \(product.id) threw \(error), but the App Store applied it to the active subscription", forceDisplay: true)
                self.isPurchasing = false
                isPurchasing?.wrappedValue = false
                ApphudInternal.shared.runDeferredTransactionCheckIfNeeded()
                return ApphudInternal.shared.asyncPurchaseResult(product: product, transaction: nil, error: nil)
            }

            ApphudLoggerService.shared.paywallPaymentError(paywallId: apphudProduct?.paywallId, placementId: apphudProduct?.placementId, productId: product.id, error: error.apphudErrorMessage())

            self.isPurchasing = false
            isPurchasing?.wrappedValue = false
            ApphudInternal.shared.runDeferredTransactionCheckIfNeeded()
            return ApphudInternal.shared.asyncPurchaseResult(product: product, transaction: nil, error: error)
        }
    }

    /// Transactions currently being submitted. The same transaction is delivered to both
    /// the direct purchase call and the `Transaction.updates` listener: the first arrival
    /// owns submitting and finishing it, and any later arrival awaits that same work
    /// instead of duplicating it — so the purchase caller still sees the real outcome.
    /// A task's value is `nil` when the transaction was handled (submitted or already
    /// known) and the submission error otherwise — the purchase path surfaces it.
    @MainActor private static var processingTransactions = [UInt64: Task<Error?, Never>]()

    @MainActor
    @discardableResult
    internal static func processTransaction(_ transaction: StoreKit.Transaction, jws: String?, fromScreen: Bool = false, automatic: Bool = false) async -> Error? {

        if let inFlight = processingTransactions[transaction.id] {
            apphudLog("Transaction \(transaction.id) is already being processed, awaiting its result", logLevel: .debug)
            return await inFlight.value
        }

        let generation = ApphudInternal.shared.observedTransactions.generation
        let task = Task { @MainActor in
            let sdk = ApphudInternal.shared
            let submitError = await sdk.handleTransactionResult(transaction, jws: jws, fromScreen: fromScreen, automatic: automatic)
            if submitError == nil {
                if sdk.isIdentityV1 {
                    await transaction.finish()
                } else {
                    let ownsFinish = !automatic || sdk.observedTransactions.isSDKPurchase(transaction.id) || !ApphudUtils.shared.storeKitObserverMode
                    if ownsFinish && sdk.observedTransactions.claimFinish(transaction.id, generation: generation) {
                        await transaction.finish()
                    }
                }
            }
            if !sdk.isIdentityV1 { sdk.observedTransactions.processingEnded(transaction.id, generation: generation) }
            return submitError
        }

        processingTransactions[transaction.id] = task
        let submitError = await task.value
        processingTransactions[transaction.id] = nil
        if (submitError as? ApphudError)?.code == APPHUD_RECEIPT_UPLOAD_BUSY {
            busyTransactions[transaction.id] = (transaction, jws, fromScreen, automatic)
            // The upload that was in the way may have ended before this line.
            if ApphudInternal.shared.submittingTransaction == nil { scheduleBusyTransactions() }
        }
        return submitError
    }

    /// Transactions rejected because another receipt upload was running. StoreKit redelivers an
    /// unfinished transaction only at the next launch, and until then answers a purchase of its
    /// product with it, so they are processed again as soon as that upload ends.
    @MainActor private static var busyTransactions = [UInt64: (transaction: StoreKit.Transaction, jws: String?, fromScreen: Bool, automatic: Bool)]()
    @MainActor private static var busyTransactionsTask: Task<Void, Never>?

    /// After a logout they wait for StoreKit to redeliver them, as every other unfinished transaction does.
    @MainActor
    internal static func forgetBusyTransactions() {
        busyTransactions.removeAll()
    }

    /// Processes the rejected transactions one at a time, newest first: once the backend has the
    /// latest period, the earlier ones are already tracked and are finished without an upload.
    /// Waits while a purchase is in flight, as `checkTransactionsNow` does: an upload would take the
    /// paywall of that purchase. `runDeferredTransactionCheckIfNeeded` starts it again afterwards.
    @MainActor
    internal static func scheduleBusyTransactions() {
        guard !busyTransactions.isEmpty, busyTransactionsTask == nil else { return }
        busyTransactionsTask = Task { @MainActor in
            while ApphudInternal.shared.submittingTransaction == nil,
                  !shared.isPurchasing, !ApphudStoreKitWrapper.shared.isPurchasing,
                  let next = busyTransactions.values.max(by: { $0.transaction.purchaseDate < $1.transaction.purchaseDate }) {
                busyTransactions[next.transaction.id] = nil
                await processTransaction(next.transaction, jws: next.jws, fromScreen: next.fromScreen, automatic: next.automatic)
            }
            busyTransactionsTask = nil
        }
    }

    /// True while a submission for this transaction is in flight (used by tests and by
    /// the legacy payment queue observer to avoid duplicating work).
    @MainActor
    internal static func isProcessing(transactionID: UInt64) -> Bool {
        processingTransactions[transactionID] != nil
    }

    func fetchLatestTransaction() async -> VerificationResult<StoreKit.Transaction>? {
        var latestTransaction: VerificationResult<StoreKit.Transaction>?

        for await result in StoreKit.Transaction.all {
            if case .verified(let transaction) = result {
                if latestTransaction == nil || latestTransaction!.unsafePayloadValue.purchaseDate < transaction.purchaseDate {
                    latestTransaction = result
                }
            }
        }

        return latestTransaction
    }

    #if os(iOS) || os(tvOS) || os(macOS) || os(watchOS)
    @MainActor
    func purchase(product: Product, commitmentPlan: Bool = false, apphudProduct: ApphudProduct?, fromScreen: Bool = false, isPurchasing: Binding<Bool>? = nil, extraOptions: Set<Product.PurchaseOption> = [], addsCurrentAppAccountToken: Bool = true, promotionalOfferID: String? = nil) async -> ApphudAsyncPurchaseResult {
        return await purchaseResult(product: product, commitmentPlan: commitmentPlan, apphudProduct: apphudProduct, fromScreen: fromScreen, isPurchasing: isPurchasing, extraOptions: extraOptions, addsCurrentAppAccountToken: addsCurrentAppAccountToken, promotionalOfferID: promotionalOfferID)
    }
    #else
    @MainActor
    func purchase(product: Product, scene: UIScene, apphudProduct: ApphudProduct?, fromScreen: Bool = false, isPurchasing: Binding<Bool>? = nil, extraOptions: Set<Product.PurchaseOption> = [], addsCurrentAppAccountToken: Bool = true, promotionalOfferID: String? = nil) async -> ApphudAsyncPurchaseResult {
        return await purchaseResult(product: product, scene, commitmentPlan: false, apphudProduct: apphudProduct, fromScreen: fromScreen, isPurchasing: isPurchasing, extraOptions: extraOptions, addsCurrentAppAccountToken: addsCurrentAppAccountToken, promotionalOfferID: promotionalOfferID)
    }
    #endif

    // MARK: - Purchase answered with an old transaction

    /// The product's subscription and transactions on the device right before a purchase.
    private struct StateBeforePurchase {
        /// The latest transaction's state, whether or not its period has ended by the device clock.
        let latest: ApphudActiveSubscriptionState?
        /// The same state when the subscription is active.
        let active: ApphudActiveSubscriptionState?
        /// The transactions the device has; empty when the subscription is active.
        let knownIDs: Set<UInt64>
    }

    @MainActor
    private static func stateBeforePurchase(of product: Product) async -> StateBeforePurchase {
        let latest = await subscriptionState(for: product)
        let active = latest.flatMap { $0.expirationDate > ApphudInternal.shared.transactionNow() ? $0.state : nil }
        return StateBeforePurchase(latest: latest?.state, active: active, knownIDs: active == nil ? await knownTransactionIDs(of: product) : [])
    }

    /// Every transaction of the subscription the device has now. Empty for other product types: an
    /// unfinished consumable is a purchase to deliver.
    private static func knownTransactionIDs(of product: Product) async -> Set<UInt64> {
        guard product.type == .autoRenewable else { return [] }
        var ids = Set<UInt64>()
        for await result in StoreKit.Transaction.all where result.unsafePayloadValue.productID == product.id {
            ids.insert(result.unsafePayloadValue.id)
        }
        for await result in StoreKit.Transaction.unfinished where result.unsafePayloadValue.productID == product.id {
            ids.insert(result.unsafePayloadValue.id)
        }
        return ids
    }

    /// The transaction in `result` when it is an ended period the device had before the purchase.
    ///
    /// A device clock set ahead makes an active period look ended. StoreKit returns an old transaction
    /// at once, so after a purchase that showed the payment sheet the renewal state decides instead.
    @MainActor
    private static func oldTransaction(in result: Product.PurchaseResult, of product: Product, before: StateBeforePurchase, purchaseStart: Date,
                                       promotionalOfferID: String?) async -> VerificationResult<StoreKit.Transaction>? {
        guard case .success(let verification) = result, case .verified(let transaction) = verification,
              ApphudOldTransaction.isOld(id: transaction.id, knownBefore: before.knownIDs, expirationDate: transaction.expirationDate,
                                         revocationDate: transaction.revocationDate, now: ApphudInternal.shared.transactionNow()) else { return nil }
        let wait = ApphudActiveSubscriptionPurchase.renewalWait(purchaseDuration: Date().timeIntervalSince(purchaseStart))
        if wait > 0, transaction.revocationDate == nil, let latest = before.latest, latest.transactionID == transaction.id,
           await awaitAppliedChange(product: product, before: latest, returnedTransactionID: transaction.id, promotionalOfferID: promotionalOfferID, wait: wait) {
            return nil
        }
        return verification
    }

    /// Submits and finishes the returned transaction and the product's other unfinished ones, newest
    /// first. Returns the first error: that transaction stays unfinished and would come back.
    @MainActor
    private static func processOldTransactions(of product: Product, returned: VerificationResult<StoreKit.Transaction>) async -> Error? {
        let sdk = ApphudInternal.shared
        let session = sdk.receiptSessionGeneration
        let returnedID = returned.unsafePayloadValue.id
        var left = [returnedID: returned]
        for await result in StoreKit.Transaction.unfinished {
            if case .verified(let transaction) = result, transaction.productID == product.id { left[transaction.id] = result }
        }
        for result in left.values.sorted(by: { $0.unsafePayloadValue.purchaseDate > $1.unsafePayloadValue.purchaseDate }) {
            let transaction = result.unsafePayloadValue
            // The backend gives an unknown purchase to the customer who sends it. Another account's
            // transactions are sent only when StoreKit returned them, which blocks this purchase;
            // the rest follow the automatic rule, and its first purchase stays for its owner.
            let anotherAccounts = transaction.id != returnedID && sdk.isAnotherAccountsToken(transaction.appAccountToken)
            let error = await processWhenIdle(transaction, jws: result.jwsRepresentation, automatic: anotherAccounts, session: session)
            if Task.isCancelled { return CancellationError() }
            if let error, !anotherAccounts || session != sdk.receiptSessionGeneration { return error }
        }
        return nil
    }

    /// Processes a transaction the purchase waits for. A receipt upload that is running would reject it,
    /// so waits for that upload to end first, for up to 15 seconds or until the caller is canceled.
    /// - parameter session: the session the transaction is processed for; a logout ends it.
    @MainActor
    private static func processWhenIdle(_ transaction: StoreKit.Transaction, jws: String?, fromScreen: Bool = false, automatic: Bool = false,
                                        session: UUID) async -> Error? {
        let sdk = ApphudInternal.shared
        let start = Date()
        while sdk.submittingTransaction != nil, session == sdk.receiptSessionGeneration, Date().timeIntervalSince(start) < 15 {
            do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
        }
        guard session == sdk.receiptSessionGeneration else {
            return ApphudError(message: "Transaction canceled because the user changed")
        }
        return await processTransaction(transaction, jws: jws, fromScreen: fromScreen, automatic: automatic)
    }

    // MARK: - Purchase of the active subscription

    /// The state of the product's latest transaction and the end of its period; `nil` when there is
    /// none, it was revoked or upgraded, or the product is not an auto-renewable subscription.
    @MainActor
    private static func subscriptionState(for product: Product) async -> (state: ApphudActiveSubscriptionState, expirationDate: Date)? {
        guard product.type == .autoRenewable,
              case .verified(let transaction)? = await StoreKit.Transaction.latest(for: product.id),
              transaction.revocationDate == nil, !transaction.isUpgraded,
              let expirationDate = transaction.expirationDate,
              let statuses = try? await product.subscription?.status,
              let status = statuses.first(where: { $0.transaction.unsafePayloadValue.originalID == transaction.originalID }),
              case .verified(let renewalInfo) = status.renewalInfo else {
            return nil
        }
        let renewsIntoProduct = renewalInfo.willAutoRenew && (renewalInfo.autoRenewPreference ?? product.id) == product.id
        return (ApphudActiveSubscriptionState(transactionID: transaction.id, renewsIntoProduct: renewsIntoProduct, renewalOfferID: renewalInfo.offerID), expirationDate)
    }

    /// Re-reads the renewal state for up to `wait` seconds when the purchase left the active
    /// subscription's transaction in place: the App Store updates the device a few seconds after
    /// `purchase()` returns. `true` once the purchase is seen applied.
    private static func awaitAppliedChange(product: Product, before: ApphudActiveSubscriptionState, returnedTransactionID: UInt64?,
                                           promotionalOfferID: String?, wait: TimeInterval) async -> Bool {
        let start = Date()
        while true {
            let after = await subscriptionState(for: product)?.state
            let applied = ApphudActiveSubscriptionPurchase.didApply(before: before, after: after, returnedTransactionID: returnedTransactionID,
                                                                    promotionalOfferID: promotionalOfferID)
            if applied { return true }
            guard Date().timeIntervalSince(start) < wait else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }
}

/// Tells an ended subscription period StoreKit returned again from a purchase.
enum ApphudOldTransaction {
    static func isOld(id: UInt64, knownBefore: Set<UInt64>, expirationDate: Date?, revocationDate: Date?, now: Date) -> Bool {
        guard knownBefore.contains(id) else { return false }
        if revocationDate != nil { return true }
        guard let expirationDate else { return false }
        return expirationDate <= now
    }
}

/// An active auto-renewable subscription as StoreKit reports it on the device.
struct ApphudActiveSubscriptionState: Equatable {
    let transactionID: UInt64
    /// Auto-renew is on and the next renewal is this product, not another one in the group.
    let renewsIntoProduct: Bool
    let renewalOfferID: String?
}

/// Decides whether a purchase of the subscription that is already active did anything.
///
/// StoreKit 2 can answer such a purchase on the device: it returns the existing transaction at
/// once without contacting the App Store, so a promotional offer is not applied and auto-renew
/// is not re-enabled. When the purchase does reach the App Store, the existing transaction comes
/// back too (or `unknown` is thrown), and the change reaches the device seconds later as a new
/// transaction or in the renewal state. StoreKit 1
/// always sent the purchase to the App Store, which applied it and then failed the payment with
/// `SKError.unknown` because no new transaction was due.
enum ApphudActiveSubscriptionPurchase {

    /// - parameter before: the state before the purchase; `nil` when no subscription to the product was active.
    /// - parameter after: the state after the purchase.
    /// - parameter returnedTransactionID: the transaction `purchase()` returned; `nil` when it threw.
    /// - parameter promotionalOfferID: the promotional offer the purchase requested, if any.
    /// - returns: `true` when the purchase took effect: a new transaction, the requested offer now
    ///   scheduled with auto-renew on, or — without an offer — the subscription renewing.
    /// How long to wait for the renewal state to change. A purchase that returned at once showed
    /// no payment sheet, so the App Store was not contacted and nothing will change; after the
    /// sheet the App Store updates the device a few seconds after `purchase()` returns.
    static func renewalWait(purchaseDuration: TimeInterval) -> TimeInterval {
        purchaseDuration < 1 ? 0 : 10
    }

    static func didApply(before: ApphudActiveSubscriptionState?, after: ApphudActiveSubscriptionState?,
                         returnedTransactionID: UInt64?, promotionalOfferID: String?) -> Bool {
        guard let before else { return returnedTransactionID != nil }
        if let returnedTransactionID, returnedTransactionID != before.transactionID { return true }
        guard let after else { return false }
        // A transaction that appeared after `purchase()` returned: the App Store processed the
        // purchase (a promotional offer bought during the current period starts a new transaction).
        if after.transactionID != before.transactionID { return true }
        guard after.renewsIntoProduct else { return false }
        if let promotionalOfferID { return after.renewalOfferID == promotionalOfferID }
        // A returned, still renewing subscription was already purchased; a thrown purchase
        // counts only when it made the subscription renew into this product again.
        return returnedTransactionID != nil || !before.renewsIntoProduct
    }
}

/// Listens to StoreKit 2 purchase intents: promoted in-app purchases started on the
/// App Store product page, and win-back offers (iOS 18+). Replaces the StoreKit 1
/// `paymentQueue(_:shouldAddStorePayment:for:)` handler — Apple forbids using both.
final class ApphudPurchaseIntentsObserver {

    var intentsTask: Task<Void, Never>?

    init() {
        // PurchaseIntent exists on iOS/iPadOS 16.4+, macCatalyst 16.4+ and macOS 14.4+ only.
        #if os(iOS) || os(macOS)
        guard #available(iOS 16.4, macOS 14.4, *) else { return }
        intentsTask = Task(priority: .background) {
            for await intent in PurchaseIntent.intents {
                await Self.handle(product: intent.product)
            }
        }
        #endif
    }

    deinit {
        intentsTask?.cancel()
    }

    @available(iOS 16.4, macOS 14.4, *)
    @MainActor
    private static func handle(product: Product) async {
        if let callback = ApphudInternal.shared.delegate?.apphudShouldStartAppStoreDirectPurchase(product: product) {
            ApphudInternal.shared.purchase(productId: product.id, product: nil, validate: true, purchasingFromScreen: false, callback: callback)
            return
        }

        // Bridge for delegates still implementing the legacy SKProduct-based method.
        let skProduct: SKProduct? = await withCheckedContinuation { continuation in
            ApphudStoreKitWrapper.shared.fetchProducts(productIds: [product.id]) { products in
                continuation.resume(returning: products?.first)
            }
        }

        if let skProduct, let callback = ApphudInternal.shared.delegate?.apphudShouldStartAppStoreDirectPurchase(skProduct) {
            ApphudInternal.shared.purchase(productId: product.id, product: nil, validate: true, purchasingFromScreen: false, callback: callback)
        }
    }
}

@available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *)
final class ApphudAsyncTransactionObserver {

    var updates: Task<Void, Never>?

    init() {
        updates = newTransactionListenerTask()
    }

    deinit {
        updates?.cancel()
    }

    private func newTransactionListenerTask() -> Task<Void, Never> {
        Task(priority: .background) {
            for await verificationResult in StoreKit.Transaction.updates {
                self.handle(updatedTransaction: verificationResult)
            }
        }
    }

    internal func handle(updatedTransaction verificationResult: VerificationResult<StoreKit.Transaction>) {
        guard case .verified(let transaction) = verificationResult else {
            if case .unverified(let unsignedTransaction, _) = verificationResult {
                apphudLog("Received unverified transaction [\(unsignedTransaction.id), \(unsignedTransaction.productID)] from StoreKit2")
                ApphudInternal.shared.setNeedToCheckTransactions()
            }
            return
        }

        let jws = verificationResult.jwsRepresentation

        if !ApphudUtils.shared.storeKitObserverMode {
            Task { @MainActor in
                // Duplicate delivery of a transaction the direct purchase path is already
                // submitting is filtered inside processTransaction by transaction id.
                await ApphudAsyncStoreKit.processTransaction(transaction, jws: jws, automatic: true)
            }
        } else {
            apphudLog("Received transaction [\(transaction.id), \(transaction.productID)] from StoreKit2")
            Task { @MainActor in
                await ApphudInternal.shared.handleTransaction(transaction, jws: jws, automatic: true)
            }
        }
    }
}
