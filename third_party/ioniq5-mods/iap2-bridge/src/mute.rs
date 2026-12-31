//! Pause what the phone plays while the driver has muted the car, and go on after unmuting (ioniqApp#58).
//!
//! Off unless `FLAG` exists (IONIQ Control -> CarPlay). Wireless CarPlay and wireless Android Auto.
//!   - the mute state: AudioManager's `SinkMuteStateChanged(sink, state)` on the system bus
//!   - what plays, and calls: the phone's own iAP2 messages (0x5001, 0x4155)
//!   - the keys: `PAUSE` / `PLAY` to libcpaac's control socket. Pause is a key of its own, not the toggle.
//!     libcpaac refuses Play when the car took the sound meanwhile or while the microphone is open.
//!   - Android Auto: libcpaac tells what plays (`M` on aa_nav.sock) and presses play/pause, only when that fits.
//!     Another main connection in AudioManager (the car's radio) ends our pause.
//! Unmuting only takes back our own pause: not when something was played, chosen or called since.

use std::collections::HashSet;
use std::path::Path;
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::mpsc::{UnboundedReceiver, UnboundedSender, unbounded_channel};

use crate::log;

const FLAG: &str = "/rw_data/om/iap2/mute_pause";
/// The main loudspeakers in AudioManager. States as in GENIVI: 1 muted, 2 not muted.
const MAIN_SINK: u16 = 4;
const MUTED: i16 = 1;
const UNMUTED: i16 = 2;
/// The phone tells its state up to about 1.5 s late. Still playing after this long: press once more.
const AGAIN: Duration = Duration::from_secs(2);
/// Still playing after this long: the phone does not take the key.
const GIVE_UP: Duration = Duration::from_secs(5);
/// After Play the old "paused" can still arrive.
const SETTLE: Duration = Duration::from_secs(3);

pub type Events = UnboundedSender<Event>;
type What = (Option<String>, Option<String>);

#[derive(Debug)]
pub enum Event {
    /// What the phone plays: `playing` is None as long as it has not said so. `what`: app and title.
    Media { playing: Option<bool>, what: What },
    Call { id: String, on: bool },
    NewSession,
    /// Android Auto: the app and whether it plays. `playing` is None when the session has ended.
    AndroidAuto { playing: Option<bool>, app: String },
    /// AudioManager has connected another source.
    NewSource,
}

/// `M\t<state>\t<app>` from libcpaac: 0 the session has ended, 1 stopped, 2 playing, 3 paused.
pub fn aa_event(pkt: &str) -> Option<Event> {
    let mut parts = pkt.strip_prefix("M\t")?.trim_end().splitn(2, '\t');
    let state: u32 = parts.next()?.parse().ok()?;
    Some(Event::AndroidAuto { playing: (state != 0).then_some(state == 2), app: parts.next().unwrap_or("").into() })
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Key {
    Pause,
    Play,
}

#[derive(Debug, Default, PartialEq)]
enum State {
    #[default]
    Idle,
    /// Pause was sent, the phone has not confirmed it.
    Asked { at: Instant, twice: bool },
    /// Paused by us.
    Held { what: What },
    /// Play was sent.
    GoesOn { until: Instant },
}

#[derive(Default)]
struct Pauser {
    muted: bool,
    playing: bool,
    what: What,
    calls: HashSet<String>,
    state: State,
    android_auto: bool,
}

impl Pauser {
    fn on_mute(&mut self, now: Instant, muted: bool, enabled: bool) -> Option<Key> {
        if muted == self.muted {
            return None;
        }
        self.muted = muted;
        if muted {
            let goes_on = matches!(self.state, State::GoesOn { until } if now < until);
            if !enabled || !self.calls.is_empty() || !(self.playing || goes_on) {
                self.state = State::Idle;
                return None;
            }
            self.state = State::Asked { at: now, twice: false };
            return Some(Key::Pause);
        }
        // also when it was switched off meanwhile: the pause was ours
        match std::mem::take(&mut self.state) {
            State::Asked { .. } | State::Held { .. } => {
                self.state = State::GoesOn { until: now + SETTLE };
                Some(Key::Play)
            }
            other => {
                self.state = other;
                None
            }
        }
    }

    fn on_event(&mut self, ev: Event) {
        match ev {
            Event::Media { playing, what } => {
                if let Some(p) = playing {
                    self.playing = p;
                }
                self.what = what;
                let next = match &self.state {
                    State::Asked { .. } if !self.playing => Some(State::Held { what: self.what.clone() }),
                    State::Held { what } if self.playing || changed(what, &self.what) => Some(State::Idle),
                    _ => None,
                };
                if let Some(s) = next {
                    self.state = s;
                }
            }
            Event::Call { id, on } => {
                // Every session starts with one update without an id: there is no call.
                if id.is_empty() {
                    self.calls.clear();
                } else if on {
                    self.calls.insert(id);
                    self.state = State::Idle;
                } else {
                    self.calls.remove(&id);
                }
            }
            Event::NewSession => *self = Self { muted: self.muted, ..Self::default() },
            Event::AndroidAuto { playing: None, .. } => {
                if self.android_auto {
                    self.on_event(Event::NewSession);
                }
            }
            Event::AndroidAuto { playing, app } => {
                if !self.android_auto {
                    self.on_event(Event::NewSession);
                    self.android_auto = true;
                }
                self.on_event(Event::Media { playing, what: ((!app.is_empty()).then_some(app), None) });
            }
            // CarPlay: libcpaac knows it better
            Event::NewSource => {
                if self.android_auto && matches!(self.state, State::Asked { .. } | State::Held { .. }) {
                    log!("mute: the car plays something else now - the phone stays paused");
                    self.state = State::Idle;
                }
            }
        }
    }

    /// When `on_time` has something to do.
    fn due(&self) -> Option<Instant> {
        match self.state {
            State::Asked { at, twice } => Some(at + if twice { GIVE_UP } else { AGAIN }),
            _ => None,
        }
    }

    fn on_time(&mut self, now: Instant) -> Option<Key> {
        match self.state {
            State::Asked { at, twice: true } if now >= at + GIVE_UP => {
                log!("mute: the phone goes on playing - left alone");
                self.state = State::Idle;
                None
            }
            State::Asked { at, twice: false } if now >= at + AGAIN => {
                self.state = State::Asked { at, twice: true };
                Some(Key::Pause)
            }
            _ => None,
        }
    }

    /// The key was not sent.
    fn refused(&mut self) {
        self.state = State::Idle;
    }
}

/// Another app or title. A value that was not known before is none.
fn changed(a: &What, b: &What) -> bool {
    let differs = |x: &Option<String>, y: &Option<String>| x.is_some() && y.is_some() && x != y;
    differs(&a.0, &b.0) || differs(&a.1, &b.1)
}

/// Send a key through libcpaac. False when it was not sent.
async fn press(sock: &str, key: Key) -> bool {
    let cmd: &[u8] = match key {
        Key::Pause => b"PAUSE\n",
        Key::Play => b"PLAY\n",
    };
    let io = async {
        let mut s = tokio::net::UnixStream::connect(sock).await?;
        s.write_all(cmd).await?;
        let mut buf = [0u8; 128];
        let n = s.read(&mut buf).await?;
        Ok::<_, std::io::Error>(String::from_utf8_lossy(&buf[..n]).trim().to_string())
    };
    let answer = match tokio::time::timeout(Duration::from_millis(1500), io).await {
        Ok(Ok(a)) => a,
        Ok(Err(e)) => e.to_string(),
        Err(_) => "no answer".into(),
    };
    log!("mute: {key:?} -> {answer}");
    answer == "OK"
}

/// AudioManager's mute states and new sources, forever.
async fn watch_mute(tx: UnboundedSender<bool>, events: Events) {
    let mut told = false;
    loop {
        if let Err(e) = follow_mute(&tx, &events).await {
            if !told {
                told = true;
                log!("mute: AudioManager cannot be followed ({e}) - trying again");
            }
        }
        if tx.is_closed() {
            return;
        }
        tokio::time::sleep(Duration::from_secs(10)).await;
    }
}

async fn follow_mute(tx: &UnboundedSender<bool>, events: &Events) -> zbus::Result<()> {
    let conn = zbus::Connection::system().await?;
    let rule = zbus::MatchRule::builder()
        .msg_type(zbus::message::Type::Signal)
        .interface("org.genivi.audiomanager.commandinterface")
        .build()?;
    let mut signals = zbus::MessageStream::for_match_rule(rule, &conn, std::num::NonZeroUsize::new(16)).await?;
    while let Some(msg) = crate::vbtd::stream_next(&mut signals).await {
        let msg = msg?;
        match msg.header().member().map(|m| m.as_str()) {
            Some("SinkMuteStateChanged") => {}
            Some("NewMainConnection") => {
                if Path::new(FLAG).exists() {
                    log!("mute: AudioManager has a new main connection");
                }
                let _ = events.send(Event::NewSource);
                continue;
            }
            _ => continue,
        }
        let Some((sink, state)) = mute_state(&msg) else { continue };
        if Path::new(FLAG).exists() {
            log!("mute: sink {sink} -> state {state}");
        }
        if let Some(m) = main_mute(sink, state) {
            let _ = tx.send(m);
        }
    }
    Ok(())
}

/// `SinkMuteStateChanged(q sinkID, n muteState)`
fn mute_state(msg: &zbus::Message) -> Option<(u16, i16)> {
    msg.body().deserialize().ok()
}

fn main_mute(sink: u16, state: i16) -> Option<bool> {
    match (sink, state) {
        (MAIN_SINK, MUTED) => Some(true),
        (MAIN_SINK, UNMUTED) => Some(false),
        _ => None,
    }
}

async fn run(mut events: UnboundedReceiver<Event>, mut mutes: UnboundedReceiver<bool>, sock: String, flag: String) {
    let mut p = Pauser::default();
    loop {
        let due = p.due().map(tokio::time::Instant::from_std);
        let key = tokio::select! {
            // what the phone said before the button counts
            biased;
            ev = events.recv() => match ev {
                Some(ev) => { p.on_event(ev); None }
                None => return,
            },
            Some(m) = mutes.recv() => p.on_mute(Instant::now(), m, Path::new(&flag).exists()),
            _ = tokio::time::sleep_until(due.unwrap_or_else(tokio::time::Instant::now)), if due.is_some() => p.on_time(Instant::now()),
        };
        if let Some(k) = key {
            if !press(&sock, k).await {
                p.refused();
            }
        }
    }
}

pub fn spawn(sock: String) -> Events {
    let (tx, rx) = unbounded_channel();
    let (mute_tx, mute_rx) = unbounded_channel();
    tokio::spawn(watch_mute(mute_tx, tx.clone()));
    tokio::spawn(run(rx, mute_rx, sock, FLAG.into()));
    tx
}

#[cfg(test)]
mod tests {
    use super::*;

    fn media(playing: bool, title: &str) -> Event {
        Event::Media { playing: Some(playing), what: (Some("Music".into()), Some(title.into())) }
    }

    struct Car {
        p: Pauser,
        t: Instant,
    }

    impl Car {
        fn new(playing: bool) -> Self {
            let mut p = Pauser::default();
            p.on_event(media(playing, "A"));
            Self { p, t: Instant::now() }
        }
        fn wait(&mut self, ms: u64) -> Option<Key> {
            self.t += Duration::from_millis(ms);
            self.p.on_time(self.t)
        }
        fn mute(&mut self, on: bool) -> Option<Key> {
            self.p.on_mute(self.t, on, true)
        }
        /// Muted while playing, and the phone has paused.
        fn held() -> Self {
            let mut c = Self::new(true);
            assert_eq!(c.mute(true), Some(Key::Pause));
            c.p.on_event(media(false, "A"));
            c
        }
    }

    #[test]
    fn mute_pauses_and_unmute_goes_on() {
        let mut c = Car::held();
        assert_eq!(c.wait(60_000), None);
        assert_eq!(c.mute(true), None, "the same state again");
        assert_eq!(c.mute(false), Some(Key::Play));
        assert_eq!(c.mute(false), None);
        c.p.on_event(media(true, "A"));
        assert_eq!(c.mute(true), Some(Key::Pause), "and the next time");
    }

    #[test]
    fn nothing_when_nothing_plays() {
        let mut c = Car::new(false);
        assert_eq!((c.mute(true), c.mute(false)), (None, None));
        // the phone has not said whether it plays
        let mut p = Pauser::default();
        p.on_event(Event::Media { playing: None, what: (None, Some("A".into())) });
        assert_eq!(p.on_mute(Instant::now(), true, true), None);
        assert_eq!(p.on_mute(Instant::now(), false, true), None);
    }

    #[test]
    fn muted_before_the_phone_came() {
        let mut c = Car { p: Pauser::default(), t: Instant::now() };
        assert_eq!(c.mute(true), None);
        c.p.on_event(Event::NewSession);
        c.p.on_event(media(true, "A"));
        assert_eq!(c.mute(true), None, "only pressing the button counts");
        assert_eq!(c.mute(false), None);
    }

    #[test]
    fn quick_mute_and_unmute() {
        // unmuted before the phone confirmed the pause; its late "paused" must not stop the next mute
        let mut c = Car::new(true);
        assert_eq!(c.mute(true), Some(Key::Pause));
        c.wait(300);
        assert_eq!(c.mute(false), Some(Key::Play));
        c.p.on_event(media(false, "A"));
        c.wait(300);
        assert_eq!(c.mute(true), Some(Key::Pause));
        c.wait(300);
        assert_eq!(c.mute(false), Some(Key::Play));
        // long after: paused is paused
        c.wait(10_000);
        assert_eq!(c.mute(true), None);
        assert_eq!(c.mute(false), None);
    }

    #[test]
    fn what_the_driver_did_since_counts() {
        // played by hand, also when paused again after that
        let mut c = Car::held();
        c.p.on_event(media(true, "A"));
        assert_eq!(c.mute(false), None);
        let mut c = Car::held();
        c.p.on_event(media(true, "A"));
        c.p.on_event(media(false, "A"));
        assert_eq!(c.mute(false), None);
        // another title chosen
        let mut c = Car::held();
        c.p.on_event(media(false, "B"));
        assert_eq!(c.mute(false), None);
        // more is known about the same title
        let mut c = Car::held();
        c.p.on_event(Event::Media { playing: None, what: (None, Some("A".into())) });
        assert_eq!(c.mute(false), Some(Key::Play));
        // paused by hand before the mute
        let mut c = Car::new(true);
        c.p.on_event(media(false, "A"));
        assert_eq!((c.mute(true), c.mute(false)), (None, None));
    }

    #[test]
    fn calls() {
        let call = |on| Event::Call { id: "1".into(), on };
        // a call while muted: the car may unmute by itself for it
        let mut c = Car::held();
        c.p.on_event(call(true));
        assert_eq!(c.mute(false), None);
        c.p.on_event(call(false));
        assert_eq!((c.mute(true), c.mute(false)), (None, None));
        // muting a call does nothing, two calls
        let mut c = Car::new(true);
        c.p.on_event(call(true));
        c.p.on_event(Event::Call { id: "2".into(), on: true });
        c.p.on_event(call(false));
        assert_eq!((c.mute(true), c.mute(false)), (None, None));
        c.p.on_event(Event::Call { id: String::new(), on: false });
        assert_eq!(c.mute(true), Some(Key::Pause));
        // as at the start of every session
        c.p.on_event(Event::Call { id: String::new(), on: true });
        assert_eq!(c.mute(false), Some(Key::Play));
    }

    #[test]
    fn a_new_session_or_a_refused_key_forgets_the_pause() {
        let mut c = Car::held();
        c.p.on_event(Event::NewSession);
        c.p.on_event(media(false, "A"));
        assert_eq!(c.mute(false), None);
        let mut c = Car::new(true);
        c.mute(true);
        c.p.refused();
        assert_eq!((c.wait(3000), c.mute(false)), (None, None));
    }

    #[test]
    fn switched_off() {
        let mut c = Car::new(true);
        assert_eq!(c.p.on_mute(c.t, true, false), None);
        assert_eq!(c.p.on_mute(c.t, false, false), None);
        // switched off while paused: our own pause still ends with unmuting
        let mut c = Car::held();
        assert_eq!(c.p.on_mute(c.t, false, false), Some(Key::Play));
    }

    #[test]
    fn a_phone_that_does_not_listen() {
        let mut c = Car::new(true);
        c.mute(true);
        assert_eq!(c.wait(1500), None);
        assert_eq!(c.wait(600), Some(Key::Pause), "once more");
        assert_eq!(c.wait(600), None);
        assert_eq!(c.wait(3000), None);
        assert_eq!(c.p.due(), None);
        assert_eq!(c.mute(false), None);
    }

    #[test]
    fn android_auto() {
        let held = || {
            let mut c = Car { p: Pauser::default(), t: Instant::now() };
            c.p.on_event(aa_event("M\t2\tSpotify\n").unwrap());
            assert_eq!(c.mute(true), Some(Key::Pause));
            c.p.on_event(aa_event("M\t3\tSpotify\n").unwrap());
            c
        };
        assert_eq!(held().mute(false), Some(Key::Play));
        // played by hand, another app, the car's radio, the session has ended
        for ev in ["M\t2\tSpotify\n", "M\t3\tPodcasts\n", "M\t0\n"] {
            let mut c = held();
            c.p.on_event(aa_event(ev).unwrap());
            assert_eq!(c.mute(false), None, "{ev:?}");
        }
        let mut c = held();
        c.p.on_event(Event::NewSource);
        assert_eq!(c.mute(false), None);
        // CarPlay is not touched by either
        let mut c = Car::held();
        c.p.on_event(Event::NewSource);
        c.p.on_event(aa_event("M\t0\n").unwrap());
        assert_eq!(c.mute(false), Some(Key::Play));
        assert!(aa_event("S\t1\n").is_none() && aa_event("M\tx\n").is_none());
    }

    #[test]
    fn only_the_main_sink() {
        let sig = zbus::Message::signal("/a", "org.genivi.audiomanager.commandinterface", "SinkMuteStateChanged");
        assert_eq!(mute_state(&sig.build(&(4u16, 1i16)).unwrap()), Some((4, 1)));
        assert_eq!(main_mute(4, 1), Some(true));
        assert_eq!(main_mute(4, 2), Some(false));
        assert_eq!((main_mute(4, 0), main_mute(3, 1)), (None, None));
    }

    /// From the phone's own frames to the keys on libcpaac's socket.
    #[tokio::test]
    async fn from_the_phone_to_the_shim() {
        use iap2_csm::CsmMessage;
        use iap2_csm::messages::communications::CallStateUpdate;
        use iap2_csm::messages::now_playing::{NowPlayingUpdate, PlaybackAttributes, PlaybackStatus};
        let dir = std::env::temp_dir().join(format!("iap2bt-mute-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let (sock, flag) = (dir.join("s"), dir.join("flag"));
        std::fs::write(&flag, "").unwrap();
        let shim = tokio::net::UnixListener::bind(&sock).unwrap();
        let (tx, rx) = unbounded_channel();
        let (mute, mute_rx) = unbounded_channel();
        tokio::spawn(run(rx, mute_rx, sock.to_string_lossy().into(), flag.to_string_lossy().into()));
        let np = crate::nowplaying::Bridge::open("").told_to(Some(tx));
        let phone = |st| {
            let f = NowPlayingUpdate {
                playback_attributes: Some(PlaybackAttributes { status: Some(st), elapsed_ms: None, app_name: None, app_bundle_id: None }),
                media_item_attributes: None,
            };
            np.on_frame(0x5001, &f.encode());
        };
        async fn key(shim: &tokio::net::UnixListener, answer: &[u8]) -> Option<String> {
            let (mut s, _) = tokio::time::timeout(Duration::from_millis(400), shim.accept()).await.ok()?.unwrap();
            let mut b = [0u8; 32];
            let n = s.read(&mut b).await.unwrap();
            s.write_all(answer).await.unwrap();
            Some(String::from_utf8_lossy(&b[..n]).into_owned())
        }
        phone(PlaybackStatus::Playing);
        mute.send(true).unwrap();
        assert_eq!(key(&shim, b"OK\n").await.as_deref(), Some("PAUSE\n"));
        phone(PlaybackStatus::Paused);
        mute.send(false).unwrap();
        assert_eq!(key(&shim, b"OK\n").await.as_deref(), Some("PLAY\n"));
        phone(PlaybackStatus::Playing);
        // the shim refuses: nothing to take back
        mute.send(true).unwrap();
        assert_eq!(key(&shim, b"NO the microphone is open\n").await.as_deref(), Some("PAUSE\n"));
        mute.send(false).unwrap();
        assert_eq!(key(&shim, b"OK\n").await, None);
        // a call while muted
        mute.send(true).unwrap();
        assert_eq!(key(&shim, b"OK\n").await.as_deref(), Some("PAUSE\n"));
        phone(PlaybackStatus::Paused);
        let ring = CallStateUpdate {
            remote_id: None, display_name: None, status: Some(2), direction: None, call_uuid: Some("x".into()), disconnect_reason: None,
        };
        np.on_frame(0x4155, &ring.encode());
        mute.send(false).unwrap();
        assert_eq!(key(&shim, b"OK\n").await, None);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
