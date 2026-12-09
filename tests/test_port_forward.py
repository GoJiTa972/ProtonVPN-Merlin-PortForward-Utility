"""Local unit & behavioral test suite for protonvpn-merlin-portforward.

Zero external dependencies (Python stdlib only). Runs on Linux, macOS, and Windows
(using Git Bash `sh.exe` when present on Windows, and validating PowerShell 5.1+
syntax/piping on Windows).

Run from repository root:
    python -m unittest discover -s tests -v
"""

from __future__ import annotations

import base64
import http.server
import json
import os
import re
import shutil
import socketserver
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
DEPLOY_SH = REPO_ROOT / "deploy_proton_pf.sh"
PORT_FORWARD_SH = REPO_ROOT / "scripts" / "port_forward.sh"
WINDOWS_PS1 = REPO_ROOT / "scripts" / "windows" / "Sync-ProtonPortBiglyBT.ps1"

TEST_USER = r'op"user\1'
TEST_PASS = r'p@ss"w\rd$99' + "'!"
EXPECTED_AUTH = "Basic " + base64.b64encode(f"{TEST_USER}:{TEST_PASS}".encode("utf-8")).decode("ascii")
SESSION_ID = "AbCdEf0123456789+/=_-xyz"


def _find_posix_sh() -> str | None:
    if sys.platform == "win32":
        for candidate in (
            r"C:\Program Files\Git\bin\sh.exe",
            r"C:\Program Files (x86)\Git\bin\sh.exe",
        ):
            if Path(candidate).is_file():
                return candidate
        return shutil.which("sh")
    return shutil.which("sh")


def _to_sh_path(p: Path) -> str:
    s = p.resolve().as_posix()
    if sys.platform == "win32" and len(s) >= 2 and s[1] == ":":
        return f"/{s[0].lower()}{s[2:]}"
    return s


def _clean_loopback_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k.lower() not in ("http_proxy", "https_proxy", "all_proxy")}
    env["NO_PROXY"] = "127.0.0.1,localhost"
    return env


class _MockRpcState:
    def __init__(self) -> None:
        self.mode = "success"  # "success" | "rpc_error" | "bad_session"
        self.received_auths: list[str] = []
        self.received_payloads: list[dict] = []


class _ThreadedHTTPServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True


def _start_mock_rpc_server() -> tuple[_ThreadedHTTPServer, _MockRpcState, int]:
    state = _MockRpcState()

    class Handler(http.server.BaseHTTPRequestHandler):
        def _handle(self) -> None:
            auth = self.headers.get("Authorization", "")
            state.received_auths.append(auth)
            if auth != EXPECTED_AUTH:
                self.send_response(401)
                self.end_headers()
                self.wfile.write(b"Unauthorized")
                return

            sess = self.headers.get("X-Transmission-Session-Id", "")
            if sess != SESSION_ID:
                self.send_response(409)
                hdr = "bad;header\tinject" if state.mode == "bad_session" else SESSION_ID
                self.send_header("X-Transmission-Session-Id", hdr)
                self.end_headers()
                self.wfile.write(b"Conflict")
                return

            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8") if length > 0 else "{}"
            state.received_payloads.append(json.loads(raw))

            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.end_headers()
            if state.mode == "rpc_error":
                self.wfile.write(b'{"arguments":{},"result":"permission denied"}\n')
            else:
                self.wfile.write(b'{"arguments":{},"result":"success"}\n')

        def do_GET(self) -> None:
            self._handle()

        def do_POST(self) -> None:
            self._handle()

        def log_message(self, fmt: str, *args: object) -> None:
            pass

    srv = _ThreadedHTTPServer(("127.0.0.1", 0), Handler)
    port = srv.server_address[1]
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()
    return srv, state, port


class TestProtonPortForward(unittest.TestCase):
    sh_bin: str | None = None
    srv: _ThreadedHTTPServer
    rpc_state: _MockRpcState
    rpc_port: int

    @classmethod
    def setUpClass(cls) -> None:
        cls.sh_bin = _find_posix_sh()
        cls.srv, cls.rpc_state, cls.rpc_port = _start_mock_rpc_server()

    @classmethod
    def tearDownClass(cls) -> None:
        cls.srv.shutdown()
        cls.srv.server_close()

    def setUp(self) -> None:
        self.rpc_state.mode = "success"
        self.rpc_state.received_auths.clear()
        self.rpc_state.received_payloads.clear()

    def _require_sh(self) -> str:
        if not self.sh_bin:
            self.skipTest("POSIX sh not available on this host")
        return self.sh_bin

    def _run_sh_file(self, script_path: Path, args: list[str] | None = None) -> subprocess.CompletedProcess[str]:
        sh = self._require_sh()
        env = _clean_loopback_env()
        cmd = [sh, script_path.as_posix()] + (args or [])
        return subprocess.run(cmd, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=20, env=env)

    def _prepare_sandbox(self, tmp_p: Path) -> dict[str, Path]:
        fake_bin = tmp_p / "bin"
        fake_bin.mkdir()
        ipt_log = tmp_p / "iptables.log"
        logger_log = tmp_p / "logger.log"
        state_file = tmp_p / "state.port"
        resp_file = tmp_p / "resp.json"
        cfg_file = tmp_p / ".biglybt_config"

        def write_exec(name: str, body: str) -> None:
            p = fake_bin / name
            p.write_text(body, encoding="utf-8", newline="\n")
            p.chmod(0o755)

        write_exec("ip", "#!/bin/sh\nexit 0\n")
        write_exec("sleep", "#!/bin/sh\nexit 0\n")
        write_exec("logger", f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{logger_log.as_posix()}"\n')
        write_exec("iptables", f'#!/bin/sh\nprintf "%s\\n" "$*" >> "{ipt_log.as_posix()}"\nexit 0\n')

        pf_src = PORT_FORWARD_SH.read_text(encoding="utf-8")
        fake_bin_sh = _to_sh_path(fake_bin)
        patched = (
            pf_src
            .replace("#!/bin/sh\n", f'#!/bin/sh\nPATH="{fake_bin_sh}:$PATH"\nexport PATH\n', 1)
            .replace('CONFIG_FILE="/jffs/scripts/.biglybt_config"', f'CONFIG_FILE="{cfg_file.as_posix()}"')
            .replace('STATE_FILE="/var/run/proton_pf_wgc${WG_CLIENT_ID}_instance${INSTANCE_ID}.port"', f'STATE_FILE="{state_file.as_posix()}"')
            .replace('RESP_FILE="/var/run/proton_pf_resp_${INSTANCE_ID}_$$.json"', f'RESP_FILE="{resp_file.as_posix()}"')
            .replace("    sleep 45\ndone", "    break\ndone")
        )
        test_pf = tmp_p / "port_forward_test.sh"
        test_pf.write_text(patched, encoding="utf-8", newline="\n")
        test_pf.chmod(0o755)

        return {
            "bin": fake_bin,
            "iptables": ipt_log,
            "logger": logger_log,
            "state": state_file,
            "resp": resp_file,
            "config": cfg_file,
            "script": test_pf,
        }

    def _write_cfg(self, cfg_file: Path, scheme: str = "http", cacert: str = "") -> None:
        def sq(s: str) -> str:
            return s.replace("'", "'\\''")

        cfg_file.write_text(
            f'INSTANCES="1"\n'
            f'PF_1_WG_CLIENT_ID="1"\n'
            f'PF_1_VPN_GW="10.2.0.1"\n'
            f"PF_1_RPC_USER='{sq(TEST_USER)}'\n"
            f"PF_1_RPC_PASS='{sq(TEST_PASS)}'\n"
            f'PF_1_PC_IP="127.0.0.1"\n'
            f'PF_1_RPC_PORT="{self.rpc_port}"\n'
            f'PF_1_RPC_SCHEME="{scheme}"\n'
            f'PF_1_RPC_CACERT="{cacert}"\n'
            f'PF_1_LIMIT_GLOBAL="250"\n'
            f'PF_1_LIMIT_PER_TORRENT="60"\n'
            f'PF_1_LIMIT_UP_KBPS="1500"\n'
            f'PF_1_LIMIT_UP_ENABLED="true"\n',
            encoding="utf-8",
            newline="\n",
        )

    def _set_natpmpc(self, fake_bin: Path, line: str) -> None:
        p = fake_bin / "natpmpc"
        p.write_text(f'#!/bin/sh\nprintf "%s\\n" "{line}"\n', encoding="utf-8", newline="\n")
        p.chmod(0o755)

    def test_posix_sh_syntax_and_heredoc_parity(self) -> None:
        sh = self._require_sh()
        for target in (DEPLOY_SH, PORT_FORWARD_SH):
            res = subprocess.run([sh, "-n", target.as_posix()], capture_output=True, text=True, timeout=10)
            self.assertEqual(res.returncode, 0, f"Syntax error in {target.name}: {res.stderr}")

        deploy_txt = DEPLOY_SH.read_text(encoding="utf-8").replace("\r\n", "\n")
        pf_txt = PORT_FORWARD_SH.read_text(encoding="utf-8").replace("\r\n", "\n")
        m = re.search(r"cat << 'EOF' > /jffs/scripts/port_forward\.sh\n(.*?)\nEOF", deploy_txt, flags=re.S)
        self.assertIsNotNone(m, "Embedded port_forward.sh heredoc not found in deploy_proton_pf.sh")
        embed_code = [l for l in m.group(1).splitlines() if l.strip() and not l.lstrip().startswith("#")]
        disk_code = [l for l in pf_txt.splitlines() if l.strip() and not l.lstrip().startswith("#")]
        self.assertEqual(embed_code, disk_code, "deploy_proton_pf.sh heredoc drifted from scripts/port_forward.sh")

    def test_rejects_malicious_instance_id(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pf_badid_") as tmp:
            box = self._prepare_sandbox(Path(tmp))
            for bad_id in ("", "1; echo PWNED", "../etc", "1$(id)"):
                res = self._run_sh_file(box["script"], [bad_id])
                self.assertNotEqual(res.returncode, 0, f"Expected non-zero exit for INSTANCE_ID={bad_id!r}")
                self.assertNotIn("PWNED", res.stdout)

    def test_port_forward_happy_path_and_special_char_auth(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pf_happy_") as tmp:
            box = self._prepare_sandbox(Path(tmp))
            self._write_cfg(box["config"], scheme="http", cacert="")
            self._set_natpmpc(box["bin"], "Mapped public port 45123 protocol UDP to local port 0 liftime 60")

            res = self._run_sh_file(box["script"], ["1"])
            self.assertEqual(res.returncode, 0, f"stderr={res.stderr}\nlog={box['logger'].read_text() if box['logger'].exists() else ''}")
            self.assertEqual(box["state"].read_text(encoding="utf-8").strip(), "45123")
            self.assertEqual(len(self.rpc_state.received_payloads), 1)
            args = self.rpc_state.received_payloads[0]["arguments"]
            self.assertEqual(args["peer-port"], 45123)
            self.assertEqual(args["peer-limit-global"], 250)
            self.assertEqual(args["peer-limit-per-torrent"], 60)
            self.assertEqual(args["speed-limit-up"], 1500)
            self.assertIs(args["speed-limit-up-enabled"], True)

            ipt_lines = box["iptables"].read_text(encoding="utf-8").strip().splitlines()
            self.assertEqual(len(ipt_lines), 4)
            self.assertTrue(all("45123" in line for line in ipt_lines))
            self.assertFalse(box["resp"].exists(), "Temporary RPC response file must be cleaned up")

    def test_rpc_error_blocks_iptables_and_preserves_state(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pf_rpcerr_") as tmp:
            box = self._prepare_sandbox(Path(tmp))
            self._write_cfg(box["config"], scheme="http", cacert="")
            box["state"].write_text("45123\n", encoding="utf-8")
            self.rpc_state.mode = "rpc_error"
            self._set_natpmpc(box["bin"], "Mapped public port 55555 protocol UDP to local port 0 liftime 60")

            res = self._run_sh_file(box["script"], ["1"])
            self.assertEqual(res.returncode, 0)
            self.assertFalse(box["iptables"].exists(), "iptables must NOT be modified when RPC returns an error")
            self.assertEqual(box["state"].read_text(encoding="utf-8").strip(), "45123")

    def test_malformed_natpmp_ports_rejected(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pf_badport_") as tmp:
            box = self._prepare_sandbox(Path(tmp))
            self._write_cfg(box["config"], scheme="http", cacert="")
            for bad_port in ("80", "0", "70000", "44444;touch"):
                self._set_natpmpc(box["bin"], f"Mapped public port {bad_port} protocol UDP to local port 0 liftime 60")
                self._run_sh_file(box["script"], ["1"])
            self.assertEqual(len(self.rpc_state.received_payloads), 0)
            self.assertFalse(box["iptables"].exists())

    def test_explicit_missing_cacert_fails_closed(self) -> None:
        with tempfile.TemporaryDirectory(prefix="pf_cacert_") as tmp:
            box = self._prepare_sandbox(Path(tmp))
            self._write_cfg(box["config"], scheme="https", cacert="/nonexistent/pinned-ca.pem")
            self._set_natpmpc(box["bin"], "Mapped public port 45123 protocol UDP to local port 0 liftime 60")

            res = self._run_sh_file(box["script"], ["1"])
            self.assertNotEqual(res.returncode, 0, "Missing explicit RPC_CACERT must fail closed")
            self.assertIn("Refusing insecure fallback", box["logger"].read_text(encoding="utf-8"))

    def test_legacy_v230_http_migration_preserves_scheme_and_special_chars(self) -> None:
        self._require_sh()
        with tempfile.TemporaryDirectory(prefix="pf_mig_") as tmp:
            tmp_p = Path(tmp)
            mig_cfg = tmp_p / "legacy_cfg"
            mig_cfg.write_text(
                'WG_CLIENT_ID="2"\n'
                'VPN_GW="10.2.0.1"\n'
                "RPC_USER='op\"user\\1'\n"
                "RPC_PASS='p@ss\"w\\rd$99'\\''!'\n"
                'PC_IP="192.168.1.50"\n'
                'RPC_PORT="9091"\n'
                'RPC_URL="http://192.168.1.50:9091/transmission/rpc"\n'
                'LIMIT_GLOBAL="200"\n'
                'LIMIT_PER_TORRENT="50"\n'
                'LIMIT_UP_KBPS="2000"\n'
                'LIMIT_UP_ENABLED="true"\n',
                encoding="utf-8",
                newline="\n",
            )
            deploy_src = DEPLOY_SH.read_text(encoding="utf-8").replace("\r\n", "\n")
            start = deploy_src.index("# --- MIGRATION: v2.3.0 to v3.0.0 ---")
            end = deploy_src.index("# --- VALIDATION ---")
            mig_script = tmp_p / "run_mig.sh"
            mig_script.write_text(
                "#!/bin/sh\n"
                f'CONFIG_FILE="{mig_cfg.as_posix()}"\n'
                f"{deploy_src[start:end]}\n"
                'printf "SCHEME=%s\\nUSER=%s\\nPASS=%s\\n" "$PF_1_RPC_SCHEME" "$PF_1_RPC_USER" "$PF_1_RPC_PASS"\n',
                encoding="utf-8",
                newline="\n",
            )
            res = self._run_sh_file(mig_script)
            self.assertEqual(res.returncode, 0, f"stderr={res.stderr}")
            self.assertIn("SCHEME=http\n", res.stdout)
            self.assertIn(f"USER={TEST_USER}\n", res.stdout)
            self.assertIn(f"PASS={TEST_PASS}\n", res.stdout)

    @unittest.skipUnless(sys.platform == "win32", "Windows PowerShell validation only runs on Windows")
    def test_powershell_ast_and_curl_stdin_handshake(self) -> None:
        ps_cmd = (
            f"$errors = $null; "
            f"$ast = [System.Management.Automation.Language.Parser]::ParseFile('{WINDOWS_PS1}', [ref]$null, [ref]$errors); "
            f"if ($errors) {{ $errors; exit 1 }}; "
            f"$fn = $ast.Find({{ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-CurlConfigEscaped' }}, $true); "
            f"if (-not $fn) {{ throw 'ConvertTo-CurlConfigEscaped not found' }}; "
            f"Invoke-Expression $fn.Extent.Text; "
            f"$RpcUrl = 'http://127.0.0.1:{self.rpc_port}/transmission/rpc'; "
            f"$EscUser = ConvertTo-CurlConfigEscaped @'\n{TEST_USER}\n'@; "
            f"$EscPass = ConvertTo-CurlConfigEscaped @'\n{TEST_PASS}\n'@; "
            f"$CurlCfg = \"user = `\"${{EscUser}}:${{EscPass}}`\"`n\"; "
            f"$CurlOutput = $CurlCfg | curl.exe -K - -s -i --connect-timeout 3 $RpcUrl 2>&1; "
            f"$SessionIdLine = $CurlOutput | Select-String 'X-Transmission-Session-Id:\\s*(.+?)\\s*$' | Select-Object -First 1; "
            f"if (-not $SessionIdLine) {{ throw \"Missing session header: $CurlOutput\" }}; "
            f"$SessionId = $SessionIdLine.Matches[0].Groups[1].Value.Trim(); "
            f"$JsonPayload = (@{{ method = 'session-set'; arguments = @{{ 'peer-port' = 51413 }} }} | ConvertTo-Json -Depth 5 -Compress) -replace '\"', '\\\"'; "
            f"$Resp = ($CurlCfg | curl.exe -K - -s -w '%{{http_code}}' --connect-timeout 3 -H \"X-Transmission-Session-Id: $SessionId\" -H 'Content-Type: application/json' -H 'Accept: application/json' -d \"$JsonPayload\" $RpcUrl | Out-String).Trim(); "
            f"if ($Resp -notmatch '\"result\"\\s*:\\s*\"success\"' -or $Resp -notmatch '200$') {{ throw \"Bad RPC response: $Resp\" }}; "
            f"Write-Output 'PS_UNIT_TEST_OK'"
        )
        res = subprocess.run(
            ["powershell", "-NoProfile", "-Command", ps_cmd],
            capture_output=True,
            text=True,
            encoding="utf-8",
            timeout=20,
            env=_clean_loopback_env(),
        )
        self.assertEqual(res.returncode, 0, f"stdout={res.stdout}\nstderr={res.stderr}")
        self.assertIn("PS_UNIT_TEST_OK", res.stdout)
        self.assertEqual(len(self.rpc_state.received_payloads), 1)
        self.assertEqual(self.rpc_state.received_payloads[0]["arguments"]["peer-port"], 51413)


if __name__ == "__main__":
    unittest.main()
