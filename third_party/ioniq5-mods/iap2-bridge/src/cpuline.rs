//! One line about the CPU in our log: since power-on, at 15, 30, 45 and 60 s, then once a minute. The flight recorder
//! measures this too, but it starts late, costs CPU itself, and is off on most cars. This reads some 15 small files of
//! /proc and starts no process and no thread.
use std::collections::HashMap;
use std::fmt::Write;
use std::time::Duration;

/// What iap2_bridge.sh and IONIQ Tools leave running, by their pid files
const PID_DIRS: [&str; 2] = ["/run/iap2bt", "/run/ioniqapp"];
const PID_FILES: [&str; 2] = ["/run/ioniqappd.pid", "/run/ioniqtermd.pid"];

#[derive(Default, Clone, Debug, PartialEq)]
struct Total {
    user: u64,
    system: u64,
    irq: u64,
    idle: u64,
    cores: u64,
    intr: u64,
    ctxt: u64,
    forks: u64,
}

fn total(stat: &str) -> Option<Total> {
    let mut t = Total::default();
    let mut seen = false;
    for l in stat.lines() {
        let mut w = l.split_ascii_whitespace();
        let key = w.next().unwrap_or("");
        let mut n = || w.next().and_then(|v| v.parse::<u64>().ok()).unwrap_or(0);
        match key {
            "cpu" => {
                let f: [u64; 8] = std::array::from_fn(|_| n()); // user nice system idle iowait irq softirq steal
                t.user = f[0] + f[1];
                t.system = f[2];
                t.idle = f[3] + f[4];
                t.irq = f[5] + f[6];
                seen = true;
            }
            "intr" => t.intr = n(),
            "ctxt" => t.ctxt = n(),
            "processes" => t.forks = n(),
            _ if key.starts_with("cpu") => t.cores += 1,
            _ => {}
        }
    }
    (seen && t.cores > 0).then_some(t)
}

/// (start time, CPU ticks with those of its children that have ended) from /proc/<pid>/stat
fn program(stat: &str) -> Option<(u64, u64)> {
    let f: Vec<&str> = stat.rsplit_once(") ")?.1.split_ascii_whitespace().collect();
    let n = |i: usize| f.get(i).and_then(|v| v.parse::<u64>().ok());
    Some((n(19)?, n(11)? + n(12)? + n(13)? + n(14)?))
}

#[derive(Default)]
struct Snap {
    up: f64,
    t: Total,
    ours: HashMap<(String, u32, u64), u64>,
}

fn line(old: &Snap, new: &Snap) -> Option<String> {
    let secs = new.up - old.up;
    let d = |f: fn(&Total) -> u64| f(&new.t).saturating_sub(f(&old.t)) as f64;
    let (user, system, irq, idle) = (d(|t| t.user), d(|t| t.system), d(|t| t.irq), d(|t| t.idle));
    let all = user + system + irq + idle;
    if secs < 1.0 || all <= 0.0 {
        return None;
    }
    let pct = |ticks: f64| 100.0 * new.t.cores as f64 * ticks / all; // of one core
    let mut s = format!(
        "cpu: [up {:.0}] {secs:.0} s: {:.0}% of {} cores busy, percent of one core: user {:.0} system {:.0} irq {:.0}; per s: {:.1} new processes, {:.0} switches, {:.0} interrupts; ours:",
        new.up, 100.0 * (all - idle) / all, new.t.cores, pct(user), pct(system), pct(irq),
        d(|t| t.forks) / secs, d(|t| t.ctxt) / secs, d(|t| t.intr) / secs
    );
    let mut ours: Vec<(&str, f64)> = new
        .ours
        .iter()
        .map(|(k, v)| (k.0.as_str(), pct(v.saturating_sub(old.ours.get(k).copied().unwrap_or(0)) as f64)))
        .collect();
    ours.sort_by(|a, b| b.1.total_cmp(&a.1).then(a.0.cmp(b.0)));
    for (name, p) in ours {
        let _ = write!(s, " {name} {p:.1}");
    }
    Some(s)
}

/// Seconds after power-on of the next line
fn next_mark(up: f64) -> f64 {
    let soon = up + 2.0;
    [15.0, 30.0, 45.0, 60.0].into_iter().find(|m| *m > soon).unwrap_or(((soon / 60.0).floor() + 1.0) * 60.0)
}

fn uptime() -> Option<f64> {
    std::fs::read_to_string("/proc/uptime").ok()?.split_ascii_whitespace().next()?.parse().ok()
}

fn snap() -> Option<Snap> {
    let mut s = Snap { up: uptime()?, t: total(&std::fs::read_to_string("/proc/stat").ok()?)?, ours: HashMap::new() };
    let mut pids = vec![("iap2bt".to_string(), std::process::id())];
    let files = PID_DIRS
        .iter()
        .filter_map(|d| std::fs::read_dir(d).ok())
        .flat_map(|d| d.flatten().map(|e| e.path()))
        .chain(PID_FILES.iter().map(|f| f.into()));
    for p in files.filter(|p| p.extension().is_some_and(|x| x == "pid")) {
        let pid = std::fs::read_to_string(&p).ok().and_then(|t| t.trim().parse::<u32>().ok());
        if let (Some(name), Some(pid)) = (p.file_stem().and_then(|n| n.to_str()), pid) {
            if !pids.iter().any(|(_, known)| *known == pid) {
                pids.push((name.to_string(), pid));
            }
        }
    }
    for (name, pid) in pids {
        if let Some((start, ticks)) = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok().and_then(|t| program(&t)) {
            s.ours.insert((name, pid, start), ticks);
        }
    }
    Some(s)
}

pub async fn run() {
    let mut old = Snap::default(); // the counters start at power-on, so the first line covers all of the start so far
    while let Some(new) = snap() {
        if let Some(l) = line(&old, &new) {
            crate::log!("{l}");
        }
        let wait = next_mark(new.up) - new.up;
        old = new;
        tokio::time::sleep(Duration::from_secs_f64(wait)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "cpu  100 10 50 800 40 5 5 0 0 0\ncpu0 50 5 25 400 20 3 2 0 0 0\ncpu1 50 5 25 400 20 2 3 0 0 0\nintr 9000 1 2 3\nctxt 20000\nbtime 1\nprocesses 500\n";
    const B: &str = "cpu  1000 110 550 1200 40 55 55 0 0 0\ncpu0 0 0 0 0 0 0 0 0 0 0\ncpu1 0 0 0 0 0 0 0 0 0 0\nintr 39000 1 2 3\nctxt 80000\nbtime 1\nprocesses 650\n";

    fn at(up: f64, stat: &str, ours: &[(&str, u32, u64, u64)]) -> Snap {
        Snap { up, t: total(stat).unwrap(), ours: ours.iter().map(|(n, p, s, t)| ((n.to_string(), *p, *s), *t)).collect() }
    }

    #[test]
    fn a_line_between_two_looks() {
        let a = at(20.0, A, &[("iap2bt", 7, 1, 10), ("apkeeper", 8, 2, 100)]);
        // the keeper was started again under the same pid: its old ticks do not count
        let b = at(30.0, B, &[("iap2bt", 7, 1, 30), ("apkeeper", 8, 9, 4)]);
        assert_eq!(
            line(&a, &b).unwrap(),
            "cpu: [up 30] 10 s: 80% of 2 cores busy, percent of one core: user 100 system 50 irq 10; per s: 15.0 new processes, 6000 switches, 3000 interrupts; ours: iap2bt 2.0 apkeeper 0.4"
        );
        assert!(line(&Snap::default(), &a).unwrap().starts_with("cpu: [up 20] 20 s: 17% of 2 cores busy"), "since power-on");
        assert_eq!(line(&b, &b), None);
    }

    #[test]
    fn the_name_of_a_program_may_hold_anything() {
        let s = "42 (a) b) (c) S 1 2 3 0 -1 4194304 1 2 3 4 11 12 13 14 20 0 5 0 777 1 2";
        assert_eq!(program(s), Some((777, 50)));
        assert_eq!(program("42 (x"), None);
        assert_eq!(total("intr 5\n"), None);
    }

    #[test]
    fn marks() {
        for (up, m) in [(3.0, 15.0), (14.0, 30.0), (15.0, 30.0), (44.9, 60.0), (45.0, 60.0), (59.0, 120.0), (60.01, 120.0), (185.0, 240.0)] {
            assert_eq!(next_mark(up), m, "at {up}");
        }
    }
}
