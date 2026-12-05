//! How the app decides to trust an Electrum server's connection, for showing the user.
use super::trusted_certs::TrustedCertificates;
use super::verifier::CertificateExt;
use rustls_pki_types::ServerName;

/// How a connection to a server url is protected, as [`super::connection::Conn::new`] decides.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ServerTrust {
    /// A `tcp://` url, or one without a scheme: nothing on the connection is encrypted.
    Unencrypted,
    /// A url with any other scheme, which the client can't connect to at all.
    Unsupported,
    /// An `ssl://` url with no certificate pinned for its host. The certificate must chain to a
    /// public certificate authority, and one that doesn't is shown to the user before it's
    /// trusted.
    PublicAuthorities,
    /// An `ssl://` url whose host has a certificate the user trusted on first use. Only that
    /// certificate is accepted until the user trusts another.
    TrustedOnFirstUse {
        /// SHA-256 of the certificate, as lowercase hex.
        fingerprint: String,
        /// When the user trusted it, in seconds since the Unix epoch.
        trusted_since: i64,
    },
}

/// The host a certificate for `url` is kept under: the url's host, as the TLS handshake names
/// the server, without the scheme or port.
pub fn certificate_host(url: &str) -> &str {
    let address = url.split_once("://").map_or(url, |(_, address)| address);
    address.split_once(':').map_or(address, |(host, _)| host)
}

/// How a connection to `url` is protected, given the certificates the user trusted for the
/// url's network.
pub fn server_trust(url: &str, trusted_certificates: &TrustedCertificates) -> ServerTrust {
    match url.split_once("://") {
        Some(("ssl", _)) => {}
        Some(("tcp", _)) | None => return ServerTrust::Unencrypted,
        Some(_) => return ServerTrust::Unsupported,
    }
    let host = certificate_host(url);
    // The host as the TLS handshake names it, which is what a trusted certificate is kept under.
    // A host the handshake can't name can't connect at all.
    let Ok(server_name) = ServerName::try_from(host) else {
        return ServerTrust::Unsupported;
    };
    match trusted_certificates.trusted_certificate_for_server(server_name.to_str().as_ref()) {
        Some(trusted) => ServerTrust::TrustedOnFirstUse {
            fingerprint: trusted.certificate.sha256_fingerprint(),
            trusted_since: trusted.added_at,
        },
        None => ServerTrust::PublicAuthorities,
    }
}

#[cfg(test)]
mod test {
    use super::*;
    use crate::bitcoin::tofu::trusted_certs::TrustedCertificate;
    use bdk_chain::bitcoin::Network;
    use rustls_pki_types::CertificateDer;

    fn store_trusting(host: &str) -> (TrustedCertificates, TrustedCertificate) {
        let mut store = TrustedCertificates::new_for_test(Network::Bitcoin);
        let certificate = CertificateDer::from(vec![0x30, 0x03, 0x02, 0x01, 0x01]);
        store.add_certificate(certificate, host.to_string(), &mut vec![]);
        let trusted = store.trusted_certificate_for_server(host).unwrap().clone();
        (store, trusted)
    }

    #[test]
    fn a_certificate_is_kept_under_the_urls_host() {
        for (url, host) in [
            ("ssl://electrum.example:50002", "electrum.example"),
            ("tcp://electrum.example:50001", "electrum.example"),
            ("electrum.example:50002", "electrum.example"),
            ("electrum.example", "electrum.example"),
        ] {
            assert_eq!(certificate_host(url), host, "{url}");
        }
    }

    #[test]
    fn tcp_and_bare_urls_are_unencrypted() {
        let (store, _) = store_trusting("electrum.example");
        for url in [
            "tcp://electrum.example:50001",
            "electrum.example:50001",
            "electrum.example",
        ] {
            assert_eq!(server_trust(url, &store), ServerTrust::Unencrypted, "{url}");
        }
    }

    #[test]
    fn a_scheme_or_host_the_client_refuses_is_unsupported() {
        let (store, _) = store_trusting("electrum.example");
        for url in [
            "https://electrum.example:443",
            "SSL://electrum.example:50002",
            "ssl://",
            "ssl://:50002",
            "ssl://[::1]:50002",
        ] {
            assert_eq!(server_trust(url, &store), ServerTrust::Unsupported, "{url}");
        }
    }

    #[test]
    fn an_ssl_host_without_a_pinned_certificate_relies_on_public_authorities() {
        let (store, _) = store_trusting("electrum.example");
        assert_eq!(
            server_trust("ssl://other.example:50002", &store),
            ServerTrust::PublicAuthorities
        );
    }

    #[test]
    fn a_pinned_certificate_is_reported_with_its_fingerprint_and_date() {
        let (store, trusted) = store_trusting("electrum.example");
        assert_eq!(
            server_trust("ssl://electrum.example:50002", &store),
            ServerTrust::TrustedOnFirstUse {
                fingerprint: trusted.certificate.sha256_fingerprint(),
                trusted_since: trusted.added_at,
            }
        );
        // The pin is per host, so every port on the host shares it.
        assert!(matches!(
            server_trust("ssl://electrum.example:443", &store),
            ServerTrust::TrustedOnFirstUse { .. }
        ));
    }
}
