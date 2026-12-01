"""Helpers shared by the lab scripts: find PostgreSQL binaries, pick a free port, run a throwaway cluster."""
from __future__ import annotations

import glob
import os
import shutil
import socket
import subprocess
from pathlib import Path

import psycopg
from psycopg.rows import dict_row


def find_pg_bin(explicit: str | None) -> Path | None:
    candidates = [explicit, os.environ.get("PG_BIN")]
    which = shutil.which("initdb")
    if which:
        candidates.append(str(Path(which).parent))
    candidates += sorted(glob.glob("/opt/homebrew/opt/postgresql@*/bin"), reverse=True)
    candidates += sorted(glob.glob("/usr/lib/postgresql/*/bin"), reverse=True)
    for c in candidates:
        if c and (Path(c) / "initdb").exists() and (Path(c) / "pg_basebackup").exists():
            return Path(c)
    return None


def free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


class Cluster:
    def __init__(self, pg_bin: Path, datadir: Path, port: int, log_file: Path) -> None:
        self.bin, self.dir, self.port, self.log_file = pg_bin, datadir, port, log_file

    def start(self, extra: str = "") -> None:
        opts = (f"-p {self.port} -c listen_addresses=127.0.0.1 -c unix_socket_directories= -c max_connections=60 "
                f"-c wal_level=replica -c max_wal_senders=5 -c max_replication_slots=5 -c hot_standby=on {extra}").strip()
        run([self.bin / "pg_ctl", "-D", self.dir, "-w", "-l", self.log_file, "-o", opts, "start"])

    def stop(self, mode: str = "fast") -> None:
        subprocess.run([self.bin / "pg_ctl", "-D", self.dir, "-m", mode, "-w", "stop"], capture_output=True)

    def connect(self) -> psycopg.Connection:
        return psycopg.connect(host="127.0.0.1", port=self.port, user="postgres", dbname="postgres",
                               autocommit=True, row_factory=dict_row, connect_timeout=5)


def run(cmd: list) -> str:
    try:
        return subprocess.run([str(c) for c in cmd], check=True, capture_output=True, text=True).stdout
    except subprocess.CalledProcessError as exc:
        raise RuntimeError(f"{Path(str(cmd[0])).name} failed: {exc.stderr.strip() or exc.stdout.strip()}") from exc
