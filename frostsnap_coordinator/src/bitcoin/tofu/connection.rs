use anyhow::{anyhow, Context};
use bdk_chain::bitcoin::BlockHash;
use bdk_electrum_streaming::electrum_streaming_client::{
    self as client, request, MaybeBatch, RawNotificationOrResponse, Request,
};
use futures::{pin_mut, select, FutureExt, StreamExt};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::ServerName;
use rustls::ClientConfig;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncReadExt};
use tokio::net::{lookup_host, TcpStream};
use tokio_rustls::{client::TlsStream, TlsConnector};

use super::trusted_certs::TrustedCertificates;
use super::verifier::{TofuCertVerifier, TofuError};
use crate::bitcoin::server_address::ServerAddress;

/// The longest line to accept in answer to one request. The answers are far shorter.
const MAX_RESPONSE_LINE: u64 = 1024 * 1024;

/// RFC 8305 Happy Eyeballs: try IPv6 first, start IPv4 after CONNECTION_ATTEMPT_DELAY if needed
const CONNECTION_ATTEMPT_DELAY: Duration = Duration::from_millis(250);

async fn happy_eyeballs_connect(
    addr: impl tokio::net::ToSocketAddrs,
) -> std::io::Result<TcpStream> {
    let addrs: Vec<SocketAddr> = lookup_host(addr).await?.collect();
    if addrs.is_empty() {
        return Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "no addresses found",
        ));
    }

    let (mut ipv6, mut ipv4): (Vec<&SocketAddr>, Vec<&SocketAddr>) =
        addrs.iter().partition(|a| a.is_ipv6());

    //  Shuffle each family for load balancing
    use rand::seq::SliceRandom;
    let mut rng = rand::thread_rng();
    ipv6.shuffle(&mut rng);
    ipv4.shuffle(&mut rng);

    // Interleave: IPv6, IPv4, IPv6, IPv4, ...
    let mut sorted = Vec::with_capacity(addrs.len());
    let mut i6 = ipv6.into_iter();
    let mut i4 = ipv4.into_iter();
    loop {
        match (i6.next(), i4.next()) {
            (Some(v6), Some(v4)) => {
                sorted.push(*v6);
                sorted.push(*v4);
            }
            (Some(v6), None) => sorted.push(*v6),
            (None, Some(v4)) => sorted.push(*v4),
            (None, None) => break,
        }
    }

    use futures::stream::FuturesUnordered;

    let num_addrs = sorted.len() as u32;
    let mut pending: FuturesUnordered<_> = sorted
        .into_iter()
        .enumerate()
        .map(|(i, addr)| async move {
            tokio::time::sleep(CONNECTION_ATTEMPT_DELAY * i as u32).await;
            TcpStream::connect(addr).await
        })
        .collect();

    // Last connection starts at (n-1)*250ms, give it 4s to complete
    let total_timeout =
        CONNECTION_ATTEMPT_DELAY * num_addrs.saturating_sub(1) + Duration::from_secs(4);
    let deadline = tokio::time::Instant::now() + total_timeout;

    let mut last_err = None;
    loop {
        tokio::select! {
            biased;
            result = pending.next() => {
                match result {
                    Some(Ok(stream)) => return Ok(stream),
                    Some(Err(e)) => last_err = Some(e),
                    None => break,
                }
            }
            _ = tokio::time::sleep_until(deadline) => break,
        }
    }

    Err(last_err.unwrap_or_else(|| {
        std::io::Error::new(
            std::io::ErrorKind::TimedOut,
            "all connection attempts failed",
        )
    }))
}

/// The read half keeps its buffer for the life of the connection: a server may send a
/// notification in the same packet as an answer, and what one read leaves behind belongs to the
/// next.
type SplitConn<T> = (
    tokio::io::BufReader<tokio::io::ReadHalf<T>>,
    tokio::io::WriteHalf<T>,
);

pub enum Conn {
    Tcp(SplitConn<tokio::net::TcpStream>),
    Ssl(SplitConn<TlsStream<tokio::net::TcpStream>>),
}

fn split<T: tokio::io::AsyncRead + tokio::io::AsyncWrite>(stream: T) -> SplitConn<T> {
    let (read_half, write_half) = tokio::io::split(stream);
    (tokio::io::BufReader::new(read_half), write_half)
}

/// The server answered with the genesis block of another network.
#[derive(Debug)]
pub struct WrongNetwork;

impl std::fmt::Display for WrongNetwork {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "Electrum server is on a different network")
    }
}

impl std::error::Error for WrongNetwork {}

impl Conn {
    pub async fn new(
        genesis_hash: BlockHash,
        url: &str,
        timeout: Duration,
        trusted_certificates: &TrustedCertificates,
    ) -> Result<Self, TofuError> {
        let connect_fut = async {
            let address = ServerAddress::parse(url)?;
            tracing::info!(url, "Connecting");
            let mut conn = if address.tls {
                Conn::Ssl(split(
                    connect_with_tofu(&address, trusted_certificates).await?,
                ))
            } else {
                Conn::Tcp(split(tcp_connect(&address).await?))
            };
            conn.check_network(genesis_hash)
                .await
                .inspect_err(|e| tracing::error!(url, "Network check failed: {e}"))?;
            Ok(conn)
        }
        .fuse();
        pin_mut!(connect_fut);

        let timeout_fut = tokio::time::sleep(timeout).fuse();
        pin_mut!(timeout_fut);

        let result = select! {
            conn_res = connect_fut => conn_res,
            _ = timeout_fut => Err(TofuError::Other(timed_out(timeout).into())),
        };

        // Attribute every failure to its server so the url travels with the error itself
        // (not just the log line), regardless of which path produced it.
        result.map_err(|err| match err {
            TofuError::Other(e) => TofuError::Other(e.context(format!("connecting to {url}"))),
            not_trusted => not_trusted,
        })
    }
}

fn timed_out(timeout: Duration) -> std::io::Error {
    let what = format!("timed out after {timeout:?}");
    std::io::Error::new(std::io::ErrorKind::TimedOut, what)
}

async fn tcp_connect(address: &ServerAddress) -> anyhow::Result<TcpStream> {
    happy_eyeballs_connect((address.host.as_str(), address.port))
        .await
        .context("TCP connection failed")
}

/// Attempt to connect with TOFU support
async fn connect_with_tofu(
    address: &ServerAddress,
    trusted_certificates: &TrustedCertificates,
) -> Result<TlsStream<TcpStream>, TofuError> {
    // webpki roots only. TOFU certs must never go in here: webpki treats every root as an
    // unconstrained CA regardless of its basicConstraints, so a TOFU'd leaf would let whoever
    // holds its key mint a cert for any other host. TOFU trust is per-host exact match in
    // `TofuCertVerifier`, which runs before this verifier is ever consulted.
    let mut root_store = rustls::RootCertStore::empty();
    root_store.extend(webpki_roots::TLS_SERVER_ROOTS.iter().cloned());
    let base_verifier = WebPkiServerVerifier::builder(Arc::new(root_store))
        .build()
        .map_err(|e| TofuError::Other(anyhow!("Failed to create verifier: {:?}", e)))?;

    let tofu_verifier = Arc::new(TofuCertVerifier::new(
        base_verifier,
        trusted_certificates.clone(),
    ));
    let config = ClientConfig::builder()
        .dangerous()
        .with_custom_certificate_verifier(tofu_verifier.clone())
        .with_no_client_auth();

    let host = address.host.as_str();
    let dnsname = ServerName::try_from(host.to_owned())
        .map_err(|e| TofuError::Other(anyhow!("Invalid DNS name: {}", e)))?;

    let sock = tcp_connect(address).await?;

    let connector = TlsConnector::from(Arc::new(config));

    match connector.connect(dnsname.clone(), sock).await {
        Ok(stream) => Ok(stream),
        Err(e) => {
            // Check if there's a TOFU error stored for this connection
            if let Some(tofu_error) = tofu_verifier.take_tofu_error(host) {
                tracing::info!(
                    "TLS connection rejected due to TOFU verification: {:?}",
                    tofu_error
                );
                Err(tofu_error)
            } else {
                // No TOFU error stored, return the rustls error
                tracing::error!("TLS handshake failed for {}: {}", host, e);

                let is_tls_error = |inner: &(dyn std::error::Error + Send + Sync + 'static)| {
                    inner.is::<rustls::Error>()
                };
                if !e.get_ref().is_some_and(is_tls_error) {
                    let err = anyhow::Error::new(e).context("TLS handshake failed");
                    return Err(TofuError::Other(err));
                }

                // The error from connector.connect() is std::io::Error
                // We need to check if it contains a rustls error
                let error_msg = if let Some(inner) = e.get_ref() {
                    // Try to get more specific error information
                    let inner_str = inner.to_string();
                    if inner_str.contains("UnsupportedCertVersion") {
                        format!("{}'s X.509 certificate version is too old", host)
                    } else if inner_str.contains("UnknownIssuer") {
                        format!("{}'s certificate issuer unknown", host)
                    } else if inner_str.contains("invalid peer certificate") {
                        format!("{}'s certificate invalid: {}", host, inner_str)
                    } else {
                        format!("TLS handshake failed: {}", e)
                    }
                } else {
                    format!("TLS handshake failed: {}", e)
                };

                Err(TofuError::Other(anyhow!(error_msg)))
            }
        }
    }
}

impl Conn {
    /// Check that this is an Electrum server and that it is on the right network.
    async fn check_network(&mut self, genesis_hash: BlockHash) -> anyhow::Result<()> {
        let genesis = self.request(request::Header { height: 0 }).await?;
        if genesis_hash != genesis.header.block_hash() {
            return Err(WrongNetwork.into());
        }
        Ok(())
    }

    /// Send one request on this connection and wait for its response.
    pub async fn request<Req: Request>(&mut self, req: Req) -> anyhow::Result<Req::Response> {
        match self {
            Conn::Tcp((rh, wh)) => one_request(rh, wh, req).await,
            Conn::Ssl((rh, wh)) => one_request(rh, wh, req).await,
        }
    }
}

async fn one_request<Req, R, W>(mut rh: R, mut wh: W, req: Req) -> anyhow::Result<Req::Response>
where
    Req: Request,
    R: tokio::io::AsyncBufRead + Unpin,
    W: tokio::io::AsyncWrite + Unpin,
{
    let req_id = rand::random::<u32>();
    client::io::tokio_write(&mut wh, client::RawRequest::from_request(req_id, req)).await?;

    let answer = loop {
        let mut line = Vec::new();
        let mut limited = (&mut rh).take(MAX_RESPONSE_LINE);
        if limited.read_until(b'\n', &mut line).await? == 0 {
            let closed = std::io::ErrorKind::UnexpectedEof;
            return Err(std::io::Error::new(closed, "the server closed the connection").into());
        }
        if limited.limit() == 0 && !line.ends_with(b"\n") {
            return Err(anyhow!("the server's answer is too long"));
        }
        let messages: MaybeBatch<RawNotificationOrResponse> =
            client::serde_json::from_slice(&line)?;
        // Anything else is a notification, or the answer to a request nobody waits for.
        let answer = messages
            .into_vec()
            .into_iter()
            .find_map(|message| match message {
                RawNotificationOrResponse::Response(answer) if answer.id == req_id => Some(answer),
                _ => None,
            });
        if let Some(answer) = answer {
            break answer;
        }
    };

    let value = answer
        .result
        .map_err(|err| anyhow!("Server responded with error: {err}"))?;
    Ok(client::serde_json::from_value(value)?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bitcoin::conn_loop::tests::{
        loopback_certificate, read_request, reply, signet_genesis, signet_genesis_header_hex,
        signet_trust_store, signet_trust_store_in,
    };
    use tokio::io::{AsyncRead, AsyncWrite, AsyncWriteExt};
    use tokio::net::TcpListener;

    const TIMEOUT: Duration = Duration::from_secs(5);

    async fn answer_genesis(mut sock: impl AsyncRead + AsyncWrite + Unpin) {
        while let Some((_, id)) = read_request(&mut sock).await {
            reply(
                &mut sock,
                &id,
                &format!("\"{}\"", signet_genesis_header_hex()),
            )
            .await;
        }
    }

    /// A signet server on `ip`, over TLS or plain TCP. Returns its port.
    async fn spawn_genesis_server(ip: &str, tls: bool) -> u16 {
        let listener = TcpListener::bind((ip, 0)).await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (certificate, key) = loopback_certificate();
        let config = rustls::ServerConfig::builder()
            .with_no_client_auth()
            .with_single_cert(vec![certificate], key)
            .unwrap();
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        tokio::spawn(async move {
            while let Ok((sock, _)) = listener.accept().await {
                if !tls {
                    tokio::spawn(answer_genesis(sock));
                } else if let Ok(sock) = acceptor.accept(sock).await {
                    tokio::spawn(answer_genesis(sock));
                }
            }
        });
        port
    }

    #[tokio::test]
    async fn connects_over_tcp_to_ipv4_ipv6_and_names() {
        for (bind, host) in [
            ("127.0.0.1", "127.0.0.1"),
            ("::1", "[::1]"),
            ("127.0.0.1", "localhost"),
        ] {
            let port = spawn_genesis_server(bind, false).await;
            let url = format!("tcp://{host}:{port}");
            let certs = signet_trust_store().snapshot();
            if let Err(err) = Conn::new(signet_genesis(), &url, TIMEOUT, &certs).await {
                panic!("{url}: {err:?}");
            }
        }
    }

    /// The first connection asks about the certificate; once it is trusted for the url, the next
    /// one goes through.
    #[tokio::test]
    async fn connects_over_tls_to_ipv4_ipv6_and_names_once_trusted() {
        for (bind, host) in [
            ("127.0.0.1", "127.0.0.1"),
            ("::1", "[::1]"),
            ("::1", "[0:0:0:0:0:0:0:1]"),
            ("127.0.0.1", "localhost"),
        ] {
            let port = spawn_genesis_server(bind, true).await;
            let url = format!("ssl://{host}:{port}");
            let mut db = rusqlite::Connection::open_in_memory().unwrap();
            let trust = signet_trust_store_in(&mut db);

            let refused = Conn::new(signet_genesis(), &url, TIMEOUT, &trust.snapshot()).await;
            let Err(TofuError::NotTrusted(cert)) = refused else {
                panic!(
                    "{url}: expected a certificate prompt, got {:?}",
                    refused.err()
                );
            };
            trust.trust(&mut db, &url, cert.certificate_der).unwrap();

            let trusted = Conn::new(signet_genesis(), &url, TIMEOUT, &trust.snapshot()).await;
            if let Err(err) = trusted {
                panic!("{url}: {err:?}");
            }
        }
    }

    /// A host written in another way is the same host, so another certificate there is a change
    /// and not a first meeting.
    #[tokio::test]
    async fn a_changed_certificate_is_noticed_under_another_spelling() {
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        let port = spawn_genesis_server("127.0.0.1", true).await;
        signet_trust_store_in(&mut db)
            .trust(&mut db, &format!("ssl://LocalHost:{port}"), vec![1])
            .unwrap();
        let certificates = signet_trust_store_in(&mut db).snapshot();
        let url = format!("ssl://localhost.:{port}");
        match Conn::new(signet_genesis(), &url, TIMEOUT, &certificates).await {
            Err(TofuError::NotTrusted(certificate)) => assert!(certificate.is_changed),
            other => panic!("{:?}", other.err()),
        }
    }

    /// What to tell the user depends on it: advice about the network helps only if the network is
    /// the problem.
    #[tokio::test]
    async fn a_server_that_hangs_up_is_told_from_one_that_answers_wrongly() {
        use crate::bitcoin::{chain_sync::ProblemKind, node_check};
        for (scheme, answer, kind) in [
            ("tcp", "", ProblemKind::Unreachable),
            ("ssl", "", ProblemKind::Unreachable),
            ("tcp", "not electrum\n", ProblemKind::Unusable),
            ("ssl", "not tls at all\n", ProblemKind::Unusable),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("{scheme}://{}", listener.local_addr().unwrap());
            tokio::spawn(async move {
                let (mut sock, _) = listener.accept().await.unwrap();
                let _ = sock.read(&mut [0; 4096]).await;
                let _ = sock.write_all(answer.as_bytes()).await;
            });
            let certs = signet_trust_store().snapshot();
            let err = match Conn::new(signet_genesis(), &url, TIMEOUT, &certs).await {
                Err(TofuError::Other(err)) => err,
                other => panic!("{:?}", other.err()),
            };
            let problem = node_check::problem(&err, true);
            assert_eq!(problem.kind, kind, "{scheme} {answer:?}: {err:#}");
        }
    }

    /// Notifications may arrive at any time once something is subscribed, also in the same packet
    /// as an answer.
    #[tokio::test]
    async fn answers_are_matched_by_id_among_notifications() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("tcp://{}", listener.local_addr().unwrap());
        tokio::spawn(async move {
            let (mut sock, _) = listener.accept().await.unwrap();
            let header = signet_genesis_header_hex();
            let notification = format!(
                "{{\"jsonrpc\":\"2.0\",\"method\":\"blockchain.headers.subscribe\",\"params\":[{{\"height\":1,\"hex\":\"{header}\"}}]}}\n"
            );
            while let Some((_, id)) = read_request(&mut sock).await {
                let other = id.parse::<u32>().unwrap().wrapping_add(1);
                let answer = |id: &str, result: &str| {
                    format!("{{\"jsonrpc\":\"2.0\",\"id\":{id},\"result\":\"{result}\"}}\n")
                };
                let packet = [
                    notification.clone(),
                    answer(&other.to_string(), "not yours"),
                    answer(&id, &header),
                    notification.clone(),
                ]
                .concat();
                sock.write_all(packet.as_bytes()).await.unwrap();
            }
        });
        let certs = signet_trust_store().snapshot();
        let mut conn = Conn::new(signet_genesis(), &url, TIMEOUT, &certs)
            .await
            .expect("the genesis answer was among the messages");
        use bdk_electrum_streaming::electrum_streaming_client::request;
        for _ in 0..3 {
            let answer = conn.request(request::Header { height: 0 }).await.unwrap();
            assert_eq!(answer.header.block_hash(), signet_genesis());
        }
    }

    /// Or a server could fill the memory by never ending a line.
    #[tokio::test]
    async fn an_answer_that_does_not_end_is_refused() {
        let endless = tokio::io::repeat(b'x').take(4 * MAX_RESPONSE_LINE);
        let mut endless = tokio::io::BufReader::new(endless);
        let request = request::Header { height: 0 };
        let refused = one_request(&mut endless, tokio::io::sink(), request).await;
        let why = refused.unwrap_err().to_string();
        assert!(why.contains("too long"), "{why}");
        assert!(endless.get_ref().limit() > 2 * MAX_RESPONSE_LINE, "read on");
    }

    #[tokio::test]
    #[ignore] // requires network
    async fn test_real_signet_server_via_our_stack() {
        use crate::persist::Persisted;
        use bdk_chain::bitcoin::{constants::genesis_block, params::Params, Network};

        // Defaults to the shipped signet primary; override with SIGNET_URL to vet other servers.
        let url = std::env::var("SIGNET_URL")
            .unwrap_or_else(|_| "tcp://signet.musdomworks.com:50001".into());
        let mut db = rusqlite::Connection::open_in_memory().unwrap();
        let certs = Persisted::<TrustedCertificates>::new(&mut db, Network::Signet).unwrap();
        let genesis = genesis_block(Params::new(Network::Signet)).block_hash();

        match Conn::new(genesis, &url, Duration::from_secs(10), &certs).await {
            Ok(_) => println!(
                "OK: {url} connected, PKI-valid cert (no TOFU prompt), signet genesis matched"
            ),
            Err(TofuError::NotTrusted(c)) => {
                panic!(
                    "{url}: cert not PKI-valid, would TOFU-prompt (fingerprint {})",
                    c.fingerprint
                )
            }
            Err(TofuError::Other(e)) => panic!("{url}: FAILED via our stack: {e:?}"),
        }
    }

    #[tokio::test]
    #[ignore] // requires network
    async fn test_happy_eyeballs_blockstream() {
        let start = std::time::Instant::now();
        let stream = happy_eyeballs_connect("electrum.blockstream.info:50002")
            .await
            .expect("should connect");
        let elapsed = start.elapsed();
        println!("Connected in {:?}", elapsed);
        drop(stream);
    }
}
