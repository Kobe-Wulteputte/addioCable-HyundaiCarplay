// climate_can.rs - the car's real climate settings, read from the CAN frames the head unit receives.
//
// LISTENS ONLY: the socket is never written to, and the filter lets through the seven frames below.
//
// Layout of the third-generation cars (IONIQ 6), from the unit's own AppHomeScreen (AppClimateModel)
// and TmsRemoteApp. EFF id = message key << 8 | chunk; bytes 0-2 of the 29-bit frames are the
// CRC/counter (zero on can0). Byte.bit, length:
//   0E038001 (0x380)  3.0 8 driver C  5.0 8 passenger C   (4 and 6: Fahrenheit)  7.0 2 display state
//   0E038201 (0x382)  3.0 4 vent mode  5.0 2 unit  5.2 2 AUTO  6.0 2 A/C  6.2 2 intake
//   0E038301 (0x383)  3.4 2 SYNC
//   0E038401 (0x384)  3.0 4 blower  4.4 2 driver only
//   0x496 driver seat, 0x475 passenger seat:  0.0 3 option  0.3 4 state
//   0x414  7.0 2 rear defogger relay, 1 = on (from AppVH's IntelIcu05)
// Temperature: 14 + raw / 2 C, 6..26 = 17..27 C, 1 = LO, 254 = HI, 0 = blank (climate off).
// Blower: 0 off, else the panel's step + 1. Intake: 1 recirculation, 2 fresh air. Seat: 2 off, 6/7/8 = heating 1/2/3,
// 3/4/5 = ventilation 1/2/3 (shown as -1/-2/-3, iOS's signed heating/cooling level).
// Vent mode: 1 face, 2 face + feet, 3 feet, 4 feet + windshield, 0 automatic, 5 front defrost (the car
// turns the A/C on and the blower up; seen 2026-12-22). 10 is one more stop of the direction button, between 4
// and 1, without defrost: which outlets it means is not known, so the vents are left alone.
use serde_json::{Map, Value, json};
use std::sync::atomic::{AtomicU8, Ordering};

/// What each front seat has (driver, passenger): the car's SeatOptSta, numbered as the stock climate screen's
/// E_REAT_SEAT_OPTION. Not heard yet: heating only, so that no car is offered a ventilation it does not have.
const UNKNOWN: u8 = 7;
static SEATS: [AtomicU8; 2] = [AtomicU8::new(UNKNOWN), AtomicU8::new(UNKNOWN)];

/// (heating steps, ventilation steps)
pub fn seat_steps(option: u8) -> (i64, i64) {
    match option {
        0 => (0, 0),
        1 => (2, 0),
        2 => (3, 0),
        3 => (0, 2),
        4 => (0, 3),
        5 => (2, 2),
        6 => (3, 3),
        _ => (3, 0),
    }
}
pub fn seats() -> [u8; 2] {
    [SEATS[0].load(Ordering::Relaxed), SEATS[1].load(Ordering::Relaxed)]
}
/// true when this is news
pub fn set_seats(options: [u8; 2]) -> bool {
    let news = seats() != options;
    SEATS[0].store(options[0], Ordering::Relaxed);
    SEATS[1].store(options[1], Ordering::Relaxed);
    news
}
/// for LIVI's seat services (gen_vspi.sh): 1025 driver, 1029 passenger
fn service_steps(iid: i64) -> (i64, i64) {
    seat_steps(seats()[usize::from(iid != 1025)])
}
pub fn has_seat(iid: i64) -> bool {
    service_steps(iid) != (0, 0)
}
pub fn seat_lowest(iid: i64) -> f64 {
    -service_steps(iid).1 as f64
}
pub fn seat_highest(iid: i64) -> f64 {
    service_steps(iid).0 as f64
}

pub const IDS: [u32; 7] = [0x0E03_8001, 0x0E03_8201, 0x0E03_8301, 0x0E03_8401, 0x496, 0x475, 0x414];
/// the blower's last step on the panel, as the car sends it
const BLOWER_MAX: u8 = 9;
const LO: f64 = 16.0;
const HI: f64 = 28.0;

#[derive(Clone, Default, PartialEq, Debug)]
pub struct Frames {
    raw: [Option<[u8; 8]>; 7],
    /// the set temperatures survive "climate off", which blanks them
    driver: Option<f64>,
    passenger: Option<f64>,
    /// the last temperature frame that was not blank
    shown: Option<[u8; 8]>,
}

fn temperature(raw: u8) -> Option<f64> {
    match raw {
        1 => Some(LO),
        254 => Some(HI),
        6..=26 => Some(14.0 + f64::from(raw) / 2.0),
        _ => None,
    }
}

fn two_steps(option: Option<u8>) -> bool {
    matches!(option, Some(1 | 3 | 5))
}

impl Frames {
    /// true when the frame is one of ours and changed
    pub fn take(&mut self, id: u32, data: &[u8]) -> bool {
        let Some(n) = IDS.iter().position(|i| *i == id) else {
            return false;
        };
        let mut d = [0u8; 8];
        let len = data.len().min(8);
        // a shortened frame would read as zeros
        if len < if n < 4 || n == 6 { 8 } else { 1 } {
            return false;
        }
        d[..len].copy_from_slice(&data[..len]);
        if n < 4 {
            d[..3].fill(0);
        }
        // the rest of this frame is not ours and may change all the time
        if n == 6 {
            d = [0, 0, 0, 0, 0, 0, 0, d[7] & 3];
        }
        if self.raw[n] == Some(d) {
            return false;
        }
        self.raw[n] = Some(d);
        if n == 0 {
            self.driver = temperature(d[3]).or(self.driver);
            self.passenger = temperature(d[5]).or(self.passenger);
            if d[3] != 0 {
                self.shown = Some(d);
            }
        }
        true
    }

    fn field(&self, n: usize, byte: usize, bit: u8, len: u8) -> Option<u8> {
        self.raw[n].map(|d| (d[byte] >> bit) & (0xFFu8 >> (8 - len)))
    }

    pub fn vent_mode(&self) -> Option<u8> {
        self.field(1, 3, 0, 4)
    }

    /// the climate is on when it shows a temperature or blows; None: neither frame seen yet
    fn on(&self) -> Option<bool> {
        let shown = self.field(0, 3, 0, 8);
        let blower = self.field(3, 3, 0, 4);
        if shown.is_none() && blower.is_none() {
            return None;
        }
        Some(shown.is_some_and(|t| t != 0 && t != 255) || blower.is_some_and(|b| b > 0))
    }

    /// SeatOptSta, driver and passenger; None for a seat not heard, and for all as long as the climate frames
    /// of a third-generation car are missing (the 11-bit ids may be something else on another car)
    pub fn seat_options(&self) -> [Option<u8>; 2] {
        if self.raw[1].is_none() || self.raw[2].is_none() {
            return [None, None];
        }
        [4, 5].map(|n| self.field(n, 0, 0, 3).filter(|o| *o != UNKNOWN))
    }

    /// the values for VehicleState::set_climate; only what the car said
    pub fn climate(&self) -> Map<String, Value> {
        let mut c = Map::new();
        let mut put = |k: &str, v: Option<Value>| {
            if let Some(v) = v {
                c.insert(k.into(), v);
            }
        };
        let on = self.on();
        // nothing heard yet: "off" rather than an invented temperature
        put("on", Some(json!(on.unwrap_or(false))));
        // the car has no MAX A/C of its own: it is the panel's lowest
        // temperature (17 C on the IONIQ 6, no LO), A/C and the last blower step together
        let max = self.driver.is_some_and(|t| t <= 17.0) && self.field(1, 6, 0, 2) == Some(1) && self.field(3, 3, 0, 4) == Some(BLOWER_MAX);
        put("maxAc", Some(json!(max && on == Some(true))));
        put("driverTargetC", self.driver.map(|t| json!(t)));
        put("passengerTargetC", self.passenger.map(|t| json!(t)));
        put("zonesSynced", self.field(2, 3, 4, 2).map(|v| json!(v == 1)));
        put("fanLevel", self.field(3, 3, 0, 4).map(|b| match b {
            0 => json!(0),
            b => json!((b - 1).max(1)),
        }));
        let auto = self.field(1, 5, 2, 2).map(|v| v == 1);
        put("auto", auto.map(|v| json!(v)));
        put("fanAuto", auto.map(|v| json!(v)));
        put("ac", self.field(1, 6, 0, 2).map(|v| json!(v == 1)));
        put("recirculation", match self.field(1, 6, 2, 2) {
            Some(1) => Some(json!(true)),
            Some(2) => Some(json!(false)),
            _ => None,
        });
        if let Some(mode) = self.field(1, 3, 0, 4) {
            // two buttons in CarPlay, one function in the car
            put("maxDefrost", Some(json!(mode == 5)));
            put("frontWindowHeating", Some(json!(i32::from(mode == 5))));
            put("ventsAuto", Some(json!(mode == 0)));
            let vents = match mode {
                1 => Some((false, true, false)),
                2 => Some((false, true, true)),
                3 => Some((false, false, true)),
                4 => Some((true, false, true)),
                5 => Some((true, false, false)),
                _ => None,
            };
            if let Some((up, mid, low)) = vents {
                put("ventUpper", Some(json!(up)));
                put("ventMiddle", Some(json!(mid)));
                put("ventLower", Some(json!(low)));
            }
        }
        put("rearWindowHeating", match self.field(6, 7, 0, 2) {
            Some(s @ 0..=1) => Some(json!(s)),
            _ => None,
        });
        for (n, key) in [(4, "driverSeatHeating"), (5, "passengerSeatHeating")] {
            put(key, match self.field(n, 0, 3, 4) {
                Some(2) => Some(json!(0)),
                // a two-step seat only knows high and low (the stock screen's button goes 8, 6, off)
                Some(s @ 6..=8) if two_steps(self.field(n, 0, 0, 3)) => Some(json!(if s == 6 { 1 } else { 2 })),
                Some(s @ 3..=5) if two_steps(self.field(n, 0, 0, 3)) => Some(json!(if s == 3 { -1 } else { -2 })),
                Some(s @ 6..=8) => Some(json!(s - 5)),
                Some(s @ 3..=5) => Some(json!(2 - i32::from(s))),
                _ => None,
            });
        }
        c
    }

    /// one "ID#hex" per frame seen: the log line, and the copy in /run that survives a restart
    pub fn dump(&self) -> String {
        let hex = |d: &[u8; 8]| d.iter().map(|b| format!("{b:02X}")).collect::<String>();
        let blanked = self.shown.filter(|_| self.shown != self.raw[0]);
        // loaded in this order, the blank frame comes last
        std::iter::once((&IDS[0], &blanked))
            .chain(IDS.iter().zip(&self.raw))
            .filter_map(|(id, d)| Some(format!("{id:X}#{}", hex(d.as_ref()?))))
            .collect::<Vec<_>>()
            .join(" ")
    }

    pub fn load(&mut self, text: &str) {
        for frame in text.split_whitespace() {
            if let Some((id, d)) = parse(frame) {
                self.take(id, &d);
            }
        }
    }
}

pub fn parse(frame: &str) -> Option<(u32, Vec<u8>)> {
    let (id, hex) = frame.split_once('#')?;
    let data = (0..hex.len() / 2)
        .map(|i| u8::from_str_radix(hex.get(2 * i..2 * i + 2)?, 16).ok())
        .collect::<Option<Vec<_>>>()?;
    Some((u32::from_str_radix(id, 16).ok()?, data))
}

#[cfg(target_os = "linux")]
pub mod socket {
    use super::IDS;
    use std::io;

    const EFF: u32 = 0x8000_0000;
    const RTR: u32 = 0x4000_0000;
    const ERR: u32 = 0x2000_0000;

    /// A receive-only CAN_RAW socket on every CAN interface. There is no send function on purpose.
    /// Not bound to can0: on the unit the interfaces are flagged down for good and still receive, and a
    /// socket bound to one of them reads ENETDOWN instead of the frames (car test of 2026-12-22).
    pub struct Listener(libc::c_int);

    impl Listener {
        pub fn open() -> io::Result<Self> {
            let check = |rc: libc::c_int| if rc < 0 { Err(io::Error::last_os_error()) } else { Ok(rc) };
            unsafe {
                let s = Listener(check(libc::socket(
                    libc::AF_CAN,
                    libc::SOCK_RAW | libc::SOCK_CLOEXEC,
                    libc::CAN_RAW,
                ))?);
                let filters = IDS.map(|id| {
                    let eff = if id > 0x7FF { EFF } else { 0 };
                    let mask = if id > 0x7FF { 0x1FFF_FFFF } else { 0x7FF };
                    libc::can_filter { can_id: id | eff, can_mask: mask | EFF | RTR }
                });
                check(libc::setsockopt(
                    s.0,
                    libc::SOL_CAN_RAW,
                    libc::CAN_RAW_FILTER,
                    filters.as_ptr().cast(),
                    size_of_val(&filters) as libc::socklen_t,
                ))?;
                let mut a: libc::sockaddr_can = std::mem::zeroed();
                a.can_family = libc::AF_CAN as _;
                a.can_ifindex = 0;
                check(libc::bind(
                    s.0,
                    (&raw const a).cast(),
                    size_of::<libc::sockaddr_can>() as libc::socklen_t,
                ))?;
                Ok(s)
            }
        }

        pub fn read(&self) -> io::Result<(u32, Vec<u8>)> {
            loop {
                // struct can_frame: id u32, dlc u8, 3 pad, 8 data
                let mut f = [0u8; 16];
                let n = unsafe { libc::read(self.0, f.as_mut_ptr().cast(), f.len()) };
                if n < 0 {
                    let e = io::Error::last_os_error();
                    // an interface going down is no reason to lose the socket
                    if e.kind() == io::ErrorKind::Interrupted || e.raw_os_error() == Some(libc::ENETDOWN) {
                        std::thread::sleep(std::time::Duration::from_millis(20));
                        continue;
                    }
                    return Err(e);
                }
                let id = u32::from_ne_bytes([f[0], f[1], f[2], f[3]]);
                if n == 16 && id & (RTR | ERR) == 0 {
                    return Ok((id & 0x1FFF_FFFF, f[8..8 + usize::from(f[4].min(8))].to_vec()));
                }
            }
        }
    }

    impl Drop for Listener {
        fn drop(&mut self) {
            unsafe { libc::close(self.0) };
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn frames(text: &str) -> Frames {
        let mut f = Frames::default();
        f.load(text);
        f
    }

    #[test]
    fn nothing_heard_is_off_without_a_temperature() {
        let c = Frames::default().climate();
        assert_eq!(c["on"], json!(false));
        assert!(!c.contains_key("driverTargetC"));
    }

    // AppHomeScreen's log of 2026-12-11 07:52: 18 / 18, AUTO 1, intake 2, SYNC 1, blower 1
    #[test]
    fn auto_at_23() {
        let c = frames("E038001#0000001212121201 E038201#0000000000040800 E038301#0000001000000000 E038401#0000000100000003").climate();
        assert_eq!(c["on"], json!(true));
        assert_eq!(c["driverTargetC"], json!(23.0));
        assert_eq!(c["passengerTargetC"], json!(23.0));
        assert_eq!(c["auto"], json!(true));
        assert_eq!(c["zonesSynced"], json!(true));
        assert_eq!(c["recirculation"], json!(false));
        assert_eq!(c["fanLevel"], json!(1));
        assert_eq!(c["ventsAuto"], json!(true));
    }

    // the capture of 2026-12-21: climate switched off, frames as received on can1 (CRC included)
    #[test]
    fn switched_off_keeps_the_temperature() {
        let mut f = frames("E038001#0000001112131401 E038401#666FFF020DFF0001");
        assert_eq!(f.climate()["on"], json!(true));
        assert!(f.take(0x0E038401, &[0x25, 0x4A, 0xFF, 0x00, 0x0C, 0xFF, 0x00, 0x01]));
        assert!(f.take(0x0E038001, &[0xAD, 0xD7, 0xFF, 0, 0, 0, 0, 1]));
        assert!(f.take(0x0E038201, &[0x3C, 0x03, 0xFF, 0, 0, 0, 8, 0]));
        let c = f.climate();
        assert_eq!(c["on"], json!(false));
        assert_eq!(c["fanLevel"], json!(0));
        assert_eq!(c["driverTargetC"], json!(22.5));
        assert_eq!(c["passengerTargetC"], json!(23.5));
        // the same frame on can0, where the CRC is zero, is no change
        assert!(!f.take(0x0E038401, &[0, 0, 0, 0x00, 0x0C, 0xFF, 0x00, 0x01]));
    }

    #[test]
    fn ends_seats_and_short_frames() {
        let mut f = frames("E038001#00000001FEFE0001 496#36 475#16");
        let c = f.climate();
        assert_eq!(c["driverTargetC"], json!(LO));
        assert_eq!(c["passengerTargetC"], json!(HI));
        assert_eq!(c["driverSeatHeating"], json!(1)); // 6 << 3 | option 6
        assert_eq!(c["passengerSeatHeating"], json!(0)); // 2 << 3 | option 6
        assert!(!f.take(0x0E038001, &[0, 0, 0]));
        assert!(!f.take(0x123, &[0; 8]));
    }

    // the car on 2026-12-22: the direction button at 10, then the front defrost button
    #[test]
    fn defrost_is_mode_5() {
        assert_eq!(frames("E038201#0000000A00100800").climate()["maxDefrost"], json!(false));
        let c = frames("E038201#0000000500100900").climate();
        assert_eq!(c["maxDefrost"], json!(true));
        assert_eq!(c["ac"], json!(true));
        assert_eq!(c["ventUpper"], json!(true));
    }

    #[test]
    fn dump_loads_back() {
        let f = frames("E038001#0000001112131401 496#4600000000000000");
        assert_eq!(frames(&f.dump()), f);
        let off = frames("E038001#0000001112131401 E038001#0000000000000001 E038401#0000000000000001");
        assert_eq!(frames(&off.dump()), off);
        assert_eq!(frames(&off.dump()).climate()["driverTargetC"], json!(22.5));
        assert_eq!(off.climate()["on"], json!(false));
    }

    #[test]
    fn seat_ventilation_is_negative() {
        for (raw, level) in [("16", 0), ("1E", -1), ("26", -2), ("2E", -3), ("36", 1), ("46", 3)] {
            assert_eq!(frames(&format!("496#{raw}")).climate()["driverSeatHeating"], json!(level), "{raw}");
        }
    }

    #[test]
    fn seat_options_and_two_steps() {
        let climate = "E038201#0000000100020900 E038301#0000001000000000";
        assert_eq!(frames(&format!("{climate} 496#16 475#12")).seat_options(), [Some(6), Some(2)]);
        assert_eq!(frames("496#16 475#12").seat_options(), [None, None]);
        assert_eq!(frames(&format!("{climate} 496#17")).seat_options(), [None, None]);
        for (raw, level) in [("45", 2), ("35", 1), ("15", 0), ("2D", -2), ("1D", -1)] {
            assert_eq!(frames(&format!("496#{raw}")).climate()["driverSeatHeating"], json!(level), "{raw}");
        }
        assert_eq!([0, 1, 2, 3, 4, 5, 6, 7].map(seat_steps), [(0, 0), (2, 0), (3, 0), (0, 2), (0, 3), (2, 2), (3, 3), (3, 0)]);
    }
}
