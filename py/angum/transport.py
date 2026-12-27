#!/usr/bin/env python3
"""
Angum Node Transport & Registry — Foundation for Master -> Worker Nodes over SSH.
Zero external dependencies (uses system `ssh` with ControlMaster multiplexing).
"""

import json
import os
import re
import shlex
import subprocess
import tempfile
from dataclasses import dataclass, field, asdict
from typing import Dict, List, Optional

DEFAULT_ANGUM_BIN = "/usr/local/bin/angum"
DEFAULT_NODES_CONF = "/opt/angum/nodes.json"
DEFAULT_SSH_BIN = "ssh"


def strip_ansi(s: str) -> str:
    if not s:
        return ""
    s = re.sub(r"\x1b\[[0-9;]*m", "", s)
    s = re.sub(r"\\033\[[0-9;]*m", "", s)
    s = re.sub(r"\[[0-9;]+m", "", s)
    return s.strip()


def _parse_api_stdout(stdout: str, stderr: str, returncode: int) -> dict:
    out = (stdout or "").strip()
    for line in reversed(out.splitlines()):
        s = line.strip()
        if s.startswith("{") and s.endswith("}"):
            try:
                obj = json.loads(s)
                if isinstance(obj, dict) and not obj.get("ok") and "error" in obj:
                    obj["error"] = strip_ansi(str(obj["error"]))
                return obj
            except Exception:
                pass
    err = strip_ansi(stderr or out or f"exit code {returncode}")
    return {"ok": False, "error": err[:500]}


def _default_control_dir() -> str:
    if os.path.isdir("/run") and os.access("/run", os.W_OK):
        return "/run"
    return tempfile.gettempdir()


class NodeTransport:
    """Abstract interface for invoking `angum api` on local or remote nodes."""

    node_id: str = "local"

    def api(self, *args: str, timeout: int = 90, extra_env: Optional[Dict[str, str]] = None) -> dict:
        raise NotImplementedError

    def ping(self, timeout: int = 10) -> dict:
        return self.api("node-info", timeout=timeout)


class LocalTransport(NodeTransport):
    def __init__(self, angum_bin: str = "", node_id: str = "local"):
        self.angum_bin = angum_bin or os.environ.get("ANGUM_BIN") or DEFAULT_ANGUM_BIN
        self.node_id = node_id

    def api(self, *args: str, timeout: int = 90, extra_env: Optional[Dict[str, str]] = None) -> dict:
        cmd = [self.angum_bin, "api", *[str(a) for a in args]]
        env = None
        if extra_env:
            env = dict(os.environ)
            env.update({str(k): str(v) for k, v in extra_env.items()})
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, env=env)
        except subprocess.TimeoutExpired:
            return {"ok": False, "error": f"Таймаут выполнения команды: angum api {' '.join(map(str, args))}"}
        except Exception as e:
            return {"ok": False, "error": strip_ansi(str(e))}
        return _parse_api_stdout(p.stdout, p.stderr, p.returncode)


class SSHTransport(NodeTransport):
    """
    Agentless Master -> Node transport over SSH with ControlMaster multiplexing.
    Executes `angum api <subcommand> [args...]` on the target VPS without extra daemons or ports.
    """

    def __init__(
        self,
        host: str,
        port: int = 22,
        user: str = "root",
        key_path: str = "",
        node_id: str = "",
        remote_bin: str = DEFAULT_ANGUM_BIN,
        use_sudo: bool = False,
        ssh_bin: str = "",
        control_persist: int = 120,
    ):
        self.host = host.strip()
        self.port = int(port or 22)
        self.user = (user or "root").strip()
        self.key_path = (key_path or "").strip()
        self.node_id = node_id or self.host
        self.remote_bin = remote_bin or DEFAULT_ANGUM_BIN
        self.use_sudo = bool(use_sudo) or (self.user != "root")
        self.ssh_bin = ssh_bin or os.environ.get("ANGUM_SSH_BIN") or DEFAULT_SSH_BIN
        self.control_persist = int(control_persist or 120)

    def build_remote_command(self, args: List[str], extra_env: Optional[Dict[str, str]] = None) -> str:
        parts = []
        if extra_env:
            env_parts = []
            for k, v in extra_env.items():
                if re.match(r"^[A-Z0-9_]+$", str(k)):
                    env_parts.append(f"{k}={shlex.quote(str(v))}")
            if env_parts:
                parts.append("env " + " ".join(env_parts))
        prefix = "sudo -n " if self.use_sudo else ""
        cmd_parts = [shlex.quote(self.remote_bin), "api"] + [shlex.quote(str(a)) for a in args]
        return prefix + (" ".join(parts) + " " if parts else "") + " ".join(cmd_parts)

    def build_ssh_argv(self, remote_cmd: str) -> List[str]:
        ctl_path = os.path.join(_default_control_dir(), "angum-ssh-%C")
        argv = [
            self.ssh_bin,
            "-o", "BatchMode=yes",
            "-o", "ConnectTimeout=8",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ControlMaster=auto",
            "-o", f"ControlPersist={self.control_persist}",
            "-o", f"ControlPath={ctl_path}",
            "-p", str(self.port),
        ]
        if self.key_path:
            argv.extend(["-i", self.key_path])
        argv.append(f"{self.user}@{self.host}")
        argv.append(remote_cmd)
        return argv

    def api(self, *args: str, timeout: int = 90, extra_env: Optional[Dict[str, str]] = None) -> dict:
        if not self.host or not re.match(r"^[a-zA-Z0-9._:-]+$", self.host):
            return {"ok": False, "error": f"invalid SSH host: {self.host}"}
        remote_cmd = self.build_remote_command(list(args), extra_env=extra_env)
        argv = self.build_ssh_argv(remote_cmd)
        try:
            p = subprocess.run(argv, capture_output=True, text=True, timeout=timeout)
        except subprocess.TimeoutExpired:
            return {"ok": False, "error": f"SSH timeout ({self.node_id}): angum api {' '.join(map(str, args))}"}
        except Exception as e:
            return {"ok": False, "error": strip_ansi(str(e))}
        return _parse_api_stdout(p.stdout, p.stderr, p.returncode)


@dataclass
class NodeSpec:
    id: str
    label: str = ""
    transport: str = "ssh"  # local | ssh
    host: str = ""
    port: int = 22
    user: str = "root"
    key_path: str = ""
    remote_bin: str = DEFAULT_ANGUM_BIN
    enabled: bool = True
    tags: List[str] = field(default_factory=list)

    def to_dict(self) -> dict:
        return asdict(self)

    @classmethod
    def from_dict(cls, d: dict) -> "NodeSpec":
        return cls(
            id=str(d.get("id", "")),
            label=str(d.get("label", "") or d.get("id", "")),
            transport=str(d.get("transport", "ssh") or "ssh"),
            host=str(d.get("host", "")),
            port=int(d.get("port", 22) or 22),
            user=str(d.get("user", "root") or "root"),
            key_path=str(d.get("key_path", "")),
            remote_bin=str(d.get("remote_bin", DEFAULT_ANGUM_BIN) or DEFAULT_ANGUM_BIN),
            enabled=bool(d.get("enabled", True)),
            tags=list(d.get("tags", []) or []),
        )


class NodeRegistry:
    """Persistent registry of local + remote SSH nodes (/opt/angum/nodes.json)."""

    def __init__(self, path: str = DEFAULT_NODES_CONF, local_angum_bin: str = DEFAULT_ANGUM_BIN):
        self.path = path
        self.local_angum_bin = local_angum_bin
        self.nodes: Dict[str, NodeSpec] = {}
        self.load()

    def load(self) -> None:
        self.nodes = {}
        if os.path.isfile(self.path):
            try:
                with open(self.path, "r", encoding="utf-8") as f:
                    raw = json.load(f)
                for item in raw.get("nodes", []):
                    if isinstance(item, dict) and item.get("id"):
                        spec = NodeSpec.from_dict(item)
                        self.nodes[spec.id] = spec
            except Exception:
                pass
        if "local" not in self.nodes:
            self.nodes["local"] = NodeSpec(
                id="local",
                label="Local",
                transport="local",
                enabled=True,
            )

    def save(self) -> None:
        d_dir = os.path.dirname(os.path.abspath(self.path))
        os.makedirs(d_dir, exist_ok=True)
        payload = {
            "schema": 1,
            "nodes": [n.to_dict() for n in self.nodes.values()],
        }
        fd, tmp_p = tempfile.mkstemp(dir=d_dir, prefix=".nodes.tmp.")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as f:
                json.dump(payload, f, indent=2, ensure_ascii=False)
                f.write("\n")
            os.chmod(tmp_p, 0o600)
            os.replace(tmp_p, self.path)
        except Exception:
            try:
                os.unlink(tmp_p)
            except OSError:
                pass
            raise

    def upsert(self, spec: NodeSpec) -> None:
        if not re.match(r"^[a-zA-Z0-9_-]{1,32}$", spec.id):
            raise ValueError(f"Invalid node id: {spec.id}")
        self.nodes[spec.id] = spec
        self.save()

    def remove(self, node_id: str) -> bool:
        if node_id == "local" or node_id not in self.nodes:
            return False
        self.nodes.pop(node_id, None)
        self.save()
        return True

    def list_enabled(self) -> List[NodeSpec]:
        return [n for n in self.nodes.values() if n.enabled]

    def get_transport(self, node_id: str = "local") -> NodeTransport:
        spec = self.nodes.get(node_id)
        if not spec or spec.transport == "local":
            return LocalTransport(angum_bin=self.local_angum_bin, node_id=node_id)
        return SSHTransport(
            host=spec.host,
            port=spec.port,
            user=spec.user,
            key_path=spec.key_path,
            node_id=spec.id,
            remote_bin=spec.remote_bin,
        )
