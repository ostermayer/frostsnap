use anyhow::Result;
use bdk_chain::{bitcoin, rusqlite_impl::migrate_schema};
use rusqlite::params;
use rustls_pki_types::CertificateDer;
use std::collections::{hash_map::Entry, HashMap, HashSet};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use super::verifier::CertificateExt;

use crate::bitcoin::server_address::{canonical_host, ServerAddress};
use crate::persist::{Persist, Persisted};

#[derive(Clone, Debug)]
pub struct TrustedCertificate {
    pub certificate: CertificateDer<'static>,
    pub added_at: i64, // Unix timestamp
}

#[derive(Debug, Clone)]
pub struct TrustedCertificates {
    /// The network this certificate store is for
    network: bitcoin::Network,
    /// Maps the canonical host -> trusted certificate
    certificates: HashMap<String, TrustedCertificate>,
}

#[derive(Debug, Clone)]
pub enum CertificateMutation {
    Add {
        network: bitcoin::Network,
        certificate: CertificateDer<'static>,
        server_url: String,
    },
    Remove {
        network: bitcoin::Network,
        server_url: String,
    },
}

impl TrustedCertificates {
    pub fn apply_mutation(&mut self, mutation: &CertificateMutation) -> bool {
        match mutation {
            CertificateMutation::Add {
                network: _, // Already filtered by network during load
                certificate,
                server_url,
            } => {
                let added_at = SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .map(|d| d.as_secs() as i64)
                    .unwrap_or(0);

                self.certificates.insert(
                    server_url.clone(),
                    TrustedCertificate {
                        certificate: certificate.clone(),
                        added_at,
                    },
                );
                true
            }
            CertificateMutation::Remove {
                network: _,
                server_url,
            } => self.certificates.remove(server_url).is_some(),
        }
    }

    fn mutate(&mut self, mutation: CertificateMutation, mutations: &mut Vec<CertificateMutation>) {
        if self.apply_mutation(&mutation) {
            tracing::debug!("Certificate store mutation: {:?}", mutation);
            mutations.push(mutation);
        }
    }

    pub fn add_certificate(
        &mut self,
        cert: CertificateDer<'static>,
        server_url: String,
        mutations: &mut Vec<CertificateMutation>,
    ) {
        // HashMap will automatically replace any existing entry
        self.mutate(
            CertificateMutation::Add {
                network: self.network,
                certificate: cert,
                server_url,
            },
            mutations,
        );
    }

    pub fn remove_certificate(
        &mut self,
        server_url: String,
        mutations: &mut Vec<CertificateMutation>,
    ) {
        self.mutate(
            CertificateMutation::Remove {
                network: self.network,
                server_url,
            },
            mutations,
        );
    }

    /// Find a certificate by its SHA256 fingerprint (raw hex, no colons)
    pub fn find_certificate_by_fingerprint(
        &self,
        fingerprint: &str,
    ) -> Option<(&str, &TrustedCertificate)> {
        self.certificates
            .iter()
            .find(|(_, cert)| cert.certificate.sha256_fingerprint() == fingerprint)
            .map(|(url, cert)| (url.as_str(), cert))
    }

    pub fn get_all_certificates(&self) -> Vec<(String, TrustedCertificate)> {
        self.certificates
            .iter()
            .map(|(url, cert)| (url.clone(), cert.clone()))
            .collect()
    }

    pub fn get_certificate_for_server(&self, server_url: &str) -> Option<&CertificateDer<'_>> {
        self.certificates.get(server_url).map(|tc| &tc.certificate)
    }

    #[cfg(test)]
    pub fn new_for_test(network: bitcoin::Network) -> Self {
        Self {
            network,
            certificates: HashMap::new(),
        }
    }
}

const ELECTRUM_BITAROO_URL: &str = "electrum.bitaroo.net";

/// Mainnet servers whose self-signed certificates ship trusted, so their defaults never prompt.
/// Each is inserted on every start when absent, which is how existing installs pick up a new one.
const PRE_TRUSTED_MAINNET_CERTS: &[(&str, &[u8])] = &[(
    ELECTRUM_BITAROO_URL,
    include_bytes!("certs/electrum.bitaroo.net.der"),
)];

const SCHEMA_NAME: &str = "frostsnap_electrum_tofu";
const MIGRATIONS: &[&str] = &[
    // Version 0 - initial schema
    "CREATE TABLE IF NOT EXISTS fs_trusted_certificates (
        network TEXT NOT NULL,
        server_url TEXT NOT NULL,
        certificate BLOB NOT NULL,
        added_at INTEGER NOT NULL,
        PRIMARY KEY (network, server_url)
    )",
];

impl Persist<rusqlite::Connection> for TrustedCertificates {
    type Update = Vec<CertificateMutation>;
    type LoadParams = bitcoin::Network;

    fn migrate(conn: &mut rusqlite::Connection) -> Result<()> {
        let db_tx = conn.transaction()?;
        migrate_schema(&db_tx, SCHEMA_NAME, MIGRATIONS)?;

        let added_at = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs() as i64;
        for (server_url, cert) in PRE_TRUSTED_MAINNET_CERTS {
            let inserted = db_tx.execute(
                "INSERT OR IGNORE INTO fs_trusted_certificates (network, server_url, certificate, added_at) VALUES ('bitcoin', ?1, ?2, ?3)",
                params![server_url, cert, added_at],
            )?;
            if inserted > 0 {
                tracing::info!("added pre-trusted certificate for {server_url}");
            }
        }

        db_tx.commit()?;
        Ok(())
    }

    fn load(conn: &mut rusqlite::Connection, network: Self::LoadParams) -> Result<Self>
    where
        Self: Sized,
    {
        let mut stmt = conn.prepare(
            "SELECT server_url, certificate, added_at FROM fs_trusted_certificates WHERE network = ?1",
        )?;

        let cert_iter = stmt.query_map([network.to_string()], |row| {
            let server_url: String = row.get(0)?;
            let cert_blob: Vec<u8> = row.get(1)?;
            let added_at: i64 = row.get(2)?;

            Ok((
                server_url,
                TrustedCertificate {
                    certificate: CertificateDer::from(cert_blob),
                    added_at,
                },
            ))
        })?;

        let mut trusted_certs = TrustedCertificates {
            network,
            certificates: HashMap::new(),
        };

        let mut disputed = HashSet::new();
        for cert_result in cert_iter {
            match cert_result {
                Ok((server_url, cert)) => {
                    tracing::debug!(
                        "Loaded trusted certificate for {} on network {} added at {}",
                        server_url,
                        network,
                        cert.added_at
                    );
                    // Directly insert to preserve the original added_at timestamp
                    match trusted_certs.certificates.entry(host_key(server_url)) {
                        Entry::Vacant(free) => {
                            free.insert(cert);
                        }
                        Entry::Occupied(other) => {
                            if other.get().certificate != cert.certificate {
                                disputed.insert(other.key().clone());
                            }
                        }
                    }
                }
                Err(e) => {
                    tracing::warn!("Failed to load trusted certificate: {:?}", e);
                }
            }
        }

        // Which of them the user meant is not known, so they are asked again.
        for host in disputed {
            tracing::warn!(
                host,
                "Two trusted certificates for one host, trusting neither"
            );
            trusted_certs.certificates.remove(&host);
        }

        tracing::info!(
            "Loaded {} trusted certificates for {} network",
            trusted_certs.certificates.len(),
            network
        );

        Ok(trusted_certs)
    }

    fn persist_update(&self, conn: &mut rusqlite::Connection, update: Self::Update) -> Result<()> {
        let db_tx = conn.transaction()?;
        for mutation in update {
            match mutation {
                CertificateMutation::Add {
                    network,
                    certificate,
                    server_url,
                } => {
                    let added_at = SystemTime::now().duration_since(UNIX_EPOCH)?.as_secs() as i64;

                    tracing::info!(
                        "Adding trusted certificate for {} on {} network",
                        server_url,
                        network
                    );

                    delete_host(&db_tx, network, &server_url)?;
                    db_tx.execute(
                        "INSERT OR REPLACE INTO fs_trusted_certificates
                         (network, server_url, certificate, added_at)
                         VALUES (?1, ?2, ?3, ?4)",
                        params![
                            network.to_string(),
                            server_url,
                            certificate.as_ref(),
                            added_at
                        ],
                    )?;
                }
                CertificateMutation::Remove {
                    network,
                    server_url,
                } => {
                    tracing::info!(
                        "Removing trusted certificate for {} on {} network",
                        server_url,
                        network
                    );

                    if delete_host(&db_tx, network, &server_url)? == 0 {
                        tracing::warn!(
                            "Attempted to remove certificate for {} but it was not found",
                            server_url
                        );
                    }
                }
            }
        }
        db_tx.commit()?;
        Ok(())
    }
}

/// What a certificate saved under `host` is found by. Earlier versions saved the host as the user
/// had written it.
fn host_key(host: String) -> String {
    canonical_host(&host).unwrap_or(host)
}

/// Delete the certificates of `host` under every spelling, and say how many there were.
fn delete_host(
    db: &rusqlite::Connection,
    network: bitcoin::Network,
    host: &str,
) -> rusqlite::Result<usize> {
    let network = network.to_string();
    let mut stmt =
        db.prepare("SELECT server_url FROM fs_trusted_certificates WHERE network = ?1")?;
    let saved = stmt
        .query_map([&network], |row| row.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    let mut deleted = 0;
    for spelling in saved {
        if host_key(spelling.clone()) == host_key(host.to_string()) {
            deleted += db.execute(
                "DELETE FROM fs_trusted_certificates WHERE network = ?1 AND server_url = ?2",
                params![network, spelling],
            )?;
        }
    }
    Ok(deleted)
}

/// The trust store shared by everything that connects: the connection loop and the settings probe
/// read snapshots of it, and trusting a certificate writes it through to the database.
#[derive(Clone)]
pub struct TrustStore {
    certificates: Arc<Mutex<Persisted<TrustedCertificates>>>,
}

impl TrustStore {
    pub fn new(certificates: Persisted<TrustedCertificates>) -> Self {
        Self {
            certificates: Arc::new(Mutex::new(certificates)),
        }
    }

    pub fn snapshot(&self) -> TrustedCertificates {
        (**self.certificates.lock().unwrap()).clone()
    }

    /// Trust `certificate_der` for the host of `server_url`, persisting it before returning.
    pub fn trust(
        &self,
        db: &mut rusqlite::Connection,
        server_url: &str,
        certificate_der: Vec<u8>,
    ) -> Result<()> {
        let host = host_of(server_url);
        tracing::info!(host, "Trusting certificate");
        let mut certificates = self.certificates.lock().unwrap();
        certificates.mutate_or_keep(db, |certificates, update| {
            certificates.add_certificate(certificate_der.into(), host, update);
            Ok(())
        })
    }
}

/// The host the TLS handshake names for `server_url`, which may also be a bare host.
fn host_of(server_url: &str) -> String {
    ServerAddress::parse(server_url)
        .map(|address| address.host)
        .unwrap_or_else(|_| host_key(server_url.to_string()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::NamedTempFile;

    fn create_test_cert() -> CertificateDer<'static> {
        // This is a dummy certificate for testing
        CertificateDer::from(vec![0x30, 0x82, 0x01, 0x0a, 0x02, 0x82, 0x01, 0x01])
    }

    #[test]
    fn test_persist_and_load() -> Result<()> {
        let temp_file = NamedTempFile::new()?;
        let mut conn = rusqlite::Connection::open(temp_file.path())?;

        // Migrate and load store - it will have pre-trusted certificates
        TrustedCertificates::migrate(&mut conn)?;
        let mut store = TrustedCertificates::load(&mut conn, bitcoin::Network::Bitcoin)?;
        let initial_count = store.certificates.len();

        // Add a certificate
        let cert = create_test_cert();
        let mut mutations = Vec::new();
        store.add_certificate(
            cert.clone(),
            "test.example.com:443".to_string(),
            &mut mutations,
        );

        // Persist the mutation
        store.persist_update(&mut conn, mutations)?;

        // Load again and verify
        let loaded_store = TrustedCertificates::load(&mut conn, bitcoin::Network::Bitcoin)?;
        assert_eq!(loaded_store.certificates.len(), initial_count + 1);
        assert!(loaded_store
            .certificates
            .contains_key("test.example.com:443"));

        Ok(())
    }

    #[test]
    fn a_certificate_that_is_not_saved_is_not_trusted() -> Result<()> {
        let mut db = rusqlite::Connection::open_in_memory()?;
        let store = TrustStore::new(Persisted::new(&mut db, bitcoin::Network::Signet)?);
        db.execute_batch(
            "CREATE TRIGGER full BEFORE INSERT ON fs_trusted_certificates
             BEGIN SELECT RAISE(ABORT, 'disk full'); END",
        )?;
        let refused = store.trust(&mut db, "ssl://node:1", create_test_cert().to_vec());
        assert!(refused.is_err());
        let trusted = store.snapshot();
        assert!(trusted.get_certificate_for_server("node").is_none());
        Ok(())
    }

    /// The certificates of `rows`, each saved by an earlier version of the app under its own
    /// spelling of the host.
    fn saved(rows: &[(&str, &[u8])]) -> rusqlite::Connection {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        TrustedCertificates::migrate(&mut db).unwrap();
        for (host, certificate) in rows {
            db.execute(
                "INSERT INTO fs_trusted_certificates VALUES ('signet', ?1, ?2, 0)",
                params![host, certificate],
            )
            .unwrap();
        }
        db
    }

    fn trusted(db: &mut rusqlite::Connection, host: &str) -> Option<Vec<u8>> {
        let certificates = TrustedCertificates::load(db, bitcoin::Network::Signet).unwrap();
        let certificate = certificates.get_certificate_for_server(host);
        certificate.map(|certificate| certificate.to_vec())
    }

    #[test]
    fn a_certificate_is_found_whatever_the_spelling_it_was_saved_under() {
        let mut db = saved(&[
            ("Node.Example.", &[1]),
            ("fd00:0::1", &[2]),
            ("::ffff:192.168.1.5", &[3]),
        ]);
        assert_eq!(trusted(&mut db, "192.168.1.5"), Some(vec![3]));
        assert_eq!(trusted(&mut db, "node.example"), Some(vec![1]));
        assert_eq!(trusted(&mut db, "fd00::1"), Some(vec![2]));
    }

    #[test]
    fn two_certificates_for_one_host_are_both_not_trusted_until_the_user_chooses() {
        let mut db = saved(&[("Node.Example", &[1]), ("node.example", &[1])]);
        assert_eq!(trusted(&mut db, "node.example"), Some(vec![1]));

        let mut db = saved(&[
            ("NODE.example", &[1]),
            ("Node.Example", &[2]),
            ("node.example", &[1]),
        ]);
        assert_eq!(trusted(&mut db, "node.example"), None);
        let store = TrustStore::new(Persisted::new(&mut db, bitcoin::Network::Signet).unwrap());
        store
            .trust(&mut db, "ssl://Node.example:1", vec![3])
            .unwrap();
        assert_eq!(trusted(&mut db, "node.example"), Some(vec![3]));
    }

    #[test]
    fn test_remove_certificate() -> Result<()> {
        let temp_file = NamedTempFile::new()?;
        let mut conn = rusqlite::Connection::open(temp_file.path())?;

        // Migrate and load, then add a certificate
        TrustedCertificates::migrate(&mut conn)?;
        let mut store = TrustedCertificates::load(&mut conn, bitcoin::Network::Bitcoin)?;
        let initial_count = store.certificates.len();
        let cert = create_test_cert();
        let mut mutations = Vec::new();
        store.add_certificate(
            cert.clone(),
            "test.example.com:443".to_string(),
            &mut mutations,
        );
        store.persist_update(&mut conn, mutations)?;

        // Remove by server URL
        let mut mutations = Vec::new();
        store.remove_certificate("test.example.com:443".to_string(), &mut mutations);
        store.persist_update(&mut conn, mutations)?;

        // Verify it's removed
        let loaded_store = TrustedCertificates::load(&mut conn, bitcoin::Network::Bitcoin)?;
        assert_eq!(loaded_store.certificates.len(), initial_count);

        Ok(())
    }

    #[test]
    fn test_pre_trusted_cert_only_inserted_once() -> Result<()> {
        let temp_file = NamedTempFile::new()?;

        for _ in 0..2 {
            let mut conn = rusqlite::Connection::open(temp_file.path())?;
            TrustedCertificates::migrate(&mut conn)?;
            let store = TrustedCertificates::load(&mut conn, bitcoin::Network::Bitcoin)?;
            assert_eq!(store.certificates.len(), 1);
            assert!(store.certificates.contains_key(ELECTRUM_BITAROO_URL));
            let count: i64 =
                conn.query_row("SELECT COUNT(*) FROM fs_trusted_certificates", [], |row| {
                    row.get(0)
                })?;
            assert_eq!(count, 1);
        }

        Ok(())
    }

    #[test]
    fn test_apply_mutation() {
        let mut store = TrustedCertificates::new_for_test(bitcoin::Network::Bitcoin);
        let initial_count = store.certificates.len();
        let cert = create_test_cert();

        // Test add mutation
        let add_mutation = CertificateMutation::Add {
            network: bitcoin::Network::Bitcoin,
            certificate: cert.clone(),
            server_url: "test.example.com:443".to_string(),
        };

        assert!(store.apply_mutation(&add_mutation));
        assert_eq!(store.certificates.len(), initial_count + 1);
        assert!(store.certificates.contains_key("test.example.com:443"));

        // Test remove mutation
        let remove_mutation = CertificateMutation::Remove {
            network: bitcoin::Network::Bitcoin,
            server_url: "test.example.com:443".to_string(),
        };

        assert!(store.apply_mutation(&remove_mutation));
        assert_eq!(store.certificates.len(), initial_count);

        // Test removing non-existent certificate
        assert!(!store.apply_mutation(&remove_mutation));
    }

    #[test]
    fn trusting_a_certificate_is_visible_at_once_and_survives_a_reload() -> Result<()> {
        let mut db = rusqlite::Connection::open_in_memory()?;
        let certificates =
            Persisted::<TrustedCertificates>::new(&mut db, bitcoin::Network::Signet)?;
        let store = TrustStore::new(certificates);
        let cert = create_test_cert();

        store.trust(&mut db, "ssl://electrum.example:50002", cert.to_vec())?;

        assert_eq!(
            store
                .snapshot()
                .get_certificate_for_server("electrum.example"),
            Some(&cert)
        );
        let reloaded = TrustedCertificates::load(&mut db, bitcoin::Network::Signet)?;
        assert_eq!(
            reloaded.get_certificate_for_server("electrum.example"),
            Some(&cert)
        );
        Ok(())
    }

    #[test]
    fn trust_is_keyed_by_host_alone() {
        assert_eq!(host_of("ssl://electrum.example:50002"), "electrum.example");
        assert_eq!(host_of("electrum.example:50002"), "electrum.example");
        assert_eq!(host_of("electrum.example"), "electrum.example");
        assert_eq!(host_of("ssl://[::1]:50002"), "::1");
    }
}
