use crate::dns::FAKE_IP_CIDR;
use std::fs;
use std::io::{self, Write};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::io::AsRawFd;
use std::path::Path;
use std::process::{Command, Stdio};

pub const PF_ANCHOR: &str = "com.apple/gemiproxy";
const RESOLVER_DIR: &str = "/etc/resolver";
const RESOLVER_MARKER: &str = "# managed by GemiProxy";

/// Tracks active pf token and created /etc/resolver files for clean teardown.
#[derive(Default)]
pub struct SystemNetGuard {
    pf_token: Option<String>,
    resolver_files: Vec<String>,
}

impl SystemNetGuard {
    /// Applies non-invasive pf sub-anchor rules and per-domain /etc/resolver entries.
    pub fn activate(&mut self, domains: &[String], dns_port: u16, redir_port: u16) -> io::Result<()> {
        // 1. Verify default com.apple/* anchor exists in user's pf setup.
        if let Ok(out) = Command::new("/sbin/pfctl").args(["-s", "Anchors"]).output() {
            let stdout = String::from_utf8_lossy(&out.stdout);
            if !stdout.contains("com.apple") {
                return Err(io::Error::new(
                    io::ErrorKind::Unsupported,
                    "macOS /etc/pf.conf does not include com.apple/* anchor; refusing to modify user pf.conf",
                ));
            }
        }

        // 2. Load rules into isolated sub-anchor com.apple/gemiproxy (never edits /etc/pf.conf).
        let rules = format!(
            "rdr pass on lo0 inet proto tcp from any to {cidr} -> 127.0.0.1 port {redir}\n\
             pass out on ! lo0 route-to (lo0 127.0.0.1) inet proto tcp from ! 127.0.0.1 to {cidr} keep state\n",
            cidr = FAKE_IP_CIDR,
            redir = redir_port,
        );

        let mut child = Command::new("/sbin/pfctl")
            .args(["-a", PF_ANCHOR, "-f", "-"])
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()?;

        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(rules.as_bytes())?;
        }
        let out = child.wait_with_output()?;
        if !out.status.success() {
            let err = String::from_utf8_lossy(&out.stderr);
            return Err(io::Error::new(
                io::ErrorKind::Other,
                format!("pfctl failed to load anchor: {}", err.trim()),
            ));
        }

        // 3. Reference-counted pf enable (-E) so we never disable user's own pf on exit.
        if self.pf_token.is_none() {
            let out = Command::new("/sbin/pfctl").arg("-E").output()?;
            let combined = format!(
                "{}\n{}",
                String::from_utf8_lossy(&out.stdout),
                String::from_utf8_lossy(&out.stderr)
            );
            for line in combined.lines() {
                if let Some(rest) = line.strip_prefix("Token :") {
                    self.pf_token = Some(rest.trim().to_string());
                    break;
                }
            }
        }

        // 4. Write /etc/resolver/<domain> for each configured domain.
        fs::create_dir_all(RESOLVER_DIR)?;
        self.remove_managed_resolvers();
        let mut seen = std::collections::HashSet::new();
        for domain in domains {
            let clean = sanitize_domain(domain);
            if clean.is_empty() || !seen.insert(clean.clone()) {
                continue;
            }
            let path = format!("{}/{}", RESOLVER_DIR, clean);
            let content = format!(
                "{}\nnameserver 127.0.0.1\nport {}\n",
                RESOLVER_MARKER, dns_port
            );
            fs::write(&path, content)?;
            self.resolver_files.push(path);
        }

        // 5. Add 198.19.200.0/24 to macOS System Proxy bypass list so NWConnection
        //    connects directly to Fake-IP (intercepted by pf -> gemiproxyd -> real domain)
        //    instead of sending `CONNECT 198.19.200.x:443` to the upstream HTTP proxy.
        add_fake_ip_to_proxy_bypass();

        flush_macos_dns_cache();
        Ok(())
    }

    /// Cleanly removes our pf sub-anchor, releases our pf token, and deletes our /etc/resolver files.
    pub fn deactivate(&mut self) {
        let _ = Command::new("/sbin/pfctl")
            .args(["-a", PF_ANCHOR, "-F", "all"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();

        if let Some(token) = self.pf_token.take() {
            let _ = Command::new("/sbin/pfctl")
                .args(["-X", &token])
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status();
        }

        self.remove_managed_resolvers();
        remove_fake_ip_from_proxy_bypass();
        flush_macos_dns_cache();
    }

    fn remove_managed_resolvers(&mut self) {
        for path in self.resolver_files.drain(..) {
            if let Ok(content) = fs::read_to_string(&path) {
                if content.contains(RESOLVER_MARKER) {
                    let _ = fs::remove_file(&path);
                }
            }
        }
    }
}

/// Static cleanup helper (used by `--clean` or startup recovery after a hard crash).
pub fn force_cleanup_all() {
    let _ = Command::new("/sbin/pfctl")
        .args(["-a", PF_ANCHOR, "-F", "all"])
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();

    if let Ok(entries) = fs::read_dir(RESOLVER_DIR) {
        for entry in entries.flatten() {
            let path = entry.path();
            if path.is_file() {
                if let Ok(content) = fs::read_to_string(&path) {
                    if content.contains(RESOLVER_MARKER) {
                        let _ = fs::remove_file(&path);
                    }
                }
            }
        }
    }
    remove_fake_ip_from_proxy_bypass();
    flush_macos_dns_cache();
}

fn list_network_services() -> Vec<String> {
    let Ok(out) = Command::new("/usr/sbin/networksetup")
        .arg("-listallnetworkservices")
        .output()
    else {
        return Vec::new();
    };
    String::from_utf8_lossy(&out.stdout)
        .lines()
        .skip(1) // skip header line
        .map(|s| s.trim())
        .filter(|s| !s.is_empty() && !s.starts_with('*'))
        .map(|s| s.to_string())
        .collect()
}

fn get_bypass_domains(service: &str) -> Vec<String> {
    let Ok(out) = Command::new("/usr/sbin/networksetup")
        .args(["-getproxybypassdomains", service])
        .output()
    else {
        return Vec::new();
    };
    let text = String::from_utf8_lossy(&out.stdout);
    if text
        .to_ascii_lowercase()
        .contains("there aren't any bypass domains")
    {
        return Vec::new();
    }
    text.lines()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty() && !s.contains(' '))
        .collect()
}

fn add_fake_ip_to_proxy_bypass() {
    for svc in list_network_services() {
        let mut list = get_bypass_domains(&svc);
        if list.iter().any(|d| d == FAKE_IP_CIDR) {
            continue;
        }
        list.push(FAKE_IP_CIDR.to_string());
        let mut cmd = Command::new("/usr/sbin/networksetup");
        cmd.arg("-setproxybypassdomains").arg(&svc);
        for d in &list {
            cmd.arg(d);
        }
        let _ = cmd.stdout(Stdio::null()).stderr(Stdio::null()).status();
    }
}

fn remove_fake_ip_from_proxy_bypass() {
    for svc in list_network_services() {
        let list = get_bypass_domains(&svc);
        if !list.iter().any(|d| d == FAKE_IP_CIDR) {
            continue;
        }
        let filtered: Vec<String> = list.into_iter().filter(|d| d != FAKE_IP_CIDR).collect();
        let mut cmd = Command::new("/usr/sbin/networksetup");
        cmd.arg("-setproxybypassdomains").arg(&svc);
        if filtered.is_empty() {
            cmd.arg("Empty");
        } else {
            for d in &filtered {
                cmd.arg(d);
            }
        }
        let _ = cmd.stdout(Stdio::null()).stderr(Stdio::null()).status();
    }
}

fn sanitize_domain(domain: &str) -> String {
    let trimmed = domain
        .trim()
        .trim_start_matches("*.")
        .trim_start_matches('.')
        .trim_end_matches('.')
        .to_ascii_lowercase();
    trimmed
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '.' || *c == '-')
        .collect()
}

fn flush_macos_dns_cache() {
    if Path::new("/usr/bin/dscacheutil").exists() {
        let _ = Command::new("/usr/bin/dscacheutil")
            .arg("-flushcache")
            .status();
    }
    if Path::new("/usr/bin/killall").exists() {
        let _ = Command::new("/usr/bin/killall")
            .args(["-HUP", "mDNSResponder"])
            .status();
    }
}

// ============================================================================
// macOS /dev/pf DIOCNATLOOK (original destination lookup for redirected TCP)
// ============================================================================

/// Exact macOS XNU `struct pfioc_natlook` layout (84 bytes).
#[repr(C)]
#[derive(Clone, Copy)]
struct PfAddr {
    addr: [u8; 16],
}

#[repr(C)]
#[derive(Clone, Copy)]
struct PfStateXport {
    port: u16, // network byte order (big-endian)
    _pad: u16,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct PfiocNatlook {
    saddr: PfAddr,
    daddr: PfAddr,
    rsaddr: PfAddr,
    rdaddr: PfAddr,
    sxport: PfStateXport,
    dxport: PfStateXport,
    rsxport: PfStateXport,
    rdxport: PfStateXport,
    af: u8,
    proto: u8,
    proto_variant: u8,
    direction: u8,
}

// _IOWR('D', 23, struct pfioc_natlook) = 0xC0000000 | (84 << 16) | ('D' << 8) | 23 = 0xC0544417
const DIOCNATLOOK: libc::c_ulong = 0xC054_4417;
const PF_IN: u8 = 1;
const PF_OUT: u8 = 2;

/// Queries macOS `/dev/pf` via `DIOCNATLOOK` to recover the original destination IPv4:port
/// before `pf` redirected the connection to `127.0.0.1:redir_port`.
pub fn lookup_original_dst(
    pf_file: &fs::File,
    peer: SocketAddrV4,
    local: SocketAddrV4,
) -> io::Result<SocketAddrV4> {
    assert_eq!(std::mem::size_of::<PfiocNatlook>(), 84);

    for direction in [PF_OUT, PF_IN] {
        let mut nl = PfiocNatlook {
            saddr: PfAddr { addr: [0u8; 16] },
            daddr: PfAddr { addr: [0u8; 16] },
            rsaddr: PfAddr { addr: [0u8; 16] },
            rdaddr: PfAddr { addr: [0u8; 16] },
            sxport: PfStateXport {
                port: peer.port().to_be(),
                _pad: 0,
            },
            dxport: PfStateXport {
                port: local.port().to_be(),
                _pad: 0,
            },
            rsxport: PfStateXport { port: 0, _pad: 0 },
            rdxport: PfStateXport { port: 0, _pad: 0 },
            af: libc::AF_INET as u8,
            proto: libc::IPPROTO_TCP as u8,
            proto_variant: 0,
            direction,
        };
        nl.saddr.addr[..4].copy_from_slice(&peer.ip().octets());
        nl.daddr.addr[..4].copy_from_slice(&local.ip().octets());

        let ret = unsafe { libc::ioctl(pf_file.as_raw_fd(), DIOCNATLOOK as _, &mut nl) };
        if ret == 0 {
            let orig_ip = Ipv4Addr::new(
                nl.rdaddr.addr[0],
                nl.rdaddr.addr[1],
                nl.rdaddr.addr[2],
                nl.rdaddr.addr[3],
            );
            let orig_port = u16::from_be(nl.rdxport.port);
            return Ok(SocketAddrV4::new(orig_ip, orig_port));
        }
    }

    Err(io::Error::last_os_error())
}
