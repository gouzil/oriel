//! Lossy single-window video over QUIC datagrams.
//!
//! Control (grants, config, start/stop) stays on the reliable ordered stream in
//! `lib.rs`. Encoded pictures travel as unreliable datagrams so a late or
//! missing packet costs at most one frame instead of stalling the stream. The
//! sender splits each picture into chunks; the receiver reassembles only the
//! newest picture and reports drops instead of waiting.

use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{SystemTime, UNIX_EPOCH};

use quinn::Connection;

pub const HEADER: usize = 32;
pub const MAX_FRAME: usize = 16 * 1024 * 1024;

const MAGIC: [u8; 2] = *b"OV";
const VERSION: u8 = 2;
const FLAG_KEYFRAME: u8 = 1;
const FLAG_PARITY: u8 = 2;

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
    pub recovered: u64,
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
            recovered: self.recovered + other.recovered,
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
    parity: Option<Vec<u8>>,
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
            parity: None,
            sent_micros: sent,
            first_micros: now,
        }
    }

    fn complete(&self) -> bool {
        self.received == self.total
            || (self.parity.is_some() && self.received.saturating_add(1) == self.total)
    }

    fn missing_index(&self) -> Option<usize> {
        self.present.iter().position(|present| !present)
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
        let is_parity = flags & FLAG_PARITY != 0;
        let sequence = u32::from_be_bytes(datagram[4..8].try_into().unwrap()) as u64;
        let index = u16::from_be_bytes(datagram[8..10].try_into().unwrap());
        let total = u16::from_be_bytes(datagram[10..12].try_into().unwrap());
        let frame_len = u32::from_be_bytes(datagram[12..16].try_into().unwrap()) as usize;
        let sent = i64::from_be_bytes(datagram[16..24].try_into().unwrap());
        if total == 0
            || frame_len == 0
            || frame_len > MAX_FRAME
            || (is_parity && index != total)
            || (!is_parity && index >= total)
        {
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
        let payload = &datagram[HEADER..];
        if is_parity {
            if payload.len() != pending.chunk_size {
                self.counters.malformed += 1;
                return None;
            }
            if pending.parity.is_some() {
                pending.duplicates += 1;
                self.counters.duplicates += 1;
                return None;
            }
            pending.parity = Some(payload.to_vec());
        } else {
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
            if payload.len() != expected || offset + expected > frame_len {
                self.counters.malformed += 1;
                return None;
            }
            pending.buffer[offset..offset + expected].copy_from_slice(payload);
            pending.present[index as usize] = true;
            pending.received += 1;
        }
        if !pending.complete() {
            return None;
        }
        let mut done = self.pending.take().unwrap();
        if done.received < done.total {
            let Some(missing) = done.missing_index() else { return None };
            let Some(parity) = done.parity.as_ref() else { return None };
            let offset = done.chunk_size * missing;
            let expected = if missing == done.total as usize - 1 {
                done.frame_len.saturating_sub(offset)
            } else {
                done.chunk_size
            };
            if parity.len() < expected {
                self.counters.malformed += 1;
                return None;
            }
            let mut recovered = parity.clone();
            for (index, present) in done.present.iter().enumerate() {
                if !present {
                    continue;
                }
                let start = done.chunk_size * index;
                let length = if index == done.total as usize - 1 {
                    done.frame_len.saturating_sub(start)
                } else {
                    done.chunk_size
                };
                for (offset, byte) in done.buffer[start..start + length].iter().enumerate() {
                    recovered[offset] ^= *byte;
                }
            }
            done.buffer[offset..offset + expected].copy_from_slice(&recovered[..expected]);
            self.counters.recovered += 1;
        }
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
    fec: bool,
) -> Result<u32, String> {
    let max = conn
        .max_datagram_size()
        .filter(|size| *size > HEADER + 64)
        .ok_or_else(|| "peer does not accept QUIC datagrams".to_string())?;
    let datagrams = picture_datagrams(
        stream,
        frame,
        keyframe,
        sequence,
        sent_micros,
        max,
        fec,
    )?;
    let mut sent = 0;
    for datagram in datagrams {
        match conn.send_datagram(datagram.into()) {
            Ok(()) => sent += 1,
            // A blocked send buffer is a dropped picture, not a stream stall.
            Err(_) => break,
        }
    }
    Ok(sent)
}

fn picture_datagrams(
    stream: u64,
    frame: &[u8],
    keyframe: bool,
    sequence: u64,
    sent_micros: i64,
    datagram_size: usize,
    fec: bool,
) -> Result<Vec<Vec<u8>>, String> {
    if stream == 0 {
        return Err("video needs an active stream".into());
    }
    if frame.is_empty() || frame.len() > MAX_FRAME {
        return Err("picture does not fit the wire limit".into());
    }
    let payload = datagram_size.min(1200).saturating_sub(HEADER);
    if payload == 0 {
        return Err("datagram size leaves no picture payload".into());
    }
    let total = frame.len().div_ceil(payload);
    if total > u16::MAX as usize {
        return Err("too many chunks for one picture".into());
    }
    let chunk_size = frame.len().div_ceil(total);
    let mut parity = vec![0u8; chunk_size];
    let mut datagrams = Vec::with_capacity(total + usize::from(fec));
    for index in 0..total {
        let offset = chunk_size * index;
        let end = (offset + chunk_size).min(frame.len());
        if fec {
            for (position, byte) in frame[offset..end].iter().enumerate() {
                parity[position] ^= *byte;
            }
        }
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
        datagrams.push(datagram);
    }
    if fec {
        let mut datagram = Vec::with_capacity(HEADER + parity.len());
        datagram.extend_from_slice(&MAGIC);
        datagram.push(VERSION);
        datagram.push(if keyframe { FLAG_KEYFRAME | FLAG_PARITY } else { FLAG_PARITY });
        datagram.extend_from_slice(&(sequence as u32).to_be_bytes());
        datagram.extend_from_slice(&(total as u16).to_be_bytes());
        datagram.extend_from_slice(&(total as u16).to_be_bytes());
        datagram.extend_from_slice(&(frame.len() as u32).to_be_bytes());
        datagram.extend_from_slice(&sent_micros.to_be_bytes());
        datagram.extend_from_slice(&stream.to_be_bytes());
        datagram.extend_from_slice(&parity);
        datagrams.push(datagram);
    }
    Ok(datagrams)
}

pub fn stream_id(datagram: &[u8]) -> Option<u64> {
    if datagram.len() < HEADER || datagram[0..2] != MAGIC || datagram[2] != VERSION {
        return None;
    }
    let stream = u64::from_be_bytes(datagram[24..32].try_into().ok()?);
    (stream != 0).then_some(stream)
}

pub struct VideoReader {
    streams: Arc<RwLock<HashSet<u64>>>,
    task: tokio::task::JoinHandle<()>,
    pub counters: Arc<Mutex<VideoCounters>>,
}

impl VideoReader {
    pub fn spawn(
        runtime: &tokio::runtime::Handle,
        conn: Connection,
        sink: Arc<dyn FrameSink>,
    ) -> Self {
        let streams = Arc::new(RwLock::new(HashSet::new()));
        let counters = Arc::new(Mutex::new(VideoCounters::default()));
        let task_streams = streams.clone();
        let task_counters = counters.clone();
        let task = runtime.spawn(async move {
            let mut reassemblers: HashMap<u64, Reassembler> = HashMap::new();
            let mut retired = VideoCounters::default();
            while let Ok(datagram) = conn.read_datagram().await {
                let watched = task_streams
                    .read()
                    .map(|streams| streams.clone())
                    .unwrap_or_default();
                let inactive: Vec<u64> = reassemblers
                    .keys()
                    .copied()
                    .filter(|stream| !watched.contains(stream))
                    .collect();
                for stream in inactive {
                    if let Some(reassembler) = reassemblers.remove(&stream) {
                        retired = retired.merge(reassembler.counters());
                    }
                }
                if let Some(stream) = stream_id(&datagram) {
                    if watched.contains(&stream) {
                        let reassembler = reassemblers.entry(stream).or_insert_with(|| {
                            let mut reassembler = Reassembler::default();
                            reassembler.watch(stream);
                            reassembler
                        });
                        if let Some(frame) = reassembler.push(&datagram, now_micros()) {
                            if watched.contains(&frame.stream) {
                                sink.on_frame(frame);
                            }
                        }
                    }
                }
                let mut total = retired;
                for reassembler in reassemblers.values() {
                    total = total.merge(reassembler.counters());
                }
                if let Ok(mut shared) = task_counters.lock() {
                    *shared = total;
                }
            }
        });
        Self { streams, task, counters }
    }

    pub fn watch(&self, stream: u64) {
        self.set_streams(if stream == 0 { Vec::new() } else { vec![stream] });
    }

    pub fn set_streams(&self, streams: Vec<u64>) {
        let next: HashSet<u64> = streams.into_iter().filter(|stream| *stream != 0).collect();
        if let Ok(mut current) = self.streams.write() {
            *current = next;
        }
    }

    pub fn stop(&self) {
        self.set_streams(Vec::new());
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

    #[test]
    fn parity_recovers_one_missing_chunk() {
        let frame = b"abcdefgh".to_vec();
        let mut parity = datagram(1, 2, 2, 8, true, &[4, 4, 4, 12]);
        parity[3] |= FLAG_PARITY;
        let mut r = Reassembler::default();
        r.watch(1);
        assert!(r.push(&datagram(1, 0, 2, 8, true, b"abcd"), 1).is_none());
        let done = r.push(&parity, 2).unwrap();
        assert_eq!(done.bytes, frame);
        assert_eq!(r.counters().recovered, 1);
    }

    #[test]
    fn parity_cannot_recover_two_missing_chunks() {
        let mut parity = datagram(1, 2, 2, 8, true, &[4, 4, 4, 12]);
        parity[3] |= FLAG_PARITY;
        let mut r = Reassembler::default();
        r.watch(1);
        assert!(r.push(&parity, 1).is_none());
        assert_eq!(r.counters().recovered, 0);
    }

    #[test]
    fn sender_parity_recovers_any_single_missing_chunk() {
        let frame: Vec<u8> = (0..5000).map(|index| (index * 37 % 251) as u8).collect();
        let protected = picture_datagrams(1, &frame, true, 7, 99, 300, true).unwrap();
        let data_count = protected.len() - 1;
        assert!(data_count > 2);
        for missing in 0..data_count {
            let mut reassembler = Reassembler::default();
            reassembler.watch(1);
            let mut done = None;
            for (index, datagram) in protected.iter().enumerate() {
                if index == missing {
                    continue;
                }
                if let Some(received) = reassembler.push(datagram, index as i64 + 1) {
                    done = Some(received);
                }
            }
            let received = done.expect("one missing chunk must be recovered from parity");
            assert_eq!(received.bytes, frame);
            assert_eq!(reassembler.counters().recovered, 1);
        }

        let unprotected = picture_datagrams(1, &frame, true, 8, 99, 300, false).unwrap();
        let mut reassembler = Reassembler::default();
        reassembler.watch(1);
        for (index, datagram) in unprotected.iter().enumerate().skip(1) {
            assert!(reassembler.push(datagram, index as i64 + 1).is_none());
        }
        assert_eq!(reassembler.counters().recovered, 0);
    }

    fn loss_pattern(frame: u64, index: u64, percent: u64) -> bool {
        if percent == 0 {
            return false;
        }
        let mut value = frame
            .wrapping_mul(0x9e37_79b9_7f4a_7c15)
            ^ index.wrapping_mul(0xbf58_476d_1ce4_e5b9);
        value ^= value >> 30;
        value = value.wrapping_mul(0xbf58_476d_1ce4_e5b9);
        value ^= value >> 27;
        value = value.wrapping_mul(0x94d0_49bb_1331_11eb);
        value ^= value >> 31;
        value % 100 < percent
    }

    fn simulated_loss(
        fec: bool,
        percent: u64,
        frames: u64,
    ) -> (u64, u64, u64, u64) {
        let payload: Vec<u8> = (0..6000).map(|index| (index * 29 % 251) as u8).collect();
        let mut reassembler = Reassembler::default();
        reassembler.watch(1);
        let mut delivered = 0;
        let mut expected_delivered = 0;
        let mut expected_recovered = 0;
        for sequence in 1..=frames {
            let datagrams =
                picture_datagrams(1, &payload, false, sequence, sequence as i64, 300, fec)
                    .unwrap();
            let data_count = datagrams.len() - usize::from(fec);
            let dropped_data = (0..data_count)
                .filter(|index| loss_pattern(sequence, *index as u64, percent))
                .count();
            let parity_dropped =
                fec && loss_pattern(sequence, data_count as u64, percent);
            let recovered = fec && dropped_data == 1 && !parity_dropped;
            if dropped_data == 0 || recovered {
                expected_delivered += 1;
            }
            if recovered {
                expected_recovered += 1;
            }
            for (index, datagram) in datagrams.iter().enumerate() {
                if loss_pattern(sequence, index as u64, percent) {
                    continue;
                }
                if reassembler
                    .push(datagram, sequence as i64 * 100 + index as i64)
                    .is_some()
                {
                    delivered += 1;
                }
            }
        }
        (
            delivered,
            expected_delivered,
            reassembler.counters().recovered,
            expected_recovered,
        )
    }

    #[test]
    fn simulated_zero_one_and_five_percent_loss_compare_fec() {
        let frames = 500;
        for percent in [0, 1, 5] {
            let plain = simulated_loss(false, percent, frames);
            assert_eq!(plain.0, plain.1, "plain delivery mismatch at {percent}%");
            assert_eq!(plain.2, 0);
            let protected = simulated_loss(true, percent, frames);
            assert_eq!(
                protected.0, protected.1,
                "FEC delivery mismatch at {percent}%"
            );
            assert_eq!(
                protected.2, protected.3,
                "FEC recovery counter mismatch at {percent}%"
            );
            println!(
                "loss={}% plain={}/{} fec={}/{} recovered={}",
                percent, plain.0, frames, protected.0, frames, protected.2
            );
            if percent == 0 {
                assert_eq!(protected.0, frames);
            } else {
                assert!(
                    protected.0 > plain.0,
                    "FEC must improve delivery under {percent}% datagram loss"
                );
            }
        }
    }

    #[test]
    fn stream_identity_is_parsed_before_reassembly() {
        let packet = scoped_datagram(7, 1, 0, b"x");
        assert_eq!(stream_id(&packet), Some(7));
        assert_eq!(stream_id(&packet[..HEADER - 1]), None);
    }
}
