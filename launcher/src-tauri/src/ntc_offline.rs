use super::*;
use std::process::{Command, Stdio};

#[tauri::command]
pub async fn build_ntc_cache(state: State<'_, Launcher>, config: Config) -> Reply<String> {
    let state = state.inner().clone();
    async_runtime::spawn_blocking(move || build(&state, config)).await.map_err(|e| e.to_string())?
}

#[cfg(windows)]
fn build(state: &Launcher, config: Config) -> Reply<String> {
    use std::os::windows::process::CommandExt;
    let (_operation, settings) = begin_operation(state, "Another operation is already running")?;
    drop(settings);
    if state.runner.busy() { return Err("Close the game before building the NTC cache offline".into()); }
    reply(config.validate())?;
    let listing = Command::new("tasklist.exe").args(["/FI", "IMAGENAME eq vodka.exe", "/FO", "CSV", "/NH"])
        .creation_flags(0x08000000).output().map_err(|e| format!("Could not check for a running game: {e}"))?;
    if !listing.status.success() { return Err("Could not check for a running game".into()); }
    if String::from_utf8_lossy(&listing.stdout).to_ascii_lowercase().contains("\"vodka.exe\"") {
        return Err("Close the game before building the NTC cache offline".into());
    }
    let root = reply(process::runtime_dir(&config.paths.larp_exe))?;
    let files = ["tools/texture_ntc_batch.py", "tools/texture_ntc_chain.py", "ntc/ntc-cli.exe"];
    let base = std::iter::once(root.as_path()).chain(root.parent())
        .find(|base| files.iter().all(|file| base.join(file).is_file()))
        .ok_or("NTC runtime files are missing beside the VODKA core")?;
    let cache = std::env::var_os("VODKA_NTC_CACHE_DIR").map(PathBuf::from).unwrap_or_else(|| base.join("ntc-cache"));
    let pending = cache.join("pending");
    let mut builds: Vec<_> = fs::read_dir(&pending).map_err(|e| format!("No queried NTC textures found: {e}"))?
        .filter_map(|entry| entry.ok()).map(|entry| entry.path()).filter(|path| {
            path.join("queue.txt").is_file() && path.file_name().and_then(|v| v.to_str())
                .is_some_and(|name| name.len() == 64 && name.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()))
        }).collect();
    builds.sort();
    if builds.is_empty() { return Err("No queried NTC textures found".into()); }
    let python = std::env::var_os("VODKA_NTC_PYTHON").unwrap_or_else(|| {
        let bundled = base.join("python/python.exe");
        if bundled.is_file() { bundled.into_os_string() } else { "python".into() }
    });
    let log_path = cache.join("offline-conversion.log");
    fs::create_dir_all(&cache).map_err(|e| e.to_string())?;
    let log = fs::OpenOptions::new().create(true).append(true).open(&log_path).map_err(|e| e.to_string())?;
    for build in &builds {
        let hash = build.file_name().unwrap();
        let status = Command::new(&python).arg(base.join("tools/texture_ntc_batch.py"))
            .arg("--output").arg(cache.join("chains"))
            .arg("--helper").arg(base.join("tools/texture_ntc_chain.py"))
            .arg("--cli").arg(base.join("ntc/ntc-cli.exe"))
            .arg("--game-build").arg(hash).arg("--startup-pending").arg(build)
            .arg("--limit").arg("4294967295").arg("--workers").arg("24")
            .arg("--bpp").arg(config.launch.ntc_bpp.to_string())
            .env("PYTHONUTF8", "1").env("VODKA_NTC_FULL_PASS", "1").env("VODKA_NTC_OFFLINE_FAST", "1")
            .env("VODKA_NTC_IN_GAME_WORKERS", config.launch.ntc_in_game_workers.to_string())
            .env("VODKA_NTC_GPU_THRESHOLD", config.launch.ntc_gpu_threshold.to_string())
            .env_remove("VODKA_NTC_STARTUP_DEADLINE").env_remove("VODKA_NTC_BACKGROUND_WORKER")
            .stdin(Stdio::null()).stdout(Stdio::from(log.try_clone().map_err(|e| e.to_string())?))
            .stderr(Stdio::from(log.try_clone().map_err(|e| e.to_string())?))
            .creation_flags(0x08000000).status().map_err(|e| format!("Could not start NTC encoder: {e}"))?;
        if !status.success() { return Err(format!("NTC cache build failed; see {}", log_path.display())); }
    }
    Ok(format!("NTC cache build finished. Log: {}", log_path.display()))
}

#[cfg(not(windows))]
fn build(_state: &Launcher, _config: Config) -> Reply<String> {
    Err("NTC cache building is available on Windows only".into())
}
