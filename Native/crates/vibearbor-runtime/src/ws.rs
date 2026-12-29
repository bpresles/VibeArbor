//! Pure-Rust RFC 6455 WebSocket handshake, M0 `/hmr` smoke handler, and
//! `/__vibearbor_hmr` multi-client broadcast hub.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{Shutdown, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Mutex, OnceLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const MAX_FRAME_PAYLOAD: usize = 1024 * 1024; // 1 MiB safety cap
const MAX_CONTROL_PAYLOAD: usize = 125;

#[derive(Debug)]
enum HubMsg {
    Text(String),
    Pong(Vec<u8>),
    Close(Vec<u8>),
    Shutdown,
}

struct HubClient {
    port: u16,
    tx: mpsc::Sender<HubMsg>,
}

static HMR_HUB: OnceLock<Mutex<HashMap<u64, HubClient>>> = OnceLock::new();
static NEXT_CLIENT_ID: AtomicU64 = AtomicU64::new(1);

fn hmr_hub() -> &'static Mutex<HashMap<u64, HubClient>> {
    HMR_HUB.get_or_init(|| Mutex::new(HashMap::new()))
}

struct HubClientGuard {
    id: u64,
}

impl Drop for HubClientGuard {
    fn drop(&mut self) {
        let mut hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
        hub.remove(&self.id);
    }
}

/// Broadcasts a JSON text payload to every currently connected `/__vibearbor_hmr` client.
/// Disconnected clients are pruned automatically. Returns the number of clients reached.
pub fn hmr_broadcast(json_payload: &str) -> usize {
    let mut hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
    let mut dead_ids = Vec::new();
    let mut delivered = 0usize;

    for (&id, client) in hub.iter() {
        if client.tx.send(HubMsg::Text(json_payload.to_owned())).is_ok() {
            delivered += 1;
        } else {
            dead_ids.push(id);
        }
    }

    for id in dead_ids {
        hub.remove(&id);
    }

    delivered
}

/// Broadcasts a JSON text payload only to `/__vibearbor_hmr` clients connected on `port`.
/// Disconnected clients on `port` are pruned automatically. Returns the number of clients reached.
pub fn hmr_broadcast_on_port(port: u16, json_payload: &str) -> usize {
    let mut hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
    let mut dead_ids = Vec::new();
    let mut delivered = 0usize;

    for (&id, client) in hub.iter() {
        if client.port != port {
            continue;
        }
        if client.tx.send(HubMsg::Text(json_payload.to_owned())).is_ok() {
            delivered += 1;
        } else {
            dead_ids.push(id);
        }
    }

    for id in dead_ids {
        hub.remove(&id);
    }

    delivered
}

/// Returns the number of active `/__vibearbor_hmr` WebSocket clients across all ports.
pub fn hmr_client_count() -> u32 {
    let hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
    u32::try_from(hub.len()).unwrap_or(u32::MAX)
}

/// Returns the number of active `/__vibearbor_hmr` WebSocket clients connected on `port`.
pub fn hmr_client_count_on_port(port: u16) -> u32 {
    let hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
    let count = hub.values().filter(|client| client.port == port).count();
    u32::try_from(count).unwrap_or(u32::MAX)
}

/// Computes the SHA-1 digest of `data` in pure Rust (RFC 3174).
pub fn sha1(data: &[u8]) -> [u8; 20] {
    let mut h0: u32 = 0x6745_2301;
    let mut h1: u32 = 0xEFCD_AB89;
    let mut h2: u32 = 0x98BA_DCFE;
    let mut h3: u32 = 0x1032_5476;
    let mut h4: u32 = 0xC3D2_E1F0;

    let bit_len = (data.len() as u64).wrapping_mul(8);
    let mut padded = Vec::with_capacity(data.len() + 72);
    padded.extend_from_slice(data);
    padded.push(0x80);
    while (padded.len() % 64) != 56 {
        padded.push(0x00);
    }
    padded.extend_from_slice(&bit_len.to_be_bytes());

    for chunk in padded.chunks_exact(64) {
        let mut w = [0u32; 80];
        for (i, word) in chunk.chunks_exact(4).enumerate() {
            w[i] = u32::from_be_bytes([word[0], word[1], word[2], word[3]]);
        }
        for i in 16..80 {
            w[i] = (w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]).rotate_left(1);
        }

        let (mut a, mut b, mut c, mut d, mut e) = (h0, h1, h2, h3, h4);
        for (i, &wi) in w.iter().enumerate() {
            let (f, k) = match i {
                0..=19 => ((b & c) | ((!b) & d), 0x5A82_7999),
                20..=39 => (b ^ c ^ d, 0x6ED9_EBA1),
                40..=59 => ((b & c) | (b & d) | (c & d), 0x8F1B_BCDC),
                _ => (b ^ c ^ d, 0xCA62_C1D6),
            };
            let temp = a
                .rotate_left(5)
                .wrapping_add(f)
                .wrapping_add(e)
                .wrapping_add(k)
                .wrapping_add(wi);
            e = d;
            d = c;
            c = b.rotate_left(30);
            b = a;
            a = temp;
        }

        h0 = h0.wrapping_add(a);
        h1 = h1.wrapping_add(b);
        h2 = h2.wrapping_add(c);
        h3 = h3.wrapping_add(d);
        h4 = h4.wrapping_add(e);
    }

    let mut out = [0u8; 20];
    out[0..4].copy_from_slice(&h0.to_be_bytes());
    out[4..8].copy_from_slice(&h1.to_be_bytes());
    out[8..12].copy_from_slice(&h2.to_be_bytes());
    out[12..16].copy_from_slice(&h3.to_be_bytes());
    out[16..20].copy_from_slice(&h4.to_be_bytes());
    out
}

/// Encodes `input` bytes using standard RFC 4648 Base64 with `=` padding.
pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(input.len().div_ceil(3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = if chunk.len() > 1 { chunk[1] as u32 } else { 0 };
        let b2 = if chunk.len() > 2 { chunk[2] as u32 } else { 0 };
        let triple = (b0 << 16) | (b1 << 8) | b2;

        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        out.push(if chunk.len() > 1 {
            TABLE[((triple >> 6) & 0x3F) as usize] as char
        } else {
            '='
        });
        out.push(if chunk.len() > 2 {
            TABLE[(triple & 0x3F) as usize] as char
        } else {
            '='
        });
    }
    out
}

/// Decodes standard RFC 4648 Base64 (ignoring ASCII whitespace).
pub fn base64_decode(input: &str) -> Result<Vec<u8>, &'static str> {
    fn val(b: u8) -> Option<u8> {
        match b {
            b'A'..=b'Z' => Some(b - b'A'),
            b'a'..=b'z' => Some(b - b'a' + 26),
            b'0'..=b'9' => Some(b - b'0' + 52),
            b'+' => Some(62),
            b'/' => Some(63),
            _ => None,
        }
    }

    let cleaned: Vec<u8> = input
        .bytes()
        .filter(|b| !b.is_ascii_whitespace())
        .collect();
    if cleaned.is_empty() {
        return Ok(Vec::new());
    }
    if cleaned.len() % 4 != 0 {
        return Err("invalid base64 length");
    }

    let mut out = Vec::with_capacity((cleaned.len() / 4) * 3);
    for (idx, chunk) in cleaned.chunks_exact(4).enumerate() {
        let is_last = idx + 1 == cleaned.len() / 4;
        let a = val(chunk[0]).ok_or("invalid base64 character")?;
        let b = val(chunk[1]).ok_or("invalid base64 character")?;

        match (chunk[2], chunk[3]) {
            (b'=', b'=') => {
                if !is_last {
                    return Err("unexpected base64 padding");
                }
                out.push((a << 2) | (b >> 4));
            }
            (c_byte, b'=') => {
                if !is_last {
                    return Err("unexpected base64 padding");
                }
                let c = val(c_byte).ok_or("invalid base64 character")?;
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
            }
            (b'=', _) => return Err("malformed base64 padding"),
            (c_byte, d_byte) => {
                let c = val(c_byte).ok_or("invalid base64 character")?;
                let d = val(d_byte).ok_or("invalid base64 character")?;
                out.push((a << 2) | (b >> 4));
                out.push((b << 4) | (c >> 2));
                out.push((c << 6) | d);
            }
        }
    }

    Ok(out)
}

/// Computes the `Sec-WebSocket-Accept` response header value for a client key.
pub fn compute_accept_key(client_key: &str) -> String {
    let mut combined = String::with_capacity(client_key.trim().len() + WS_GUID.len());
    combined.push_str(client_key.trim());
    combined.push_str(WS_GUID);
    base64_encode(&sha1(combined.as_bytes()))
}

#[derive(Debug, PartialEq, Eq)]
pub struct WsFrame {
    pub fin: bool,
    pub opcode: u8,
    pub payload: Vec<u8>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ReadFrameError {
    Stopped,
    Eof,
    Protocol(u16),
    Io,
}

/// Encodes an unmasked server-to-client WebSocket frame (RFC 6455 Section 5.2).
pub fn encode_frame(opcode: u8, payload: &[u8]) -> Vec<u8> {
    let mut buf = Vec::with_capacity(payload.len() + 10);
    buf.push(0x80 | (opcode & 0x0F));
    let len = payload.len();
    if len < 126 {
        buf.push(len as u8);
    } else if len <= u16::MAX as usize {
        buf.push(126);
        buf.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        buf.push(127);
        buf.extend_from_slice(&(len as u64).to_be_bytes());
    }
    buf.extend_from_slice(payload);
    buf
}

fn read_exact_stoppable<R: Read>(
    reader: &mut R,
    buf: &mut [u8],
    stop_flag: &AtomicBool,
) -> Result<(), ReadFrameError> {
    let mut offset = 0;
    while offset < buf.len() {
        if stop_flag.load(Ordering::Acquire) {
            return Err(ReadFrameError::Stopped);
        }
        match reader.read(&mut buf[offset..]) {
            Ok(0) => return Err(ReadFrameError::Eof),
            Ok(n) => offset += n,
            Err(err)
                if err.kind() == io::ErrorKind::WouldBlock
                    || err.kind() == io::ErrorKind::TimedOut
                    || err.kind() == io::ErrorKind::Interrupted =>
            {
                // Retry on timeout or EINTR while re-checking `stop_flag`.
                continue;
            }
            Err(_) => return Err(ReadFrameError::Io),
        }
    }
    Ok(())
}

/// Reads and strictly validates a single RFC 6455 frame.
pub fn read_frame<R: Read>(
    reader: &mut R,
    stop_flag: &AtomicBool,
    require_mask: bool,
) -> Result<WsFrame, ReadFrameError> {
    let mut header = [0u8; 2];
    read_exact_stoppable(reader, &mut header, stop_flag)?;

    let fin = (header[0] & 0x80) != 0;
    let rsv = header[0] & 0x70;
    let opcode = header[0] & 0x0F;
    let masked = (header[1] & 0x80) != 0;
    let len_code = header[1] & 0x7F;

    if rsv != 0 {
        return Err(ReadFrameError::Protocol(1002));
    }
    if require_mask && !masked {
        return Err(ReadFrameError::Protocol(1002));
    }

    let is_control = opcode >= 0x8;
    if is_control && !fin {
        return Err(ReadFrameError::Protocol(1002));
    }
    if is_control && len_code > MAX_CONTROL_PAYLOAD as u8 {
        return Err(ReadFrameError::Protocol(1002));
    }

    let payload_len: usize = match len_code {
        0..=125 => len_code as usize,
        126 => {
            let mut ext = [0u8; 2];
            read_exact_stoppable(reader, &mut ext, stop_flag)?;
            u16::from_be_bytes(ext) as usize
        }
        127 => {
            let mut ext = [0u8; 8];
            read_exact_stoppable(reader, &mut ext, stop_flag)?;
            usize::try_from(u64::from_be_bytes(ext)).map_err(|_| ReadFrameError::Protocol(1009))?
        }
        _ => unreachable!(),
    };

    if payload_len > MAX_FRAME_PAYLOAD {
        return Err(ReadFrameError::Protocol(1009));
    }

    let mask_key = if masked {
        let mut mask = [0u8; 4];
        read_exact_stoppable(reader, &mut mask, stop_flag)?;
        Some(mask)
    } else {
        None
    };

    let mut payload = vec![0u8; payload_len];
    if payload_len > 0 {
        read_exact_stoppable(reader, &mut payload, stop_flag)?;
    }

    if let Some(mask) = mask_key {
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[i % 4];
        }
    }

    Ok(WsFrame {
        fin,
        opcode,
        payload,
    })
}

fn unix_timestamp_ms() -> u128 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0)
}

fn send_close_frame(stream: &mut TcpStream, code: u16) {
    let _ = stream.write_all(&encode_frame(0x8, &code.to_be_bytes()));
    let _ = stream.flush();
}

fn write_upgrade_handshake(stream: &mut TcpStream, sec_websocket_key: &str) -> bool {
    let accept = compute_accept_key(sec_websocket_key);
    let handshake = format!(
        "HTTP/1.1 101 Switching Protocols\r\n\
         Upgrade: websocket\r\n\
         Connection: Upgrade\r\n\
         Sec-WebSocket-Accept: {accept}\r\n\
         \r\n"
    );
    stream.write_all(handshake.as_bytes()).is_ok()
}

/// Runs the `/__vibearbor_hmr` WebSocket upgrade handshake, sends `{"type":"connected"}`,
/// registers the client in the global broadcast hub for `bound_port`, and processes control/close frames.
pub fn handle_vibearbor_hmr_connection(
    mut stream: TcpStream,
    sec_websocket_key: &str,
    bound_port: u16,
    stop_flag: &AtomicBool,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(100)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));

    if !write_upgrade_handshake(&mut stream, sec_websocket_key) {
        return;
    }

    let connected_msg = r#"{"type":"connected"}"#;
    if stream
        .write_all(&encode_frame(0x1, connected_msg.as_bytes()))
        .is_err()
        || stream.flush().is_err()
    {
        return;
    }

    let Ok(mut write_stream) = stream.try_clone() else {
        return;
    };

    let (tx, rx) = mpsc::channel::<HubMsg>();
    let client_id = NEXT_CLIENT_ID.fetch_add(1, Ordering::Relaxed);
    {
        let mut hub = hmr_hub().lock().unwrap_or_else(|e| e.into_inner());
        hub.insert(client_id, HubClient { port: bound_port, tx: tx.clone() });
    }
    let _guard = HubClientGuard { id: client_id };

    let writer_handle = thread::spawn(move || {
        while let Ok(msg) = rx.recv() {
            let ok = match msg {
                HubMsg::Text(payload) => write_stream
                    .write_all(&encode_frame(0x1, payload.as_bytes()))
                    .and_then(|_| write_stream.flush())
                    .is_ok(),
                HubMsg::Pong(payload) => write_stream
                    .write_all(&encode_frame(0xA, &payload))
                    .and_then(|_| write_stream.flush())
                    .is_ok(),
                HubMsg::Close(payload) => {
                    let _ = write_stream.write_all(&encode_frame(0x8, &payload));
                    let _ = write_stream.flush();
                    let _ = write_stream.shutdown(Shutdown::Both);
                    false
                }
                HubMsg::Shutdown => {
                    let _ = write_stream.write_all(&encode_frame(0x8, &1001u16.to_be_bytes()));
                    let _ = write_stream.flush();
                    let _ = write_stream.shutdown(Shutdown::Both);
                    false
                }
            };
            if !ok {
                break;
            }
        }
    });

    let mut pending_text: Vec<u8> = Vec::new();
    let mut reading_fragmented_text = false;

    loop {
        if stop_flag.load(Ordering::Acquire) {
            let _ = tx.send(HubMsg::Shutdown);
            break;
        }

        let frame = match read_frame(&mut stream, stop_flag, true) {
            Ok(frame) => frame,
            Err(ReadFrameError::Stopped) => {
                let _ = tx.send(HubMsg::Shutdown);
                break;
            }
            Err(ReadFrameError::Protocol(code)) => {
                let _ = tx.send(HubMsg::Close(code.to_be_bytes().to_vec()));
                break;
            }
            Err(ReadFrameError::Eof | ReadFrameError::Io) => break,
        };

        match frame.opcode {
            0x1 => {
                if reading_fragmented_text {
                    let _ = tx.send(HubMsg::Close(1002u16.to_be_bytes().to_vec()));
                    break;
                }
                pending_text.clear();
                pending_text.extend_from_slice(&frame.payload);
                if frame.fin {
                    pending_text.clear();
                } else {
                    reading_fragmented_text = true;
                }
            }
            0x0 => {
                if !reading_fragmented_text {
                    let _ = tx.send(HubMsg::Close(1002u16.to_be_bytes().to_vec()));
                    break;
                }
                if pending_text.len() + frame.payload.len() > MAX_FRAME_PAYLOAD {
                    let _ = tx.send(HubMsg::Close(1009u16.to_be_bytes().to_vec()));
                    break;
                }
                pending_text.extend_from_slice(&frame.payload);
                if frame.fin {
                    reading_fragmented_text = false;
                    pending_text.clear();
                }
            }
            0x2 => {
                let code = if reading_fragmented_text { 1002u16 } else { 1003u16 };
                let _ = tx.send(HubMsg::Close(code.to_be_bytes().to_vec()));
                break;
            }
            0x9 => {
                if tx.send(HubMsg::Pong(frame.payload)).is_err() {
                    break;
                }
            }
            0xA => {}
            0x8 => {
                let close_payload = if frame.payload.len() >= 2 {
                    frame.payload[..2].to_vec()
                } else {
                    Vec::new()
                };
                let _ = tx.send(HubMsg::Close(close_payload));
                break;
            }
            _ => {
                let _ = tx.send(HubMsg::Close(1002u16.to_be_bytes().to_vec()));
                break;
            }
        }
    }

    drop(_guard);
    drop(tx);
    let _ = writer_handle.join();
}

/// Runs the M0 `/hmr` WebSocket upgrade handshake and frame loop on `stream`.
pub fn handle_hmr_connection(
    mut stream: TcpStream,
    sec_websocket_key: &str,
    stop_flag: &AtomicBool,
) {
    let _ = stream.set_read_timeout(Some(Duration::from_millis(100)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));

    if !write_upgrade_handshake(&mut stream, sec_websocket_key) {
        return;
    }

    let ready_msg = r#"{"type":"hmr-ready","runtime":"vibearbor-smoke-runtime"}"#;
    if stream
        .write_all(&encode_frame(0x1, ready_msg.as_bytes()))
        .is_err()
    {
        return;
    }
    let _ = stream.flush();

    let mut pending_text: Vec<u8> = Vec::new();
    let mut reading_fragmented_text = false;

    loop {
        if stop_flag.load(Ordering::Acquire) {
            send_close_frame(&mut stream, 1001);
            break;
        }

        let frame = match read_frame(&mut stream, stop_flag, true) {
            Ok(frame) => frame,
            Err(ReadFrameError::Stopped) => {
                send_close_frame(&mut stream, 1001);
                break;
            }
            Err(ReadFrameError::Protocol(code)) => {
                send_close_frame(&mut stream, code);
                break;
            }
            Err(ReadFrameError::Eof | ReadFrameError::Io) => break,
        };

        match frame.opcode {
            // Text frame (0x1)
            0x1 => {
                if reading_fragmented_text {
                    send_close_frame(&mut stream, 1002);
                    break;
                }
                pending_text.clear();
                pending_text.extend_from_slice(&frame.payload);
                if frame.fin {
                    if !send_text_reply(&mut stream, &pending_text) {
                        break;
                    }
                    pending_text.clear();
                } else {
                    reading_fragmented_text = true;
                }
            }
            // Continuation frame (0x0)
            0x0 => {
                if !reading_fragmented_text {
                    send_close_frame(&mut stream, 1002);
                    break;
                }
                if pending_text.len() + frame.payload.len() > MAX_FRAME_PAYLOAD {
                    send_close_frame(&mut stream, 1009);
                    break;
                }
                pending_text.extend_from_slice(&frame.payload);
                if frame.fin {
                    reading_fragmented_text = false;
                    if !send_text_reply(&mut stream, &pending_text) {
                        break;
                    }
                    pending_text.clear();
                }
            }
            // Binary frame (0x2) -> unsupported data (1003), or 1002 if mid-fragmentation
            0x2 => {
                let code = if reading_fragmented_text { 1002 } else { 1003 };
                send_close_frame(&mut stream, code);
                break;
            }
            // Ping -> Pong with identical payload (allowed mid-fragmentation per RFC 6455)
            0x9 => {
                if stream
                    .write_all(&encode_frame(0xA, &frame.payload))
                    .is_err()
                {
                    break;
                }
                let _ = stream.flush();
            }
            // Pong -> ignore
            0xA => {}
            // Close -> echo close status (if any) and terminate
            0x8 => {
                let close_payload = if frame.payload.len() >= 2 {
                    &frame.payload[..2]
                } else {
                    &[]
                };
                let _ = stream.write_all(&encode_frame(0x8, close_payload));
                let _ = stream.flush();
                break;
            }
            // Reserved opcodes (0x3..=0x7, 0xB..=0xF) -> protocol error 1002
            _ => {
                send_close_frame(&mut stream, 1002);
                break;
            }
        }
    }
}

fn send_text_reply(stream: &mut TcpStream, payload: &[u8]) -> bool {
    let text = String::from_utf8_lossy(payload);
    let trimmed = text.trim();
    let reply = if trimmed == "ping" {
        "pong".to_string()
    } else if trimmed == "hmr-trigger" {
        format!(r#"{{"type":"hmr-reload","ts":{}}}"#, unix_timestamp_ms())
    } else {
        trimmed.to_string()
    };
    if stream
        .write_all(&encode_frame(0x1, reply.as_bytes()))
        .is_err()
    {
        return false;
    }
    let _ = stream.flush();
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn rfc6455_accept_key_vector() {
        let key = "dGhlIHNhbXBsZSBub25jZQ==";
        assert_eq!(compute_accept_key(key), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=");
    }

    #[test]
    fn sha1_standard_vectors() {
        assert_eq!(
            sha1(b"abc"),
            [
                0xa9, 0x99, 0x3e, 0x36, 0x47, 0x06, 0x81, 0x6a, 0xba, 0x3e, 0x25, 0x71, 0x78, 0x50,
                0xc2, 0x6c, 0x9c, 0xd0, 0xd8, 0x9d
            ]
        );
    }

    #[test]
    fn base64_padding_vectors() {
        assert_eq!(base64_encode(b""), "");
        assert_eq!(base64_encode(b"f"), "Zg==");
        assert_eq!(base64_encode(b"fo"), "Zm8=");
        assert_eq!(base64_encode(b"foo"), "Zm9v");
    }

    #[test]
    fn base64_roundtrip() {
        for raw in [b"".as_slice(), b"a", b"ab", b"abc", b"\x00\xff\x80\x7fhello"] {
            let encoded = base64_encode(raw);
            let decoded = base64_decode(&encoded).unwrap();
            assert_eq!(decoded, raw);
        }
        assert!(base64_decode("abc").is_err());
        assert!(base64_decode("ab=d").is_err());
    }

    #[test]
    fn encode_and_decode_masked_frame() {
        let stop = AtomicBool::new(false);
        let mask = [0x37u8, 0xfa, 0x21, 0x3d];
        let msg = b"ping";
        let mut raw = vec![0x81, 0x80 | (msg.len() as u8)];
        raw.extend_from_slice(&mask);
        for (i, b) in msg.iter().enumerate() {
            raw.push(b ^ mask[i % 4]);
        }

        let mut cursor = Cursor::new(raw);
        let frame = read_frame(&mut cursor, &stop, true).expect("frame should parse");
        assert!(frame.fin);
        assert_eq!(frame.opcode, 0x1);
        assert_eq!(frame.payload, b"ping");
    }

    #[test]
    fn rejects_unmasked_rsv_and_invalid_control_frames() {
        let stop = AtomicBool::new(false);

        // Unmasked client text frame -> 1002
        let mut unmasked = Cursor::new(vec![0x81, 0x04, b'p', b'i', b'n', b'g']);
        assert_eq!(
            read_frame(&mut unmasked, &stop, true),
            Err(ReadFrameError::Protocol(1002))
        );

        // Non-zero RSV1 bit -> 1002
        let mut rsv = Cursor::new(vec![0xC1, 0x80, 0, 0, 0, 0]);
        assert_eq!(
            read_frame(&mut rsv, &stop, true),
            Err(ReadFrameError::Protocol(1002))
        );

        // Fragmented Ping (FIN=0, opcode=0x9) -> 1002
        let mut frag_ping = Cursor::new(vec![0x09, 0x80, 0, 0, 0, 0]);
        assert_eq!(
            read_frame(&mut frag_ping, &stop, true),
            Err(ReadFrameError::Protocol(1002))
        );

        // Oversized Ping (len_code=126) -> 1002
        let mut big_ping = Cursor::new(vec![0x89, 0xFE, 0x00, 0x7E, 0, 0, 0, 0]);
        assert_eq!(
            read_frame(&mut big_ping, &stop, true),
            Err(ReadFrameError::Protocol(1002))
        );
    }
}
