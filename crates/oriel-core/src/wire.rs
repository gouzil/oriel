use crate::{failure, CoreError};

pub const MAX_PAYLOAD: usize = 256 * 1024;
pub const HEADER: usize = 12;

#[derive(uniffi::Record)]
pub struct Packet {
    pub kind: u8,
    pub payload: Vec<u8>,
}

impl Packet {
    pub fn encode(self) -> Result<Vec<u8>, CoreError> {
        if self.payload.len() > MAX_PAYLOAD {
            return Err(failure("oversized control message"));
        }
        let mut bytes = Vec::with_capacity(HEADER + self.payload.len());
        bytes.extend_from_slice(&[b'O', b'R', 1, self.kind, 0, 0, 0, 0]);
        bytes.extend_from_slice(&(self.payload.len() as u32).to_be_bytes());
        bytes.extend(self.payload);
        Ok(bytes)
    }

    pub fn decode_header(header: [u8; HEADER]) -> Result<(u8, usize), CoreError> {
        if &header[..2] != b"OR" || (matches!(header[3], 1 | 2) && header[2] != 1) {
            return Err(failure("incompatible Oriel control protocol"));
        }
        let len = u32::from_be_bytes(header[8..].try_into().unwrap()) as usize;
        if len > MAX_PAYLOAD {
            return Err(failure("oversized control message"));
        }
        Ok((header[3], len))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn control_header_and_extension_bits() {
        let bytes = Packet {
            kind: 1,
            payload: vec![42],
        }
        .encode()
        .unwrap();
        assert_eq!(bytes, [79, 82, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 42]);
        let mut h: [u8; HEADER] = bytes[..HEADER].try_into().unwrap();
        h[4] = 0xff;
        h[3] = 0xee;
        assert_eq!(Packet::decode_header(h).unwrap(), (0xee, 1));
        h[8] = 1;
        assert!(Packet::decode_header(h).is_err());
    }
}
