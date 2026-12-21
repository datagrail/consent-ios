import Foundation
import Security
import XCTest

@testable import DataGrailConsent

/// TRUST-3284. Resources/tls/emudhra holds the advisory's chains.zip (https://emudhra.we-have-a-problem.com/):
/// the 14 chains its test hosts serve plus the 2 key-rollover chains, leaf first, real public certificates.
/// Resources/tls/api.consentjs.datagrail.io.pem is the chain our real endpoint served on 2026-12-21.
@available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
final class DistrustedCertificatesTests: XCTestCase {
    private func tlsURL(_ path: String) throws -> URL {
        let base = try XCTUnwrap(Bundle.module.url(forResource: "tls", withExtension: nil))
        return base.appendingPathComponent(path)
    }

    private func loadChain(_ url: URL) throws -> [SecCertificate] {
        let pem = try String(contentsOf: url, encoding: .utf8)
        let blocks = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").dropFirst()
        return try blocks.map { block in
            let body = try XCTUnwrap(block.components(separatedBy: "-----END CERTIFICATE-----").first)
            let der = try XCTUnwrap(Data(base64Encoded: body, options: .ignoreUnknownCharacters))
            return try XCTUnwrap(SecCertificateCreateWithData(nil, der as CFData))
        }
    }

    private func emudhraChains() throws -> [String: [SecCertificate]] {
        let dir = try tlsURL("emudhra")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pem" }
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.lastPathComponent, try loadChain($0)) })
    }

    private func normalChain() throws -> [SecCertificate] {
        try loadChain(tlsURL("api.consentjs.datagrail.io.pem"))
    }

    private func serverTrust(_ chain: [SecCertificate], host: String, at date: Date) throws -> SecTrust {
        var trust: SecTrust?
        let policy = SecPolicyCreateSSL(true, host as CFString)
        let status = SecTrustCreateWithCertificates(chain as CFArray, policy, &trust)
        XCTAssertEqual(status, errSecSuccess)
        let result = try XCTUnwrap(trust)
        SecTrustSetVerifyDate(result, date as CFDate)
        return result
    }

    /// 2026-12-21, inside the validity of every fixture.
    private let fixtureDate = Date(timeIntervalSince1970: 1_797_811_200)

    func testAllPublishedChainsAreLoaded() throws {
        XCTAssertEqual(try emudhraChains().count, 16)
    }

    func testEveryPublishedEmudhraChainUsesADistrustedKey() throws {
        for (name, chain) in try emudhraChains() {
            XCTAssertTrue(DistrustedSpki.containsDistrusted(chain), name)
        }
    }

    /// Checks the hashes against the real intermediate certificates, so a wrong hash or a hash of the
    /// raw key bytes instead of the whole SubjectPublicKeyInfo fails here.
    func testCompromisedIntermediateItselfIsBlockedInEveryChain() throws {
        for (name, chain) in try emudhraChains() {
            let intermediates = chain.dropFirst().filter {
                (SecCertificateCopySubjectSummary($0) as String?)?.hasPrefix("EM ") == true
            }
            XCTAssertTrue(
                intermediates.contains { cert in
                    DistrustedSpki.spkiSha256Hex(cert).map(DistrustedSpki.sha256Hex.contains) == true
                },
                name
            )
        }
    }

    func testSpkiHashMatchesOpenSSLForAnRSAKey() throws {
        // Amazon RSA 2048 M01: openssl x509 -pubkey -noout | openssl pkey -pubin -outform der | openssl dgst -sha256
        XCTAssertEqual(
            DistrustedSpki.spkiSha256Hex(try normalChain()[1]),
            "0f11f8b6de342fe79db85eacce963a4ce365c6166105dfa927dc1b1e54367eec"
        )
    }

    func testRealEndpointChainIsNotDistrusted() throws {
        XCTAssertFalse(DistrustedSpki.containsDistrusted(try normalChain()))
    }

    func testIsTrustedAcceptsRealEndpointChain() throws {
        let trust = try serverTrust(try normalChain(), host: "api.consentjs.datagrail.io", at: fixtureDate)
        XCTAssertTrue(DistrustedSpki.isTrusted(trust))
    }

    func testIsTrustedRejectsEveryPublishedEmudhraChain() throws {
        for (name, chain) in try emudhraChains() {
            let host = String(name.dropLast(".pem".count))
            let trust = try serverTrust(chain, host: host, at: fixtureDate)
            XCTAssertFalse(DistrustedSpki.isTrusted(trust), name)
        }
    }

    /// Patched OS versions (including CI runners) already reject the published chains, so the tests above
    /// pass before the blocklist runs. Here system evaluation is made to pass, as on an unpatched device,
    /// so only the blocklist can reject. Without the blocklist this test fails.
    func testBlocklistRejectsEmudhraChainsWhenSystemEvaluationPasses() throws {
        for (name, chain) in try emudhraChains() {
            let trust = try serverTrust(chain, host: String(name.dropLast(".pem".count)), at: fixtureDate)
            XCTAssertFalse(DistrustedSpki.isTrusted(trust) { _ in true }, name)
        }
        let normal = try serverTrust(normalChain(), host: "api.consentjs.datagrail.io", at: fixtureDate)
        XCTAssertTrue(DistrustedSpki.isTrusted(normal) { _ in true })
    }

    // MARK: - Session delegate

    func testDefaultNetworkClientSessionUsesDistrustingDelegate() {
        XCTAssertTrue(NetworkClient.sdkSession.delegate is DistrustingSessionDelegate)
    }

    func testDelegateCancelsEmudhraChainAndKeepsDefaultHandlingForRealEndpoint() throws {
        let attack = try XCTUnwrap(try emudhraChains()["dv-g3b-emudhra.we-have-a-problem.com.pem"])
        XCTAssertEqual(
            try disposition(for: serverTrust(attack, host: "dv-g3b-emudhra.we-have-a-problem.com", at: fixtureDate)),
            .cancelAuthenticationChallenge
        )
        XCTAssertEqual(
            try disposition(for: serverTrust(normalChain(), host: "api.consentjs.datagrail.io", at: fixtureDate)),
            .performDefaultHandling
        )
    }

    private func disposition(for trust: SecTrust) -> URLSession.AuthChallengeDisposition? {
        let challenge = URLAuthenticationChallenge(
            protectionSpace: ServerTrustProtectionSpace(trust: trust),
            proposedCredential: nil,
            previousFailureCount: 0,
            failureResponse: nil,
            error: nil,
            sender: NoopChallengeSender()
        )
        var result: URLSession.AuthChallengeDisposition?
        DistrustingSessionDelegate().urlSession(URLSession.shared, didReceive: challenge) { disposition, _ in
            result = disposition
        }
        return result
    }
}

private final class ServerTrustProtectionSpace: URLProtectionSpace {
    private let trust: SecTrust

    init(trust: SecTrust) {
        self.trust = trust
        super.init(
            host: "example.com",
            port: 443,
            protocol: NSURLProtectionSpaceHTTPS,
            realm: nil,
            authenticationMethod: NSURLAuthenticationMethodServerTrust
        )
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    override var serverTrust: SecTrust? { trust }
}

private final class NoopChallengeSender: NSObject, URLAuthenticationChallengeSender {
    func use(_: URLCredential, for _: URLAuthenticationChallenge) {}
    func continueWithoutCredential(for _: URLAuthenticationChallenge) {}
    func cancel(_: URLAuthenticationChallenge) {}
}
