//! End-to-end verification tests for the rendered Docker Compose control plane.
//!
//! Shell/Docker lifecycle setup is delegated to the composable fixture script
//! `deploy/tests/control-plane-fixture.sh` so these Rust tests stay focused on
//! readable behavioral assertions (TLS 1.3, LAN CA `/trust`, CoreDNS, auth,
//! container hardening, and memory budget).
//!
//! Run in a VM with Docker via:
//!   cargo test --test control_plane_e2e_tests -- --ignored --test-threads=1 --nocapture

use reqwest::redirect::Policy;
use reqwest::tls::Version;
use reqwest::{Certificate, Client, StatusCode};
use serde::Deserialize;
use serde_yaml::Value;
use std::fs;
use std::net::{Ipv4Addr, SocketAddr, TcpListener, UdpSocket};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use tempfile::TempDir;
use tokio::net::UdpSocket as AsyncUdpSocket;

const HOSTNAME_FQDN: &str = "music.home.arpa";
const MAX_IDLE_MEMORY_MIB: f64 = 1536.0;

fn repo_root() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("music_browser/ has repo root parent")
        .to_path_buf()
}

fn free_tcp_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .expect("bind ephemeral TCP port")
        .local_addr()
        .unwrap()
        .port()
}

fn free_udp_port() -> u16 {
    UdpSocket::bind("127.0.0.1:0")
        .expect("bind ephemeral UDP port")
        .local_addr()
        .unwrap()
        .port()
}

fn run_script(rel_path: &str, args: &[&str]) -> String {
    let root = repo_root();
    let script = root.join(rel_path);
    assert!(script.is_file(), "missing script: {}", script.display());
    let output = Command::new("bash")
        .current_dir(&root)
        .arg(&script)
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("failed to run {rel_path}: {e}"));
    if !output.status.success() {
        panic!(
            "{rel_path} {:?} failed ({})\nstdout:\n{}\nstderr:\n{}",
            args,
            output.status,
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }
    String::from_utf8_lossy(&output.stdout).into_owned()
}

#[derive(Debug, Deserialize)]
struct ContainerSummary {
    name: String,
    privileged: bool,
    uid: u32,
    user: String,
}

#[derive(Debug, Deserialize)]
struct StackInspection {
    containers: Vec<ContainerSummary>,
    total_memory_mib: f64,
}

struct ControlPlaneFixture {
    workdir: TempDir,
    http_port: u16,
    https_port: u16,
    dns_port: u16,
    ca_pem: Vec<u8>,
    fingerprint: String,
}

impl ControlPlaneFixture {
    fn start() -> Self {
        let workdir = TempDir::new().expect("create temp workdir");
        let http_port = free_tcp_port();
        let https_port = free_tcp_port();
        let dns_port = free_udp_port();

        let dir_str = workdir.path().to_str().unwrap();
        let hp = http_port.to_string();
        let hsp = https_port.to_string();
        let dp = dns_port.to_string();
        run_script(
            "deploy/tests/control-plane-fixture.sh",
            &["up", dir_str, &hp, &hsp, &dp],
        );

        let ca_pem = fs::read(workdir.path().join("trust/ca.crt")).expect("read ca.crt");
        let fingerprint =
            fs::read_to_string(workdir.path().join("trust/fingerprint")).expect("read fingerprint");

        Self {
            workdir,
            http_port,
            https_port,
            dns_port,
            ca_pem,
            fingerprint,
        }
    }

    fn inspect(&self) -> StackInspection {
        let dir_str = self.workdir.path().to_str().unwrap();
        let out = run_script(
            "deploy/tests/control-plane-fixture.sh",
            &["inspect", dir_str],
        );
        serde_json::from_str(&out).expect("parse fixture inspect JSON")
    }
}

impl Drop for ControlPlaneFixture {
    fn drop(&mut self) {
        let root = repo_root();
        let script = root.join("deploy/tests/control-plane-fixture.sh");
        let _ = Command::new("bash")
            .current_dir(&root)
            .arg(&script)
            .args(["down", self.workdir.path().to_str().unwrap()])
            .output();
    }
}

/// Minimal RFC 1035 UDP DNS A-record query to verify CoreDNS directly in Rust.
async fn query_dns_a(server: SocketAddr, hostname: &str) -> Vec<Ipv4Addr> {
    let mut packet = vec![
        0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ];
    for label in hostname.trim_end_matches('.').split('.') {
        packet.push(label.len() as u8);
        packet.extend_from_slice(label.as_bytes());
    }
    packet.extend_from_slice(&[0x00, 0x00, 0x01, 0x00, 0x01]);

    let sock = AsyncUdpSocket::bind("127.0.0.1:0").await.unwrap();
    sock.send_to(&packet, server).await.unwrap();

    let mut buf = [0u8; 512];
    let (len, _) = tokio::time::timeout(Duration::from_secs(5), sock.recv_from(&mut buf))
        .await
        .expect("DNS query timed out")
        .expect("receive DNS response");

    assert!(len >= 12 && buf[0..2] == [0x12, 0x34]);
    assert_eq!(buf[3] & 0x0f, 0, "non-zero DNS RCODE");
    let ancount = u16::from_be_bytes([buf[6], buf[7]]);

    let mut pos = 12;
    while pos < len && buf[pos] != 0 {
        pos += 1 + buf[pos] as usize;
    }
    pos += 5;

    let mut ips = Vec::new();
    for _ in 0..ancount {
        if pos >= len {
            break;
        }
        if (buf[pos] & 0xc0) == 0xc0 {
            pos += 2;
        } else {
            while pos < len && buf[pos] != 0 {
                pos += 1 + buf[pos] as usize;
            }
            pos += 1;
        }
        if pos + 10 > len {
            break;
        }
        let rtype = u16::from_be_bytes([buf[pos], buf[pos + 1]]);
        let rdlength = u16::from_be_bytes([buf[pos + 8], buf[pos + 9]]) as usize;
        pos += 10;
        if rtype == 1 && rdlength == 4 && pos + 4 <= len {
            ips.push(Ipv4Addr::new(
                buf[pos],
                buf[pos + 1],
                buf[pos + 2],
                buf[pos + 3],
            ));
        }
        pos += rdlength;
    }
    ips
}

fn read_compose_yaml(out_dir: &Path) -> Value {
    let raw = fs::read_to_string(out_dir.join("docker-compose.yml"))
        .expect("read rendered docker-compose.yml");
    serde_yaml::from_str(&raw).expect("parse rendered docker-compose.yml")
}

#[test]
#[ignore = "control-plane E2E: requires build-time Helm -> Compose translator"]
fn render_produces_valid_bridge_compose_stack() {
    let dir = TempDir::new().expect("tempdir");
    run_script(
        "deploy/compose/render.sh",
        &["--out", dir.path().to_str().unwrap()],
    );

    let doc = read_compose_yaml(dir.path());
    let services = doc["services"]
        .as_mapping()
        .expect("compose file must define services");

    for required in ["traefik", "coredns", "pocketbase", "music-browser"] {
        assert!(
            services.contains_key(Value::String(required.into())),
            "missing required service `{required}`"
        );
    }

    for (name, svc) in services {
        let name_str = name.as_str().unwrap_or("");
        assert!(
            !name_str.contains("k3s") && !name_str.contains("k3d"),
            "compose stack must not embed k3s/k3d (found `{name_str}`)"
        );
        assert!(
            !svc.get("privileged")
                .and_then(Value::as_bool)
                .unwrap_or(false),
            "service `{name_str}` must not run privileged"
        );
    }

    let networks = doc["networks"]
        .as_mapping()
        .expect("compose file must define networks");
    assert!(
        networks
            .values()
            .any(|n| n.get("driver").and_then(Value::as_str) == Some("bridge")),
        "compose stack must declare a bridge network"
    );
}

#[tokio::test]
#[ignore = "control-plane E2E: requires Docker Compose control plane stack"]
async fn control_plane_e2e_lifecycle() {
    let fixture = ControlPlaneFixture::start();

    let https_addr: SocketAddr = format!("127.0.0.1:{}", fixture.https_port).parse().unwrap();
    let http_addr: SocketAddr = format!("127.0.0.1:{}", fixture.http_port).parse().unwrap();
    let dns_addr: SocketAddr = format!("127.0.0.1:{}", fixture.dns_port).parse().unwrap();

    let trusted_https = Client::builder()
        .add_root_certificate(Certificate::from_pem(&fixture.ca_pem).unwrap())
        .min_tls_version(Version::TLS_1_3)
        .resolve(HOSTNAME_FQDN, https_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap();

    let untrusted_https = Client::builder()
        .min_tls_version(Version::TLS_1_3)
        .resolve(HOSTNAME_FQDN, https_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap();

    let plain_http = Client::builder()
        .resolve(HOSTNAME_FQDN, http_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .unwrap();

    // 1. HTTPS /healthz over TLS 1.3 with LAN CA succeeds with HSTS; fails without CA.
    let health_url = format!("https://{HOSTNAME_FQDN}:{}/healthz", fixture.https_port);
    let deadline = Instant::now() + Duration::from_secs(30);
    let health = loop {
        match trusted_https.get(&health_url).send().await {
            Ok(resp) if resp.status() == StatusCode::OK => break resp,
            _ if Instant::now() < deadline => tokio::time::sleep(Duration::from_secs(1)).await,
            other => panic!("HTTPS /healthz failed: {other:?}"),
        }
    };
    assert!(health.headers().contains_key("strict-transport-security"));
    assert!(untrusted_https.get(&health_url).send().await.is_err());

    // 2. Plain HTTP redirects to HTTPS, while /trust serves only public CA artifacts.
    let http_health = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/healthz",
            fixture.http_port
        ))
        .send()
        .await
        .unwrap();
    assert!(matches!(
        http_health.status(),
        StatusCode::PERMANENT_REDIRECT | StatusCode::MOVED_PERMANENTLY
    ));
    let location = http_health
        .headers()
        .get("location")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    assert!(location.starts_with("https://"), "got `{location}`");

    let trust_page = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/trust",
            fixture.http_port
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(trust_page.status(), StatusCode::OK);
    assert!(trust_page
        .text()
        .await
        .unwrap()
        .contains(fixture.fingerprint.trim()));

    let trust_ca = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/trust/ca.crt",
            fixture.http_port
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(trust_ca.status(), StatusCode::OK);
    assert_eq!(
        trust_ca.bytes().await.unwrap().as_ref(),
        fixture.ca_pem.as_slice()
    );

    let trust_key = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/trust/ca.key",
            fixture.http_port
        ))
        .send()
        .await
        .unwrap();
    assert!(
        matches!(
            trust_key.status(),
            StatusCode::NOT_FOUND | StatusCode::SEE_OTHER
        ),
        "private key path must be blocked, got {}",
        trust_key.status()
    );
    assert!(!trust_key.text().await.unwrap().contains("PRIVATE KEY"));

    // 3. CoreDNS resolves music.home.arpa -> 127.0.0.1 over UDP.
    let resolved = query_dns_a(dns_addr, HOSTNAME_FQDN).await;
    assert!(
        resolved.contains(&Ipv4Addr::LOCALHOST),
        "CoreDNS resolved {HOSTNAME_FQDN} to {resolved:?}"
    );

    // 4. PocketBase auth enforcement through ingress.
    let login = trusted_https
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/login",
            fixture.https_port
        ))
        .send()
        .await
        .unwrap();
    assert_eq!(login.status(), StatusCode::OK);

    let ops = trusted_https
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/api/operations",
            fixture.https_port
        ))
        .send()
        .await
        .unwrap();
    assert!(matches!(
        ops.status(),
        StatusCode::UNAUTHORIZED | StatusCode::FOUND | StatusCode::SEE_OTHER
    ));

    // 5. Security hardening & 2-4 GB host memory budget.
    let info = fixture.inspect();
    assert!(info.containers.len() >= 4, "expected >= 4 containers");
    for c in &info.containers {
        assert!(!c.privileged, "container {} must not be privileged", c.name);
        assert!(
            c.uid > 0,
            "container {} must run as non-root UID, got `{}`",
            c.name,
            c.user
        );
    }
    eprintln!(
        "total idle control-plane memory: {:.1} MiB",
        info.total_memory_mib
    );
    assert!(
        info.total_memory_mib < MAX_IDLE_MEMORY_MIB,
        "idle memory {:.1} MiB exceeds {MAX_IDLE_MEMORY_MIB:.0} MiB budget",
        info.total_memory_mib
    );
}
