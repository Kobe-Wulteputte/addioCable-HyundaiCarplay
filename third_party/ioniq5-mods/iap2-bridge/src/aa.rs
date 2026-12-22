//! Wireless Android Auto WPP RFCOMM bridge, protocol classifier, and per-MAC phone cache.

use std::collections::HashMap;
use std::path::Path;
use std::sync::{Arc, RwLock as StdRwLock};
use std::time::Duration;

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::UnixStream;
use tokio::sync::{mpsc, oneshot};

const AA_HU_UUID_LC: &str = "4de17a00-52cb-11e6-bdf4-0800200c9a66";
const AA_PHONE_UUID_LC: &str = "669a0c20-0008-f4bd-e611-cb52007ae14d";
const IAP_SERVER_UUID_LC: &str = "00000000-deca-fade-deca-deafdecacaff";
const IAP_CLIENT_UUID_LC: &str = "00000000-deca-fade-deca-deafdecacafe";
const CARPLAY_UUID_LC: &str = "ec884348-cd41-40a2-9727-575d50bf1fd3";
const IAP2_DETECT: [u8; 6] = [0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10];

const MAX_CACHE_ENTRIES: usize = 32;
const WPP_OVERALL_TIMEOUT: Duration = Duration::from_secs(25);
const WPP_POST_INFO_IDLE: Duration = Duration::from_secs(4);

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SppProto {
    CarPlay,
    AndroidAuto,
}

pub fn proto_tag(proto: Option<SppProto>) -> &'static str {
    match proto {
        Some(SppProto::CarPlay) => "ios",
        Some(SppProto::AndroidAuto) => "android",
        None => "unknown",
    }
}

/// Classify an RFCOMM `SerialPort` D-Bus object by its UUIDs and service name.
pub fn classify_serial_port(
    service_name: Option<&str>,
    local_uuid: Option<&str>,
    remote_uuid: Option<&str>,
) -> Option<SppProto> {
    let uuids = [local_uuid, remote_uuid];
    for u in uuids.into_iter().flatten() {
        let lc = u.to_ascii_lowercase();
        if lc.contains(AA_HU_UUID_LC) || lc.contains(AA_PHONE_UUID_LC) {
            return Some(SppProto::AndroidAuto);
        }
        if lc.contains(IAP_SERVER_UUID_LC)
            || lc.contains(IAP_CLIENT_UUID_LC)
            || lc.contains(CARPLAY_UUID_LC)
        {
            return Some(SppProto::CarPlay);
        }
    }
    if let Some(name) = service_name {
        let lc = name.to_ascii_lowercase();
        if lc.contains("android") {
            return Some(SppProto::AndroidAuto);
        }
        if lc.contains("iap2") || lc.contains("carplay") {
            return Some(SppProto::CarPlay);
        }
    }
    None
}

/// Classify a paired `org.bluez.Device` from its vbtd attributes (`UUIDs`, `EirUuid128`,
/// `VendorId`, `Modalias`) so we know CarPlay vs Android Auto before dialing `ConnectSPP`.
pub fn classify_device_attrs(
    uuids: &[String],
    eir_uuids: &[String],
    vendor_id: Option<u16>,
    modalias: Option<&str>,
) -> Option<SppProto> {
    let mut has_aa = false;
    let mut has_cp = false;
    for u in uuids.iter().chain(eir_uuids.iter()) {
        let lc = u.to_ascii_lowercase();
        if lc.contains(AA_HU_UUID_LC) || lc.contains(AA_PHONE_UUID_LC) {
            has_aa = true;
        }
        if lc.contains(IAP_SERVER_UUID_LC)
            || lc.contains(IAP_CLIENT_UUID_LC)
            || lc.contains(CARPLAY_UUID_LC)
        {
            has_cp = true;
        }
    }
    if has_cp && !has_aa {
        return Some(SppProto::CarPlay);
    }
    if has_aa && !has_cp {
        return Some(SppProto::AndroidAuto);
    }
    // Apple Bluetooth SIG Company ID (0x004C) and Apple USB Vendor ID (0x05AC)
    if matches!(vendor_id, Some(0x004C | 0x05AC)) {
        return Some(SppProto::CarPlay);
    }
    if let Some(m) = modalias {
        let lc = m.to_ascii_lowercase();
        if lc.contains("v004c") || lc.contains("v05ac") {
            return Some(SppProto::CarPlay);
        }
    }
    None
}

/// Ask an active projection shim (`aawireless.so` or `libcpaac.so`) to tear down its active TCP
/// session via its Unix control socket (`DISCONNECT\n` -> `OK\n`). Returns `true` if acknowledged.
pub async fn request_ctrl_disconnect(sock_path: &str, label: &str) -> bool {
    if sock_path.is_empty() {
        return false;
    }
    let Ok(Ok(mut stream)) =
        tokio::time::timeout(Duration::from_millis(400), UnixStream::connect(sock_path)).await
    else {
        return false;
    };
    let io_res = tokio::time::timeout(Duration::from_millis(800), async {
        stream.write_all(b"DISCONNECT\n").await?;
        let mut buf = [0u8; 32];
        let n = stream.read(&mut buf).await?;
        Ok::<_, std::io::Error>(String::from_utf8_lossy(&buf[..n]).into_owned())
    })
    .await;
    if let Ok(Ok(reply)) = io_res {
        if reply.contains("OK") {
            crate::log!("switch: {label} active session torn down via {sock_path}");
            return true;
        }
    }
    false
}

/// Classify raw initial RFCOMM payload bytes as CarPlay (iAP2) or Android Auto (WPP).
pub fn classify_bytes(data: &[u8]) -> Option<SppProto> {
    if data.starts_with(&[0xFF, 0x55]) || data.windows(IAP2_DETECT.len()).any(|w| w == IAP2_DETECT) {
        return Some(SppProto::CarPlay);
    }
    if data.len() >= 4 {
        let payload_len = u16::from_be_bytes([data[0], data[1]]) as usize;
        let msg_hi = data[2];
        let msg_id = data[3];
        if msg_hi == 0x00
            && (1..=7).contains(&msg_id)
            && payload_len <= 1024
            && (data.len() == 4 + payload_len || (payload_len >= 2 && data.len() > 4))
        {
            return Some(SppProto::AndroidAuto);
        }
    }
    None
}

/// Human-readable WPP message name for diagnostic logging (never exposes payload contents).
pub fn wpp_msg_name(msg_id: u8) -> &'static str {
    match msg_id {
        1 => "WifiStartRequest",
        2 => "WifiInfoRequest",
        3 => "WifiInfoResponse",
        4 => "WifiVersionRequest",
        5 => "WifiVersionResponse",
        6 => "WifiConnectStatus",
        7 => "WifiStartResponse",
        _ => "Unknown",
    }
}

/// Format an AA TX log line without ever leaking raw payload bytes (e.g. WPA2 PSK in WifiInfoResponse).
pub fn format_tx_log(uipc_ch: u16, data: &[u8]) -> String {
    let msg = if data.len() >= 4 && data[2] == 0x00 {
        wpp_msg_name(data[3])
    } else {
        "Raw"
    };
    format!("AA TX ch={uipc_ch} len={} msg={msg}", data.len())
}

/// Format an AA RX log line without leaking raw payload bytes.
pub fn format_rx_log(uipc_ch: u16, data: &[u8]) -> String {
    let msg = if data.len() >= 4 && data[2] == 0x00 {
        wpp_msg_name(data[3])
    } else {
        "Raw"
    };
    format!("AA RX ch={uipc_ch} len={} msg={msg}", data.len())
}

/// Extract and normalize a 6-octet Bluetooth MAC address (`AA:BB:CC:DD:EE:FF`) from a raw MAC
/// string or a D-Bus device path such as `/dev_AA_BB_CC_DD_EE_FF`.
pub fn extract_mac(s: &str) -> Option<String> {
    let bytes = s.as_bytes();
    if bytes.len() < 17 {
        return None;
    }
    for i in 0..=bytes.len() - 17 {
        let sep = bytes[i + 2];
        if sep != b':' && sep != b'_' && sep != b'-' {
            continue;
        }
        let mut ok = true;
        for g in 0..6 {
            let base = i + g * 3;
            if !bytes[base].is_ascii_hexdigit() || !bytes[base + 1].is_ascii_hexdigit() {
                ok = false;
                break;
            }
            if g < 5 && bytes[base + 2] != sep {
                ok = false;
                break;
            }
        }
        if ok {
            let mut out = String::with_capacity(17);
            for g in 0..6 {
                if g > 0 {
                    out.push(':');
                }
                let base = i + g * 3;
                out.push((bytes[base] as char).to_ascii_uppercase());
                out.push((bytes[base + 1] as char).to_ascii_uppercase());
            }
            return Some(out);
        }
    }
    None
}

/// Persistent `MAC -> SppProto` cache so dual-mode reconnects dial the right protocol immediately,
/// paired with a lock-free/RwLock in-memory map served to BluetoothHMI over `127.0.0.1:7099/proto`.
pub struct PhoneCache {
    path: String,
    entries: Vec<(String, SppProto)>,
    live: Arc<StdRwLock<HashMap<String, SppProto>>>,
}

impl PhoneCache {
    pub fn load(path: &str) -> Self {
        let mut entries = Vec::new();
        if let Ok(text) = std::fs::read_to_string(path) {
            for line in text.lines() {
                let line = line.trim();
                if line.is_empty() || line.starts_with('#') {
                    continue;
                }
                if let Some((raw_mac, raw_proto)) = line.split_once('=') {
                    if let Some(mac) = extract_mac(raw_mac.trim()) {
                        let proto = match raw_proto.trim().to_ascii_lowercase().as_str() {
                            "ios" | "carplay" => Some(SppProto::CarPlay),
                            "android" | "aa" => Some(SppProto::AndroidAuto),
                            _ => None,
                        };
                        if let Some(p) = proto {
                            entries.retain(|(m, _)| m != &mac);
                            entries.push((mac, p));
                        }
                    }
                }
            }
        }
        if entries.len() > MAX_CACHE_ENTRIES {
            let drop_n = entries.len() - MAX_CACHE_ENTRIES;
            entries.drain(..drop_n);
        }
        let map: HashMap<String, SppProto> = entries.iter().cloned().collect();
        Self {
            path: path.to_string(),
            entries,
            live: Arc::new(StdRwLock::new(map)),
        }
    }

    pub fn shared_map(&self) -> Arc<StdRwLock<HashMap<String, SppProto>>> {
        self.live.clone()
    }

    pub fn get(&self, mac_or_path: &str) -> Option<SppProto> {
        let mac = extract_mac(mac_or_path)?;
        self.entries.iter().rev().find(|(m, _)| m == &mac).map(|(_, p)| *p)
    }

    pub fn record(&mut self, mac_or_path: &str, proto: SppProto) {
        let Some(mac) = extract_mac(mac_or_path) else {
            return;
        };
        if let Ok(mut guard) = self.live.write() {
            guard.insert(mac.clone(), proto);
        }
        if self.entries.last().is_some_and(|(m, p)| m == &mac && *p == proto) {
            return;
        }
        let changed = self.entries.iter().find(|(m, _)| m == &mac).map(|(_, p)| *p) != Some(proto);
        self.entries.retain(|(m, _)| m != &mac);
        self.entries.push((mac, proto));
        if self.entries.len() > MAX_CACHE_ENTRIES {
            let drop_n = self.entries.len() - MAX_CACHE_ENTRIES;
            self.entries.drain(..drop_n);
        }
        if changed {
            self.save();
        }
    }

    fn save(&self) {
        if self.path.is_empty() {
            return;
        }
        let path = Path::new(&self.path);
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let mut out = String::new();
        for (mac, proto) in &self.entries {
            let tag = match proto {
                SppProto::CarPlay => "ios",
                SppProto::AndroidAuto => "android",
            };
            out.push_str(&format!("{mac}={tag}\n"));
        }
        let tmp = format!("{}.tmp", self.path);
        if std::fs::write(&tmp, out).is_ok() {
            let _ = std::fs::rename(&tmp, &self.path);
        }
    }
}

pub fn aa_ready(ready_file: &str, sock_path: &str) -> bool {
    Path::new(ready_file).exists() && Path::new(sock_path).exists()
}

pub fn aa_active(active_file: &str) -> bool {
    Path::new(active_file).exists()
}

#[derive(Debug, Clone, Copy)]
pub struct SessionEnd {
    pub aid: u64,
    pub handover_sent: bool,
}

pub struct Session {
    pub aid: u64,
    pub uipc_ch: u16,
    rx_tx: mpsc::UnboundedSender<Vec<u8>>,
    shutdown_tx: Option<oneshot::Sender<()>>,
}

impl Session {
    pub fn spawn(
        aid: u64,
        uipc_ch: u16,
        aa_sock: String,
        tx_fifo: String,
        end_tx: mpsc::UnboundedSender<SessionEnd>,
    ) -> Self {
        let (rx_tx, rx_rx) = mpsc::unbounded_channel();
        let (shutdown_tx, shutdown_rx) = oneshot::channel();
        tokio::spawn(run_session(aid, uipc_ch, aa_sock, tx_fifo, rx_rx, shutdown_rx, end_tx));
        Self { aid, uipc_ch, rx_tx, shutdown_tx: Some(shutdown_tx) }
    }

    pub fn send_rx(&self, data: Vec<u8>) {
        let _ = self.rx_tx.send(data);
    }

    pub fn close(mut self) {
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
    }
}

async fn write_tx_fifo(
    fifo: &mut Option<std::fs::File>,
    path: &str,
    uipc_ch: u16,
    data: &[u8],
) -> bool {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;

    let mut all_ok = true;
    for chunk in data.chunks(1024) {
        let mut frame = [0u8; 1028];
        frame[..2].copy_from_slice(&uipc_ch.to_le_bytes());
        frame[2..4].copy_from_slice(&(chunk.len() as u16).to_le_bytes());
        frame[4..4 + chunk.len()].copy_from_slice(chunk);
        let mut ok = false;
        for attempt in 0..50 {
            if fifo.is_none() {
                // Open read+write (not write-only): a FIFO opened O_WRONLY|O_NONBLOCK fails with
                // ENXIO ("No such device or address") until a reader exists, so the phone's very
                // first handshake frame was lost/stalled when the patched vbtd TX thread had not
                // opened its read end yet. Holding a reader fd ourselves makes the open always
                // succeed; the first frame buffers in the pipe and the vbtd TX thread drains it
                // once it opens. We never read from this fd, so no frame is stolen. (Mirrors the
                // RX FIFO, which is opened read+write for the same reason.)
                match std::fs::OpenOptions::new()
                    .read(true)
                    .write(true)
                    .custom_flags(libc::O_NONBLOCK)
                    .open(path)
                {
                    Ok(f) => *fifo = Some(f),
                    Err(e) => {
                        if attempt == 0 {
                            crate::log!("AA TX: open {path}: {e}");
                        }
                        tokio::time::sleep(Duration::from_millis(100)).await;
                        continue;
                    }
                }
            }
            match fifo.as_mut().map(|f| f.write(&frame)) {
                Some(Ok(1028)) => {
                    ok = true;
                    break;
                }
                Some(Err(e)) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    tokio::time::sleep(Duration::from_millis(20)).await;
                }
                other => {
                    crate::log!("AA TX: FIFO write failed: {other:?}");
                    *fifo = None;
                }
            }
        }
        if !ok {
            crate::log!("AA TX: DROPPED {} bytes on ch={uipc_ch}", chunk.len());
            all_ok = false;
        }
    }
    all_ok
}

const AA_SOCK_CONNECT_ATTEMPTS: usize = 150;

async fn run_session(
    aid: u64,
    uipc_ch: u16,
    aa_sock: String,
    tx_fifo: String,
    mut rx_rx: mpsc::UnboundedReceiver<Vec<u8>>,
    mut shutdown_rx: oneshot::Receiver<()>,
    end_tx: mpsc::UnboundedSender<SessionEnd>,
) {
    let mut stream = None;
    for attempt in 0..AA_SOCK_CONNECT_ATTEMPTS {
        match UnixStream::connect(&aa_sock).await {
            Ok(s) => {
                stream = Some(s);
                break;
            }
            Err(e) => {
                if attempt == 0 {
                    crate::log!("AA session #{aid}: connect {aa_sock} failed ({e}), retrying up to 15.0 s");
                }
                tokio::select! {
                    _ = &mut shutdown_rx => {
                        crate::log!("AA session #{aid}: shutdown requested while waiting for {aa_sock}");
                        let _ = end_tx.send(SessionEnd { aid, handover_sent: false });
                        return;
                    }
                    _ = tokio::time::sleep(Duration::from_millis(100)) => {}
                }
            }
        }
    }
    let Some(mut sock) = stream else {
        crate::log!("AA session #{aid}: could not connect to {aa_sock}");
        let _ = end_tx.send(SessionEnd { aid, handover_sent: false });
        return;
    };

    crate::log!("AA session #{aid}: connected to {aa_sock} for UIPC ch={uipc_ch}");
    let mut fifo: Option<std::fs::File> = None;
    let mut buf = vec![0u8; 4096];
    let overall_deadline = tokio::time::Instant::now() + WPP_OVERALL_TIMEOUT;
    let mut post_info_deadline: Option<tokio::time::Instant> = None;
    let mut handover_sent = false;

    loop {
        tokio::select! {
            _ = &mut shutdown_rx => {
                crate::log!("AA session #{aid}: shutdown requested");
                break;
            }
            _ = tokio::time::sleep_until(overall_deadline) => {
                crate::log!("AA session #{aid}: WPP overall timeout ({} s)", WPP_OVERALL_TIMEOUT.as_secs());
                break;
            }
            _ = tokio::time::sleep_until(post_info_deadline.unwrap_or(overall_deadline)), if post_info_deadline.is_some() => {
                crate::log!("AA session #{aid}: WPP handover complete (4 s quiet after WifiInfoResponse)");
                handover_sent = true;
                break;
            }
            res = sock.read(&mut buf) => {
                match res {
                    Ok(0) => {
                        crate::log!("AA session #{aid}: {aa_sock} closed by AppProjection");
                        break;
                    }
                    Ok(n) => {
                        let data = &buf[..n];
                        crate::log!("{}", format_tx_log(uipc_ch, data));
                        if n >= 4 && data[2] == 0x00 && data[3] == 3 {
                            handover_sent = true;
                            post_info_deadline = Some(tokio::time::Instant::now() + WPP_POST_INFO_IDLE);
                        } else if post_info_deadline.is_some() {
                            post_info_deadline = Some(tokio::time::Instant::now() + WPP_POST_INFO_IDLE);
                        }
                        let _ = write_tx_fifo(&mut fifo, &tx_fifo, uipc_ch, data).await;
                    }
                    Err(e) => {
                        crate::log!("AA session #{aid}: {aa_sock} read error: {e}");
                        break;
                    }
                }
            }
            maybe_rx = rx_rx.recv() => {
                let Some(data) = maybe_rx else {
                    break;
                };
                crate::log!("{}", format_rx_log(uipc_ch, &data));
                let is_connect_status = data.len() >= 4 && data[2] == 0x00 && data[3] == 6;
                if let Err(e) = sock.write_all(&data).await {
                    crate::log!("AA session #{aid}: {aa_sock} write error: {e}");
                    break;
                }
                if is_connect_status {
                    crate::log!("AA session #{aid}: WifiConnectStatus received - closing WPP RFCOMM session");
                    handover_sent = true;
                    break;
                }
                if post_info_deadline.is_some() {
                    post_info_deadline = Some(tokio::time::Instant::now() + WPP_POST_INFO_IDLE);
                }
            }
        }
    }

    let _ = sock.shutdown().await;
    let _ = end_tx.send(SessionEnd { aid, handover_sent });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classify_bytes_identifies_iap2_wpp_and_noise() {
        // iAP2 detect marker
        assert_eq!(classify_bytes(&[0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10]), Some(SppProto::CarPlay));
        // Fragmented iAP2 starting with FF 55
        assert_eq!(classify_bytes(&[0xFF, 0x55, 0x00, 0x10]), Some(SppProto::CarPlay));
        // iAP2 detect marker embedded after prefix
        assert_eq!(
            classify_bytes(&[0x00, 0x01, 0xFF, 0x55, 0x02, 0x00, 0xEE, 0x10]),
            Some(SppProto::CarPlay)
        );

        // Valid WPP messages 1..=7
        for msg_id in 1..=7u8 {
            let frame = [0x00, 0x04, 0x00, msg_id, 0x08, 0x01, 0x10, 0x01];
            assert_eq!(classify_bytes(&frame), Some(SppProto::AndroidAuto));
        }
        // Empty payload WPP frame (e.g. WifiInfoRequest len=0)
        assert_eq!(classify_bytes(&[0x00, 0x00, 0x00, 0x02]), Some(SppProto::AndroidAuto));

        // Random noise / invalid msg_id
        assert_eq!(classify_bytes(&[0x00, 0x02, 0x00, 0x00, 0x01, 0x02]), None);
        assert_eq!(classify_bytes(&[0x00, 0x02, 0x00, 0x08, 0x01, 0x02]), None);
        assert_eq!(classify_bytes(&[0x12, 0x34, 0x56, 0x78]), None);
        assert_eq!(classify_bytes(&[0x01, 0x02]), None);
    }

    #[test]
    fn classify_serial_port_handles_uuids_and_service_names() {
        assert_eq!(
            classify_serial_port(None, Some("4DE17A00-52CB-11E6-BDF4-0800200C9A66"), None),
            Some(SppProto::AndroidAuto)
        );
        assert_eq!(
            classify_serial_port(None, None, Some("669a0c20-0008-f4bd-e611-cb52007ae14d")),
            Some(SppProto::AndroidAuto)
        );
        assert_eq!(
            classify_serial_port(Some("Android Auto"), None, None),
            Some(SppProto::AndroidAuto)
        );
        assert_eq!(
            classify_serial_port(None, Some("00000000-DECA-FADE-DECA-DEAFDECACAFF"), None),
            Some(SppProto::CarPlay)
        );
        assert_eq!(
            classify_serial_port(None, None, Some("00000000-deca-fade-deca-deafdecacafe")),
            Some(SppProto::CarPlay)
        );
        assert_eq!(
            classify_serial_port(None, Some("EC884348-CD41-40A2-9727-575D50BF1FD3"), None),
            Some(SppProto::CarPlay)
        );
        assert_eq!(classify_serial_port(Some("iAP2"), None, None), Some(SppProto::CarPlay));
        assert_eq!(classify_serial_port(Some("CarPlay"), None, None), Some(SppProto::CarPlay));
        assert_eq!(classify_serial_port(Some("HandsFree"), Some("0000111e"), None), None);
    }

    #[test]
    fn extract_mac_and_phone_cache_roundtrip_and_eviction() {
        assert_eq!(extract_mac("aa:bb:cc:dd:ee:ff").as_deref(), Some("AA:BB:CC:DD:EE:FF"));
        assert_eq!(
            extract_mac("/com/lge/car/vbt/dev_58_0f_a5_3f_11_96/serial0").as_deref(),
            Some("58:0F:A5:3F:11:96")
        );
        assert_eq!(extract_mac("11-22-33-44-55-66").as_deref(), Some("11:22:33:44:55:66"));
        assert_eq!(extract_mac("not-a-mac"), None);

        let p = std::env::temp_dir().join(format!("iap2bt-phone-cache-{}", std::process::id()));
        let _ = std::fs::remove_file(&p);
        let path = p.to_str().unwrap();

        let mut cache = PhoneCache::load(path);
        let shared = cache.shared_map();
        cache.record("aa:bb:cc:dd:ee:01", SppProto::CarPlay);
        cache.record("/dev_aa_bb_cc_dd_ee_02", SppProto::AndroidAuto);
        assert_eq!(proto_tag(shared.read().unwrap().get("AA:BB:CC:DD:EE:01").copied()), "ios");
        assert_eq!(proto_tag(shared.read().unwrap().get("AA:BB:CC:DD:EE:02").copied()), "android");
        assert_eq!(proto_tag(None), "unknown");

        let reloaded = PhoneCache::load(path);
        assert_eq!(reloaded.get("AA:BB:CC:DD:EE:01"), Some(SppProto::CarPlay));
        assert_eq!(reloaded.get("AA:BB:CC:DD:EE:02"), Some(SppProto::AndroidAuto));

        // Eviction beyond 32 entries
        let mut cache2 = reloaded;
        for i in 0..40u8 {
            cache2.record(&format!("00:11:22:33:44:{i:02X}"), SppProto::AndroidAuto);
        }
        let reloaded2 = PhoneCache::load(path);
        assert_eq!(reloaded2.get("AA:BB:CC:DD:EE:01"), None);
        assert_eq!(reloaded2.get("00:11:22:33:44:27"), Some(SppProto::AndroidAuto));
        let _ = std::fs::remove_file(&p);
    }

    #[test]
    fn wpp_tx_log_never_leaks_wifi_info_response_payload() {
        let secret = b"SuperSecretWPA2Passphrase";
        let mut frame = vec![0x00, secret.len() as u8, 0x00, 0x03];
        frame.extend_from_slice(secret);
        let line = format_tx_log(13, &frame);
        assert!(line.contains("WifiInfoResponse"), "line={line}");
        assert!(!line.contains("SuperSecret"), "WPP TX log must never leak PSK: {line}");
        assert!(!line.contains("5375706572"), "WPP TX log must never hex-dump PSK: {line}");
    }

    #[test]
    fn classify_device_attrs_detects_apple_and_android_auto() {
        let hfp = vec!["0000111e-0000-1000-8000-00805f9b34fb".to_string()];
        // Apple Bluetooth SIG Company ID 0x004C
        assert_eq!(classify_device_attrs(&hfp, &[], Some(0x004C), None), Some(SppProto::CarPlay));
        // Apple USB Vendor ID 0x05AC
        assert_eq!(classify_device_attrs(&hfp, &[], Some(0x05AC), None), Some(SppProto::CarPlay));
        // Apple modalias
        assert_eq!(
            classify_device_attrs(&hfp, &[], None, Some("bluetooth:v004Cp6F01d0100")),
            Some(SppProto::CarPlay)
        );
        assert_eq!(
            classify_device_attrs(&hfp, &[], None, Some("usb:v05ACp12A8d0100")),
            Some(SppProto::CarPlay)
        );
        // iAP2 UUID in EIR
        assert_eq!(
            classify_device_attrs(&hfp, &["00000000-DECA-FADE-DECA-DEAFDECACAFE".to_string()], None, None),
            Some(SppProto::CarPlay)
        );
        // Android Auto UUID
        assert_eq!(
            classify_device_attrs(&["669A0C20-0008-F4BD-E611-CB52007AE14D".to_string()], &[], Some(0x00E0), None),
            Some(SppProto::AndroidAuto)
        );
        // Neutral HFP/A2DP UUIDs only -> None
        assert_eq!(classify_device_attrs(&hfp, &[], Some(0x00E0), Some("bluetooth:v00E0p1234")), None);
    }

    #[tokio::test]
    async fn request_ctrl_disconnect_handshakes_and_handles_missing_socket() {
        let missing = std::env::temp_dir().join(format!("iap2bt-missing-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&missing);
        assert!(!request_ctrl_disconnect(missing.to_str().unwrap(), "Test").await);

        let sock_path = std::env::temp_dir().join(format!("iap2bt-ctrl-{}.sock", std::process::id()));
        let _ = std::fs::remove_file(&sock_path);
        let listener = tokio::net::UnixListener::bind(&sock_path).expect("bind ctrl sock");
        let srv = tokio::spawn(async move {
            let (mut s, _) = listener.accept().await.expect("accept");
            let mut buf = [0u8; 32];
            let n = s.read(&mut buf).await.expect("read");
            assert_eq!(&buf[..n], b"DISCONNECT\n");
            s.write_all(b"OK\n").await.expect("write");
        });

        assert!(request_ctrl_disconnect(sock_path.to_str().unwrap(), "Android Auto").await);
        srv.await.expect("server task");
        let _ = std::fs::remove_file(&sock_path);
    }

    // Regression: the phone's first WPP frame must not be lost when the patched vbtd TX thread has
    // not opened its read end of the TX FIFO yet. A write-only O_NONBLOCK open would return ENXIO
    // and drop the frame; the read+write open buffers it for the vbtd reader to drain in order.
    #[tokio::test]
    async fn tx_fifo_open_tolerates_reader_not_ready() {
        use std::io::Read;
        use std::os::unix::fs::OpenOptionsExt;
        let path = std::env::temp_dir().join(format!("iap2bt-txrace-{}.fifo", std::process::id()));
        let _ = std::fs::remove_file(&path);
        let c = std::ffi::CString::new(path.to_str().unwrap()).unwrap();
        assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0, "mkfifo failed");

        // No external reader is open yet.
        let mut fifo: Option<std::fs::File> = None;
        assert!(
            write_tx_fifo(&mut fifo, path.to_str().unwrap(), 13, b"hello").await,
            "first frame must buffer even before the vbtd TX reader opens"
        );

        // A reader that opens afterwards drains exactly the framed bytes, in order.
        let mut reader = std::fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NONBLOCK)
            .open(&path)
            .expect("open reader");
        let mut frame = [0u8; 1028];
        let mut got = 0;
        for _ in 0..50 {
            match reader.read(&mut frame[got..]) {
                Ok(0) => break,
                Ok(n) => {
                    got += n;
                    if got >= 1028 {
                        break;
                    }
                }
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    tokio::time::sleep(Duration::from_millis(10)).await;
                }
                Err(e) => panic!("read: {e}"),
            }
        }
        assert_eq!(got, 1028, "one full 1028-byte frame");
        assert_eq!(u16::from_le_bytes([frame[0], frame[1]]), 13, "uipc channel");
        assert_eq!(u16::from_le_bytes([frame[2], frame[3]]), 5, "payload length");
        assert_eq!(&frame[4..9], b"hello", "payload");
        let _ = std::fs::remove_file(&path);
    }
}
