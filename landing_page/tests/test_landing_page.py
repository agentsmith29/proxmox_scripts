"""Automated unit and integration tests for Proxmox Dynamic Landing Page."""

from __future__ import annotations

import asyncio
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
from urllib.error import HTTPError
from urllib.request import HTTPRedirectHandler, Request, build_opener

LANDING_ROOT = Path(__file__).resolve().parent.parent
if str(LANDING_ROOT) not in sys.path:
    sys.path.insert(0, str(LANDING_ROOT))

from app.catalog import match_signature  # noqa: E402
from app.discovery import (  # noqa: E402
    DiscoveryEngine,
    LandingConfig,
    ProxmoxAPIClient,
    parse_net_config,
    parse_proxmox_notes,
    probe_host_endpoints,
    read_arp_table,
    select_best_ipv4,
)
from app.server import (  # noqa: E402
    BackgroundDiscoveryRunner,
    create_servers,
)


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):  # noqa: ANN001, ANN201
        return None


def _http_request(url: str, method: str = "GET", body: dict | None = None, tls_unverified: bool = False):
    ctx = None
    if tls_unverified:
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
    handlers = [_NoRedirect()]
    if ctx is not None:
        from urllib.request import HTTPSHandler

        handlers.append(HTTPSHandler(context=ctx))
    opener = build_opener(*handlers)
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if data is not None else {}
    req = Request(url, data=data, headers=headers, method=method)
    try:
        resp = opener.open(req, timeout=5.0)
        return resp.status, dict(resp.headers), resp.read()
    except HTTPError as exc:
        return exc.code, dict(exc.headers), exc.read()


def _generate_self_signed_cert(tmp_dir: Path) -> tuple[Path, Path]:
    cert_path = tmp_dir / "tls.crt"
    key_path = tmp_dir / "tls.key"
    subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-nodes",
            "-newkey",
            "rsa:2048",
            "-days",
            "2",
            "-subj",
            "/CN=127.0.0.1",
            "-keyout",
            str(key_path),
            "-out",
            str(cert_path),
        ],
        check=True,
        capture_output=True,
    )
    return cert_path, key_path


class TestParsingAndMatching(unittest.TestCase):
    def test_notes_parser_extracts_private_url_and_ignores_community_badges(self) -> None:
        notes = """
<div align='center'>
  <a href='https%3A//community-scripts.org'>
    <img src='https%3A//raw.githubusercontent.com/community-scripts/ProxmoxVE/main/misc/images/logo.png'/>
  </a>
  <h2>Alpine-Transmission LXC</h2>
  <a href='https%3A//github.com/community-scripts/ProxmoxVE'>GitHub</a>
</div>
http%3A//192.168.50.130%3A9091
"""
        parsed = parse_proxmox_notes(notes)
        self.assertEqual(parsed["note_url"], "http://192.168.50.130:9091")
        self.assertEqual(parsed["heading"], "Alpine-Transmission LXC")

    def test_notes_parser_directives_and_safety(self) -> None:
        notes = """
landing.port=8443
landing.scheme=https
landing.path=/dashboard/
landing.name=My App
landing.hidden=true
landing.url=javascript:alert(1)
"""
        parsed = parse_proxmox_notes(notes)
        d = parsed["directives"]
        self.assertEqual(d["port"], 8443)
        self.assertEqual(d["scheme"], "https")
        self.assertEqual(d["path"], "/dashboard/")
        self.assertEqual(d["name"], "My App")
        self.assertTrue(d["hidden"])
        self.assertNotIn("url", d)

    def test_select_best_ipv4_prefers_lan_over_vpn_and_docker(self) -> None:
        anyconnect_ifaces = [
            {"name": "lo", "inet": "127.0.0.1/8"},
            {"name": "wg0", "inet": "10.66.66.1/24"},
            {"name": "tun0", "inet": "198.51.100.42/32"},
            {"name": "eth0", "inet": "192.168.50.249/24"},
        ]
        self.assertEqual(select_best_ipv4(anyconnect_ifaces, "192.168.50.2"), "192.168.50.249")

        haos_ifaces = [
            {"name": "lo", "ip-addresses": [{"ip-address": "127.0.0.1", "ip-address-type": "ipv4"}]},
            {"name": "hassio", "ip-addresses": [{"ip-address": "172.30.32.1", "ip-address-type": "ipv4"}]},
            {"name": "docker0", "ip-addresses": [{"ip-address": "172.30.232.1", "ip-address-type": "ipv4"}]},
            {"name": "enp0s18", "ip-addresses": [{"ip-address": "192.168.50.110", "ip-address-type": "ipv4"}]},
        ]
        self.assertEqual(select_best_ipv4(haos_ifaces, "192.168.50.2"), "192.168.50.110")

    def test_parse_net_config_and_arp(self) -> None:
        cfg = {
            "net0": "name=eth0,bridge=vmbr0,gw=192.168.50.1,hwaddr=02:00:00:00:01:05,ip=192.168.50.105/24,type=veth",
            "net1": "virtio=02:00:00:00:01:10,bridge=vmbr0",
        }
        ip, macs = parse_net_config(cfg)
        self.assertEqual(ip, "192.168.50.105")
        self.assertEqual(macs, ["02:00:00:00:01:05", "02:00:00:00:01:10"])

        with tempfile.TemporaryDirectory() as td:
            arp_file = Path(td) / "arp"
            arp_file.write_text(
                "IP address       HW type     Flags       HW address            Mask     Device\n"
                "192.168.50.110   0x1         0x2         02:00:00:00:01:10     *        eth0\n"
                "192.168.50.199   0x1         0x0         00:00:00:00:00:00     *        eth0\n",
                encoding="utf-8",
            )
            arp = read_arp_table(arp_file)
            self.assertEqual(arp, {"02:00:00:00:01:10": "192.168.50.110"})

    def test_signature_matching(self) -> None:
        self.assertEqual(match_signature("pihole").key, "pihole")
        self.assertEqual(match_signature("haos").key, "haos")
        self.assertEqual(match_signature("alpine-transmission").key, "transmission")
        self.assertEqual(match_signature("anyconnect-gw").key, "anyconnect-gw")
        self.assertEqual(match_signature("nextcloud-vm").key, "nextcloud")


class TestLiveProbingAndServer(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp_dir = Path(tempfile.mkdtemp(prefix="pve-landing-test-"))
        self.cert_path, self.key_path = _generate_self_signed_cert(self.tmp_dir)
        self._aux_servers: list[ThreadingHTTPServer] = []
        self._raw_sockets: list[socket.socket] = []

    def tearDown(self) -> None:
        for srv in self._aux_servers:
            srv.shutdown()
            srv.server_close()
        for sock in self._raw_sockets:
            try:
                sock.close()
            except OSError:
                pass

    def _start_mock_http(self, handler_cls: type[BaseHTTPRequestHandler], use_tls: bool = False) -> int:
        srv = ThreadingHTTPServer(("127.0.0.1", 0), handler_cls)
        srv.daemon_threads = True
        if use_tls:
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.load_cert_chain(certfile=str(self.cert_path), keyfile=str(self.key_path))
            srv.socket = ctx.wrap_socket(srv.socket, server_side=True)
        t = threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
        t.start()
        self._aux_servers.append(srv)
        return srv.server_port

    def _start_ssh_banner_socket(self) -> int:
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind(("127.0.0.1", 0))
        sock.listen(5)
        port = sock.getsockname()[1]
        self._raw_sockets.append(sock)

        def _accept_loop() -> None:
            while True:
                try:
                    conn, _ = sock.accept()
                except OSError:
                    break
                try:
                    conn.sendall(b"SSH-2.0-OpenSSH_9.2p1 Debian-2\r\n")
                except OSError:
                    pass
                finally:
                    conn.close()

        threading.Thread(target=_accept_loop, daemon=True).start()
        return port

    def test_probe_detects_pihole_admin_path_https_and_ignores_ssh(self) -> None:
        class PiholeHandler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002, ANN001, ANN201
                pass

            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/":
                    self.send_response(403)
                    self.end_headers()
                elif self.path == "/admin/":
                    body = b"<html><head><title>Pi-hole - pve</title></head><body>OK</body></html>"
                    self.send_response(200)
                    self.send_header("Content-Type", "text/html")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
                else:
                    self.send_response(404)
                    self.end_headers()

        class AnyConnectHandler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002, ANN001, ANN201
                pass

            def do_HEAD(self) -> None:  # noqa: N802
                self.send_response(405)
                self.end_headers()

            def do_GET(self) -> None:  # noqa: N802
                body = b"<html><head><title>AnyConnect VPN Gateway</title></head><body>Login</body></html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        pihole_port = self._start_mock_http(PiholeHandler, use_tls=False)
        https_port = self._start_mock_http(AnyConnectHandler, use_tls=True)
        ssh_port = self._start_ssh_banner_socket()

        eps = asyncio.run(
            probe_host_endpoints(
                host="127.0.0.1",
                candidate_ports=[pihole_port, https_port, ssh_port],
                tcp_timeout=0.6,
                http_timeout=1.5,
                signature=match_signature("pihole"),
                preferred_paths=("/admin/", "/"),
            )
        )
        by_port = {ep.port: ep for ep in eps}
        self.assertIn(pihole_port, by_port)
        self.assertIn(https_port, by_port)
        self.assertNotIn(ssh_port, by_port)
        self.assertEqual(by_port[pihole_port].scheme, "http")
        self.assertEqual(by_port[pihole_port].path, "/admin/")
        self.assertEqual(by_port[pihole_port].title, "Pi-hole - pve")
        self.assertEqual(by_port[https_port].scheme, "https")
        self.assertEqual(by_port[https_port].title, "AnyConnect VPN Gateway")

    def test_end_to_end_discovery_dual_http_https_and_redirects(self) -> None:
        class AppHandler(BaseHTTPRequestHandler):
            def log_message(self, format, *args):  # noqa: A002, ANN001, ANN201
                pass

            def do_GET(self) -> None:  # noqa: N802
                body = b"<html><head><title>Home Assistant</title></head><body>UI</body></html>"
                self.send_response(200)
                self.send_header("Content-Type", "text/html")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

        live_port = self._start_mock_http(AppHandler, use_tls=False)
        haos_running = {"running": True}

        def fake_pve_fetcher(path: str):  # noqa: ANN202
            if path == "/nodes":
                return [
                    {
                        "node": "pve",
                        "status": "online",
                        "cpu": 0.123,
                        "maxcpu": 8,
                        "mem": 8_000_000_000,
                        "maxmem": 32_000_000_000,
                        "uptime": 172800,
                    }
                ]
            if path == "/version":
                return {"version": "8.4.0"}
            if path == "/cluster/resources?type=vm":
                return [
                    {
                        "type": "lxc",
                        "vmid": 108,
                        "node": "pve",
                        "name": "landing-page",
                        "status": "running",
                    },
                    {
                        "type": "qemu",
                        "vmid": 110,
                        "node": "pve",
                        "name": "haos",
                        "status": "running" if haos_running["running"] else "stopped",
                        "cpu": 0.05,
                        "mem": 2_000_000_000,
                        "maxmem": 6_442_450_944,
                        "uptime": 3600,
                        "tags": "community-script",
                    },
                    {
                        "type": "lxc",
                        "vmid": 120,
                        "node": "pve",
                        "name": "jellyfin",
                        "status": "stopped",
                        "tags": "community-script;media",
                    },
                    {
                        "type": "lxc",
                        "vmid": 102,
                        "node": "pve",
                        "name": "alpine-transmission",
                        "status": "stopped",
                        "tags": "community-script",
                    },
                ]
            if path == "/nodes/pve/qemu/110/config":
                return {
                    "name": "haos",
                    "agent": "1",
                    "net0": "virtio=02:00:00:00:01:10,bridge=vmbr0",
                }
            if path == "/nodes/pve/qemu/110/agent/network-get-interfaces":
                return {
                    "result": [
                        {
                            "name": "enp0s18",
                            "ip-addresses": [{"ip-address": "127.0.0.1", "ip-address-type": "ipv4"}],
                        }
                    ]
                }
            if path == "/nodes/pve/lxc/120/config":
                return {
                    "hostname": "jellyfin",
                    "net0": "name=eth0,bridge=vmbr0,ip=192.168.50.120/24,type=veth",
                }
            if path == "/nodes/pve/lxc/102/config":
                return {
                    "hostname": "alpine-transmission",
                    "description": "http%3A//192.168.50.130%3A9091",
                    "net0": "name=eth0,bridge=vmbr0,ip=192.168.50.130/24,type=veth",
                }
            return None

        # Use an explicit override pointing haos to 127.0.0.1:<live_port> so it probes our real local mock!
        overrides_path = self.tmp_dir / "overrides.json"
        cache_path = self.tmp_dir / "cache.json"
        overrides_path.write_text(
            json.dumps({"overrides": {"qemu-110": {"url": f"http://127.0.0.1:{live_port}/"}}, "custom_services": []}),
            encoding="utf-8",
        )

        # Pick two free ephemeral ports for HTTP and HTTPS listeners.
        def _free_port() -> int:
            with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
                s.bind(("127.0.0.1", 0))
                return s.getsockname()[1]

        http_port = _free_port()
        https_port = _free_port()

        cfg = LandingConfig(
            pve_host="192.168.50.2",
            pve_port=8006,
            self_ctid=108,
            http_port=http_port,
            https_port=https_port,
            tls_cert=str(self.cert_path),
            tls_key=str(self.key_path),
            extra_probe_ports=(live_port,),
            cache_path=cache_path,
            overrides_path=overrides_path,
            scan_interval=60.0,
        )
        engine = DiscoveryEngine(cfg, pve_client=ProxmoxAPIClient(cfg, fetcher=fake_pve_fetcher))
        runner = BackgroundDiscoveryRunner(engine)
        runner.start(wait_initial=True, timeout=8.0)
        servers = create_servers(cfg, engine, runner, bind_host="127.0.0.1")
        for srv in servers:
            threading.Thread(target=srv.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True).start()

        try:
            # 1. Both HTTP and HTTPS serve the dashboard and healthz.
            status_http, hdrs_http, body_http = _http_request(f"http://127.0.0.1:{http_port}/")
            self.assertEqual(status_http, 200)
            self.assertIn(b"Proxmox Homelab", body_http)
            self.assertEqual(hdrs_http.get("X-Content-Type-Options"), "nosniff")

            status_https, _, body_https = _http_request(
                f"https://127.0.0.1:{https_port}/healthz", tls_unverified=True
            )
            self.assertEqual(status_https, 200)
            self.assertEqual(json.loads(body_https)["status"], "ok")

            # 2. /api/services excludes self CT 108, shows haos online, jellyfin & transmission offline.
            status_api, _, body_api = _http_request(f"http://127.0.0.1:{http_port}/api/services")
            self.assertEqual(status_api, 200)
            snap = json.loads(body_api)
            ids = {s["id"]: s for s in snap["services"]}
            self.assertNotIn("lxc-108", ids)
            self.assertEqual(ids["qemu-110"]["state"], "online")
            self.assertTrue(ids["qemu-110"]["redirect_enabled"])
            self.assertEqual(ids["lxc-120"]["state"], "offline")
            self.assertFalse(ids["lxc-120"]["redirect_enabled"])
            self.assertEqual(ids["lxc-120"]["primary_url"], "http://192.168.50.120:8096/")
            self.assertEqual(ids["lxc-102"]["primary_url"], "http://192.168.50.130:9091/transmission/web/")

            # 3. Active redirects work via /go/<slug>, /<slug>, and /proxmox.
            st_go, hdrs_go, _ = _http_request(f"http://127.0.0.1:{http_port}/go/haos")
            self.assertEqual(st_go, 302)
            self.assertEqual(hdrs_go.get("Location"), f"http://127.0.0.1:{live_port}/")

            st_short, hdrs_short, _ = _http_request(f"http://127.0.0.1:{http_port}/home-assistant")
            self.assertEqual(st_short, 302)
            self.assertEqual(hdrs_short.get("Location"), f"http://127.0.0.1:{live_port}/")

            st_pve, hdrs_pve, _ = _http_request(f"http://127.0.0.1:{http_port}/proxmox")
            self.assertEqual(st_pve, 302)
            self.assertEqual(hdrs_pve.get("Location"), "https://192.168.50.2:8006/")

            # 4. Stopped service redirects return 503 Disabled Offline page!
            st_off, _, body_off = _http_request(f"http://127.0.0.1:{http_port}/go/jellyfin")
            self.assertEqual(st_off, 503)
            self.assertIn(b"currently unavailable", body_off)

            # 5. Path traversal protection on /static/
            st_trav, _, _ = _http_request(f"http://127.0.0.1:{http_port}/static/..%2fserver.py")
            self.assertIn(st_trav, {403, 404})

            # 6. Dynamic transition: stop haos -> rescan -> /go/haos immediately becomes 503!
            haos_running["running"] = False
            st_rescan, _, _ = _http_request(f"http://127.0.0.1:{http_port}/api/rescan", method="POST")
            self.assertEqual(st_rescan, 200)
            st_after, _, _ = _http_request(f"http://127.0.0.1:{http_port}/go/haos")
            self.assertEqual(st_after, 503)

            # 7. Custom external link API works and rejects unsafe URLs.
            st_bad, _, _ = _http_request(
                f"http://127.0.0.1:{http_port}/api/custom",
                method="POST",
                body={"display_name": "Bad", "url": "javascript:alert(1)"},
            )
            self.assertEqual(st_bad, 400)

            st_add, _, body_add = _http_request(
                f"http://127.0.0.1:{http_port}/api/custom",
                method="POST",
                body={"display_name": "Mock App", "url": f"http://127.0.0.1:{live_port}/", "slug": "mockapp"},
            )
            self.assertEqual(st_add, 201)
            custom_id = json.loads(body_add)["entry"]["id"]
            st_cgo, hdrs_cgo, _ = _http_request(f"http://127.0.0.1:{http_port}/go/mockapp")
            self.assertEqual(st_cgo, 302)
            self.assertEqual(hdrs_cgo.get("Location"), f"http://127.0.0.1:{live_port}/")

            st_del, _, _ = _http_request(
                f"http://127.0.0.1:{http_port}/api/custom/{custom_id}", method="DELETE"
            )
            self.assertEqual(st_del, 200)
        finally:
            for srv in servers:
                srv.shutdown()
                srv.server_close()
            runner.stop()


class TestPackagingAndScripts(unittest.TestCase):
    def test_installer_is_in_sync_with_app_sources(self) -> None:
        proc = subprocess.run(
            [sys.executable, str(LANDING_ROOT / "scripts" / "sync-installer.py"), "--check"],
            capture_output=True,
            text=True,
        )
        self.assertEqual(proc.returncode, 0, msg=proc.stdout + proc.stderr)

    def test_shell_scripts_pass_bash_syntax_check(self) -> None:
        for script in (
            LANDING_ROOT / "setup.sh",
            LANDING_ROOT / "ct" / "landing-page.sh",
            LANDING_ROOT / "install" / "landing-page-install.sh",
        ):
            proc = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, msg=f"{script}: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()
