import XCTest

@testable import DataGrailConsent

/// TRUST-3290 regression guard: every API call goes to the host of the integrator's `configUrl`.
/// The fetched config's `privacyDomain` must never choose where `X-DG-Api-Key` is sent, or one
/// forged config fetch could redirect it to any host.
@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
final class PrivacyDomainHostTests: XCTestCase {
    private let suiteName = "PrivacyDomainHostTests"

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testConfigPrivacyDomainOnAnotherHostNeverReceivesApiKeyTraffic() throws {
        let configUrl = try XCTUnwrap(URL(string: "https://api.consentjs.datagrail.io/consent/c/v/config.json"))
        let config = try configJson(privacyDomain: "evil.example")
        let network = RecordingNetworkClient(configUrl: configUrl, config: config)
        UserDefaults.standard.removePersistentDomain(forName: suiteName)
        let storage = try ConsentStorage(userDefaults: XCTUnwrap(UserDefaults(suiteName: suiteName)))
        let instance = DataGrailConsent()

        let initialized = expectation(description: "initialize")
        var initResult: Result<Void, ConsentError>?
        instance.initialize(configUrl: configUrl, networkClient: network, storage: storage) { result in
            initResult = result
            initialized.fulfill()
        }
        wait(for: [initialized], timeout: 2.0)
        XCTAssertNoThrow(try XCTUnwrap(initResult).get())

        let read = expectation(description: "fetchUniversalConsent")
        instance.fetchUniversalConsent("user-1", apiKey: "app-key", trackingSignal: .notDetermined) { _ in
            read.fulfill()
        }
        wait(for: [read], timeout: 2.0)

        let saved = expectation(description: "acceptAll")
        instance.acceptAll { _ in saved.fulfill() }
        wait(for: [saved], timeout: 2.0)

        // A miss with an explicit local choice: the login writes that choice to the record.
        let login = expectation(description: "setUserIdentifier")
        instance.setUserIdentifier("user-1", apiKey: "app-key", trackingSignal: .notDetermined) { _ in
            login.fulfill()
        }
        wait(for: [login], timeout: 2.0)

        let apiRequests = network.requests.filter { $0.url != configUrl }
        let ucRequests = apiRequests.filter { $0.url.path == "/universal_consent" }
        XCTAssertTrue(ucRequests.contains { $0.method == .get }, "no Universal Consent read was sent")
        XCTAssertTrue(ucRequests.contains { $0.method == .post }, "no Universal Consent write was sent")
        for request in ucRequests {
            XCTAssertEqual(request.headers["X-DG-Api-Key"], "app-key")
        }
        XCTAssertTrue(apiRequests.contains { $0.url.path == "/save_preferences" }, "no save_preferences was sent")
        for request in apiRequests {
            XCTAssertEqual(request.url.host, "api.consentjs.datagrail.io", "\(request.url) left the configUrl host")
        }
        XCTAssertFalse(network.requests.contains { $0.url.host == "evil.example" })
    }

    /// The bundled test config, with Universal Consent on and the given `privacyDomain`.
    private func configJson(privacyDomain: String) throws -> Data {
        let file = try XCTUnwrap(Bundle.module.url(forResource: "test-config", withExtension: "json"))
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        json["privacyDomain"] = privacyDomain
        json["consentProjectId"] = UCFixtures.projectId
        json["universalConsent"] = ["enabled": true, "sync_optout": false]
        return try JSONSerialization.data(withJSONObject: json)
    }
}

/// Serves the config at its URL and a Universal Consent miss everywhere else, recording each request.
private final class RecordingNetworkClient: NetworkClient {
    struct Request {
        let url: URL
        let method: HTTPMethod
        let headers: [String: String]
    }

    private let configUrl: URL
    private let config: Data
    private let lock = NSLock()
    private var recorded: [Request] = []

    var requests: [Request] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    init(configUrl: URL, config: Data) {
        self.configUrl = configUrl
        self.config = config
        super.init()
    }

    override func request(
        url: URL,
        method: HTTPMethod = .get,
        body _: Data? = nil,
        headers: [String: String]? = nil,
        completion: @escaping (Result<Data, ConsentError>) -> Void
    ) {
        lock.lock()
        recorded.append(Request(url: url, method: method, headers: headers ?? [:]))
        lock.unlock()
        completion(.success(url == configUrl ? config : Data(#"{"status":"not_found"}"#.utf8)))
    }

    override func retryWithBackoff<T>(
        maxAttempts _: Int = 5,
        baseDelay _: TimeInterval = 0.25,
        shouldRetry _: @escaping (ConsentError) -> Bool = { _ in true },
        operation: @escaping (@escaping (Result<T, ConsentError>) -> Void) -> Void,
        completion: @escaping (Result<T, ConsentError>) -> Void
    ) {
        operation(completion)
    }
}
