use crate::dns::{run_dns_server, FakeIpPool, FakeIpSubnet};
use crate::pf::{
    collect_occupied_cidrs, select_best_fake_ip_subnet, select_best_subnet_from_occupied,
    Ipv4Cidr, SystemNetGuard,
};
use crate::proxy::{run_redir_server, ProxyStats};
use serde::{Deserialize, Serialize};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, RwLock};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixListener;
use tokio::sync::{watch, Mutex};
use tokio::task::JoinHandle;

pub const SOCKET_PATH: &str = "/var/run/gemiproxyd.sock";
pub const DEFAULT_DNS_PORT: u16 = 1053;
pub const DEFAULT_REDIR_PORT: u16 = 17892;

#[derive(Deserialize)]
#[serde(tag = "cmd", rename_all = "snake_case")]
enum Request {
    Status,
    Enable {
        upstream: Option<String>,
        domains: Option<Vec<String>>,
    },
    Disable,
    SetConfig {
        upstream: Option<String>,
        domains: Option<Vec<String>>,
    },
}

#[derive(Serialize)]
struct Response {
    ok: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<String>,
    enabled: bool,
    upstream_mode: String,
    resolved_upstream: Option<String>,
    fake_ip_cidr: String,
    domains: Vec<String>,
    active_connections: usize,
    total_connections: u64,
    recent_logs: Vec<String>,
}

pub struct DaemonController {
    enabled: bool,
    domains: Vec<String>,
    upstream_mode: Arc<RwLock<String>>,
    pool: Arc<RwLock<FakeIpPool>>,
    stats: Arc<ProxyStats>,
    net_guard: SystemNetGuard,
    shutdown_tx: Option<watch::Sender<bool>>,
    tasks: Vec<JoinHandle<()>>,
}

impl DaemonController {
    pub fn new() -> Self {
        Self {
            enabled: false,
            domains: vec![
                "googleapis.com".to_string(),
                "google.com".to_string(),
                "googleusercontent.com".to_string(),
                "gstatic.com".to_string(),
            ],
            upstream_mode: Arc::new(RwLock::new("auto".to_string())),
            pool: Arc::new(RwLock::new(FakeIpPool::new())),
            stats: Arc::new(ProxyStats::new()),
            net_guard: SystemNetGuard::default(),
            shutdown_tx: None,
            tasks: Vec::new(),
        }
    }

    pub async fn enable(
        &mut self,
        upstream: Option<String>,
        domains: Option<Vec<String>>,
    ) -> Result<(), String> {
        if let Some(u) = upstream {
            if let Ok(mut guard) = self.upstream_mode.write() {
                *guard = u;
            }
        }
        if let Some(d) = domains {
            if !d.is_empty() {
                self.domains = d;
            }
        }
        if self.enabled {
            // Re-apply resolver/pf in case domains changed, preserving non-conflicting subnet.
            let chosen = select_best_fake_ip_subnet(Some(self.current_subnet()));
            if let Ok(mut p) = self.pool.write() {
                p.set_subnet(chosen);
            }
            self.net_guard
                .activate(&self.domains, DEFAULT_DNS_PORT, DEFAULT_REDIR_PORT, chosen)
                .map_err(|e| e.to_string())?;
            return Ok(());
        }

        let chosen = select_best_fake_ip_subnet(None);
        if let Ok(mut p) = self.pool.write() {
            p.set_subnet(chosen);
        }

        let (tx, rx) = watch::channel(false);
        let dns_addr = format!("127.0.0.1:{}", DEFAULT_DNS_PORT);
        let redir_addr = format!("127.0.0.1:{}", DEFAULT_REDIR_PORT);

        // Bind sockets first before installing pf/resolver rules so failures leave zero side effects.
        let pool_dns = Arc::clone(&self.pool);
        let rx_dns = rx.clone();
        let stats_dns = Arc::clone(&self.stats);
        let dns_task = tokio::spawn(async move {
            if let Err(e) = run_dns_server(&dns_addr, pool_dns, rx_dns).await {
                stats_dns.push_log(format!("DNS error: {}", e));
            }
        });

        let pool_redir = Arc::clone(&self.pool);
        let upstream_redir = Arc::clone(&self.upstream_mode);
        let stats_redir = Arc::clone(&self.stats);
        let redir_task = tokio::spawn(async move {
            if let Err(e) = run_redir_server(&redir_addr, pool_redir, upstream_redir, stats_redir.clone(), rx).await {
                stats_redir.push_log(format!("Redir error: {}", e));
            }
        });

        if let Err(e) = self.net_guard.activate(
            &self.domains,
            DEFAULT_DNS_PORT,
            DEFAULT_REDIR_PORT,
            chosen,
        ) {
            let _ = tx.send(true);
            dns_task.abort();
            redir_task.abort();
            return Err(e.to_string());
        }

        self.shutdown_tx = Some(tx);
        self.tasks = vec![dns_task, redir_task];
        self.enabled = true;
        self.stats.push_log(format!(
            "ENABLED fake_ip={} domains={:?} upstream={}",
            chosen.cidr(),
            self.domains,
            self.current_upstream_mode()
        ));
        Ok(())
    }

    pub async fn disable(&mut self) {
        if !self.enabled {
            return;
        }
        self.net_guard.deactivate();
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(true);
        }
        for t in self.tasks.drain(..) {
            t.abort();
        }
        if let Ok(mut p) = self.pool.write() {
            p.clear();
        }
        self.enabled = false;
        self.stats.push_log("DISABLED".to_string());
    }

    pub async fn set_config(
        &mut self,
        upstream: Option<String>,
        domains: Option<Vec<String>>,
    ) -> Result<(), String> {
        if let Some(u) = upstream {
            if let Ok(mut guard) = self.upstream_mode.write() {
                *guard = u;
            }
        }
        if let Some(d) = domains {
            if !d.is_empty() {
                self.domains = d;
                if self.enabled {
                    let current = self.current_subnet();
                    self.net_guard
                        .activate(&self.domains, DEFAULT_DNS_PORT, DEFAULT_REDIR_PORT, current)
                        .map_err(|e| e.to_string())?;
                }
            }
        }
        Ok(())
    }

    pub fn is_enabled(&self) -> bool {
        self.enabled
    }

    pub fn current_subnet(&self) -> FakeIpSubnet {
        self.pool
            .read()
            .map(|p| p.subnet())
            .unwrap_or(crate::dns::CANDIDATE_SUBNETS[0])
    }

    /// Checks whether the active Fake-IP subnet now conflicts with newly added interfaces/routes
    /// (e.g. VPN connected or Wi-Fi switched) and hot-switches to a clean subnet if needed.
    pub fn reconcile_subnet_with_occupied(&mut self, occupied: &[Ipv4Cidr]) {
        if !self.enabled {
            return;
        }
        let current = self.current_subnet();
        let best = select_best_subnet_from_occupied(Some(current), occupied);
        if best == current {
            return;
        }

        match self.net_guard.update_subnet(best, DEFAULT_REDIR_PORT) {
            Ok(()) => {
                if let Ok(mut p) = self.pool.write() {
                    p.set_subnet(best);
                }
                self.stats.push_log(format!(
                    "AUTO-SWITCH fake_ip {} -> {} (route conflict avoided)",
                    current.cidr(),
                    best.cidr()
                ));
            }
            Err(e) => {
                self.stats.push_log(format!(
                    "AUTO-SWITCH failed ({} -> {}): {}",
                    current.cidr(),
                    best.cidr(),
                    e
                ));
            }
        }
    }

    fn current_upstream_mode(&self) -> String {
        self.upstream_mode
            .read()
            .map(|s| s.clone())
            .unwrap_or_else(|_| "auto".to_string())
    }

    fn status_response(&self, ok: bool, error: Option<String>) -> Response {
        let mode = self.current_upstream_mode();
        let resolved = self.stats.resolve_upstream(&mode).map(|u| u.display_url());
        Response {
            ok,
            error,
            enabled: self.enabled,
            upstream_mode: mode,
            resolved_upstream: resolved,
            fake_ip_cidr: self.current_subnet().cidr(),
            domains: self.domains.clone(),
            active_connections: self.stats.active_connections.load(Ordering::Relaxed),
            total_connections: self.stats.total_connections.load(Ordering::Relaxed),
            recent_logs: self.stats.recent_logs(),
        }
    }
}

pub async fn run_ipc_server(ctrl: Arc<Mutex<DaemonController>>) -> std::io::Result<()> {
    if Path::new(SOCKET_PATH).exists() {
        let _ = fs::remove_file(SOCKET_PATH);
    }
    let listener = UnixListener::bind(SOCKET_PATH)?;
    // Allow unprivileged menu bar app to communicate with the root daemon.
    fs::set_permissions(SOCKET_PATH, fs::Permissions::from_mode(0o666))?;

    loop {
        let (stream, _) = listener.accept().await?;
        let ctrl = Arc::clone(&ctrl);
        tokio::spawn(async move {
            let (reader, mut writer) = stream.into_split();
            let mut lines = BufReader::new(reader).lines();
            while let Ok(Some(line)) = lines.next_line().await {
                let line = line.trim();
                if line.is_empty() {
                    continue;
                }
                let resp = match serde_json::from_str::<Request>(line) {
                    Ok(Request::Status) => {
                        let guard = ctrl.lock().await;
                        guard.status_response(true, None)
                    }
                    Ok(Request::Enable { upstream, domains }) => {
                        let mut guard = ctrl.lock().await;
                        match guard.enable(upstream, domains).await {
                            Ok(()) => guard.status_response(true, None),
                            Err(e) => guard.status_response(false, Some(e)),
                        }
                    }
                    Ok(Request::Disable) => {
                        let mut guard = ctrl.lock().await;
                        guard.disable().await;
                        guard.status_response(true, None)
                    }
                    Ok(Request::SetConfig { upstream, domains }) => {
                        let mut guard = ctrl.lock().await;
                        match guard.set_config(upstream, domains).await {
                            Ok(()) => guard.status_response(true, None),
                            Err(e) => guard.status_response(false, Some(e)),
                        }
                    }
                    Err(e) => {
                        let guard = ctrl.lock().await;
                        guard.status_response(false, Some(format!("invalid request: {}", e)))
                    }
                };
                if let Ok(mut out) = serde_json::to_string(&resp) {
                    out.push('\n');
                    let _ = writer.write_all(out.as_bytes()).await;
                }
            }
        });
    }
}

/// Periodically checks whether the active Fake-IP subnet conflicts with newly added
/// network interfaces or routes (e.g. VPN connected or Wi-Fi changed) and hot-switches if needed.
/// Completely idle (zero subprocess spawns) when GemiProxy is disabled.
pub async fn run_conflict_watchdog(ctrl: Arc<Mutex<DaemonController>>) {
    let mut interval = tokio::time::interval(std::time::Duration::from_secs(15));
    interval.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    interval.tick().await; // initial tick already covered by enable()

    loop {
        interval.tick().await;
        let is_enabled = {
            let guard = ctrl.lock().await;
            guard.is_enabled()
        };
        if !is_enabled {
            continue;
        }
        let Ok(occupied) = tokio::task::spawn_blocking(collect_occupied_cidrs).await else {
            continue;
        };
        let mut guard = ctrl.lock().await;
        guard.reconcile_subnet_with_occupied(&occupied);
    }
}
