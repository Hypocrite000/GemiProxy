use crate::dns::{FakeIpSubnet, CANDIDATE_SUBNETS, FALLBACK_SUBNET};
use std::fs;
use std::io::{self, Write};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::os::unix::io::AsRawFd;
use std::path::Path;
use std::process::{Command, Stdio};

pub const PF_ANCHOR: &str = "com.apple/gemiproxy";
const RESOLVER_DIR: &str = "/etc/resolver";
const RESOLVER_MARKER: &str = "# managed by GemiProxy";

/// Tracks active pf token, active Fake-IP CIDR, and created /etc/resolver files for clean teardown.
#[derive(Default)]
pub struct SystemNetGuard {
    pf_token: Option<String>,
    active_cidr: Option<String>,
    resolver_files: Vec<String>,
}

impl SystemNetGuard {
    /// Applies non-invasive pf sub-anchor rules and per-domain /etc/resolver entries.
    pub fn activate(
        &mut self,
        domains: &[String],
        dns_port: u16,
        redir_port: u16,
        subnet: FakeIpSubnet,
    ) -> io::Result<()> {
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
        let cidr = subnet.cidr();
        load_pf_anchor_rules(&cidr, redir_port)?;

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

        // 5. Keep macOS System Proxy bypass list in sync with the active Fake-IP CIDR
        //    (belt-and-suspenders on top of RFC 1918 default bypass, and essential on fallback).
        if let Some(prev) = self.active_cidr.as_deref() {
            if prev != cidr {
                remove_cidrs_from_proxy_bypass(&[prev]);
            }
        }
        add_cidr_to_proxy_bypass(&cidr);
        self.active_cidr = Some(cidr);

        flush_macos_dns_cache();
        Ok(())
    }

    /// Hot-switches the Fake-IP subnet in pf and proxy bypass without rewriting /etc/resolver.
    pub fn update_subnet(&mut self, subnet: FakeIpSubnet, redir_port: u16) -> io::Result<()> {
        let cidr = subnet.cidr();
        load_pf_anchor_rules(&cidr, redir_port)?;

        if let Some(prev) = self.active_cidr.as_deref() {
            if prev != cidr {
                remove_cidrs_from_proxy_bypass(&[prev]);
            }
        }
        add_cidr_to_proxy_bypass(&cidr);
        self.active_cidr = Some(cidr);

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
        if let Some(cidr) = self.active_cidr.take() {
            remove_cidrs_from_proxy_bypass(&[cidr.as_str()]);
        }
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
    let all_managed: Vec<String> = CANDIDATE_SUBNETS
        .iter()
        .chain(std::iter::once(&FALLBACK_SUBNET))
        .map(|s| s.cidr())
        .collect();
    let refs: Vec<&str> = all_managed.iter().map(|s| s.as_str()).collect();
    remove_cidrs_from_proxy_bypass(&refs);
    flush_macos_dns_cache();
}

fn load_pf_anchor_rules(cidr: &str, redir_port: u16) -> io::Result<()> {
    let rules = format!(
        "rdr pass on lo0 inet proto tcp from any to {cidr} -> 127.0.0.1 port {redir}\n\
         pass out on ! lo0 route-to (lo0 127.0.0.1) inet proto tcp from ! 127.0.0.1 to {cidr} keep state\n",
        cidr = cidr,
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
    Ok(())
}

// ============================================================================
// Automatic Fake-IP Subnet Selection & Conflict Detection
// ============================================================================

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Ipv4Cidr {
    pub network: u32,
    pub mask: u32,
}

impl Ipv4Cidr {
    pub fn from_ip_mask(ip: u32, mask: u32) -> Self {
        Self {
            network: ip & mask,
            mask,
        }
    }

    pub fn from_ip_prefix(ip: Ipv4Addr, prefix_len: u8) -> Self {
        let mask = if prefix_len == 0 {
            0
        } else if prefix_len >= 32 {
            u32::MAX
        } else {
            u32::MAX << (32 - prefix_len)
        };
        Self::from_ip_mask(u32::from(ip), mask)
    }

    pub fn from_fake_subnet(subnet: FakeIpSubnet) -> Self {
        Self {
            network: subnet.network_u32(),
            mask: subnet.mask_u32(),
        }
    }

    /// Returns true if the two CIDRs share at least one IPv4 address.
    pub fn overlaps(&self, other: &Self) -> bool {
        let common_mask = self.mask & other.mask;
        (self.network & common_mask) == (other.network & common_mask)
    }
}

/// Collects all occupied IPv4 CIDRs from active network interfaces (`getifaddrs`)
/// and non-default IPv4 routes (`netstat -rn -f inet`).
pub fn collect_occupied_cidrs() -> Vec<Ipv4Cidr> {
    let mut cidrs = collect_interface_cidrs();
    cidrs.extend(collect_route_cidrs());
    cidrs
}

/// Selects the best non-conflicting Fake-IP `/24` subnet from `CANDIDATE_SUBNETS`.
/// - Keeps `current` if it is already an RFC 1918 subnet and does not conflict.
/// - Otherwise picks the highest-priority non-conflicting RFC 1918 candidate.
/// - Falls back to `FALLBACK_SUBNET` (`198.19.200.0/24`) only if all RFC 1918 candidates conflict.
pub fn select_best_subnet_from_occupied(
    current: Option<FakeIpSubnet>,
    occupied: &[Ipv4Cidr],
) -> FakeIpSubnet {
    let conflicts = |subnet: FakeIpSubnet| {
        let cand = Ipv4Cidr::from_fake_subnet(subnet);
        occupied.iter().any(|o| cand.overlaps(o))
    };

    if let Some(cur) = current {
        if cur.is_rfc1918() && !conflicts(cur) {
            return cur;
        }
    }

    for &cand in CANDIDATE_SUBNETS {
        if !conflicts(cand) {
            return cand;
        }
    }

    FALLBACK_SUBNET
}

pub fn select_best_fake_ip_subnet(current: Option<FakeIpSubnet>) -> FakeIpSubnet {
    let occupied = collect_occupied_cidrs();
    select_best_subnet_from_occupied(current, &occupied)
}

fn collect_interface_cidrs() -> Vec<Ipv4Cidr> {
    let mut result = Vec::new();
    let mut ifap: *mut libc::ifaddrs = std::ptr::null_mut();
    if unsafe { libc::getifaddrs(&mut ifap) } != 0 || ifap.is_null() {
        return result;
    }

    let mut cur = ifap;
    while !cur.is_null() {
        let ifa = unsafe { &*cur };
        cur = ifa.ifa_next;

        let flags = ifa.ifa_flags as i32;
        if (flags & libc::IFF_UP) == 0 || (flags & libc::IFF_LOOPBACK) != 0 {
            continue;
        }
        if ifa.ifa_addr.is_null() {
            continue;
        }
        let family = unsafe { (*ifa.ifa_addr).sa_family } as i32;
        if family != libc::AF_INET {
            continue;
        }

        let sin = unsafe { &*(ifa.ifa_addr as *const libc::sockaddr_in) };
        let ip = u32::from_be(sin.sin_addr.s_addr);
        if ip == 0 || (ip >> 24) == 127 {
            continue;
        }

        let mask = if !ifa.ifa_netmask.is_null() {
            let mask_sin = unsafe { &*(ifa.ifa_netmask as *const libc::sockaddr_in) };
            let m = u32::from_be(mask_sin.sin_addr.s_addr);
            if m == 0 { u32::MAX } else { m }
        } else {
            u32::MAX
        };

        // Skip overly broad catch-all masks (< /8) such as 0.0.0.0/0 or 0.0.0.0/1
        if mask.count_ones() < 8 {
            continue;
        }

        result.push(Ipv4Cidr::from_ip_mask(ip, mask));
    }

    unsafe { libc::freeifaddrs(ifap) };
    result
}

fn collect_route_cidrs() -> Vec<Ipv4Cidr> {
    let Ok(out) = Command::new("/usr/sbin/netstat")
        .args(["-rn", "-f", "inet"])
        .output()
    else {
        return Vec::new();
    };
    let text = String::from_utf8_lossy(&out.stdout);
    parse_netstat_inet_routes(&text)
}

fn parse_netstat_inet_routes(output: &str) -> Vec<Ipv4Cidr> {
    let mut cidrs = Vec::new();
    let mut in_table = false;

    for line in output.lines() {
        let trimmed = line.trim();
        if trimmed.starts_with("Internet6:") {
            break;
        }
        if trimmed.starts_with("Destination") {
            in_table = true;
            continue;
        }
        if !in_table || trimmed.is_empty() {
            continue;
        }

        let mut parts = trimmed.split_whitespace();
        let Some(dest) = parts.next() else { continue };
        let Some(_gateway) = parts.next() else { continue };
        let Some(flags) = parts.next() else { continue };

        let is_host = flags.contains('H');
        if let Some(cidr) = parse_bsd_route_cidr(dest, is_host) {
            cidrs.push(cidr);
        }
    }

    cidrs
}

/// Parses macOS/BSD `netstat -rn -f inet` destination column entries such as:
/// `10`, `10.73.166/24`, `172.16`, `172.16/12`, `192.168.10`, `192.168.10.4`.
/// Ignores `default`, split-default (`< /8` like `0/1`, `128.0/1`), loopback (`127/8`),
/// unspecified (`0/8`), and multicast/broadcast (`>= 224.0.0.0`).
fn parse_bsd_route_cidr(dest: &str, is_host: bool) -> Option<Ipv4Cidr> {
    if dest == "default" {
        return None;
    }

    let (addr_part, explicit_prefix) = match dest.split_once('/') {
        Some((a, p)) => (a, Some(p.parse::<u8>().ok()?)),
        None => (dest, None),
    };

    let mut octets = [0u8; 4];
    let mut count = 0usize;
    for seg in addr_part.split('.') {
        if count >= 4 {
            return None;
        }
        octets[count] = seg.parse::<u8>().ok()?;
        count += 1;
    }
    if count == 0 {
        return None;
    }

    let prefix_len = match explicit_prefix {
        Some(p) if p <= 32 => p,
        Some(_) => return None,
        None if is_host => 32,
        None => (count as u8) * 8,
    };

    // Ignore default / split-default catch-all routes (e.g., 0/0, 0/1, 128.0/1)
    if prefix_len < 8 {
        return None;
    }

    // Ignore unspecified, loopback, multicast, and broadcast ranges
    let first = octets[0];
    if first == 0 || first == 127 || first >= 224 {
        return None;
    }

    let ip = Ipv4Addr::from(octets);
    Some(Ipv4Cidr::from_ip_prefix(ip, prefix_len))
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

fn add_cidr_to_proxy_bypass(cidr: &str) {
    for svc in list_network_services() {
        let mut list = get_bypass_domains(&svc);
        if list.iter().any(|d| d == cidr) {
            continue;
        }
        list.push(cidr.to_string());
        let mut cmd = Command::new("/usr/sbin/networksetup");
        cmd.arg("-setproxybypassdomains").arg(&svc);
        for d in &list {
            cmd.arg(d);
        }
        let _ = cmd.stdout(Stdio::null()).stderr(Stdio::null()).status();
    }
}

fn remove_cidrs_from_proxy_bypass(cidrs: &[&str]) {
    if cidrs.is_empty() {
        return;
    }
    for svc in list_network_services() {
        let list = get_bypass_domains(&svc);
        if !list.iter().any(|d| cidrs.contains(&d.as_str())) {
            continue;
        }
        let filtered: Vec<String> = list
            .into_iter()
            .filter(|d| !cidrs.contains(&d.as_str()))
            .collect();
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn test_parse_bsd_route_cidr_variants() {
        assert_eq!(
            parse_bsd_route_cidr("default", false),
            None,
            "default route must be ignored"
        );
        assert_eq!(
            parse_bsd_route_cidr("0/1", false),
            None,
            "split-default 0/1 must be ignored"
        );
        assert_eq!(
            parse_bsd_route_cidr("128.0/1", false),
            None,
            "split-default 128.0/1 must be ignored"
        );
        assert_eq!(
            parse_bsd_route_cidr("127", false),
            None,
            "loopback must be ignored"
        );
        assert_eq!(
            parse_bsd_route_cidr("10", false),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(10, 0, 0, 0), 8))
        );
        assert_eq!(
            parse_bsd_route_cidr("172.16", false),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 16, 0, 0), 16))
        );
        assert_eq!(
            parse_bsd_route_cidr("172.16/12", false),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 16, 0, 0), 12))
        );
        assert_eq!(
            parse_bsd_route_cidr("10.73.166/24", false),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(10, 73, 166, 0), 24))
        );
        assert_eq!(
            parse_bsd_route_cidr("192.168.10", false),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(192, 168, 10, 0), 24))
        );
        assert_eq!(
            parse_bsd_route_cidr("192.168.10.4", true),
            Some(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(192, 168, 10, 4), 32))
        );
    }

    #[test]
    fn test_subnet_selection_and_conflict_avoidance() {
        // 1. Typical macOS routing table (10/8, 172.16/16, 172.21/16, 192.168.10/24)
        let typical = vec![
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(10, 0, 0, 0), 8),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 16, 0, 0), 16),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 21, 0, 0), 16),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(192, 168, 10, 0), 24),
        ];
        assert_eq!(
            select_best_subnet_from_occupied(None, &typical),
            FakeIpSubnet::new(172, 31, 254)
        );

        // 2. First candidate conflicts -> automatically picks second candidate
        let mut with_first_conflict = typical.clone();
        with_first_conflict.push(Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 31, 254, 0), 24));
        assert_eq!(
            select_best_subnet_from_occupied(Some(FakeIpSubnet::new(172, 31, 254)), &with_first_conflict),
            FakeIpSubnet::new(172, 31, 253)
        );

        // 3. Entire 172.16.0.0/12 occupied -> moves to 192.168.254.0/24
        let with_172_full = vec![
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 16, 0, 0), 12),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(192, 168, 10, 0), 24),
        ];
        assert_eq!(
            select_best_subnet_from_occupied(Some(FakeIpSubnet::new(172, 31, 254)), &with_172_full),
            FakeIpSubnet::new(192, 168, 254)
        );

        // 4. Keeps current non-conflicting RFC 1918 subnet (avoids churn)
        assert_eq!(
            select_best_subnet_from_occupied(Some(FakeIpSubnet::new(192, 168, 254)), &typical),
            FakeIpSubnet::new(192, 168, 254)
        );

        // 5. All RFC 1918 occupied -> falls back to 198.19.200.0/24
        let all_rfc1918 = vec![
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(10, 0, 0, 0), 8),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(172, 16, 0, 0), 12),
            Ipv4Cidr::from_ip_prefix(Ipv4Addr::new(192, 168, 0, 0), 16),
        ];
        assert_eq!(
            select_best_subnet_from_occupied(None, &all_rfc1918),
            FALLBACK_SUBNET
        );

        // 6. When on fallback and RFC 1918 becomes free again -> upgrades back to RFC 1918
        assert_eq!(
            select_best_subnet_from_occupied(Some(FALLBACK_SUBNET), &typical),
            FakeIpSubnet::new(172, 31, 254)
        );
    }

    #[test]
    fn test_live_host_selects_rfc1918_subnet() {
        let chosen = select_best_fake_ip_subnet(None);
        assert!(chosen.is_rfc1918(), "expected RFC 1918 subnet, got {}", chosen.cidr());
    }
}
