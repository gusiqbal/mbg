//! What is running and how loaded the Mac is: the lines the app's Activity tab reads.
use libc::{c_int, c_void};
use std::collections::HashMap;
use std::ffi::CStr;
use std::io::Write;
use std::process::Command;
use std::time::{Duration, Instant};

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

/// KB of memory per process as top counts it. top may read every process and this tool only the user's own,
/// but it takes half a second of CPU time to do so.
fn top_memory() -> HashMap<i32, f64> {
    out("top", &["-l", "1", "-n", "5000", "-stats", "pid,mem"])
        .lines()
        .skip_while(|l| !l.starts_with("PID"))
        .filter_map(|l| {
            let mut f = l.split_whitespace();
            Some((f.next()?.trim_end_matches('*').parse().ok()?, mem_kb(f.next()?)))
        })
        .collect()
}

/// KB of memory (the same figure as top's) and bytes read and written so far. None for other users' processes.
fn rusage(pid: i32) -> Option<(f64, u64)> {
    let mut info: libc::rusage_info_v2 = unsafe { std::mem::zeroed() };
    let r = unsafe { libc::proc_pid_rusage(pid, libc::RUSAGE_INFO_V2, (&raw mut info).cast()) };
    (r == 0).then(|| (info.ri_phys_footprint as f64 / 1024.0, info.ri_diskio_bytesread + info.ri_diskio_byteswritten))
}

/// A line of nettop, "Microsoft Edge H.1234,5000,700,": the process and its bytes in and out so far.
fn parse_net(line: &str) -> Option<(i32, u64)> {
    let mut f = line.trim_end_matches(',').rsplitn(3, ',');
    let (sent, received) = (f.next()?.parse::<u64>().ok()?, f.next()?.parse::<u64>().ok()?);
    Some((f.next()?.rsplit('.').next()?.parse().ok()?, sent + received))
}

/// What every process has used so far.
struct Usage {
    at: Instant,
    ps: String,
    own: HashMap<i32, (f64, u64)>,
    net: HashMap<i32, u64>,
}

fn usage() -> Usage {
    let ps = out("ps", &["-Ao", "pid=,uid=,time=,comm="]);
    let at = Instant::now();
    let own = parse_ps(&ps).filter_map(|p| Some((p.pid, rusage(p.pid)?))).collect();
    // external: a dev server talking to a browser on this Mac is not network use
    let net = out("nettop", &["-P", "-x", "-n", "-L", "1", "-t", "external", "-J", "bytes_in,bytes_out"]);
    Usage { at, ps, own, net: net.lines().filter_map(parse_net).collect() }
}

/// pid, memKB, % of one core, disk and network bytes a second, stoppable, app, process: most memory first.
/// With `every`, prints that again after so many seconds, with what was used in between.
pub fn procs(every: Option<u64>) {
    const TOP_ROUNDS: usize = 5; // how often other users' memory is read again
    let me = unsafe { libc::getuid() };
    let mut memory = HashMap::new();
    let mut before = usage();
    let mut wait = Duration::from_millis(500);
    for round in 0.. {
        std::thread::sleep(wait);
        if round % TOP_ROUNDS == 0 {
            memory = top_memory();
        }
        let now = usage();
        let secs = (now.at - before.at).as_secs_f64();
        let cpu: HashMap<i32, f64> = parse_ps(&before.ps).map(|p| (p.pid, p.cpu)).collect();
        let mut rows: Vec<_> = parse_ps(&now.ps)
            .filter_map(|p| {
                let own = now.own.get(&p.pid);
                let kb = own.map(|o| o.0).or_else(|| memory.get(&p.pid).copied())?;
                let cpu = (p.cpu - cpu.get(&p.pid).unwrap_or(&p.cpu)).max(0.0) / secs * 100.0;
                let since = |new: Option<u64>, old: Option<u64>| new.unwrap_or(0).saturating_sub(old.or(new).unwrap_or(0)) as f64 / secs;
                let disk = since(own.map(|o| o.1), before.own.get(&p.pid).map(|o| o.1));
                let net = since(now.net.get(&p.pid).copied(), before.net.get(&p.pid).copied());
                let name = p.path.rsplit('/').next().unwrap();
                let line = format!("{}\t{kb:.0}\t{cpu:.1}\t{disk:.0}\t{net:.0}\t{}\t{}\t{name}\n", p.pid, !locked(&p, me) as u8, app_name(p.path));
                Some((kb, line))
            })
            .collect();
        rows.sort_by(|a, b| b.0.total_cmp(&a.0));
        let end = if every.is_some() { "end\n" } else { "" };
        print!("{}{end}", rows.into_iter().map(|r| r.1).collect::<String>());
        let _ = std::io::stdout().flush();
        let Some(every) = every else { return };
        wait = Duration::from_secs(every);
        before = now;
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
    fn reads_nettop_lines() {
        assert_eq!(parse_net("Microsoft Edge H.1234,5000,700,"), Some((1234, 5700)));
        assert_eq!(parse_net("com.apple.WebKi.77,0,1,"), Some((77, 1)));
        assert_eq!(parse_net(",bytes_in,bytes_out,"), None);
    }

    #[test]
    fn reads_what_this_process_uses() {
        let (kb, _) = rusage(std::process::id() as i32).unwrap();
        assert!(kb > 100.0 && kb < 10_485_760.0, "{kb}");
        assert_eq!(rusage(1), None, "launchd belongs to root");
    }

    #[test]
    fn stop_refuses_ids_that_reach_beyond_one_process() {
        for bad in ["", "0", "1", "-1", "12 -1", "x"] {
            assert!(stop("pids", bad).is_err(), "{bad:?}");
        }
    }
}
