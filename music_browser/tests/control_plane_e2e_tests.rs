//! End-to-end verification tests for the rendered Docker Compose control plane.
//!
//! Docker/Certbot lifecycle setup is delegated to `deploy/tests/control-plane-fixture.sh`
//! so these Rust tests stay focused on readable behavioral assertions (TLS 1.3 via
//! Certbot/ACME, HTTP->HTTPS redirect, CoreDNS via `dig`, PocketBase auth, container
//! hardening, and memory budget).
//!
//! Run in a VM with Docker via:
//!   cargo test --test control_plane_e2e_tests -- --ignored --test-threads=1 --nocapture

use reqwest::redirect::Policy;
use reqwest::tls::Version;
use reqwest::{Certificate, Client, StatusCode};
use serde::Deserialize;
use serde_yaml::Value;
use std::fs;
use std::net::{SocketAddr, TcpListener, UdpSocket};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};
use tempfile::TempDir;

const HOSTNAME_FQDN: &str = "music-browser.nateadavis.com";
const EXPECTED_LOCAL_IP: &str = "127.0.0.1";
const MAX_IDLE_MEMORY_MIB: f64 = 1536.0;
const MIN_EXPECTED_CONTAINERS: usize = 4;
const HTTP_TIMEOUT: Duration = Duration::from_secs(10);
const HEALTH_POLL_TIMEOUT: Duration = Duration::from_secs(30);
const HEALTH_POLL_INTERVAL: Duration = Duration::from_secs(1);
const REQUIRED_SERVICES: [&str; 4] = ["traefik", "coredns", "pocketbase", "music-browser"];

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

fn run_command(program: &str, args: &[&str]) -> String {
    let output = Command::new(program)
        .current_dir(repo_root())
        .args(args)
        .output()
        .unwrap_or_else(|e| panic!("failed to run `{program}`: {e}"));
    if !output.status.success() {
        panic!(
            "`{program}` {:?} failed ({})\nstdout:\n{}\nstderr:\n{}",
            args,
            output.status,
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn run_script(rel_path: &str, args: &[&str]) -> String {
    let script = repo_root().join(rel_path);
    assert!(script.is_file(), "missing script: {}", script.display());
    let mut full_args = vec![script.to_str().unwrap()];
    full_args.extend_from_slice(args);
    run_command("bash", &full_args)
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
    acme_root_pem: Vec<u8>,
}

impl ControlPlaneFixture {
    fn start() -> Self {
        let workdir = TempDir::new().expect("create temp workdir");
        let http_port = free_tcp_port();
        let https_port = free_tcp_port();
        let dns_port = free_udp_port();

        let dir = workdir.path().to_str().unwrap();
        let hp = http_port.to_string();
        let hsp = https_port.to_string();
        let dp = dns_port.to_string();
        run_script(
            "deploy/tests/control-plane-fixture.sh",
            &["up", dir, &hp, &hsp, &dp],
        );

        let acme_root_pem =
            fs::read(workdir.path().join("acme-root.crt")).expect("read acme-root.crt");

        Self {
            workdir,
            http_port,
            https_port,
            dns_port,
            acme_root_pem,
        }
    }

    fn inspect(&self) -> StackInspection {
        let dir = self.workdir.path().to_str().unwrap();
        let json = run_script("deploy/tests/control-plane-fixture.sh", &["inspect", dir]);
        serde_json::from_str(&json).expect("parse fixture inspect JSON")
    }

    fn https_addr(&self) -> SocketAddr {
        format!("127.0.0.1:{}", self.https_port).parse().unwrap()
    }

    fn http_addr(&self) -> SocketAddr {
        format!("127.0.0.1:{}", self.http_port).parse().unwrap()
    }
}

impl Drop for ControlPlaneFixture {
    fn drop(&mut self) {
        let script = repo_root().join("deploy/tests/control-plane-fixture.sh");
        let _ = Command::new("bash")
            .current_dir(repo_root())
            .arg(&script)
            .args(["down", self.workdir.path().to_str().unwrap()])
            .output();
    }
}

fn build_http_client(resolve_addr: SocketAddr, root_ca: Option<&[u8]>) -> Client {
    let mut builder = Client::builder()
        .resolve(HOSTNAME_FQDN, resolve_addr)
        .redirect(Policy::none())
        .timeout(HTTP_TIMEOUT);
    if let Some(pem) = root_ca {
        builder = builder
            .add_root_certificate(Certificate::from_pem(pem).expect("valid root CA PEM"))
            .min_tls_version(Version::TLS_1_3);
    }
    builder.build().expect("build reqwest client")
}

fn read_compose_yaml(out_dir: &Path) -> Value {
    let raw = fs::read_to_string(out_dir.join("docker-compose.yml"))
        .expect("read rendered docker-compose.yml");
    serde_yaml::from_str(&raw).expect("parse rendered docker-compose.yml")
}

async fn assert_https_health_and_hsts(fixture: &ControlPlaneFixture, trusted: &Client) {
    let url = format!("https://{HOSTNAME_FQDN}:{}/healthz", fixture.https_port);
    let deadline = Instant::now() + HEALTH_POLL_TIMEOUT;

    let response = loop {
        match trusted.get(&url).send().await {
            Ok(resp) if resp.status() == StatusCode::OK => break resp,
            _ if Instant::now() < deadline => tokio::time::sleep(HEALTH_POLL_INTERVAL).await,
            other => panic!("HTTPS /healthz failed: {other:?}"),
        }
    };

    assert!(
        response.headers().contains_key("strict-transport-security"),
        "HTTPS response must include Strict-Transport-Security header"
    );

    let untrusted = build_http_client(fixture.https_addr(), None);
    assert!(
        untrusted.get(&url).send().await.is_err(),
        "HTTPS request without trusted ACME root must fail"
    );
}

async fn assert_http_redirects_to_https(fixture: &ControlPlaneFixture) {
    let plain_http = build_http_client(fixture.http_addr(), None);
    let url = format!("http://{HOSTNAME_FQDN}:{}/healthz", fixture.http_port);
    let resp = plain_http.get(&url).send().await.expect("GET HTTP healthz");

    assert!(
        matches!(
            resp.status(),
            StatusCode::PERMANENT_REDIRECT | StatusCode::MOVED_PERMANENTLY
        ),
        "expected permanent redirect from HTTP, got {}",
        resp.status()
    );
    let location = resp
        .headers()
        .get("location")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    assert!(
        location.starts_with("https://"),
        "redirect location must target https://, got `{location}`"
    );
}

fn assert_coredns_resolves_hostname(fixture: &ControlPlaneFixture) {
    let port = fixture.dns_port.to_string();
    let stdout = run_command(
        "dig",
        &[
            "+short",
            "+time=3",
            "+tries=2",
            "@127.0.0.1",
            "-p",
            &port,
            HOSTNAME_FQDN,
            "A",
        ],
    );
    let ips: Vec<&str> = stdout
        .lines()
        .map(str::trim)
        .filter(|l| !l.is_empty())
        .collect();
    assert!(
        ips.contains(&EXPECTED_LOCAL_IP),
        "CoreDNS resolved {HOSTNAME_FQDN} to {ips:?}, expected {EXPECTED_LOCAL_IP}"
    );
}

async fn assert_auth_guards_operations(fixture: &ControlPlaneFixture, trusted: &Client) {
    let login = trusted
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/login",
            fixture.https_port
        ))
        .send()
        .await
        .expect("GET /login");
    assert_eq!(login.status(), StatusCode::OK);

    let ops = trusted
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/api/operations",
            fixture.https_port
        ))
        .send()
        .await
        .expect("GET /api/operations");
    assert!(
        matches!(
            ops.status(),
            StatusCode::UNAUTHORIZED | StatusCode::FOUND | StatusCode::SEE_OTHER
        ),
        "unauthenticated /api/operations must be blocked, got {}",
        ops.status()
    );
}

fn assert_container_hardening_and_memory(fixture: &ControlPlaneFixture) {
    let info = fixture.inspect();
    assert!(
        info.containers.len() >= MIN_EXPECTED_CONTAINERS,
        "expected >= {MIN_EXPECTED_CONTAINERS} running containers, got {}",
        info.containers.len()
    );
    for container in &info.containers {
        assert!(
            !container.privileged,
            "container {} must not run privileged",
            container.name
        );
        assert!(
            container.uid > 0,
            "container {} must run as non-root UID, got `{}`",
            container.name,
            container.user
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

    for required in REQUIRED_SERVICES {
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
    let trusted = build_http_client(fixture.https_addr(), Some(&fixture.acme_root_pem));

    assert_https_health_and_hsts(&fixture, &trusted).await;
    assert_http_redirects_to_https(&fixture).await;
    assert_coredns_resolves_hostname(&fixture);
    assert_auth_guards_operations(&fixture, &trusted).await;
    assert_container_hardening_and_memory(&fixture);
}
