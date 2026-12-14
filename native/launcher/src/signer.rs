//! Poki keeps its own signing: Poki Setup's core (desktop/core) on the phone. It signs in to the
//! Apple account with remote anisette, asks the developer portal for the certificate and the 7-day
//! profiles, re-signs Poki (the installed copy for a refresh, the channel's release for an update)
//! ahead of time, and installs it over the loopback when the person says so.
//!
//! Secrets never touch a file: the app installs a [`Vault`] backed by its Keychain before the
//! first call (poki_signer_set_vault). One request at a time; see include/poki_launcher.h.
use crate::device::{Device, Pairing};
use idevice::{installation_proxy::InstallationProxyClient, lockdown::LockdownClient, misagent::MisagentClient, utils::installation};
use poki_setup_core::{
    self as core, Progress, Reporter,
    apple::{
        anisette::Source,
        gsa::{CodeCaller, Pending},
        identity,
    },
    release::{self, Channel},
    setup::{self, Signer},
    sign,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    net::IpAddr,
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicU64, Ordering},
    },
    time::Duration,
};

type EmitFn = Arc<dyn Fn(Value) + Send + Sync>;

tokio::task_local! {
    static LOG_EMIT: EmitFn;
}

fn ensure_log_hook() {
    core::apple::gsa::set_code_request_hook(|line| {
        let _ = LOG_EMIT.try_with(|cb| {
            cb(json!({"event": "log", "line": line}));
        });
    });
}

/// Signed in and pending state, shared by the calls.
struct State {
    signer: Option<Signer>,
    pending: Option<Pending>,
}

static STATE: tokio::sync::Mutex<State> = tokio::sync::Mutex::const_new(State { signer: None, pending: None });
static HOME: Mutex<Option<PathBuf>> = Mutex::new(None);
static IDENTITY_GENERATION: AtomicU64 = AtomicU64::new(1);
static STAGING_SEQ: AtomicU64 = AtomicU64::new(1);
static ACTIVE_APPLE_ID: Mutex<Option<String>> = Mutex::new(None);

const MSG_CONTAINER_MISMATCH: &str = "This copy of Poki is running inside another container app such as LiveContainer. In-app update was stopped to keep your existing data safe and avoid installing a second copy. Update Poki using its original install method.";
const MSG_TEAM_MISMATCH: &str = "This Apple Account uses a different signing team than the installed Poki. In-app update was stopped to keep your existing data safe and avoid installing a second copy. Sign in with the original Apple Account and team, or update Poki using its original install method.";
const MSG_BUNDLE_MISMATCH: &str = "The installed Poki uses a different app identifier than this update target. In-app update was stopped to keep your existing data safe and avoid installing a second copy. Update Poki using its original install method.";
const MSG_TARGET_UNCERTAIN: &str = "Poki could not verify that this update would replace the currently installed app. In-app update was stopped to keep your existing data safe. Update Poki using its original install method.";
const MSG_STALE_CACHE: &str = "The prepared update no longer matches your current Apple Account or signing team. Prepare the update again.";

fn current_generation() -> u64 {
    IDENTITY_GENERATION.load(Ordering::SeqCst)
}

fn bump_identity_generation() -> u64 {
    IDENTITY_GENERATION.fetch_add(1, Ordering::SeqCst) + 1
}

fn clear_ready_dir() {
    if let Ok(dir) = home() {
        let _ = std::fs::remove_dir_all(dir.join("ready"));
    }
}

fn invalidate_identity_cache() -> u64 {
    let generation = bump_identity_generation();
    clear_ready_dir();
    generation
}

fn set_active_apple_id(apple_id: Option<&str>) {
    *ACTIVE_APPLE_ID.lock().unwrap() = apple_id.map(str::trim).filter(|s| !s.is_empty()).map(String::from);
}

fn same_apple_id(a: Option<&str>, b: &str) -> bool {
    a.is_some_and(|left| left.trim().eq_ignore_ascii_case(b.trim()))
}

struct StagingDir(Option<PathBuf>);

impl StagingDir {
    fn new(path: PathBuf) -> std::io::Result<Self> {
        let _ = std::fs::remove_dir_all(&path);
        std::fs::create_dir_all(&path)?;
        Ok(Self(Some(path)))
    }

    fn path(&self) -> &Path {
        self.0.as_deref().expect("staging dir active")
    }

    fn disarm(&mut self) {
        self.0 = None;
    }
}

impl Drop for StagingDir {
    fn drop(&mut self) {
        if let Some(dir) = self.0.take() {
            let _ = std::fs::remove_dir_all(dir);
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RunningAppIdentity {
    bundle_id: Option<String>,
    team_id: Option<String>,
    app_identifier: Option<String>,
    app_path: Option<String>,
    identity_conflict: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct DeviceInstalledApp {
    bundle_id: String,
    team_id: Option<String>,
    path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct PreparedManifest {
    kind: String,
    ipa: PathBuf,
    profiles: Vec<String>,
    bundle_id: String,
    source_bundle_id: String,
    apple_id: String,
    team_id: String,
}

fn non_empty_str<'a>(v: &'a Value, key: &str) -> Option<&'a str> {
    v[key].as_str().map(str::trim).filter(|s| !s.is_empty())
}

fn is_third_party_container(bundle_id: Option<&str>, app_path: Option<&str>) -> bool {
    let id_hit = bundle_id.is_some_and(|id| id.to_ascii_lowercase().contains("livecontainer"));
    let path_hit = app_path.is_some_and(|p| {
        let lower = p.to_ascii_lowercase();
        lower.contains("livecontainer")
            || lower.contains("/containers/data/application/")
            || lower.contains("/documents/applications/")
    });
    id_hit || path_hit
}

fn normalize_ios_app_path(path: &str) -> String {
    let trimmed = path.trim().trim_end_matches('/');
    if let Some(rest) = trimmed.strip_prefix("/private/var/") {
        format!("/var/{rest}")
    } else {
        trimmed.to_string()
    }
}

fn parse_embedded_profile(raw: &[u8]) -> Option<(String, String)> {
    if let Ok(profile) = sign::profile::parse(raw) {
        let team = profile.team_id.trim().to_string();
        let app_id = profile.app_id.trim().to_string();
        if !team.is_empty() {
            return Some((team, app_id));
        }
    }
    let start = raw.windows(5).position(|w| w == b"<?xml")?;
    let end_rel = raw[start..].windows(8).position(|w| w == b"</plist>")?;
    let xml = &raw[start..start + end_rel + 8];
    let dict: plist::Dictionary = plist::from_bytes(xml).ok()?;
    let ents = dict.get("Entitlements").and_then(|v| v.as_dictionary());
    let app_id = ents
        .and_then(|e| e.get("application-identifier"))
        .and_then(|v| v.as_string())
        .map(str::trim)
        .unwrap_or("")
        .to_string();
    let team = dict
        .get("TeamIdentifier")
        .and_then(|v| v.as_array())
        .and_then(|a| a.first())
        .and_then(|v| v.as_string())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(String::from)
        .or_else(|| {
            ents.and_then(|e| e.get("com.apple.developer.team-identifier"))
                .and_then(|v| v.as_string())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(String::from)
        })
        .or_else(|| {
            app_id
                .split_once('.')
                .map(|(prefix, _)| prefix.trim().to_string())
                .filter(|s| !s.is_empty())
        })?;
    Some((team, app_id))
}

fn read_running_app_identity(request: &Value) -> RunningAppIdentity {
    let req_bundle_id = non_empty_str(request, "installed_bundle_id").map(String::from);
    let req_team_id = non_empty_str(request, "installed_team_id").map(String::from);
    let req_app_id = non_empty_str(request, "installed_app_identifier").map(String::from);
    let app_path = non_empty_str(request, "app_path").map(String::from);

    let mut bundle_id = req_bundle_id.clone();
    let mut team_id = req_team_id.clone();
    let mut app_identifier = req_app_id.clone();
    let mut identity_conflict = false;

    if let Some(ref path_str) = app_path {
        let app_dir = Path::new(path_str);
        if app_dir.is_dir() {
            if let Ok(info) = sign::read_info(app_dir) {
                if let Some(plist_id) = info.get("CFBundleIdentifier").and_then(|v| v.as_string()).map(str::trim).filter(|s| !s.is_empty()) {
                    if req_bundle_id.as_deref().is_some_and(|r| r != plist_id) {
                        identity_conflict = true;
                    }
                    bundle_id = Some(plist_id.to_string());
                }
            }
            let profile_path = app_dir.join("embedded.mobileprovision");
            if let Ok(raw) = std::fs::read(&profile_path) {
                match parse_embedded_profile(&raw) {
                    Some((prof_team, prof_app_id)) => {
                        if req_team_id.as_deref().is_some_and(|r| r != prof_team) {
                            identity_conflict = true;
                        }
                        if !prof_app_id.is_empty() && req_app_id.as_deref().is_some_and(|r| r != prof_app_id) {
                            identity_conflict = true;
                        }
                        team_id = Some(prof_team);
                        if !prof_app_id.is_empty() {
                            app_identifier = Some(prof_app_id);
                        }
                    }
                    None => {
                        team_id = None;
                        app_identifier = None;
                    }
                }
            } else {
                team_id = None;
                app_identifier = None;
            }
        }
    }

    RunningAppIdentity { bundle_id, team_id, app_identifier, app_path, identity_conflict }
}

fn expected_target_bundle_id(kind: &str, running_bundle_id: &str, team_id: &str) -> String {
    if kind == "update" {
        sign::team_bundle_id(core::POKI_BUNDLE_ID, team_id)
    } else {
        sign::team_bundle_id(running_bundle_id, team_id)
    }
}

fn validate_target_identity(
    kind: &str,
    running: &RunningAppIdentity,
    target_team_id: &str,
    target_bundle_id: &str,
    device_app: Option<Option<&DeviceInstalledApp>>,
) -> std::result::Result<(), Failure> {
    if is_third_party_container(running.bundle_id.as_deref(), running.app_path.as_deref()) {
        return Err(fail(MSG_CONTAINER_MISMATCH, "target_identity_mismatch"));
    }
    if running.identity_conflict {
        return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
    }
    let Some(running_bundle_id) = running.bundle_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
        return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
    };
    let Some(running_team_id) = running.team_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
        return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
    };
    let Some(run_path) = running.app_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
        return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
    };
    if let Some(app_id) = running.app_identifier.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
        if app_id != format!("{running_team_id}.{running_bundle_id}") {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        }
    }
    if running_team_id != target_team_id {
        return Err(fail(MSG_TEAM_MISMATCH, "target_identity_mismatch"));
    }
    let expected = expected_target_bundle_id(kind, running_bundle_id, target_team_id);
    if running_bundle_id != target_bundle_id || target_bundle_id != expected {
        return Err(fail(MSG_BUNDLE_MISMATCH, "target_identity_mismatch"));
    }
    if let Some(lookup) = device_app {
        let Some(installed) = lookup else {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        };
        let installed_bundle_id = installed.bundle_id.trim();
        if installed_bundle_id.is_empty() {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        }
        if installed_bundle_id != target_bundle_id {
            return Err(fail(MSG_BUNDLE_MISMATCH, "target_identity_mismatch"));
        }
        let Some(installed_team) = installed.team_id.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        };
        if installed_team != target_team_id {
            return Err(fail(MSG_TEAM_MISMATCH, "target_identity_mismatch"));
        }
        let Some(dev_path) = installed.path.as_deref().map(str::trim).filter(|s| !s.is_empty()) else {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        };
        if is_third_party_container(Some(installed_bundle_id), Some(dev_path)) {
            return Err(fail(MSG_CONTAINER_MISMATCH, "target_identity_mismatch"));
        }
        if normalize_ios_app_path(run_path) != normalize_ios_app_path(dev_path) {
            return Err(fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"));
        }
    }
    Ok(())
}

fn validate_manifest_identity(
    manifest: &Value,
    active_signed_in: bool,
    active_apple_id: Option<&str>,
    active_team_id: Option<&str>,
) -> std::result::Result<PreparedManifest, Failure> {
    let kind = non_empty_str(manifest, "kind").unwrap_or("update").to_string();
    let ipa = PathBuf::from(str_of(manifest, "ipa")?);
    let profiles: Vec<String> = manifest["profiles"]
        .as_array()
        .map(|a| a.iter().filter_map(|v| v.as_str().map(String::from)).collect())
        .unwrap_or_default();
    let Some(bundle_id) = non_empty_str(manifest, "bundle_id").map(String::from) else {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    };
    let Some(source_bundle_id) = non_empty_str(manifest, "source_bundle_id").map(String::from) else {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    };
    let Some(apple_id) = non_empty_str(manifest, "apple_id").map(String::from) else {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    };
    let Some(team_id) = non_empty_str(manifest, "team_id").map(String::from) else {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    };
    if !active_signed_in {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    }
    if !same_apple_id(active_apple_id, &apple_id) {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    }
    if active_team_id.map(str::trim) != Some(team_id.as_str()) {
        return Err(fail(MSG_STALE_CACHE, "stale_cache"));
    }
    if source_bundle_id != bundle_id {
        return Err(fail(MSG_BUNDLE_MISMATCH, "target_identity_mismatch"));
    }
    Ok(PreparedManifest { kind, ipa, profiles, bundle_id, source_bundle_id, apple_id, team_id })
}

fn remove_stale_manifest(manifest_path: &Path) {
    if let Ok(home_dir) = home() {
        let ready_root = home_dir.join("ready");
        if let Some(parent) = manifest_path.parent() {
            if parent.starts_with(&ready_root) && parent != ready_root {
                let _ = std::fs::remove_dir_all(parent);
                return;
            }
        }
    }
    let _ = std::fs::remove_file(manifest_path);
}

fn commit_prepared_staging(
    kind: &str,
    started_gen: u64,
    started_apple_id: &str,
    team_id: &str,
    state: &State,
    staging_dir: &mut StagingDir,
    ready_root: &Path,
    manifest: &Value,
) -> std::result::Result<(), Failure> {
    let active = state.signer.as_ref();
    let still_same_identity = current_generation() == started_gen
        && active.is_some_and(|s| {
            s.signed_in()
                && same_apple_id(s.account.apple_id(), started_apple_id)
                && s.account.team_id.as_deref() == Some(team_id)
        });
    if !still_same_identity {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }
    std::fs::write(staging_dir.path().join("manifest.json"), serde_json::to_vec_pretty(manifest).unwrap_or_default())?;
    std::fs::create_dir_all(ready_root)?;
    let out_dir = ready_root.join(kind);
    let _ = std::fs::remove_dir_all(&out_dir);
    std::fs::rename(staging_dir.path(), &out_dir)?;
    staging_dir.disarm();
    Ok(())
}

#[derive(Debug)]
pub struct Failure {
    pub message: String,
    pub code: &'static str,
}

impl From<core::Error> for Failure {
    fn from(e: core::Error) -> Self {
        let code = match &e {
            core::Error::NeedsCode(_) => "needs_code",
            // The Apple session ran out and no kept password opened a new one: the app offers Sign In
            // Again. Only this sentence, since Apple's -20101 also means a wrong password at sign-in.
            core::Error::NeedsPerson(m) if m == core::apple::gsa::SESSION_EXPIRED || m == core::apple::gsa::SESSION_REJECTED => "session_expired",
            core::Error::NeedsPerson(_) => "needs_person",
            core::Error::Apple { .. } => "apple",
            _ => e.kind(),
        };
        Failure { message: e.to_string(), code }
    }
}

impl From<crate::device::Failure> for Failure {
    fn from(e: crate::device::Failure) -> Self {
        let message = match e.fix {
            Some(fix) => format!("{} {}", e.detail, fix),
            None => e.detail,
        };
        Failure { message, code: e.code.unwrap_or("device") }
    }
}

impl From<idevice::IdeviceError> for Failure {
    fn from(e: idevice::IdeviceError) -> Self { Failure { message: e.to_string(), code: "device" } }
}

impl From<std::io::Error> for Failure {
    fn from(e: std::io::Error) -> Self { Failure { message: e.to_string(), code: "io" } }
}

fn fail(message: impl Into<String>, code: &'static str) -> Failure { Failure { message: message.into(), code } }

type Out = std::result::Result<Value, Failure>;

/// The phone's own services, as the launcher reaches them.
#[derive(Deserialize, Clone)]
struct Phone {
    device_address: String,
    pairing_file: String,
    #[serde(default)]
    host_name: Option<String>,
}

impl Phone {
    async fn open(&self) -> std::result::Result<Device, Failure> {
        let address: IpAddr = self.device_address.parse().map_err(|_| fail(format!("{} is not an address", self.device_address), "config"))?;
        let mut pairing = Pairing::read(Path::new(&self.pairing_file), self.host_name.as_deref())?;
        Ok(Device::open(address, &mut pairing, Duration::from_secs(20)).await?)
    }
}

fn str_of<'a>(v: &'a Value, key: &str) -> std::result::Result<&'a str, Failure> {
    v[key].as_str().filter(|s| !s.is_empty()).ok_or_else(|| fail(format!("{key} is missing"), "config"))
}

fn home() -> std::result::Result<PathBuf, Failure> {
    HOME.lock().unwrap().clone().ok_or_else(|| fail("the signer is not configured", "config"))
}

async fn signer(state: &mut State) -> std::result::Result<&mut Signer, Failure> {
    if core::vault::installed().is_none() {
        return Err(fail("the Keychain vault is not installed", "config"));
    }
    if state.signer.is_none() {
        state.signer = Some(Signer::open()?);
    }
    if state.signer.as_mut().unwrap().sync_account() {
        state.pending = None;
    }
    let s = state.signer.as_mut().unwrap();
    set_active_apple_id(s.account.apple_id());
    Ok(s)
}

fn channels() -> Value {
    Value::Array([Channel::Beta].iter().map(|c| json!({"id": c.id(), "title": c.title()})).collect())
}

/// Runs one request. `emit` gets progress events while it runs.
pub async fn handle(request: Value, emit: impl Fn(Value) + Send + Sync + 'static) -> Out {
    ensure_log_hook();
    let emit_arc: EmitFn = Arc::new(emit);
    LOG_EMIT.scope(emit_arc.clone(), handle_inner(request, emit_arc)).await
}

async fn handle_inner(request: Value, emit_arc: EmitFn) -> Out {
    let op = request["op"].as_str().unwrap_or("");
    let reporter = Reporter::new(move |p: Progress| emit_arc(json!({"event": "progress", "progress": p})));
    match op {
        "configure" => {
            // Where the core keeps its non-secret files (release cache, channel, machine id).
            let dir = PathBuf::from(str_of(&request, "home")?);
            std::fs::create_dir_all(&dir)?;
            // SAFETY: set once, before any request reads them; the app makes this call at launch.
            unsafe {
                std::env::set_var("POKI_SETUP_HOME", &dir);
                if let Some(name) = request["device_name"].as_str() {
                    std::env::set_var("POKI_DEVICE_NAME", name);
                }
            }
            *HOME.lock().unwrap() = Some(dir);
            Ok(json!({}))
        }
        "status" => {
            let mut state = STATE.lock().await;
            signer(&mut state).await?;
            let mem_pending = state.pending.clone();
            let s = state.signer.as_mut().unwrap();
            let active_pending = mem_pending.or_else(|| s.pending().cloned());
            let pending = active_pending.is_some();
            let resend_available_at = active_pending.as_ref().map(|p| p.resend_available_at());
            let rate_limited = s.is_rate_limited();
            let rate_limited_until = s.rate_limited_until();
            let source = match s.account.anisette.clone().unwrap_or_else(Source::default_for_platform) {
                Source::Remote { url } => url,
                Source::System => "system".into(),
            };
            Ok(json!({
                "signed_in": s.signed_in(),
                "needs_reauth": s.needs_reauth(),
                "needs_code": pending,
                "rate_limited": rate_limited,
                "rate_limited_until": rate_limited_until,
                "resend_available_at": resend_available_at,
                "apple_id": s.account.apple_id(),
                "name": s.account.display_name(),
                "team_id": s.account.team_id,
                "keeps_password": s.account.password.is_some(),
                "anisette": source,
                "channel": release::channel().id(),
                "channels": channels(),
                "identity_generation": current_generation(),
            }))
        }
        "sign_in" => {
            let (id, pw) = (str_of(&request, "apple_id")?.to_string(), str_of(&request, "password")?.to_string());
            let keep = request["keep_password"].as_bool().unwrap_or(true);
            let switching_before_lock = {
                let active = ACTIVE_APPLE_ID.lock().unwrap();
                active.as_deref().is_some_and(|prev| !prev.eq_ignore_ascii_case(id.trim()))
            };
            if switching_before_lock {
                invalidate_identity_cache();
            }
            let mut state = STATE.lock().await;
            let s = signer(&mut state).await?;
            let switching_account = s.account.apple_id().is_some_and(|prev| !prev.trim().eq_ignore_ascii_case(id.trim()));
            if switching_account {
                invalidate_identity_cache();
            }
            let pending = s.sign_in_as(&id, &pw, keep, CodeCaller::IosSignIn).await?;
            let needs_code = pending.is_some();
            if !needs_code {
                set_active_apple_id(s.account.apple_id());
                invalidate_identity_cache();
            }
            state.pending = pending;
            Ok(json!({"needs_code": needs_code}))
        }
        "finish_sign_in" => {
            let code = str_of(&request, "code")?.to_string();
            let mut state = STATE.lock().await;
            signer(&mut state).await?;
            let mem_pending = state.pending.take();
            let s = state.signer.as_mut().unwrap();
            let pending = mem_pending.or_else(|| s.pending().cloned()).ok_or_else(|| fail("Sign in again. The verification step has expired.", "needs_person"))?;
            let result = s.finish_sign_in(pending, &code).await;
            if let Err(e) = result {
                state.pending = s.pending().cloned();
                return Err(e.into());
            }
            set_active_apple_id(s.account.apple_id());
            invalidate_identity_cache();
            Ok(json!({}))
        }
        "cancel_sign_in" => {
            let mut state = STATE.lock().await;
            state.pending = None;
            signer(&mut state).await?.cancel_sign_in()?;
            Ok(json!({}))
        }
        "resend_code" => {
            let mut state = STATE.lock().await;
            let s = signer(&mut state).await?;
            match s.resend_code().await {
                Ok(pending) => {
                    let available_at = pending.resend_available_at();
                    state.pending = Some(pending);
                    Ok(json!({"resend_available_at": available_at}))
                }
                Err(e) => {
                    state.pending = s.pending().cloned();
                    Err(e.into())
                }
            }
        }
        "sign_out" => {
            bump_identity_generation();
            let mut state = STATE.lock().await;
            state.pending = None;
            signer(&mut state).await?.sign_out()?;
            set_active_apple_id(None);
            invalidate_identity_cache();
            Ok(json!({}))
        }
        "teams" => {
            let mut state = STATE.lock().await;
            let s = signer(&mut state).await?;
            match s.teams().await {
                Ok(teams) => Ok(Value::Array(teams.into_iter().map(|t| json!({"team_id": t.team_id, "name": t.name, "kind": t.kind, "is_free": t.is_free})).collect())),
                Err(core::Error::NeedsCode(pending)) => {
                    let msg = core::Error::NeedsCode(pending.clone()).to_string();
                    state.pending = Some(*pending);
                    Err(fail(msg, "needs_code"))
                }
                Err(e) => Err(e.into()),
            }
        }
        "choose_team" => {
            let team_id = str_of(&request, "team_id")?;
            bump_identity_generation();
            let mut state = STATE.lock().await;
            signer(&mut state).await?.choose_team(team_id)?;
            invalidate_identity_cache();
            Ok(json!({}))
        }
        "set_anisette" => {
            let mut state = STATE.lock().await;
            let url = request["url"].as_str().map(str::trim).filter(|u| !u.is_empty()).unwrap_or(core::apple::anisette::DEFAULT_REMOTE);
            if !url.starts_with("https://") {
                return Err(fail("The anisette server address starts with https://.", "needs_person"));
            }
            signer(&mut state).await?.set_anisette(Source::Remote { url: url.to_string() })?;
            Ok(json!({"anisette": url}))
        }
        "set_channel" => {
            let channel = Channel::parse(str_of(&request, "channel")?).ok_or_else(|| fail("unknown channel", "config"))?;
            release::set_channel(channel)?;
            Ok(json!({"channel": release::channel().id()}))
        }
        "import_identity" => import_identity(&request).await,
        "check_update" => {
            let r = release::latest().await?;
            Ok(json!({"tag": r.tag, "version": r.version, "build": r.build, "channel": r.channel.id(), "published_at": r.published_at, "notes": r.notes, "source": r.source, "source_notice": r.source_notice}))
        }
        "udid" => {
            let phone: Phone = serde_json::from_value(request.clone()).map_err(|e| fail(e.to_string(), "config"))?;
            let mut device = phone.open().await?;
            Ok(json!({"udid": udid(&mut device).await?}))
        }
        "apps" => {
            let phone: Phone = serde_json::from_value(request.clone()).map_err(|e| fail(e.to_string(), "config"))?;
            let mut device = phone.open().await?;
            Ok(json!({"apps": installed_apps(&mut device).await?}))
        }
        "prepare" => Box::pin(prepare(&request, &reporter)).await,
        "install" => Box::pin(install(&request, &reporter)).await,
        other => Err(fail(format!("unknown request {other:?}"), "config")),
    }
}

async fn udid(device: &mut Device) -> std::result::Result<String, Failure> {
    let mut lockdown: LockdownClient = device.connect().await?;
    let v = lockdown.get_value(Some("UniqueDeviceID"), None).await?;
    v.as_string().map(String::from).filter(|s| !s.is_empty()).ok_or_else(|| fail("the phone did not say its UDID", "device"))
}

/// Every app on the phone, as installation_proxy lists it (the service Poki Runner's lookup used):
/// its bundle id, its Home Screen name, its bundle name and whether it is a User or a System app. The
/// chat's agent launches apps by these ids instead of ids a model recalls (a tester's 淘宝 and 美团,
/// Nov 2026), and the app's icons and capsules know every installed app by name. Only these four
/// attributes are asked for, so the answer stays small.
async fn installed_apps(device: &mut Device) -> std::result::Result<Vec<Value>, Failure> {
    let mut proxy: InstallationProxyClient = device.connect().await?;
    let mut options = plist::Dictionary::new();
    options.insert("ApplicationType".into(), plist::Value::String("Any".into()));
    options.insert(
        "ReturnAttributes".into(),
        plist::Value::Array(["CFBundleIdentifier", "CFBundleDisplayName", "CFBundleName", "ApplicationType"].iter().map(|k| plist::Value::String((*k).into())).collect()),
    );
    let list = tokio::time::timeout(Duration::from_secs(20), proxy.browse(Some(plist::Value::Dictionary(options))))
        .await
        .map_err(|_| fail("The iPhone did not list its apps in time.", "device"))??;
    Ok(installed_entries(&list))
}

/// installation_proxy's entries as {id, name, bundle_name, type}; entries without a bundle id are left out.
fn installed_entries(list: &[plist::Value]) -> Vec<Value> {
    let text = |d: &plist::Dictionary, k: &str| d.get(k).and_then(|v| v.as_string()).map(str::trim).filter(|s| !s.is_empty()).map(String::from);
    list.iter()
        .filter_map(|app| {
            let d = app.as_dictionary()?;
            let id = text(d, "CFBundleIdentifier")?;
            Some(json!({"id": id, "name": text(d, "CFBundleDisplayName"), "bundle_name": text(d, "CFBundleName"), "type": text(d, "ApplicationType")}))
        })
        .collect()
}

fn extract_device_installed_app(value: &plist::Value) -> Option<DeviceInstalledApp> {
    let d = value.as_dictionary()?;
    let text = |dict: &plist::Dictionary, k: &str| {
        dict.get(k).and_then(|v| v.as_string()).map(str::trim).filter(|s| !s.is_empty()).map(String::from)
    };
    let id = text(d, "CFBundleIdentifier")?;
    let team_id = text(d, "TeamIdentifier").or_else(|| {
        let ents = d.get("Entitlements").and_then(|v| v.as_dictionary())?;
        text(ents, "com.apple.developer.team-identifier").or_else(|| {
            text(ents, "application-identifier")
                .and_then(|app_id| app_id.split_once('.').map(|(prefix, _)| prefix.trim().to_string()))
                .filter(|s| !s.is_empty())
        })
    });
    let path = text(d, "Path");
    Some(DeviceInstalledApp { bundle_id: id, team_id, path })
}

async fn lookup_installed_app_from_proxy(
    proxy: &mut InstallationProxyClient,
    bundle_id: &str,
) -> std::result::Result<Option<DeviceInstalledApp>, Failure> {
    let apps = tokio::time::timeout(
        Duration::from_secs(20),
        proxy.get_apps(Some("User"), Some(vec![bundle_id.to_string()])),
    )
    .await
    .map_err(|_| fail("The iPhone did not confirm the installed app in time.", "device"))??;
    Ok(apps.get(bundle_id).and_then(extract_device_installed_app))
}

async fn lookup_installed_app(device: &mut Device, bundle_id: &str) -> std::result::Result<Option<DeviceInstalledApp>, Failure> {
    let mut proxy: InstallationProxyClient = device.connect().await?;
    lookup_installed_app_from_proxy(&mut proxy, bundle_id).await
}

/// Takes the signing key Poki Setup left in the container (Documents/PokiSetup/signing-identity.json),
/// keeps it in the Keychain and deletes the file, so the phone and the computer share one
/// certificate (a free team allows one).
async fn import_identity(request: &Value) -> Out {
    let path = PathBuf::from(str_of(request, "path")?);
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(json!({"imported": false})),
        Err(e) => return Err(e.into()),
    };
    let v: Value = serde_json::from_str(&text).map_err(|e| fail(format!("signing-identity.json: {e}"), "config"))?;
    if v["schema"].as_str() != Some("poki.signing-identity/1") {
        return Err(fail("signing-identity.json has an unknown schema", "config"));
    }
    let team = str_of(&v, "team_id")?.to_string();
    identity::import_key(&team, str_of(&v, "key_pkcs8_pem")?)?;
    let mut state = STATE.lock().await;
    let s = signer(&mut state).await?;
    if s.account.team_id.is_none() {
        s.choose_team(&team)?;
    }
    std::fs::remove_file(&path)?;
    Ok(json!({"imported": true, "team_id": team, "apple_id": v["apple_id"]}))
}

/// Builds the next signed Poki ahead of time. kind "refresh" re-signs the installed app
/// (`app_path`, Bundle.main); kind "update" takes the newest release on the chosen channel.
/// The result lands in `<home>/ready/<kind>/` with a manifest; nothing is installed.
async fn prepare(request: &Value, reporter: &Reporter) -> Out {
    let (started_gen, started_apple_id, started_team_id) = {
        let mut state = STATE.lock().await;
        signer(&mut state).await?;
        let mem_pending = state.pending.clone();
        let s = state.signer.as_mut().unwrap();
        if s.needs_reauth() {
            return Err(core::apple::gsa::incomplete_session().into());
        }
        if !s.signed_in() {
            return Err(fail("Sign in with your Apple Account in Setup first.", "needs_person"));
        }
        if s.is_rate_limited() {
            return Err(core::apple::gsa::rate_limited().into());
        }
        if let Some(pending) = mem_pending.or_else(|| s.pending().cloned()) {
            let msg = core::Error::NeedsCode(Box::new(pending.clone())).to_string();
            state.pending = Some(pending);
            return Err(fail(msg, "needs_code"));
        }
        let apple_id = s
            .account
            .apple_id()
            .map(str::trim)
            .filter(|v| !v.is_empty())
            .ok_or_else(|| fail("Sign in with your Apple Account in Setup first.", "needs_person"))?
            .to_string();
        (current_generation(), apple_id, s.account.team_id.clone())
    };
    let kind = request["kind"].as_str().unwrap_or("refresh");
    if kind != "refresh" && kind != "update" {
        return Err(fail(format!("unknown kind {kind:?}"), "config"));
    }
    let running = read_running_app_identity(request);
    if is_third_party_container(running.bundle_id.as_deref(), running.app_path.as_deref()) {
        return Err(fail(MSG_CONTAINER_MISMATCH, "target_identity_mismatch"));
    }
    let running_bundle_id = running
        .bundle_id
        .as_deref()
        .filter(|s| !s.is_empty())
        .ok_or_else(|| fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"))?
        .to_string();
    let preflight_team_id = started_team_id
        .as_deref()
        .or_else(|| running.team_id.as_deref().filter(|s| !s.is_empty()))
        .ok_or_else(|| fail(MSG_TARGET_UNCERTAIN, "target_identity_mismatch"))?;
    let preflight_bundle = expected_target_bundle_id(kind, &running_bundle_id, preflight_team_id);
    validate_target_identity(kind, &running, preflight_team_id, &preflight_bundle, None)?;

    let phone: Phone = serde_json::from_value(request.clone()).map_err(|e| fail(e.to_string(), "config"))?;
    let ready_root = home()?.join("ready");
    let seq = STAGING_SEQ.fetch_add(1, Ordering::Relaxed);
    let mut staging_dir = StagingDir::new(home()?.join("staging").join(format!("{kind}-{started_gen}-{seq}")))?;

    reporter.step("phone", "Checking this iPhone");
    let mut device = phone.open().await?;
    let (udid, name) = match request["udid"].as_str() {
        Some(u) if !u.is_empty() => (u.to_string(), request["device_name"].as_str().unwrap_or("iPhone").to_string()),
        _ => (udid(&mut device).await?, request["device_name"].as_str().unwrap_or("iPhone").to_string()),
    };
    let device_app = lookup_installed_app(&mut device, &running_bundle_id).await?;
    validate_target_identity(kind, &running, preflight_team_id, &preflight_bundle, Some(device_app.as_ref()))?;
    reporter.done("phone", Some(udid.clone()));

    if current_generation() != started_gen {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }

    let (ipa, signing_zip, tag) = match kind {
        "refresh" => {
            reporter.step("release", "Packing the installed Poki");
            let app = PathBuf::from(str_of(request, "app_path")?);
            let ipa = staging_dir.path().join("installed.ipa");
            let (a, i) = (app.clone(), ipa.clone());
            tokio::task::spawn_blocking(move || sign::package_app(&a, &i)).await.map_err(|e| fail(e.to_string(), "io"))??;
            reporter.done("release", None);
            (ipa, None, "installed".to_string())
        }
        "update" => {
            reporter.step("release", "Getting the newest Poki");
            let rel = release::latest().await?;
            let (ipa, zip) = release::fetch(&rel, reporter).await?;
            reporter.done("release", Some(rel.tag.clone()));
            (ipa, zip, rel.tag)
        }
        other => return Err(fail(format!("unknown kind {other:?}"), "config")),
    };

    if current_generation() != started_gen {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }

    let automatic = request["automatic"].as_bool() == Some(true);
    let mut state = STATE.lock().await;
    if current_generation() != started_gen {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }
    let s = signer(&mut state).await?;
    if !s.signed_in() || !same_apple_id(s.account.apple_id(), &started_apple_id) {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }
    s.set_caller(if automatic { CodeCaller::IosMaintain } else { CodeCaller::IosPrepare });
    let team = match s.team().await {
        Ok(team) => team,
        Err(core::Error::NeedsCode(pending)) => {
            let msg = core::Error::NeedsCode(pending.clone()).to_string();
            state.pending = Some(*pending);
            return Err(fail(msg, "needs_code"));
        }
        Err(e) => return Err(e.into()),
    };
    if current_generation() != started_gen {
        return Err(fail("The Apple Account or signing team changed while preparing the build.", "stale_identity"));
    }
    let expected_bundle = expected_target_bundle_id(kind, &running_bundle_id, &team.team_id);
    validate_target_identity(kind, &running, &team.team_id, &expected_bundle, Some(device_app.as_ref()))?;

    let staged_out = staging_dir.path().join("Poki-signed.ipa");
    // Unpacking, signing and packing run synchronously inside; block_in_place moves the runtime's
    // other work (the runner's launcher) to another thread meanwhile instead of stalling it.
    let handle = tokio::runtime::Handle::current();
    let built = match tokio::task::block_in_place(|| handle.block_on(setup::sign_for_team(s, &team, Some((&udid, &name)), &ipa, signing_zip.as_deref(), &staged_out, reporter))) {
        Ok(built) => built,
        Err(core::Error::NeedsCode(pending)) => {
            let msg = core::Error::NeedsCode(pending.clone()).to_string();
            state.pending = Some(*pending);
            return Err(fail(msg, "needs_code"));
        }
        Err(e) => return Err(e.into()),
    };
    validate_target_identity(kind, &running, &team.team_id, &built.bundle_id, Some(device_app.as_ref()))?;

    let _ = std::fs::remove_file(staging_dir.path().join("installed.ipa"));
    let final_dir = ready_root.join(kind);
    let mut profiles = vec![];
    for (i, p) in built.profiles.iter().enumerate() {
        let name = format!("profile-{i}.mobileprovision");
        std::fs::write(staging_dir.path().join(&name), p)?;
        profiles.push(final_dir.join(&name).to_string_lossy().to_string());
    }
    let manifest = json!({
        "kind": kind,
        "ipa": final_dir.join("Poki-signed.ipa").to_string_lossy(),
        "profiles": profiles,
        "bundle_id": built.bundle_id,
        "source_bundle_id": running_bundle_id,
        "apple_id": started_apple_id,
        "version": built.version,
        "build": built.build,
        "tag": tag,
        "team_id": team.team_id,
        "team_name": team.name,
        "team_is_free": team.is_free,
        "profile_expires_at": built.profile_expires_at,
        "prepared_at": core::keeper::now(),
        "notes": built.notes,
    });
    commit_prepared_staging(kind, started_gen, &started_apple_id, &team.team_id, &state, &mut staging_dir, &ready_root, &manifest)?;
    Ok(manifest)
}

/// Installs a prepared build: its profiles through misagent, then the app as an upgrade through
/// installation_proxy (Poki's data stays). iOS ends Poki when the new copy lands.
async fn install(request: &Value, reporter: &Reporter) -> Out {
    let phone: Phone = serde_json::from_value(request.clone()).map_err(|e| fail(e.to_string(), "config"))?;
    let manifest_path = PathBuf::from(str_of(request, "manifest")?);
    let manifest: Value = serde_json::from_slice(&std::fs::read(&manifest_path)?).map_err(|e| fail(e.to_string(), "config"))?;
    let (active_signed_in, active_apple_id, active_team_id) = {
        let mut state = STATE.lock().await;
        let s = signer(&mut state).await?;
        (s.signed_in(), s.account.apple_id().map(str::to_string), s.account.team_id.clone())
    };
    let prepared = match validate_manifest_identity(&manifest, active_signed_in, active_apple_id.as_deref(), active_team_id.as_deref()) {
        Ok(p) => p,
        Err(e) => {
            if e.code == "stale_cache" {
                remove_stale_manifest(&manifest_path);
            }
            return Err(e);
        }
    };
    let running = read_running_app_identity(request);
    validate_target_identity(&prepared.kind, &running, &prepared.team_id, &prepared.bundle_id, None)?;
    if running.bundle_id.as_deref() != Some(prepared.source_bundle_id.as_str()) {
        return Err(fail(MSG_BUNDLE_MISMATCH, "target_identity_mismatch"));
    }

    let mut device = phone.open().await?;
    let device_app = lookup_installed_app(&mut device, &prepared.bundle_id).await?;
    validate_target_identity(&prepared.kind, &running, &prepared.team_id, &prepared.bundle_id, Some(device_app.as_ref()))?;

    reporter.step("profiles", "Installing the provisioning profiles");
    {
        let mut misagent: MisagentClient = device.connect().await?;
        for (i, p) in prepared.profiles.iter().enumerate() {
            misagent.install(std::fs::read(p)?).await.map_err(|e| fail(format!("The iPhone refused a provisioning profile: {e}"), "device"))?;
            reporter.part("profiles", (i + 1) as f64 / prepared.profiles.len().max(1) as f64, None);
        }
    }
    reporter.done("profiles", None);

    reporter.step("install", "Updating Poki");
    let r = reporter.clone();
    let cb = move |(percent, _): (u64, ())| {
        let r = r.clone();
        async move { r.part("install", percent as f64 / 100.0, None) }
    };
    let work = installation::upgrade_package_with_callback_rsd(&mut device.adapter, &mut device.rsd, &prepared.ipa, None, cb, ());
    match tokio::time::timeout(Duration::from_secs(600), work).await {
        Ok(Ok(())) => {}
        Ok(Err(e)) => {
            let text = e.to_string();
            let message = if text.contains("ApplicationVerificationFailed") {
                "The iPhone did not accept the new signature. Check that Developer Mode is on, then prepare the build again.".to_string()
            } else if text.contains("MismatchedApplicationIdentifierEntitlement") {
                MSG_TARGET_UNCERTAIN.to_string()
            } else {
                format!("The update did not install: {text}")
            };
            return Err(fail(message, "device"));
        }
        Err(_) => return Err(fail("The iPhone stopped answering while installing. Try again.", "device")),
    }
    reporter.done("install", None);
    Ok(json!({"installed": true}))
}

#[cfg(test)]
mod installed_tests {
    use super::*;

    #[test]
    fn a_session_apple_turned_away_offers_sign_in_again() {
        for m in [core::apple::gsa::SESSION_EXPIRED, core::apple::gsa::SESSION_REJECTED] {
            assert_eq!(Failure::from(core::Error::NeedsPerson(m.into())).code, "session_expired", "{m}");
        }
        assert_eq!(Failure::from(core::Error::NeedsPerson("Something else.".into())).code, "needs_person");
    }

    #[test]
    fn entries_keep_id_and_names_and_skip_ones_without_an_id() {
        let app = |pairs: &[(&str, &str)]| {
            let mut d = plist::Dictionary::new();
            for (k, v) in pairs {
                d.insert((*k).into(), plist::Value::String((*v).into()));
            }
            plist::Value::Dictionary(d)
        };
        let list = vec![
            app(&[("CFBundleIdentifier", "com.taobao.taobao4iphone"), ("CFBundleDisplayName", "淘宝"), ("CFBundleName", "Taobao4iPhone"), ("ApplicationType", "User")]),
            app(&[("CFBundleIdentifier", "com.meituan.imeituan"), ("CFBundleDisplayName", " ")]),
            app(&[("CFBundleDisplayName", "No id")]),
        ];
        let out = installed_entries(&list);
        assert_eq!(out.len(), 2);
        assert_eq!(out[0], json!({"id": "com.taobao.taobao4iphone", "name": "淘宝", "bundle_name": "Taobao4iPhone", "type": "User"}));
        assert_eq!(out[1], json!({"id": "com.meituan.imeituan", "name": null, "bundle_name": null, "type": null}));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};

    #[derive(Default)]
    struct TestVault(Mutex<HashMap<String, Vec<u8>>>);

    impl core::vault::Vault for TestVault {
        fn get(&self, name: &str) -> core::Result<Option<Vec<u8>>> {
            Ok(self.0.lock().unwrap().get(name).cloned())
        }
        fn set(&self, name: &str, value: &[u8]) -> core::Result<()> {
            self.0.lock().unwrap().insert(name.to_string(), value.to_vec());
            Ok(())
        }
        fn delete(&self, name: &str) -> core::Result<()> {
            self.0.lock().unwrap().remove(name);
            Ok(())
        }
    }

    static TEST_LOCK: Mutex<()> = Mutex::new(());

    #[test]
    fn concurrent_request_completion_does_not_drop_in_flight_code_request_log() {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        crate::pin_crypto_provider();
        let _ = core::vault::install(Box::new(TestVault::default()));
        let vault = core::vault::installed().expect("vault installed");
        let _ = vault.delete("pending-sign-in");
        let _ = vault.delete("apple-account");

        let dir = std::env::temp_dir().join(format!("poki-signer-log-scope-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();

        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).enable_all().build().unwrap();
        rt.block_on(async {
            handle(json!({"op": "configure", "home": dir.to_string_lossy()}), |_| {}).await.unwrap();

            let entered = Arc::new(tokio::sync::Notify::new());
            let release = Arc::new(tokio::sync::Notify::new());
            let entered_srv = entered.clone();
            let release_srv = release.clone();

            let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
            let url = format!("http://{}", listener.local_addr().unwrap());
            tokio::spawn(async move {
                while let Ok((mut stream, _)) = listener.accept().await {
                    let entered_srv = entered_srv.clone();
                    let release_srv = release_srv.clone();
                    tokio::spawn(async move {
                        let mut buf = [0u8; 2048];
                        let n = stream.read(&mut buf).await.unwrap_or(0);
                        let req = String::from_utf8_lossy(&buf[..n]);
                        let body = if req.starts_with("GET /v3/client_info") {
                            entered_srv.notify_waiters();
                            release_srv.notified().await;
                            r#"{"client_info":"<Mac15,7>","user_agent":"akd/1.0"}"#
                        } else {
                            "{\"result\":\"Headers\",\"X-Apple-I-MD-M\":\"mid-1\",\"X-Apple-I-MD\":\"otp\\nbreak\",\"X-Apple-I-MD-RINFO\":\"17106176\"}"
                        };
                        let reply = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                            body.len()
                        );
                        let _ = stream.write_all(reply.as_bytes()).await;
                    });
                }
            });

            use sha2::{Digest, Sha256};
            let mut hash = [0u8; 6];
            hash.copy_from_slice(&Sha256::digest(url.as_bytes())[..6]);
            let tag: String = hash.iter().map(|b| format!("{b:02x}")).collect();
            let client_info = core::apple::anisette::CLIENT_INFO_OVERRIDE.map(|(c, _)| c.to_string());
            let ani_state = core::apple::anisette::remote::State {
                keychain_identifier: vec![3u8; 16],
                adi_pb: Some(b"provisioned-adi".to_vec()),
                client_info,
            };
            vault.set(&format!("anisette-{tag}"), &serde_json::to_vec(&ani_state).unwrap()).unwrap();

            let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap().as_secs() as i64;
            let pending_json = serde_json::json!({
                "apple_id": "person@example.com",
                "password": "synthetic-secret-password",
                "keep_password": false,
                "session": {
                    "apple_id": "person@example.com",
                    "adsid": "000123-abc",
                    "gs_idms_token": "idms-tok-1",
                    "first_name": "Test",
                    "last_name": "Person",
                    "sk": "Bw==",
                    "c": "Yw=="
                },
                "via": "trusted_device",
                "phone_id": 0,
                "anisette": { "kind": "remote", "url": url },
                "created_at": now - 120,
                "last_sent_at": now - 120
            });
            vault.set("pending-sign-in", &serde_json::to_vec(&pending_json).unwrap()).unwrap();
            {
                let mut st = STATE.lock().await;
                st.signer = None;
                st.pending = None;
            }

            let resend_events: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
            let resend_events_cb = resend_events.clone();
            let resend_task = tokio::spawn(async move {
                handle(json!({"op": "resend_code"}), move |ev| {
                    resend_events_cb.lock().unwrap().push(ev);
                })
                .await
            });

            // Wait until resend_code is mid-flight, then finish an unrelated concurrent request so its guard drops.
            entered.notified().await;
            let other_events: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
            let other_events_cb = other_events.clone();
            handle(json!({"op": "set_channel", "channel": "beta"}), move |ev| {
                other_events_cb.lock().unwrap().push(ev);
            })
            .await
            .unwrap();

            release.notify_waiters();
            let _ = resend_task.await.unwrap();

            let _ = std::fs::remove_dir_all(&dir);
            let logs: Vec<String> = resend_events
                .lock()
                .unwrap()
                .iter()
                .filter(|v| v["event"] == "log")
                .filter_map(|v| v["line"].as_str().map(String::from))
                .collect();
            assert_eq!(
                logs,
                vec!["2fa-code-request path=ask_trusted_device caller=resend_code".to_string()],
                "finishing a concurrent request must not clear the in-flight request's log emitter"
            );
            assert!(
                other_events.lock().unwrap().iter().all(|v| v["event"] != "log"),
                "unrelated concurrent request must not receive another request's 2fa-code-request log"
            );
        });
    }

    fn seed_test_account(vault: &dyn core::vault::Vault, apple_id: &str, team_id: &str) {
        let account = serde_json::json!({
            "session": {
                "apple_id": apple_id,
                "adsid": format!("adsid-{team_id}"),
                "gs_idms_token": "tok-1",
                "first_name": "Test",
                "last_name": "User",
                "sk": "Bw==",
                "c": "Yw=="
            },
            "team_id": team_id
        });
        vault.set("apple-account", &serde_json::to_vec(&account).unwrap()).unwrap();
    }

    async fn reset_signer_state() {
        let mut st = STATE.lock().await;
        st.signer = None;
        st.pending = None;
    }

    fn write_test_ready(dir: &Path, apple_id: Option<&str>, team_id: &str, bundle_id: &str, source_bundle_id: Option<&str>) -> PathBuf {
        let ready_update = dir.join("ready").join("update");
        std::fs::create_dir_all(&ready_update).unwrap();
        let ipa = ready_update.join("Poki-signed.ipa");
        std::fs::write(&ipa, b"fake-ipa").unwrap();
        let mut manifest = json!({
            "kind": "update",
            "ipa": ipa.to_string_lossy(),
            "bundle_id": bundle_id,
            "team_id": team_id,
            "version": "0.5.5",
            "build": "3043",
            "tag": "app-0.5.5",
            "team_name": "Team",
            "team_is_free": true,
            "profile_expires_at": 4_102_444_800i64,
            "prepared_at": 1_700_000_000i64,
            "profiles": []
        });
        if let Some(id) = apple_id {
            manifest["apple_id"] = Value::String(id.to_string());
        }
        if let Some(src) = source_bundle_id {
            manifest["source_bundle_id"] = Value::String(src.to_string());
        }
        let manifest_path = ready_update.join("manifest.json");
        std::fs::write(&manifest_path, serde_json::to_vec_pretty(&manifest).unwrap()).unwrap();
        manifest_path
    }

    fn run_signer_test<F, Fut>(name: &str, body: F)
    where
        F: FnOnce(PathBuf, &'static dyn core::vault::Vault) -> Fut + Send + 'static,
        Fut: std::future::Future<Output = ()> + Send + 'static,
    {
        let _guard = TEST_LOCK.lock().unwrap_or_else(|e| e.into_inner());
        crate::pin_crypto_provider();
        let _ = core::vault::install(Box::new(TestVault::default()));
        let vault = core::vault::installed().expect("vault installed");
        let _ = vault.delete("pending-sign-in");
        let _ = vault.delete("apple-account");

        let dir = std::env::temp_dir().join(format!("poki-signer-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let dir_for_cleanup = dir.clone();

        let rt = tokio::runtime::Builder::new_multi_thread().worker_threads(2).thread_stack_size(8 * 1024 * 1024).enable_all().build().unwrap();
        let res = rt.block_on(async move {
            tokio::spawn(async move {
                handle(json!({"op": "configure", "home": dir.to_string_lossy()}), |_| {}).await.unwrap();
                reset_signer_state().await;
                body(dir, vault).await;
            })
            .await
        });
        let _ = std::fs::remove_dir_all(&dir_for_cleanup);
        res.unwrap();
    }

    #[test]
    fn sign_out_and_choose_team_clear_ready_cache_and_install_rejects_stale_or_legacy_manifest() {
        run_signer_test("cache-guard", |dir, vault| async move {
            // 1. sign_out must delete <home>/ready/.
            seed_test_account(vault, "account-b@example.com", "TEAMB12345");
            let manifest_b = write_test_ready(&dir, Some("account-b@example.com"), "TEAMB12345", "nz.zheha.poki.TEAMB12345", Some("nz.zheha.poki.TEAMB12345"));
            assert!(manifest_b.exists());
            handle(json!({"op": "sign_out"}), |_| {}).await.unwrap();
            assert!(!dir.join("ready").exists(), "sign_out must delete <home>/ready/");

            // 2. choose_team must delete <home>/ready/.
            seed_test_account(vault, "account-a@example.com", "TEAMA12345");
            reset_signer_state().await;
            let manifest_a = write_test_ready(&dir, Some("account-a@example.com"), "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some("nz.zheha.poki.TEAMA12345"));
            assert!(manifest_a.exists());
            handle(json!({"op": "choose_team", "team_id": "TEAMC12345"}), |_| {}).await.unwrap();
            assert!(!dir.join("ready").exists(), "choose_team must delete <home>/ready/");

            // 3. install must reject a manifest signed by Account B when Account A is active (before touching the device).
            seed_test_account(vault, "account-a@example.com", "TEAMA12345");
            reset_signer_state().await;
            let active = handle(json!({"op": "status"}), |_| {}).await.unwrap();
            assert_eq!(active["signed_in"], true);
            assert_eq!(active["apple_id"], "account-a@example.com");
            assert_eq!(active["team_id"], "TEAMA12345");
            let stale_manifest = write_test_ready(&dir, Some("account-b@example.com"), "TEAMB12345", "nz.zheha.poki.TEAMB12345", Some("nz.zheha.poki.TEAMB12345"));
            let err = handle(json!({
                "op": "install",
                "manifest": stale_manifest.to_string_lossy(),
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy(),
                "installed_bundle_id": "nz.zheha.poki.TEAMA12345",
                "installed_team_id": "TEAMA12345"
            }), |_| {}).await.unwrap_err();
            assert_eq!(err.code, "stale_cache", "install must reject mismatched-account manifest before connecting to device; got {}: {}", err.code, err.message);
            assert!(!stale_manifest.exists(), "rejected stale manifest must be removed");

            // 4. install must reject legacy manifest missing apple_id and source_bundle_id.
            let legacy_manifest = write_test_ready(&dir, None, "TEAMA12345", "nz.zheha.poki.TEAMA12345", None);
            let err = handle(json!({
                "op": "install",
                "manifest": legacy_manifest.to_string_lossy(),
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy(),
                "installed_bundle_id": "nz.zheha.poki.TEAMA12345",
                "installed_team_id": "TEAMA12345"
            }), |_| {}).await.unwrap_err();
            assert_eq!(err.code, "stale_cache", "install must reject legacy manifest missing identity fields; got {}: {}", err.code, err.message);
            assert!(!legacy_manifest.exists(), "rejected legacy manifest must be removed");
        });
    }

    #[test]
    fn late_prepare_after_identity_change_is_discarded_without_polluting_ready_dir() {
        run_signer_test("late-prepare", |dir, vault| async move {
            // Account B starts preparing at generation G.
            seed_test_account(vault, "account-b@example.com", "TEAMB12345");
            reset_signer_state().await;
            let gen_b = handle(json!({"op": "status"}), |_| {}).await.unwrap()["identity_generation"].as_u64().unwrap();
            let ready_root = dir.join("ready");
            let staging_b_path = dir.join("staging").join("update-b");
            let mut staging_b = StagingDir::new(staging_b_path.clone()).unwrap();
            std::fs::write(staging_b.path().join("Poki-signed.ipa"), b"ipa-b").unwrap();

            // Before B finishes, user signs out and switches to Account A.
            handle(json!({"op": "sign_out"}), |_| {}).await.unwrap();
            seed_test_account(vault, "account-a@example.com", "TEAMA12345");
            reset_signer_state().await;
            let gen_a = handle(json!({"op": "status"}), |_| {}).await.unwrap()["identity_generation"].as_u64().unwrap();
            assert!(gen_a > gen_b, "sign_out must advance identity_generation");

            // Late Account B prepare tries to commit: must be rejected and leave ready/ clean.
            {
                let state = STATE.lock().await;
                let manifest_b = json!({"kind": "update", "apple_id": "account-b@example.com", "team_id": "TEAMB12345"});
                let err = commit_prepared_staging("update", gen_b, "account-b@example.com", "TEAMB12345", &state, &mut staging_b, &ready_root, &manifest_b).unwrap_err();
                assert_eq!(err.code, "stale_identity");
            }
            drop(staging_b);
            assert!(!staging_b_path.exists(), "discarded staging directory must be cleaned up");
            assert!(!ready_root.join("update").exists(), "late prepare must not pollute ready/update");

            // Account A prepares and commits cleanly at gen_a.
            let mut staging_a = StagingDir::new(dir.join("staging").join("update-a")).unwrap();
            std::fs::write(staging_a.path().join("Poki-signed.ipa"), b"ipa-a").unwrap();
            {
                let state = STATE.lock().await;
                let manifest_a = json!({
                    "kind": "update",
                    "apple_id": "account-a@example.com",
                    "team_id": "TEAMA12345",
                    "bundle_id": "nz.zheha.poki.TEAMA12345",
                    "source_bundle_id": "nz.zheha.poki.TEAMA12345"
                });
                commit_prepared_staging("update", gen_a, "account-a@example.com", "TEAMA12345", &state, &mut staging_a, &ready_root, &manifest_a).unwrap();
            }
            let committed: Value = serde_json::from_slice(&std::fs::read(ready_root.join("update/manifest.json")).unwrap()).unwrap();
            assert_eq!(committed["apple_id"], "account-a@example.com");

            // A second late prepare from B still must not overwrite A's committed ready/update.
            let mut staging_b2 = StagingDir::new(dir.join("staging").join("update-b2")).unwrap();
            {
                let state = STATE.lock().await;
                let manifest_b = json!({"kind": "update", "apple_id": "account-b@example.com", "team_id": "TEAMB12345"});
                let err = commit_prepared_staging("update", gen_b, "account-b@example.com", "TEAMB12345", &state, &mut staging_b2, &ready_root, &manifest_b).unwrap_err();
                assert_eq!(err.code, "stale_identity");
            }
            let still_a: Value = serde_json::from_slice(&std::fs::read(ready_root.join("update/manifest.json")).unwrap()).unwrap();
            assert_eq!(still_a["apple_id"], "account-a@example.com");
        });
    }

    #[test]
    fn target_identity_guard_blocks_livecontainer_custom_bundle_wrong_team_and_uncertain_install() {
        let standalone_running = RunningAppIdentity {
            bundle_id: Some("nz.zheha.poki.TEAMA12345".into()),
            team_id: Some("TEAMA12345".into()),
            app_identifier: Some("TEAMA12345.nz.zheha.poki.TEAMA12345".into()),
            app_path: Some("/private/var/containers/Bundle/Application/1111/Poki.app".into()),
            identity_conflict: false,
        };
        let matching_device_app = DeviceInstalledApp {
            bundle_id: "nz.zheha.poki.TEAMA12345".into(),
            team_id: Some("TEAMA12345".into()),
            path: Some("/var/containers/Bundle/Application/1111/Poki.app".into()),
        };

        validate_target_identity("update", &standalone_running, "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some(Some(&matching_device_app))).unwrap();
        validate_target_identity("refresh", &standalone_running, "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some(Some(&matching_device_app))).unwrap();

        let cases: Vec<(&str, RunningAppIdentity, Option<Option<&DeviceInstalledApp>>, &str)> = vec![
            (
                "livecontainer bundle_id",
                RunningAppIdentity { bundle_id: Some("com.kdt.livecontainer".into()), ..standalone_running.clone() },
                None,
                MSG_CONTAINER_MISMATCH,
            ),
            (
                "livecontainer container path",
                RunningAppIdentity {
                    app_path: Some("/var/mobile/Containers/Data/Application/AAAA/Documents/Applications/Poki.app".into()),
                    ..standalone_running.clone()
                },
                Some(Some(&matching_device_app)),
                MSG_CONTAINER_MISMATCH,
            ),
            (
                "custom bundle_id",
                RunningAppIdentity {
                    bundle_id: Some("com.custom.poki".into()),
                    app_identifier: Some("TEAMA12345.com.custom.poki".into()),
                    ..standalone_running.clone()
                },
                None,
                MSG_BUNDLE_MISMATCH,
            ),
            (
                "different team_id",
                RunningAppIdentity {
                    bundle_id: Some("nz.zheha.poki.TEAMB12345".into()),
                    team_id: Some("TEAMB12345".into()),
                    app_identifier: Some("TEAMB12345.nz.zheha.poki.TEAMB12345".into()),
                    ..standalone_running.clone()
                },
                None,
                MSG_TEAM_MISMATCH,
            ),
            (
                "missing profile / uncertain identity",
                RunningAppIdentity { team_id: None, app_identifier: None, ..standalone_running.clone() },
                None,
                MSG_TARGET_UNCERTAIN,
            ),
            (
                "standalone app absent on device",
                standalone_running.clone(),
                Some(None),
                MSG_TARGET_UNCERTAIN,
            ),
        ];
        for (label, running, dev, expected_msg) in cases {
            let err = validate_target_identity("update", &running, "TEAMA12345", "nz.zheha.poki.TEAMA12345", dev).unwrap_err();
            assert_eq!(err.code, "target_identity_mismatch", "{label}");
            assert_eq!(err.message, expected_msg, "{label}");
        }

        let other_path_device = DeviceInstalledApp {
            path: Some("/var/containers/Bundle/Application/2222/Poki.app".into()),
            ..matching_device_app
        };
        let err = validate_target_identity("update", &standalone_running, "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some(Some(&other_path_device))).unwrap_err();
        assert_eq!(err.message, MSG_TARGET_UNCERTAIN);

        // End-to-end handle("prepare") and handle("install") with an on-disk .app missing embedded.mobileprovision
        // stop before touching the device and preserve user data files intact.
        run_signer_test("target-guard", |dir, vault| async move {
            let app_dir = dir.join("Poki.app");
            std::fs::create_dir_all(&app_dir).unwrap();
            plist::to_file_xml(app_dir.join("Info.plist"), &json!({"CFBundleIdentifier": "nz.zheha.poki"})).unwrap();
            let user_data = dir.join("chats.sqlite");
            std::fs::write(&user_data, b"keep-my-chats").unwrap();
            let manifest_path = write_test_ready(&dir, Some("account-a@example.com"), "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some("nz.zheha.poki.TEAMA12345"));

            seed_test_account(vault, "account-a@example.com", "TEAMA12345");
            reset_signer_state().await;
            let active = handle(json!({"op": "status"}), |_| {}).await.unwrap();
            assert_eq!(active["signed_in"], true);

            let prep_err = handle(json!({
                "op": "prepare",
                "kind": "update",
                "app_path": app_dir.to_string_lossy(),
                "installed_bundle_id": "nz.zheha.poki",
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy()
            }), |_| {}).await.unwrap_err();
            assert_eq!(prep_err.code, "target_identity_mismatch");

            let inst_err = handle(json!({
                "op": "install",
                "manifest": manifest_path.to_string_lossy(),
                "app_path": app_dir.to_string_lossy(),
                "installed_bundle_id": "nz.zheha.poki",
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy()
            }), |_| {}).await.unwrap_err();
            assert_eq!(inst_err.code, "target_identity_mismatch");
            assert_eq!(std::fs::read(&user_data).unwrap(), b"keep-my-chats", "stopped update must preserve user data");
        });
    }

    #[test]
    fn target_identity_guard_rejects_empty_or_incomplete_device_lookup_records() {
        let standalone_running = RunningAppIdentity {
            bundle_id: Some("nz.zheha.poki.TEAMA12345".into()),
            team_id: Some("TEAMA12345".into()),
            app_identifier: Some("TEAMA12345.nz.zheha.poki.TEAMA12345".into()),
            app_path: Some("/private/var/containers/Bundle/Application/1111/Poki.app".into()),
            identity_conflict: false,
        };
        let dict_value = |pairs: &[(&str, &str)]| {
            let mut d = plist::Dictionary::new();
            for (k, v) in pairs {
                d.insert((*k).into(), plist::Value::String((*v).into()));
            }
            plist::Value::Dictionary(d)
        };

        // Positive control: complete record with /var alias for /private/var must still pass,
        // including Entitlements-based team extraction.
        let valid_record = dict_value(&[
            ("CFBundleIdentifier", "nz.zheha.poki.TEAMA12345"),
            ("TeamIdentifier", "TEAMA12345"),
            ("Path", "/var/containers/Bundle/Application/1111/Poki.app"),
        ]);
        let valid_app = extract_device_installed_app(&valid_record);
        for kind in ["update", "refresh"] {
            validate_target_identity(
                kind,
                &standalone_running,
                "TEAMA12345",
                "nz.zheha.poki.TEAMA12345",
                Some(valid_app.as_ref()),
            )
            .unwrap();
        }
        let mut ents_dict = plist::Dictionary::new();
        ents_dict.insert("com.apple.developer.team-identifier".into(), plist::Value::String("TEAMA12345".into()));
        let mut entitlements_record = plist::Dictionary::new();
        entitlements_record.insert("CFBundleIdentifier".into(), plist::Value::String("nz.zheha.poki.TEAMA12345".into()));
        entitlements_record.insert("Entitlements".into(), plist::Value::Dictionary(ents_dict));
        entitlements_record.insert("Path".into(), plist::Value::String("/var/containers/Bundle/Application/1111/Poki.app".into()));
        let entitlements_app = extract_device_installed_app(&plist::Value::Dictionary(entitlements_record));
        validate_target_identity(
            "update",
            &standalone_running,
            "TEAMA12345",
            "nz.zheha.poki.TEAMA12345",
            Some(entitlements_app.as_ref()),
        )
        .unwrap();

        // Direct DeviceInstalledApp missing team_id or path must also be rejected even if bundle_id matches.
        for incomplete_direct in [
            DeviceInstalledApp { bundle_id: "nz.zheha.poki.TEAMA12345".into(), team_id: None, path: None },
            DeviceInstalledApp { bundle_id: "nz.zheha.poki.TEAMA12345".into(), team_id: Some("TEAMA12345".into()), path: None },
            DeviceInstalledApp {
                bundle_id: "nz.zheha.poki.TEAMA12345".into(),
                team_id: None,
                path: Some("/var/containers/Bundle/Application/1111/Poki.app".into()),
            },
        ] {
            for kind in ["update", "refresh"] {
                let err = validate_target_identity(
                    kind,
                    &standalone_running,
                    "TEAMA12345",
                    "nz.zheha.poki.TEAMA12345",
                    Some(Some(&incomplete_direct)),
                )
                .unwrap_err();
                assert_eq!(err.code, "target_identity_mismatch");
                assert_eq!(err.message, MSG_TARGET_UNCERTAIN);
            }
        }

        // Empty dict (LookupResult = {"nz.zheha.poki.TEAMA12345": {}}) and partial records over a real
        // framed InstallationProxyClient stream must all be rejected with MSG_TARGET_UNCERTAIN.
        let incomplete_records: Vec<(&str, plist::Value, RunningAppIdentity)> = vec![
            ("empty dict in LookupResult", dict_value(&[]), standalone_running.clone()),
            (
                "only CFBundleIdentifier without team_id or path",
                dict_value(&[("CFBundleIdentifier", "nz.zheha.poki.TEAMA12345")]),
                standalone_running.clone(),
            ),
            (
                "missing device team_id",
                dict_value(&[
                    ("CFBundleIdentifier", "nz.zheha.poki.TEAMA12345"),
                    ("Path", "/var/containers/Bundle/Application/1111/Poki.app"),
                ]),
                standalone_running.clone(),
            ),
            (
                "missing device Path",
                dict_value(&[
                    ("CFBundleIdentifier", "nz.zheha.poki.TEAMA12345"),
                    ("TeamIdentifier", "TEAMA12345"),
                ]),
                standalone_running.clone(),
            ),
            (
                "missing running app_path",
                valid_record,
                RunningAppIdentity { app_path: None, ..standalone_running.clone() },
            ),
        ];

        let rt = tokio::runtime::Builder::new_current_thread().enable_all().build().unwrap();
        rt.block_on(async {
            for (label, value, running) in incomplete_records {
                let (client_io, mut server_io) = tokio::io::duplex(65_536);
                let mut lookup_result = plist::Dictionary::new();
                lookup_result.insert("nz.zheha.poki.TEAMA12345".into(), value);
                let mut reply = plist::Dictionary::new();
                reply.insert("LookupResult".into(), plist::Value::Dictionary(lookup_result));

                let server = tokio::spawn(async move {
                    let mut len_buf = [0u8; 4];
                    server_io.read_exact(&mut len_buf).await.unwrap();
                    let req_len = u32::from_be_bytes(len_buf) as usize;
                    let mut req_buf = vec![0u8; req_len];
                    server_io.read_exact(&mut req_buf).await.unwrap();
                    let req: plist::Dictionary = plist::from_bytes(&req_buf).unwrap();
                    assert_eq!(req.get("Command").and_then(|v| v.as_string()), Some("Lookup"));

                    let mut body = Vec::new();
                    plist::Value::Dictionary(reply).to_writer_xml(&mut body).unwrap();
                    server_io.write_all(&(body.len() as u32).to_be_bytes()).await.unwrap();
                    server_io.write_all(&body).await.unwrap();
                    server_io.flush().await.unwrap();
                });

                let mut proxy = InstallationProxyClient::new(idevice::Idevice::new(Box::new(client_io), "test-lookup"));
                let parsed = lookup_installed_app_from_proxy(&mut proxy, "nz.zheha.poki.TEAMA12345").await.unwrap();
                server.await.unwrap();

                for kind in ["update", "refresh"] {
                    let err = validate_target_identity(
                        kind,
                        &running,
                        "TEAMA12345",
                        "nz.zheha.poki.TEAMA12345",
                        Some(parsed.as_ref()),
                    )
                    .expect_err(&format!("{label} ({kind}) must fail"));
                    assert_eq!(err.code, "target_identity_mismatch", "{label} ({kind})");
                    assert_eq!(err.message, MSG_TARGET_UNCERTAIN, "{label} ({kind})");
                }
            }

            // Full round-trip over InstallationProxyClient with valid /var path also passes.
            let (client_io, mut server_io) = tokio::io::duplex(65_536);
            let mut lookup_result = plist::Dictionary::new();
            lookup_result.insert(
                "nz.zheha.poki.TEAMA12345".into(),
                dict_value(&[
                    ("CFBundleIdentifier", "nz.zheha.poki.TEAMA12345"),
                    ("TeamIdentifier", "TEAMA12345"),
                    ("Path", "/var/containers/Bundle/Application/1111/Poki.app"),
                ]),
            );
            let mut reply = plist::Dictionary::new();
            reply.insert("LookupResult".into(), plist::Value::Dictionary(lookup_result));
            let server = tokio::spawn(async move {
                let mut len_buf = [0u8; 4];
                server_io.read_exact(&mut len_buf).await.unwrap();
                let mut req_buf = vec![0u8; u32::from_be_bytes(len_buf) as usize];
                server_io.read_exact(&mut req_buf).await.unwrap();
                let mut body = Vec::new();
                plist::Value::Dictionary(reply).to_writer_xml(&mut body).unwrap();
                server_io.write_all(&(body.len() as u32).to_be_bytes()).await.unwrap();
                server_io.write_all(&body).await.unwrap();
                server_io.flush().await.unwrap();
            });
            let mut proxy = InstallationProxyClient::new(idevice::Idevice::new(Box::new(client_io), "test-lookup-ok"));
            let parsed = lookup_installed_app_from_proxy(&mut proxy, "nz.zheha.poki.TEAMA12345").await.unwrap();
            server.await.unwrap();
            for kind in ["update", "refresh"] {
                validate_target_identity(
                    kind,
                    &standalone_running,
                    "TEAMA12345",
                    "nz.zheha.poki.TEAMA12345",
                    Some(parsed.as_ref()),
                )
                .unwrap();
            }
        });

        // End-to-end handle("prepare") and handle("install") omitting app_path must stop before
        // touching the device, preserve ready manifest/profiles, and leave user data untouched.
        run_signer_test("missing-app-path", |dir, vault| async move {
            let user_data = dir.join("chats.sqlite");
            std::fs::write(&user_data, b"keep-my-chats").unwrap();
            let manifest_path = write_test_ready(&dir, Some("account-a@example.com"), "TEAMA12345", "nz.zheha.poki.TEAMA12345", Some("nz.zheha.poki.TEAMA12345"));
            let manifest_before = std::fs::read(&manifest_path).unwrap();

            seed_test_account(vault, "account-a@example.com", "TEAMA12345");
            reset_signer_state().await;

            let prep_events: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
            let prep_cb = prep_events.clone();
            let prep_err = handle(json!({
                "op": "prepare",
                "kind": "update",
                "installed_bundle_id": "nz.zheha.poki.TEAMA12345",
                "installed_team_id": "TEAMA12345",
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy()
            }), move |ev| prep_cb.lock().unwrap().push(ev)).await.unwrap_err();
            assert_eq!(prep_err.code, "target_identity_mismatch");
            assert_eq!(prep_err.message, MSG_TARGET_UNCERTAIN);
            assert!(prep_events.lock().unwrap().is_empty());

            let inst_events: Arc<Mutex<Vec<Value>>> = Arc::new(Mutex::new(Vec::new()));
            let inst_cb = inst_events.clone();
            let inst_err = handle(json!({
                "op": "install",
                "manifest": manifest_path.to_string_lossy(),
                "installed_bundle_id": "nz.zheha.poki.TEAMA12345",
                "installed_team_id": "TEAMA12345",
                "device_address": "127.0.0.1",
                "pairing_file": dir.join("missing.plist").to_string_lossy()
            }), move |ev| inst_cb.lock().unwrap().push(ev)).await.unwrap_err();
            assert_eq!(inst_err.code, "target_identity_mismatch");
            assert_eq!(inst_err.message, MSG_TARGET_UNCERTAIN);
            assert!(inst_events.lock().unwrap().is_empty());
            assert_eq!(std::fs::read(&manifest_path).unwrap(), manifest_before);
            assert_eq!(std::fs::read(&user_data).unwrap(), b"keep-my-chats");
        });
    }
}
