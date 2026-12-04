use crate::dns::FakeIpPool;
use crate::pf::lookup_original_dst;
use std::collections::VecDeque;
use std::fs::File;
use std::io;
use std::net::SocketAddr;
use std::process::Command;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::watch;

#[derive(Clone, Debug)]
pub enum UpstreamKind {
    Http,
    Socks5,
}

#[derive(Clone, Debug)]
pub struct UpstreamProxy {
    pub kind: UpstreamKind,
    pub host: String,
    pub port: u16,
}

impl UpstreamProxy {
    pub fn display_url(&self) -> String {
        let scheme = match self.kind {
            UpstreamKind::Http => "http",
            UpstreamKind::Socks5 => "socks5",
        };
        format!("{}://{}:{}", scheme, self.host, self.port)
    }

    pub fn parse(raw: &str) -> Option<Self> {
        let s = raw.trim();
        if s.is_empty() || s.eq_ignore_ascii_case("auto") {
            return None;
        }
        let (kind, rest) = if let Some(r) = s.strip_prefix("socks5://").or_else(|| s.strip_prefix("socks5h://")) {
            (UpstreamKind::Socks5, r)
        } else if let Some(r) = s.strip_prefix("http://").or_else(|| s.strip_prefix("https://")) {
            (UpstreamKind::Http, r)
        } else {
            (UpstreamKind::Http, s)
        };
        let rest = rest.trim_end_matches('/');
        let (host, port_str) = rest.rsplit_once(':')?;
        let port: u16 = port_str.parse().ok()?;
        if host.is_empty() || port == 0 {
            return None;
        }
        Some(Self {
            kind,
            host: host.to_string(),
            port,
        })
    }
}

/// Detects the active macOS System Proxy via `scutil --proxy`.
pub fn detect_macos_system_proxy() -> Option<UpstreamProxy> {
    let out = Command::new("/usr/sbin/scutil").arg("--proxy").output().ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    let mut http_en = false;
    let mut http_host = String::new();
    let mut http_port: u16 = 0;

    let mut https_en = false;
    let mut https_host = String::new();
    let mut https_port: u16 = 0;

    let mut socks_en = false;
    let mut socks_host = String::new();
    let mut socks_port: u16 = 0;

    for line in text.lines() {
        let Some((k, v)) = line.split_once(':') else { continue };
        let key = k.trim();
        let val = v.trim();
        match key {
            "HTTPEnable" => http_en = val == "1",
            "HTTPProxy" => http_host = val.to_string(),
            "HTTPPort" => http_port = val.parse().unwrap_or(0),
            "HTTPSEnable" => https_en = val == "1",
            "HTTPSProxy" => https_host = val.to_string(),
            "HTTPSPort" => https_port = val.parse().unwrap_or(0),
            "SOCKSEnable" => socks_en = val == "1",
            "SOCKSProxy" => socks_host = val.to_string(),
            "SOCKSPort" => socks_port = val.parse().unwrap_or(0),
            _ => {}
        }
    }

    if https_en && !https_host.is_empty() && https_port > 0 {
        return Some(UpstreamProxy {
            kind: UpstreamKind::Http,
            host: https_host,
            port: https_port,
        });
    }
    if http_en && !http_host.is_empty() && http_port > 0 {
        return Some(UpstreamProxy {
            kind: UpstreamKind::Http,
            host: http_host,
            port: http_port,
        });
    }
    if socks_en && !socks_host.is_empty() && socks_port > 0 {
        return Some(UpstreamProxy {
            kind: UpstreamKind::Socks5,
            host: socks_host,
            port: socks_port,
        });
    }
    None
}

pub struct ProxyStats {
    pub active_connections: AtomicUsize,
    pub total_connections: AtomicU64,
    logs: Mutex<VecDeque<String>>,
    cached_auto: Mutex<(Option<Instant>, Option<UpstreamProxy>)>,
}

impl ProxyStats {
    pub fn new() -> Self {
        Self {
            active_connections: AtomicUsize::new(0),
            total_connections: AtomicU64::new(0),
            logs: Mutex::new(VecDeque::with_capacity(64)),
            cached_auto: Mutex::new((None, None)),
        }
    }

    pub fn push_log(&self, msg: String) {
        let secs = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_secs())
            .unwrap_or(0);
        let entry = format!("[{}] {}", secs, msg);
        eprintln!("{}", entry);
        if let Ok(mut q) = self.logs.lock() {
            if q.len() >= 50 {
                q.pop_front();
            }
            q.push_back(entry);
        }
    }

    pub fn recent_logs(&self) -> Vec<String> {
        self.logs
            .lock()
            .map(|q| q.iter().cloned().collect())
            .unwrap_or_default()
    }

    pub fn resolve_upstream(&self, configured: &str) -> Option<UpstreamProxy> {
        if let Some(manual) = UpstreamProxy::parse(configured) {
            return Some(manual);
        }
        // Cache `scutil --proxy` lookup for 3 seconds to keep overhead near zero.
        let mut guard = self.cached_auto.lock().ok()?;
        let fresh = guard
            .0
            .map(|t| t.elapsed() < Duration::from_secs(3))
            .unwrap_or(false);
        if !fresh {
            guard.1 = detect_macos_system_proxy();
            guard.0 = Some(Instant::now());
        }
        guard.1.clone()
    }
}

/// Runs the transparent TCP listener on `127.0.0.1:redir_port`.
pub async fn run_redir_server(
    listen_addr: &str,
    pool: Arc<RwLock<FakeIpPool>>,
    upstream_mode: Arc<RwLock<String>>,
    stats: Arc<ProxyStats>,
    mut shutdown: watch::Receiver<bool>,
) -> io::Result<()> {
    let pf_file = Arc::new(File::open("/dev/pf").map_err(|e| {
        io::Error::new(
            e.kind(),
            format!("failed to open /dev/pf (must run as root): {}", e),
        )
    })?);
    let listener = TcpListener::bind(listen_addr).await?;

    loop {
        tokio::select! {
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
            accepted = listener.accept() => {
                let (client, peer_addr) = match accepted {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                let local_addr = match client.local_addr() {
                    Ok(a) => a,
                    Err(_) => continue,
                };
                let pf = Arc::clone(&pf_file);
                let pool = Arc::clone(&pool);
                let upstream_mode = Arc::clone(&upstream_mode);
                let stats = Arc::clone(&stats);

                tokio::spawn(async move {
                    stats.active_connections.fetch_add(1, Ordering::Relaxed);
                    stats.total_connections.fetch_add(1, Ordering::Relaxed);
                    if let Err(e) = handle_connection(client, peer_addr, local_addr, pf, pool, upstream_mode, &stats).await {
                        stats.push_log(format!("ERR {}: {}", peer_addr, e));
                    }
                    stats.active_connections.fetch_sub(1, Ordering::Relaxed);
                });
            }
        }
    }
    Ok(())
}

async fn handle_connection(
    mut client: TcpStream,
    peer_addr: SocketAddr,
    local_addr: SocketAddr,
    pf_file: Arc<File>,
    pool: Arc<RwLock<FakeIpPool>>,
    upstream_mode: Arc<RwLock<String>>,
    stats: &ProxyStats,
) -> io::Result<()> {
    let _ = client.set_nodelay(true);

    let (SocketAddr::V4(peer_v4), SocketAddr::V4(local_v4)) = (peer_addr, local_addr) else {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "IPv4 only"));
    };

    let orig_dst = lookup_original_dst(&pf_file, peer_v4, local_v4)?;
    let target_host = pool
        .read()
        .ok()
        .and_then(|p| p.lookup_domain(*orig_dst.ip()))
        .unwrap_or_else(|| orig_dst.ip().to_string());
    let target_port = orig_dst.port();

    let configured_upstream = upstream_mode
        .read()
        .map(|s| s.clone())
        .unwrap_or_else(|_| "auto".to_string());
    let upstream = stats.resolve_upstream(&configured_upstream).ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotConnected,
            "no upstream proxy configured or detected from macOS System Proxy",
        )
    })?;

    stats.push_log(format!(
        "{}:{} -> {}",
        target_host,
        target_port,
        upstream.display_url()
    ));

    let mut remote = tokio::time::timeout(
        Duration::from_secs(10),
        TcpStream::connect((upstream.host.as_str(), upstream.port)),
    )
    .await
    .map_err(|_| io::Error::new(io::ErrorKind::TimedOut, "upstream proxy connect timeout"))??;
    let _ = remote.set_nodelay(true);

    match upstream.kind {
        UpstreamKind::Http => {
            handshake_http_connect(&mut remote, &target_host, target_port).await?;
        }
        UpstreamKind::Socks5 => {
            handshake_socks5(&mut remote, &target_host, target_port).await?;
        }
    }

    let _ = tokio::io::copy_bidirectional(&mut client, &mut remote).await;
    Ok(())
}

async fn handshake_http_connect(
    stream: &mut TcpStream,
    host: &str,
    port: u16,
) -> io::Result<()> {
    let req = format!(
        "CONNECT {host}:{port} HTTP/1.1\r\nHost: {host}:{port}\r\nProxy-Connection: Keep-Alive\r\n\r\n"
    );
    stream.write_all(req.as_bytes()).await?;

    let mut resp = Vec::with_capacity(256);
    let mut byte = [0u8; 1];
    while resp.len() < 4096 {
        let n = stream.read(&mut byte).await?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "upstream proxy closed during CONNECT",
            ));
        }
        resp.push(byte[0]);
        if resp.ends_with(b"\r\n\r\n") {
            break;
        }
    }

    let first_line = String::from_utf8_lossy(&resp)
        .lines()
        .next()
        .unwrap_or("")
        .to_string();
    if !first_line.contains(" 200") {
        return Err(io::Error::new(
            io::ErrorKind::ConnectionRefused,
            format!("HTTP CONNECT rejected: {}", first_line),
        ));
    }
    Ok(())
}

async fn handshake_socks5(stream: &mut TcpStream, host: &str, port: u16) -> io::Result<()> {
    // 1. Greeting: VER=5, NMETHODS=1, NO AUTH (0x00)
    stream.write_all(&[0x05, 0x01, 0x00]).await?;
    let mut greet = [0u8; 2];
    stream.read_exact(&mut greet).await?;
    if greet != [0x05, 0x00] {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            format!("SOCKS5 greeting rejected: {:?}", greet),
        ));
    }

    // 2. CONNECT request with ATYP=0x03 (domain name)
    let host_bytes = host.as_bytes();
    if host_bytes.len() > 255 {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "domain too long"));
    }
    let mut req = Vec::with_capacity(7 + host_bytes.len());
    req.extend_from_slice(&[0x05, 0x01, 0x00, 0x03, host_bytes.len() as u8]);
    req.extend_from_slice(host_bytes);
    req.extend_from_slice(&port.to_be_bytes());
    stream.write_all(&req).await?;

    // 3. Read reply header
    let mut hdr = [0u8; 4];
    stream.read_exact(&mut hdr).await?;
    if hdr[0] != 0x05 || hdr[1] != 0x00 {
        return Err(io::Error::new(
            io::ErrorKind::ConnectionRefused,
            format!("SOCKS5 CONNECT failed, REP=0x{:02x}", hdr[1]),
        ));
    }
    // Consume BND.ADDR + BND.PORT
    match hdr[3] {
        0x01 => {
            let mut skip = [0u8; 6];
            stream.read_exact(&mut skip).await?;
        }
        0x03 => {
            let mut len = [0u8; 1];
            stream.read_exact(&mut len).await?;
            let mut skip = vec![0u8; len[0] as usize + 2];
            stream.read_exact(&mut skip).await?;
        }
        0x04 => {
            let mut skip = [0u8; 18];
            stream.read_exact(&mut skip).await?;
        }
        other => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("SOCKS5 unknown ATYP=0x{:02x}", other),
            ));
        }
    }
    Ok(())
}
