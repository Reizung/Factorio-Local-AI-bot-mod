"""Pure-stdlib Source RCON client for Factorio headless/server communication."""

from __future__ import annotations

import itertools
import json
import socket
import struct
import threading
from typing import Any


SERVERDATA_RESPONSE_VALUE = 0
SERVERDATA_AUTH_RESPONSE = 2
SERVERDATA_EXECCOMMAND = 2
SERVERDATA_AUTH = 3


class RconError(RuntimeError):
    """Base error for RCON connection, protocol, or JSON decoding failures."""


class RconAuthError(RconError):
    """Raised when RCON authentication fails."""


class RconClient:
    """Synchronous TCP Source RCON client supporting context-manager usage."""

    def __init__(
        self,
        host: str = "127.0.0.1",
        port: int = 27015,
        password: str = "",
        timeout: float = 5.0,
        auto_reconnect: bool = False,
    ) -> None:
        self.host = host
        self.port = int(port)
        self.password = password
        self.timeout = float(timeout)
        self.auto_reconnect = bool(auto_reconnect)
        self._sock: socket.socket | None = None
        self._id_counter = itertools.count(1)
        self._lock = threading.RLock()

    def is_connected(self) -> bool:
        """Return True if a TCP socket is currently held open."""
        return self._sock is not None

    def __enter__(self) -> RconClient:
        self.connect()
        return self

    def __exit__(self, exc_type: Any, exc: Any, tb: Any) -> None:
        self.close()

    def connect(self) -> None:
        """Open TCP socket and authenticate against the RCON server."""
        with self._lock:
            self.close()
            sock = socket.create_connection((self.host, self.port), timeout=self.timeout)
            sock.settimeout(self.timeout)
            self._sock = sock
            try:
                self._authenticate()
            except Exception:
                self.close()
                raise

    def close(self) -> None:
        """Close the RCON TCP socket if open."""
        with self._lock:
            if self._sock is not None:
                try:
                    self._sock.close()
                finally:
                    self._sock = None

    def _next_id(self) -> int:
        req_id = next(self._id_counter)
        if req_id >= 0x7FFFFFF0:
            self._id_counter = itertools.count(1)
        return req_id

    def _send_packet(self, req_id: int, ptype: int, body: str) -> None:
        if self._sock is None:
            raise RconError("RCON socket is not connected")
        body_bytes = body.encode("utf-8")
        # Length = 4 (id) + 4 (type) + len(body) + 2 (null terminators)
        length = 10 + len(body_bytes)
        packet = struct.pack("<iii", length, req_id, ptype) + body_bytes + b"\x00\x00"
        self._sock.sendall(packet)

    def _recv_exact(self, nbytes: int) -> bytes:
        if self._sock is None:
            raise RconError("RCON socket is not connected")
        chunks: list[bytes] = []
        remaining = nbytes
        while remaining > 0:
            chunk = self._sock.recv(remaining)
            if not chunk:
                raise RconError("RCON connection closed by server")
            chunks.append(chunk)
            remaining -= len(chunk)
        return b"".join(chunks)

    def _read_packet(self) -> tuple[int, int, str]:
        header = self._recv_exact(4)
        (length,) = struct.unpack("<i", header)
        if length < 10 or length > 10 * 1024 * 1024:
            raise RconError(f"Invalid RCON packet length: {length}")
        payload = self._recv_exact(length)
        req_id, ptype = struct.unpack("<ii", payload[:8])
        body_bytes = payload[8:-2]
        return req_id, ptype, body_bytes.decode("utf-8", errors="replace")

    def _authenticate(self) -> None:
        req_id = self._next_id()
        self._send_packet(req_id, SERVERDATA_AUTH, self.password)
        while True:
            resp_id, ptype, _body = self._read_packet()
            if ptype == SERVERDATA_AUTH_RESPONSE:
                if resp_id == -1 or resp_id != req_id:
                    raise RconAuthError("RCON authentication failed (bad password)")
                return

    def _execute_once(self, command: str) -> str:
        if self._sock is None:
            raise RconError("RCON socket is not connected")
        cmd = command if command.startswith("/") else f"/{command}"
        req_id = self._next_id()
        self._send_packet(req_id, SERVERDATA_EXECCOMMAND, cmd)

        chunks: list[str] = []
        self._sock.settimeout(self.timeout)
        while True:
            resp_id, _ptype, body = self._read_packet()
            if resp_id == req_id:
                chunks.append(body)
                break

        # Collect continuation packets if payload looks saturated (~4096 bytes)
        if len(chunks[0]) >= 4000:
            self._sock.settimeout(0.05)
            try:
                while True:
                    resp_id, _ptype, body = self._read_packet()
                    if resp_id == req_id:
                        chunks.append(body)
                        if len(body) < 4000:
                            break
            except TimeoutError:
                pass
            finally:
                self._sock.settimeout(self.timeout)

        return "".join(chunks)

    def execute(self, command: str) -> str:
        """Execute a console/RCON command and return the raw string response."""
        with self._lock:
            if not self.auto_reconnect:
                return self._execute_once(command)

            if self._sock is None:
                self.connect()
            try:
                return self._execute_once(command)
            except (OSError, RconError) as exc:
                if isinstance(exc, RconAuthError):
                    raise
                self.connect()
                return self._execute_once(command)

    def execute_json(self, command: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
        """Execute a mod JSON RCON command and decode its JSON object response."""
        with self._lock:
            base_cmd = command.lstrip("/")
            if payload is None:
                full_cmd = f"/{base_cmd}"
            else:
                serialized = json.dumps(payload, separators=(",", ":"), sort_keys=True)
                full_cmd = f"/{base_cmd} {serialized}"

            raw = self.execute(full_cmd).strip()
            if not raw:
                raise RconError(f"Empty RCON response for command {full_cmd!r}")
            try:
                decoded = json.loads(raw)
            except json.JSONDecodeError as exc:
                raise RconError(f"Invalid JSON from {full_cmd!r}: {raw!r}") from exc
            if not isinstance(decoded, dict):
                raise RconError(f"Expected JSON object from {full_cmd!r}, got {type(decoded).__name__}: {raw!r}")
            return decoded
