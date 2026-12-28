//! End-to-end verification tests for the rendered Docker Compose control plane.
//!
//! These tests validate the actual rendered `docker-compose.yml` stack produced
//! from the Helm chart (Traefik, CoreDNS, PocketBase, and `music-browser`) on a
//! bridge network. They are marked `#[ignore]` so default `cargo test` runs stay
//! fast and self-contained; CI runs them in a dedicated VM workflow via:
//!
//!   cargo test --test control_plane_e2e_tests -- --ignored --test-threads=1 --nocapture

use reqwest::redirect::Policy;
use reqwest::tls::Version;
use reqwest::{Certificate, Client, StatusCode};
use serde_yaml::Value;
use std::collections::HashMap;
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
        .expect("get TCP local addr")
        .port()
}

fn free_udp_port() -> u16 {
    UdpSocket::bind("127.0.0.1:0")
        .expect("bind ephemeral UDP port")
        .local_addr()
        .expect("get UDP local addr")
        .port()
}

fn run_checked(cmd: &mut Command, context: &str) -> String {
    let output = cmd
        .output()
        .unwrap_or_else(|e| panic!("{context}: failed to spawn command: {e}"));
    if !output.status.success() {
        panic!(
            "{context}: exited with {}\nstdout:\n{}\nstderr:\n{}",
            output.status,
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
    }
    String::from_utf8_lossy(&output.stdout).into_owned()
}

fn render_compose_stack(out_dir: &Path, lan_ip: &str) -> PathBuf {
    let root = repo_root();
    let render_script = root.join("deploy/compose/render.sh");
    assert!(
        render_script.is_file(),
        "missing build-time translator script: {}",
        render_script.display()
    );

    let mut cmd = Command::new("bash");
    cmd.current_dir(&root)
        .arg(&render_script)
        .arg("--out")
        .arg(out_dir)
        .env("LAN_IP", lan_ip)
        .env("HOSTNAME_FQDN", HOSTNAME_FQDN);
    run_checked(&mut cmd, "render docker-compose stack");

    let compose_file = out_dir.join("docker-compose.yml");
    assert!(
        compose_file.is_file(),
        "renderer did not produce {}",
        compose_file.display()
    );
    compose_file
}

fn generate_lan_ca_and_leaf(ca_dir: &Path, tls_dir: &Path, trust_dir: &Path, lan_ip: &str) {
    let root = repo_root();
    let ca_script = root.join("deploy/tls/lan-ca.sh");
    assert!(
        ca_script.is_file(),
        "missing LAN CA tooling script: {}",
        ca_script.display()
    );

    let mut init = Command::new("bash");
    init.current_dir(&root)
        .arg(&ca_script)
        .arg("init")
        .arg("127.0.0.0/8")
        .env("LAN_CA_DIR", ca_dir);
    run_checked(&mut init, "lan-ca.sh init");

    let mut issue = Command::new("bash");
    issue
        .current_dir(&root)
        .arg(&ca_script)
        .arg("issue")
        .arg(HOSTNAME_FQDN)
        .arg(lan_ip)
        .env("LAN_CA_DIR", ca_dir);
    run_checked(&mut issue, "lan-ca.sh issue");

    let mut mc = Command::new("bash");
    mc.current_dir(&root)
        .arg(&ca_script)
        .arg("mobileconfig")
        .env("LAN_CA_DIR", ca_dir);
    run_checked(&mut mc, "lan-ca.sh mobileconfig");

    let mut fp = Command::new("bash");
    fp.current_dir(&root)
        .arg(&ca_script)
        .arg("fingerprint")
        .env("LAN_CA_DIR", ca_dir);
    let fingerprint = run_checked(&mut fp, "lan-ca.sh fingerprint");

    fs::create_dir_all(tls_dir).expect("create tls dir");
    fs::create_dir_all(trust_dir).expect("create trust dir");

    // Copy leaf cert + key for Traefik TLS termination.
    let leaf_dir = ca_dir.join("leaves").join(HOSTNAME_FQDN);
    let fullchain = leaf_dir.join("fullchain.crt");
    let leaf_crt = if fullchain.is_file() {
        fullchain
    } else {
        leaf_dir.join("server.crt")
    };
    fs::copy(&leaf_crt, tls_dir.join("tls.crt")).expect("copy tls.crt");
    fs::copy(leaf_dir.join("server.key"), tls_dir.join("tls.key")).expect("copy tls.key");

    // Copy public-only trust artifacts for /trust.
    fs::copy(ca_dir.join("ca.crt"), trust_dir.join("ca.crt")).expect("copy ca.crt");
    if ca_dir.join("ca.cer").is_file() {
        fs::copy(ca_dir.join("ca.cer"), trust_dir.join("ca.cer")).expect("copy ca.cer");
    }
    if ca_dir.join("music-browser-ca.mobileconfig").is_file() {
        fs::copy(
            ca_dir.join("music-browser-ca.mobileconfig"),
            trust_dir.join("music-browser-ca.mobileconfig"),
        )
        .expect("copy mobileconfig");
    }
    fs::write(trust_dir.join("fingerprint.txt"), fingerprint.trim())
        .expect("write fingerprint.txt");
}

struct ControlPlaneStack {
    _workdir: TempDir,
    compose_file: PathBuf,
    project_name: String,
    env: HashMap<String, String>,
    http_port: u16,
    https_port: u16,
    dns_port: u16,
    lan_ip: String,
    ca_pem: Vec<u8>,
    fingerprint: String,
}

impl ControlPlaneStack {
    fn start() -> Self {
        let workdir = TempDir::new().expect("create temp workdir");
        let stack_dir = workdir.path().join("stack");
        let ca_dir = workdir.path().join("ca");
        let tls_dir = workdir.path().join("tls");
        let trust_dir = workdir.path().join("trust");
        let data_dir = workdir.path().join("data");
        fs::create_dir_all(data_dir.join("app")).expect("create data/app");
        fs::create_dir_all(data_dir.join("pb")).expect("create data/pb");

        // Ensure non-root container UIDs (10001 app, 10002 pb) can write to temp dirs.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(data_dir.join("app"), fs::Permissions::from_mode(0o777))
                .expect("chmod data/app");
            fs::set_permissions(data_dir.join("pb"), fs::Permissions::from_mode(0o777))
                .expect("chmod data/pb");
        }

        let lan_ip = "127.0.0.1".to_string();
        let http_port = free_tcp_port();
        let https_port = free_tcp_port();
        let dns_port = free_udp_port();

        let compose_file = render_compose_stack(&stack_dir, &lan_ip);
        generate_lan_ca_and_leaf(&ca_dir, &tls_dir, &trust_dir, &lan_ip);

        // Make tls key readable by non-root Traefik container in ephemeral test dir.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(tls_dir.join("tls.key"), fs::Permissions::from_mode(0o644))
                .expect("chmod tls.key for test container");
        }

        let ca_pem = fs::read(trust_dir.join("ca.crt")).expect("read ca.crt");
        let fingerprint =
            fs::read_to_string(trust_dir.join("fingerprint.txt")).expect("read fingerprint.txt");

        let image_prefix = std::env::var("CONTROL_PLANE_IMAGE_PREFIX").unwrap_or_default();
        let image_tag =
            std::env::var("CONTROL_PLANE_IMAGE_TAG").unwrap_or_else(|_| "ci-e2e".to_string());

        let mut env = HashMap::new();
        env.insert("BIND_IP".into(), "127.0.0.1".into());
        env.insert("LAN_IP".into(), lan_ip.clone());
        env.insert("HOSTNAME_FQDN".into(), HOSTNAME_FQDN.into());
        env.insert("HTTP_PORT".into(), http_port.to_string());
        env.insert("HTTPS_PORT".into(), https_port.to_string());
        env.insert("DNS_PORT".into(), dns_port.to_string());
        env.insert("IMAGE_PREFIX".into(), image_prefix);
        env.insert("IMAGE_TAG".into(), image_tag);
        env.insert("TLS_CERT_DIR".into(), tls_dir.display().to_string());
        env.insert("TRUST_DIR".into(), trust_dir.display().to_string());
        env.insert("DATA_DIR".into(), data_dir.display().to_string());

        let project_name = format!("mb-e2e-{}", uuid::Uuid::new_v4().simple());

        let mut up = Command::new("docker");
        up.args(["compose", "-p", &project_name, "-f"])
            .arg(&compose_file)
            .args(["up", "-d", "--wait", "--wait-timeout", "90"])
            .envs(&env);
        run_checked(&mut up, "docker compose up");

        Self {
            _workdir: workdir,
            compose_file,
            project_name,
            env,
            http_port,
            https_port,
            dns_port,
            lan_ip,
            ca_pem,
            fingerprint,
        }
    }

    fn container_ids(&self) -> Vec<String> {
        let mut cmd = Command::new("docker");
        cmd.args(["compose", "-p", &self.project_name, "-f"])
            .arg(&self.compose_file)
            .args(["ps", "-q"])
            .envs(&self.env);
        let out = run_checked(&mut cmd, "docker compose ps -q");
        out.lines()
            .map(str::trim)
            .filter(|l| !l.is_empty())
            .map(ToOwned::to_owned)
            .collect()
    }
}

impl Drop for ControlPlaneStack {
    fn drop(&mut self) {
        let _ = Command::new("docker")
            .args(["compose", "-p", &self.project_name, "-f"])
            .arg(&self.compose_file)
            .args(["down", "-v", "--remove-orphans"])
            .envs(&self.env)
            .output();
    }
}

fn parse_docker_mem_mib(usage: &str) -> f64 {
    // docker stats formats MemUsage as e.g. "42.5MiB / 7.7GiB" or "1.02GiB / 7.7GiB"
    let used = usage.split('/').next().unwrap_or("").trim();
    if let Some(v) = used.strip_suffix("GiB") {
        v.trim().parse::<f64>().unwrap_or(0.0) * 1024.0
    } else if let Some(v) = used.strip_suffix("MiB") {
        v.trim().parse::<f64>().unwrap_or(0.0)
    } else if let Some(v) = used.strip_suffix("KiB") {
        v.trim().parse::<f64>().unwrap_or(0.0) / 1024.0
    } else if let Some(v) = used.strip_suffix("GB") {
        v.trim().parse::<f64>().unwrap_or(0.0) * 1000.0
    } else if let Some(v) = used.strip_suffix("MB") {
        v.trim().parse::<f64>().unwrap_or(0.0)
    } else {
        0.0
    }
}

/// Minimal RFC 1035 UDP DNS A-record query to verify CoreDNS directly in Rust.
async fn query_dns_a(server: SocketAddr, hostname: &str) -> Vec<Ipv4Addr> {
    let mut packet = Vec::with_capacity(64);
    // Header: ID=0x1234, Flags=0x0100 (standard query, RD=1), QDCOUNT=1
    packet.extend_from_slice(&[
        0x12, 0x34, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    ]);
    for label in hostname.trim_end_matches('.').split('.') {
        packet.push(label.len() as u8);
        packet.extend_from_slice(label.as_bytes());
    }
    packet.push(0); // root terminator
    packet.extend_from_slice(&[0x00, 0x01, 0x00, 0x01]); // QTYPE=A, QCLASS=IN

    let sock = AsyncUdpSocket::bind("127.0.0.1:0")
        .await
        .expect("bind local UDP socket");
    sock.send_to(&packet, server).await.expect("send DNS query");

    let mut buf = [0u8; 512];
    let (len, _) = tokio::time::timeout(Duration::from_secs(5), sock.recv_from(&mut buf))
        .await
        .expect("DNS query timed out")
        .expect("receive DNS response");

    assert!(len >= 12, "DNS response too short: {len}");
    assert_eq!(&buf[0..2], &[0x12, 0x34], "DNS transaction ID mismatch");
    let rcode = buf[3] & 0x0f;
    assert_eq!(rcode, 0, "DNS query returned non-zero RCODE {rcode}");
    let ancount = u16::from_be_bytes([buf[6], buf[7]]);

    // Skip question section.
    let mut pos = 12;
    while pos < len && buf[pos] != 0 {
        let label_len = buf[pos] as usize;
        pos += 1 + label_len;
    }
    pos += 1 + 4; // root null + QTYPE + QCLASS

    let mut ips = Vec::new();
    for _ in 0..ancount {
        if pos >= len {
            break;
        }
        // Skip NAME (pointer or labels).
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

#[test]
#[ignore = "control-plane E2E: requires build-time Helm -> Compose translator"]
fn render_produces_valid_bridge_compose_stack() {
    let dir = TempDir::new().expect("tempdir");
    let compose_file = render_compose_stack(dir.path(), "127.0.0.1");
    let raw = fs::read_to_string(&compose_file).expect("read docker-compose.yml");
    let doc: Value = serde_yaml::from_str(&raw).expect("parse rendered docker-compose.yml");

    let services = doc
        .get("services")
        .and_then(Value::as_mapping)
        .expect("compose file must define services");

    for required in ["traefik", "coredns", "pocketbase", "music-browser"] {
        assert!(
            services.contains_key(Value::String(required.into())),
            "rendered compose stack missing required service `{required}`"
        );
    }

    for (name, svc) in services {
        let name_str = name.as_str().unwrap_or("");
        assert!(
            !name_str.contains("k3s") && !name_str.contains("k3d"),
            "rendered compose stack must not embed k3s/k3d (found `{name_str}`)"
        );
        let privileged = svc
            .get("privileged")
            .and_then(Value::as_bool)
            .unwrap_or(false);
        assert!(!privileged, "service `{name_str}` must not run privileged");
    }

    let networks = doc
        .get("networks")
        .and_then(Value::as_mapping)
        .expect("compose file must define a bridge network");
    let has_bridge = networks.values().any(|net| {
        net.get("driver")
            .and_then(Value::as_str)
            .is_some_and(|d| d == "bridge")
    });
    assert!(has_bridge, "compose stack must declare a bridge network");
}

#[tokio::test]
#[ignore = "control-plane E2E: requires Docker Compose control plane stack"]
async fn control_plane_e2e_lifecycle() {
    let stack = ControlPlaneStack::start();

    let https_addr: SocketAddr = format!("127.0.0.1:{}", stack.https_port).parse().unwrap();
    let http_addr: SocketAddr = format!("127.0.0.1:{}", stack.http_port).parse().unwrap();
    let dns_addr: SocketAddr = format!("127.0.0.1:{}", stack.dns_port).parse().unwrap();

    let ca_cert = Certificate::from_pem(&stack.ca_pem).expect("parse LAN CA PEM");
    let trusted_https = Client::builder()
        .add_root_certificate(ca_cert)
        .min_tls_version(Version::TLS_1_3)
        .resolve(HOSTNAME_FQDN, https_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .expect("build TLS 1.3 trusted client");

    let untrusted_https = Client::builder()
        .min_tls_version(Version::TLS_1_3)
        .resolve(HOSTNAME_FQDN, https_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .expect("build untrusted client");

    let plain_http = Client::builder()
        .resolve(HOSTNAME_FQDN, http_addr)
        .redirect(Policy::none())
        .timeout(Duration::from_secs(10))
        .build()
        .expect("build HTTP client");

    // 1. HTTPS /healthz over TLS 1.3 with LAN CA succeeds and sets HSTS.
    let health_url = format!("https://{HOSTNAME_FQDN}:{}/healthz", stack.https_port);
    let deadline = Instant::now() + Duration::from_secs(30);
    let health_resp = loop {
        match trusted_https.get(&health_url).send().await {
            Ok(resp) if resp.status() == StatusCode::OK => break resp,
            Ok(resp) if Instant::now() < deadline => {
                eprintln!("waiting for /healthz (got {})...", resp.status());
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            Err(err) if Instant::now() < deadline => {
                eprintln!("waiting for /healthz ({err})...");
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
            other => panic!("HTTPS /healthz failed: {other:?}"),
        }
    };
    assert!(
        health_resp
            .headers()
            .contains_key("strict-transport-security"),
        "HTTPS response must include Strict-Transport-Security header"
    );

    // 2. HTTPS without the LAN CA must fail TLS verification.
    let untrusted_err = untrusted_https.get(&health_url).send().await;
    assert!(
        untrusted_err.is_err(),
        "HTTPS request without LAN CA must be rejected"
    );

    // 3. Plain HTTP redirects to HTTPS, except /trust which serves public CA files.
    let http_health = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/healthz",
            stack.http_port
        ))
        .send()
        .await
        .expect("plain HTTP /healthz request");
    assert!(
        http_health.status() == StatusCode::PERMANENT_REDIRECT
            || http_health.status() == StatusCode::MOVED_PERMANENTLY,
        "expected HTTP->HTTPS redirect, got {}",
        http_health.status()
    );
    let location = http_health
        .headers()
        .get("location")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("");
    assert!(
        location.starts_with("https://"),
        "expected https:// redirect location, got `{location}`"
    );

    let trust_page = plain_http
        .get(format!("http://{HOSTNAME_FQDN}:{}/trust", stack.http_port))
        .send()
        .await
        .expect("plain HTTP /trust request");
    assert_eq!(trust_page.status(), StatusCode::OK);
    let trust_body = trust_page.text().await.expect("read /trust body");
    assert!(
        trust_body.contains(stack.fingerprint.trim()),
        "/trust page must display the CA SHA-256 fingerprint"
    );

    let trust_ca = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/trust/ca.crt",
            stack.http_port
        ))
        .send()
        .await
        .expect("GET /trust/ca.crt");
    assert_eq!(trust_ca.status(), StatusCode::OK);
    assert_eq!(
        trust_ca.bytes().await.expect("read ca.crt bytes").as_ref(),
        stack.ca_pem.as_slice(),
        "/trust/ca.crt must match the LAN CA certificate"
    );

    let trust_key = plain_http
        .get(format!(
            "http://{HOSTNAME_FQDN}:{}/trust/ca.key",
            stack.http_port
        ))
        .send()
        .await
        .expect("GET /trust/ca.key");
    assert_eq!(
        trust_key.status(),
        StatusCode::NOT_FOUND,
        "/trust must never serve private keys"
    );

    // 4. CoreDNS resolves music.home.arpa -> LAN_IP over UDP.
    let expected_ip: Ipv4Addr = stack.lan_ip.parse().expect("parse LAN_IP");
    let resolved = query_dns_a(dns_addr, HOSTNAME_FQDN).await;
    assert!(
        resolved.contains(&expected_ip),
        "CoreDNS did not resolve {HOSTNAME_FQDN} to {expected_ip}; got {resolved:?}"
    );

    // 5. Auth / PocketBase integration through ingress: /login is reachable,
    //    protected routes require authentication.
    let login_resp = trusted_https
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/login",
            stack.https_port
        ))
        .send()
        .await
        .expect("GET /login");
    assert_eq!(login_resp.status(), StatusCode::OK);

    let ops_resp = trusted_https
        .get(format!(
            "https://{HOSTNAME_FQDN}:{}/api/operations",
            stack.https_port
        ))
        .send()
        .await
        .expect("GET /api/operations");
    assert!(
        ops_resp.status() == StatusCode::UNAUTHORIZED
            || ops_resp.status() == StatusCode::FOUND
            || ops_resp.status() == StatusCode::SEE_OTHER,
        "unauthenticated /api/operations must be blocked, got {}",
        ops_resp.status()
    );

    // 6. Security hardening & bridge network check via docker inspect.
    let ids = stack.container_ids();
    assert!(
        ids.len() >= 4,
        "expected at least 4 control-plane containers, found {}",
        ids.len()
    );
    let mut inspect_cmd = Command::new("docker");
    inspect_cmd.arg("inspect").args(&ids);
    let inspect_json = run_checked(&mut inspect_cmd, "docker inspect containers");
    let containers: Vec<serde_json::Value> =
        serde_json::from_str(&inspect_json).expect("parse docker inspect JSON");
    for c in &containers {
        let name = c["Name"].as_str().unwrap_or("unknown");
        let privileged = c["HostConfig"]["Privileged"].as_bool().unwrap_or(false);
        assert!(!privileged, "container {name} must not be privileged");

        let user = c["Config"]["User"].as_str().unwrap_or("");
        let uid: u32 = user
            .split(':')
            .next()
            .and_then(|u| u.parse().ok())
            .unwrap_or(0);
        assert!(
            uid > 0,
            "container {name} must run as non-root numeric UID, got `{user}`"
        );
    }

    // 7. Memory budget check: idle control plane fits comfortably in 2-4 GB host.
    let mut stats_cmd = Command::new("docker");
    stats_cmd
        .args([
            "stats",
            "--no-stream",
            "--format",
            "{{.Name}}\t{{.MemUsage}}",
        ])
        .args(&ids);
    let stats_out = run_checked(&mut stats_cmd, "docker stats");
    let mut total_mib = 0.0;
    for line in stats_out.lines() {
        if let Some((name, usage)) = line.split_once('\t') {
            let mib = parse_docker_mem_mib(usage);
            eprintln!("memory: {name} = {mib:.1} MiB ({usage})");
            total_mib += mib;
        }
    }
    assert!(
        total_mib < MAX_IDLE_MEMORY_MIB,
        "idle control-plane memory {total_mib:.1} MiB exceeds {MAX_IDLE_MEMORY_MIB:.0} MiB budget"
    );
}
