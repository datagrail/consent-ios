@testable import DataGrailConsent
import XCTest

/// Concurrent logins for different identities (TRUST-3076). `syncUserIdentifier` calls run one at a
/// time, so storage can never end holding one identity's consent while the binding names another.
@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
final class UniversalConsentConcurrentLoginTests: XCTestCase {
    private var storage: ConsentStorage!
    private var network: PerUserMockNetworkClient!
    private var sut: ConsentManager!
    private let testApiKey = "dg_live_test_key_123"
    private let privacyDomain = "consent.test.com"
    private let userA = "alice@example.com"
    private let userB = "bob@example.com"

    override func setUp() {
        super.setUp()
        storage = ConsentStorage()
        storage.clearAll()
        network = PerUserMockNetworkClient()
        let configService = ConfigService(networkClient: network, storage: storage)
        let consentService = ConsentService(networkClient: network, storage: storage, privacyDomain: privacyDomain)
        sut = ConsentManager(storage: storage, configService: configService, consentService: consentService)
        loadUniversalConsentConfig()
    }

    override func tearDown() {
        storage.clearAll()
        sut = nil
        network = nil
        storage = nil
        super.tearDown()
    }

    func testSecondLoginStartsOnlyAfterTheFirstCompletesAndEndsBoundToItsOwnRecord() throws {
        network.records = [try hash(userA): record(marketing: true), try hash(userB): record(marketing: false)]
        network.deferUniversalConsentGets = true
        var completed: [String] = []
        let doneA = expectation(description: "A")
        let doneB = expectation(description: "B")
        sut.syncUserIdentifier(userA, apiKey: testApiKey, trackingSignal: .authorized) { result in
            if case let .failure(error) = result { XCTFail("login failed: \(error)") }
            completed.append(self.userA)
            doneA.fulfill()
        }
        sut.syncUserIdentifier(userB, apiKey: testApiKey, trackingSignal: .authorized) { result in
            if case let .failure(error) = result { XCTFail("login failed: \(error)") }
            completed.append(self.userB)
            doneB.fulfill()
        }

        XCTAssertEqual(network.pendingUserHashes, [try hash(userA)], "B does not read while A is in flight")
        network.answerNextGet()
        wait(for: [doneA], timeout: 1.0)
        XCTAssertEqual(storage.loadBoundUserHash(), try hash(userA))
        XCTAssertEqual(network.pendingUserHashes, [try hash(userB)], "B reads once A has completed")
        network.answerNextGet()
        wait(for: [doneB], timeout: 1.0)

        XCTAssertEqual(completed, [userA, userB])
        XCTAssertEqual(storage.loadBoundUserHash(), try hash(userB))
        XCTAssertEqual(storedMap()["dg-category-marketing"], false, "B's record, not A's")
        XCTAssertEqual(storage.loadSyncState()?.userHash, try hash(userB))
    }

    func testLogoutWhileALoginWaitsSupersedesItAndTheOneInFlight() throws {
        network.records = [try hash(userA): record(marketing: true), try hash(userB): record(marketing: true)]
        network.deferUniversalConsentGets = true
        var results: [Result<Void, ConsentError>] = []
        let done = expectation(description: "both")
        done.expectedFulfillmentCount = 2
        for user in [userA, userB] {
            sut.syncUserIdentifier(user, apiKey: testApiKey, trackingSignal: .authorized) {
                results.append($0)
                done.fulfill()
            }
        }

        sut.clearUserIdentifier()
        network.answerNextGet()
        wait(for: [done], timeout: 1.0)

        XCTAssertEqual(results.count, 2)
        for result in results {
            guard case .failure = result else { return XCTFail("a login superseded by logout fails") }
        }
        XCTAssertEqual(network.getCount, 1, "the waiting login never reads")
        XCTAssertNil(storage.loadBoundUserHash())
        XCTAssertNil(storage.loadPreferences())
    }

    /// The manager is freed (for example by a re-initialize) while a login is in flight: every waiting
    /// call still completes, with `.notInitialized`, instead of never calling back.
    func testWaitingLoginsCompleteWhenTheManagerIsFreedMidCall() throws {
        network.records = [try hash(userA): record(marketing: true)]
        network.deferUniversalConsentGets = true
        var results: [Result<Void, ConsentError>] = []
        let done = expectation(description: "both")
        done.expectedFulfillmentCount = 2
        for user in [userA, userB] {
            sut.syncUserIdentifier(user, apiKey: testApiKey, trackingSignal: .authorized) {
                results.append($0)
                done.fulfill()
            }
        }

        sut = nil
        network.answerNextGet()
        wait(for: [done], timeout: 1.0)

        XCTAssertEqual(results.count, 2)
        for result in results {
            guard case .failure(.notInitialized) = result else { return XCTFail("expected .notInitialized") }
        }
        XCTAssertEqual(network.getCount, 1)
    }

    // MARK: - Every early-return path completes and lets the next queued call run

    func testQueuedCallRunsAfterAReadFailure() throws {
        network.failingGets = [try hash(userA)]
        try assertQueuedCallRunsAfter(userA) {
            guard case .failure(.networkError) = $0 else { return false }
            return true
        }
    }

    func testQueuedCallRunsAfterASignalOnlyRecord() throws {
        network.records[try hash(userA)] = Data(
            #"{"status": "found", "gpc": true, "updated_at": "2020-01-01T00:00:00.000Z"}"#.utf8
        )
        try assertQueuedCallRunsAfter(userA) {
            guard case .success = $0 else { return false }
            return true
        }
    }

    func testQueuedCallRunsAfterAWriteFailure() throws {
        // A miss with an explicit local choice seeds the record; that write fails.
        try storage.savePreferences(ConsentPreferences(isCustomised: true, cookieOptions: [
            CategoryConsent(gtmKey: "dg-category-marketing", isEnabled: true),
        ]))
        network.postResult = .failure(.httpError(statusCode: 500, message: "boom"))
        try assertQueuedCallRunsAfter(userA) {
            guard case .failure(.httpError) = $0 else { return false }
            return true
        }
        XCTAssertEqual(network.postCount, 1, "A's write was sent and failed")
    }

    func testQueuedCallRunsAfterACallSupersededByLogout() throws {
        network.records[try hash(userA)] = record(marketing: true)
        try assertQueuedCallRunsAfter(
            userA,
            beforeSecondCall: { self.sut.clearUserIdentifier() },
            firstOutcome: {
                guard case let .failure(.validationError(message)) = $0 else { return false }
                return message.contains("superseded")
            }
        )
    }

    func testQueuedCallRunsAfterANotInitializedCall() {
        let unconfigured = ConsentManager(
            storage: storage,
            configService: ConfigService(networkClient: network, storage: storage),
            consentService: ConsentService(networkClient: network, storage: storage, privacyDomain: privacyDomain)
        )
        var results: [Result<Void, ConsentError>] = []
        let done = expectation(description: "both")
        done.expectedFulfillmentCount = 2
        for user in [userA, userB] {
            unconfigured.syncUserIdentifier(user, apiKey: testApiKey, trackingSignal: .authorized) {
                results.append($0)
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 1.0)
        XCTAssertEqual(results.count, 2, "both calls complete; the second ran after the first")
        for result in results {
            guard case .failure(.notInitialized) = result else { return XCTFail("expected .notInitialized") }
        }
    }

    /// Many logins fired at once from many threads, with replies arriving in random order. Whatever
    /// order they run in, the device ends bound to one identity and stores exactly that identity's
    /// record, and the last call to complete is the one it is bound to.
    func testConcurrentLoginsLeaveBoundIdentityAndStoredConsentConsistent() throws {
        let users = (0 ..< 20).map { "user\($0)@example.com" }
        var expected: [String: [String: Bool]] = [:]
        var records: [String: Data] = [:]
        for (index, user) in users.enumerated() {
            let marketing = index % 2 == 0
            let analytics = index % 3 == 0
            let userHash = try hash(user)
            records[userHash] = record(marketing: marketing, analytics: analytics)
            expected[userHash] = ["dg-category-marketing": marketing, "dg-category-analytics": analytics]
        }
        network.records = records
        network.answerAfterRandomDelay = true

        let lock = NSLock()
        var completionOrder: [String] = []
        var failures: [ConsentError] = []
        let done = expectation(description: "all logins")
        done.expectedFulfillmentCount = users.count
        let sut = try XCTUnwrap(self.sut)
        let apiKey = testApiKey
        DispatchQueue.concurrentPerform(iterations: users.count) { index in
            sut.syncUserIdentifier(users[index], apiKey: apiKey, trackingSignal: .authorized) { result in
                lock.lock()
                completionOrder.append(users[index])
                if case let .failure(error) = result { failures.append(error) }
                lock.unlock()
                done.fulfill()
            }
        }
        wait(for: [done], timeout: 10.0)

        XCTAssertTrue(failures.isEmpty, "no login is lost: \(failures)")
        XCTAssertEqual(network.maxConcurrentGets, 1, "never two reads in flight at once")
        let bound = try XCTUnwrap(storage.loadBoundUserHash())
        let lastCompleted = try XCTUnwrap(completionOrder.last)
        XCTAssertEqual(bound, try hash(lastCompleted), "bound to the call that completed last")
        let stored = storedMap()
        for (key, value) in try XCTUnwrap(expected[bound]) {
            XCTAssertEqual(stored[key], value, "\(key) is the bound identity's record value")
        }
        XCTAssertEqual(storage.loadSyncState()?.userHash, bound, "sync state describes the bound identity")
    }

    // MARK: - Helpers

    /// Starts a login for `first` (its read held), queues a login for B behind it, then answers the
    /// first read. The first call must complete with an outcome `firstOutcome` accepts, and B must
    /// then read and complete, bound to B with B's record.
    private func assertQueuedCallRunsAfter(
        _ first: String,
        beforeSecondCall: () -> Void = {},
        file: StaticString = #filePath,
        line: UInt = #line,
        firstOutcome: (Result<Void, ConsentError>) -> Bool
    ) throws {
        let hashB = try hash(userB)
        network.records[hashB] = record(marketing: false)
        network.deferUniversalConsentGets = true
        var firstResult: Result<Void, ConsentError>?
        var secondResult: Result<Void, ConsentError>?
        sut.syncUserIdentifier(first, apiKey: testApiKey, trackingSignal: .authorized) { firstResult = $0 }
        beforeSecondCall()
        sut.syncUserIdentifier(userB, apiKey: testApiKey, trackingSignal: .authorized) { secondResult = $0 }
        XCTAssertEqual(network.pendingUserHashes, [try hash(first)], "B waits", file: file, line: line)

        network.answerNextGet()

        let result = try XCTUnwrap(firstResult, "the first call completed", file: file, line: line)
        XCTAssertTrue(firstOutcome(result), "first call outcome: \(result)", file: file, line: line)
        XCTAssertEqual(network.pendingUserHashes, [hashB], "the queued call runs", file: file, line: line)
        network.answerNextGet()
        let second = try XCTUnwrap(secondResult, "the queued call completed", file: file, line: line)
        if case let .failure(error) = second { XCTFail("queued call failed: \(error)", file: file, line: line) }
        XCTAssertEqual(storage.loadBoundUserHash(), hashB, file: file, line: line)
        XCTAssertEqual(storedMap()["dg-category-marketing"], false, "B's record", file: file, line: line)
    }

    private func storedMap() -> [String: Bool] {
        var map: [String: Bool] = [:]
        for option in storage.loadPreferences()?.cookieOptions ?? [] {
            map[option.gtmKey] = option.isEnabled
        }
        return map
    }

    private func hash(_ identifier: String) throws -> String {
        try ConsentService.validatedUserHash(identifier: identifier, config: XCTUnwrap(sut.config))
    }

    private func record(marketing: Bool, analytics: Bool = false) -> Data {
        Data("""
        {
          "status": "found",
          "consent_preferences": {
            "isCustomised": true,
            "cookieOptions": {
              "dg-category-essential": true,
              "dg-category-marketing": \(marketing),
              "dg-category-analytics": \(analytics)
            }
          },
          "consent_mode": "optin",
          "platform": "web",
          "gpc": false,
          "updated_at": "\(UCFixtures.pastUpdatedAt)"
        }
        """.utf8)
    }

    private func loadUniversalConsentConfig() {
        let config = UCFixtures.makeConfig(privacyDomain: privacyDomain)
        guard let data = try? JSONEncoder().encode(config),
              let url = URL(string: "https://\(privacyDomain)/config.json")
        else { return XCTFail("Failed to encode UC config fixture") }
        network.configData = data
        let loaded = expectation(description: "config loaded")
        sut.loadConfig(from: url) { result in
            if case let .failure(error) = result { XCTFail("Config load failed: \(error)") }
            loaded.fulfill()
        }
        wait(for: [loaded], timeout: 2.0)
    }
}

/// Answers each Universal Consent read with the record stored for its `user_hash`, and records how
/// many reads were in flight at once. Thread-safe: logins may be fired from many threads.
private final class PerUserMockNetworkClient: NetworkClient {
    private let lock = NSLock()
    var configData = Data()
    var records: [String: Data] = [:]
    /// Reads for these user hashes fail with a network error.
    var failingGets: Set<String> = []
    var postResult: Result<Data, ConsentError> = .success(Data(#"{"status":"ok"}"#.utf8))
    private(set) var postCount = 0
    /// Hold each read until ``answerNextGet()``, in call order.
    var deferUniversalConsentGets = false
    /// Answer each read on a background queue after a random delay of up to 5 ms.
    var answerAfterRandomDelay = false
    private var pending: [(userHash: String, answer: () -> Void)] = []
    private var inFlight = 0
    private(set) var maxConcurrentGets = 0
    private(set) var getCount = 0

    var pendingUserHashes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return pending.map(\.userHash)
    }

    func answerNextGet() {
        lock.lock()
        let next = pending.isEmpty ? nil : pending.removeFirst()
        lock.unlock()
        next?.answer()
    }

    override func request(
        url: URL,
        method: HTTPMethod = .get,
        body _: Data? = nil,
        headers _: [String: String]? = nil,
        completion: @escaping (Result<Data, ConsentError>) -> Void
    ) {
        guard method == .get else {
            lock.lock()
            postCount += 1
            let result = postResult
            lock.unlock()
            return completion(result)
        }
        guard let userHash = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "user_hash" })?.value
        else { return completion(.success(configData)) }

        lock.lock()
        getCount += 1
        inFlight += 1
        maxConcurrentGets = max(maxConcurrentGets, inFlight)
        let result: Result<Data, ConsentError> = failingGets.contains(userHash)
            ? .failure(.networkError("offline"))
            : .success(records[userHash] ?? Data(#"{"status":"not_found"}"#.utf8))
        let answer = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self.inFlight -= 1
            self.lock.unlock()
            completion(result)
        }
        if deferUniversalConsentGets {
            pending.append((userHash, answer))
            lock.unlock()
            return
        }
        lock.unlock()
        if answerAfterRandomDelay {
            let delay = DispatchTimeInterval.microseconds(Int.random(in: 0 ... 5000))
            DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: answer)
        } else {
            answer()
        }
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
