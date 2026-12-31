// radio.rs - the car's own FM tuner for CarPlay Ultra's Radio app (#147).
//
// The MCU reports the tuner all the time, also while CarPlay plays: about every 3 s one message for each
// station it knows, and one for the tuned station whenever its name changes. micommanager passes them on as
// D-Bus signals with one byte array (com.lge.car.micom.radio and .tmc). Seen in MCU< lines of CAN logs
// (Gen5W_L EU, a 2D car):
//   0x0329  17 B  <can be received> <number> <10 kHz, 2 B> <quality> <PI, 2 B> <PTY> <flags> <name, 8 B>
//            2 B  a0|a1 00: a new round starts
//   0x0323  18 B  <0|1 = FM> <preset, ff = none> <10 kHz, 2 B> <state> <?> <PTY> <PI, 2 B> <name, 8 B> <?>
//                 state 9 without the name: the car goes to another source, but it also comes while FM starts
//            5 B  <2 = AM> <preset> <kHz, 2 B> <state>
//   0x0333  66 B  RDS radio text, 64 characters, <PI, 2 B>
// Seen as NotifyStationListUpdate, NotifyRadioFreqUpdate and NotifyRDSTextUpdateEvent; told apart by length and
// content. What plays is in com.lge.car.micom.audio NotifyAudioMainCHChange: <source> 00 ff, 10 = FM, 12 = AM,
// c0 = DAB, 4c = CarPlay. The tuner alone does not tell: from FM to DAB it often says nothing.
//
// AppEURadio, the car's radio app for FM and DAB, says on the session bus what it shows (signalCallbackFromApp, see
// App): the name, the radio text and the picture of the station. For DAB this is the only source.
//
// A station chosen on the phone goes the way of the car's own radio app. FM plays: 0x0120 SetRadioFreqChange
// 10 <PI, 2 B> ff <10 kHz, 2 B>. Something else plays: 0x0128 SetRadioBandFreqChange 10 00 <10 kHz, 2 B> 03 <PI, 2 B>,
// then the sound. micommanager takes these only from programs it knows by name and answers "ok" to all others without
// doing anything, so they are sent by /tmp/CANService, as the climate commands are. ApplicationManager starts the radio
// app without its screen (after the start of the car, or when CarPlay gives the sound back) with
// audio_play_request(reason 0, avmode, 0), and so does start() here.
// There is no known list of the DAB stations and no way to choose one: only the one the car has, and the next.

use crate::vehicle_state::{Radio, RadioBand, RadioCommand, RadioSource, RadioStation};
use crate::radio_logo;
use std::collections::{BTreeMap, HashMap};
use std::time::{Duration, Instant};

const STATION_LEN: usize = 17;
const TUNED_LEN: usize = 18;
const TEXT_LEN: usize = 66;
/// The MCU repeats its list every 3 s, but micommanager sent each station only every 30 s in a car, and none
/// at all while AM played. A station that stays away for much longer goes from the list.
const GONE: Duration = Duration::from_secs(150);
/// A radio text ("now playing") comes again every 10 to 50 s. One from before that is about the song before.
const TEXT_OLD: Duration = Duration::from_secs(120);
/// The tuned station says something at least every 30 s (its name, or the name again).
const SILENT: Duration = Duration::from_secs(60);
/// Another frequency of the same programme has to be this much better to replace the shown one.
const BETTER: u8 = 8;
const MAX_NAMES: usize = 24;
/// The source numbers in the car's signals, also used as avmode
pub const FM: u16 = 16;
pub const DAB: u16 = 192;
/// From the request to the sound: 0.1 to 0.5 s in the car's own app
const START_LIMIT: Duration = Duration::from_secs(5);
/// The radio app may go to its last station first
const SETTLE: Duration = Duration::from_millis(1000);
/// Logos the car has saved, a PNG for each programme with the PI as its name
const LOGOS: &str = "/rw_data/app_data/common/coverart/radio";
const LOGO_AGAIN: Duration = Duration::from_secs(60);
/// All logos of one list together
const LOGOS_MAX: usize = 768 * 1024;
/// The tuner answers in some ms
const TUNE_LIMIT: Duration = Duration::from_millis(1500);
/// Faceplate seek keys in AppEURadio (`DABAppEngine::onSeekTrackEvent`: `0x137` = Prev, `0x138` = Next).
const KEY_PREV: i32 = 311;
const KEY_NEXT: i32 = 312;

#[derive(Clone, Debug)]
struct Heard {
    pi: u16,
    quality: u8,
    at: Instant,
}

#[derive(Clone, Debug)]
struct Tuned {
    khz: u32,
    pi: u16,
    at: Instant,
}

/// Names of one programme with how often each was seen. Many stations write texts with their name.
#[derive(Default)]
struct Names {
    seen: Vec<(String, u32)>,
    shown: String,
}

impl Names {
    fn add(&mut self, name: String) {
        if name.is_empty() {
            return;
        }
        if let Some((_, n)) = self.seen.iter_mut().find(|(n, _)| *n == name) {
            *n = n.saturating_add(1);
        } else if self.seen.len() < MAX_NAMES {
            self.seen.push((name.clone(), 1));
        }
        let count = |of: &str| self.seen.iter().find(|(n, _)| n == of).map_or(0, |(_, c)| *c);
        if self.shown.is_empty() || count(&name) > count(&self.shown).saturating_mul(2) {
            self.shown = name;
        }
    }

    fn count(&self) -> u32 {
        self.seen.iter().find(|(n, _)| *n == self.shown).map_or(0, |(_, c)| *c)
    }

    /// The station writes texts with its name, so none of them is its name for sure
    fn unclear(&self) -> bool {
        let all: u32 = self.seen.iter().map(|(_, c)| c).sum();
        all >= 6 && self.count() * 2 < all
    }
}

/// What AppEURadio shows. u32 words, then all texts one after the other without an end mark:
/// 0: 7 = the FM/DAB app, 7: band (0 = DAB, 1 = FM), 12..30: lengths of the texts, 14 = the station, 18 = the path of
/// its picture, 20 = the radio text. The station is first; the picture and the radio text are the last two.
#[derive(Clone, Debug, PartialEq)]
pub struct App {
    dab: bool,
    name: String,
    logo: Option<String>,
    text: String,
}

impl App {
    pub fn read(p: &[u8]) -> Option<Self> {
        const TEXTS: usize = 30 * 4;
        let word = |n: usize| p.get(n * 4..n * 4 + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize);
        if p.len() < TEXTS || word(0)? != 7 || word(7)? > 1 {
            return None;
        }
        let mut sum = 0usize;
        for n in 12..30 {
            sum = sum.checked_add(word(n)?)?;
        }
        if sum != p.len() - TEXTS {
            return None;
        }
        let (name, logo, text) = (word(14)?, word(18)?, word(20)?);
        let end = p.len() - text;
        let part = |a: usize, b: usize| {
            let s = String::from_utf8_lossy(p.get(a..b).unwrap_or_default()).replace(|c: char| c.is_control(), " ");
            s.split_whitespace().collect::<Vec<_>>().join(" ")
        };
        let path = part(end.checked_sub(logo)?, end);
        let known = logo == 0 || (path.starts_with('/') && path.ends_with(".png"));
        Some(Self {
            dab: word(7)? == 0,
            name: part(TEXTS, TEXTS + name),
            logo: Some(path).filter(|_| logo > 0 && known),
            text: if known { part(end, p.len()) } else { String::new() },
        })
    }
}

/// "Artist - Title" of a radio text as (title, artist)
fn song(text: &str) -> (String, String) {
    match text.split_once(" - ") {
        Some((a, t)) if !a.trim().is_empty() && !t.trim().is_empty() => (t.trim().into(), a.trim().into()),
        _ => (text.into(), String::new()),
    }
}

/// What the pictures are looked up for (find_logos, in its own thread)
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Want {
    stations: Vec<(u16, Vec<String>)>,
    /// the pictures AppEURadio has named
    learned: BTreeMap<u16, String>,
    dab: Option<String>,
}

#[derive(Debug, Default)]
pub struct Found {
    logos: HashMap<u16, Vec<u8>>,
    names: HashMap<u16, String>,
    dab: Option<(String, Vec<u8>)>,
    pub note: String,
}

/// The pictures for the wanted stations: the one the car's app showed, one it has saved, or from its database
pub struct Finder {
    saved: String,
    pictures: String,
    db: String,
    searched: Option<radio_logo::Search>,
    from_db: HashMap<u16, (i64, String)>,
}

impl Default for Finder {
    fn default() -> Self {
        Self::new(LOGOS, radio_logo::DIR, radio_logo::DB_DIR)
    }
}

impl Finder {
    fn new(saved: &str, pictures: &str, db: &str) -> Self {
        Self { saved: saved.into(), pictures: pictures.into(), db: db.into(), searched: None, from_db: HashMap::new() }
    }

    pub fn find(&mut self, want: &Want) -> Found {
        let mut f = Found::default();
        let number = |p: &str| p.rsplit('/').next()?.strip_suffix(".png")?.parse::<i64>().ok();
        let search = radio_logo::Search {
            wanted: want.stations.clone(),
            known: want
                .learned
                .iter()
                .filter(|(_, p)| p.contains("euradiodb"))
                .filter_map(|(pi, p)| Some((*pi, number(p)?)))
                .collect(),
        };
        if !search.wanted.is_empty() && self.searched.as_ref() != Some(&search) {
            match radio_logo::find(&self.db, &search) {
                Ok(r) => {
                    f.note = format!("{} of {} stations in the car's database", r.len(), search.wanted.len());
                    self.from_db = r;
                }
                Err(e) => f.note = format!("logo database: {e}"),
            }
            self.searched = Some(search);
        }
        let mut size = 0;
        for (pi, _) in &want.stations {
            let from_db = self.from_db.get(pi);
            let paths = [
                want.learned.get(pi).cloned(),
                Some(format!("{}/{pi:04x}.png", self.saved)),
                Some(format!("{}/{pi:04X}.png", self.saved)),
                from_db.map(|(n, _)| format!("{}/{n}.png", self.pictures)),
            ];
            if let Some(b) = paths.into_iter().flatten().find_map(|p| radio_logo::load(&p))
                && size + b.len() <= LOGOS_MAX
            {
                size += b.len();
                f.logos.insert(*pi, b);
            }
            if let Some((_, name)) = from_db.filter(|(_, n)| !n.is_empty()) {
                f.names.insert(*pi, name.clone());
            }
        }
        f.dab = want.dab.as_ref().and_then(|p| {
            // the app's own name for the folder of the saved ones
            let saved = || format!("{}/{}", self.saved, p.rsplit('/').next().unwrap_or_default());
            Some((p.clone(), radio_logo::load(p).or_else(|| radio_logo::load(&saved()))?))
        });
        f.note += &format!("{}{} logos", if f.note.is_empty() { "" } else { ", " }, f.logos.len());
        f
    }
}

#[derive(Default)]
pub struct Fm {
    heard: BTreeMap<u32, Heard>,
    names: HashMap<u16, Names>,
    shown_at: HashMap<u16, u32>,
    tuned: Option<Tuned>,
    /// the last frequency, also while something else plays
    last: Option<u32>,
    /// the last radio text and its programme. It also comes while another source plays.
    text: Option<(u16, String, Instant)>,
    /// what the car plays, once it has told
    source: Option<u16>,
    /// the last of FM and DAB that played: Play starts it again
    dab: bool,
    app: Option<App>,
    /// the last DAB station: name and picture
    dab_station: Option<(String, Option<String>)>,
    learned: BTreeMap<u16, String>,
    logos: HashMap<u16, Vec<u8>>,
    full_names: HashMap<u16, String>,
    dab_logo: Option<(String, Vec<u8>)>,
    asked: Option<(Want, Instant)>,
    pub paused: bool,
}

/// A station of the FM tuner. The PI is 0 when nothing is known about the frequency.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Station {
    pub khz: u32,
    pub pi: u16,
}

/// What to send for a wish of the phone
#[derive(Clone, Debug, PartialEq)]
pub enum Go {
    /// FM plays already
    Tune(Station),
    /// bring the sound of this source over, after this station of the tuner
    Start(u16, Option<Station>),
    NextDab,
    PrevDab,
    Pause,
    Resume,
}

fn khz(p: &[u8]) -> Option<u32> {
    let f = u32::from(u16::from_be_bytes([p[0], p[1]])) * 10;
    (87_500..=108_000).contains(&f).then_some(f)
}

/// RDS text: what is not ASCII is left out (the car's character set for these is not known).
fn text(p: &[u8]) -> String {
    let s: String = p.iter().map(|&b| if (0x20..0x7f).contains(&b) { b as char } else { ' ' }).collect();
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn label(khz: u32) -> String {
    let (mhz, rest) = (khz / 1000, khz % 1000 / 10);
    if rest % 10 == 0 { format!("{mhz}.{}", rest / 10) } else { format!("{mhz}.{rest:02}") }
}

impl Fm {
    /// One signal of the tuner. False when it is none of the known ones.
    pub fn take(&mut self, p: &[u8], now: Instant) -> bool {
        match p.len() {
            STATION_LEN if p[0] <= 1 => {
                let Some(f) = khz(&p[2..4]) else { return false };
                let pi = u16::from_be_bytes([p[5], p[6]]);
                self.names.entry(pi).or_default().add(text(&p[9..17]));
                if p[0] == 1 {
                    self.heard.insert(f, Heard { pi, quality: p[4], at: now });
                }
                true
            }
            5 if p[0] == 2 => {
                self.tuned = None;
                true
            }
            TUNED_LEN if p[0] <= 1 => {
                let Some(f) = khz(&p[2..4]) else { return false };
                let mut pi = u16::from_be_bytes([p[7], p[8]]);
                if pi != 0 && p[4] == 9 && p[9..17] == [0; 8] && self.source != Some(FM) {
                    self.tuned = None;
                    return true;
                }
                // just tuned, no RDS yet
                if pi == 0 {
                    pi = self.heard.get(&f).map_or(0, |h| h.pi);
                }
                self.names.entry(pi).or_default().add(text(&p[9..17]));
                self.last = Some(f);
                self.tuned = Some(Tuned { khz: f, pi, at: now });
                self.learn();
                true
            }
            TEXT_LEN => {
                let pi = u16::from_be_bytes([p[64], p[65]]);
                // no programme: also seen at the start of the car. It must not take away a good text.
                if pi != 0 {
                    self.text = Some((pi, text(&p[..64]), now));
                }
                true
            }
            2 => p[0] & 0xfe == 0xa0,
            _ => false,
        }
    }

    /// What the car's radio app shows. None: AM, or not a message of this kind.
    pub fn take_app(&mut self, app: Option<App>) {
        if let Some(a) = &app
            && a.dab
            && !a.name.is_empty()
        {
            let had = self.dab_station.take().filter(|(n, _)| *n == a.name).and_then(|(_, l)| l);
            self.dab_station = Some((a.name.clone(), a.logo.clone().or(had)));
        }
        self.app = app;
        self.learn();
    }

    /// The picture of the tuned station. The app may still show the one before, so the name has to fit.
    fn learn(&mut self) {
        if let (Some(a), Some(t), Some(FM)) = (&self.app, &self.tuned, self.source)
            && let Some(path) = a.logo.as_ref().filter(|_| !a.dab && t.pi != 0)
            && self.names.get(&t.pi).is_some_and(|n| n.seen.iter().any(|(n, _)| *n == a.name))
        {
            self.learned.insert(t.pi, path.clone());
        }
    }

    fn name(&self, pi: u16, f: u32) -> String {
        let n = self.names.get(&pi).filter(|n| !n.shown.is_empty());
        match (n, self.full_names.get(&pi)) {
            (Some(n), Some(full)) if n.unclear() => full.clone(),
            (Some(n), _) => n.shown.clone(),
            (None, Some(full)) => full.clone(),
            (None, None) => label(f),
        }
    }

    /// What to keep for the next start: one line for each programme, PI|picture|name
    pub fn keep(&self) -> String {
        let mut pis: Vec<u16> = self.names.iter().filter(|(_, n)| n.count() >= 5).map(|(pi, _)| *pi).collect();
        pis.extend(self.learned.keys());
        pis.sort_unstable();
        pis.dedup();
        let mut out = String::new();
        for pi in pis.into_iter().filter(|pi| *pi != 0).take(200) {
            let name = self.names.get(&pi).filter(|n| n.count() >= 5).map_or("", |n| n.shown.as_str());
            out += &format!("{pi:04x}|{}|{name}\n", self.learned.get(&pi).map_or("", String::as_str));
        }
        if let Some((name, logo)) = &self.dab_station {
            out += &format!("dab|{}|{name}\n", logo.as_deref().unwrap_or(""));
        }
        out
    }

    pub fn load(&mut self, kept: &str) {
        for l in kept.lines().take(300) {
            let mut p = l.splitn(3, '|');
            let (Some(id), Some(logo), Some(name)) = (p.next(), p.next(), p.next()) else { continue };
            let logo = Some(logo.to_string()).filter(|l| l.starts_with('/'));
            if id == "dab" {
                self.dab_station = Some((name.into(), logo));
            } else if let Ok(pi) = u16::from_str_radix(id, 16) {
                if let Some(l) = logo {
                    self.learned.insert(pi, l);
                }
                if !name.is_empty() {
                    self.names.insert(pi, Names { seen: vec![(name.into(), 5)], shown: name.into() });
                }
            }
        }
    }

    /// The pictures to look for, when something is new or some are missing for a while
    pub fn want(&mut self, now: Instant) -> Option<Want> {
        let mut pis: Vec<u16> = self.heard.values().map(|h| h.pi).filter(|pi| *pi != 0).collect();
        pis.sort_unstable();
        pis.dedup();
        let named = |pi: &u16| {
            let mut n = self.names.get(pi).map(|n| n.seen.clone()).unwrap_or_default();
            n.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
            let mut n: Vec<String> = n.into_iter().take(12).map(|(n, _)| n).collect();
            n.sort();
            n
        };
        let w = Want {
            stations: pis.iter().map(|pi| (*pi, named(pi))).collect(),
            learned: self.learned.clone(),
            dab: self.dab_station.as_ref().and_then(|(_, l)| l.clone()),
        };
        if w == Want::default() {
            return None;
        }
        if let Some((had, at)) = &self.asked {
            let same = |a: &Want| a.stations.iter().map(|s| s.0).eq(pis.iter().copied()) && a.learned == w.learned && a.dab == w.dab;
            let missing = pis.iter().any(|pi| !self.logos.contains_key(pi)) || (w.dab.is_some() && self.dab_logo.is_none());
            let more_names = had.stations.iter().zip(&w.stations).any(|(a, b)| a.1 != b.1 && !self.logos.contains_key(&b.0));
            let wait = match (same(had), more_names) {
                (false, _) => Duration::from_secs(3),
                (true, true) => Duration::from_secs(15),
                (true, false) => LOGO_AGAIN,
            };
            if (same(had) && !missing) || now.saturating_duration_since(*at) < wait {
                return None;
            }
        }
        self.asked = Some((w.clone(), now));
        Some(w)
    }

    pub fn found(&mut self, f: Found) {
        // a station that is away for a while keeps its picture
        self.logos.extend(f.logos);
        self.full_names.extend(f.names);
        self.dab_logo = f.dab.or(self.dab_logo.take());
    }

    /// The car says what it plays
    pub fn set_source(&mut self, source: u16) {
        self.source = Some(source);
        if source == FM || source == DAB {
            self.dab = source == DAB;
        }
        self.learn();
    }

    pub fn source(&self) -> Option<u16> {
        self.source
    }

    /// The tuned station, only while FM is what plays
    fn on_air(&self, now: Instant) -> Option<&Tuned> {
        let t = self.tuned.as_ref()?;
        match self.source {
            Some(FM) => Some(t),
            Some(_) => None,
            None => (now.saturating_duration_since(t.at) < SILENT).then_some(t),
        }
    }

    pub fn fm_plays(&self, now: Instant) -> bool {
        self.source.map_or_else(|| self.on_air(now).is_some(), |s| s == FM)
    }

    fn dab_plays(&self) -> bool {
        self.source == Some(DAB)
    }

    /// What to send for what the phone asked
    pub fn wish(&mut self, wish: &RadioCommand, now: Instant) -> Result<Go, &'static str> {
        let (fm, dab) = (self.fm_plays(now), self.dab_plays());
        let v = self.view(now);
        let list: Vec<u32> = v.fm.stations.iter().filter_map(|s| s.frequency).collect();
        let on = self.last;
        // from any frequency, also one that is not in the list
        let next = || on.and_then(|on| list.iter().find(|f| **f > on)).or(list.first()).copied();
        let previous = || on.and_then(|on| list.iter().rev().find(|f| **f < on)).or(list.last()).copied();
        let f = match wish {
            RadioCommand::Pause if fm || dab => return if self.paused { Err("already paused") } else { Ok(Go::Pause) },
            RadioCommand::Pause => return Err("the radio is not on"),
            RadioCommand::Play if self.paused => return Ok(Go::Resume),
            RadioCommand::Play if fm || dab => return Err("already on"),
            // the car's app has its last station
            RadioCommand::Play => return Ok(Go::Start(if self.dab { DAB } else { FM }, None)),
            RadioCommand::Source(RadioBand::Dab) | RadioCommand::Tune(RadioBand::Dab, _) => {
                self.dab = true;
                return if dab {
                    if self.paused { Ok(Go::Resume) } else { Err("already on") }
                } else {
                    Ok(Go::Start(DAB, None))
                };
            }
            RadioCommand::Source(RadioBand::Fm) => {
                self.dab = false;
                if fm {
                    return if self.paused { Ok(Go::Resume) } else { Err("already on") };
                }
                let pick = on.filter(|f| list.contains(f)).or_else(|| list.first().copied()).or(on);
                let station = pick.map(|khz| Station { khz, pi: self.heard.get(&khz).map_or(0, |h| h.pi) });
                return Ok(Go::Start(FM, station));
            }
            RadioCommand::Next if dab => return Ok(Go::NextDab),
            RadioCommand::Previous if dab => return Ok(Go::PrevDab),
            RadioCommand::Tune(RadioBand::Fm, id) => id.parse().ok().filter(|f| list.contains(f)),
            // the dial: the station next to it, or the frequency itself
            RadioCommand::TuneFrequency(f) => list
                .iter()
                .copied()
                .filter(|l| l.abs_diff(*f) <= 100)
                .min_by_key(|l| l.abs_diff(*f))
                .or(Some(f.saturating_add(50) / 100 * 100))
                .filter(|f| (87_500..=108_000).contains(f)),
            RadioCommand::Next => next(),
            RadioCommand::Previous => previous(),
        }
        .ok_or("no such station")?;
        self.dab = false;
        if fm && self.tuned.as_ref().is_some_and(|t| t.khz == f) {
            return if self.paused { Ok(Go::Resume) } else { Err("already on") };
        }
        let station = Station { khz: f, pi: self.heard.get(&f).map_or(0, |h| h.pi) };
        Ok(if fm { Go::Tune(station) } else { Go::Start(FM, Some(station)) })
    }

    /// What the phone is to show
    pub fn view(&mut self, now: Instant) -> Radio {
        self.heard.retain(|_, h| now.saturating_duration_since(h.at) < GONE);
        let tuned = self.on_air(now).cloned();

        // one entry for each programme: the tuned frequency, the one shown so far, or the best
        let mut best: BTreeMap<u16, u32> = BTreeMap::new();
        for (&f, h) in &self.heard {
            let quality = |f: &u32| self.heard.get(f).map_or(0, |h| h.quality);
            let at = best.entry(h.pi).or_insert(f);
            if h.quality > quality(at) {
                *at = f;
            }
        }
        for (pi, f) in &mut best {
            if let Some(old) = self.shown_at.get(pi)
                && let (Some(was), Some(new)) = (self.heard.get(old), self.heard.get(f))
                && was.pi == *pi
                && new.quality < was.quality.saturating_add(BETTER)
            {
                *f = *old;
            }
        }
        if let Some(t) = &tuned {
            best.insert(t.pi, t.khz);
        }
        self.shown_at = best.iter().map(|(pi, f)| (*pi, *f)).collect();

        let mut stations: Vec<RadioStation> = best
            .iter()
            .map(|(&pi, &f)| {
                let name = self.name(pi, f);
                RadioStation {
                    id: f.to_string(),
                    short_name: name.clone(),
                    name,
                    ensemble: String::new(),
                    frequency: Some(f),
                    image: self.logos.get(&pi).cloned(),
                }
            })
            .collect();
        stations.sort_by_key(|s| s.frequency);
        let dab_on = self.dab_plays();
        let dab_logo = self
            .dab_logo
            .as_ref()
            .filter(|(p, _)| self.dab_station.as_ref().is_some_and(|(_, l)| l.as_ref() == Some(p)))
            .map(|(_, b)| b.clone());
        let dab: Vec<RadioStation> = self
            .dab_station
            .iter()
            .map(|(name, _)| RadioStation {
                id: name.clone(),
                name: name.clone(),
                short_name: name.clone(),
                ensemble: String::new(),
                frequency: None,
                image: dab_logo.clone(),
            })
            .collect();

        let app = self.app.as_ref().filter(|a| a.dab == dab_on);
        let mut name = String::new();
        let mut words = String::new();
        let mut artwork = Vec::new();
        if dab_on {
            // the app's own words: the station of before is not what plays
            name = app.map(|a| a.name.clone()).or(dab.first().map(|s| s.name.clone())).unwrap_or_default();
            words = app.map(|a| a.text.clone()).unwrap_or_default();
            artwork = dab_logo.unwrap_or_default();
        } else if let Some(t) = &tuned {
            name = self.name(t.pi, t.khz);
            artwork = self.logos.get(&t.pi).cloned().unwrap_or_default();
            if let Some((pi, s, at)) = &self.text
                && t.pi == *pi
                && !s.is_empty()
                && now.saturating_duration_since(*at) < TEXT_OLD
            {
                // the same text from the app has all letters
                let same = |a: &App| a.text.chars().zip(s.chars()).filter(|(a, _)| a.is_ascii()).take(6).all(|(a, b)| a == b);
                words = app.filter(|a| !a.text.is_empty() && same(a)).map_or_else(|| s.clone(), |a| a.text.clone());
            }
        }
        let (title, artist) = if words.is_empty() { (name, String::new()) } else { song(&words) };
        Radio {
            available: !stations.is_empty() || !dab.is_empty(),
            dab: RadioSource { current: dab.first().filter(|_| dab_on).map(|s| s.id.clone()), stations: dab },
            fm: RadioSource { stations, current: tuned.as_ref().map(|t| t.khz.to_string()) },
            band: if self.dab { RadioBand::Dab } else { RadioBand::Fm },
            frequency: tuned.as_ref().map(|t| t.khz),
            title,
            artist,
            artwork,
            playing: (dab_on || self.fm_plays(now)) && !self.paused,
            ..Radio::default()
        }
    }
}

/// From the wish to the sound, and to the right station
pub struct Going {
    source: u16,
    station: Option<Station>,
    asked: Instant,
    on: Option<Instant>,
    tries: u8,
}

#[derive(Debug, PartialEq)]
pub enum Step {
    Wait,
    /// the source plays, but another station
    Tune(Station),
    Done,
    /// the car did not bring the sound of this source (`FM` or `DAB`) over
    NoSound(u16),
    /// the tuner stays where it is
    NoStation,
    /// the driver chose view or off meanwhile
    NotAllowed,
}

impl Going {
    pub fn new(source: u16, station: Option<Station>, now: Instant) -> Self {
        Self { source, station, asked: now, on: None, tries: 0 }
    }

    /// FM plays and the station was just sent
    pub fn tuning(station: Station, now: Instant) -> Self {
        Self { source: FM, station: Some(station), asked: now, on: Some(now), tries: 1 }
    }

    pub fn starts(&self) -> bool {
        self.on.is_none()
    }

    /// Another station while FM still starts
    pub fn instead(&mut self, station: Station) {
        self.station = Some(station);
    }

    pub fn step(&mut self, fm: &Fm, now: Instant) -> Step {
        let plays = if self.source == FM { fm.fm_plays(now) } else { fm.source == Some(self.source) };
        if !plays {
            // on already: then the car went somewhere else, and that is what counts
            return match self.on {
                Some(_) => Step::Done,
                None if now.saturating_duration_since(self.asked) >= START_LIMIT => Step::NoSound(self.source),
                None => Step::Wait,
            };
        }
        let since = now.saturating_duration_since(*self.on.get_or_insert(now));
        let Some(s) = self.station else { return Step::Done };
        // another frequency of the same programme is right too: the tuner may choose it
        let there = fm.tuned.as_ref().is_some_and(|t| t.khz == s.khz || (t.pi != 0 && t.pi == s.pi));
        if since < if self.tries == 0 { SETTLE } else { TUNE_LIMIT } {
            return if there && self.tries > 0 { Step::Done } else { Step::Wait };
        }
        if there {
            return Step::Done;
        }
        if self.tries >= 3 {
            return Step::NoStation;
        }
        self.tries += 1;
        self.on = Some(now);
        Step::Tune(s)
    }
}

/// What the driver allowed when the phone asked: this very setting (its file is written anew with each change), in
/// this session of the phone. View, off, another session, and full again after them end it.
#[cfg(unix)]
#[derive(Clone, Debug, PartialEq)]
pub struct Leave {
    file: (u64, i64, i64),
    session: u64,
}

/// Asked before each command, not in between: the file is small and commands are rare
#[cfg(unix)]
#[derive(Clone)]
pub struct Gate {
    file: String,
    session: std::sync::Arc<std::sync::atomic::AtomicU64>,
}

#[cfg(unix)]
impl Gate {
    pub fn new(file: &str) -> Self {
        Self { file: file.into(), session: Default::default() }
    }

    /// Only with full control. An empty file is full too; one that is missing or cannot be read is not.
    pub fn leave(&self) -> Option<Leave> {
        use std::io::Read;
        use std::os::unix::fs::MetadataExt;
        let session = self.session.load(std::sync::atomic::Ordering::SeqCst);
        let mut f = std::fs::File::open(&self.file).ok()?;
        let m = f.metadata().ok()?;
        let mut mode = String::new();
        f.read_to_string(&mut mode).ok()?;
        matches!(mode.trim(), "" | "all").then(|| Leave { file: (m.ino(), m.mtime(), m.mtime_nsec()), session })
    }

    pub fn holds(&self, leave: &Leave) -> bool {
        self.leave().as_ref() == Some(leave)
    }

    pub fn new_session(&self) {
        self.session.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }
}

/// The next step of a wish under way, None while there is nothing to do. It ends here when it is over or not allowed
/// any more.
#[cfg(unix)]
pub fn go_on(going: &mut Option<(Going, Leave)>, gate: &Gate, fm: &Fm, now: Instant) -> Option<(Step, Leave)> {
    let (g, leave) = going.as_mut()?;
    let step = g.step(fm, now);
    if step == Step::Wait {
        return None;
    }
    let leave = leave.clone();
    let step = if step == Step::Done || gate.holds(&leave) { step } else { Step::NotAllowed };
    if !matches!(step, Step::Tune(_)) {
        *going = None;
    }
    Some((step, leave))
}

/// The phone wants sound: Play, also together with a station, and no pause after it
pub fn plays(wishes: &[RadioCommand]) -> bool {
    wishes.iter().rev().find(|w| matches!(w, RadioCommand::Play | RadioCommand::Pause)) == Some(&RadioCommand::Play)
}

/// What carries the commands out
pub trait Tuner {
    fn tune(&mut self, s: Station, on: bool) -> Result<(), String>;
    fn start(&mut self, source: u16) -> Result<(), String>;
    fn next_dab(&mut self) -> Result<(), String>;
    fn prev_dab(&mut self) -> Result<(), String>;
    /// the time between station and sound in the car's own app
    fn pause(&mut self);
    fn told(&mut self, what: String, res: Result<(), String>);
}

/// One command after the other: a tap on the next station must not overtake the one before. A command may wait here
/// for the one before it, so the driver's setting is looked at again; what the car already has is not taken back.
#[cfg(unix)]
pub fn work(commands: impl IntoIterator<Item = (Go, Leave)>, gate: &Gate, car: &mut impl Tuner) {
    for (go, leave) in commands {
        if !gate.holds(&leave) {
            car.told(format!("{go:?}"), Err("not sent, not allowed any more".into()));
            continue;
        }
        match go {
            Go::Tune(s) => {
                let res = car.tune(s, true);
                car.told(format!("tuning to {} kHz", s.khz), res);
            }
            Go::Start(source, station) => {
                if let Some(s) = station {
                    let res = car.tune(s, false);
                    car.told(format!("tuning to {} kHz", s.khz), res);
                    car.pause();
                    if !gate.holds(&leave) {
                        car.told(format!("starting source {source}"), Err("not sent, not allowed any more".into()));
                        continue;
                    }
                }
                let res = car.start(source);
                car.told(format!("starting source {source}"), res);
            }
            Go::NextDab => {
                let res = car.next_dab();
                car.told("next DAB station".into(), res);
            }
            Go::PrevDab => {
                let res = car.prev_dab();
                car.told("previous DAB station".into(), res);
            }
            Go::Pause | Go::Resume => {}
        }
    }
}

/// The byte array of a signal with the signature `ay`
pub fn payload<'a>(sig: &str, body: &'a [u8]) -> Option<&'a [u8]> {
    let n = u32::from_le_bytes(body.get(..4)?.try_into().ok()?) as usize;
    if sig == "ay" { body.get(4..)?.get(..n) } else { None }
}

/// The same for signalCallbackFromApp: int32, ay, three int32
fn app_payload<'a>(sig: &str, body: &'a [u8]) -> Option<&'a [u8]> {
    if sig.starts_with("iay") { payload("ay", body.get(4..)?) } else { None }
}

/// What the tuner is told: (method, bytes). `on`: FM plays already.
fn tune_command(s: Station, on: bool) -> Option<(&'static str, Vec<u8>)> {
    if !(87_500..=108_000).contains(&s.khz) || s.khz % 10 != 0 {
        return None;
    }
    let ([a, b], [c, d]) = (((s.khz / 10) as u16).to_be_bytes(), s.pi.to_be_bytes());
    Some(if on { ("SetRadioFreqChange", vec![0x10, c, d, 0xff, a, b]) } else { ("SetRadioBandFreqChange", vec![0x10, 0, a, b, 3, c, d]) })
}

/// Send it by the program micommanager accepts
#[cfg(unix)]
pub fn tune(sender: &str, s: Station, on: bool) -> Result<(), String> {
    let out = std::process::Command::new(sender)
        .args(["tune", if on { "on" } else { "off" }, &s.khz.to_string(), &format!("{:04x}", s.pi)])
        .output()
        .map_err(|e| format!("{sender}: {e}"))?;
    if out.status.success() { Ok(()) } else { Err(String::from_utf8_lossy(&out.stderr).trim().to_string()) }
}

/// `<sender> tune on|off <kHz> <PI>`
#[cfg(unix)]
pub fn tune_here(on: &str, khz: &str, pi: &str) -> Result<(), String> {
    let s = Station { khz: khz.parse().map_err(|_| "no frequency")?, pi: u16::from_str_radix(pi, 16).map_err(|_| "no PI")? };
    let (method, p) = tune_command(s, on == "on").ok_or("not an FM frequency")?;
    send(method, &p).map_err(|e| e.to_string())
}

#[cfg(unix)]
fn send(method: &str, p: &[u8]) -> std::io::Result<()> {
    let mut body = (p.len() as u32).to_le_bytes().to_vec();
    body.extend(p);
    crate::volume::raw_bus::Bus::connect_system()?
        .call(
            &[
                (1, "o", "/Radio"),
                (2, "s", "com.lge.car.micom.radio"),
                (3, "s", method),
                (6, "s", "com.lge.car.micom"),
                (8, "g", "ay"),
            ],
            &body,
            &mut false,
        )
        .map(|_| ())
}

#[cfg(unix)]
fn radio_app(method: &str, args: &[i32]) -> Result<(), String> {
    crate::volume::raw_bus::session_call(
        "com.lge.hkmc.avn.AppEURadio",
        "/com/lge/hkmc/avn/AppEURadio",
        "com.lge.avn.appmanager.appbase",
        method,
        args,
    )
    .map(|_| ())
}

/// The next DAB station, as with the knob in the car: pressed and released
#[cfg(unix)]
pub fn next_dab() -> Result<(), String> {
    radio_app("faceplatekey", &[KEY_NEXT, 1])?;
    std::thread::sleep(Duration::from_millis(80));
    radio_app("faceplatekey", &[KEY_NEXT, 2])
}

/// The previous DAB station (`DABAppEngine::onSeekTrackEvent` `0x137`)
#[cfg(unix)]
pub fn prev_dab() -> Result<(), String> {
    radio_app("faceplatekey", &[KEY_PREV, 1])?;
    std::thread::sleep(Duration::from_millis(80));
    radio_app("faceplatekey", &[KEY_PREV, 2])
}

/// Bring the sound of FM or DAB over without the screen of the car's radio, as ApplicationManager does
#[cfg(unix)]
pub fn start(source: u16) -> Result<(), String> {
    radio_app("audio_play_request", &[0, i32::from(source), 0])
}

/// What the car plays now; its signal comes only with a change
#[cfg(target_os = "linux")]
fn ask_source() -> Option<u8> {
    crate::volume::raw_bus::session_call(
        "com.lge.hyundai.avn.appmanager",
        "/Information",
        "com.lge.avn.appmanager.info",
        "ask_appmanager_audio",
        &[],
    )
    .ok()
    .flatten()
    .and_then(|v| u8::try_from(v).ok())
}

/// The name of the signal with what the car plays
pub const SOURCE: &str = "NotifyAudioMainCHChange";

#[cfg(target_os = "linux")]
pub fn watch(on_signal: impl Fn(String, Vec<u8>) -> bool + Send + 'static) {
    use crate::volume::raw_bus::Bus;
    const FROM: [&str; 3] = ["com.lge.car.micom.radio", "com.lge.car.micom.tmc", "com.lge.car.micom.audio"];
    std::thread::spawn(move || {
        loop {
            if let Ok(mut bus) = Bus::connect_system()
                && FROM.iter().all(|i| bus.add_match(&format!("type='signal',interface='{i}'")).is_ok())
            {
                // after the matches, so no change is missed; again until ApplicationManager is there
                let mut told = false;
                let mut ask_at = Instant::now();
                loop {
                    if !told && Instant::now() >= ask_at {
                        ask_at = Instant::now() + Duration::from_secs(10);
                        if let Some(s) = ask_source() {
                            told = true;
                            if !on_signal(SOURCE.into(), vec![s, 0, 0xff]) {
                                return;
                            }
                        }
                    }
                    match bus.poll_readable(5000) {
                        Ok(false) => continue,
                        Ok(true) => {}
                        Err(_) => break,
                    }
                    let Ok(m) = bus.read_msg() else { break };
                    let audio = m.iface == "com.lge.car.micom.audio";
                    if m.kind == 4
                        && FROM.contains(&m.iface.as_str())
                        && (!audio || m.member == SOURCE)
                        && let Some(p) = payload(&m.sig, &m.body)
                    {
                        told |= audio;
                        if !on_signal(m.member.clone(), p.to_vec()) {
                            return;
                        }
                    }
                }
            }
            std::thread::sleep(Duration::from_secs(5));
        }
    });
}

/// The name of the signal with what the car's radio app shows
pub const APP: &str = "signalCallbackFromApp";

/// The session bus is there later than the system bus, and another one after a restart of the car's screen
#[cfg(target_os = "linux")]
pub fn watch_app(on_signal: impl Fn(String, Vec<u8>) -> bool + Send + 'static) {
    use crate::volume::raw_bus::{Bus, session_address};
    std::thread::spawn(move || {
        loop {
            if let Ok(mut bus) = Bus::connect_session(&session_address())
                && bus.add_match(&format!("type='signal',member='{APP}'")).is_ok()
            {
                loop {
                    match bus.poll_readable(5000) {
                        Ok(false) => continue,
                        Ok(true) => {}
                        Err(_) => break,
                    }
                    let Ok(m) = bus.read_msg() else { break };
                    if m.kind == 4
                        && m.member == APP
                        && let Some(p) = app_payload(&m.sig, &m.body)
                        && !on_signal(m.member.clone(), p.to_vec())
                    {
                        return;
                    }
                }
            }
            std::thread::sleep(Duration::from_secs(5));
        }
    });
}

#[cfg(not(target_os = "linux"))]
pub fn watch_app(_on_signal: impl Fn(String, Vec<u8>) -> bool + Send + 'static) {}

#[cfg(not(target_os = "linux"))]
pub fn watch(_on_signal: impl Fn(String, Vec<u8>) -> bool + Send + 'static) {}

#[cfg(test)]
mod tests {
    use super::*;

    // made-up stations in the layout of the car's messages
    fn station(ok: u8, f: u16, quality: u8, pi: u16, name: &str) -> Vec<u8> {
        let mut p = vec![ok, 7];
        p.extend(f.to_be_bytes());
        p.push(quality);
        p.extend(pi.to_be_bytes());
        p.extend([0x0a, 0x40]);
        p.extend(format!("{name:<8}").bytes());
        p
    }
    fn tuned(f: u16, pi: u16, name: &str) -> Vec<u8> {
        let mut p = vec![1, 0xff];
        p.extend(f.to_be_bytes());
        p.extend([7, 3, 2]);
        p.extend(pi.to_be_bytes());
        p.extend(format!("{name:<8}").bytes());
        p.push(0x80);
        p
    }
    fn list(r: &Radio) -> Vec<(u32, &str)> {
        r.fm.stations.iter().map(|s| (s.frequency.unwrap(), s.name.as_str())).collect()
    }

    #[test]
    fn list_of_what_can_be_received() {
        let t = Instant::now();
        let mut fm = Fm::default();
        assert!(!fm.view(t).available);
        assert!(fm.take(&[0xa0, 0], t));
        assert!(fm.take(&station(1, 10020, 21, 0x1002, "TEST TWO"), t));
        assert!(fm.take(&station(1, 9010, 30, 0x1001, " TEST 1 "), t));
        assert!(fm.take(&station(0, 9500, 0, 0x1003, "FAR AWAY"), t));
        assert!(fm.take(&station(1, 9675, 9, 0x1004, "\0\0\0\0\0\0\0\0"), t));
        let r = fm.view(t);
        assert_eq!(list(&r), [(90_100, "TEST 1"), (96_750, "96.75"), (100_200, "TEST TWO")]);
        assert!(r.available && !r.playing && r.fm.current.is_none());
        // as in a car: each station again after 30 s, and a pause while AM plays
        for s in (30..=140).step_by(10) {
            assert_eq!(list(&fm.view(t + Duration::from_secs(s))).len(), 3, "after {s} s");
        }
        // out of reach
        assert!(fm.take(&station(1, 9010, 30, 0x1001, " TEST 1 "), t + GONE));
        assert_eq!(list(&fm.view(t + GONE)), [(90_100, "TEST 1")]);
    }

    #[test]
    fn one_programme_on_two_frequencies() {
        let t = Instant::now();
        let mut fm = Fm::default();
        let mut hear = |a, b| {
            fm.take(&station(1, 9010, a, 0x1001, "TEST"), t);
            fm.take(&station(1, 10500, b, 0x1001, "TEST"), t);
            fm.view(t).fm.stations.iter().map(|s| s.frequency.unwrap()).collect::<Vec<_>>()
        };
        assert_eq!(hear(20, 15), [90_100]);
        assert_eq!(hear(20, 24), [90_100], "not at every small change");
        assert_eq!(hear(10, 24), [105_000]);
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        assert_eq!(list(&fm.view(t)), [(90_100, "TEST")], "the tuned one");
    }

    #[test]
    fn the_tuned_station_and_its_text() {
        let t = Instant::now();
        let mut fm = Fm::default();
        let mut words = b"Artist  -  Song".to_vec();
        words.resize(TEXT_LEN - 2, b' ');
        words.extend(0x1001u16.to_be_bytes());
        assert!(fm.take(&words, t) && fm.view(t).artist.is_empty(), "FM is not on");
        assert!(fm.take(&tuned(9010, 0x1001, "TEST"), t));
        let r = fm.view(t);
        assert_eq!((r.title.as_str(), r.artist.as_str(), r.frequency), ("Song", "Artist", Some(90_100)));
        assert!(r.playing && r.fm.current.as_deref() == Some("90100"));
        // another station: not the text of the one before
        fm.take(&tuned(10020, 0x1002, "OTHER"), t);
        assert!(fm.take(&words, t), "a late text of the station before");
        // a text without a programme does not take the good one away
        assert!(fm.take(&[b' '; TEXT_LEN - 2].iter().copied().chain([0, 0]).collect::<Vec<_>>(), t));
        assert_eq!((fm.view(t).title.as_str(), fm.view(t).artist.as_str()), ("OTHER", ""));
        // the song before
        fm.take(&tuned(9010, 0x1001, "TEST"), t + TEXT_OLD);
        assert_eq!((fm.view(t + TEXT_OLD).title.as_str(), fm.view(t + TEXT_OLD).artist.as_str()), ("TEST", ""));
        // FM is not on any more
        let r = fm.view(t + TEXT_OLD + SILENT);
        assert!(!r.playing && r.fm.current.is_none() && r.title.is_empty());
    }

    #[test]
    fn fm_goes_on_and_off() {
        let t = Instant::now();
        let mut fm = Fm::default();
        let on = |fm: &mut Fm| fm.view(t).frequency;
        fm.take(&station(1, 9010, 30, 0x1001, "TEST"), t);
        // as after a change to FM: no RDS at first
        let mut first = vec![0, 0xff, 0x23, 0x32, 0x11];
        first.resize(TUNED_LEN, 0);
        assert!(fm.take(&first, t));
        assert_eq!(fm.view(t).title, "TEST", "known from the list");
        assert_eq!(list(&fm.view(t)).len(), 1);
        let mut named = tuned(9010, 0x1001, "TEST");
        named[0] = 0;
        assert!(fm.take(&named, t) && on(&mut fm) == Some(90_100));
        // to DAB
        let mut leaving = named.clone();
        leaving[4] = 9;
        leaving[9..17].fill(0);
        assert!(fm.take(&leaving, t) && on(&mut fm).is_none());
        // to AM
        assert!(fm.take(&named, t) && on(&mut fm).is_some());
        assert!(fm.take(&[2, 0xff, 4, 0x4a, 0x11], t) && on(&mut fm).is_none());
    }

    const TWO: Station = Station { khz: 100_200, pi: 0x1002 };

    fn three(t: Instant) -> Fm {
        let mut fm = Fm::default();
        for (f, pi) in [(9010, 0x1001), (10020, 0x1002), (10500, 0x1003)] {
            fm.take(&station(1, f, 30, pi, "TEST"), t);
        }
        fm
    }

    #[test]
    fn wishes_of_the_phone() {
        let t = Instant::now();
        let mut fm = three(t);
        let second = || RadioCommand::Tune(RadioBand::Fm, "100200".into());
        // CarPlay, or AM plays: the sound has to come over too
        for source in [None, Some(76), Some(18)] {
            fm.source = source;
            assert_eq!(fm.wish(&second(), t), Ok(Go::Start(FM, Some(TWO))), "{source:?}");
            assert_eq!(fm.wish(&RadioCommand::Play, t), Ok(Go::Start(FM, None)));
            assert!(fm.wish(&RadioCommand::Pause, t).is_err());
        }
        fm.set_source(FM);
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        assert_eq!(fm.wish(&second(), t), Ok(Go::Tune(TWO)));
        let to = |fm: &mut Fm, w| match fm.wish(&w, t) {
            Ok(Go::Tune(s)) => Some((s.khz, s.pi)),
            _ => None,
        };
        assert_eq!(to(&mut fm, RadioCommand::Next), Some((100_200, 0x1002)));
        assert_eq!(to(&mut fm, RadioCommand::Previous), Some((105_000, 0x1003)));
        // the dial: a station next to it, or just the frequency
        assert_eq!(to(&mut fm, RadioCommand::TuneFrequency(105_050)), Some((105_000, 0x1003)));
        assert_eq!(to(&mut fm, RadioCommand::TuneFrequency(95_270)), Some((95_300, 0)));
        for w in [
            RadioCommand::Tune(RadioBand::Fm, "90100".into()),
            RadioCommand::Tune(RadioBand::Fm, "x".into()),
            RadioCommand::Tune(RadioBand::Fm, "99000".into()),
            RadioCommand::TuneFrequency(120_000),
            RadioCommand::Play,
        ] {
            assert!(to(&mut fm, w).is_none());
        }
        // from a frequency that is not in the list
        fm.take(&tuned(9530, 0, ""), t);
        assert_eq!(to(&mut fm, RadioCommand::Next), Some((100_200, 0x1002)));
        fm.take(&tuned(9530, 0, ""), t);
        assert_eq!(to(&mut fm, RadioCommand::Previous), Some((90_100, 0x1001)));
        // pause
        assert_eq!(fm.wish(&RadioCommand::Pause, t), Ok(Go::Pause));
        fm.paused = true;
        assert!(!fm.view(t).playing);
        assert_eq!(fm.wish(&RadioCommand::Play, t), Ok(Go::Resume));
        assert!(Fm::default().wish(&RadioCommand::Next, t).is_err(), "no stations");
    }

    #[test]
    fn what_the_tuner_is_told() {
        // the bytes of the car's own app for a made-up station
        assert_eq!(tune_command(TWO, true), Some(("SetRadioFreqChange", vec![0x10, 0x10, 0x02, 0xff, 0x27, 0x24])));
        assert_eq!(tune_command(TWO, false), Some(("SetRadioBandFreqChange", vec![0x10, 0, 0x27, 0x24, 3, 0x10, 0x02])));
        for khz in [0, 87_400, 108_100, 100_205] {
            assert!(tune_command(Station { khz, pi: 1 }, true).is_none());
        }
    }

    #[test]
    fn state_9_while_fm_starts() {
        // seen in a car: with FM on, the tuner sends the station without its name and with state 9
        let t = Instant::now();
        let mut fm = three(t);
        fm.set_source(FM);
        let mut p = tuned(9010, 0x1001, "");
        p[4] = 9;
        p[9..17].fill(0);
        fm.take(&p, t);
        assert_eq!((fm.view(t).frequency, fm.view(t).title.as_str()), (Some(90_100), "TEST"));
        assert_eq!(fm.wish(&RadioCommand::Next, t), Ok(Go::Tune(TWO)));
    }

    /// as AppEURadio sends it, with two favourites
    fn app(band: u32, name: &str, logo: &str, text: &str) -> Vec<u8> {
        let mut w = [0u32; 30];
        (w[0], w[5], w[7], w[8], w[9], w[10], w[11]) = (7, 10, band, 1, 32512, !0, 1);
        (w[14], w[18], w[20], w[23], w[28], w[29]) = (name.len() as u32, logo.len() as u32, text.len() as u32, 3, 4, 2);
        let mut p: Vec<u8> = w.iter().flat_map(|v| v.to_le_bytes()).collect();
        p.extend(format!("{name}ONETWO!TW{logo}{text}").bytes());
        p
    }

    #[test]
    fn what_the_radio_app_shows() {
        let p = app(0, "Tëst DAB", "/app/data/x/1a02.png", "Zażółć - Gęślą");
        let a = App::read(&p).unwrap();
        assert_eq!((a.name.as_str(), a.logo.as_deref(), a.text.as_str(), a.dab), ("Tëst DAB", Some("/app/data/x/1a02.png"), "Zażółć - Gęślą", true));
        let a = App::read(&app(1, "TEST", "", "")).unwrap();
        assert_eq!((a.name.as_str(), a.logo, a.text.as_str(), a.dab), ("TEST", None, "", false));
        for n in 0..p.len() {
            assert!(App::read(&p[..n]).is_none());
        }
        let mut am = p.clone();
        am[0] = 2;
        assert!(App::read(&am).is_none());
        for at in 0..120 {
            let mut bad = p.clone();
            bad[at] ^= 0xff;
            let _ = App::read(&bad);
        }
        let mut body = vec![0; 4];
        body.extend((p.len() as u32).to_le_bytes());
        body.extend(&p);
        assert_eq!(app_payload("iayiii", &body), Some(&p[..]));
        assert_eq!(app_payload("ay", &body), None);
    }

    #[test]
    fn dab() {
        let t = Instant::now();
        let mut fm = three(t);
        assert!(fm.view(t).dab.stations.is_empty());
        fm.set_source(DAB);
        fm.take_app(App::read(&app(0, "Test DAB", "", "Artist - Song")));
        let r = fm.view(t);
        assert!(r.playing && r.band == RadioBand::Dab && r.frequency.is_none() && r.fm.current.is_none());
        assert_eq!((r.title.as_str(), r.artist.as_str(), r.dab.current.as_deref()), ("Song", "Artist", Some("Test DAB")));
        assert_eq!(fm.wish(&RadioCommand::Next, t), Ok(Go::NextDab));
        assert_eq!(fm.wish(&RadioCommand::Previous, t), Ok(Go::PrevDab));
        // Switching source from DAB to FM starts FM (picking first heard station 90.1 MHz) and flips band to Fm:
        assert_eq!(
            fm.wish(&RadioCommand::Source(RadioBand::Fm), t),
            Ok(Go::Start(FM, Some(Station { khz: 90_100, pi: 0x1001 })))
        );
        assert_eq!(fm.view(t).band, RadioBand::Fm);
        // Switching source back to DAB while DAB is still the car's active audio source is already on, and restores band:
        assert_eq!(fm.wish(&RadioCommand::Source(RadioBand::Dab), t), Err("already on"));
        assert_eq!(fm.view(t).band, RadioBand::Dab);
        // CarPlay plays: Play brings DAB back, Source(Dab)/Tune(Dab) starts DAB, Source(Fm)/Tune(Fm) starts FM
        fm.set_source(76);
        assert!(!fm.view(t).playing && fm.view(t).dab.current.is_none());
        assert_eq!(fm.wish(&RadioCommand::Play, t), Ok(Go::Start(DAB, None)));
        assert_eq!(fm.wish(&RadioCommand::Source(RadioBand::Dab), t), Ok(Go::Start(DAB, None)));
        assert_eq!(fm.wish(&RadioCommand::Tune(RadioBand::Dab, "Test DAB".into()), t), Ok(Go::Start(DAB, None)));
        assert_eq!(fm.wish(&RadioCommand::Tune(RadioBand::Fm, "100200".into()), t), Ok(Go::Start(FM, Some(TWO))));
        // FM plays, and the app has not told yet: nothing of DAB, and Source(Dab) starts DAB
        fm.set_source(FM);
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        assert_eq!((fm.view(t).title.as_str(), fm.view(t).band), ("TEST", RadioBand::Fm));
        assert_eq!(fm.wish(&RadioCommand::Source(RadioBand::Fm), t), Err("already on"));
        assert_eq!(fm.wish(&RadioCommand::Source(RadioBand::Dab), t), Ok(Go::Start(DAB, None)));
        assert_eq!(fm.view(t).band, RadioBand::Dab);
    }

    #[test]
    fn the_text_of_the_app_has_all_letters() {
        let t = Instant::now();
        let mut fm = three(t);
        fm.set_source(FM);
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        let mut words = b"Artist - S\x99ng".to_vec();
        words.resize(TEXT_LEN - 2, b' ');
        words.extend(0x1001u16.to_be_bytes());
        fm.take(&words, t);
        assert_eq!(fm.view(t).title, "S ng");
        fm.take_app(App::read(&app(1, "TEST", "", "Artist - Söng")));
        assert_eq!((fm.view(t).title.as_str(), fm.view(t).artist.as_str()), ("Söng", "Artist"));
        fm.take_app(App::read(&app(1, "TEST", "", "Other words")));
        assert_eq!(fm.view(t).title, "S ng", "the app is behind");
    }

    #[test]
    fn known_after_the_next_start() {
        let t = Instant::now();
        let mut fm = three(t);
        for _ in 0..5 {
            fm.take(&station(1, 9010, 30, 0x1001, "TEST"), t);
        }
        fm.set_source(FM);
        fm.take(&tuned(10020, 0x1002, "TWO"), t);
        fm.take_app(App::read(&app(1, "TEST ONE", "/a/1.png", "")));
        assert!(fm.learned.is_empty(), "the picture of another station");
        fm.take_app(App::read(&app(1, "TWO", "/a/2.png", "")));
        // the app is often faster than the tuner
        fm.take_app(App::read(&app(1, "THREE", "/a/9.png", "")));
        assert_eq!(fm.learned.len(), 1);
        fm.take(&tuned(10500, 0x1003, "THREE"), t);
        assert_eq!(fm.learned.remove(&0x1003).as_deref(), Some("/a/9.png"));
        fm.take_app(App::read(&app(0, "Test DAB", "/a/3.png", "")));
        let kept = fm.keep();
        assert_eq!(kept, "1001||TEST\n1002|/a/2.png|\ndab|/a/3.png|Test DAB\n");
        let mut fm = Fm::default();
        fm.load(&kept);
        fm.load("\nx\n1|2\nzzzz|/a|b\n");
        assert_eq!(fm.keep(), kept);
        fm.take(&station(1, 9010, 30, 0x1001, "AT 12:00"), t);
        assert_eq!(fm.view(t).fm.stations[0].name, "TEST");
    }

    #[test]
    fn what_plays_is_what_the_car_says() {
        let t = Instant::now();
        let mut fm = Fm::default();
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        fm.set_source(FM);
        assert_eq!(fm.view(t).frequency, Some(90_100));
        assert!(fm.view(t + SILENT * 9).playing, "a station that says nothing");
        // to DAB without a word of the tuner, as seen in a car
        fm.set_source(192);
        let r = fm.view(t);
        assert!(r.playing && r.band == RadioBand::Dab && r.frequency.is_none() && r.title.is_empty() && r.fm.current.is_none());
        fm.set_source(76);
        assert!(!fm.view(t).playing);
        // and back
        fm.set_source(FM);
        assert_eq!(fm.view(t).title, "TEST");
    }

    #[test]
    fn from_the_tap_to_the_sound() {
        let t = Instant::now();
        let ms = |n| t + Duration::from_millis(n);
        let mut fm = three(t);
        fm.set_source(76);
        // the car does nothing
        let mut g = Going::new(FM, Some(TWO), t);
        assert_eq!((g.step(&fm, ms(4900)), g.step(&fm, ms(5000))), (Step::Wait, Step::NoSound(FM)));
        let mut g_dab = Going::new(DAB, None, t);
        assert_eq!((g_dab.step(&fm, ms(4900)), g_dab.step(&fm, ms(5000))), (Step::Wait, Step::NoSound(DAB)));
        // FM starts with its own last station: once more
        let mut g = Going::new(FM, Some(TWO), t);
        assert!(g.step(&fm, ms(100)) == Step::Wait && g.starts());
        fm.set_source(FM);
        fm.take(&tuned(9010, 0x1001, "TEST"), ms(400));
        assert_eq!((g.step(&fm, ms(400)), g.step(&fm, ms(1500))), (Step::Wait, Step::Tune(TWO)));
        assert_eq!(g.step(&fm, ms(1700)), Step::Wait);
        fm.take(&tuned(10020, 0, ""), ms(1750));
        assert_eq!(g.step(&fm, ms(1800)), Step::Done);
        // right at once, and Play alone
        let mut g = Going::new(FM, Some(TWO), t);
        assert_eq!((g.step(&fm, ms(400)), g.step(&fm, ms(1500))), (Step::Wait, Step::Done));
        assert_eq!(Going::new(FM, None, t).step(&fm, ms(400)), Step::Done);
        assert_eq!(Going::new(DAB, None, t).step(&fm, ms(400)), Step::Wait);
    }

    #[test]
    fn the_tuner_does_not_follow() {
        let t = Instant::now();
        let ms = |n| t + Duration::from_millis(n);
        let mut fm = three(t);
        fm.set_source(FM);
        fm.take(&tuned(9010, 0x1001, "TEST"), t);
        let mut g = Going::tuning(TWO, t);
        let steps: Vec<Step> = (0..=45).map(|n| g.step(&fm, ms(n * 100))).filter(|s| *s != Step::Wait).collect();
        assert_eq!(steps, [Step::Tune(TWO), Step::Tune(TWO), Step::NoStation]);
        // another frequency of the same programme
        let mut g = Going::tuning(TWO, t);
        fm.take(&tuned(9990, 0x1002, "TEST"), t);
        assert_eq!(g.step(&fm, ms(50)), Step::Done);
        // to CarPlay meanwhile: no fight about it
        let mut g = Going::tuning(TWO, t);
        fm.set_source(76);
        assert_eq!(g.step(&fm, ms(5000)), Step::Done);
    }

    /// The car, as far as commands go. `then` is what happens while the n-th thing is carried out.
    #[cfg(unix)]
    #[derive(Default)]
    struct TestCar {
        sent: Vec<String>,
        told: Vec<String>,
        then: Option<(usize, Box<dyn Fn()>)>,
    }

    #[cfg(unix)]
    impl TestCar {
        fn did(&mut self, what: String) -> Result<(), String> {
            self.sent.push(what);
            if let Some((n, then)) = &self.then && *n == self.sent.len() {
                then();
            }
            Ok(())
        }
    }

    #[cfg(unix)]
    impl Tuner for TestCar {
        fn tune(&mut self, s: Station, on: bool) -> Result<(), String> {
            self.did(format!("tune {} {on}", s.khz))
        }
        fn start(&mut self, source: u16) -> Result<(), String> {
            self.did(format!("start {source}"))
        }
        fn next_dab(&mut self) -> Result<(), String> {
            self.did("next".into())
        }
        fn prev_dab(&mut self) -> Result<(), String> {
            self.did("prev".into())
        }
        fn pause(&mut self) {}
        fn told(&mut self, what: String, res: Result<(), String>) {
            self.told.push(format!("{what}: {res:?}"));
        }
    }

    /// The setting as IONIQ Tools writes it: a new file each time, or none for off
    #[cfg(unix)]
    fn setting(name: &str) -> (Gate, impl Fn(&str) + Clone + 'static) {
        let f = std::env::temp_dir().join(format!("vs_radio.{name}.{}", std::process::id()));
        let _ = std::fs::remove_file(&f);
        let gate = Gate::new(f.to_str().unwrap());
        (gate, move |mode: &str| {
            if mode == "off" {
                let _ = std::fs::remove_file(&f);
                return;
            }
            // the clock of files is coarse: two changes of a driver are never this close
            std::thread::sleep(Duration::from_millis(20));
            let new = f.with_extension("tmp");
            std::fs::write(&new, mode).unwrap();
            std::fs::rename(&new, &f).unwrap();
        })
    }

    #[cfg(unix)]
    #[test]
    fn only_full_control_is_a_leave() {
        let (gate, set) = setting("modes");
        assert!(gate.leave().is_none(), "no file");
        for (mode, full) in [("", true), ("all\n", true), ("read\n", false), ("rea", false), ("0\n", false), ("off2", false)] {
            set(mode);
            assert_eq!(gate.leave().is_some(), full, "{mode:?}");
        }
        set("all");
        let before = gate.leave().unwrap();
        for mode in ["read", "all"] {
            std::thread::sleep(Duration::from_millis(20));
            std::fs::write(&gate.file, mode).unwrap();
        }
        assert!(gate.leave().is_some() && !gate.holds(&before), "written in place");
        std::fs::write(&gate.file, [0xff, 0xfe]).unwrap();
        assert!(gate.leave().is_none(), "not text");
        set("off");
        std::fs::create_dir(&gate.file).unwrap();
        assert!(gate.leave().is_none(), "cannot be read");
        std::fs::remove_dir(&gate.file).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn no_further_try_after_the_setting_changed() {
        let ms = |t: Instant, n| t + Duration::from_millis(n);
        for (n, modes) in [&[][..], &["read"], &["off"], &["read", "all"], &["off", "all"], &["new session"]].into_iter().enumerate() {
            let (gate, set) = setting(&format!("retry{n}"));
            set("all");
            let t = Instant::now();
            // the car plays FM, but not the station of the wish
            let mut fm = three(t);
            fm.set_source(FM);
            fm.take(&tuned(9010, 0x1001, "TEST"), t);
            let mut going = Some((Going::tuning(TWO, t), gate.leave().unwrap()));
            let mut steps = Vec::new();
            let mut car = TestCar::default();
            for i in 0..=60 {
                if i == 20 {
                    // after the first retry
                    for m in modes {
                        if *m == "new session" { gate.new_session() } else { set(m) }
                    }
                }
                if let Some((step, leave)) = go_on(&mut going, &gate, &fm, ms(t, i * 100)) {
                    if let Step::Tune(s) = step {
                        work([(Go::Tune(s), leave)], &gate, &mut car);
                    }
                    steps.push(step);
                }
            }
            assert!(going.is_none());
            if modes.is_empty() {
                assert_eq!(steps, [Step::Tune(TWO), Step::Tune(TWO), Step::NoStation]);
                assert_eq!(car.sent, ["tune 100200 true", "tune 100200 true"]);
            } else {
                assert_eq!(steps, [Step::Tune(TWO), Step::NotAllowed], "{modes:?}");
                assert_eq!(car.sent, ["tune 100200 true"], "{modes:?}");
            }
            set("off");
        }
    }

    #[cfg(unix)]
    #[test]
    fn no_message_about_a_wish_that_ended_with_the_setting() {
        let (gate, set) = setting("nosound");
        set("all");
        let t = Instant::now();
        let mut fm = three(t);
        fm.set_source(76);
        let ask = || Some((Going::new(FM, Some(TWO), t), gate.leave().unwrap()));
        let mut going = ask();
        let step = go_on(&mut going, &gate, &fm, t + START_LIMIT).unwrap().0;
        assert_eq!(step, Step::NoSound(FM));
        let mut going = ask();
        set("read");
        assert!(go_on(&mut going, &gate, &fm, t + Duration::from_secs(1)).is_none());
        assert_eq!(go_on(&mut going, &gate, &fm, t + START_LIMIT).unwrap().0, Step::NotAllowed);
        assert!(going.is_none());
        set("off");
    }

    #[cfg(unix)]
    #[test]
    fn waiting_commands_end_with_the_setting() {
        let one = Station { khz: 90_100, pi: 0x1001 };
        let all = ["tune 90100 true", "tune 100200 false", "start 16", "next"];
        for (n, modes) in [&[][..], &["read"], &["off"], &["read", "all"], &["new session"]].into_iter().enumerate() {
            // changed while the car carries out the n-th command
            for at in 1..=4 {
                let (gate, set) = setting(&format!("queue{n}.{at}"));
                set("all");
                let leave = gate.leave().unwrap();
                let queue = [Go::Tune(one), Go::Start(FM, Some(TWO)), Go::NextDab].map(|go| (go, leave.clone()));
                let (g, s) = (gate.clone(), set.clone());
                let change = move || for m in modes { if *m == "new session" { g.new_session() } else { s(m) } };
                let mut car = TestCar { then: Some((at, Box::new(change))), ..Default::default() };
                work(queue, &gate, &mut car);
                let want = if modes.is_empty() { 4 } else { at };
                assert_eq!(car.sent, all[..want], "{modes:?} at {at}");
                assert_eq!(car.told.iter().any(|l| l.contains("not allowed")), want < 4, "{:?}", car.told);
                // full again, and a new wish: carried out
                set("all");
                work([(Go::NextDab, gate.leave().unwrap())], &gate, &mut car);
                assert_eq!(car.sent.last().unwrap(), "next");
                assert_eq!(car.sent.len(), want + 1);
                set("off");
            }
        }
    }

    #[test]
    fn play_with_or_without_a_station() {
        let tune = || RadioCommand::Tune(RadioBand::Fm, "90100".into());
        assert!(plays(&[RadioCommand::Play]) && plays(&[RadioCommand::Play, tune()]) && plays(&[tune(), RadioCommand::Play]));
        assert!(plays(&[RadioCommand::Pause, RadioCommand::Play]));
        assert!(!plays(&[]) && !plays(&[tune()]) && !plays(&[RadioCommand::Play, RadioCommand::Pause]));
    }

    #[cfg(unix)]
    #[test]
    fn quick_taps_keep_their_order() {
        let (gate, set) = setting("taps");
        set("");
        let (tx, rx) = std::sync::mpsc::channel();
        for khz in [90_100, 100_200, 96_700] {
            tx.send((Go::Tune(Station { khz, pi: 0 }), gate.leave().unwrap())).unwrap();
        }
        drop(tx);
        let mut car = TestCar::default();
        work(rx, &gate, &mut car);
        assert_eq!(car.sent, ["tune 90100 true", "tune 100200 true", "tune 96700 true"]);
        set("off");
    }

    #[test]
    fn logos_from_all_places() {
        let t = Instant::now();
        let d = std::env::temp_dir().join(format!("logos.{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let png = |n: u8| [b"\x89PNG\r\n\x1a\n".as_slice(), &[n]].concat();
        std::fs::write(d.join("1a01.png"), png(1)).unwrap();
        std::fs::write(d.join("1a02.png"), "no picture").unwrap();
        std::fs::write(d.join("10003.png"), png(3)).unwrap();
        std::fs::write(d.join("app.png"), png(4)).unwrap();
        std::fs::write(d.join("x.db"), include_bytes!("radio_logo_test.db")).unwrap();
        let dir = d.to_str().unwrap();
        let mut finder = Finder::new(dir, dir, dir);
        let mut fm = Fm::default();
        for (n, pi) in [0x1a01, 0x1a02, 0x1a03, 0x1a04].into_iter().enumerate() {
            for _ in 0..2 {
                fm.take(&station(1, 9010 + 100 * n as u16, 30, pi, ["ONE", "TWO", "> TEST3<", "FOUR"][n]), t);
            }
        }
        fm.set_source(FM);
        fm.take(&tuned(9310, 0x1a04, "FOUR"), t);
        fm.take_app(App::read(&app(1, "FOUR", &format!("{dir}/app.png"), "")));
        let want = fm.want(t).unwrap();
        assert!(fm.want(t).is_none(), "not twice");
        fm.found(finder.find(&want));
        let r = fm.view(t);
        let images: Vec<_> = r.fm.stations.iter().map(|s| s.image.clone()).collect();
        assert_eq!(images, [Some(png(1)), None, Some(png(3)), Some(png(4))]);
        assert_eq!(r.artwork, png(4));
        // the car saves one later
        std::fs::write(d.join("1A02.png"), png(2)).unwrap();
        std::fs::remove_file(d.join("1a02.png")).ok();
        std::fs::write(d.join("1a02.png"), png(2)).unwrap();
        let want = fm.want(t + LOGO_AGAIN).unwrap();
        fm.found(finder.find(&want));
        assert_eq!(fm.view(t).fm.stations[1].image, Some(png(2)));
        assert!(fm.want(t + LOGO_AGAIN * 2).is_none(), "nothing is missing");
        std::fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn a_name_that_scrolls_does_not_change_the_list_all_the_time() {
        let t = Instant::now();
        let mut fm = Fm::default();
        let mut changes = 0;
        let mut last = String::new();
        for n in 0..200 {
            let name = ["TEST", "NOW ON", "TEST", "THE NEWS", "TEST", "AT 12"][n % 6];
            fm.take(&station(1, 9010, 30, 0x1001, name), t);
            let shown = fm.view(t).fm.stations[0].name.clone();
            changes += usize::from(shown != last);
            last = shown;
        }
        assert_eq!((last.as_str(), changes), ("TEST", 1));
    }

    #[test]
    fn other_messages() {
        let mut fm = Fm::default();
        let t = Instant::now();
        for p in [&[][..], &[1], &[1, 2], &[0; 17], &[1; 18], &[0; 18], &[0xff; 17], &[0; 57]] {
            assert!(!fm.take(p, t), "{p:?}");
        }
        assert_eq!(payload("ay", &[2, 0, 0, 0, 7, 8]), Some(&[7, 8][..]));
        for (sig, body) in [("ay", &[9, 0, 0, 0, 7][..]), ("ay", &[1]), ("i", &[1, 0, 0, 0, 7])] {
            assert_eq!(payload(sig, body), None);
        }
    }
}
