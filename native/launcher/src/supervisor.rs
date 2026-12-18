//! Keeps the runner up: connect, mount the developer disk image if needed, launch, watch, and start
//! again whenever it stops answering. It never gives up by itself; between attempts it waits with
//! backoff, and a restart command cuts the wait short.

use crate::{
    ddi,
    device::{DDI_TIMEOUT_FIX, Device, Failure, LOOPBACK_FIX, NETWORK_FIX, PAIRING_PORT_FIX, Pairing},
    launch,
    remote::Stage,
};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    net::{IpAddr, SocketAddr},
    path::{Path, PathBuf},
    sync::Mutex,
    time::{Duration, Instant},
};
use tokio::sync::watch;

#[derive(Debug, Clone, Deserialize)]
pub struct Config {
    #[serde(default = "default_address")]
    pub device_address: IpAddr,
    #[serde(default)]
    pub pairing_file: PathBuf,
    #[serde(default)]
    pub mounted_only: bool,
    #[serde(default)]
    pub host_name: Option<String>,
    #[serde(default)]
    pub ddi_dir: String,
    #[serde(default)]
    pub runner_bundle: Option<String>,
    #[serde(default = "default_wda_host")]
    pub wda_host: IpAddr,
    #[serde(default = "default_wda_port")]
    pub wda_port: u16,
    /// The app automates the phone from its own process: the launcher only mounts the developer disk
    /// image (the XCTest libraries the app loads) and starts no runner.
    #[serde(default)]
    pub in_process: bool,
    /// A file the mounted developer disk image puts on the phone, as the app's own process sees it.
    /// In-process, if the loopback refuses or drops the connection and this file is there,
    /// the app opens its own session on the image. None: no such fallback.
    #[serde(default)]
    pub ddi_marker: Option<PathBuf>,
}

impl Config {
    pub(crate) fn valid(&self) -> bool {
        if self.mounted_only {
            self.in_process && self.ddi_marker.as_ref().is_some_and(|path| !path.as_os_str().is_empty())
        } else {
            !self.pairing_file.as_os_str().is_empty()
        }
    }
}

/// The longest a disk image mount may take (Apple's signing server plus the upload).
const DDI_MOUNT_TIMEOUT: Duration = Duration::from_secs(120);
/// How long a launch may take: iOS asks for the passcode before the first UI automation after a
/// restart, and the owner may be away from the phone for a while.
const PASSCODE_WAIT: Duration = Duration::from_secs(300);

fn default_address() -> IpAddr {
    IpAddr::from([10, 7, 0, 1])
}
fn default_wda_host() -> IpAddr {
    IpAddr::from([127, 0, 0, 1])
}
fn default_wda_port() -> u16 {
    8100
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Command {
    Run,
    Restart(u64),
    Stop,
}

pub struct Launcher {
    config: Config,
    emit: Box<dyn Fn(Value) + Send + Sync>,
    status: Mutex<Value>,
    commands: watch::Sender<Command>,
    started: Instant,
    thread: Mutex<Option<std::thread::JoinHandle<()>>>,
    /// How often the runner is checked, and after how many misses it is launched again.
    pub check_every: Duration,
    pub misses_allowed: u32,
}

impl Launcher {
    pub fn new(config: Config, emit: Box<dyn Fn(Value) + Send + Sync>) -> Self {
        let (commands, _) = watch::channel(Command::Stop);
        Self {
            config,
            emit,
            status: Mutex::new(json!({"state": "idle", "attempt": 0})),
            commands,
            started: Instant::now(),
            thread: Mutex::new(None),
            check_every: Duration::from_secs(5),
            misses_allowed: 2,
        }
    }

    pub fn status(&self) -> Value {
        self.status.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    fn set(&self, state: &str, attempt: u32, extra: Value) {
        let mut value = json!({"state": state, "attempt": attempt, "since_ms": self.started.elapsed().as_millis() as u64});
        if let (Some(object), Value::Object(more)) = (value.as_object_mut(), extra) {
            object.extend(more);
        }
        *self.status.lock().unwrap_or_else(|e| e.into_inner()) = value.clone();
        (self.emit)(value);
    }

    fn fail(&self, attempt: u32, failure: &Failure) {
        let waiting = matches!(failure.fix.as_deref(), Some(LOOPBACK_FIX) | Some(PAIRING_PORT_FIX) | Some(NETWORK_FIX) | Some(DDI_TIMEOUT_FIX));
        let state = if waiting { "waiting_network" } else { "failed" };
        self.set(state, attempt, json!({"detail": failure.detail, "fix": failure.fix, "code": failure.code}));
    }

    /// Runs the supervisor on a thread of its own with a single-threaded runtime: idevice's futures
    /// are not all provably Send, which a multi-threaded spawn would need.
    pub fn start(self: std::sync::Arc<Self>) {
        let mut thread = self.thread.lock().unwrap_or_else(|e| e.into_inner());
        if thread.as_ref().is_some_and(|t| !t.is_finished()) {
            return;
        }
        self.commands.send_replace(Command::Run);
        let me = self.clone();
        *thread = Some(std::thread::Builder::new().name("poki-launcher".into()).stack_size(8 << 20).spawn(move || {
            let runtime = tokio::runtime::Builder::new_current_thread().enable_all().build().expect("the launcher's runtime");
            runtime.block_on(me.run());
        }).expect("the launcher's thread"));
    }

    pub fn restart(&self) {
        self.commands.send_modify(|c| {
            *c = match *c {
                Command::Stop => Command::Stop,
                Command::Run => Command::Restart(1),
                Command::Restart(n) => Command::Restart(n + 1),
            }
        });
    }

    pub fn stop(&self) {
        self.commands.send_replace(Command::Stop);
        // The thread sees the command at its next step and ends; it is not waited for here.
        self.thread.lock().unwrap_or_else(|e| e.into_inner()).take();
        self.set("idle", 0, json!({}));
    }

    /// Waits `duration`, or less when a restart or stop comes in. True when it should go on.
    async fn pause(&self, commands: &mut watch::Receiver<Command>, duration: Duration) -> bool {
        let _ = tokio::time::timeout(duration, commands.changed()).await;
        *commands.borrow_and_update() != Command::Stop
    }

    async fn run(self: std::sync::Arc<Self>) {
        let mut commands = self.commands.subscribe();
        commands.borrow_and_update();
        let mut attempt = 0u32;
        loop {
            attempt += 1;
            let mut stop = self.commands.subscribe();
            let outcome = tokio::select! {
                outcome = Self::once(self.clone(), attempt, &mut commands) => Some(outcome),
                _ = stop.wait_for(|c| *c == Command::Stop) => None,
            };
            match outcome {
                Some(Ok(())) => attempt = 0,
                Some(Err(failure)) => self.fail(attempt, &failure),
                None if self.config.in_process || self.config.mounted_only => {
                    self.set("idle", 0, json!({}));
                    return;
                }
                None => {
                    // Stopped: end the runner now. Left alone it lives on for about 30 s after the
                    // developer connection closes, with iOS's automation banner on screen.
                    // The outcome goes in the status (and the app's log): "ended 1 runner process" or why not.
                    let detail = match tokio::time::timeout(Duration::from_secs(6), Self::end_runner(&self.config)).await {
                        Ok(Ok(0)) => "no runner process was running".to_string(),
                        Ok(Ok(n)) => format!("ended {n} runner process{}", if n == 1 { "" } else { "es" }),
                        Ok(Err(why)) => format!("could not end the runner: {why}"),
                        Err(_) => "could not end the runner: the developer services did not answer in 6 s".to_string(),
                    };
                    self.set("idle", 0, json!({"detail": detail}));
                    return;
                }
            }
            if *commands.borrow() == Command::Stop {
                return;
            }
            // 1, 2, 4 … 30 s between failed attempts; at once after a runner that ran and stopped.
            let wait = if attempt == 0 { Duration::from_millis(500) } else { Duration::from_secs(1u64 << attempt.min(5).saturating_sub(1)).min(Duration::from_secs(30)) };
            if !self.pause(&mut commands, wait).await {
                return;
            }
        }
    }

    /// Ends the runner's process through the developer services. How many were ended, or why not.
    async fn end_runner(config: &Config) -> std::result::Result<usize, String> {
        let mut pairing = Pairing::read(&config.pairing_file, config.host_name.as_deref()).map_err(|e| e.detail)?;
        let mut device = Device::open(config.device_address, &mut pairing, Duration::from_secs(4)).await.map_err(|e| e.detail)?;
        launch::end(&mut device).await.map_err(|e| e.to_string())
    }

    /// The image is mounted and the app opens its own session: running until a restart or stop.
    async fn hold_in_process(me: &Self, attempt: u32, status: Value, commands: &mut watch::Receiver<Command>) -> Result<(), Failure> {
        me.set("running", attempt, status);
        while commands.changed().await.is_ok() {
            if *commands.borrow_and_update() != Command::Run {
                break;
            }
        }
        Ok(())
    }

    /// One launch and the watch over it. Ok when a running runner later stopped answering.
    async fn once(me: std::sync::Arc<Self>, attempt: u32, commands: &mut watch::Receiver<Command>) -> Result<(), Failure> {
        let config = me.config.clone();
        if config.mounted_only {
            if !config.valid() {
                return Err(Failure::new("mounted-only launch requires an in-process session and image marker").code("invalid_config"));
            }
            if !config.ddi_marker.as_deref().is_some_and(Path::is_file) {
                return Err(Failure::new("the developer disk image is not mounted").code("ddi_not_mounted"));
            }
            let status = json!({"runner": "in-process", "code": "local_ddi"});
            return Self::hold_in_process(&me, attempt, status, commands).await;
        }
        me.set("connecting", attempt, json!({}));
        let mut pairing = Pairing::read(&config.pairing_file, config.host_name.as_deref())?;
        let kind = pairing.kind().name();
        me.set("pairing", attempt, json!({"pairing": kind}));
        let mut device = match Device::open(config.device_address, &mut pairing, Duration::from_secs(20)).await {
            Ok(device) => device,
            // On cellular the loopback can refuse the connection (GitHub issue 35) while the image
            // mounted earlier is still there. A proxy can also accept and drop the handshake.
            // The app's own session needs neither. It is ready only after that session opens;
            // nothing here checked pairing. Keep the transport error in the app's log. While the app looks for a moved remote pairing port on
            // Wi-Fi, a refusal is `NotListening` and waits for that port; once the search ends, the
            // same refusal comes here again.
            Err(failure)
                if config.in_process
                    && matches!(failure.remote_stage, Some(Stage::Connect | Stage::HandshakeDropped))
                    && config.ddi_marker.as_deref().is_some_and(Path::is_file) =>
            {
                let status = json!({"runner": "in-process", "code": "local_ddi", "detail": failure.detail, "loopbackHandshakeDropped": failure.remote_stage == Some(Stage::HandshakeDropped)});
                return Self::hold_in_process(&me, attempt, status, commands).await;
            }
            Err(failure) => return Err(failure),
        };
        if !ddi::mounted(&device) {
            me.set("mounting_ddi", attempt, json!({"pairing": kind}));
            // Apple's signing server and a ~20 MB upload: bounded, so a stalled network cannot hold
            // the supervisor in mounting_ddi (Stop would end it, Restart would not).
            match tokio::time::timeout(DDI_MOUNT_TIMEOUT, ddi::mount(&mut device, &config.ddi_dir)).await {
                Ok(result) => result?,
                Err(_) => return Err(Failure::new(format!("mounting the developer disk image took over {} s", DDI_MOUNT_TIMEOUT.as_secs())).fix(DDI_TIMEOUT_FIX).code("ddi_timeout")),
            }
            drop(device);
            // The services list was fixed when the tunnel opened; a new one shows the mounted image.
            // It can take a moment to appear: up to three more tunnels, a second apart, before the
            // person is asked to restart the phone (which costs a passcode and a new signature).
            let mut tries = 0;
            loop {
                device = Device::open(config.device_address, &mut pairing, Duration::from_secs(20)).await?;
                if ddi::mounted(&device) { break; }
                tries += 1;
                if tries > 3 {
                    return Err(Failure::new("the developer disk image was installed but its services did not appear").fix("Restart the phone, then open Poki again."));
                }
                drop(device);
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        }
        let ios = device.ios_version().await.unwrap_or_default();
        if config.in_process {
            drop(device);
            return Self::hold_in_process(&me, attempt, json!({"pairing": kind, "ios": ios, "runner": "in-process"}), commands).await;
        }
        me.set("launching", attempt, json!({"pairing": kind, "ios": ios}));
        let bundle = launch::find_runner(&mut device, config.runner_bundle.as_deref()).await?;
        let mut session = launch::start(&mut device, &bundle, &ios).await?;
        let wda = SocketAddr::new(config.wda_host, config.wda_port);
        launch::wait_ready(&mut session, wda, PASSCODE_WAIT, Duration::from_secs(12), || {
            me.set("launching", attempt, json!({"pairing": kind, "ios": ios, "code": "passcode",
                "detail": "the runner has not answered for 12 s: iOS is probably asking for the passcode on the phone (once after a restart or a force quit); waiting up to 5 min"}));
        }).await?;
        me.set("running", attempt, json!({"pairing": kind, "ios": ios, "runner": bundle}));

        // Watch: a missed /status twice in a row, an ended session, or a restart command ends it.
        let mut misses = 0;
        let reason = loop {
            let changed = tokio::time::timeout(me.check_every, commands.changed()).await;
            if changed.is_ok() {
                match *commands.borrow_and_update() {
                    Command::Stop => break "stopped",
                    Command::Restart(_) => break "restart asked",
                    Command::Run => {}
                }
            }
            if session.is_finished() {
                break "the runner's test session ended";
            }
            if launch::status(wda, Duration::from_millis(1500)).await {
                misses = 0;
            } else {
                misses += 1;
                if misses >= me.misses_allowed {
                    break "the runner stopped answering";
                }
            }
        };
        session.abort();
        drop(device);
        me.set("launching", attempt, json!({"pairing": kind, "ios": ios, "detail": reason}));
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, mpsc};
    use std::thread;

    fn launcher(emit: impl Fn(Value) + Send + Sync + 'static) -> Arc<Launcher> {
        let config = serde_json::from_value(json!({"pairing_file": "", "in_process": true})).unwrap();
        Arc::new(Launcher::new(config, Box::new(emit)))
    }

    fn poison<T: Send>(mutex: &Mutex<T>) {
        thread::scope(|scope| {
            let holder = scope.spawn(|| {
                let _guard = mutex.lock().expect("mutex should start healthy");
                panic!("poison the mutex");
            });
            assert!(holder.join().is_err());
        });
    }

    #[test]
    fn status_remains_readable_and_writable_after_poisoning() {
        let launcher = launcher(|_| {});
        launcher.set("connecting", 1, json!({}));
        poison(&launcher.status);
        assert_eq!(launcher.status()["state"], "connecting");

        launcher.set("running", 2, json!({}));
        let status = launcher.status();
        assert_eq!(status["state"], "running");
        assert_eq!(status["attempt"], 2);
    }

    #[test]
    fn launcher_can_stop_and_start_after_thread_lock_poisoning() {
        let (failed, events) = mpsc::channel();
        let launcher = launcher(move |event| {
            if event["state"] == "failed" {
                let _ = failed.send(event);
            }
        });
        poison(&launcher.thread);
        launcher.stop();
        launcher.clone().start();
        let failure = events.recv_timeout(Duration::from_secs(5));
        launcher.stop();

        assert_eq!(failure.expect("launcher should report the missing pairing file")["code"], "pairing");
        assert_eq!(launcher.status()["state"], "idle");
    }
}
