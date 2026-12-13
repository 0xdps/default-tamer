//
//  LicensingManager.swift
//  Default Tamer
//
//  Manages Power plan licensing.
//
//  All NubeAuth communication is proxied through the Default Tamer backend
//  (/api/auth, /api/subscription, /api/checkout, /api/promo) so the app
//  contains no NubeAuth URLs, app IDs, or price IDs.
//
//  Flow:
//  1. User taps "Get Power Plan" / "I already have Power" → opens /upgrade in browser
//  2. Website handles OAuth (Google) and issues a one-time activation code
//  3. Website fires defaulttamer://activate?code=<code>[&upgraded=true]
//  4. App confirms the account, exchanges the code, then stores the app token
//  5. App calls GET /api/subscription and POST /api/seats/activate
//  6. validateOnLaunch() / validateOnForeground() re-checks silently
//

import AppKit
import Foundation
import Security

// MARK: - Promo validation

struct PromoValidationResult {
    let valid: Bool
    let discountCents: Int?
    let adjustedTotal: Int?
    let reason: String?
    let promotionName: String?

    /// Human-readable error suitable for display in the UI.
    var errorMessage: String {
        guard !valid else { return "" }
        switch reason {
        case "code_not_found":                           return "Invalid promo code."
        case "promotion_inactive", "code_inactive":      return "This promo code is no longer active."
        case "promotion_not_started":                    return "This promo code isn't active yet."
        case "promotion_expired":                        return "This promo code has expired."
        case "code_exhausted",
             "promotion_max_redemptions_reached":        return "This promo code has reached its usage limit."
        case "plan_not_eligible":                        return "This promo code isn't valid for this plan."
        case "interval_not_eligible":                   return "This promo code isn't valid for this billing period."
        case "existing_customer":                       return "This promo code is for new customers only."
        case "already_redeemed":                        return "You've already used this promo code."
        default:                                         return "This promo code is not valid."
        }
    }
}

// MARK: - LicensingManager

/// The activation state of this device's seat in the user's plan.
/// Defined in SeatManager.swift and re-exported here for backward compatibility.

@MainActor
final class LicensingManager: ObservableObject {
    static let shared = LicensingManager()

    @Published private(set) var status: LicenseStatus?
    @Published private(set) var isValidating = false
    @Published var retryExhaustedMessage: String?

    /// Called synchronously after `status` changes so rule locking does not wait on a publisher.
    var onStatusChanged: (@MainActor () -> Void)?

    /// Seat manager handles device activation, heartbeats, and deactivation.
    let seatManager = SeatManager()

    /// Convenience accessor — exposes seat activation state for UI bindings.
    var activationState: ActivationState { seatManager.activationState }

    private let appTokenKey       = "appToken"
    private let userIdKey         = "userId"
    private let cachedStatusKey   = "cachedLifetimeLicenseStatus"
    private let cachedStatusAtKey = "cachedLifetimeLicenseStatusAt"
    /// Paid features survive a failed re-check only inside this window.
    private let offlineGraceInterval: TimeInterval = 7 * 24 * 60 * 60
    private var lastValidated: Date?

    private let defaults = UserDefaults.standard

    /// Minimum interval between automatic subscription checks (foreground resume).
    /// The user opening the app or manually triggering a check bypasses this.
    private let foregroundCheckInterval: TimeInterval = 3600  // 1 hour

    /// How often the opportunistic background poll runs. This is what lets the
    /// app notice a purchase made directly on the website — no deep link click,
    /// no foreground event, no visit to the Power tab required. It only fires
    /// while this Mac is signed in (has an app token) and not already on a paid
    /// plan; once paid, the hourly foreground check and the 12h seat heartbeat
    /// are enough to keep status current.
    private let backgroundPollInterval: TimeInterval = 10 * 60  // 10 minutes
    private var backgroundPollTimer: Timer?

    private init() {
        restoreCachedStatus()
        seatManager.onActivationChanged = { [weak self] in
            guard let self else { return }
            switch self.activationState {
            case .deactivatedRemotely, .overLimit, .machineChangeLimit:
                self.cacheStatus(nil)
            default:
                break
            }
            self.objectWillChange.send()
            self.onStatusChanged?()
        }
        startBackgroundPolling()
    }

    /// Runs on a plain repeating timer added to the main run loop in `.common`
    /// mode, so it keeps firing even while a menu is tracking or no window is
    /// key — i.e. for the entire time the app is running in the menu bar,
    /// regardless of whether it's frontmost or showing the purchase page.
    private func startBackgroundPolling() {
        backgroundPollTimer?.invalidate()
        let timer = Timer(timeInterval: backgroundPollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollForExternalPurchase() }
        }
        timer.tolerance = backgroundPollInterval * 0.2
        RunLoop.main.add(timer, forMode: .common)
        backgroundPollTimer = timer
    }

    private func pollForExternalPurchase() {
        guard let appToken = Keychain.load(key: appTokenKey) else { return }
        guard status?.plan.isPaid != true else { return }
        appLogger.debug("Background poll: checking for a plan activated outside the app")
        Task { await checkSubscription(appToken: appToken) }
    }

    // MARK: - Offline / cached status

    /// Restores the last known license status from UserDefaults so the app
    /// doesn't immediately show "not signed in" when offline.
    private func restoreCachedStatus() {
        guard let data = defaults.data(forKey: cachedStatusKey),
              let cached = try? JSONDecoder().decode(LicenseStatus.self, from: data) else { return }
        if cached.plan.isPaid && (!seatManager.hasStoredActivation || !isCachedLicenseUsable()) { return }
        applyStatus(cached)
        appLogger.info("Restored cached license status: \(cached.plan.displayName, privacy: .public)")
    }

    /// A paid cache is usable inside the offline grace window.
    private func isCachedLicenseUsable() -> Bool {
        guard let cachedAt = defaults.object(forKey: cachedStatusAtKey) as? Date else { return false }
        return Date().timeIntervalSince(cachedAt) <= offlineGraceInterval
    }

    /// Persists the current license status to UserDefaults for offline recovery.
    private func cacheStatus(_ newStatus: LicenseStatus?) {
        guard let newStatus else {
            defaults.removeObject(forKey: cachedStatusKey)
            defaults.removeObject(forKey: cachedStatusAtKey)
            return
        }
        if let data = try? JSONEncoder().encode(newStatus) {
            defaults.set(data, forKey: cachedStatusKey)
            defaults.set(Date(), forKey: cachedStatusAtKey)
        }
    }

    // MARK: - Public API

    /// Clears all cached license state. Used by tests for isolation.
    /// Does NOT touch the Keychain (app token) — only the in-memory and
    /// UserDefaults-cached status.
    func clearCachedStateForTesting() {
        applyStatus(nil)
        cacheStatus(nil)
        lastValidated = nil
    }

    private func applyStatus(_ newStatus: LicenseStatus?) {
        status = newStatus
        onStatusChanged?()
    }

    /// Whether this Mac has Power access, including the offline verification window.
    var hasPowerPlan: Bool {
        guard let status, status.plan.isPaid else { return false }
        if case .activated = activationState { return true }
        return activationState == .idle && seatManager.hasStoredActivation && isCachedLicenseUsable()
    }

    func isEnabled(_ feature: LicenseFeature) -> Bool {
        hasPowerPlan && (status?.has(feature) ?? false)
    }

    func reactivateThisMac() {
        seatManager.clearActivation()
        validateNow()
    }

    /// Called at app startup. Validates the stored app token against the backend.
    /// Throttled to avoid re-checking if we recently validated (e.g. app was
    /// only backgrounded briefly). Use `validateNow()` to force a check.
    func validateOnLaunch() {
        guard let appToken = Keychain.load(key: appTokenKey) else { return }
        if let last = lastValidated, Date().timeIntervalSince(last) < foregroundCheckInterval {
            appLogger.debug("Skipping launch validation — last checked \(Int(Date().timeIntervalSince(last)))s ago")
            return
        }
        Task { await checkSubscription(appToken: appToken) }
    }

    /// Called when the app returns to the foreground.
    /// Throttled — skips the network call if a check ran within the last hour.
    func validateOnForeground() {
        guard let appToken = Keychain.load(key: appTokenKey) else { return }
        if let last = lastValidated, Date().timeIntervalSince(last) < foregroundCheckInterval { return }
        Task { await checkSubscription(appToken: appToken) }
    }

    /// Forces an immediate subscription check, bypassing all throttling.
    /// Use this for user-initiated actions (e.g. tapping "Check status" in the UI).
    func validateNow() {
        guard let appToken = Keychain.load(key: appTokenKey) else { return }
        Task { await checkSubscription(appToken: appToken) }
    }

    /// Validates a promo code via the backend before opening any browser.
    /// Returns the result so the caller can show immediate feedback.
    func validatePromoCode(_ code: String) async -> PromoValidationResult {
        var request = URLRequest(url: SeatAPIConstants.promoValidateURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 15

        if let appToken = Keychain.load(key: appTokenKey) {
            request.setValue("Bearer \(appToken)", forHTTPHeaderField: "Authorization")
        }

        request.httpBody = try? JSONSerialization.data(withJSONObject: ["code": code])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            appLogger.info("[PromoValidate] HTTP \(statusCode, privacy: .public)")

            struct Response: Decodable {
                let valid: Bool
                let discountCents: Int?
                let adjustedTotal: Int?
                let reason: String?
                struct Promotion: Decodable { let name: String? }
                let promotion: Promotion?
            }

            let result = try JSONDecoder().decode(Response.self, from: data)
            return PromoValidationResult(
                valid: result.valid,
                discountCents: result.discountCents,
                adjustedTotal: result.adjustedTotal,
                reason: result.reason,
                promotionName: result.promotion?.name
            )
        } catch {
            appLogger.error("[PromoValidate] failed: \(error.localizedDescription, privacy: .public)")
            return PromoValidationResult(valid: false, discountCents: nil, adjustedTotal: nil, reason: nil, promotionName: nil)
        }
    }

    /// Handles `defaulttamer://activate?code=…`.
    ///
    /// The code is previewed, confirmed by the user, and only then exchanged.
    /// A mismatched device id is rejected. The returned app token is stored
    /// only after that exchange succeeds.
    func handleActivationCode(code: String, isPaymentCallback: Bool, confirmedDeviceId: String? = nil) {
        let installID = PersistenceManager.shared.installID
        if let did = confirmedDeviceId, !did.isEmpty, did != installID {
            presentActivationAlert(
                title: "This activation link is for a different Mac",
                message: "Start activation again from Default Tamer on this Mac."
            )
            return
        }

        Task {
            guard let preview = await requestActivation(code: code, deviceId: installID, redeem: false),
                  let accountLabel = preview.accountLabel else {
                presentActivationAlert(
                    title: "Activation link expired",
                    message: "Return to the upgrade page and try again."
                )
                return
            }

            guard confirmActivation(accountLabel: accountLabel) else { return }

            guard let redeemed = await requestActivation(code: code, deviceId: installID, redeem: true),
                  let token = redeemed.appToken, !token.isEmpty else {
                presentActivationAlert(
                    title: "Could not activate this Mac",
                    message: "The activation link was already used or has expired."
                )
                return
            }

            seatManager.stopHeartbeatTimer()
            seatManager.clearActivation()
            cacheStatus(nil)
            applyStatus(nil)
            Keychain.save(key: appTokenKey, value: token)
            if isPaymentCallback {
                await checkSubscriptionWithRetry(appToken: token)
            } else {
                await checkSubscription(appToken: token)
            }
        }
    }

    private struct ActivationExchangeResponse: Decodable {
        let accountLabel: String?
        let appToken: String?
    }

    private func requestActivation(code: String, deviceId: String, redeem: Bool) async -> ActivationExchangeResponse? {
        var request = URLRequest(url: SeatAPIConstants.activationExchangeURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 20
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "code": code,
            "device_id": deviceId,
            "redeem": redeem,
        ])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else { return nil }
            return try JSONDecoder().decode(ActivationExchangeResponse.self, from: data)
        } catch {
            appLogger.error("Activation exchange failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private func confirmActivation(accountLabel: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Activate Power on this Mac?"
        alert.informativeText = "This signs this Mac in as \(accountLabel)."
        alert.addButton(withTitle: "Activate")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .informational
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func presentActivationAlert(title: String, message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    /// Opens `/upgrade` in a browser so the user can sign in and activate an existing Power plan.
    /// Same pre-check as `startUpgrade`: if a stored token already has an active plan, skip browser.
    func startActivation(fallbackBrowserId: String? = nil) {
        guard let appToken = Keychain.load(key: appTokenKey) else {
            open(SeatAPIConstants.restoreURL, in: fallbackBrowserId)
            return
        }
        Task {
            await checkSubscription(appToken: appToken)
            guard status?.plan.isPaid != true else { return }
            open(SeatAPIConstants.restoreURL, in: fallbackBrowserId)
        }
    }

    /// Opens `/upgrade` in a browser to purchase or activate a Power plan.
    /// Performs a subscription pre-check first: if a stored token already has an active plan,
    /// `checkSubscription` will call `activateDevice` and update the UI without opening a browser.
    func startUpgrade(promoCode: String? = nil, fallbackBrowserId: String? = nil) {
        guard let appToken = Keychain.load(key: appTokenKey) else {
            // No stored session — open browser to sign in and purchase.
            open(SeatAPIConstants.upgradeURL(promoCode: promoCode), in: fallbackBrowserId)
            return
        }
        // User has a stored session. Re-check subscription first — covers the case
        // where they just paid in the browser and the app hasn't polled yet,
        // or where they already own the plan on another Mac and have seats available.
        // checkSubscription calls activateDevice automatically when the plan is active,
        // so if it succeeds the UI updates without ever opening a browser.
        Task {
            await checkSubscription(appToken: appToken)
            guard status?.plan.isPaid != true else { return }
            // Still no active plan — open the upgrade/purchase page.
            open(SeatAPIConstants.upgradeURL(promoCode: promoCode), in: fallbackBrowserId)
        }
    }

    // Open a URL in a specific browser, falling back to NSWorkspace if the browser can't be launched.
    private func open(_ url: URL, in browserId: String?) {
        if let browserId, !browserId.isEmpty,
           let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: browserId) {
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config, completionHandler: nil)
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Signs out — deactivates this device's seat on the server, then removes
    /// stored credentials and clears license state. The deactivation call is
    /// awaited before local state is cleared so the server seat is released
    /// first. If the network call fails, we still clear locally — the seat
    /// will be reclaimed by the heartbeat timeout on the server side.
    func signOut() {
        let capturedToken = Keychain.load(key: appTokenKey)
        Task {
            if let capturedToken {
                await seatManager.deactivate(appToken: capturedToken)
            }
            // Clear local state after the deactivation attempt completes (or times out).
            Keychain.delete(key: appTokenKey)
            Keychain.delete(key: userIdKey)
            applyStatus(nil)
            cacheStatus(nil)
        }
    }

    // MARK: - Private

    /// Checks the subscription status with retries. Used after payment callbacks
    /// to tolerate async Stripe webhook processing delays.
    private func checkSubscriptionWithRetry(appToken: String, maxAttempts: Int = 5, delaySeconds: UInt64 = 3) async {
        retryExhaustedMessage = nil
        for attempt in 1...maxAttempts {
            await checkSubscription(appToken: appToken)
            if status?.plan.isPaid == true { return }
            if attempt < maxAttempts {
                appLogger.info("Subscription not active yet (attempt \(attempt)/\(maxAttempts)), retrying in \(delaySeconds)s…")
                try? await Task.sleep(nanoseconds: delaySeconds * 1_000_000_000)
            }
        }
        appLogger.warning("Subscription still inactive after \(maxAttempts) attempts")
        retryExhaustedMessage = "Could not confirm your license. If you recently completed payment, please check your email or contact support."
    }

    /// Fetches subscription status from GET /api/subscription.
    private func checkSubscription(appToken: String) async {
        isValidating = true
        defer { isValidating = false }

        var request = URLRequest(url: SeatAPIConstants.subscriptionURL)
        request.setValue("Bearer \(appToken)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 30

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { return }

            if http.statusCode == 401 {
                appLogger.info("Session expired — clearing stored token")
                Keychain.delete(key: appTokenKey)
                Keychain.delete(key: userIdKey)
                applyStatus(nil)
                cacheStatus(nil)
                return
            }

            struct SubscriptionResponse: Decodable {
                let hasActivePlan: Bool
                let planSlug: String?
            }

            let result = try JSONDecoder().decode(SubscriptionResponse.self, from: data)

            let plan = LicensePlan(slug: result.planSlug)
            if result.hasActivePlan && plan.isPaid {
                let allFeatures = LicenseFeature.allCases.map(\.rawValue)
                let newStatus = LicenseStatus(
                    licenseId: "",
                    plan: plan,
                    features: allFeatures
                )
                applyStatus(newStatus)
                appLogger.info("✅ License active — plan: \(plan.displayName, privacy: .public)")

                if seatManager.hasStoredActivation {
                    seatManager.startHeartbeatTimer()
                    await seatManager.heartbeatDevice(appToken: appToken)
                } else {
                    // Restore an existing seat before trying to assign one.
                    let alreadyRegistered = await seatManager.checkDeviceStatus(appToken: appToken)
                    if !alreadyRegistered {
                        await seatManager.activateDevice(appToken: appToken)
                    }
                }
                if case .activated = seatManager.activationState {
                    cacheStatus(newStatus)
                }
            } else {
                let freeStatus = LicenseStatus(licenseId: "", plan: .free, features: [])
                applyStatus(freeStatus)
                cacheStatus(freeStatus)
                appLogger.info("Subscription inactive or free plan")
            }
            lastValidated = Date()
        } catch {
            appLogger.error("Subscription check failed: \(error.localizedDescription, privacy: .public)")
            if let current = status, current.plan.isPaid, !isCachedLicenseUsable() {
                let freeStatus = LicenseStatus(licenseId: "", plan: .free, features: [])
                applyStatus(freeStatus)
                cacheStatus(freeStatus)
                seatManager.markServerUnreachable()
            } else if status == nil {
                seatManager.markServerUnreachable()
            }
        }
    }
}
