use std::sync::Arc;

use quinn::crypto::rustls::{QuicClientConfig, QuicServerConfig};
use rustls::client::danger::HandshakeSignatureValid;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::{CertificateError, DigitallySignedStruct, DistinguishedName, RootCertStore};
use sha2::{Digest, Sha256};

use crate::{failure, CoreError, DeviceIdentity};

pub fn pin(cert: &[u8]) -> Result<String, CoreError> {
    let der = CertificateDer::from(cert);
    let leaf = webpki::EndEntityCert::try_from(&der).map_err(failure)?;
    Ok(hex::encode(Sha256::digest(leaf.subject_public_key_info())))
}

fn credentials(id: &DeviceIdentity) -> (Vec<CertificateDer<'static>>, PrivateKeyDer<'static>) {
    (
        vec![id.certificate.clone().into()],
        PrivatePkcs8KeyDer::from(id.private_key.clone()).into(),
    )
}

// The listener needs a proven key even to show a pairing request. Accept a
// self-issued identity as its own anchor here; approval of its SPKI is a
// separate source-side decision before any window data can be requested.
#[derive(Debug)]
struct PairingClientVerifier(Arc<CryptoProvider>);

impl ClientCertVerifier for PairingClientVerifier {
    fn root_hint_subjects(&self) -> &[DistinguishedName] {
        &[]
    }

    fn verify_client_cert(
        &self,
        leaf: &CertificateDer<'_>,
        chain: &[CertificateDer<'_>],
        now: UnixTime,
    ) -> Result<ClientCertVerified, rustls::Error> {
        if !chain.is_empty() {
            return Err(rustls::Error::InvalidCertificate(
                CertificateError::BadEncoding,
            ));
        }
        let mut anchors = RootCertStore::empty();
        anchors.add(leaf.clone().into_owned())?;
        rustls::server::WebPkiClientVerifier::builder_with_provider(
            Arc::new(anchors),
            self.0.clone(),
        )
        .build()
        .map_err(|e| rustls::Error::General(e.to_string()))?
        .verify_client_cert(leaf, chain, now)
    }

    fn verify_tls12_signature(
        &self,
        _: &[u8],
        _: &CertificateDer<'_>,
        _: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        Err(rustls::Error::General("Oriel requires TLS 1.3".into()))
    }

    fn verify_tls13_signature(
        &self,
        msg: &[u8],
        cert: &CertificateDer<'_>,
        sig: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(
            msg,
            cert,
            sig,
            &self.0.signature_verification_algorithms,
        )
    }

    fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
        self.0.signature_verification_algorithms.supported_schemes()
    }
}

const ALPN: &[u8] = b"oriel-control/1";
pub const SERVER_NAME: &str = "oriel.local";

pub fn server(id: &DeviceIdentity) -> Result<quinn::ServerConfig, CoreError> {
    let (certs, key) = credentials(id);
    let builder = rustls::ServerConfig::builder_with_protocol_versions(&[&rustls::version::TLS13]);
    let verifier = PairingClientVerifier(builder.crypto_provider().clone());
    let mut tls = builder
        .with_client_cert_verifier(Arc::new(verifier))
        .with_single_cert(certs, key)
        .map_err(failure)?;
    tls.alpn_protocols = vec![ALPN.to_vec()];
    tls.send_tls13_tickets = 0;
    let mut server = quinn::ServerConfig::with_crypto(Arc::new(
        QuicServerConfig::try_from(tls).map_err(failure)?,
    ));
    server.migration(false);
    server.transport_config(transport());
    Ok(server)
}

pub fn client(id: &DeviceIdentity, peer_cert: &[u8]) -> Result<quinn::ClientConfig, CoreError> {
    let mut roots = RootCertStore::empty();
    roots
        .add(CertificateDer::from(peer_cert.to_vec()))
        .map_err(failure)?;
    let (certs, key) = credentials(id);
    let mut tls = rustls::ClientConfig::builder_with_protocol_versions(&[&rustls::version::TLS13])
        .with_root_certificates(roots)
        .with_client_auth_cert(certs, key)
        .map_err(failure)?;
    tls.alpn_protocols = vec![ALPN.to_vec()];
    tls.resumption = rustls::client::Resumption::disabled();
    let mut client =
        quinn::ClientConfig::new(Arc::new(QuicClientConfig::try_from(tls).map_err(failure)?));
    client.transport_config(transport());
    Ok(client)
}

fn transport() -> Arc<quinn::TransportConfig> {
    let mut config = quinn::TransportConfig::default();
    config
        .max_concurrent_bidi_streams(1u8.into())
        .max_concurrent_uni_streams(0u8.into());
    config.keep_alive_interval(Some(std::time::Duration::from_secs(3)));
    config.max_idle_timeout(Some(quinn::IdleTimeout::from(quinn::VarInt::from_u32(
        12_000,
    ))));
    Arc::new(config)
}
