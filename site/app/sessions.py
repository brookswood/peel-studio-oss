"""SQLite session store and bounded in-memory one-use nonce store."""

from __future__ import annotations

import hashlib
import hmac
import os
import secrets
import sqlite3
import threading
import time
from collections import OrderedDict
from pathlib import Path
from typing import Callable


def _sha256_hex(value: str) -> str:
    return hashlib.sha256(value.encode("utf-8")).hexdigest()


class NonceStore:
    """Thread-safe, bounded in-memory store for one-use Google Sign-In nonces."""

    def __init__(
        self,
        *,
        ttl_seconds: int = 300,
        max_entries: int = 2048,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self._ttl_seconds = ttl_seconds
        self._max_entries = max_entries
        self._clock = clock
        self._lock = threading.Lock()
        # Maps sha256(nonce_id) -> (sha256(nonce), expires_at)
        self._entries: OrderedDict[str, tuple[str, float]] = OrderedDict()

    def _evict_expired_locked(self, now: float) -> None:
        expired_keys = [key for key, (_, exp) in self._entries.items() if exp <= now]
        for key in expired_keys:
            self._entries.pop(key, None)

    def issue(self) -> tuple[str, str]:
        """Mint a fresh (nonce_id, nonce) pair and store only their hashes."""
        nonce_id = secrets.token_urlsafe(32)
        nonce = secrets.token_urlsafe(32)
        id_hash = _sha256_hex(nonce_id)
        nonce_hash = _sha256_hex(nonce)
        now = self._clock()
        expires_at = now + self._ttl_seconds

        with self._lock:
            self._evict_expired_locked(now)
            while len(self._entries) >= self._max_entries:
                self._entries.popitem(last=False)
            self._entries[id_hash] = (nonce_hash, expires_at)

        return nonce_id, nonce

    def consume_and_verify(
        self, nonce_id: str | None, candidate_nonce: str | None
    ) -> bool:
        """Atomically consume the nonce entry and verify candidate_nonce in constant time."""
        if not nonce_id or not isinstance(nonce_id, str) or len(nonce_id) > 512:
            return False

        id_hash = _sha256_hex(nonce_id)
        now = self._clock()

        with self._lock:
            entry = self._entries.pop(id_hash, None)

        if entry is None:
            return False

        stored_nonce_hash, expires_at = entry
        if expires_at <= now:
            return False

        if (
            not candidate_nonce
            or not isinstance(candidate_nonce, str)
            or len(candidate_nonce) > 512
        ):
            return False

        candidate_hash = _sha256_hex(candidate_nonce)
        return hmac.compare_digest(stored_nonce_hash, candidate_hash)

    def size(self) -> int:
        with self._lock:
            return len(self._entries)


class SessionStore:
    """SQLite-backed opaque session store storing ONLY hashed session IDs and expiry."""

    def __init__(
        self,
        db_path: Path,
        *,
        ttl_seconds: int = 2592000,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self._db_path = db_path
        self._ttl_seconds = ttl_seconds
        self._clock = clock
        self._lock = threading.Lock()
        self._init_db()

    @property
    def db_path(self) -> Path:
        return self._db_path

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self._db_path), timeout=5.0, check_same_thread=False)
        conn.execute("PRAGMA busy_timeout = 5000")
        return conn

    def _init_db(self) -> None:
        parent = self._db_path.parent
        parent.mkdir(parents=True, exist_ok=True)
        try:
            os.chmod(parent, 0o700)
        except OSError:
            pass

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("PRAGMA journal_mode = WAL")
                conn.execute("PRAGMA synchronous = NORMAL")
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS sessions (
                        token_hash TEXT PRIMARY KEY,
                        expires_at INTEGER NOT NULL
                    )
                    """
                )
                conn.execute(
                    """
                    CREATE INDEX IF NOT EXISTS idx_sessions_expires_at
                    ON sessions (expires_at)
                    """
                )
                conn.commit()
            finally:
                conn.close()

            try:
                os.chmod(self._db_path, 0o600)
            except OSError:
                pass

    def create_session(self) -> tuple[str, int]:
        """Mint a 256-bit opaque session token and persist only sha256(token) + expires_at."""
        token = secrets.token_urlsafe(32)
        token_hash = _sha256_hex(token)
        now = int(self._clock())
        expires_at = now + self._ttl_seconds

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("DELETE FROM sessions WHERE expires_at <= ?", (now,))
                conn.execute(
                    "INSERT INTO sessions (token_hash, expires_at) VALUES (?, ?)",
                    (token_hash, expires_at),
                )
                conn.commit()
            finally:
                conn.close()

        return token, expires_at

    def validate_session(self, token: str | None) -> bool:
        """Check whether token maps to a non-expired session; purge expired rows."""
        if not token or not isinstance(token, str) or len(token) > 512:
            return False

        token_hash = _sha256_hex(token)
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("DELETE FROM sessions WHERE expires_at <= ?", (now,))
                row = conn.execute(
                    "SELECT expires_at FROM sessions WHERE token_hash = ?",
                    (token_hash,),
                ).fetchone()
                conn.commit()
            finally:
                conn.close()

        return row is not None and int(row[0]) > now

    def revoke_session(self, token: str | None) -> bool:
        """Delete a session hash from SQLite if present."""
        if not token or not isinstance(token, str) or len(token) > 512:
            return False

        token_hash = _sha256_hex(token)
        now = int(self._clock())

        with self._lock:
            conn = self._connect()
            try:
                conn.execute("DELETE FROM sessions WHERE expires_at <= ?", (now,))
                cursor = conn.execute(
                    "DELETE FROM sessions WHERE token_hash = ?",
                    (token_hash,),
                )
                conn.commit()
                return cursor.rowcount > 0
            finally:
                conn.close()
