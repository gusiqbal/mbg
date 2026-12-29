//! What is running and how loaded the Mac is: the lines the app's Activity tab reads.
use libc::{c_int, c_void};
use std::collections::HashMap;
use std::ffi::CStr;
use std::process::Command;
use std::time::Instant;

/// stdout of a command, or nothing if it cannot run.
fn out(exe: &str, args: &[&str]) -> String {
    Command::new(exe).args(args).env("LC_ALL", "C").output().map_or(String::new(), |o| String::from_utf8_lossy(&o.stdout).into_owned())
}

struct Ps<'a> {
    pid: i32,
    uid: u32,
    cpu: f64, // seconds used so far
    path: &'a str,
}

fn parse_ps(text: &str) -> impl Iterator<Item = Ps<'_>> {
    text.lines().filter_map(|line| {
        let (pid, rest) = line.trim_start().split_once(' ')?;
        let (uid, rest) = rest.trim_start().split_once(' ')?;
        let (time, path) = rest.trim_start().split_once(' ')?;
        let cpu = time.split(':').try_fold(0.0, |sum, part| Some(sum * 60.0 + part.parse::<f64>().ok()?))?;
        Some(Ps { pid: pid.parse().ok()?, uid: uid.parse().ok()?, cpu, path: path.trim_start() })
    })
}

/// The app a process belongs to: its outermost .app bundle, else the name of its binary.
fn app_name(path: &str) -> &str {
    match path.find(".app/") {
        Some(end) => path[..end].rsplit('/').next().unwrap(),
        None => path.rsplit('/').next().unwrap(),
    }
}

/// top's memory column ("512K", "1234M+", "3G", "0B") in KB.
fn mem_kb(s: &str) -> f64 {
    let end = s.find(|c: char| !c.is_ascii_digit() && c != '.').unwrap_or(s.len());
    let n: f64 = s[..end].parse().unwrap_or(0.0);
    match s[end..].chars().next() {
        Some('G') => n * 1048576.0,
        Some('M') => n * 1024.0,
        Some('B') => n / 1024.0,
        _ => n,
    }
}

/// Processes of other users and parts of macOS get no stop button.
fn locked(p: &Ps, me: u32) -> bool {
    p.uid != me || ["/System/", "/Library/", "/usr/libexec/", "/usr/sbin/", "/usr/bin/", "/sbin/", "/bin/"].iter().any(|s| p.path.starts_with(s))
}

/// memKB, cpu%, count, stoppable, app, pids: processes added up per app, most memory first.
/// CPU is what each process used while top was reading memory, so no second top sample is needed.
pub fn procs() {
    const PS: [&str; 2] = ["-Ao", "pid=,uid=,time=,comm="];
    let before = out("ps", &PS);
    let started = Instant::now();
    let mem = out("top", &["-l", "1", "-n", "5000", "-stats", "pid,mem"]);
    let secs = started.elapsed().as_secs_f64();
    let after = out("ps", &PS);

    let before: HashMap<i32, f64> = parse_ps(&before).map(|p| (p.pid, p.cpu)).collect();
    let mem: HashMap<i32, f64> = mem
        .lines()
        .skip_while(|l| !l.starts_with("PID"))
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            Some((f.next()?.trim_end_matches('*').parse().ok()?, mem_kb(f.next()?)))
        })
        .collect();

    #[derive(Default)]
    struct App {
        kb: f64,
        cpu: f64,
        pids: Vec<String>,
        locked: bool,
    }
    let me = unsafe { libc::getuid() };
    let mut apps: HashMap<&str, App> = HashMap::new();
    for p in parse_ps(&after) {
        let Some(kb) = mem.get(&p.pid) else { continue };
        let a = apps.entry(app_name(p.path)).or_default();
        a.kb += kb;
        a.cpu += (p.cpu - before.get(&p.pid).unwrap_or(&p.cpu)).max(0.0) / secs * 100.0;
        a.pids.push(p.pid.to_string());
        a.locked |= locked(&p, me);
    }
    let mut apps: Vec<_> = apps.into_iter().collect();
    apps.sort_by(|a, b| b.1.kb.total_cmp(&a.1.kb));
    for (name, a) in apps.iter().take(15) {
        println!("{:.0}\t{:.1}\t{}\t{}\t{name}\t{}", a.kb, a.cpu, a.pids.len(), !a.locked as u8, a.pids.join(" "));
    }
}

fn cwd(pid: i32) -> Option<String> {
    let mut info: libc::proc_vnodepathinfo = unsafe { std::mem::zeroed() };
    let size = size_of_val(&info) as c_int;
    let n = unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDVNODEPATHINFO, 0, (&raw mut info).cast(), size) };
    // SAFETY: the kernel filled the whole struct, and vip_path is a NUL-terminated path
    (n == size).then(|| unsafe { CStr::from_ptr((&raw const info.pvi_cdir.vip_path).cast()) }.to_string_lossy().into_owned())
}

/// Dev servers: listening processes whose binary sits outside system and app folders.
// ponytail: a plain list of folders; widen it if a server is missed or an app shows up
fn ports(home: &str) -> String {
    let skip = ["/System/", "/usr/libexec/", "/usr/sbin/", "/Applications/", "/Library/"].map(String::from);
    let skip = [&skip[..], &[format!("{home}/Library/"), format!("{home}/.vscode/")]].concat();
    let mut listeners: Vec<(i32, Vec<&str>)> = Vec::new();
    let text = out("lsof", &["-nP", "-iTCP", "-sTCP:LISTEN", "-Fpn"]);
    for line in text.lines() {
        if let Some(pid) = line.strip_prefix('p').and_then(|p| p.parse().ok()) {
            listeners.push((pid, Vec::new()));
        } else if let (Some((_, ports)), Some((_, port))) = (listeners.last_mut(), line.strip_prefix('n').and_then(|n| n.rsplit_once(':'))) {
            if !ports.contains(&port) {
                ports.push(port);
            }
        }
    }
    listeners.sort();
    let pids: Vec<_> = listeners.iter().map(|l| l.0.to_string()).collect();
    let ps = out("ps", &["-o", "pid=,comm=", "-p", &pids.join(",")]);
    let exes: HashMap<i32, &str> = ps.lines().filter_map(|l| l.trim().split_once(' ')).filter_map(|(pid, exe)| Some((pid.parse().ok()?, exe.trim()))).collect();
    let mut rows = String::new();
    for (pid, ports) in listeners {
        let Some(exe) = exes.get(&pid).filter(|e| !skip.iter().any(|s| e.starts_with(s))) else { continue };
        let name = exe.rsplit('/').next().unwrap();
        rows += &format!("port\t{pid}\t{name} :{}\t{}\n", ports.join(" :"), cwd(pid).unwrap_or_default());
    }
    rows
}

fn simulators() -> String {
    let text = out("xcrun", &["simctl", "list", "devices", "booted"]);
    let booted = text.lines().filter(|l| l.contains("(Booted)"));
    booted
        .filter_map(|l| {
            let (name, rest) = l.trim().split_once(" (")?;
            // a name can hold brackets itself: "iPad Pro (11-inch) (UDID) (Booted)"
            let id = rest.split(['(', ')']).find(|p| p.len() == 36 && p.matches('-').count() == 4)?;
            let name = l.trim().split_once(&format!(" ({id}")).map_or(name, |n| n.0);
            Some(format!("sim\t{id}\t{name}\tiOS Simulator\n"))
        })
        .collect()
}

fn emulator(line: &str) -> Option<String> {
    let mut words = line.split_whitespace();
    let pid = words.next()?;
    if !words.next()?.contains("qemu-system") {
        return None;
    }
    let name = words.skip_while(|w| *w != "-avd").nth(1)?;
    Some(format!("emu\t{pid}\t{name}\tAndroid emulator\n"))
}

/// kind, ref, name, detail: dev servers, containers, simulators and emulators that are running.
pub fn stack(home: &str) {
    let ps = out("ps", &["-Axo", "pid=,args="]);
    // only ask a tool that is already running: docker and simctl would otherwise start their own background service
    let docker = ["OrbStack Helper", "com.docker.backend", "dockerd"].iter().any(|n| ps.contains(n));
    let sims = ps.contains("launchd_sim");
    let (ports, docker, sims) = std::thread::scope(|s| {
        let ports = s.spawn(|| ports(home));
        let docker = s.spawn(|| if docker { out("docker", &["ps", "--format", "docker\t{{.ID}}\t{{.Names}}\t{{.Status}}"]) } else { String::new() });
        let sims = s.spawn(|| if sims { simulators() } else { String::new() });
        (ports.join().unwrap(), docker.join().unwrap(), sims.join().unwrap())
    });
    print!("{ports}{docker}{sims}{}", ps.lines().filter_map(emulator).collect::<String>());
}

fn sysctl<T: Copy>(name: &CStr) -> Option<T> {
    let mut v = std::mem::MaybeUninit::<T>::zeroed();
    let mut len = size_of::<T>();
    let r = unsafe { libc::sysctlbyname(name.as_ptr(), v.as_mut_ptr().cast::<c_void>(), &mut len, std::ptr::null_mut(), 0) };
    // SAFETY: only used with integers and a plain C struct, for which any bytes are a value
    (r == 0 && len == size_of::<T>()).then(|| unsafe { v.assume_init() })
}

/// swapKB, ramKB, 1-minute load, cores, % of memory free. None if the system will not say.
pub fn sys() -> Option<String> {
    let swap: libc::xsw_usage = sysctl(c"vm.swapusage")?;
    let ram: u64 = sysctl(c"hw.memsize")?;
    let cores: c_int = sysctl(c"hw.ncpu")?;
    let free: c_int = sysctl(c"kern.memorystatus_level")?; // the figure memory_pressure prints
    let mut load = 0f64;
    (unsafe { libc::getloadavg(&mut load, 1) } == 1).then(|| format!("{}\t{}\t{load:.2}\t{cores}\t{free}", swap.xsu_used / 1024, ram / 1024))
}

/// Ends one thing that `stack` or `procs` listed.
pub fn stop(kind: &str, what: &str) -> Result<(), String> {
    let tool = |exe: &str, args: &[&str]| {
        let o = Command::new(exe).args(args).output().map_err(|e| format!("{exe}: {e}"))?;
        if o.status.success() { Ok(()) } else { Err(String::from_utf8_lossy(&o.stderr).trim().to_string()) }
    };
    match kind {
        "docker" => tool("docker", &["stop", what]),
        "sim" => tool("xcrun", &["simctl", "shutdown", what]),
        "port" | "emu" | "pids" => {
            // 0, 1 and negative numbers mean launchd or whole groups of processes to kill()
            let pids: Option<Vec<i32>> = what.split_whitespace().map(|p| p.parse().ok().filter(|p| *p > 1)).collect();
            let pids = pids.filter(|p| !p.is_empty()).ok_or(format!("not a process id: {what}"))?;
            let mut failed = Vec::new();
            for pid in pids {
                if unsafe { libc::kill(pid, libc::SIGTERM) } != 0 {
                    let e = std::io::Error::last_os_error();
                    if e.raw_os_error() != Some(libc::ESRCH) {
                        failed.push(format!("{pid}: {e}")); // ESRCH: it already ended
                    }
                }
            }
            if failed.is_empty() { Ok(()) } else { Err(failed.join("\n")) }
        }
        _ => Err(format!("unknown kind: {kind}")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_ps_top_and_emulator_lines() {
        let p = parse_ps("  501   502   1:02:03.50 /Applications/Microsoft Edge.app/Contents/Frameworks/X.app/Contents/MacOS/X").next().unwrap();
        assert_eq!((p.pid, p.uid, p.cpu), (501, 502, 3723.5));
        assert_eq!(app_name(p.path), "Microsoft Edge");
        assert!(!locked(&p, 502) && locked(&p, 501));
        assert!(locked(&parse_ps("9 502 0:00.01 /System/Library/CoreServices/Dock.app/Contents/MacOS/Dock").next().unwrap(), 502));
        assert_eq!(app_name("/opt/homebrew/bin/node"), "node");
        assert_eq!([mem_kb("512K"), mem_kb("2M+"), mem_kb("1G-"), mem_kb("0B")], [512.0, 2048.0, 1048576.0, 0.0]);
        assert_eq!(emulator("77 /sdk/qemu-system-aarch64 -netdelay none -avd Pixel_9 -port 5554").as_deref(), Some("emu\t77\tPixel_9\tAndroid emulator\n"));
        assert_eq!(emulator("78 grep qemu-system -avd x"), None);
    }

    #[test]
    fn stop_refuses_ids_that_reach_beyond_one_process() {
        for bad in ["", "0", "1", "-1", "12 -1", "x"] {
            assert!(stop("pids", bad).is_err(), "{bad:?}");
        }
    }
}
