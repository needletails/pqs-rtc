//
//  SystemTrustCertificateVerifier.swift
//  pqs-rtc
//
//  TURN over TLS (`turns:`) with the platform's trusted roots.
//
//  WebRTC checks a TURN server's certificate against a root list compiled into the
//  library, which has no Let's Encrypt root, so a `turns:` server with a Let's Encrypt
//  certificate is refused. When that built-in check fails, WebRTC asks this verifier
//  about the certificate where the check stopped (with a full chain, the intermediate),
//  and accepts it only if the verifier does. WebRTC still checks the host name itself
//  after the handshake, whatever the verifier says.
//
//  The verifier accepts a certificate only if the system trusts it: it chains to a
//  trusted root and is within its validity period.
//

#if canImport(WebRTC) && !os(Android)
import Foundation
import Security
import WebRTC

final class SystemTrustCertificateVerifier: NSObject, RTCSSLCertificateVerifier {
    func verify(_ derCertificate: Data) -> Bool {
        Self.isTrustedBySystem(derCertificate)
    }

    /// True if the DER certificate chains to a root the system trusts and is in date.
    static func isTrustedBySystem(_ derCertificate: Data) -> Bool {
        guard let certificate = SecCertificateCreateWithData(nil, derCertificate as CFData) else {
            return false
        }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else {
            return false
        }
        return SecTrustEvaluateWithError(trust, nil)
    }
}
#endif
