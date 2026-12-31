//! mbg (Mac Bin Gone): list known junk locations on macOS, optionally clean them.
//! The Mac app in app/ runs this binary too and reads the tab-separated lists.
mod activity;
mod disk;
mod tui;

use std::io::{BufRead, BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::{exit, Command};
use std::sync::Mutex;

const USAGE: &str = "usage: mbg [COMMAND]
  (none)            interactive menu
  scan              table of known junk and its size
  clean KEY|all     clean one or every item, asking first
  items [KEY]       key, KB, paths, command
  top [DIR]         KB, path of the 20 largest things in a folder
  tree [DIR]        KB on disk, KB in length, files, folders, last change, path of everything in a folder,
                    and of what is 1 MB or more deeper down, as soon as each is measured; a folder's
                    path ends in /. Then for each file type: ext, KB, files, extension
  old [ROOT [DAYS]] KB, path of build folders not touched for DAYS (30), as soon as each is measured
  procs [SECONDS]   pid, KB of memory, % of one core, disk and network bytes a second, can be stopped,
                    app, process; again every SECONDS if given, and then the line end
  stack|sys         the local dev stack, and how loaded the Mac is
  stop KIND REF     end one thing that stack or procs listed
  rm PATH...        delete for good, without asking";

enum Clean {
    All,                 // the paths themselves
    Contents,            // what is inside them; dotfiles stay
    Tool(&'static str),  // a command that knows what is safe to remove
}
use Clean::*;

struct Item {
    key: &'static str,
    paths: &'static [&'static str], // under the home folder
    clean: Clean,
    note: &'static str,
}

const fn item(key: &'static str, paths: &'static [&'static str], clean: Clean) -> Item {
    Item { key, paths, clean, note: "" }
}

const ITEMS: [Item; 18] = [
    item("go-build", &["Library/Caches/go-build"], Contents),
    item("go-mod", &["go/pkg/mod"], All),
    item("yarn", &["Library/Caches/Yarn"], Contents),
    item("npm", &[".npm/_cacache"], All),
    item("brew", &["Library/Caches/Homebrew"], Tool("brew cleanup --prune=all -s")),
    item("gradle-cache", &[".gradle/caches", ".gradle/wrapper/dists"], All),
    Item { note: "   # deletes all emulators", ..item("android-avd", &[".android/avd"], Contents) },
    item("onedrive-logs", &["Library/Logs/OneDrive"], Contents),
    item("claude-vm", &["Library/Application Support/Claude/vm_bundles"], Contents),
    item("claude-sim", &["Library/Application Support/Claude/simulator-builds"], Contents),
    item("docker-build", &["Library/Containers/com.docker.docker"], Tool("docker builder prune -af")),
    item("docker-images", &["Library/Containers/com.docker.docker"], Tool("docker image prune -af")),
    item("xcode-derived", &["Library/Developer/Xcode/DerivedData"], Contents),
    item("ios-support", &["Library/Developer/Xcode/iOS DeviceSupport"], Contents),
    item("simulators", &["Library/Developer/CoreSimulator/Devices"], Tool("xcrun simctl delete unavailable")),
    item("browser-cache", &["Library/Caches/Google", "Library/Caches/Microsoft Edge"], All),
    item("codex-cache", &["Library/Caches/com.openai.codex"], All),
    item("user-caches", &["Library/Caches"], Contents),
];

impl Item {
    fn paths(&self, home: &Path) -> Vec<PathBuf> {
        self.paths.iter().map(|p| home.join(p)).collect()
    }

    /// What cleaning it removes, for its size. `simctl` keeps every simulator that Xcode can still use.
    fn removes(&self, home: &Path) -> Vec<PathBuf> {
        let paths = self.paths(home);
        if self.key != "simulators" || !paths[0].exists() {
            return paths;
        }
        let list = Command::new("/usr/bin/xcrun").args(["simctl", "list", "devices"]).stderr(std::process::Stdio::null()).output();
        let list = list.map_or(String::new(), |o| String::from_utf8_lossy(&o.stdout).into_owned());
        unavailable(&list).map(|id| paths[0].join(id)).collect()
    }

    /// The bash command that cleans this item. It is shown to the user and run as shown.
    fn command(&self, home: &Path) -> String {
        let glob = match self.clean {
            Tool(cmd) => return cmd.to_string(),
            All => "",
            Contents => "/*",
        };
        let paths: Vec<_> = self.paths(home).iter().map(|p| format!("'{}'{glob}", p.display().to_string().replace('\'', r"'\''"))).collect();
        format!("mbg rm {}{}", paths.join(" "), self.note)
    }
}

/// The IDs in the output of `simctl list devices` of simulators whose runtime is gone.
fn unavailable(list: &str) -> impl Iterator<Item = &str> {
    let id = |s: &&str| s.len() == 36 && s.bytes().all(|b| b.is_ascii_hexdigit() || b == b'-');
    list.lines().filter(|l| l.contains("(unavailable")).filter_map(move |l| l.split(['(', ')']).find(id))
}

/// Runs a clean command with this binary first on PATH, so that `mbg rm` is this one.
fn run(cmd: &str) -> bool {
    let mut path = std::env::current_exe().ok().and_then(|e| e.parent().map(|p| p.as_os_str().to_owned())).unwrap_or_default();
    path.push(":");
    path.push(std::env::var_os("PATH").unwrap_or_default());
    Command::new("/bin/bash").args(["-c", cmd]).env("PATH", path).status().is_ok_and(|s| s.success())
}

fn gb(kb: u64) -> String {
    format!("{:.1}G", kb as f64 / 1048576.0)
}

/// Sizes of `items` in KB, in the same order.
fn sizes(items: &[&Item], home: &Path) -> Vec<u64> {
    let kb = Mutex::new(vec![0; items.len()]);
    disk::measure(&items.iter().map(|i| i.removes(home)).collect::<Vec<_>>(), |i, n| kb.lock().unwrap()[i] = n);
    kb.into_inner().unwrap()
}

fn scan(home: &Path) {
    let items: Vec<_> = ITEMS.iter().collect();
    println!("{:<15} {:>8}  CLEANS-WITH", "KEY", "SIZE");
    for (i, kb) in items.iter().zip(sizes(&items, home)) {
        println!("{:<15} {:>8}  {}", i.key, gb(kb), i.command(home));
    }
    println!("\nDocker.raw is sparse: apparent size != real size. 'user-caches' includes go-build/yarn/brew/browser.");
}

fn clean(want: &str, home: &Path) -> Result<(), String> {
    let items: Vec<_> = ITEMS.iter().filter(|i| want == "all" || want == i.key).collect();
    if items.is_empty() {
        return Err(format!("unknown item: {want}"));
    }
    // the terminal, not stdin: a pipe must not be able to answer yes
    let tty = std::fs::File::open("/dev/tty").map_err(|e| format!("no terminal to ask on: {e}"))?;
    let mut answers = BufReader::new(tty).lines();
    let mut ok = true;
    for (i, kb) in items.iter().zip(sizes(&items, home)) {
        let cmd = i.command(home);
        print!("\n{} ({})\n  $ {cmd}\n  run? [y/N] ", i.key, gb(kb));
        let _ = std::io::stdout().flush();
        if matches!(answers.next(), Some(Ok(a)) if a == "y") {
            ok &= run(&cmd);
        }
    }
    println!();
    let _ = Command::new("df").arg("-h").arg(home).status();
    if ok { Ok(()) } else { Err("some items could not be cleaned completely".into()) }
}

fn list(rows: Vec<(u64, PathBuf)>) {
    for (kb, path) in rows {
        println!("{kb}\t{}", path.display());
    }
}

/// The 20 largest things directly inside a folder.
fn largest(dir: &Path) -> Vec<(u64, PathBuf)> {
    let inside = std::fs::read_dir(dir).map_or(Vec::new(), |d| d.flatten().map(|e| e.path()).collect());
    let mut rows = disk::sized(inside);
    rows.truncate(20);
    rows
}

/// Build folders of 10 MB or more that were not touched for `days`.
fn stale(root: &Path, days: u64, report: impl Fn(&Path, u64) + Sync) {
    disk::old_build_dirs(root, days, |path, kb| {
        if kb >= 10240 {
            report(path, kb);
        }
    });
}

/// Prints everything `tree` finds. Written out whenever something directly in `dir` is finished,
/// so the app can show it, and not for each of the many lines below that.
fn print_tree(dir: &Path) {
    let out = Mutex::new(BufWriter::new(std::io::stdout()));
    let types = disk::tree(dir, |path, e| {
        let mut out = out.lock().unwrap();
        let slash = if e.dir { "/" } else { "" };
        let _ = writeln!(out, "{}\t{}\t{}\t{}\t{}\t{}{slash}", e.kb, e.length_kb, e.files, e.folders, e.changed, path.display());
        if path.parent() == Some(dir) {
            let _ = out.flush();
        }
    });
    let mut out = out.into_inner().unwrap();
    for (ext, kb, files) in types.iter().filter(|t| t.1 >= disk::TREE_KB) {
        let _ = writeln!(out, "ext\t{kb}\t{files}\t{ext}");
    }
    let _ = out.flush();
}

fn main() {
    unsafe { libc::signal(libc::SIGPIPE, libc::SIG_DFL) }; // end quietly when piped into head
    let fail = |e: String| -> ! {
        eprintln!("mbg: {e}");
        exit(1)
    };
    let Some(home) = std::env::home_dir().filter(|h| h.is_absolute()) else { fail("HOME is not set".into()) };
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    let text: Vec<_> = args.iter().map(|a| a.to_string_lossy()).collect();
    let text: Vec<&str> = text.iter().map(|t| t.as_ref()).collect();
    let dir = |i: usize, default: PathBuf| args.get(i).filter(|a| !a.is_empty()).map_or(default, PathBuf::from);
    disk::stay_offline();
    match text[..] {
        [] | ["menu"] => tui::main_menu(&home),
        ["scan"] => scan(&home),
        ["clean", want] => clean(want, &home).unwrap_or_else(|e| fail(e)),
        ["items", ref key @ ..] if key.len() < 2 => {
            let items: Vec<_> = ITEMS.iter().filter(|i| key.is_empty() || key[0].is_empty() || key[0] == i.key).collect();
            let groups: Vec<_> = items.iter().map(|i| i.removes(&home)).collect();
            // each line is printed as soon as it is known, so the app can fill in one by one
            disk::measure(&groups, |i, kb| {
                let paths: Vec<_> = items[i].paths(&home).iter().map(|p| p.display().to_string()).collect();
                println!("{}\t{kb}\t{}\t{}", items[i].key, paths.join(";"), items[i].command(&home));
            });
        }
        ["top", ref a @ ..] if a.len() < 2 => list(largest(&dir(1, home.clone()))),
        ["tree", ref a @ ..] if a.len() < 2 => print_tree(&dir(1, home.clone())),
        ["old", ref a @ ..] if a.len() < 3 => match a.get(1).unwrap_or(&"30").parse() {
            Ok(days) => stale(&dir(1, home.join("udd")), days, |path, kb| println!("{kb}\t{}", path.display())),
            Err(_) => fail(format!("not a number of days: {}", a[1])),
        },
        ["procs"] => activity::procs(None),
        ["procs", secs] => match secs.parse() {
            Ok(secs @ 1..) => activity::procs(Some(secs)),
            _ => fail(format!("not a number of seconds: {secs}")),
        },
        ["stack"] => activity::stack(&home.to_string_lossy()),
        ["sys"] => println!("{}", activity::sys().unwrap_or_else(|| fail("could not read the system load".into()))),
        ["stop", kind, what] => activity::stop(kind, what).unwrap_or_else(|e| fail(e)),
        ["rm", _, ..] => {
            let failed = disk::remove(&args[1..].iter().map(PathBuf::from).collect::<Vec<_>>(), &home);
            for f in failed.iter().take(10) {
                eprintln!("mbg rm: {f}");
            }
            if failed.len() > 10 {
                eprintln!("mbg rm: and {} more", failed.len() - 10);
            }
            exit(!failed.is_empty() as i32)
        }
        _ => {
            eprintln!("{USAGE}");
            exit(1)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_simulators_without_a_runtime() {
        let list = "== Devices ==
-- iOS 26.5 --
    iPad Pro (11-inch) (56AA53CC-8EF3-4DD8-BE8B-FA1F1858827C) (Shutdown)
-- Unavailable: com.apple.CoreSimulator.SimRuntime.iOS-16-4 --
    iPad Pro (11-inch) (BF258DD3-B16C-40E5-887A-32A751765C7A) (Shutdown) (unavailable, runtime profile not found)
";
        assert_eq!(unavailable(list).collect::<Vec<_>>(), ["BF258DD3-B16C-40E5-887A-32A751765C7A"]);
    }
}
