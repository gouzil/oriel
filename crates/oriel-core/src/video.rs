//! Lossy single-window video over QUIC datagrams.
//!
//! Control (grants, config, start/stop) stays on the reliable ordered stream in
//! `lib.rs`. Encoded pictures travel as unreliable datagrams so a late or
//! missing packet costs at most one frame instead of stalling the stream. The
//! sender splits each picture into chunks; the receiver reassembles only the
//! newest picture and reports drops instead of waiting.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use quinn::Connection;

pub const HEADER: usize = 32;
pub const MAX_FRAME: usize = 16 * 1024 * 1024;

const MAGIC: [u8; 2] = *b"OV";
const VERSION: u8 = 2;
const FLAG_KEYFRAME: u8 = 1;

/// A reassembled picture handed to the platform decoder.
#[derive(Clone, uniffi::Record)]
pub struct ReceivedFrame {
    pub stream: u64,
    pub sequence: u64,
    pub keyframe: bool,
    pub bytes: Vec<u8>,
    /// Wall-clock microseconds stamped by the sender just before the FFI call.
    pub sent_micros: i64,
    /// Wall-clock microseconds when this picture's first chunk arrived.
    pub first_chunk_micros: i64,
    /// Wall-clock microseconds when the last chunk completed the picture.
    pub assembled_micros: i64,
    pub chunks: u32,
    pub duplicates: u32,
    /// Pictures (or gaps) discarded before this one because they never completed.
    pub missing_before: u32,
}

/// Implemented by the app. Called on the Rust datagram reader task, never on
/// the main thread; the implementation must be thread safe and return quickly.
#[uniffi::export(with_foreign)]
pub trait FrameSink: Send + Sync {
    fn on_frame(&self, frame: ReceivedFrame);
}

#[derive(Clone, Copy, Default, uniffi::Record)]
pub struct VideoCounters {
    pub datagrams: u64,
    pub frames: u64,
    pub incomplete: u64,
    pub missing: u64,
    pub duplicates: u64,
    pub bytes: u64,
    pub malformed: u64,
    pub sent_frames: u64,
    pub sent_datagrams: u64,
    pub send_failures: u64,
}

impl VideoCounters {
    pub fn merge(self, other: Self) -> Self {
        Self {
            datagrams: self.datagrams + other.datagrams,
            frames: self.frames + other.frames,
            incomplete: self.incomplete + other.incomplete,
            missing: self.missing + other.missing,
            duplicates: self.duplicates + other.duplicates,
            bytes: self.bytes + other.bytes,
            malformed: self.malformed + other.malformed,
            sent_frames: self.sent_frames + other.sent_frames,
            sent_datagrams: self.sent_datagrams + other.sent_datagrams,
            send_failures: self.send_failures + other.send_failures,
        }
    }
}

pub fn now_micros() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_micros() as i64)
        .unwrap_or(0)
}

struct Pending {
    sequence: u64,
    keyframe: bool,
    frame_len: usize,
    chunk_size: usize,
    total: u16,
    buffer: Vec<u8>,
    present: Vec<bool>,
    received: u16,
    duplicates: u32,
    sent_micros: i64,
    first_micros: i64,
}

impl Pending {
    fn new(sequence: u64, keyframe: bool, frame_len: usize, total: u16, sent: i64, now: i64) -> Self {
        let chunk_size = frame_len.div_ceil(total as usize);
        Self {
            sequence,
            keyframe,
            frame_len,
            chunk_size,
            total,
            buffer: vec![0; frame_len],
            present: vec![false; total as usize],
            received: 0,
            duplicates: 0,
            sent_micros: sent,
            first_micros: now,
        }
    }

    fn complete(&self) -> bool {
        self.received == self.total
    }
}

#[derive(Default)]
pub struct Reassembler {
    stream: u64,
    pending: Option<Pending>,
    last_sequence: Option<u64>,
    counters: VideoCounters,
}

impl Reassembler {
    pub fn watch(&mut self, stream: u64) {
        if self.stream != stream {
            self.stream = stream;
            self.pending = None;
            self.last_sequence = None;
        }
    }

    /// Feeds one datagram. Returns a picture only when every chunk arrived.
    pub fn push(&mut self, datagram: &[u8], now: i64) -> Option<ReceivedFrame> {
        self.counters.datagrams += 1;
        if datagram.len() < HEADER || datagram[0..2] != MAGIC || datagram[2] != VERSION {
            self.counters.malformed += 1;
            return None;
        }
        let stream = u64::from_be_bytes(datagram[24..32].try_into().unwrap());
        if stream == 0 || stream != self.stream {
            return None;
        }
        let flags = datagram[3];
        let sequence = u32::from_be_bytes(datagram[4..8].try_into().unwrap()) as u64;
        let index = u16::from_be_bytes(datagram[8..10].try_into().unwrap());
        let total = u16::from_be_bytes(datagram[10..12].try_into().unwrap());
        let frame_len = u32::from_be_bytes(datagram[12..16].try_into().unwrap()) as usize;
        let sent = i64::from_be_bytes(datagram[16..24].try_into().unwrap());
        if total == 0 || index >= total || frame_len == 0 || frame_len > MAX_FRAME {
            self.counters.malformed += 1;
            return None;
        }
        if let Some(pending) = &self.pending {
            if sequence < pending.sequence {
                self.counters.incomplete += 1; // stale picture, already superseded
                return None;
            }
            if sequence != pending.sequence {
                if !pending.complete() {
                    self.counters.incomplete += 1;
                }
                self.pending = None;
            }
        }
        if self.pending.is_none() {
            if let Some(previous) = self.last_sequence {
                if sequence <= previous {
                    self.counters.incomplete += 1; // stale chunk of a finished picture
                    return None;
                }
                self.counters.missing += sequence - previous - 1;
            }
            self.last_sequence = Some(sequence);
            self.pending = Some(Pending::new(sequence, flags & FLAG_KEYFRAME != 0, frame_len, total, sent, now));
        }
        let pending = self.pending.as_mut().unwrap();
        if total != pending.total || frame_len != pending.frame_len
            || sent != pending.sent_micros || (flags & FLAG_KEYFRAME != 0) != pending.keyframe
        {
            self.counters.malformed += 1;
            return None;
        }
        if pending.present[index as usize] {
            pending.duplicates += 1;
            self.counters.duplicates += 1;
            return None;
        }
        let offset = pending.chunk_size * index as usize;
        let expected = if index == total - 1 {
            frame_len.saturating_sub(offset)
        } else {
            pending.chunk_size
        };
        let payload = &datagram[HEADER..];
        if payload.len() != expected || offset + expected > frame_len {
            self.counters.malformed += 1;
            return None;
        }
        pending.buffer[offset..offset + expected].copy_from_slice(payload);
        pending.present[index as usize] = true;
        pending.received += 1;
        if !pending.complete() {
            return None;
        }
        let done = self.pending.take().unwrap();
        self.counters.frames += 1;
        self.counters.bytes += done.frame_len as u64;
        Some(ReceivedFrame {
            stream,
            sequence: done.sequence,
            keyframe: done.keyframe,
            bytes: done.buffer,
            sent_micros: done.sent_micros,
            first_chunk_micros: done.first_micros,
            assembled_micros: now,
            chunks: done.total as u32,
            duplicates: done.duplicates,
            missing_before: 0,
        })
    }

    pub fn counters(&self) -> VideoCounters {
        self.counters
    }
}

/// Splits a picture into datagrams. Returns how many were handed to QUIC.
pub fn send_picture(
    conn: &Connection,
    stream: u64,
    frame: &[u8],
    keyframe: bool,
    sequence: u64,
    sent_micros: i64,
) -> Result<u32, String> {
    if stream == 0 {
        return Err("video needs an active stream".into());
    }
    if frame.is_empty() || frame.len() > MAX_FRAME {
        return Err("picture does not fit the wire limit".into());
    }
    let max = conn
        .max_datagram_size()
        .filter(|size| *size > HEADER + 64)
        .ok_or_else(|| "peer does not accept QUIC datagrams".to_string())?;
    let payload = max.min(1200).saturating_sub(HEADER);
    let total = frame.len().div_ceil(payload);
    if total > u16::MAX as usize {
        return Err("too many chunks for one picture".into());
    }
    let chunk_size = frame.len().div_ceil(total);
    let mut sent = 0;
    for index in 0..total {
        let offset = chunk_size * index;
        let end = (offset + chunk_size).min(frame.len());
        let mut datagram = Vec::with_capacity(HEADER + end - offset);
        datagram.extend_from_slice(&MAGIC);
        datagram.push(VERSION);
        datagram.push(if keyframe { FLAG_KEYFRAME } else { 0 });
        datagram.extend_from_slice(&(sequence as u32).to_be_bytes());
        datagram.extend_from_slice(&(index as u16).to_be_bytes());
        datagram.extend_from_slice(&(total as u16).to_be_bytes());
        datagram.extend_from_slice(&(frame.len() as u32).to_be_bytes());
        datagram.extend_from_slice(&sent_micros.to_be_bytes());
        datagram.extend_from_slice(&stream.to_be_bytes());
        datagram.extend_from_slice(&frame[offset..end]);
        match conn.send_datagram(datagram.into()) {
            Ok(()) => sent += 1,
            // A blocked send buffer is a dropped picture, not a stream stall.
            Err(_) => break,
        }
    }
    Ok(sent)
}

pub struct VideoReader {
    stream: Arc<AtomicU64>,
    task: tokio::task::JoinHandle<()>,
    pub counters: Arc<Mutex<VideoCounters>>,
}

impl VideoReader {
    pub fn spawn(
        runtime: &tokio::runtime::Handle,
        conn: Connection,
        sink: Arc<dyn FrameSink>,
    ) -> Self {
        let stream = Arc::new(AtomicU64::new(0));
        let counters = Arc::new(Mutex::new(VideoCounters::default()));
        let task_stream = stream.clone();
        let task_counters = counters.clone();
        let task = runtime.spawn(async move {
            let mut reassembler = Reassembler::default();
            while let Ok(datagram) = conn.read_datagram().await {
                reassembler.watch(task_stream.load(Ordering::Acquire));
                if let Some(frame) = reassembler.push(&datagram, now_micros()) {
                    if frame.stream == task_stream.load(Ordering::Acquire) {
                        sink.on_frame(frame);
                    }
                }
                if let Ok(mut shared) = task_counters.lock() {
                    *shared = reassembler.counters();
                }
            }
        });
        Self { stream, task, counters }
    }

    pub fn watch(&self, stream: u64) {
        self.stream.store(stream, Ordering::Release);
    }

    pub fn stop(&self) {
        self.watch(0);
        self.task.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn datagram(seq: u32, index: u16, total: u16, len: usize, keyframe: bool, body: &[u8]) -> Vec<u8> {
        let mut out = Vec::new();
        out.extend_from_slice(&MAGIC);
        out.push(VERSION);
        out.push(if keyframe { FLAG_KEYFRAME } else { 0 });
        out.extend_from_slice(&seq.to_be_bytes());
        out.extend_from_slice(&index.to_be_bytes());
        out.extend_from_slice(&total.to_be_bytes());
        out.extend_from_slice(&(len as u32).to_be_bytes());
        out.extend_from_slice(&7i64.to_be_bytes());
        out.extend_from_slice(&1u64.to_be_bytes());
        out.extend_from_slice(body);
        out
    }

    fn scoped_datagram(stream: u64, sequence: u32, index: u16, body: &[u8]) -> Vec<u8> {
        let mut out = datagram(sequence, index, 2, 8, true, body);
        out[24..32].copy_from_slice(&stream.to_be_bytes());
        out
    }

    #[test]
    fn awaiting_new_window_never_mixes_previous_fragments() {
        let mut r = Reassembler::default();
        r.watch(1);
        assert!(r.push(&scoped_datagram(1, 1, 0, b"AAAA"), 1).is_none());
        assert_eq!(
            r.push(&scoped_datagram(1, 1, 1, b"AAAA"), 2).map(|f| f.bytes),
            Some(b"AAAAAAAA".to_vec()),
            "a scoped window must first reconstruct its own complete picture"
        );
        assert!(r.push(&scoped_datagram(1, 2, 0, b"old!"), 3).is_none());
        r.watch(2);
        assert!(r.push(&scoped_datagram(2, 1, 0, b"BBBB"), 4).is_none());
        assert!(r.push(&scoped_datagram(1, 2, 1, b"old!"), 5).is_none());
        let frame = r.push(&scoped_datagram(2, 1, 1, b"BBBB"), 6).unwrap();
        assert_eq!(frame.stream, 2);
        assert_eq!(frame.bytes, b"BBBBBBBB");
        r.watch(0);
        assert!(r.push(&scoped_datagram(2, 2, 0, b"BBBB"), 7).is_none());
        assert!(r.push(&scoped_datagram(2, 2, 1, b"BBBB"), 8).is_none());
    }

    #[test]
    fn reassembles_in_order_and_out_of_order() {
        let frame = vec![9u8; 100];
        let chunk = frame.len().div_ceil(2);
        let mut r = Reassembler::default();
        r.watch(1);
        assert!(r.push(&datagram(1, 1, 2, 100, true, &frame[chunk..]), 10).is_none());
        let done = r.push(&datagram(1, 0, 2, 100, true, &frame[..chunk]), 11).unwrap();
        assert_eq!(done.bytes, frame);
        assert!(done.keyframe);
        assert_eq!(done.chunks, 2);
        assert_eq!(done.first_chunk_micros, 10);
        assert_eq!(r.counters().frames, 1);
    }

    #[test]
    fn a_new_picture_discards_an_incomplete_one() {
        let mut r = Reassembler::default();
        r.watch(1);
        r.push(&datagram(1, 0, 3, 90, true, &[1; 30]), 1);
        assert!(r.push(&datagram(2, 0, 1, 10, false, &[2; 10]), 2).is_some());
        assert_eq!(r.counters().incomplete, 1);
        assert_eq!(r.counters().missing, 0);
    }

    #[test]
    fn gaps_are_counted_as_missing_pictures() {
        let mut r = Reassembler::default();
        r.watch(1);
        assert!(r.push(&datagram(5, 0, 1, 4, false, &[1; 4]), 1).is_some());
        assert!(r.push(&datagram(8, 0, 1, 4, false, &[2; 4]), 2).is_some());
        assert_eq!(r.counters().missing, 2);
    }

    #[test]
    fn duplicates_and_bad_lengths_are_rejected() {
        let mut r = Reassembler::default();
        r.watch(1);
        r.push(&datagram(1, 0, 2, 8, false, &[1; 4]), 1);
        r.push(&datagram(1, 0, 2, 8, false, &[1; 4]), 2);
        assert_eq!(r.counters().duplicates, 1);
        assert!(r.push(&datagram(1, 1, 2, 8, false, &[1; 3]), 3).is_none());
        assert_eq!(r.counters().malformed, 1);
    }
}
