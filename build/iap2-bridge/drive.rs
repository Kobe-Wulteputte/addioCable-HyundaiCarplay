// SPDX-License-Identifier: GPL-3.0-or-later
//! "Drive data (beta)": rows of the Car page with what IONIQ Tools works out from CAN (fuel, times, forces).
//! Nothing is decoded here. IONIQ Tools replaces FILE whole, at most once a second, and removes it when the
//! feature is off. Lines are `key=value`, any of them may be missing:
//!   up        /proc/uptime when it was written, in 1/100 s: tells an abandoned file from a live one
//!   lh, l100  fuel now in l/h and l/100 km (the second only while driving)
//!   trip_l, trip_cost, cur          fuel of this drive, its cost and the currency
//!   t100, t80120                    last 0-100 and 80-120 km/h, s
//!   axmax, axmin, aymax             strongest acceleration, braking (negative) and cornering, m/s2
//!   brakes, accels                  how many hard ones
//! `ax` and `ay`, the forces of this moment, are not shown: rows of text are no gauge.

use crate::vehicle_state::{RowKind, SettingRow};
use std::io::Read;

pub const FILE: &str = "/run/ioniqapp/drive-data";
/// The id of a row every car has: the description holds it as plain ASCII when the rows are in it
const MARK: &str = "drive_sprint";
const FILE_MAX: u64 = 4096;
/// 1/100 s. Written once a second, so five missed writes.
const OLD: i64 = 500;
const G: f64 = 9.80665;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Drive {
    lh: Option<f64>,
    l100: Option<f64>,
    trip_l: Option<f64>,
    trip_cost: Option<f64>,
    cur: Option<String>,
    t100: Option<f64>,
    t80120: Option<f64>,
    axmax: Option<f64>,
    axmin: Option<f64>,
    aymax: Option<f64>,
    brakes: Option<f64>,
    accels: Option<f64>,
}

/// Plain decimals only ("nan", "inf", "1e9" and "+1" are parsed by Rust, but nobody writes them here)
fn number(raw: &str, min: f64, max: f64) -> Option<f64> {
    if raw.is_empty() || raw.len() > 16 || !raw.bytes().all(|b| b.is_ascii_digit() || b == b'.' || b == b'-') {
        return None;
    }
    // + 0.0: no "-0.0"
    raw.parse::<f64>().ok().filter(|v| (min..=max).contains(v)).map(|v| v + 0.0)
}

fn currency(raw: &str) -> Option<String> {
    let good = |c: char| c.is_alphabetic() || "$€£¥₺₴₽₹".contains(c);
    ((1..=4).contains(&raw.chars().count()) && raw.chars().all(good)).then(|| raw.into())
}

impl Drive {
    /// None when the text is not from the last seconds. `now` in 1/100 s of uptime. A bad value is left out alone.
    pub fn parse(text: &str, now: i64) -> Option<Self> {
        let mut d = Self::default();
        let mut up = None;
        for (k, v) in text.lines().filter_map(|l| l.split_once('=')) {
            let (k, v) = (k.trim(), v.trim());
            match k {
                "up" => up = v.parse::<i64>().ok(),
                "lh" => d.lh = number(v, 0.0, 200.0),
                "l100" => d.l100 = number(v, 0.0, 200.0),
                "trip_l" => d.trip_l = number(v, 0.0, 1000.0),
                "trip_cost" => d.trip_cost = number(v, 0.0, 1_000_000.0),
                "cur" => d.cur = currency(v),
                "t100" => d.t100 = number(v, 0.5, 300.0),
                "t80120" => d.t80120 = number(v, 0.5, 300.0),
                "axmax" => d.axmax = number(v, 0.0, 30.0),
                "axmin" => d.axmin = number(v, -30.0, 0.0),
                "aymax" => d.aymax = number(v, -30.0, 30.0),
                "brakes" => d.brakes = number(v, 0.0, 9999.0),
                "accels" => d.accels = number(v, 0.0, 9999.0),
                _ => {}
            }
        }
        // a little ahead is the time between reading the clock and reading the file
        (-100..=OLD).contains(&now.checked_sub(up?)?).then_some(d)
    }

    pub fn read() -> Option<Self> {
        Self::read_from(FILE, uptime()?)
    }

    fn read_from(path: &str, now: i64) -> Option<Self> {
        // a pipe in its place would stop the whole program
        if !std::fs::symlink_metadata(path).ok()?.is_file() {
            return None;
        }
        let mut raw = Vec::new();
        std::fs::File::open(path).ok()?.take(FILE_MAX + 1).read_to_end(&mut raw).ok()?;
        if raw.len() as u64 > FILE_MAX {
            return None;
        }
        Self::parse(&String::from_utf8_lossy(&raw), now)
    }

    /// (row, text) of every row, "-" for what is not known
    pub fn lines(&self) -> [(&'static str, String); 5] {
        let unit = |v: Option<f64>, digits: usize, unit: &str| v.map(|v| format!("{v:.digits$}{unit}"));
        let dash = |v: Option<String>| v.unwrap_or_else(|| "-".into());
        // several values in one row, a single "-" when there is none
        let join = |v: &[Option<String>]| {
            if v.iter().all(Option::is_none) {
                return "-".to_string();
            }
            v.iter().map(|t| t.as_deref().unwrap_or("-")).collect::<Vec<_>>().join(" · ")
        };
        let cost = self.trip_cost.map(|c| match &self.cur {
            Some(cur) => format!("{c:.2} {cur}"),
            None => format!("{c:.2}"),
        });
        let trip = match (unit(self.trip_l, 1, " l"), cost) {
            (Some(l), None) => l,
            (l, cost) => join(&[l, cost]),
        };
        let g = |v: Option<f64>| unit(v.map(|v| v.abs() / G), 2, " g");
        [
            ("drive_fuel", dash(unit(self.l100, 1, " l/100 km").or_else(|| unit(self.lh, 1, " l/h")))),
            ("drive_trip", trip),
            (MARK, join(&[unit(self.t100, 1, " s"), unit(self.t80120, 1, " s")])),
            ("drive_force", join(&[g(self.axmin), g(self.axmax), g(self.aymax)])),
            ("drive_hard", join(&[unit(self.brakes, 0, ""), unit(self.accels, 0, "")])),
        ]
    }
}

fn uptime() -> Option<i64> {
    let raw = std::fs::read_to_string("/proc/uptime").ok()?;
    Some((raw.split_whitespace().next()?.parse::<f64>().ok()? * 100.0) as i64)
}

/// Whether the description in this file (what the phone gets in /info) has the rows; None without a file
pub fn described(info: &str) -> Option<bool> {
    let raw = std::fs::read(info).ok()?;
    Some(raw.windows(MARK.len()).any(|w| w == MARK.as_bytes()))
}

/// Section, fuel now, fuel and cost, 0-100 and 80-120, forces, counts
fn labels(lang: &str) -> [&'static str; 6] {
    match lang {
        "de" => ["Fahrdaten (Beta)", "Verbrauch jetzt", "Diese Fahrt (Kraftstoff · Kosten)", "0-100 · 80-120 km/h", "Max. Bremsen · Beschl. · Kurve", "Starkes Bremsen · Beschleunigen"],
        "fr" => ["Données de conduite (bêta)", "Consommation instantanée", "Ce trajet (carburant · coût)", "0-100 · 80-120 km/h", "Max. freinage · accél. · virage", "Freinages · accélérations brusques"],
        "it" => ["Dati di guida (beta)", "Consumo attuale", "Questo viaggio (carburante · costo)", "0-100 · 80-120 km/h", "Max frenata · accel. · curva", "Frenate · accelerazioni brusche"],
        "sv" => ["Kördata (beta)", "Förbrukning nu", "Denna resa (bränsle · kostnad)", "0-100 · 80-120 km/h", "Max broms · accel. · kurva", "Hårda inbromsningar · accelerationer"],
        "tr" => ["Sürüş verileri (beta)", "Anlık tüketim", "Bu sürüş (yakıt · maliyet)", "0-100 · 80-120 km/h", "Maks. fren · hızlanma · viraj", "Sert fren · sert hızlanma"],
        "pl" => ["Dane z jazdy (beta)", "Spalanie teraz", "Ta jazda (paliwo · koszt)", "0-100 · 80-120 km/h", "Maks. hamowanie · przysp. · zakręt", "Ostre hamowania · przyspieszenia"],
        "es" => ["Datos de conducción (beta)", "Consumo actual", "Este viaje (combustible · coste)", "0-100 · 80-120 km/h", "Máx. frenada · acel. · curva", "Frenadas · aceleraciones bruscas"],
        "sk" => ["Údaje o jazde (beta)", "Spotreba teraz", "Táto jazda (palivo · cena)", "0-100 · 80-120 km/h", "Max. brzdenie · zrýchl. · zákruta", "Prudké brzdenia · zrýchlenia"],
        "da" => ["Kørselsdata (beta)", "Forbrug nu", "Denne tur (brændstof / pris)", "0-100 / 80-120 km/t", "Maks. bremsning / accel. / sving", "Hårde opbremsninger / accelerationer"],
        _ => ["Drive data (beta)", "Fuel now", "This drive (fuel · cost)", "0-100 · 80-120 km/h", "Max braking · accel. · cornering", "Hard braking · acceleration"],
    }
}

/// Most useful first: a car whose page is full has no room for the last one (patch_livi_vs.py, with_beta_settings)
pub fn rows(lang: &str, fuel: bool) -> Vec<SettingRow> {
    let l = labels(lang);
    let row = |id: &str, n: usize, symbol: &str| SettingRow {
        id: id.into(),
        label: l[n].into(),
        symbol: symbol.into(),
        section: l[0].into(),
        kind: RowKind::Line("-".into()),
    };
    let mut v = Vec::new();
    if fuel {
        v.push(row("drive_fuel", 1, "fuelpump"));
        v.push(row("drive_trip", 2, "road.lanes"));
    }
    v.push(row(MARK, 3, "stopwatch"));
    v.push(row("drive_force", 4, "gauge"));
    v.push(row("drive_hard", 5, "exclamationmark.triangle"));
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    const FULL: &str = "up=100000\nax=0.3\nay=-0.1\naxmax=3.1\naxmin=-6.2\naymax=4.4\nt100=9.84\nt80120=7.1\nlh=7.4\nl100=6.44\ntrip_l=3.21\ntrip_cost=19.4\ncur=PLN\nbrakes=3\naccels=1\n";

    fn line(text: &str, row: &str) -> String {
        let d = Drive::parse(text, 100_050).unwrap();
        d.lines().into_iter().find(|(r, _)| *r == row).unwrap().1
    }

    #[test]
    fn a_whole_file() {
        assert_eq!(line(FULL, "drive_fuel"), "6.4 l/100 km");
        assert_eq!(line(FULL, "drive_trip"), "3.2 l · 19.40 PLN");
        assert_eq!(line(FULL, "drive_sprint"), "9.8 s · 7.1 s");
        assert_eq!(line(FULL, "drive_force"), "0.63 g · 0.32 g · 0.45 g");
        assert_eq!(line(FULL, "drive_hard"), "3 · 1");
    }

    #[test]
    fn missing_keys() {
        assert_eq!(line("up=100000\nlh=0.93\n", "drive_fuel"), "0.9 l/h");
        assert_eq!(line("up=100000\ntrip_l=1\n", "drive_trip"), "1.0 l");
        assert_eq!(line("up=100000\ntrip_l=1\ntrip_cost=5\n", "drive_trip"), "1.0 l · 5.00");
        assert_eq!(line("up=100000\nt80120=7\n", "drive_sprint"), "- · 7.0 s");
        assert!(Drive::parse("up=100000\n", 100_000).unwrap().lines().iter().all(|(_, t)| t == "-"));
    }

    #[test]
    fn only_a_live_file_counts() {
        for (now, live) in [(100_000, true), (100_500, true), (100_501, false), (99_900, true), (99_899, false), (0, false)] {
            assert_eq!(Drive::parse(FULL, now).is_some(), live, "{now}");
        }
        for text in ["", "lh=1\n", "up=\nlh=1\n", "up=abc\nlh=1\n", "up=nan\n", "up=-9223372036854775808\n", "up=99999999999999999999\n"] {
            assert!(Drive::parse(text, 100_000).is_none(), "{text:?}");
        }
    }

    #[test]
    fn garbage_is_left_out() {
        for v in ["nan", "NaN", "inf", "-inf", "1e2", "+5", "-5", "", " ", "5,1", "--5", "5.5.5", "201", "0x5", "5;reboot", "11111111111111111"] {
            assert_eq!(line(&format!("up=100000\nl100={v}\nt100=9\n"), "drive_fuel"), "-", "{v:?}");
        }
        for v in ["", "12", "<b>", "a\u{7}", "zlotys", "|"] {
            assert_eq!(line(&format!("up=100000\ntrip_cost=5\ncur={v}\n"), "drive_trip"), "- · 5.00", "{v:?}");
        }
        assert_eq!(line("up=100000\ntrip_cost=5\ncur=zł\n", "drive_trip"), "- · 5.00 zł");
        assert_eq!(line("=\n===\nup=100000\r\n\0\u{fffd}\nlh = 2 \n", "drive_fuel"), "2.0 l/h");
        assert_eq!(line("up=100000\nl100=-0.0\n", "drive_fuel"), "0.0 l/100 km");
        // braking is negative, acceleration is not
        assert_eq!(line("up=100000\naxmin=6\naxmax=-3\naymax=-4.9\n", "drive_force"), "- · - · 0.50 g");
    }

    #[test]
    fn odd_files() {
        let dir = std::env::temp_dir().join(format!("iap2vs-drive-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("drive-data");
        let p = path.to_str().unwrap();
        assert!(Drive::read_from(p, 100_000).is_none());
        assert!(Drive::read_from(dir.to_str().unwrap(), 100_000).is_none());
        std::fs::write(&path, FULL).unwrap();
        assert!(Drive::read_from(p, 100_000).is_some());
        std::fs::write(&path, format!("{FULL}{}", "x".repeat(5000))).unwrap();
        assert!(Drive::read_from(p, 100_000).is_none());
        std::fs::write(&path, [b"up=100000\nlh=1\n".as_slice(), &[0xff, 0xfe, 0]].concat()).unwrap();
        assert!(Drive::read_from(p, 100_000).is_some());
        #[cfg(unix)]
        {
            std::fs::remove_file(&path).unwrap();
            let c = std::ffi::CString::new(p).unwrap();
            assert_eq!(unsafe { libc::mkfifo(c.as_ptr(), 0o600) }, 0);
            assert!(Drive::read_from(p, 100_000).is_none());
        }
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
