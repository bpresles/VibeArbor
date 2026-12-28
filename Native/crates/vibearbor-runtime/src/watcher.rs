//! Bounded APFS `stat`-poll fallback watcher with pause/resume support for iPadOS backgrounding.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, UNIX_EPOCH};

const MIN_POLL_MS: u64 = 500;
const MAX_POLL_MS: u64 = 750;
const DEFAULT_POLL_MS: u64 = 600;
const MAX_TRACKED_FILES: usize = 25_000;

const IGNORED_DIRS: &[&str] = &[
    "node_modules",
    ".git",
    "dist",
    "build",
    ".vibearbor",
    "VibeArborInternal.noindex",
];

#[derive(Debug)]
struct WatcherState {
    stopped: bool,
    paused: bool,
}

/// Handle to a running stat-poll watcher thread.
pub struct WatcherHandle {
    sync: Arc<(Mutex<WatcherState>, Condvar)>,
    thread: Option<JoinHandle<()>>,
}

impl WatcherHandle {
    /// Spawns a bounded stat-poll watcher for `root_dir`.
    pub fn start<F>(
        root_dir: PathBuf,
        interval_ms: Option<u64>,
        initially_paused: bool,
        on_changes: F,
    ) -> Self
    where
        F: Fn(&[String]) + Send + 'static,
    {
        let poll_ms = interval_ms
            .unwrap_or(DEFAULT_POLL_MS)
            .clamp(MIN_POLL_MS, MAX_POLL_MS);
        let poll_duration = Duration::from_millis(poll_ms);

        let sync = Arc::new((
            Mutex::new(WatcherState {
                stopped: false,
                paused: initially_paused,
            }),
            Condvar::new(),
        ));
        let thread_sync = Arc::clone(&sync);

        let thread = thread::spawn(move || {
            let canon_root = fs::canonicalize(&root_dir).unwrap_or(root_dir);
            let mut snapshot = collect_snapshot(&canon_root);
            let (lock, cvar) = &*thread_sync;

            loop {
                {
                    let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
                    while state.paused && !state.stopped {
                        state = cvar.wait(state).unwrap_or_else(|e| e.into_inner());
                    }
                    if state.stopped {
                        break;
                    }
                    let (new_state, _) = cvar
                        .wait_timeout(state, poll_duration)
                        .unwrap_or_else(|e| e.into_inner());
                    if new_state.stopped {
                        break;
                    }
                    if new_state.paused {
                        continue;
                    }
                }

                let next = collect_snapshot(&canon_root);
                let changed = diff_snapshots(&canon_root, &snapshot, &next);
                snapshot = next;

                if !changed.is_empty() {
                    on_changes(&changed);
                }
            }
        });

        Self {
            sync,
            thread: Some(thread),
        }
    }

    /// Pauses (`true`) or resumes (`false`) polling without tearing down the thread.
    pub fn set_paused(&self, paused: bool) {
        let (lock, cvar) = &*self.sync;
        let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
        state.paused = paused;
        cvar.notify_all();
    }

    /// Stops the watcher thread and waits for it to exit.
    pub fn stop(mut self) {
        self.stop_inner();
    }

    fn stop_inner(&mut self) {
        let (lock, cvar) = &*self.sync;
        {
            let mut state = lock.lock().unwrap_or_else(|e| e.into_inner());
            state.stopped = true;
            cvar.notify_all();
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for WatcherHandle {
    fn drop(&mut self) {
        self.stop_inner();
    }
}

type FileSignature = (u128, u64);

fn collect_snapshot(root: &Path) -> HashMap<PathBuf, FileSignature> {
    let mut map = HashMap::new();
    walk_snapshot(root, &mut map);
    map
}

fn walk_snapshot(dir: &Path, out: &mut HashMap<PathBuf, FileSignature>) {
    if out.len() >= MAX_TRACKED_FILES {
        return;
    }
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.filter_map(Result::ok) {
        if out.len() >= MAX_TRACKED_FILES {
            break;
        }
        let name = entry.file_name();
        let name_str = name.to_string_lossy();
        if name_str.starts_with('.') || IGNORED_DIRS.iter().any(|&d| d == name_str) {
            continue;
        }
        let Ok(ft) = entry.file_type() else {
            continue;
        };
        if ft.is_symlink() {
            continue;
        }
        let path = entry.path();
        if ft.is_dir() {
            walk_snapshot(&path, out);
        } else if ft.is_file() {
            if let Ok(meta) = entry.metadata() {
                let mtime_ns = meta
                    .modified()
                    .ok()
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_nanos())
                    .unwrap_or(0);
                out.insert(path, (mtime_ns, meta.len()));
            }
        }
    }
}

fn diff_snapshots(
    root: &Path,
    prev: &HashMap<PathBuf, FileSignature>,
    next: &HashMap<PathBuf, FileSignature>,
) -> Vec<String> {
    let mut changed = Vec::new();

    for (path, sig) in next {
        if prev.get(path) != Some(sig) {
            if let Ok(rel) = path.strip_prefix(root) {
                changed.push(rel.to_string_lossy().replace('\\', "/"));
            }
        }
    }
    for path in prev.keys() {
        if !next.contains_key(path) {
            if let Ok(rel) = path.strip_prefix(root) {
                changed.push(rel.to_string_lossy().replace('\\', "/"));
            }
        }
    }

    changed.sort();
    changed
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicUsize, Ordering};

    #[test]
    fn watcher_detects_modified_file_and_honors_pause_and_stop() {
        let dir = std::env::temp_dir().join(format!("vibearbor-watcher-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("src")).unwrap();
        fs::create_dir_all(dir.join("node_modules/pkg")).unwrap();
        fs::write(dir.join("src/App.tsx"), "export const v = 1;").unwrap();

        let captured: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let event_count = Arc::new(AtomicUsize::new(0));
        let cap_cb = Arc::clone(&captured);
        let cnt_cb = Arc::clone(&event_count);

        let handle = WatcherHandle::start(dir.clone(), Some(500), false, move |paths| {
            cap_cb.lock().unwrap().extend(paths.iter().cloned());
            cnt_cb.fetch_add(1, Ordering::AcqRel);
        });

        // Give initial snapshot a brief moment, then modify file + ignored file.
        thread::sleep(Duration::from_millis(100));
        fs::write(dir.join("src/App.tsx"), "export const v = 222;").unwrap();
        fs::write(dir.join("node_modules/pkg/index.js"), "ignored").unwrap();

        // Wait up to 2s for poll detection
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while std::time::Instant::now() < deadline {
            if event_count.load(Ordering::Acquire) > 0 {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }

        let got = captured.lock().unwrap().clone();
        assert!(got.iter().any(|p| p == "src/App.tsx"), "got={got:?}");
        assert!(!got.iter().any(|p| p.contains("node_modules")), "got={got:?}");

        // Pause watcher: modifications while paused must not fire events.
        handle.set_paused(true);
        let count_before_pause = event_count.load(Ordering::Acquire);
        thread::sleep(Duration::from_millis(100));
        fs::write(dir.join("src/App.tsx"), "export const v = 3333;").unwrap();
        thread::sleep(Duration::from_millis(700));
        assert_eq!(event_count.load(Ordering::Acquire), count_before_pause);

        // Stop cleanly even while paused
        handle.stop();
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn watcher_drop_stops_thread_cleanly() {
        let dir = std::env::temp_dir().join(format!("vibearbor-watcher-drop-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let stopped_t0 = std::time::Instant::now();
        {
            let _handle = WatcherHandle::start(dir.clone(), Some(5000), true, |_| {});
        }
        assert!(
            stopped_t0.elapsed() < Duration::from_secs(1),
            "Drop should stop watcher immediately even when paused with long interval"
        );

        let _ = fs::remove_dir_all(&dir);
    }
}
