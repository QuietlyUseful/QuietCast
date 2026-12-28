import Foundation

/// The rules of the "At home" field on a saved server's page, for both apps:
/// what is kept, what is refused, and what the listener is told (1.4).
///
/// A server may have a second address, on the listener's own network, used
/// whenever it answers (`ServerRoute`). It is added to a server that is
/// already signed in to, with no password asked for again: it is the same
/// library and the same account by another door.
public struct HomeAddressForm: Equatable, Sendable {
    public let kind: ServerKind
    public var address: String
    /// What is saved now, to say whether the field has changed.
    public let saved: String

    public init(server: ServerDescriptor) {
        kind = server.kind
        saved = server.homeURL?.absoluteString ?? ""
        address = saved
    }

    public var hasChanged: Bool {
        address.trimmingCharacters(in: .whitespacesAndNewlines) != saved
    }

    /// An example in the shape most home addresses have: a private address,
    /// the server's own port, and no certificate.
    public var placeholder: String {
        "http://192.168.1.10:\(kind.usualPort)"
    }

    /// The address as it would be saved, if it reads as one.
    @MainActor public var parsed: URL? { ServerStore.parseBaseURL(address) }

    /// The same warning the sign-in form gives for plain HTTP: at home it is
    /// the usual arrangement and still worth saying once.
    @MainActor public var transportWarning: TransportWarning? {
        parsed.flatMap { QuietCastCore.transportWarning(for: $0) }
    }

    public enum Outcome: Equatable, Sendable {
        /// Saved, and the server is being reached by it now.
        case inUse
        /// Saved. Nothing answered there from here, so the main address is in
        /// use; the listener may be adding it from somewhere else.
        case kept
        case removed
        /// It presents a certificate that is not trusted: shown, so the
        /// listener can pin it with the fingerprint in front of them.
        case untrusted(UntrustedCertificateInfo)
        case failed(String)
    }

    /// What to say under the field after `save`.
    public static func note(for outcome: Outcome) -> String? {
        switch outcome {
        case .inUse:
            CoreStrings.text("Saved. QuietCast is using it now.")
        case .kept:
            CoreStrings.text("Saved. Nothing answered there just now, so QuietCast is using the main address, and will use this one whenever it answers.")
        case .removed:
            CoreStrings.text("Removed. QuietCast uses the main address everywhere.")
        case .untrusted, .failed:
            nil
        }
    }

    /// Saves the field for the server `id`, or says why not.
    ///
    /// **An address typed with no scheme is tried as HTTPS, and then, on the
    /// listener's own network only, as plain HTTP.** The sign-in form treats a
    /// bare host as HTTPS so that nobody with a certificate is quietly
    /// downgraded; here that reads `192.168.1.10:4533` as an address almost
    /// no home server answers at. So plain HTTP is taken only when HTTPS gave
    /// no answer at all, the server itself answered over HTTP, and the
    /// address is a local one, which is also the only kind iOS allows in the
    /// clear. When neither answers, the listener is asked to say which, and
    /// an address that says which is kept whether or not it answers: they
    /// may be adding it from somewhere else.
    ///
    /// - Parameter fingerprint: the certificate the listener chose to trust,
    ///   from an earlier `.untrusted`.
    @MainActor
    public func save(to servers: ServerStore, for id: UUID, pinning fingerprint: String? = nil) async -> Outcome {
        let typed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if typed.isEmpty {
                try await servers.setHomeAddress(nil, for: id)
                return .removed
            }
            if ServerStore.addressCarriesCredentials(typed) {
                return .failed(ServerSetupForm.credentialsInAddress)
            }
            if ServerSetupForm.hasSpaceInside(typed) {
                return .failed(CoreStrings.text("There's a space in the address. Take it out, then save again."))
            }
            guard var url = ServerStore.parseBaseURL(typed) else {
                return .failed(CoreStrings.text("That doesn't look like a valid address."))
            }
            var answer = await servers.askHome(url, kind, fingerprint)
            if answer == .nothing, !typed.contains("://"),
               let host = url.host(), AddressScope(host: host) == .local,
               let plain = ServerStore.parseBaseURL("http://" + typed) {
                guard await servers.askHome(plain, kind, nil) == .server else {
                    // **Not kept on a guess.** Saved as HTTPS, it would be an
                    // address a server with no certificate never answers at,
                    // looking exactly like one the listener is away from.
                    return .failed(CoreStrings.text("Nothing answered there just now. Start the address with http:// or https://, so QuietCast knows which to use when you are at home."))
                }
                url = plain
                answer = .server
            }
            let isInUse = try await servers.setHomeAddress(
                url,
                pinnedCertificateSHA256: url.scheme == "https" ? fingerprint : nil,
                for: id,
                answered: answer
            )
            return isInUse ? .inUse : .kept
        } catch ServerStore.HomeAddressProblem.sameAsMain {
            return .failed(CoreStrings.text("That is this server's main address. The address at home is a second one, for your own network."))
        } catch ServerStore.HomeAddressProblem.notThisServer {
            return .failed(CoreStrings.text("Something answered at that address, but it wasn't \(kind.displayName)."))
        } catch let ServerStore.HomeAddressProblem.untrusted(info) {
            if let info { return .untrusted(info) }
            return .failed(ServerErrorText.message(for: .untrustedCertificate(host: parsed?.host() ?? CoreStrings.text("That server"))))
        } catch {
            return .failed(CoreStrings.text("That server isn't saved on this device any more."))
        }
    }
}
