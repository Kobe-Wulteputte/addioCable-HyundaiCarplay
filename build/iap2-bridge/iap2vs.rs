// iap2vs - answers the iPhone's vehicle-state requests (CarPlay climate, seats, ...) on the unit.
//
// The shim (vendor/cpaac.c) terminates the phone's two vehicle-state data streams and passes each
// message here over a FIFO; LIVI's VehicleState answers it (configResponse, registerResponse,
// writeResponse, updateNotify) and the answers go back over a second FIFO.
//
// The values are the car's own climate settings, heard on CAN (climate_can.rs). By default nothing is
// sent to the car: what the phone writes is logged, then the car's value is sent back to it. Until the
// car has said anything, CarPlay shows the climate as off.
// Only when the file <allow> says "temp" or "all" (read at every tap, so removing it stops everything at
// once) a tap becomes one of the stock climate screen's commands: climate_cmd.rs.
//
// Built by gen_vspi.sh against LIVI's own source at the pinned revision, as a process of its own so
// that a fault here cannot take the Bluetooth bridge (iap2bt) down.
// Based on LIVI by Lasse Heitgres (https://github.com/f-io/LIVI), GPL-3.0-or-later.
//
//   iap2vs describe [<driver> <passenger>]  the /info vehicleStateProtocolInfo entry, as a binary plist on
//                          stdout, for seats with these options (climate_can.rs; without: heating only)
//   iap2vs run <up> <down> [<copy> [<allow> <sender> [<info> <seats>]]]  serve (up: shim -> us, down: us -> shim;
//                          copy: the last CAN frames, on a RAM disk, read back when this program
//                          restarts; sender: a copy of this program under a name the micom daemon
//                          listens to; info: the shim's copy of that entry, rewritten when the car says
//                          what its seats have; seats: where that is kept for the next boot)
//   iap2vs call <11 bytes> one climate command to the micom daemon (what the sender is run with)
//   iap2vs decode <ID#hex>...  what those CAN frames mean, as JSON
#![allow(dead_code, unused_imports, unused_variables)]
mod bplist;
mod climate_can;
mod climate_cmd;
mod image_archive;
mod opack;
mod vehicle_state;

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use climate_cmd::{Allowed, Commands, Frame, deliver, hex};
use std::sync::mpsc::{RecvTimeoutError, Sender, channel};
use std::time::{Duration, Instant};
use vehicle_state::{Lane, VehicleState};

/// ['V' 'S' lane 0][session tag u32 BE][length u32 BE], then the OPACK message (both directions).
/// The answer repeats the tag: the shim drops answers to a session that is gone.
const HEADER: usize = 12;
const MAX_MESSAGE: usize = 4 * 1024 * 1024;

/// The description in /info and the one answered here must be the same car.
fn car() -> VehicleState {
    VehicleState::new(false, "0.1.0", "2026-12-22 00:00").with_climate(true)
}

fn uptime() -> String {
    std::fs::read_to_string("/proc/uptime")
        .ok()
        .and_then(|s| s.split(' ').next().map(str::to_string))
        .unwrap_or_else(|| "?".into())
}

fn next_message(up: &mut File) -> io::Result<(u8, u32, Vec<u8>)> {
    let mut head = [0u8; HEADER];
    up.read_exact(&mut head)?;
    let mut skipped = 0u64;
    loop {
        let len = u32::from_be_bytes([head[8], head[9], head[10], head[11]]) as usize;
        if head[0] == b'V' && head[1] == b'S' && head[2] <= 1 && head[3] == 0 && len <= MAX_MESSAGE {
            if skipped > 0 {
                println!("[iap2vs] {skipped} stray bytes skipped");
            }
            let mut body = vec![0u8; len];
            up.read_exact(&mut body)?;
            let tag = u32::from_be_bytes([head[4], head[5], head[6], head[7]]);
            return Ok((head[2], tag, body));
        }
        head.copy_within(1.., 0);
        up.read_exact(&mut head[HEADER - 1..])?;
        skipped += 1;
    }
}

/// The phone reads the description when it connects, often before the car has said a word after a boot: what the
/// seats have is kept, and the entry is written again as soon as it is known.
fn seats_known(info: &str, saved: &str) {
    let [d, p] = climate_can::seats();
    let text = format!("{d} {p}\n");
    let kept = std::fs::read_to_string(saved).is_ok_and(|s| s == text) || std::fs::write(saved, &text).is_ok();
    let result = replace(info, &bplist::encode(&car().info_entry().1));
    println!(
        "[iap2vs] {} seats (heating, ventilation steps): driver {:?}, passenger {:?}; description {}, {}",
        uptime(),
        climate_can::seat_steps(d),
        climate_can::seat_steps(p),
        result.map_or_else(|e| format!("not written: {e}"), |()| "written".into()),
        if kept { "kept" } else { "not kept" },
    );
}

/// The shim may be reading it: a new file moved over the old one, with the old one's Smack label.
fn replace(path: &str, data: &[u8]) -> io::Result<()> {
    let new = format!("{path}.new");
    std::fs::write(&new, data)?;
    #[cfg(unix)]
    std::fs::set_permissions(&new, std::os::unix::fs::PermissionsExt::from_mode(0o644))?;
    #[cfg(target_os = "linux")]
    {
        let c = |s: &str| std::ffi::CString::new(s).map_err(io::Error::other);
        let (old, to, name) = (c(path)?, c(&new)?, c("security.SMACK64")?);
        let mut label = [0u8; 256];
        unsafe {
            let n = libc::getxattr(old.as_ptr(), name.as_ptr(), label.as_mut_ptr().cast(), label.len());
            if n > 0 && libc::setxattr(to.as_ptr(), name.as_ptr(), label.as_ptr().cast(), n as usize, 0) != 0 {
                let e = io::Error::last_os_error();
                let _ = std::fs::remove_file(&new);
                return Err(e);
            }
        }
    }
    std::fs::rename(&new, path)
}

fn parse_seats(text: &str) -> Option<[u8; 2]> {
    let v: Vec<u8> = text.split_whitespace().map_while(|w| w.parse().ok()).collect();
    <[u8; 2]>::try_from(v).ok().filter(|o| o.iter().all(|o| *o <= 7))
}

enum Event {
    Phone(u8, u32, Vec<u8>),
    Car(u32, Vec<u8>),
    Stopped(io::Error),
}

/// The CAN listener: a thread of its own that only reads. Without CAN the phone is still answered.
#[cfg(target_os = "linux")]
fn listen_to_car(to: Sender<Event>) {
    let mut last = String::new();
    loop {
        let e = match climate_can::socket::Listener::open() {
            Ok(can) => {
                println!("[iap2vs] {} listening on every CAN interface (read only)", uptime());
                loop {
                    match can.read() {
                        Ok((id, data)) => {
                            if to.send(Event::Car(id, data)).is_err() {
                                return;
                            }
                        }
                        Err(e) => break e,
                    }
                }
            }
            Err(e) => e,
        };
        if e.to_string() != last {
            last = e.to_string();
            println!("[iap2vs] {} CAN: {last} - trying again every 2 s", uptime());
        }
        std::thread::sleep(std::time::Duration::from_secs(2));
    }
}
#[cfg(not(target_os = "linux"))]
fn listen_to_car(_: Sender<Event>) {}

fn send(down: &mut File, tag: u32, answers: Vec<(Lane, Vec<u8>)>) -> io::Result<()> {
    for (to, answer) in answers {
        let mut frame = vec![b'V', b'S', u8::from(matches!(to, Lane::High)), 0];
        frame.extend(tag.to_be_bytes());
        frame.extend((answer.len() as u32).to_be_bytes());
        frame.extend(answer);
        down.write_all(&frame)?;
    }
    Ok(())
}

/// the climate values a phone message writes
fn written(message: &[u8]) -> Vec<&'static str> {
    use opack::Value;
    let request = opack::decode(message)
        .and_then(|o| o.get("pluginData").and_then(Value::as_data).and_then(opack::decode));
    let Some(r) = request.filter(|r| r.get("command").and_then(Value::as_str) == Some("writeRequest")) else {
        return Vec::new();
    };
    let values = r.get("values").and_then(Value::as_dict).unwrap_or(&[]);
    values
        .iter()
        .filter_map(|(k, _)| k.as_int())
        // a seat's on/off button: LIVI's rules have already moved the level that goes with it
        .map(|iid| if matches!(iid, 1027 | 1031) { iid - 1 } else { iid })
        .filter_map(|iid| vehicle_state::CLIMATE_KEYS.iter().find(|(_, i)| *i == iid).map(|(k, _)| *k))
        .collect()
}

/// The commands leave from a thread of their own: a slow D-Bus must not hold the phone's answers up.
/// The second frame of a pair is the release, as late as the stock programs send it:
/// 120 ms (seats, climate screen), 300 ms (off, defrost, rear window: voice control).
fn sender(program: String) -> Sender<Vec<Frame>> {
    let (to, frames) = channel::<Vec<Frame>>();
    std::thread::spawn(move || {
        for pair in frames {
            for (n, f) in pair.iter().enumerate() {
                if n > 0 {
                    let ms = if f[1] == 0xA2 { 120 } else { 300 };
                    std::thread::sleep(Duration::from_millis(ms));
                }
                let result = deliver(&program, f);
                println!("[iap2vs] {} to the car: {} {}", uptime(), hex(f), result.err().unwrap_or_else(|| "handed over".into()));
            }
        }
    });
    to
}

fn run(up: &str, down: &str, copy: Option<&str>, commands: Option<(&str, &str)>, info: Option<(&str, &str)>) -> io::Result<()> {
    let allowed = || {
        commands
            .and_then(|(allow, _)| std::fs::read_to_string(allow).ok())
            .map_or(Allowed::Nothing, |s| Allowed::parse(&s))
    };
    let out = commands.map(|(_, program)| sender(program.to_string()));
    let mut goals = Commands::default();
    // read + write: the FIFOs never report an end while the shim is not there
    let open = |p: &str| OpenOptions::new().read(true).write(true).open(p);
    let (mut up, mut down) = (open(up)?, open(down)?);
    println!("[iap2vs] {} ready (the car's values; commands to the car: {:?})", uptime(), allowed());
    let mut frames = climate_can::Frames::default();
    if let Some(text) = copy.and_then(|c| std::fs::read_to_string(c).ok()) {
        frames.load(&text);
        println!("[iap2vs] {} from before the restart: {}", uptime(), frames.dump());
    }
    if let Some((info, saved)) = info {
        if let Some(options) = std::fs::read_to_string(saved).ok().as_deref().and_then(parse_seats) {
            climate_can::set_seats(options);
            seats_known(info, saved);
        }
    }
    let (to, events) = channel();
    let car_events = to.clone();
    std::thread::spawn(move || listen_to_car(car_events));
    std::thread::spawn(move || {
        loop {
            let event = match next_message(&mut up) {
                Ok((lane, tag, message)) => Event::Phone(lane, tag, message),
                Err(e) => Event::Stopped(e),
            };
            let stop = matches!(event, Event::Stopped(_));
            if to.send(event).is_err() || stop {
                return;
            }
        }
    });
    let mut session = None;
    let mut state = car();
    let mut logged = 0u32;
    // Hold off pushing stale pre-command CAN values back over updateNotify while a finger drag / tap settles,
    // avoiding same-turn contradicting updateNotify bursts (e.g. auto:false -> auto:true) that drop iOS CAF.
    const DRAG_HOLDOFF: Duration = Duration::from_millis(450);
    let mut drag_quiet_until: Option<Instant> = None;
    loop {
        let now_wait = Instant::now();
        let wait = if !goals.is_empty() {
            Duration::from_millis(50)
        } else if let Some(until) = drag_quiet_until {
            until.saturating_duration_since(now_wait).max(Duration::from_millis(20))
        } else {
            Duration::from_secs(3600)
        };
        let event = match events.recv_timeout(wait) {
            Ok(e) => Some(e),
            Err(RecvTimeoutError::Timeout) => None,
            Err(RecvTimeoutError::Disconnected) => return Ok(()),
        };
        let mut answers = Vec::new();
        let mut is_phone_write = false;
        match event {
            None => {}
            Some(event) => match event {
            Event::Stopped(e) => return Err(e),
            Event::Car(id, data) => {
                if frames.take(id, &data) {
                if logged < 3000 {
                    logged += 1;
                    let values = serde_json::Value::Object(frames.climate());
                    println!("[iap2vs] {} car {id:X} | {} | {values}", uptime(), frames.dump());
                }
                if let Some(c) = copy {
                    let _ = std::fs::write(c, frames.dump());
                }
                // both seats in one go; a running session keeps what the phone was told, the next one is right
                if let ([Some(d), Some(p)], Some((info, saved))) = (frames.seat_options(), info)
                    && climate_can::set_seats([d, p])
                {
                    seats_known(info, saved);
                }
                }
            }
            Event::Phone(lane, tag, message) => {
                if session != Some(tag) {
                    session = Some(tag);
                    state = car();
                    goals.clear();
                    drag_quiet_until = None;
                    state.set_climate(&frames.climate());
                    println!("[iap2vs] {} new phone session {tag:08x}", uptime());
                }
                let from = if lane == 1 { Lane::High } else { Lane::Normal };
                answers = state.handle(from, &message);
                let keys = written(&message);
                if !keys.is_empty() {
                    is_phone_write = true;
                    let now = Instant::now();
                    drag_quiet_until = Some(now + DRAG_HOLDOFF);
                    let phone = state.climate().unwrap_or_default();
                    for line in goals.ask(allowed(), &keys, &phone, &frames, now) {
                        println!("[iap2vs] {} {line}", uptime());
                    }
                }
                println!(
                    "[iap2vs] {} lane {lane}: {} B in, {} answer(s), {} B out",
                    uptime(),
                    message.len(),
                    answers.len(),
                    answers.iter().map(|(_, m)| m.len()).sum::<usize>()
                );
            }
            },
        }
        if !goals.is_empty() {
            if allowed() == Allowed::Nothing {
                goals.clear();
            }
            let (list, log) = goals.next(&frames, Instant::now());
            for line in log {
                println!("[iap2vs] {} {line}", uptime());
            }
            if let (false, Some(out)) = (list.is_empty(), &out) {
                let _ = out.send(list);
            }
        }
        if let Some(tag) = session {
            let now = Instant::now();
            if drag_quiet_until.is_some_and(|until| now >= until) {
                drag_quiet_until = None;
            }
            // Never fight an incoming writeRequest in the same packet or during the 450 ms drag holdoff:
            // let writeResponse + LIVI's settled updateNotify leave cleanly, then reconcile with CAN
            // once the gesture settles (or immediately on non-pending CAN updates outside a drag).
            if !is_phone_write && drag_quiet_until.is_none() {
                let mut values = frames.climate();
                values.retain(|k, _| !goals.pending(k));
                // LIVI's own rules may change a neighbour (a new blower level switches AUTO off): until it settles
                for _ in 0..4 {
                    let updates = state.set_climate(&values);
                    if updates.is_empty() {
                        break;
                    }
                    answers.extend(updates);
                }
            }
            if !answers.is_empty() {
                send(&mut down, tag, answers)?;
            }
        }
    }
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args[..] {
        ["describe", ref seats @ ..] if matches!(seats.len(), 0 | 2) => {
            if let Some(options) = parse_seats(&seats.join(" ")) {
                climate_can::set_seats(options);
            }
            let (key, value) = car().info_entry();
            eprintln!("key {key}");
            io::stdout().write_all(&bplist::encode(&value)).unwrap();
        }
        ["decode", ref list @ ..] => {
            let mut frames = climate_can::Frames::default();
            frames.load(&list.join(" "));
            println!("{}", serde_json::Value::Object(frames.climate()));
        }
        ["run", up, down, ref rest @ ..] if matches!(rest.len(), 0 | 1 | 3 | 5) => {
            let commands = rest.get(1).copied().zip(rest.get(2).copied());
            if let Err(e) = run(up, down, rest.first().copied(), commands, rest.get(3).copied().zip(rest.get(4).copied())) {
                println!("[iap2vs] {} stopped: {e}", uptime());
                std::process::exit(1);
            }
        }
        #[cfg(unix)]
        ["call", ref bytes @ ..] => {
            let bytes: Vec<u8> = bytes.iter().filter_map(|b| b.parse().ok()).collect();
            let Some(frame) = Frame::try_from(bytes).ok().filter(climate_cmd::known) else {
                eprintln!("not one of the climate commands");
                std::process::exit(2);
            };
            if let Err(e) = climate_cmd::bus::call(&frame) {
                eprintln!("{e}");
                std::process::exit(1);
            }
        }
        _ => {
            eprintln!("usage: iap2vs describe [<driver> <passenger>] | run <up fifo> <down fifo> [<copy> [<allow> <sender> [<info> <seats>]]] | decode <ID#hex>...");
            std::process::exit(2);
        }
    }
}
