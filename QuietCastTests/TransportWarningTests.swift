import Foundation
import Testing
@testable import QuietCastCore

/// A plaintext address must never be accepted quietly.
///
/// `parseBaseURL` coerces a bare host to `https`, so the only route to `http` is
/// typing it — and typing it used to be honoured with no comment at all, while
/// Audiobookshelf sign-in posts the password in the request body. The scheme is
/// still the user's decision; what changed is that they are told what they are
/// deciding.
@Suite("Transport warnings")
struct TransportWarningTests {

    /// A policy that lets every address through, so these tests are about the
    /// classification alone. What iOS actually lets through is
    /// `TransportSecurityTests`, and the refusal is tested below.
    static let open = PlaintextPolicy(infoDictionary: ["NSAppTransportSecurity": ["NSAllowsArbitraryLoads": true]])

    private func url(_ string: String) -> URL {
        URL(string: string)!
    }

    @Test("HTTPS says nothing")
    func httpsIsSilent() {
        #expect(transportWarning(for: url("https://music.example.com"), policy: Self.open) == nil)
        #expect(transportWarning(for: url("https://192.168.1.10:4533"), policy: Self.open) == nil)
    }

    @Test("A bare host name never reaches plaintext in the first place")
    @MainActor
    func bareHostIsCoerced() {
        let parsed = ServerStore.parseBaseURL("music.example.com")
        #expect(parsed?.scheme == "https")
        #expect(parsed.flatMap { transportWarning(for: $0, policy: Self.open) } == nil)
    }

    @Test("Plaintext to a routable host is the severe case")
    func plaintextOverTheInternet() {
        let warning = transportWarning(for: url("http://music.example.com"), policy: Self.open)
        #expect(warning == .plaintextOverTheInternet(host: "music.example.com"))
        #expect(warning?.isSevere == true)
    }

    @Test("Plaintext on the home network is reported without being alarming")
    func plaintextOnLocalNetwork() {
        for host in ["192.168.1.10", "10.0.0.4", "172.16.5.1", "172.31.255.254",
                     "127.0.0.1", "169.254.10.1", "navidrome.local", "localhost"] {
            let warning = transportWarning(for: url("http://\(host):4533"), policy: Self.open)
            #expect(warning == .plaintextOnLocalNetwork(host: host), "\(host) is a local address")
            #expect(warning?.isSevere == false)
        }
    }

    /// `172.32.x` and `192.169.x` sit just outside the private ranges and are
    /// ordinary internet addresses. Treating a near-miss as local is the failure
    /// that matters here, because it withholds the warning that counts.
    @Test("An address next to a private range is not treated as private")
    func nearMissesAreNotLocal() {
        for host in ["172.32.0.1", "172.15.0.1", "192.169.1.1", "11.0.0.1", "9.0.0.1"] {
            #expect(
                transportWarning(for: url("http://\(host)"), policy: Self.open) == .plaintextOverTheInternet(host: host),
                "\(host) is routable"
            )
        }
    }

    @Test("A hostname merely beginning fd or fc is not mistaken for a ULA")
    func hostnamesAreNotIPv6() {
        #expect(
            transportWarning(for: url("http://fdrive.example.com"), policy: Self.open)
                == .plaintextOverTheInternet(host: "fdrive.example.com")
        )
    }

    @Test("IPv6 loopback and unique-local addresses are local")
    func ipv6PrivateRanges() {
        #expect(transportWarning(for: url("http://[::1]:4533"), policy: Self.open)?.isSevere == false)
        #expect(transportWarning(for: url("http://[fd00::1]:4533"), policy: Self.open)?.isSevere == false)
        #expect(transportWarning(for: url("http://[fe80::1]:4533"), policy: Self.open)?.isSevere == false)
    }

    @Test("A public IPv6 address is not treated as local")
    func publicIPv6() {
        #expect(transportWarning(for: url("http://[2001:db8::1]:4533"), policy: Self.open)?.isSevere == true)
    }

    // MARK: - Pre-submission hardening S7

    /// A home network names things in ways the classifier did not know, and
    /// each of these was told in red that its password would cross the
    /// internet in the clear.
    @Test("Home-network names and single-label names are local")
    func homeNamesAreLocal() {
        for host in ["nas.lan", "music.home.arpa", "server.internal", "box.localdomain", "media.home", "nas", "navidrome"] {
            #expect(
                transportWarning(for: url("http://\(host):4533"), policy: Self.open) == .plaintextOnLocalNetwork(host: host),
                "\(host) only resolves on the local network"
            )
        }
    }

    @Test("Tailscale addresses are told the truth: encrypted if it is Tailscale")
    func tailscaleHasItsOwnWording() {
        for host in ["100.64.0.1", "100.100.100.100", "100.127.255.254", "nas.tail1234.ts.net"] {
            let warning = transportWarning(for: url("http://\(host):4533"), policy: Self.open)
            #expect(warning == .plaintextOverTailnet(host: host), "\(host)")
            #expect(warning?.isSevere == false)
        }
        #expect(transportWarning(for: url("http://[fd7a:115c:a1e0::1]:4533"), policy: Self.open) == .plaintextOverTailnet(host: "fd7a:115c:a1e0::1"))
    }

    @Test("Addresses either side of the Tailscale range are the internet")
    func tailscaleNearMisses() {
        for host in ["100.63.255.255", "100.128.0.1"] {
            #expect(transportWarning(for: url("http://\(host)"), policy: Self.open) == .plaintextOverTheInternet(host: host), "\(host)")
        }
    }

    @Test("An IPv4 address written as IPv6 is classified by the address inside it")
    func mappedAddresses() {
        #expect(transportWarning(for: url("http://[::ffff:192.168.1.10]:4533"), policy: Self.open)?.isSevere == false)
        #expect(transportWarning(for: url("http://[::ffff:8.8.8.8]:4533"), policy: Self.open)?.isSevere == true)
    }

    @Test("All of fe80::/10 is link local, and only it")
    func linkLocalRange() {
        #expect(transportWarning(for: url("http://[febf::1]:4533"), policy: Self.open)?.isSevere == false)
        #expect(transportWarning(for: url("http://[fec0::1]:4533"), policy: Self.open)?.isSevere == true)
    }

    @Test("A fully qualified name with its trailing dot is still the internet")
    func trailingDot() {
        #expect(transportWarning(for: url("http://music.example.com.:4533"), policy: Self.open)?.isSevere == true)
        #expect(transportWarning(for: url("http://nas.lan.:4533"), policy: Self.open)?.isSevere == false)
    }

    @Test("The warning is read from Core's catalogue, not written in English")
    func warningIsLocalised() {
        let warning = TransportWarning.plaintextOnLocalNetwork(host: "nas.lan")
        let german = CoreStrings.text("This connection isn't encrypted", locale: Locale(identifier: "de"))
        #expect(german != "This connection isn't encrypted", "no German in Core's catalogue")
        #expect(warning.detail.contains("nas.lan"))
    }

    // MARK: - Pre-submission hardening R3

    // iOS only: App Transport Security's rule, read from the iOS app's Info.plist (`PlaintextPolicy.app`); Android's plain-HTTP policy is phase 3's (D4).
    #if canImport(Darwin)
    @Test("An address iOS will not reach in plain text is said to be refused, before anything else")
    func refusedAddressesAreSaidToBe() {
        for host in ["nas.lan", "music.home.arpa", "server.internal", "100.63.255.255", "100.128.0.1", "music.example.com"] {
            let warning = transportWarning(for: url("http://\(host):4533"), policy: .app)
            #expect(warning == .plaintextRefused(host: host), "\(host)")
            #expect(warning?.isSevere == true)
        }
        // Tailscale's names and range are let through since 1.4, and said
        // to be encrypted only if that is what they are.
        for host in ["100.64.0.1", "100.100.100.100", "100.127.255.254", "nas.tail1234.ts.net"] {
            #expect(transportWarning(for: url("http://\(host):4533"), policy: .app) == .plaintextOverTailnet(host: host), "\(host)")
        }
        for host in ["192.168.1.10", "nas", "navidrome.local", "localhost"] {
            #expect(transportWarning(for: url("http://\(host):4533"), policy: .app) == .plaintextOnLocalNetwork(host: host), "\(host)")
        }
    }
    #endif

    @Test("NSAllowsArbitraryLoads beside NSAllowsLocalNetworking is ignored, as Apple documents")
    func arbitraryLoadsIgnoredBesideLocalNetworking() {
        let both = PlaintextPolicy(infoDictionary: ["NSAppTransportSecurity": ["NSAllowsArbitraryLoads": true, "NSAllowsLocalNetworking": true]])
        #expect(!both.allowsPlaintext(to: "music.example.com"))
        #expect(both.allowsPlaintext(to: "192.168.1.10"))
        let domain = PlaintextPolicy(infoDictionary: ["NSAppTransportSecurity": [
            "NSAllowsLocalNetworking": true,
            "NSExceptionDomains": ["ts.net": ["NSExceptionAllowsInsecureHTTPLoads": true, "NSIncludesSubdomains": true]]
        ]])
        #expect(domain.allowsPlaintext(to: "nas.tail1234.ts.net"))
        #expect(!domain.allowsPlaintext(to: "nas.lan"))
    }

    @Test("An exception that is a range of addresses covers the range, to its edges")
    func addressRangesAreExceptions() {
        func policy(_ keys: [String]) -> PlaintextPolicy {
            PlaintextPolicy(infoDictionary: ["NSAppTransportSecurity": [
                "NSAllowsLocalNetworking": true,
                "NSExceptionDomains": Dictionary(uniqueKeysWithValues: keys.map { ($0, ["NSExceptionAllowsInsecureHTTPLoads": true]) })
            ]])
        }
        let tailscale = policy(["100.64.0.0/10"])
        for host in ["100.64.0.0", "100.64.0.1", "100.100.100.100", "100.127.255.255"] {
            #expect(tailscale.allowsPlaintext(to: host), "\(host)")
        }
        for host in ["100.63.255.255", "100.128.0.0", "8.8.8.8", "nas.tail1234.ts.net", "[6440::1]"] {
            #expect(!tailscale.allowsPlaintext(to: host), "\(host)")
        }
        // One address, and a range that ends on a byte.
        let one = policy(["192.0.2.7", "198.51.100.0/24", "2001:db8:12::/48"])
        #expect(one.allowsPlaintext(to: "192.0.2.7"))
        #expect(!one.allowsPlaintext(to: "192.0.2.8"))
        #expect(one.allowsPlaintext(to: "198.51.100.200"))
        #expect(!one.allowsPlaintext(to: "198.51.101.1"))
        #expect(one.allowsPlaintext(to: "[2001:db8:12:9::1]"))
        #expect(!one.allowsPlaintext(to: "[2001:db8:13::1]"))
        // A range that is not one excepts nothing.
        #expect(!policy(["100.64.0.0/40", "100.64.0.0/x"]).allowsPlaintext(to: "100.64.0.1"))
        // An exception without the insecure-loads key is not one.
        let named = PlaintextPolicy(infoDictionary: ["NSAppTransportSecurity": [
            "NSAllowsLocalNetworking": true, "NSExceptionDomains": ["100.64.0.0/10": ["NSIncludesSubdomains": true]]
        ]])
        #expect(!named.allowsPlaintext(to: "100.64.0.1"))
    }

    @Test("A Tailscale address that does not answer says to check Tailscale, and one that refused does not")
    func aSilentTailscaleAddressSaysSo() {
        func words(_ code: URLError.Code, _ host: String) -> String {
            guard case let .network(detail) = ServerHTTPClient.translate(URLError(code), host: host) else { return "" }
            return detail
        }
        for host in ["100.101.102.103", "nas.tail1234.ts.net"] {
            let said = ServerHTTPClient.tailnetNotAnswering(host: host)
            #expect(said.contains(host))
            // Tailscale off: an address times out, and a name does not resolve.
            #expect(words(.timedOut, host) == said)
            #expect(words(.cannotFindHost, host) == said)
            #expect(words(.notConnectedToInternet, host) == said)
            // It answered, to say no: Tailscale is on, and the port or the server is the matter.
            #expect(words(.cannotConnectToHost, host) != said)
            // Plain http to it is its own sentence (`PlaintextPolicy`).
            #expect(words(.appTransportSecurityRequiresSecureConnection, host) != said)
        }
        // Nobody else is sent to an app they may not have.
        for host in ["192.168.1.10", "music.example.com", "100.128.0.1", "nas.local"] {
            for code in [URLError.Code.timedOut, .cannotFindHost, .notConnectedToInternet] {
                #expect(!words(code, host).contains("Tailscale"), "\(host) is not a Tailscale address")
            }
        }
    }
}
