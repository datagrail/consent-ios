import Foundation

#if canImport(UIKit)
    import UIKit
#endif

/// Main entry point for DataGrail Consent SDK
public class DataGrailConsent {
    /// Shared singleton instance
    public static let shared = DataGrailConsent()

    /// SDK log level. Default is .none (no logging in production).
    /// Set to .debug to see all internal SDK logging.
    public static var logLevel: LogLevel {
        get { Logger.logLevel }
        set { Logger.logLevel = newValue }
    }

    private var manager: ConsentManager?
    private var configUrl: URL?
    /// Bumped by every ``initialize(configUrl:completion:)`` and ``reset()``, so a config fetch
    /// started by an earlier session never reports into ``initialize(configUrl:onConfigError:completion:)``'s
    /// handler after it is superseded.
    private var configErrorGeneration = 0
    private let configErrorLock = NSLock()
    private var _onConsentChangedCallback: ((ConsentPreferences) -> Void)?
    private let callbackLock = NSLock()

    private var onConsentChangedCallback: ((ConsentPreferences) -> Void)? {
        get {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            return _onConsentChangedCallback
        }
        set {
            callbackLock.lock()
            defer { callbackLock.unlock() }
            _onConsentChangedCallback = newValue
        }
    }

    /// Internal (not private) so tests can exercise `initialize` on an instance other than `shared`.
    init() {}

    // MARK: - Initialization

    /// Initialize the DataGrail Consent SDK
    /// - Parameters:
    ///   - configUrl: URL to fetch consent configuration from
    ///   - completion: Completion handler with result
    public func initialize(
        configUrl: URL,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        initialize(
            configUrl: configUrl,
            networkClient: NetworkClient(),
            storage: ConsentStorage(),
            completion: completion
        )
    }

    /// Initialize the DataGrail Consent SDK, and be told when a config refresh fails but the SDK
    /// carries on with the cached config (TRUST-3254). Same shape as consent-react's `onConfigError`
    /// option on `initialize`: the handler applies to this `initialize` call only, not to later ones.
    ///
    /// Every `initialize` fetches the config. When that fetch fails and a config from an earlier
    /// launch is cached, initialization still succeeds with the cached config, and `onConfigError`
    /// receives the failure, using the same ``ConsentError`` cases a failed uncached fetch reports:
    /// ``ConsentError/configNotPublished(statusCode:)`` (a definite 4xx), ``ConsentError/httpError(statusCode:message:)``,
    /// ``ConsentError/networkError(_:)`` (transport failures and timeouts), ``ConsentError/parseError(_:)``
    /// (a body that is not a config, including well-formed JSON of the wrong shape) or
    /// ``ConsentError/validationError(_:)``. It is for logging and monitoring only: the cached config
    /// is already in use.
    ///
    /// - Called at most once per `initialize`, on the main queue, before `completion`.
    /// - Not called when the fetch succeeds, when the server answers 304 and the cache is served, or
    ///   when no cached config exists (the fetch then fails `initialize` and `completion` carries the error).
    /// - Never called for a superseded session: once ``reset()`` or another `initialize` runs, a
    ///   fetch still in flight for this one does not report.
    ///
    /// - Parameters:
    ///   - configUrl: URL to fetch consent configuration from.
    ///   - onConfigError: Receives a refresh failure masked by the cached config.
    ///   - completion: Completion handler with result.
    public func initialize(
        configUrl: URL,
        onConfigError: @escaping (ConsentError) -> Void,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        initialize(
            configUrl: configUrl,
            networkClient: NetworkClient(),
            storage: ConsentStorage(),
            onConfigError: onConfigError,
            completion: completion
        )
    }

    func initialize(
        configUrl: URL,
        networkClient: NetworkClient,
        storage: ConsentStorage,
        onConfigError: ((ConsentError) -> Void)? = nil,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        // A new session: an earlier session's fetch in flight no longer reports anywhere.
        let generation = bumpConfigErrorGeneration()
        // Validate URL scheme
        guard let scheme = configUrl.scheme, scheme == "https" || scheme == "http" else {
            DispatchQueue.main.async {
                completion(
                    .failure(.invalidConfiguration("Config URL must use http or https scheme")))
            }
            return
        }

        // Validate URL host
        guard configUrl.host != nil else {
            DispatchQueue.main.async {
                completion(.failure(.invalidConfiguration("Config URL must have a valid host")))
            }
            return
        }

        self.configUrl = configUrl

        let configService = ConfigService(
            networkClient: networkClient,
            storage: storage
        )
        if let onConfigError {
            configService.onCachedFallbackError = { [weak self] error in
                DispatchQueue.main.async {
                    guard let self, self.isCurrentConfigErrorGeneration(generation) else { return }
                    onConfigError(error)
                }
            }
        }

        // Extract privacy domain from config URL
        let privacyDomain = configUrl.host ?? "consent.datagrail.io"

        let consentService = ConsentService(
            networkClient: networkClient,
            storage: storage,
            privacyDomain: privacyDomain
        )

        let manager = ConsentManager(
            storage: storage,
            configService: configService,
            consentService: consentService
        )

        self.manager = manager

        // Load configuration
        manager.loadConfig(from: configUrl) { result in
            switch result {
            case .success:
                // Retry any pending requests on initialization
                manager.retryPendingRequests { _, _ in
                    // Silent retry, don't block initialization
                }
                DispatchQueue.main.async { completion(.success(())) }
            case let .failure(error):
                Logger.error("DataGrailConsent initialization failed: \(error.logSafeDescription)")
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    // MARK: - Consent Status

    /// Check if consent banner should be automatically displayed
    /// Returns true when:
    /// - showBanner is true in config
    /// - User has not saved consent settings, OR config version has changed
    /// - Returns: true if banner should be auto-displayed, false otherwise
    /// - Throws: ConsentError.notInitialized if SDK not initialized
    public func shouldDisplayBanner() throws -> Bool {
        guard let manager else {
            throw ConsentError.notInitialized
        }
        return manager.shouldDisplayBanner()
    }

    /// Check if user has saved consent preferences
    /// - Returns: true if user has saved preferences, false otherwise
    /// - Throws: ConsentError.notInitialized if SDK not initialized
    public func hasUserConsent() throws -> Bool {
        guard let manager else {
            throw ConsentError.notInitialized
        }
        return manager.hasUserConsent()
    }

    /// Get user's saved consent preferences
    /// - Returns: Saved preferences, or nil if user hasn't saved consent yet
    /// - Throws: ConsentError.notInitialized if SDK not initialized
    public func getUserPreferences() throws -> ConsentPreferences? {
        guard let manager else {
            throw ConsentError.notInitialized
        }
        return manager.getUserPreferences()
    }

    /// Get categories with their current consent state
    /// Returns saved preferences if available, otherwise returns default preferences from initialCategories
    /// Use this to always get category status regardless of whether the user has saved consent
    /// - Returns: Consent preferences representing the current category state
    /// - Throws: ConsentError.notInitialized if SDK not initialized
    public func getCategories() throws -> ConsentPreferences? {
        guard let manager else {
            throw ConsentError.notInitialized
        }
        return manager.getCategories()
    }

    /// Get the current configuration (for debugging)
    /// - Returns: Current config, or nil if not initialized
    public func getConfig() -> ConsentConfig? {
        manager?.config
    }

    /// Check if a specific category is enabled
    /// - Parameter category: The category GTM key (e.g., "category_marketing")
    /// - Returns: true if enabled, false otherwise
    /// - Throws: ConsentError.notInitialized if SDK not initialized
    public func isCategoryEnabled(_ category: String) throws -> Bool {
        guard let manager else {
            throw ConsentError.notInitialized
        }
        return manager.isCategoryEnabled(category)
    }

    // MARK: - Consent Management

    /// Save consent preferences
    /// - Parameters:
    ///   - preferences: The preferences to save
    ///   - completion: Completion handler with result
    public func savePreferences(
        _ preferences: ConsentPreferences,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        savePreferences(preferences, didStoreLocally: nil, completion: completion)
    }

    /// - Parameter didStoreLocally: Called once the choice is persisted, before the backend result
    private func savePreferences(
        _ preferences: ConsentPreferences,
        didStoreLocally: (() -> Void)?,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }

        // The choice is in force as soon as it is stored locally, so notify then rather than on the
        // backend result: a failed or offline sync is retried from the queue and must not leave the
        // app tracking against an opt-out.
        manager.savePreferences(preferences, onLocalSave: { [weak self] in
            didStoreLocally?()
            DispatchQueue.main.async {
                self?.onConsentChangedCallback?(preferences)
            }
        }, completion: { result in
            DispatchQueue.main.async {
                completion(result)
            }
        })
    }

    /// Accept all categories
    /// - Parameter completion: Completion handler with result
    public func acceptAll(completion: @escaping (Result<Void, ConsentError>) -> Void) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }

        guard let defaultPreferences = manager.getDefaultPreferences() else {
            completion(.failure(.notInitialized))
            return
        }

        // Enable all categories
        let allEnabled = ConsentPreferences(
            isCustomised: true,
            cookieOptions: defaultPreferences.cookieOptions.map {
                CategoryConsent(gtmKey: $0.gtmKey, isEnabled: true)
            }
        )

        savePreferences(allEnabled, completion: completion)
    }

    /// Reject all non-essential categories
    /// - Parameter completion: Completion handler with result
    public func rejectAll(completion: @escaping (Result<Void, ConsentError>) -> Void) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }

        guard let defaultPreferences = manager.getDefaultPreferences() else {
            completion(.failure(.notInitialized))
            return
        }

        // Only enable essential/always-on categories
        let essentialCategories = manager.getEssentialCategories()
        let onlyEssential = ConsentPreferences(
            isCustomised: true,
            cookieOptions: defaultPreferences.cookieOptions.map {
                CategoryConsent(
                    gtmKey: $0.gtmKey,
                    isEnabled: essentialCategories.contains($0.gtmKey)
                )
            }
        )

        savePreferences(onlyEssential, completion: completion)
    }

    /// Reset all consent data
    public func reset() {
        // A config fetch still in flight no longer reports to an `onConfigError` handler.
        bumpConfigErrorGeneration()
        manager?.reset()
    }

    @discardableResult
    private func bumpConfigErrorGeneration() -> Int {
        configErrorLock.lock()
        defer { configErrorLock.unlock() }
        configErrorGeneration += 1
        return configErrorGeneration
    }

    private func isCurrentConfigErrorGeneration(_ generation: Int) -> Bool {
        configErrorLock.lock()
        defer { configErrorLock.unlock() }
        return configErrorGeneration == generation
    }

    // MARK: - Banner Display

    /// Track that the banner was shown
    /// - Parameter completion: Completion handler with result
    public func trackBannerShown(completion: @escaping (Result<Void, ConsentError>) -> Void) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }

        manager.trackBannerOpen(completion: completion)
    }

    // MARK: - Callbacks

    /// Set callback to be notified when consent changes
    /// - Parameter callback: Callback to invoke with new preferences
    public func onConsentChanged(_ callback: @escaping (ConsentPreferences) -> Void) {
        onConsentChangedCallback = callback
    }

    // MARK: - Utility

    /// Retry any pending API requests
    /// - Parameter completion: Completion handler with (successCount, failureCount)
    public func retryPendingRequests(completion: @escaping (Int, Int) -> Void) {
        guard let manager else {
            completion(0, 0)
            return
        }

        manager.retryPendingRequests(completion: completion)
    }

    // MARK: - UI

    #if canImport(UIKit)
        /// Show the consent banner UI in modal style
        /// - Parameters:
        ///   - presentingViewController: The view controller to present from
        ///   - completion: Called with the user's choice once it is stored on the device, even if the sync to
        ///     DataGrail fails; nil if dismissed or the choice could not be stored
        public func showBanner(
            from presentingViewController: UIViewController,
            completion: @escaping (ConsentPreferences?) -> Void
        ) {
            showBanner(from: presentingViewController, style: .modal, completion: completion)
        }

        /// Show the consent banner UI with specified display style
        /// - Parameters:
        ///   - presentingViewController: The view controller to present from
        ///   - style: Display style (.modal or .fullScreen)
        ///   - textStyleConfig: Optional font overrides for banner text elements
        ///   - completion: Called with the user's choice once it is stored on the device, even if the sync to
        ///     DataGrail fails; nil if dismissed or the choice could not be stored
        public func showBanner(
            from presentingViewController: UIViewController,
            style: BannerDisplayStyle,
            textStyleConfig: BannerTextStyleConfig = BannerTextStyleConfig(),
            completion: @escaping (ConsentPreferences?) -> Void
        ) {
            guard let manager, let config = manager.config else {
                completion(nil)
                return
            }

            // Use getCategories() to get effective preferences (saved or default from initialCategories)
            let currentPreferences = manager.getCategories()
            let bannerVC = BannerViewController(
                config: config,
                initialPreferences: currentPreferences,
                displayStyle: style,
                textStyleConfig: textStyleConfig,
                completion: { [weak self] preferences in
                    guard let self, let preferences else {
                        completion(nil)
                        return
                    }

                    // A choice stored on the device is reported even when the sync fails, matching
                    // `onConsentChanged`; nil is only for a dismissal or a choice that was not stored.
                    var storedLocally = false
                    self.savePreferences(preferences, didStoreLocally: { storedLocally = true }, completion: { result in
                        switch result {
                        case .success:
                            completion(preferences)
                        case .failure:
                            completion(storedLocally ? preferences : nil)
                        }
                    })
                }
            )

            presentingViewController.present(bannerVC, animated: true)
        }
    #endif
}

// MARK: - Universal Consent

// In an extension, not the main class body, so the primary declaration stays inside
// SwiftLint's type_body_length limit. Same file: these call `manager` and
// `onConsentChangedCallback`, which are private and therefore file-scoped.
public extension DataGrailConsent {

    /// Binds the live config so the public Universal Consent calls can resolve the API key; see
    /// ``ConsentManager/resolveUniversalConsentApiKey(explicit:in:)`` for the precedence rules.
    /// On failure, reports the error through `completion` and returns `nil`.
    private func resolvedUniversalConsentApiKey<T>(
        _ explicit: String?,
        orFail completion: (Result<T, ConsentError>) -> Void
    ) -> String? {
        switch ConsentManager.universalConsentApiKey(explicit: explicit, in: manager?.config) {
        case let .success(key):
            return key
        case let .failure(error):
            completion(.failure(error))
            return nil
        }
    }

    /// Register a user identifier and sync their consent across devices via the
    /// Universal Consent API.
    ///
    /// The SDK computes the user hash (`SHA-256(customerId:projectId:identifier)`), mints the
    /// timestamp and nonce, builds `stringToSign = "{customerId}:{userHash}:{timestamp}:{nonce}:{provDigest}"`,
    /// and reconciles the device's live tracking signal on-device — but does NOT compute the
    /// HMAC. It invokes the customer-provided `getSignature` closure — which calls the
    /// customer's own backend — with that payload to obtain `{ signature, keyId }`, then
    /// attaches `X-DG-Signature`, `X-DG-Key-Id`, and the SDK's own `X-DG-Timestamp` /
    /// `X-DG-Nonce`. The shared secret never touches the device. Pass `nil` for `getSignature`
    /// to send a limited (API-key-only) write.
    ///
    /// Reads then writes. The read applies the tracking signal to LOCAL state; the write
    /// carries the user's RAW preferences. A device signal never changes what is stored
    /// cross-device — otherwise opening the app with ATT denied would erase a marketing
    /// opt-in the user made on the web, for every device on their identifier.
    ///
    /// Login vs. re-sync. The SDK remembers (as a hash) which identity the device is bound to.
    /// - On a LOGIN (device unbound, or bound to someone else) where a record is stored, the
    ///   record wins: it replaces local state (categories it does not mention take their config
    ///   default, never the prior local value) and nothing from the device is written, even if
    ///   the user made a choice before logging in. A stored record that carries no consent
    ///   choice returns local state to neutral.
    /// - On a LOGIN where no record is stored, an explicit choice made on this device (a banner
    ///   answer or a `savePreferences`/`acceptAll`/`rejectAll` call) seeds the new identity's
    ///   record. Config defaults are never written. State left behind by a different bound
    ///   identity is never attributed to the new one: nothing is written and local state returns
    ///   to neutral.
    /// - Once bound (a RE-SYNC) with no local change since the last sync, the record is adopted
    ///   and nothing is written, also after an app relaunch (the SDK persists what the last sync
    ///   left: consent maps and the identity hash, never the identifier). A device signal is never
    ///   a change, so a view ATT or GPC suppressed is never written. After a local change (any
    ///   `savePreferences`/`acceptAll`/`rejectAll`, including one made while a sync was in
    ///   flight) that choice is written, with the time it was made, but over a stored record only
    ///   when it was made after the record's latest decision (TRUST-3223). A device returning with
    ///   a choice older than one the user made elsewhere (for example a revocation on the web)
    ///   adopts the record instead of undoing it.
    /// - A write stamped exactly one second after the record it was written over (a save made just
    ///   after adopting a record from a device whose clock is ahead) may have tied that record at
    ///   the edge, so it is not recorded as synced. The next re-sync then adopts the record again
    ///   and fires the consent-changed listener, even when nothing changed.
    /// When there is nothing to write, the call succeeds without writing.
    ///
    /// What the SDK cannot detect: it cannot tell whether a pre-login choice was made by the
    /// person now logging in or by a previous user of a shared device — on a no-record login it
    /// attaches that choice by design — and does no heuristic shared-device or shared-account
    /// detection. It cannot detect two people sharing one account; a stored record vs. a
    /// differing post-login local choice is resolved as before (TRUST-2592). And it cannot detect
    /// a logout it is not told about: call ``clearUserIdentifier()`` on logout.
    /// - Parameters:
    ///   - identifier: The user identifier (email, account id, …). Normalized (NFC →
    ///     trim → lowercase) before hashing, so casing and stray whitespace cannot
    ///     split one user into multiple records.
    ///   - apiKey: Customer API key, sent as `X-DG-Api-Key` on every request so the
    ///     edge can resolve customer/tier/secret from KVS. Optional (TRUST-2603): when
    ///     omitted the SDK falls back to `universalConsent.apiKey` from config.json, which
    ///     lets the key rotate server-side with no client release. An explicit value here
    ///     takes precedence; the call fails with `.validationError` if neither is present
    ///     (`.notInitialized` if config.json has not finished loading yet).
    ///   - trackingSignal: The device's live tracking signal. Defaults to the current
    ///     App Tracking Transparency status, which the SDK reads from the OS — you do
    ///     not need to pass this. Override it only if your app manages ATT itself and
    ///     already holds the status. `denied` and `restricted` suppress non-essential
    ///     categories in the local state this call rehydrates; `authorized` and
    ///     `notDetermined` leave it untouched. A signal never enables a category, and
    ///     never affects what is written to the cross-device store.
    ///   - getSignature: Customer-provided signature provider (calls their backend). `nil`
    ///     selects limited (API-key-only) mode. On success the SDK keeps it in memory so
    ///     ``setCcpaOptout(_:completion:)`` can sign its write-through, until
    ///     ``clearUserIdentifier()``, ``reset()`` or the next successful call replaces it. Capture
    ///     view controllers or other short-lived objects weakly (`[weak self]`) in this closure.
    ///   - completion: Completion handler with result.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func setUserIdentifier(
        _ identifier: String,
        apiKey: String? = nil,
        trackingSignal: TrackingSignal = TrackingSignalReader.current(),
        getSignature: UniversalConsentSignatureProvider? = nil,
        completion: @escaping (Result<Void, ConsentError>) -> Void
    ) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }
        guard let resolvedKey = resolvedUniversalConsentApiKey(apiKey, orFail: completion) else { return }

        // READ then WRITE. Rehydrating first honors a choice made on the web or another device
        // in local state; the write then carries the user's CURRENT LOCAL choice (sync-on-change)
        // and NEVER re-POSTs the fetched record — see ConsentManager.syncUserIdentifier.
        manager.syncUserIdentifier(
            identifier,
            apiKey: resolvedKey,
            trackingSignal: trackingSignal,
            getSignature: getSignature,
            onRehydrated: { [weak self] preferences in
                DispatchQueue.main.async {
                    self?.onConsentChangedCallback?(preferences)
                }
            },
            completion: { result in
                DispatchQueue.main.async {
                    completion(result)
                }
            }
        )
    }

    /// Log out of Universal Consent: clear the identity binding and return this device to
    /// neutral.
    ///
    /// The host MUST call this on logout — the SDK cannot detect a logout it is not told about.
    /// Afterwards reads return the config's default exactly as a fresh install sees it
    /// (``shouldDisplayBanner()`` is true again, ``hasUserConsent()`` false), and the
    /// consent-changed listener fires with those default preferences so the app can re-gate its
    /// SDKs.
    ///
    /// Non-destructive, unlike ``reset()``: no network request is made, the user's stored
    /// Universal Consent record is not deleted or modified, the device's unique id, cached
    /// config, config version, locale and pending offline queue are kept, and the SDK stays
    /// initialized. Idempotent and safe to call when no identifier is set; a no-op before
    /// ``initialize(configUrl:completion:)``, like ``reset()``.
    func clearUserIdentifier() {
        guard let preferences = manager?.clearUserIdentifier() else { return }
        DispatchQueue.main.async { [weak self] in
            self?.onConsentChangedCallback?(preferences)
        }
    }

    /// Record the user's explicit CCPA/CPRA "Do Not Sell or Share My Personal Information"
    /// (DNSMPI) choice.
    ///
    /// iOS has no OS or browser DNSMPI signal, so your app is the source of truth: call this from
    /// your own "Do Not Sell or Share" control. The SDK never derives this value from a category
    /// choice, ATT or any other signal.
    ///
    /// The flag is stored on the device and changes no category (the consent-changed listener
    /// does not fire). It is written to the user's Universal Consent record as `ccpa_optout` only
    /// when Universal Consent is enabled, the customer's `universalConsent.sync_optout` setting is
    /// on, ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` has succeeded in
    /// this app session, and the user has an explicit consent choice stored. Otherwise it is kept
    /// locally and sent with the next Universal Consent write. When a login finds a stored record,
    /// the record's value replaces this one; ``clearUserIdentifier()`` resets it to `false`. A
    /// choice made while signed in (or during a login) that has not reached the record yet is kept
    /// by a re-sync or rehydrate instead of the record's older value, and the next successful
    /// ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` for that user writes
    /// it to the record as a CCPA-only write (no category changes). That flush happens on a re-sync
    /// (the same identity again) over a found record that carries a choice, with a choice stored on
    /// this device and `sync_optout` on. A login lets the record win, and a miss or a signal-only
    /// record keeps the choice pending until a later write carries it.
    ///
    /// - Parameters:
    ///   - optedOut: `true` when the user opts out of sale/sharing.
    ///   - completion: Called on the main queue; a write-through failure is reported here and
    ///     the local flag is kept. A failure can follow a partial write: a write-through that sends
    ///     the categories first and then the CCPA flag reports `.failure(.notInitialized)` when the
    ///     categories reached the record but the SDK was released before the CCPA write could be
    ///     sent. The flag is still stored and pending, so the next successful
    ///     ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` for that user
    ///     writes it. Do not retry the whole call on that failure: the choice is already recorded
    ///     here. The one `.notInitialized` that stores nothing is a call made before
    ///     ``initialize(configUrl:completion:)`` created an SDK instance (it was never called, or
    ///     only with a config URL it rejected): make the call again after initializing. A
    ///     call made while `initialize` is still loading the config, or after it failed, does reach
    ///     the SDK: it stores the flag and succeeds, and the flag rides the next Universal Consent
    ///     write as described above.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func setCcpaOptout(_ optedOut: Bool, completion: ((Result<Void, ConsentError>) -> Void)? = nil) {
        guard let manager else {
            DispatchQueue.main.async { completion?(.failure(.notInitialized)) }
            return
        }
        manager.setCcpaOptout(optedOut) { result in
            DispatchQueue.main.async { completion?(result) }
        }
    }

    /// The user's CCPA/CPRA "Do Not Sell or Share" choice stored on this device: set by
    /// ``setCcpaOptout(_:completion:)`` or adopted from a Universal Consent record. `false` when
    /// never set or before initialization.
    func getCcpaOptout() -> Bool {
        manager?.getCcpaOptout() ?? false
    }

    /// Fetch a user's stored Universal Consent record without changing local state.
    ///
    /// Returns the record with signals already reconciled on-device (see
    /// ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` for the
    /// read-then-write flow that also applies it locally). Use this when you want to inspect
    /// stored consent without touching the local store.
    ///
    /// - Parameters:
    ///   - identifier: The user identifier. Normalized (NFC → trim → lowercase) before hashing.
    ///   - apiKey: Customer API key, sent as `X-DG-Api-Key`. Optional (TRUST-2603): falls
    ///     back to `universalConsent.apiKey` from config.json when omitted; explicit wins.
    ///   - trackingSignal: This device's live signal. Defaults to the current ATT status.
    ///   - completion: Receives the reconciled record, or `nil` when no record is stored for
    ///     this user. `nil` means "no signal" — it is NOT an opt-out.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func fetchUniversalConsent(
        _ identifier: String,
        apiKey: String? = nil,
        trackingSignal: TrackingSignal = TrackingSignalReader.current(),
        completion: @escaping (Result<UniversalConsentRecord?, ConsentError>) -> Void
    ) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }
        guard let resolvedKey = resolvedUniversalConsentApiKey(apiKey, orFail: completion) else { return }

        manager.fetchUniversalConsent(
            identifier,
            apiKey: resolvedKey,
            trackingSignal: trackingSignal
        ) { result in
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Rehydrate local consent state from the Universal Consent store.
    ///
    /// Call this after ``initialize(configUrl:completion:)`` and BEFORE
    /// ``shouldDisplayBanner()`` when you know who the user is. When a stored record exists,
    /// its effective state is applied locally, so the banner does not re-prompt a user who
    /// already consented on another device.
    ///
    /// A read miss leaves local state untouched and writes nothing — "no record" is the
    /// absence of a signal, not a denial, so the banner still shows.
    ///
    /// For the signed-in user it also records what it stored as the last sync, as
    /// ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` does, so a later
    /// re-sync or ``setCcpaOptout(_:completion:)`` never writes the ATT/GPC-suppressed view over
    /// the user's cross-device opt-ins. A ``clearUserIdentifier()`` or ``reset()`` during the read
    /// supersedes it: nothing is stored and the call fails.
    ///
    /// While signed in as a DIFFERENT user, the call fails with ``ConsentError/validationError(_:)``
    /// and changes nothing. Call ``clearUserIdentifier()`` or
    /// ``setUserIdentifier(_:apiKey:trackingSignal:getSignature:completion:)`` first, or use
    /// ``fetchUniversalConsent(_:apiKey:trackingSignal:completion:)`` to read another user's record
    /// without touching local state.
    ///
    /// - Parameter completion: `true` when local state was rehydrated from a stored record.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    func rehydrateFromUniversalConsent(
        _ identifier: String,
        apiKey: String? = nil,
        trackingSignal: TrackingSignal = TrackingSignalReader.current(),
        completion: @escaping (Result<Bool, ConsentError>) -> Void
    ) {
        guard let manager else {
            completion(.failure(.notInitialized))
            return
        }
        guard let resolvedKey = resolvedUniversalConsentApiKey(apiKey, orFail: completion) else { return }

        manager.rehydrateFromUniversalConsent(
            identifier,
            apiKey: resolvedKey,
            trackingSignal: trackingSignal
        ) { [weak self] result in
            if case .success(true) = result, let preferences = manager.getCategories() {
                DispatchQueue.main.async {
                    self?.onConsentChangedCallback?(preferences)
                }
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }
}
