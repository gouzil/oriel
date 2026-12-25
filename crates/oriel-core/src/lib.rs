mod tls;
mod video;
mod wire;

use std::fmt::Display;
use std::collections::{HashMap, HashSet};
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::sync::Arc;
use std::time::Duration;

use quinn::{Connection, Endpoint, RecvStream, SendStream};
use video::{FrameSink, VideoCounters, VideoReader};
use rustls::pki_types::CertificateDer;
use tokio::sync::{mpsc, Mutex, Semaphore};
use tokio::time::{timeout, timeout_at, Instant};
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
// Start each additional candidate a short step after the previous one, so a
// dead address cannot hold up a reachable sibling while still not flooding
// the network when every candidate is live.
const DIAL_STAGGER: Duration = Duration::from_millis(150);
const DIAL_MAX_STAGGER: Duration = Duration::from_secs(2);

fn is_link_local(ip: &IpAddr) -> bool {
    match ip {
        IpAddr::V4(ip) => ip.is_link_local(),
        IpAddr::V6(ip) => (ip.segments()[0] & 0xffc0) == 0xfe80,
    }
}

async fn dial_address(
    endpoint: &Endpoint,
    config: quinn::ClientConfig,
    addr: SocketAddr,
    port: u16,
    expected: String,
    deadline: Instant,
) -> Result<Arc<Link>, CoreError> {
    let connecting = endpoint
        .connect_with(config, addr, tls::SERVER_NAME)
        .map_err(failure)?;
    let conn = timeout_at(deadline, connecting)
        .await
        .map_err(|_| failure("connection timed out"))?
        .map_err(failure)?;
    let (send, recv) = timeout_at(deadline, conn.open_bi())
        .await
        .map_err(|_| failure("connection timed out"))?
        .map_err(failure)?;
    let link = Link::new(conn, send, recv, port)?;
    if link.info.peer_pin != expected {
        link.close();
        return Err(failure("peer public key changed"));
    }
    Ok(link)
}

#[uniffi::export(async_runtime = "tokio")]
pub async fn listen(identity: DeviceIdentity, address: String) -> Result<Arc<Node>, CoreError> {
    let endpoint = Endpoint::server(tls::server(&identity)?, address.parse().map_err(failure)?)
        .map_err(failure)?;
    let listener = endpoint.clone();
    let (ready, incoming) = mpsc::channel(8);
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
                    // Keep the permit until the link is queued so a busy
                    // accept loop applies backpressure instead of silently
                    // dropping completed handshakes.
                    let _ = ready.send(link).await;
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
        let deadline = Instant::now() + HANDSHAKE_TIMEOUT;
        dial_address(
            &self.endpoint,
            config,
            addr,
            self.port()?,
            expected,
            deadline,
        )
        .await
    }

    /// Races all candidate addresses and returns the first verified session.
    /// Discovery can surface addresses for interfaces that are unreachable
    /// from this peer; starting dials on a short stagger keeps those from
    /// serialising a 5 s handshake timeout per address.
    pub async fn dial_any(
        &self,
        addresses: Vec<String>,
        certificate: Vec<u8>,
    ) -> Result<Arc<Link>, CoreError> {
        let expected = tls::pin(&certificate)?;
        let config = tls::client(&self.identity, &certificate)?;
        let port = self.port()?;
        let mut seen = HashSet::new();
        let mut parsed = Vec::new();
        let mut parse_error = None;
        for text in addresses {
            match text.parse::<SocketAddr>() {
                Ok(addr) if seen.insert(addr) => parsed.push(addr),
                Ok(_) => {}
                Err(error) => parse_error = Some(failure(error)),
            }
        }
        if parsed.is_empty() {
            return Err(parse_error.unwrap_or_else(|| failure("no candidate addresses")));
        }
        // Prefer routable addresses; keep discovery order within each class.
        // IPv4 169.254/16 and IPv6 fe80::/10 are link-local and are often not
        // reachable from the other Mac's interface.
        parsed.sort_by_key(|addr| is_link_local(&addr.ip()));
        let start = Instant::now();
        // Each candidate gets the full handshake budget from its own start;
        // the overall deadline also covers the longest stagger so a late
        // candidate is not cut short by an earlier dead one.
        let overall = start + HANDSHAKE_TIMEOUT + DIAL_MAX_STAGGER;
        let mut attempts = tokio::task::JoinSet::new();
        for (index, addr) in parsed.into_iter().enumerate() {
            let endpoint = self.endpoint.clone();
            let config = config.clone();
            let expected = expected.clone();
            attempts.spawn(async move {
                let delay = DIAL_STAGGER
                    .saturating_mul(index as u32)
                    .min(DIAL_MAX_STAGGER);
                if !delay.is_zero() {
                    tokio::time::sleep(delay).await;
                }
                let deadline = (start + delay + HANDSHAKE_TIMEOUT).min(overall);
                dial_address(&endpoint, config, addr, port, expected, deadline).await
            });
        }
        let mut last_error = None;
        let raced = timeout_at(overall, async {
            while let Some(result) = attempts.join_next().await {
                match result {
                    Ok(Ok(link)) => return Ok(link),
                    Ok(Err(error)) => last_error = Some(error),
                    Err(_) => {}
                }
            }
            Err(last_error
                .take()
                .unwrap_or_else(|| failure("all candidate addresses failed")))
        })
        .await;
        match raced {
            Ok(result) => result,
            Err(_) => Err(failure("connection attempt timed out")),
        }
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
    runtime: tokio::runtime::Handle,
    video_reader: std::sync::Mutex<Option<VideoReader>>,
    send_counters: std::sync::Mutex<VideoCounters>,
    video_sequence: std::sync::Mutex<HashMap<u64, u64>>,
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
        let runtime = tokio::runtime::Handle::current();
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
            runtime,
            video_reader: std::sync::Mutex::new(None),
            send_counters: std::sync::Mutex::new(VideoCounters::default()),
            video_sequence: std::sync::Mutex::new(HashMap::new()),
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

    /// Starts one lossy picture reader for this connection.
    pub fn start_video(&self, sink: Arc<dyn FrameSink>) -> Result<(), CoreError> {
        if self.conn.max_datagram_size().is_none() {
            return Err(failure("peer does not accept QUIC datagrams"));
        }
        let mut slot = self.video_reader.lock().map_err(failure)?;
        if slot.is_some() {
            return Err(failure("picture reader already started"));
        }
        *slot = Some(VideoReader::spawn(&self.runtime, self.conn.clone(), sink));
        Ok(())
    }

    /// Selects one stream before reassembly; 0 drops all pictures.
    pub fn watch_video(&self, stream: u64) -> Result<(), CoreError> {
        let slot = self.video_reader.lock().map_err(failure)?;
        let reader = slot.as_ref().ok_or_else(|| failure("picture reader not started"))?;
        reader.watch(stream);
        Ok(())
    }

    /// Selects all streams that should be reassembled concurrently; 0 clears.
    pub fn set_video_streams(&self, streams: Vec<u64>) -> Result<(), CoreError> {
        let slot = self.video_reader.lock().map_err(failure)?;
        let reader = slot.as_ref().ok_or_else(|| failure("picture reader not started"))?;
        reader.set_streams(streams);
        Ok(())
    }

    pub fn stop_video(&self) {
        if let Ok(mut slot) = self.video_reader.lock() {
            if let Some(reader) = slot.take() {
                reader.stop();
            }
        }
    }

    /// Copies one encoded picture into QUIC datagrams. `sent_micros` is the
    /// sender's wall clock at the FFI boundary, used for end-to-end traces.
    pub fn send_frame(
        &self,
        stream: u64,
        frame: Vec<u8>,
        keyframe: bool,
        sent_micros: i64,
    ) -> Result<u32, CoreError> {
        self.send_frame_inner(stream, frame, keyframe, sent_micros, false)
    }

    pub fn send_frame_with_fec(
        &self,
        stream: u64,
        frame: Vec<u8>,
        keyframe: bool,
        sent_micros: i64,
        fec: bool,
    ) -> Result<u32, CoreError> {
        self.send_frame_inner(stream, frame, keyframe, sent_micros, fec)
    }

    fn send_frame_inner(
        &self,
        stream: u64,
        frame: Vec<u8>,
        keyframe: bool,
        sent_micros: i64,
        fec: bool,
    ) -> Result<u32, CoreError> {
        let sequence = {
            let mut sequences = self.video_sequence.lock().map_err(failure)?;
            let entry = sequences.entry(stream).or_insert(0);
            let sequence = *entry;
            *entry += 1;
            sequence
        };
        match video::send_picture(
            &self.conn,
            stream,
            &frame,
            keyframe,
            sequence,
            sent_micros,
            fec,
        ) {
            Ok(chunks) => {
                if let Ok(mut counters) = self.send_counters.lock() {
                    counters.sent_frames += 1;
                    counters.sent_datagrams += chunks as u64;
                    if chunks == 0 {
                        counters.send_failures += 1;
                    }
                }
                Ok(chunks)
            }
            Err(message) => {
                if let Ok(mut counters) = self.send_counters.lock() {
                    counters.send_failures += 1;
                }
                Err(failure(message))
            }
        }
    }

    pub fn video_counters(&self) -> VideoCounters {
        let sent = self
            .send_counters
            .lock()
            .map(|counters| *counters)
            .unwrap_or_default();
        let received = self
            .video_reader
            .lock()
            .ok()
            .and_then(|slot| {
                slot.as_ref()
                    .and_then(|reader| reader.counters.lock().ok().map(|counters| *counters))
            })
            .unwrap_or_default();
        received.merge(sent)
    }

    pub fn close(&self) {
        self.stop_video();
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

    struct ChannelSink(mpsc::UnboundedSender<video::ReceivedFrame>);

    impl FrameSink for ChannelSink {
        fn on_frame(&self, frame: video::ReceivedFrame) {
            let _ = self.0.send(frame);
        }
    }

    #[test]
    fn link_local_addresses_are_deprioritized() {
        assert!(is_link_local(&"169.254.1.1".parse().unwrap()));
        assert!(is_link_local(&"fe80::1".parse().unwrap()));
        assert!(!is_link_local(&"192.168.1.1".parse().unwrap()));
        assert!(!is_link_local(&"fd00::1".parse().unwrap()));
    }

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

    #[tokio::test]
    async fn dial_any_starts_later_candidates_without_waiting_for_dead_ones() {
        let source_identity = create_identity().unwrap();
        let certificate = source_identity.certificate.clone();
        let source = listen(source_identity, "[::1]:0".into()).await.unwrap();
        let viewer = listen(create_identity().unwrap(), "[::1]:0".into())
            .await
            .unwrap();
        let accepted = tokio::spawn({
            let source = source.clone();
            async move { source.accept().await.unwrap() }
        });
        let reachable = format!("[::1]:{}", source.port().unwrap());
        // A black-holed address and a link-local address on the loopback scope
        // would each take the full handshake timeout if dialed serially.
        let candidates = vec![
            "192.0.2.1:9".to_string(),
            "[fe80::1%1]:9".to_string(),
            reachable.clone(),
            reachable,
        ];
        let started = std::time::Instant::now();
        let link = viewer.dial_any(candidates, certificate).await.unwrap();
        assert!(
            started.elapsed() < Duration::from_secs(2),
            "dial_any waited for dead candidates: {:?}",
            started.elapsed()
        );
        // The listener only hands out a Link after the first stream data
        // arrives, so write before awaiting accept.
        link.send(Packet {
            kind: 1,
            payload: b"hello".to_vec(),
        })
        .unwrap();
        let source_link = accepted.await.unwrap();
        let packet = timeout(Duration::from_secs(2), source_link.receive())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(packet.payload, b"hello");
        link.close();
        source_link.close();
        source.stop();
        viewer.stop();
    }

    #[tokio::test]
    async fn concurrent_streams_and_fec_share_one_picture_reader() {
        let source_identity = create_identity().unwrap();
        let certificate = source_identity.certificate.clone();
        let source = listen(source_identity, "[::1]:0".into()).await.unwrap();
        let viewer = listen(create_identity().unwrap(), "[::1]:0".into())
            .await
            .unwrap();
        let address = format!("[::1]:{}", source.port().unwrap());
        let accepted = tokio::spawn({
            let source = source.clone();
            async move { source.accept().await.unwrap() }
        });
        let viewer_link = viewer.dial(address, certificate).await.unwrap();
        viewer_link
            .send(Packet {
                kind: 1,
                payload: Vec::new(),
            })
            .unwrap();
        let source_link = accepted.await.unwrap();
        let (sender, mut received) = mpsc::unbounded_channel();
        viewer_link
            .start_video(Arc::new(ChannelSink(sender)))
            .unwrap();
        viewer_link.set_video_streams(vec![1, 2, 3]).unwrap();
        assert_eq!(
            source_link
                .send_frame(1, b"first".to_vec(), true, 1)
                .unwrap(),
            1
        );
        assert_eq!(
            source_link
                .send_frame(2, b"second".to_vec(), true, 2)
                .unwrap(),
            1
        );
        assert_eq!(
            source_link
                .send_frame_with_fec(3, b"protected".to_vec(), true, 3, true)
                .unwrap(),
            2
        );
        let mut pictures = HashMap::new();
        timeout(Duration::from_secs(2), async {
            while pictures.len() < 3 {
                if let Some(frame) = received.recv().await {
                    pictures.insert(frame.stream, frame.bytes);
                }
            }
        })
        .await
        .unwrap();
        assert_eq!(pictures[&1], b"first");
        assert_eq!(pictures[&2], b"second");
        assert_eq!(pictures[&3], b"protected");
        source_link.close();
        viewer_link.close();
        source.stop();
        viewer.stop();
    }
}
