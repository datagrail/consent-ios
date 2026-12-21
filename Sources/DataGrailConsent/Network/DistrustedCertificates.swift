import CryptoKit
import Foundation
import Security

/// CA keys the SDK never trusts, whatever the device trust store says (TRUST-3284).
///
/// The private keys of eight eMudhra intermediate CAs are recoverable from their certificates, so anyone
/// can mint a certificate for any host that chains to emSign ECC Root CA - G3 or AAA Certificate Services.
/// Apple's revocation data misses some of these paths (G3B through emSign Root TLS CA - G3), and devices
/// that cannot refresh it miss all of them, so the SDK rejects these keys itself. Matching the key also
/// covers each intermediate's Sectigo cross-sign, which has the same key.
enum DistrustedSpki {
    /// SHA-256 of the DER SubjectPublicKeyInfo (algorithm identifier and key), as lowercase hex.
    /// Source: impacted-intermediates.json and roots.json at https://emudhra.we-have-a-problem.com/
    /// (Mozilla bug 2083449).
    static let sha256Hex: Set<String> = [
        "ebed6475c2c2d80fcb199f3fe8dd6e6b3ce60b77eb15d4e42c3dec0c6f5b5105", // EM DV TLS CA - G3B
        "43bffa19d6ef651451f6841e019931e96f6f2eaeff28ab4b6f1ce4576de2717b", // EM OV TLS CA - G3B
        "e0254c7fcdc265e2f0f8a428dabb75ab4ae039b4872d62f5ee57f0877d5a8a41", // EM EV TLS CA - G3B
        "49dd353dc2b919a3770645117d0e60c16115e7d1bc259eefe734b00ea434fe5f", // EM DV TLS CA - G3C
        "63ecefee431d49523bc1136c4e72d0206a477086caf606cd5cf025686c109cf8", // EM OV TLS CA - G3C
        "5c0660a2b164910d8ff589c18e14552e9e0ec237dcefe2cb736d41a4811f81a0", // EM EV TLS CA - G3C
        "ec4ffa1ad0ac88081314b7aaffef6a91f97cd57291bb5ba686c5415f5eb4f6b6", // EM OV CS CA - G3B
        "92c063d67e8f14db71d288e11266ffdaf69cbf115f7bab14f3bc2f68d25e0e30", // EM OV CS CA - G3C
        "c619e4780ed8e0abeda24ad732567de4383a7ea941338f6d1a7d1b49ac792fe9", // emSign Root TLS CA - G3
    ]

    /// SHA-256 of the certificate's DER SubjectPublicKeyInfo, or nil when the certificate cannot be parsed.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    static func spkiSha256Hex(_ certificate: SecCertificate) -> String? {
        let der = [UInt8](SecCertificateCopyData(certificate) as Data)
        guard let spki = subjectPublicKeyInfo(der) else { return nil }
        return SHA256.hash(data: Data(spki)).map { String(format: "%02x", $0) }.joined()
    }

    /// True when any certificate has a distrusted key. A certificate that cannot be parsed counts as distrusted.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    static func containsDistrusted(_ certificates: [SecCertificate]) -> Bool {
        certificates.contains { certificate in
            guard let hash = spkiSha256Hex(certificate) else { return true }
            return sha256Hex.contains(hash)
        }
    }

    /// Platform evaluation first, then rejects the chain the platform built when it uses a distrusted key.
    /// `evaluate` is a test seam: patched OS versions already reject the published chains themselves.
    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    static func isTrusted(
        _ trust: SecTrust,
        evaluate: (SecTrust) -> Bool = { SecTrustEvaluateWithError($0, nil) }
    ) -> Bool {
        guard evaluate(trust) else { return false }
        return !containsDistrusted(certificateChain(trust))
    }

    @available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *)
    private static func certificateChain(_ trust: SecTrust) -> [SecCertificate] {
        if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
            return (SecTrustCopyCertificateChain(trust) as? [SecCertificate]) ?? []
        }
        return (0 ..< SecTrustGetCertificateCount(trust)).compactMap { SecTrustGetCertificateAtIndex(trust, $0) }
    }

    /// Certificate ::= SEQUENCE { tbsCertificate SEQUENCE { [0] version OPTIONAL, serialNumber, signature,
    /// issuer, validity, subject, subjectPublicKeyInfo, ... }, ... } (RFC 5280 4.1). Returns the whole
    /// subjectPublicKeyInfo element, tag and length included.
    private static func subjectPublicKeyInfo(_ der: [UInt8]) -> ArraySlice<UInt8>? {
        guard let certificate = element(der, at: 0), certificate.tag == 0x30,
              let tbs = element(der, at: certificate.contentStart), tbs.tag == 0x30
        else { return nil }
        var offset = tbs.contentStart
        if let version = element(der, at: offset), version.tag == 0xA0 {
            offset = version.end
        }
        for _ in 0 ..< 5 { // serialNumber, signature, issuer, validity, subject
            guard let field = element(der, at: offset) else { return nil }
            offset = field.end
        }
        guard let spki = element(der, at: offset), spki.tag == 0x30, spki.end <= tbs.end else { return nil }
        return der[offset ..< spki.end]
    }

    private struct Element {
        let tag: UInt8
        let contentStart: Int
        let end: Int
    }

    private static func element(_ der: [UInt8], at start: Int) -> Element? {
        guard start >= 0, start + 1 < der.count else { return nil }
        let first = der[start + 1]
        var length = Int(first)
        var header = 2
        if first & 0x80 != 0 {
            let count = Int(first & 0x7F)
            guard count > 0, count <= 4, start + 2 + count <= der.count else { return nil }
            length = der[(start + 2) ..< (start + 2 + count)].reduce(0) { $0 << 8 | Int($1) }
            header += count
        }
        let end = start + header + length
        guard end <= der.count else { return nil }
        return Element(tag: der[start], contentStart: start + header, end: end)
    }
}

/// URLSession delegate for SDK requests: keeps the system's server trust handling and cancels the
/// connection, before any request is sent, when the chain uses a distrusted CA key.
final class DistrustingSessionDelegate: NSObject, URLSessionDelegate {
    func urlSession(
        _: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if #available(iOS 13.0, macOS 10.15, tvOS 13.0, watchOS 6.0, *), DistrustedSpki.isTrusted(trust) {
            completionHandler(.performDefaultHandling, nil)
        } else {
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}
