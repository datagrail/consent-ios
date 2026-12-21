@testable import DataGrailConsent
import XCTest

/// One no-choice default (TRUST-3077): before any choice, `getDefaultPreferences()`,
/// `getCategories()`, `isCategoryEnabled(_:)`, the `clearUserIdentifier()` payload and a login's
/// fill of categories a record omits all give the same NEUTRAL set: on when essential or in
/// `initialCategories.initial`, off otherwise.
@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
final class NoChoiceDefaultTests: XCTestCase {
    private var storage: ConsentStorage!
    private var network: MethodAwareMockNetworkClient!
    private var sut: ConsentManager!

    /// test-config.json with `initial` narrowed to performance: essential (`always_on`) is then NOT
    /// in `initial`, and marketing, functional and the layer-only mystery category are off.
    private let neutral: [String: Bool] = [
        "dg-category-essential": true,
        "dg-category-performance": true,
        "dg-category-functional": false,
        "dg-category-marketing": false,
        "dg-category-mystery-category": false,
    ]

    override func setUp() {
        super.setUp()
        storage = ConsentStorage()
        storage.clearAll()
        network = MethodAwareMockNetworkClient()
        let configService = ConfigService(networkClient: network, storage: storage)
        let consentService = ConsentService(networkClient: network, storage: storage, privacyDomain: "consent.test.com")
        sut = ConsentManager(storage: storage, configService: configService, consentService: consentService)
        loadConfig()
    }

    override func tearDown() {
        storage.clearAll()
        sut = nil
        network = nil
        storage = nil
        super.tearDown()
    }

    func testGetDefaultPreferencesAndGetCategoriesAreTheNeutralSet() throws {
        let defaults = try XCTUnwrap(sut.getDefaultPreferences())
        XCTAssertFalse(defaults.isCustomised)
        XCTAssertEqual(map(defaults), neutral)
        XCTAssertEqual(sut.getCategories(), defaults)
    }

    func testIsCategoryEnabledWithNoChoiceMatchesTheDefaultForEveryCategory() throws {
        let defaults = try XCTUnwrap(sut.getDefaultPreferences())
        for option in defaults.cookieOptions {
            XCTAssertEqual(sut.isCategoryEnabled(option.gtmKey), option.isEnabled, option.gtmKey)
        }
        XCTAssertTrue(sut.isCategoryEnabled("dg-category-essential"), "essential is on even outside `initial`")
        XCTAssertFalse(sut.isCategoryEnabled("dg-category-unknown"), "a category the config does not know is off")
    }

    func testClearUserIdentifierHandsBackTheNeutralSet() throws {
        try storage.savePreferences(ConsentPreferences(isCustomised: true, cookieOptions: neutral.keys.map {
            CategoryConsent(gtmKey: $0, isEnabled: true)
        }))

        let payload = try XCTUnwrap(sut.clearUserIdentifier())

        XCTAssertEqual(map(payload), neutral, "the listener gets what isCategoryEnabled now reads")
        for (key, value) in neutral {
            XCTAssertEqual(sut.isCategoryEnabled(key), value, key)
        }
    }

    func testLoginFillsOmittedCategoriesWithTheValuesReadBeforeLogin() throws {
        var before: [String: Bool] = [:]
        for key in neutral.keys {
            before[key] = sut.isCategoryEnabled(key)
        }
        network.getResult = .success(Data("""
        {
          "status": "found",
          "consent_preferences": {"isCustomised": true, "cookieOptions": {"dg-category-marketing": true}},
          "consent_mode": "optin",
          "platform": "web",
          "gpc": false,
          "updated_at": "\(UCFixtures.pastUpdatedAt)"
        }
        """.utf8))

        let synced = expectation(description: "login")
        sut.syncUserIdentifier("alice@example.com", apiKey: "dg_live_test_key_123", trackingSignal: .authorized) {
            if case let .failure(error) = $0 { XCTFail("login failed: \(error)") }
            synced.fulfill()
        }
        wait(for: [synced], timeout: 1.0)

        XCTAssertTrue(sut.isCategoryEnabled("dg-category-marketing"), "the record's own value")
        for (key, value) in before where key != "dg-category-marketing" {
            XCTAssertEqual(sut.isCategoryEnabled(key), value, "\(key) filled with the no-choice value")
        }
    }

    /// Nothing stored is migrated: a stored choice is the user's, in any shape an earlier version
    /// wrote, including the old all-on default a host may have saved as is.
    func testStoredPreferencesStillLoadUnchanged() throws {
        let oldAllOnDefault = ConsentPreferences(isCustomised: false, cookieOptions: neutral.keys.sorted().map {
            CategoryConsent(gtmKey: $0, isEnabled: true)
        })
        try storage.savePreferences(oldAllOnDefault)

        XCTAssertEqual(sut.getCategories(), oldAllOnDefault)
        XCTAssertEqual(sut.getUserPreferences(), oldAllOnDefault)
        XCTAssertTrue(sut.isCategoryEnabled("dg-category-mystery-category"), "the stored value, not the default")
        XCTAssertTrue(sut.hasUserConsent())

        let partial = ConsentPreferences(isCustomised: true, cookieOptions: [
            CategoryConsent(gtmKey: "dg-category-marketing", isEnabled: true),
        ])
        try storage.savePreferences(partial)

        XCTAssertEqual(sut.getCategories(), partial)
        XCTAssertTrue(sut.isCategoryEnabled("dg-category-marketing"))
        XCTAssertFalse(sut.isCategoryEnabled("dg-category-performance"), "a stored choice is read as stored")
    }

    // MARK: - Helpers

    private func map(_ prefs: ConsentPreferences) -> [String: Bool] {
        var values: [String: Bool] = [:]
        for option in prefs.cookieOptions {
            values[option.gtmKey] = option.isEnabled
        }
        return values
    }

    private func loadConfig() {
        guard let fileUrl = Bundle.module.url(forResource: "test-config", withExtension: "json"),
              let fileData = try? Data(contentsOf: fileUrl),
              var json = (try? JSONSerialization.jsonObject(with: fileData)) as? [String: Any],
              var initial = json["initialCategories"] as? [String: Any],
              let url = URL(string: "https://consent.test.com/config.json")
        else { return XCTFail("test-config.json not loadable") }
        initial["initial"] = ["dg-category-performance"]
        json["initialCategories"] = initial
        json["consentProjectId"] = UCFixtures.projectId
        json["universalConsent"] = ["enabled": true, "sync_optout": false]
        guard let data = try? JSONSerialization.data(withJSONObject: json) else { return XCTFail("encode") }

        network.getResult = .success(data)
        let loaded = expectation(description: "config loaded")
        sut.loadConfig(from: url) { result in
            if case let .failure(error) = result { XCTFail("Config load failed: \(error)") }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 2.0)
    }
}
