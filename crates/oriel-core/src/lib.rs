mod tls;
mod wire;

use std::fmt::Display;
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::sync::Arc;
use std::time::Duration;

use quinn::{Connection, Endpoint, RecvStream, SendStream};
use rustls::pki_types::CertificateDer;
use tokio::sync::{mpsc, Mutex, Semaphore};
use tokio::time::timeout;
pub use wire::Packet;

uniffi::setup_scaffolding!();

#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    #[error("{message}")]
    Network { message: String },
}

fn failure(error: impl Display) -> CoreError {
    CoreError::Network {
        message: error.to_string(),
    }
}

#[derive(uniffi::Record)]
pub struct DeviceIdentity {
    pub certificate: Vec<u8>,
    pub private_key: Vec<u8>,
}

#[uniffi::export]
pub fn create_identity() -> Result<DeviceIdentity, CoreError> {
    let id = rcgen::generate_simple_self_signed([tls::SERVER_NAME.into()]).map_err(failure)?;
    Ok(DeviceIdentity {
        certificate: id.cert.der().to_vec(),
        private_key: id.signing_key.serialize_der(),
    })
}

#[uniffi::export]
pub fn public_key_pin(certificate: Vec<u8>) -> Result<String, CoreError> {
    tls::pin(&certificate)
}

#[derive(uniffi::Object)]
pub struct Node {
    endpoint: Endpoint,
    identity: DeviceIdentity,
    incoming: Mutex<mpsc::Receiver<Arc<Link>>>,
}

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(5);

#[uniffi::export(async_runtime = "tokio")]
pub async fn listen(identity: DeviceIdentity, address: String) -> Result<Arc<Node>, CoreError> {
    let endpoint = Endpoint::server(tls::server(&identity)?, address.parse().map_err(failure)?)
        .map_err(failure)?;
    let listener = endpoint.clone();
    let (ready, incoming) = mpsc::channel(4);
    let limit = Arc::new(Semaphore::new(8));
    let port = endpoint.local_addr().map_err(failure)?.port();
    tokio::spawn(async move {
        while let Some(incoming) = listener.accept().await {
            let Ok(permit) = limit.clone().try_acquire_owned() else {
                incoming.refuse();
                continue;
            };
            let ready = ready.clone();
            tokio::spawn(async move {
                let _permit = permit;
                let handshake = async {
                    let conn = incoming.await.map_err(failure)?;
                    let (send, recv) = conn.accept_bi().await.map_err(failure)?;
                    Link::new(conn, send, recv, port)
                };
                if let Ok(Ok(link)) = timeout(HANDSHAKE_TIMEOUT, handshake).await {
                    let _ = ready.try_send(link);
                }
            });
        }
    });
    Ok(Arc::new(Node {
        endpoint,
        identity,
        incoming: Mutex::new(incoming),
    }))
}

#[uniffi::export(async_runtime = "tokio")]
impl Node {
    pub fn port(&self) -> Result<u16, CoreError> {
        Ok(self.endpoint.local_addr().map_err(failure)?.port())
    }

    pub async fn accept(&self) -> Result<Arc<Link>, CoreError> {
        self.incoming
            .lock()
            .await
            .recv()
            .await
            .ok_or_else(|| failure("listener closed"))
    }

    pub async fn dial(
        &self,
        address: String,
        certificate: Vec<u8>,
    ) -> Result<Arc<Link>, CoreError> {
        let addr: SocketAddr = address.parse().map_err(failure)?;
        let expected = tls::pin(&certificate)?;
        let config = tls::client(&self.identity, &certificate)?;
        let connecting = self
            .endpoint
            .connect_with(config, addr, tls::SERVER_NAME)
            .map_err(failure)?;
        let conn = timeout(HANDSHAKE_TIMEOUT, connecting)
            .await
            .map_err(failure)?
            .map_err(failure)?;
        let (send, recv) = conn.open_bi().await.map_err(failure)?;
        let link = Link::new(conn, send, recv, self.port()?)?;
        if link.info.peer_pin != expected {
            return Err(failure("peer public key changed"));
        }
        Ok(link)
    }

    pub fn stop(&self) {
        self.endpoint.close(0u8.into(), b"stopped");
    }
}

impl Drop for Node {
    fn drop(&mut self) {
        self.stop();
    }
}

#[derive(Clone, uniffi::Record)]
pub struct LinkInfo {
    pub peer_pin: String,
    pub comparison_code: String,
    pub local_address: String,
    pub remote_address: String,
}

#[derive(uniffi::Object)]
pub struct Link {
    conn: Connection,
    info: LinkInfo,
    send: mpsc::Sender<Vec<u8>>,
    receive: Mutex<RecvStream>,
}

fn format_endpoint(address: SocketAddr) -> String {
    match address.ip().to_canonical() {
        IpAddr::V4(ip) => format!("{ip}:{}", address.port()),
        IpAddr::V6(_) => address.to_string(),
    }
}

impl Link {
    fn new(
        conn: Connection,
        mut send: SendStream,
        recv: RecvStream,
        port: u16,
    ) -> Result<Arc<Self>, CoreError> {
        let chain = conn
            .peer_identity()
            .and_then(|id| id.downcast::<Vec<CertificateDer<'static>>>().ok())
            .ok_or_else(|| failure("missing mutual TLS identity"))?;
        let leaf = chain
            .first()
            .ok_or_else(|| failure("empty certificate chain"))?;
        let mut code = [0u8; 6];
        conn.export_keying_material(&mut code, b"EXPORTER-Oriel-pair-v1", b"")
            .map_err(|_| failure("TLS channel binding unavailable"))?;
        let remote = conn.remote_address();
        let local = conn
            .local_ip()
            .map(|ip| SocketAddr::new(ip, port))
            .or_else(|| {
                // Quinn exposes the packet destination on supported server sockets.
                // For a wildcard client socket, ask the OS which source it routes here.
                let addr = if remote.is_ipv4() {
                    "0.0.0.0:0"
                } else {
                    "[::]:0"
                };
                let socket = UdpSocket::bind(addr).ok()?;
                socket.connect(remote).ok()?;
                let mut address = socket.local_addr().ok()?;
                address.set_port(port);
                Some(address)
            });
        let info = LinkInfo {
            peer_pin: tls::pin(leaf)?,
            comparison_code: code
                .chunks(2)
                .map(hex::encode_upper)
                .collect::<Vec<_>>()
                .join("-"),
            local_address: local.map(format_endpoint).unwrap_or_default(),
            remote_address: format_endpoint(remote),
        };
        let (sender, mut outgoing) = mpsc::channel::<Vec<u8>>(8);
        let writer = conn.clone();
        tokio::spawn(async move {
            while let Some(bytes) = outgoing.recv().await {
                if send.write_all(&bytes).await.is_err() {
                    writer.close(1u8.into(), b"write failed");
                    break;
                }
            }
        });
        Ok(Arc::new(Self {
            conn,
            info,
            send: sender,
            receive: Mutex::new(recv),
        }))
    }
}

#[uniffi::export(async_runtime = "tokio")]
impl Link {
    pub fn info(&self) -> LinkInfo {
        self.info.clone()
    }

    pub fn send(&self, packet: Packet) -> Result<(), CoreError> {
        self.send.try_send(packet.encode()?).map_err(failure)
    }

    pub async fn receive(&self) -> Result<Packet, CoreError> {
        let mut stream = self.receive.lock().await;
        let mut header = [0u8; wire::HEADER];
        stream.read_exact(&mut header).await.map_err(failure)?;
        let (kind, len) = Packet::decode_header(header)?;
        let mut payload = vec![0; len];
        stream.read_exact(&mut payload).await.map_err(failure)?;
        Ok(Packet { kind, payload })
    }

    pub fn close(&self) {
        self.conn.close(0u8.into(), b"closed");
    }
}

impl Drop for Link {
    fn drop(&mut self) {
        self.close();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn old_certificate_cannot_connect_to_a_rekeyed_source() {
        let old = create_identity().unwrap();
        let new = create_identity().unwrap();
        assert_ne!(
            tls::pin(&old.certificate).unwrap(),
            tls::pin(&new.certificate).unwrap()
        );
        let source = listen(new, "[::1]:0".into()).await.unwrap();
        let viewer = listen(create_identity().unwrap(), "[::1]:0".into())
            .await
            .unwrap();
        let address = format!("[::1]:{}", source.port().unwrap());
        assert!(viewer.dial(address, old.certificate).await.is_err());
        source.stop();
        viewer.stop();
    }
}
