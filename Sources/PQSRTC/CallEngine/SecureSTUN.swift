/// How a STUN server is asked for this device's public address.
enum SecureSTUN {
    /// `stun:<name>` as `stuns:<name>`: the lookup goes inside DTLS 1.3 with X25519MLKEM768,
    /// and the server must prove the name with its certificate. A lookup in clear shows
    /// anyone on the path that this device is about to talk to another, and anyone there can
    /// answer it with a false address. The port stays the one the server was named with: the
    /// server answers DTLS where it answers plain STUN. A server given by address stays
    /// `stun:`, since it has no name for a certificate to prove; other URLs are unchanged.
    static func url(_ url: String) -> String {
        guard url.prefix(5).lowercased() == "stun:" else { return url }
        let rest = url.dropFirst(5)
        let host = rest.prefix { $0 != ":" && $0 != "?" }
        let isAddress = rest.hasPrefix("[") || host.allSatisfy { $0 == "." || ("0"..."9").contains($0) }
        guard !host.isEmpty, !isAddress else { return url }
        let afterHost = rest.dropFirst(host.count)
        // `stun:` means 3478 when no port is given, `stuns:` 5349 (RFC 7064, RFC 7350).
        return "stuns:" + host + (afterHost.hasPrefix(":") ? "" : ":3478") + afterHost
    }
}
