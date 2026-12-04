use std::collections::HashMap;
use std::net::Ipv4Addr;
use std::sync::{Arc, RwLock};
use tokio::net::UdpSocket;
use tokio::sync::watch;

/// Fake-IP subnet: 198.19.200.0/24 (RFC 2544 benchmark range, avoids Clash's 198.18.0.0/16).
pub const FAKE_IP_PREFIX: [u8; 3] = [198, 19, 200];
pub const FAKE_IP_CIDR: &str = "198.19.200.0/24";

/// Maps domains <-> Fake-IPs in 198.19.200.1..=254.
#[derive(Default)]
pub struct FakeIpPool {
    domain_to_ip: HashMap<String, Ipv4Addr>,
    ip_to_domain: HashMap<Ipv4Addr, String>,
    next_host: u8,
}

impl FakeIpPool {
    pub fn new() -> Self {
        Self {
            domain_to_ip: HashMap::new(),
            ip_to_domain: HashMap::new(),
            next_host: 1,
        }
    }

    pub fn get_or_alloc(&mut self, domain: &str) -> Ipv4Addr {
        let key = domain.trim_end_matches('.').to_ascii_lowercase();
        if let Some(&ip) = self.domain_to_ip.get(&key) {
            return ip;
        }
        let host = if self.next_host == 0 || self.next_host == 255 {
            1
        } else {
            self.next_host
        };
        self.next_host = if host >= 254 { 1 } else { host + 1 };

        let ip = Ipv4Addr::new(FAKE_IP_PREFIX[0], FAKE_IP_PREFIX[1], FAKE_IP_PREFIX[2], host);
        if let Some(old_domain) = self.ip_to_domain.insert(ip, key.clone()) {
            self.domain_to_ip.remove(&old_domain);
        }
        self.domain_to_ip.insert(key, ip);
        ip
    }

    pub fn lookup_domain(&self, ip: Ipv4Addr) -> Option<String> {
        self.ip_to_domain.get(&ip).cloned()
    }

    pub fn clear(&mut self) {
        self.domain_to_ip.clear();
        self.ip_to_domain.clear();
        self.next_host = 1;
    }
}

/// Runs the minimal RFC 1035 UDP DNS server on `listen_addr` (e.g. 127.0.0.1:1053).
pub async fn run_dns_server(
    listen_addr: &str,
    pool: Arc<RwLock<FakeIpPool>>,
    mut shutdown: watch::Receiver<bool>,
) -> std::io::Result<()> {
    let socket = UdpSocket::bind(listen_addr).await?;
    let mut buf = [0u8; 512];

    loop {
        tokio::select! {
            _ = shutdown.changed() => {
                if *shutdown.borrow() {
                    break;
                }
            }
            res = socket.recv_from(&mut buf) => {
                let (len, peer) = match res {
                    Ok(v) => v,
                    Err(_) => continue,
                };
                if let Some(resp) = handle_dns_packet(&buf[..len], &pool) {
                    let _ = socket.send_to(&resp, peer).await;
                }
            }
        }
    }
    Ok(())
}

/// Parses a single-question DNS query and builds a minimal response.
/// - QTYPE=A (1): returns Fake-IP from 198.19.200.0/24 with TTL=5s.
/// - QTYPE=AAAA (28) / HTTPS (65) / others: returns NODATA (RCODE=0, ANCOUNT=0)
///   so macOS NWConnection immediately falls back to IPv4 A record.
fn handle_dns_packet(req: &[u8], pool: &Arc<RwLock<FakeIpPool>>) -> Option<Vec<u8>> {
    if req.len() < 12 {
        return None;
    }
    let id_hi = req[0];
    let id_lo = req[1];
    let flags_hi = req[2];
    let qdcount = u16::from_be_bytes([req[4], req[5]]);
    if qdcount == 0 {
        return None;
    }

    // Parse QNAME starting at byte 12.
    let mut pos = 12usize;
    let mut labels: Vec<&str> = Vec::new();
    loop {
        if pos >= req.len() {
            return None;
        }
        let label_len = req[pos] as usize;
        pos += 1;
        if label_len == 0 {
            break;
        }
        // Compression pointers aren't expected in the first question; guard bounds.
        if (label_len & 0xC0) != 0 || pos + label_len > req.len() {
            return None;
        }
        let label = std::str::from_utf8(&req[pos..pos + label_len]).ok()?;
        labels.push(label);
        pos += label_len;
    }

    if pos + 4 > req.len() {
        return None;
    }
    let qtype = u16::from_be_bytes([req[pos], req[pos + 1]]);
    let qclass = u16::from_be_bytes([req[pos + 2], req[pos + 3]]);
    let question_end = pos + 4;
    let domain = labels.join(".");

    let rd = flags_hi & 0x01; // preserve RD bit
    let mut resp = Vec::with_capacity(question_end + 16);

    // DNS Header (12 bytes)
    resp.push(id_hi);
    resp.push(id_lo);
    resp.push(0x84 | rd); // QR=1, AA=1, RD=copied
    resp.push(0x80); // RA=1, RCODE=0 (NOERROR)
    resp.extend_from_slice(&1u16.to_be_bytes()); // QDCOUNT=1

    let is_a_in = qtype == 1 && qclass == 1 && !domain.is_empty();
    let ancount: u16 = if is_a_in { 1 } else { 0 };
    resp.extend_from_slice(&ancount.to_be_bytes()); // ANCOUNT
    resp.extend_from_slice(&0u16.to_be_bytes()); // NSCOUNT
    resp.extend_from_slice(&0u16.to_be_bytes()); // ARCOUNT

    // Echo Question section verbatim
    resp.extend_from_slice(&req[12..question_end]);

    if is_a_in {
        let fake_ip = {
            let mut guard = pool.write().ok()?;
            guard.get_or_alloc(&domain)
        };
        // Answer section: pointer to QNAME at offset 12 (0xC00C)
        resp.extend_from_slice(&[0xC0, 0x0C]);
        resp.extend_from_slice(&1u16.to_be_bytes()); // TYPE=A
        resp.extend_from_slice(&1u16.to_be_bytes()); // CLASS=IN
        resp.extend_from_slice(&5u32.to_be_bytes()); // TTL=5s
        resp.extend_from_slice(&4u16.to_be_bytes()); // RDLENGTH=4
        resp.extend_from_slice(&fake_ip.octets());
    }

    Some(resp)
}
