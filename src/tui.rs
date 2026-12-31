//! The interactive menu: arrow-key lists drawn with plain escape codes.
use crate::{disk, largest, run, stale, ITEMS};
use std::collections::HashMap;
use std::io::{stdin, stdout, Read, Write};
use std::mem::zeroed;
use std::path::{Path, PathBuf};
use std::process::{exit, Command};
use std::sync::Mutex;

const B: &str = "\x1b[1m";
const D: &str = "\x1b[2m";
const R: &str = "\x1b[0m";
const RED: &str = "\x1b[31m";
const GRN: &str = "\x1b[32m";
const YEL: &str = "\x1b[33m";
const BLU: &str = "\x1b[34m";
const CYN: &str = "\x1b[36m";
const CLS: &str = "\x1b[H\x1b[J";

fn say(s: &str) {
    let mut o = stdout();
    let _ = o.write_all(s.as_bytes());
    let _ = o.flush();
}

/// Asks on the current line. End of input counts as an empty answer.
fn ask(question: &str) -> String {
    say(question);
    let mut line = String::new();
    let _ = stdin().read_line(&mut line);
    line.trim_end_matches('\n').to_string()
}

/// Key-by-key input without echo while it lives; the terminal gets its old settings and cursor back after.
struct Raw(Option<libc::termios>);

impl Raw {
    fn new() -> Raw {
        let mut old: libc::termios = unsafe { zeroed() };
        if unsafe { libc::tcgetattr(0, &mut old) } != 0 {
            return Raw(None);
        }
        let mut raw = old;
        raw.c_lflag &= !(libc::ICANON | libc::ECHO | libc::ISIG); // Ctrl-C arrives as a key, so the cursor comes back
        raw.c_cc[libc::VMIN] = 1;
        raw.c_cc[libc::VTIME] = 0;
        unsafe { libc::tcsetattr(0, libc::TCSADRAIN, &raw) };
        say("\x1b[?25l");
        Raw(Some(old))
    }
}

impl Drop for Raw {
    fn drop(&mut self) {
        if let Some(old) = self.0 {
            unsafe { libc::tcsetattr(0, libc::TCSADRAIN, &old) };
            say("\x1b[?25h");
        }
    }
}

enum Key {
    Up,
    Down,
    Right,
    Enter,
    Space,
    All,
    Back,
    Quit,
    Interrupt,
    Other,
}

fn key() -> Key {
    let mut b = [0u8];
    let mut next = || stdin().read(&mut b).ok().filter(|n| *n == 1).map(|_| b[0]);
    match next() {
        None => Key::Quit, // the terminal is gone
        Some(3) => Key::Interrupt,
        Some(b'k') => Key::Up,
        Some(b'j') => Key::Down,
        Some(b'\n' | b'\r') => Key::Enter,
        Some(b' ') => Key::Space,
        Some(b'a') => Key::All,
        Some(b'b') => Key::Back,
        Some(b'q') => Key::Quit,
        Some(0x1b) => match (next(), next()) { // arrows arrive as ESC [ A..D
            (_, Some(b'A')) => Key::Up,
            (_, Some(b'B')) => Key::Down,
            (_, Some(b'C')) => Key::Right,
            (_, Some(b'D')) => Key::Back,
            _ => Key::Other,
        },
        _ => Key::Other,
    }
}

fn terminal_rows() -> usize {
    let mut w: libc::winsize = unsafe { zeroed() };
    unsafe { libc::ioctl(1, libc::TIOCGWINSZ, &mut w) };
    if w.ws_row == 0 { 24 } else { w.ws_row as usize }
}

enum Pick {
    Chosen(Vec<usize>),
    Back,
    Quit,
}

/// Arrow-key list. With `multi`, space ticks rows and enter takes the ticked ones, or the current one if none are.
fn pick(header: &str, multi: bool, items: &[String]) -> Pick {
    let raw = Raw::new();
    let mut on = vec![false; items.len()];
    let (mut cur, mut top) = (0usize, 0);
    loop {
        let rows = terminal_rows().saturating_sub(header.lines().count() + 4).max(3);
        top = top.min(cur).max((cur + 1).saturating_sub(rows));
        let end = items.len().min(top + rows);
        let mut s = format!("{CLS}{header}\n\n");
        for i in top..end {
            let arrow = if i == cur { format!(" {B}{CYN}>{R} ") } else { "   ".into() };
            let tick = match (multi, on[i]) {
                (false, _) => String::new(),
                (true, true) => format!("{GRN}[x]{R} "),
                (true, false) => "[ ] ".into(),
            };
            s += &format!("{arrow}{tick}{}\n", items[i]);
        }
        if items.len() > rows {
            s += &format!("{D}   {}-{end} of {}{R}\n", top + 1, items.len());
        }
        s += &match multi {
            true => format!("\n{D}↑/↓ move  space select  a all  enter run  b back  q menu{R}"),
            false => format!("\n{D}↑/↓ move  enter open  b back  q quit{R}"),
        };
        say(&s);
        match key() {
            Key::Up => cur = cur.saturating_sub(1),
            Key::Down => cur = (cur + 1).min(items.len() - 1),
            Key::Space if multi => on[cur] = !on[cur],
            Key::All if multi => on.fill(true),
            Key::Right if multi => {} // the right arrow never runs a clean
            Key::Enter | Key::Right => {
                let ticked: Vec<_> = (0..items.len()).filter(|i| on[*i]).collect();
                return Pick::Chosen(if ticked.is_empty() { vec![cur] } else { ticked });
            }
            Key::Back => return Pick::Back,
            Key::Quit => return Pick::Quit,
            Key::Interrupt => {
                drop(raw);
                exit(130)
            }
            _ => {}
        }
    }
}

fn human(kb: u64) -> String {
    if kb >= 1 << 20 { crate::gb(kb) } else { format!("{:.0}M", kb as f64 / 1024.0) }
}

pub fn main_menu(home: &Path) {
    let choices = ["clean your mac system files", "show largest folders in home", "clean stale node_modules / build dirs", "quit"].map(String::from);
    loop {
        let mut header = format!(
            r"{D}welcome to{R}
{B}{BLU} __  __  ____   ____ 
|  \/  || __ ) / ___|
| |\/| ||  _ \| |  _ 
| |  | || |_) | |_| |
|_|  |_||____/ \____|{R}  {B}Mac Bin Gone{R}"
        );
        let logs = disk::sized(vec![home.join("Library/Logs/OneDrive")])[0].0;
        if logs > 1 << 20 {
            header += &format!("\n{RED}{B}warning:{R}{RED} OneDrive logs = {}, still growing? quit OneDrive then clean item onedrive-logs{R}", human(logs));
        }
        match pick(&header, false, &choices) {
            Pick::Chosen(c) if c[0] == 0 => clean_menu(home),
            Pick::Chosen(c) if c[0] == 1 => browse_home(home),
            Pick::Chosen(c) if c[0] == 2 => stale_menu(home),
            _ => return,
        }
    }
}

fn clean_menu(home: &Path) {
    let items: Vec<_> = ITEMS.iter().collect();
    loop {
        say(&format!("{CLS}scanning sizes..."));
        let kb = crate::sizes(&items, home);
        let max = kb.iter().max().and_then(|m| kb.iter().position(|k| k == m));
        let rows: Vec<_> = items
            .iter()
            .zip(&kb)
            .enumerate()
            .map(|(n, (i, kb))| match kb {
                _ if Some(n) == max => format!("{B}{YEL}{:<15} {:>8}  <- largest{R}", i.key, human(*kb)),
                0..102400 => format!("{D}{:<15} {:>8}{R}", i.key, human(*kb)),
                _ => format!("{CYN}{:<15}{R} {:>8}", i.key, human(*kb)),
            })
            .collect();
        let df = Command::new("df").arg("-h").arg(home).output().map_or(String::new(), |o| String::from_utf8_lossy(&o.stdout).into_owned());
        let df: Vec<_> = df.lines().nth(1).unwrap_or("").split_whitespace().collect();
        let header = if df.len() > 4 { format!("{B}disk:{R} {} used / {} ({})", df[2], df[1], df[4]) } else { "disk".into() };
        let Pick::Chosen(chosen) = pick(&header, true, &rows) else { return };
        say(CLS);
        for i in chosen {
            let cmd = items[i].command(home);
            if ask(&format!("\n{B}{}{R}: {D}{cmd}{R}\n  jalankan? [y/N] ", items[i].key)) == "y" {
                say(&if run(&cmd) { format!("{GRN}done{R}\n") } else { format!("{RED}failed{R}\n") });
            }
        }
        ask("\n[enter] utk lanjut ");
    }
}

type Rows = Vec<(u64, PathBuf)>;

fn sort(rows: &mut Rows) {
    rows.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
}

/// Measures the home folder once, then lets the user walk through it.
fn browse_home(home: &Path) {
    say(&format!("{CLS}{B}largest in {}{R} (scanning...)\n\n", home.display()));
    let folders = Mutex::new(HashMap::<PathBuf, Rows>::new());
    disk::tree(home, |path, disk::Entry { kb, .. }| {
        let parent = path.parent().unwrap_or(home);
        folders.lock().unwrap().entry(parent.to_path_buf()).or_default().push((kb, path.to_path_buf()));
        if parent == home {
            say(&format!("\r\x1b[K{D}{:>8}  {}{R}", human(kb), path.file_name().unwrap_or_default().to_string_lossy()));
        }
    });
    let mut folders = folders.into_inner().unwrap();
    folders.values_mut().for_each(sort);
    browse(home, None, &folders);
}

/// Drill-down: enter opens a folder, b goes up, q returns to the main menu (false).
fn browse(dir: &Path, total: Option<u64>, folders: &HashMap<PathBuf, Rows>) -> bool {
    let mut header = format!("{B}largest in {}{R}", dir.display());
    // a folder without a single big thing in it is not in the list; it is small enough to read now
    let mut found = folders.get(dir).cloned().unwrap_or_else(|| largest(dir));
    let total = total.unwrap_or(found.iter().map(|f| f.0).sum());
    found.truncate(20);
    let rest = total.saturating_sub(found.iter().map(|f| f.0).sum());
    if rest >= disk::TREE_KB {
        header += &format!("\n{D}everything else here: {}{R}", human(rest));
    }
    if found.is_empty() {
        ask("\n\nempty\n[enter] ");
        return true;
    }
    let mut rows: Vec<_> = found.iter().map(|(kb, p)| format!("{:>8}  {}", human(*kb), p.file_name().unwrap_or_default().to_string_lossy())).collect();
    rows[0] = format!("{B}{YEL}{}{R}", rows[0]);
    loop {
        match pick(&header, false, &rows) {
            Pick::Chosen(c) => {
                let (kb, path) = &found[c[0]];
                if path.is_dir() && !browse(path, Some(*kb), folders) {
                    return false;
                }
            }
            Pick::Back => return true,
            Pick::Quit => return false,
        }
    }
}

// ponytail: staleness is the folder's own mtime (last install or build), not project activity
fn stale_menu(home: &Path) {
    say(CLS);
    let root = match ask(&format!("project root [{}/udd]: ", home.display())) {
        r if r.is_empty() => home.join("udd"),
        r => PathBuf::from(r),
    };
    let header = format!("{B}build dirs untouched >30 days under {}{R}", root.display());
    say(&format!("{CLS}{header} (scanning...)"));
    let found = Mutex::new(Vec::new());
    stale(&root, 30, |path, kb| found.lock().unwrap().push((kb, path.to_path_buf())));
    let mut found: Rows = found.into_inner().unwrap();
    sort(&mut found);
    if found.is_empty() {
        ask("\n\nnothing stale\n[enter] ");
        return;
    }
    let rows: Vec<_> = found.iter().map(|(kb, p)| format!("{:>8}  {}", human(*kb), p.strip_prefix(&root).unwrap_or(p).display())).collect();
    let Pick::Chosen(chosen) = pick(&header, true, &rows) else { return };
    say(CLS);
    for i in chosen {
        let path = &found[i].1;
        if ask(&format!("rm -rf {} ? [y/N] ", path.display())) == "y" {
            let failed = disk::remove(std::slice::from_ref(path), home);
            say(&match failed.first() {
                None => format!("{GRN}done{R}\n"),
                Some(why) => format!("{RED}failed{R} {why}\n"),
            });
        }
    }
    ask("\n[enter] utk kembali ");
}
