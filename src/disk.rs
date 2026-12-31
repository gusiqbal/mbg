//! Measuring, searching and deleting folder trees, one directory per task over all cores.
use libc::{c_char, c_int};
use std::cell::RefCell;
use std::collections::{BTreeSet, HashMap, HashSet};
use std::ffi::{CStr, CString, OsStr};
use std::io::{Error, Result};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicI64, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, SystemTime};

/// Measured on 12 cores: for the junk folders and for deleting, more threads than this finish no sooner
/// and only burn CPU inside the kernel.
const MAX_THREADS: usize = 6;
/// The whole home folder is too big to stay in memory, so its threads mostly wait for the disk.
const TREE_THREADS: usize = 16;

/// Runs `work` on every task, and on every task that work adds, until none are left.
fn pool<T: Send>(threads: usize, seed: Vec<T>, work: impl Fn(T, &mut Vec<T>) + Sync) {
    let state = Mutex::new((seed, 0usize)); // waiting tasks, workers busy with one
    let wake = Condvar::new();
    let worker = || {
        let mut found = Vec::new();
        let mut s = state.lock().unwrap();
        loop {
            if let Some(task) = s.0.pop() {
                s.1 += 1;
                drop(s);
                work(task, &mut found);
                s = state.lock().unwrap();
                s.1 -= 1;
                for _ in 1..found.len().min(threads) {
                    wake.notify_one(); // this worker takes one of them itself
                }
                s.0.append(&mut found);
            } else if s.1 == 0 {
                wake.notify_all();
                return;
            } else {
                s = wake.wait(s).unwrap();
            }
        }
    };
    std::thread::scope(|scope| {
        for _ in 0..threads {
            scope.spawn(worker);
        }
    });
}

// from sys/attr.h and sys/vnode.h; libc does not have them
const ATTR_CMN_ERROR: u32 = 0x2000_0000;
const VDIR: u32 = 2;

struct Attr {
    dir: bool,
    ino: u64,
    mtime: i64,
    links: u32,
    bytes: u64,  // on disk
    length: u64, // as the file says: more for a sparse or online-only file
}

fn cpath(path: &Path) -> Result<CString> {
    Ok(CString::new(path.as_os_str().as_bytes())?)
}

/// Opens a directory, never through a symlink, and returns its device and mode with it.
fn open_dir(path: &Path) -> Result<(OwnedFd, libc::stat)> {
    let flags = libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC;
    let fd = unsafe { libc::open(cpath(path)?.as_ptr(), flags) };
    if fd < 0 {
        return Err(Error::last_os_error());
    }
    let fd = unsafe { OwnedFd::from_raw_fd(fd) };
    let mut st: libc::stat = unsafe { std::mem::zeroed() };
    match unsafe { libc::fstat(fd.as_raw_fd(), &mut st) } {
        0 => Ok((fd, st)),
        _ => Err(Error::last_os_error()),
    }
}

thread_local!(static BUF: RefCell<Vec<u64>> = RefCell::new(vec![0; 16 << 10])); // 128 KB

/// Calls `f` for every entry of a directory. getattrlistbulk returns names and sizes many at a time,
/// where du asks for each file on its own.
fn each(fd: &OwnedFd, mut f: impl FnMut(&CStr, Attr)) -> Result<()> {
    let mut want: libc::attrlist = unsafe { std::mem::zeroed() };
    want.bitmapcount = libc::ATTR_BIT_MAP_COUNT;
    want.commonattr = libc::ATTR_CMN_RETURNED_ATTRS
        | libc::ATTR_CMN_NAME
        | ATTR_CMN_ERROR
        | libc::ATTR_CMN_OBJTYPE
        | libc::ATTR_CMN_MODTIME
        | libc::ATTR_CMN_FILEID;
    want.fileattr = libc::ATTR_FILE_LINKCOUNT | libc::ATTR_FILE_ALLOCSIZE | libc::ATTR_FILE_DATALENGTH;
    BUF.with_borrow_mut(|buf| loop {
        let n = unsafe {
            libc::getattrlistbulk(fd.as_raw_fd(), ptr::addr_of_mut!(want).cast(), buf.as_mut_ptr().cast(), buf.len() * 8, 0)
        };
        if n < 0 {
            return Err(Error::last_os_error());
        }
        if n == 0 {
            return Ok(());
        }
        let mut entry = buf.as_ptr().cast::<u8>();
        for _ in 0..n {
            // SAFETY: the kernel wrote n records, each starting with its own length; the returned-attributes
            // mask says which fields follow, always in this order and only 4-byte aligned.
            unsafe {
                let mut at = entry;
                let len = take::<u32>(&mut at) as usize;
                let got = take::<libc::attribute_set_t>(&mut at);
                let failed = got.commonattr & ATTR_CMN_ERROR != 0 && take::<u32>(&mut at) != 0;
                let name_ref = at;
                let name = take::<libc::attrreference_t>(&mut at);
                let name = CStr::from_ptr(name_ref.offset(name.attr_dataoffset as isize).cast::<c_char>());
                let mut a = Attr { dir: false, ino: 0, mtime: 0, links: 1, bytes: 0, length: 0 };
                if got.commonattr & libc::ATTR_CMN_OBJTYPE != 0 {
                    a.dir = take::<u32>(&mut at) == VDIR;
                }
                if got.commonattr & libc::ATTR_CMN_MODTIME != 0 {
                    a.mtime = take::<libc::timespec>(&mut at).tv_sec;
                }
                if got.commonattr & libc::ATTR_CMN_FILEID != 0 {
                    a.ino = take::<u64>(&mut at);
                }
                if got.fileattr & libc::ATTR_FILE_LINKCOUNT != 0 {
                    a.links = take::<u32>(&mut at);
                }
                if got.fileattr & libc::ATTR_FILE_ALLOCSIZE != 0 {
                    a.bytes = take::<libc::off_t>(&mut at) as u64;
                }
                if got.fileattr & libc::ATTR_FILE_DATALENGTH != 0 {
                    a.length = take::<libc::off_t>(&mut at) as u64;
                }
                if !failed {
                    f(name, a);
                }
                entry = entry.add(len);
            }
        }
    })
}

unsafe fn take<T>(at: &mut *const u8) -> T {
    let v = at.cast::<T>().read_unaligned();
    *at = at.add(size_of::<T>());
    v
}

fn child(dir: &Path, name: &CStr) -> PathBuf {
    dir.join(OsStr::from_bytes(name.to_bytes()))
}

/// Adds up each group of paths the way `du -xsk` does (allocated size, one volume, hard links once)
/// and calls `done(group, kb)` as soon as that group is complete. A folder that is in several groups,
/// or inside another group's folder, is read only once.
pub fn measure(groups: &[Vec<PathBuf>], done: impl Fn(usize, u64) + Sync) {
    #[derive(Default)]
    struct Root {
        bytes: AtomicU64, // without the roots inside it
        left: AtomicUsize,
        linked: Mutex<HashSet<u64>>,
        groups: Vec<usize>,
    }
    struct Task {
        path: PathBuf,
        dev: Option<c_int>, // None for a root
        root: usize,
    }
    let paths: Vec<&PathBuf> = groups.iter().flatten().collect::<BTreeSet<_>>().into_iter().collect();
    // sorted by component, so the roots inside a root follow it directly; a file is counted by the folder it is in
    let nested: Vec<Vec<usize>> = (0..paths.len())
        .map(|r| (r + 1..paths.len()).take_while(|i| paths[*i].starts_with(paths[r])).filter(|i| paths[*i].is_dir()).collect())
        .collect();
    let mut roots: Vec<Root> = paths.iter().map(|_| Root { left: AtomicUsize::new(1), ..Root::default() }).collect();
    let mut needs = Vec::new(); // per group: how many of its roots are not read yet, and which they are
    for (g, group) in groups.iter().enumerate() {
        let own = group.iter().filter_map(|p| paths.binary_search(&p).ok());
        let all: BTreeSet<usize> = own.flat_map(|r| std::iter::once(r).chain(nested[r].iter().copied())).collect();
        all.iter().for_each(|r| roots[*r].groups.push(g));
        if all.is_empty() {
            done(g, 0);
        }
        needs.push((AtomicUsize::new(all.len()), all));
    }
    let seed = paths.iter().enumerate().map(|(root, p)| Task { path: p.to_path_buf(), dev: None, root }).collect();
    pool(MAX_THREADS, seed, |t, found| {
        let root = &roots[t.root];
        let mut bytes = 0;
        match open_dir(&t.path) {
            Ok((fd, st)) if t.dev.is_none_or(|d| d == st.st_dev) => {
                // a folder that cannot be read counts as empty, as with du 2>/dev/null
                let _ = each(&fd, |name, a| {
                    if a.dir {
                        let path = child(&t.path, name);
                        if !nested[t.root].iter().any(|r| *paths[*r] == path) {
                            found.push(Task { path, dev: Some(st.st_dev), root: t.root });
                        }
                    } else if a.links < 2 || root.linked.lock().unwrap().insert(a.ino) {
                        bytes += a.bytes;
                    }
                });
            }
            Err(_) if t.dev.is_none() => bytes = t.path.symlink_metadata().map_or(0, |m| if m.is_dir() { 0 } else { m.blocks() * 512 }),
            _ => {}
        }
        root.bytes.fetch_add(bytes, SeqCst);
        root.left.fetch_add(found.len(), SeqCst);
        if root.left.fetch_sub(1, SeqCst) == 1 {
            for g in &root.groups {
                let (left, all) = &needs[*g];
                if left.fetch_sub(1, SeqCst) == 1 {
                    done(*g, all.iter().map(|r| roots[*r].bytes.load(SeqCst)).sum::<u64>().div_ceil(1024));
                }
            }
        }
    });
}

/// Sizes of the given paths in KB, biggest first.
pub fn sized(paths: Vec<PathBuf>) -> Vec<(u64, PathBuf)> {
    let groups: Vec<_> = paths.into_iter().map(|p| vec![p]).collect();
    let out = Mutex::new(Vec::new());
    measure(&groups, |i, kb| out.lock().unwrap().push((kb, groups[i][0].clone())));
    let mut out = out.into_inner().unwrap();
    out.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
    out
}

const BUILD_DIRS: [&str; 5] = ["node_modules", ".next", "dist", "build", "target"];

/// What a file, or a folder with everything in it, adds up to.
#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct Entry {
    pub dir: bool,
    pub kb: u64,
    pub length_kb: u64,
    pub files: u64,
    pub folders: u64, // inside it
    pub changed: i64, // when the newest file in it was last changed, in seconds since 1970
}

/// A file name's extension in lower case, padded with zeros; all zeros if it has none.
type Ext = [u8; 10];
type Types = Mutex<HashMap<Ext, (u64, u64)>>; // bytes on disk, files

/// Something like "backup.20261231" or "lib.so.1" has a number at the end and not a type.
fn extension(name: &[u8]) -> Ext {
    let mut ext = Ext::default();
    if let Some(dot) = name.iter().rposition(|c| *c == b'.').filter(|d| *d > 0) {
        let end = &name[dot + 1..];
        if end.len() <= ext.len() && end.iter().all(u8::is_ascii_alphanumeric) && end.iter().any(u8::is_ascii_alphabetic) {
            ext[..end.len()].copy_from_slice(end);
            ext.make_ascii_lowercase();
        }
    }
    ext
}

/// A folder being added up. Its totals go to the folder it is in once everything inside is read.
struct Sum {
    path: PathBuf,
    parent: Option<Arc<Sum>>,
    dev: c_int,
    bytes: AtomicU64,
    length: AtomicU64,
    files: AtomicU64,
    folders: AtomicU64,
    changed: AtomicI64,
    left: AtomicUsize, // itself and its sub-folders that are not finished
    linked: Arc<Mutex<HashSet<u64>>>,
}

impl Sum {
    fn new(path: PathBuf, dev: c_int, parent: Option<Arc<Sum>>) -> Arc<Sum> {
        let linked = parent.as_ref().map_or_else(Arc::default, |p| p.linked.clone());
        let (left, changed) = (AtomicUsize::new(1), AtomicI64::new(0));
        let [bytes, length, files, folders] = [0; 4].map(AtomicU64::new);
        Arc::new(Sum { path, parent, dev, bytes, length, files, folders, changed, left, linked })
    }

    fn add(&self, bytes: u64, length: u64, files: u64, folders: u64, changed: i64) {
        self.bytes.fetch_add(bytes, SeqCst);
        self.length.fetch_add(length, SeqCst);
        self.files.fetch_add(files, SeqCst);
        self.folders.fetch_add(folders, SeqCst);
        self.changed.fetch_max(changed, SeqCst);
    }

    /// Reads one folder and hands its sub-folders to `more`. Calls `report` for the outermost folder,
    /// and for files and folders inside it from `inner` KB up, contents before their folder.
    fn read(self: Arc<Sum>, inner: u64, types: Option<&Types>, mut more: impl FnMut(Arc<Sum>), report: &impl Fn(&Path, Entry)) {
        if let Some((fd, _)) = open_dir(&self.path).ok().filter(|(_, st)| st.st_dev == self.dev) {
            let (mut bytes, mut length, mut files, mut folders, mut changed) = (0, 0, 0, 0, 0);
            let mut seen: Vec<(Ext, u64, u64)> = Vec::new(); // a folder holds few types, so a list beats a map
            let _ = each(&fd, |name, a| {
                if a.dir {
                    self.left.fetch_add(1, SeqCst);
                    folders += 1;
                    more(Sum::new(child(&self.path, name), self.dev, Some(self.clone())));
                    return;
                }
                let first = a.links < 2 || self.linked.lock().unwrap().insert(a.ino);
                let (on_disk, len) = if first { (a.bytes, a.length) } else { (0, 0) };
                bytes += on_disk;
                length += len;
                files += 1;
                changed = changed.max(a.mtime);
                if types.is_some() {
                    let ext = extension(name.to_bytes());
                    match seen.iter_mut().find(|t| t.0 == ext) {
                        Some(t) => (t.1, t.2) = (t.1 + on_disk, t.2 + 1),
                        None => seen.push((ext, on_disk, 1)),
                    }
                }
                let kb = on_disk.div_ceil(1024);
                if kb >= inner {
                    report(&child(&self.path, name), Entry { dir: false, kb, length_kb: len.div_ceil(1024), files: 1, folders: 0, changed: a.mtime });
                }
            });
            self.add(bytes, length, files, folders, changed);
            if let Some(types) = types.filter(|_| !seen.is_empty()) {
                let mut types = types.lock().unwrap();
                for (ext, bytes, files) in seen {
                    let t = types.entry(ext).or_default();
                    *t = (t.0 + bytes, t.1 + files);
                }
            }
        }
        let mut node = self;
        while node.left.fetch_sub(1, SeqCst) == 1 {
            let [bytes, length, files, folders] = [&node.bytes, &node.length, &node.files, &node.folders].map(|n| n.load(SeqCst));
            let (kb, changed) = (bytes.div_ceil(1024), node.changed.load(SeqCst));
            if node.parent.is_none() || kb >= inner {
                report(&node.path, Entry { dir: true, kb, length_kb: length.div_ceil(1024), files, folders, changed });
            }
            let Some(parent) = &node.parent else { break };
            parent.add(bytes, length, files, folders, changed);
            node = parent.clone();
        }
    }
}

/// Smaller things inside the folders that `tree` measures are not listed, only counted.
pub const TREE_KB: u64 = 1024;

/// Measures everything directly in `dir`, and reports what is inside it at any depth from TREE_KB up.
/// A folder is reported when it is finished, after everything in it. Returns what each type of file
/// adds up to: extension, KB, files, biggest first.
pub fn tree(dir: &Path, report: impl Fn(&Path, Entry) + Sync) -> Vec<(String, u64, u64)> {
    let types = Types::default();
    let mut seed = Vec::new();
    for entry in std::fs::read_dir(dir).into_iter().flatten().flatten() {
        match entry.metadata() {
            Ok(m) if m.is_dir() => seed.push(Sum::new(entry.path(), m.dev() as c_int, None)),
            Ok(m) => {
                let bytes = m.blocks() * 512;
                let mut types = types.lock().unwrap();
                let t = types.entry(extension(entry.file_name().as_bytes())).or_default();
                *t = (t.0 + bytes, t.1 + 1);
                report(&entry.path(), Entry { dir: false, kb: bytes.div_ceil(1024), length_kb: m.len().div_ceil(1024), files: 1, folders: 0, changed: m.mtime() });
            }
            Err(_) => {}
        }
    }
    pool(TREE_THREADS, seed, |sum, found| sum.read(TREE_KB, Some(&types), |s| found.push(s), &report));
    let name = |ext: Ext| String::from_utf8_lossy(&ext).trim_end_matches('\0').to_string();
    let mut types: Vec<_> = types.into_inner().unwrap().into_iter().map(|(ext, (bytes, files))| (name(ext), bytes.div_ceil(1024), files)).collect();
    types.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
    types
}

/// Finds build folders under `root` that were last changed more than `days` ago and reports each with
/// its size as soon as it is measured. Never looks for more inside a build folder.
pub fn old_build_dirs(root: &Path, days: u64, report: impl Fn(&Path, u64) + Sync) {
    enum Task {
        Look(PathBuf),
        Measure(Arc<Sum>),
    }
    let limit = SystemTime::now() - Duration::from_secs(days * 86400);
    let limit = limit.duration_since(SystemTime::UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64);
    pool(MAX_THREADS, vec![Task::Look(root.to_path_buf())], |task, found| {
        let dir = match task {
            Task::Measure(sum) => return sum.read(u64::MAX, None, |s| found.push(Task::Measure(s)), &|path: &Path, e: Entry| report(path, e.kb)),
            Task::Look(dir) => dir,
        };
        let Ok((fd, st)) = open_dir(&dir) else { return };
        let _ = each(&fd, |name, a| {
            if !a.dir {
            } else if !BUILD_DIRS.iter().any(|b| b.as_bytes() == name.to_bytes()) {
                found.push(Task::Look(child(&dir, name)));
            } else if a.mtime < limit {
                found.push(Task::Measure(Sum::new(child(&dir, name), st.st_dev, None)));
            }
        });
    });
}

/// Whether `path` is the home folder or a folder it is in. Compared by inode, so any spelling counts.
fn holds_home(path: &Path, home: &Path) -> bool {
    let id = |p: &Path| p.metadata().ok().map(|m| (m.dev(), m.ino()));
    let own = id(path);
    own.is_some() && home.ancestors().any(|a| id(a) == own)
}

/// Deletes files and folders for good, like `rm -rf`, but stays on the volume each path is on.
/// Returns what could not be deleted; a path that does not exist is not a failure.
pub fn remove(paths: &[PathBuf], home: &Path) -> Vec<String> {
    struct Node {
        path: PathBuf,
        parent: Option<Arc<Node>>,
        dev: c_int,
        left: AtomicUsize, // itself and its sub-folders that are still there
    }
    let failed = Mutex::new(Vec::new());
    let not_empty = Mutex::new(Vec::new());
    let fail = |path: &Path, e: Error| match e.raw_os_error() {
        Some(libc::ENOENT) => {}
        Some(libc::ENOTEMPTY) => not_empty.lock().unwrap().push(format!("{}: {e}", path.display())),
        _ => failed.lock().unwrap().push(format!("{}: {e}", path.display())),
    };
    let mut seed = Vec::new();
    for path in paths {
        match path.symlink_metadata() {
            Ok(m) if m.is_dir() && holds_home(path, home) => fail(path, Error::other("refusing to delete the home folder or a folder it is in")),
            Ok(m) if m.is_dir() => seed.push(Arc::new(Node { path: path.clone(), parent: None, dev: m.dev() as c_int, left: AtomicUsize::new(1) })),
            Ok(_) => std::fs::remove_file(path).unwrap_or_else(|e| fail(path, e)),
            Err(e) => fail(path, e),
        }
    }
    pool(MAX_THREADS, seed, |node: Arc<Node>, found| {
        let empty = || -> Result<()> {
            let (fd, st) = open_dir(&node.path)?;
            if st.st_dev != node.dev {
                return Err(Error::other("on another volume, left alone"));
            }
            if st.st_mode & 0o700 != 0o700 {
                unsafe { libc::fchmod(fd.as_raw_fd(), 0o700) }; // Go's module cache is read-only
            }
            let mut files = Vec::new(); // unlinked after listing: deleting while reading can skip entries
            each(&fd, |name, a| {
                if a.dir {
                    found.push(Arc::new(Node { path: child(&node.path, name), parent: Some(node.clone()), dev: node.dev, left: AtomicUsize::new(1) }));
                } else {
                    files.push(name.to_owned());
                }
            })?;
            for name in files {
                if unsafe { libc::unlinkat(fd.as_raw_fd(), name.as_ptr(), 0) } != 0 {
                    fail(&child(&node.path, &name), Error::last_os_error());
                }
            }
            Ok(())
        };
        let read = { empty }();
        node.left.fetch_add(found.len(), SeqCst);
        if let Err(e) = read {
            fail(&node.path, e);
        }
        let mut done = Some(node);
        while let Some(n) = done.take_if(|n| n.left.fetch_sub(1, SeqCst) == 1) {
            std::fs::remove_dir(&n.path).unwrap_or_else(|e| fail(&n.path, e));
            done = n.parent.clone();
        }
    });
    let failed = failed.into_inner().unwrap();
    // a folder is also "not empty" because something inside it failed; that something is the useful message
    if failed.is_empty() { not_empty.into_inner().unwrap() } else { failed }
}

/// Stops this process from making OneDrive and iCloud download online-only folders just to measure them.
pub fn stay_offline() {
    extern "C" {
        fn setiopolicy_np(kind: c_int, scope: c_int, policy: c_int) -> c_int;
    }
    const MATERIALIZE_DATALESS_FILES: c_int = 3;
    const PROCESS: c_int = 0;
    const OFF: c_int = 1;
    unsafe { setiopolicy_np(MATERIALIZE_DATALESS_FILES, PROCESS, OFF) };
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::{symlink, PermissionsExt};
    use std::process::Command;

    /// A throwaway folder; the name keeps tests that run at the same time apart.
    struct Temp(PathBuf);
    impl Temp {
        fn new(name: &str) -> Temp {
            let t = Temp(std::env::temp_dir().join(format!("mbg-{name}-{}", std::process::id())));
            fs::create_dir_all(&t.0).unwrap();
            t
        }
        fn file(&self, rel: &str, bytes: usize) -> PathBuf {
            let p = self.0.join(rel);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(&p, vec![1; bytes]).unwrap();
            p
        }
    }
    impl Drop for Temp {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn du(paths: &[&Path]) -> u64 {
        let o = Command::new("du").arg("-xsk").args(paths).output().unwrap();
        String::from_utf8(o.stdout).unwrap().lines().map(|l| l.split('\t').next().unwrap().parse::<u64>().unwrap()).sum()
    }

    #[test]
    fn measures_like_du_and_reports_each_group_once() {
        let t = Temp::new("measure");
        for i in 0..3000 {
            t.file(&format!("a/{}/{}/file-with-a-longer-name-{i}", i % 7, i % 50), i * 9);
        }
        t.file("a/in/x", 70_000);
        t.file("a/in/deep/y", 50_000);
        fs::hard_link(t.0.join("a/in/x"), t.0.join("a/in/x2")).unwrap();
        symlink("/usr", t.0.join("a/link")).unwrap();
        let p = |r: &str| t.0.join(r);
        let groups = [vec![p("a")], vec![p("a/in")], vec![p("a/in")], vec![p("a/in/deep"), p("a/3")], vec![p("none")], vec![p("a/in/x")]];
        let got = Mutex::new(vec![Vec::new(); groups.len()]);
        measure(&groups, |i, kb| got.lock().unwrap()[i].push(kb));
        let want: Vec<_> = groups.iter().map(|g| if g[0].exists() { du(&g.iter().map(|p| p.as_path()).collect::<Vec<_>>()) } else { 0 }).collect();
        assert_eq!(got.into_inner().unwrap(), want.iter().map(|k| vec![*k]).collect::<Vec<_>>());
        assert!(want[0] > want[1] && want[1] > 0);
    }

    #[test]
    fn finds_old_build_dirs_only() {
        let t = Temp::new("old");
        for d in ["old/node_modules/pkg/dist", "new/node_modules", "old/src", "deep/er/target"] {
            t.file(&format!("{d}/f"), 1);
        }
        for d in ["old/node_modules/pkg/dist", "old/node_modules", "old/src", "deep/er/target"] {
            assert!(Command::new("touch").args(["-t", "202001010000"]).arg(t.0.join(d)).status().unwrap().success());
        }
        t.file("old/node_modules/pkg/big", 300_000);
        assert!(Command::new("touch").args(["-t", "202001010000"]).arg(t.0.join("old/node_modules")).status().unwrap().success());
        let hits = Mutex::new(Vec::new());
        old_build_dirs(&t.0, 30, |p, kb| hits.lock().unwrap().push((p.to_path_buf(), kb)));
        let mut hits = hits.into_inner().unwrap();
        hits.sort();
        let want = ["deep/er/target", "old/node_modules"].map(|d| t.0.join(d));
        assert_eq!(hits, want.map(|p| (p.clone(), du(&[&p]))));
    }

    #[test]
    fn tree_reports_every_big_folder_once_after_its_contents() {
        let t = Temp::new("tree");
        for i in 0..400 {
            t.file(&format!("a/many/{}/{i}", i % 20), 9_000);
        }
        t.file("a/deep/er/big", 3 << 20);
        t.file("a/deep/tiny", 10);
        t.file("small/f", 10);
        t.file("loose.mp4", 10);
        let newest = fs::File::options().write(true).open(t.0.join("a/deep/tiny")).unwrap();
        newest.set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(2_000_000_000)).unwrap();
        let seen = Mutex::new(Vec::new());
        let types = tree(&t.0, |p, e| seen.lock().unwrap().push((p.to_path_buf(), e)));
        let seen = seen.into_inner().unwrap();
        let mut names: Vec<_> = seen.iter().map(|s| s.0.strip_prefix(&t.0).unwrap().to_str().unwrap()).collect();
        let at = |n: &str| names.iter().position(|x| *x == n).unwrap();
        assert!(at("a/deep/er/big") < at("a/deep/er") && at("a/deep/er") < at("a/deep") && at("a/deep") < at("a") && at("a/many") < at("a"));
        names.sort();
        assert_eq!(names, ["a", "a/deep", "a/deep/er", "a/deep/er/big", "a/many", "loose.mp4", "small"]);
        for (path, e) in &seen {
            assert_eq!(e.kb, du(&[path]), "{path:?}");
            assert_eq!(e.dir, path.is_dir());
        }
        let a = seen.iter().find(|s| s.0 == t.0.join("a")).unwrap().1;
        assert_eq!((a.files, a.folders), (402, 23));
        assert_eq!(a.length_kb, (400 * 9_000 + (3u64 << 20) + 10).div_ceil(1024));
        assert_eq!(a.changed, 2_000_000_000, "the newest file inside, at any depth");
        assert_eq!(types.iter().map(|t| (t.0.as_str(), t.2)).collect::<Vec<_>>(), [("", 403), ("mp4", 1)]);
        assert_eq!(types.iter().map(|t| t.1).sum::<u64>(), du(&[&t.0]));
    }

    #[test]
    fn a_file_type_is_a_word_after_the_last_dot() {
        for (name, ext) in [("a.MP4", "mp4"), ("x.tar.gz", "gz"), (".zshrc", ""), ("lib.so.1", ""), ("log.2026-12-31", ""), ("Makefile", ""), ("a.b c", ""), ("f.averylongending", ""), ("end.", "")] {
            assert_eq!(String::from_utf8_lossy(&extension(name.as_bytes())).trim_end_matches('\0'), ext, "{name}");
        }
    }

    /// Only asks the question; nothing here is handed to `remove`.
    #[test]
    fn knows_the_folders_that_hold_home() {
        let t = Temp::new("home");
        let home = t.0.join("home");
        t.file("home/junk/f", 1);
        for held in [home.clone(), t.0.clone(), home.join("junk/.."), t.0.join("HOME"), PathBuf::from("/")] {
            assert!(holds_home(&held, &home), "{held:?}");
        }
        for free in [home.join("junk"), home.join("junk/f"), home.join("missing")] {
            assert!(!holds_home(&free, &home), "{free:?}");
        }
    }

    #[test]
    fn removes_trees_but_not_what_links_point_at() {
        let t = Temp::new("remove");
        let home = t.0.join("home");
        let outside = t.file("outside/keep", 1);
        let sibling = t.file("home/keep", 1);
        for i in 0..2000 {
            t.file(&format!("home/junk/{}/{}/{i}", i % 9, i % 40), 1);
        }
        symlink(t.0.join("outside"), home.join("junk/link")).unwrap();
        let locked = t.file("home/junk/mod/pkg@v1/go.mod", 1);
        fs::set_permissions(locked.parent().unwrap(), fs::Permissions::from_mode(0o555)).unwrap();
        fs::set_permissions(home.join("junk/mod"), fs::Permissions::from_mode(0o555)).unwrap();
        let single = t.file("home/single", 1);
        assert_eq!(remove(&[home.join("junk"), single.clone(), home.join("not there")], &home), Vec::<String>::new());
        assert!(!home.join("junk").exists() && !single.exists());
        assert!(outside.exists() && sibling.exists());

        assert_eq!(remove(std::slice::from_ref(&home), &home).len(), 1, "the home folder is refused");
        assert!(sibling.exists());

        let stuck = t.file("home/stuck/in/f", 1);
        t.file("home/stuck/other", 1);
        assert!(Command::new("chflags").arg("uchg").arg(&stuck).status().unwrap().success());
        let failed = remove(&[home.join("stuck")], &home);
        assert!(Command::new("chflags").arg("nouchg").arg(&stuck).status().unwrap().success());
        assert!(failed.len() == 1 && failed[0].contains("stuck/in/f"), "names the file that would not go: {failed:?}");
        assert!(stuck.exists() && !home.join("stuck/other").exists());
    }
}
