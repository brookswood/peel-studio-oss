"""Cryptographic primitives, password hashing, session tokens, challenges, and rate limiting.

- Supports Argon2id ($argon2id$... via argon2-cffi) and stdlib scrypt
  (scrypt$N$r$p$salt$dk) matching Peel Studio's backend hash format.
- Constant-time string comparison and dummy password work to resist timing probes.
- Isolated HMAC-SHA256 session tokens with bounded locked revocation store.
- Bounded locked single-use CSPRNG challenge store for Sign in with Apple nonces.
- Sliding-window rate limiter enforcing BOTH per-IP and global limits.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import math
import secrets
import threading
import time
from collections import OrderedDict, deque
from dataclasses import dataclass
from typing import Callable

try:
    from argon2 import PasswordHasher as _Argon2PasswordHasher
    from argon2.exceptions import InvalidHashError as _Argon2InvalidHashError
    from argon2.exceptions import VerifyMismatchError as _Argon2VerifyMismatchError

    _ARGON2_HASHER = _Argon2PasswordHasher(
        time_cost=3,
        memory_cost=65536,
        parallelism=2,
        hash_len=32,
        salt_len=16,
    )
    HAS_ARGON2 = True
except ImportError:  # pragma: no cover
    _ARGON2_HASHER = None
    _Argon2InvalidHashError = ValueError
    _Argon2VerifyMismatchError = ValueError
    HAS_ARGON2 = False

SCRYPT_PREFIX = "scrypt"
SCRYPT_N = 2**14
SCRYPT_R = 8
SCRYPT_P = 1
SCRYPT_DKLEN = 32
SCRYPT_SALT_BYTES = 16
SCRYPT_MAXMEM = 64 * 1024 * 1024

_DUMMY_SCRYPT_SALT = b"\x00" * SCRYPT_SALT_BYTES
_MIN_SECRET_BYTES = 32


def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64url_decode(data: str) -> bytes:
    padding = "=" * (-len(data) % 4)
    return base64.urlsafe_b64decode((data + padding).encode("ascii"))


def constant_time_equals(left: str, right: str) -> bool:
    """Compare two strings in constant time."""
    if not isinstance(left, str) or not isinstance(right, str):
        return False
    return hmac.compare_digest(left.encode("utf-8"), right.encode("utf-8"))


def hash_password(password: str, *, algorithm: str = "auto") -> str:
    """Hash a plaintext password using Argon2id (preferred) or stdlib scrypt."""
    if not isinstance(password, str) or not password:
        raise ValueError("Password must be a non-empty string")

    if algorithm == "argon2id" or (algorithm == "auto" and HAS_ARGON2):
        if not HAS_ARGON2 or _ARGON2_HASHER is None:
            raise RuntimeError("argon2-cffi is not installed")
        return _ARGON2_HASHER.hash(password)

    if algorithm in ("scrypt", "auto"):
        salt = secrets.token_bytes(SCRYPT_SALT_BYTES)
        derived = hashlib.scrypt(
            password.encode("utf-8"),
            salt=salt,
            n=SCRYPT_N,
            r=SCRYPT_R,
            p=SCRYPT_P,
            maxmem=SCRYPT_MAXMEM,
            dklen=SCRYPT_DKLEN,
        )
        return (
            f"{SCRYPT_PREFIX}${SCRYPT_N}${SCRYPT_R}${SCRYPT_P}$"
            f"{_b64url_encode(salt)}${_b64url_encode(derived)}"
        )

    raise ValueError(f"Unsupported password hash algorithm: {algorithm}")


def _parse_scrypt_hash(stored_hash: str) -> tuple[int, int, int, bytes, bytes] | None:
    parts = stored_hash.split("$")
    if len(parts) != 6 or parts[0] != SCRYPT_PREFIX:
        return None
    try:
        n = int(parts[1])
        r = int(parts[2])
        p = int(parts[3])
        salt = _b64url_decode(parts[4])
        expected_dk = _b64url_decode(parts[5])
    except (ValueError, TypeError):
        return None

    if n < 2**14 or (n & (n - 1)) != 0 or r < 8 or p < 1:
        return None
    if len(salt) < 16 or len(expected_dk) < 32:
        return None
    return n, r, p, salt, expected_dk


def is_valid_password_hash(stored_hash: str | None) -> bool:
    """Strictly validate that a configured hash is a supported strong salted hash."""
    if not stored_hash or not isinstance(stored_hash, str):
        return False

    if stored_hash.startswith("$argon2id$"):
        if not HAS_ARGON2:
            return False
        parts = stored_hash.split("$")
        if len(parts) != 6:
            return False
        return all(bool(segment) for segment in parts[1:])

    if stored_hash.startswith(f"{SCRYPT_PREFIX}$"):
        return _parse_scrypt_hash(stored_hash) is not None

    return False


def verify_password(password: str, stored_hash: str) -> bool:
    """Verify plaintext password against a stored strong hash in constant time."""
    if (
        not isinstance(password, str)
        or not password
        or not is_valid_password_hash(stored_hash)
    ):
        return False

    if stored_hash.startswith("$argon2id$"):
        if not HAS_ARGON2 or _ARGON2_HASHER is None:
            return False
        try:
            return bool(_ARGON2_HASHER.verify(stored_hash, password))
        except (_Argon2VerifyMismatchError, _Argon2InvalidHashError, ValueError):
            return False

    parsed = _parse_scrypt_hash(stored_hash)
    if parsed is None:
        return False
    n, r, p, salt, expected_dk = parsed
    derived = hashlib.scrypt(
        password.encode("utf-8"),
        salt=salt,
        n=n,
        r=r,
        p=p,
        maxmem=SCRYPT_MAXMEM,
        dklen=len(expected_dk),
    )
    return hmac.compare_digest(derived, expected_dk)


def dummy_password_work(password: str) -> None:
    """Run constant-cost KDF work to equalize timing for non-matching usernames."""
    candidate = password if isinstance(password, str) else ""
    hashlib.scrypt(
        candidate.encode("utf-8"),
        salt=_DUMMY_SCRYPT_SALT,
        n=SCRYPT_N,
        r=SCRYPT_R,
        p=SCRYPT_P,
        maxmem=SCRYPT_MAXMEM,
        dklen=SCRYPT_DKLEN,
    )


class SessionError(ValueError):
    """Raised when a session token is invalid, malformed, expired, or revoked."""


@dataclass(frozen=True)
class SessionClaims:
    jti: str
    user_id: str
    tenant_id: str
    role: str
    is_admin: bool
    auth_provider: str
    display_name: str
    email: str | None
    iat: int
    exp: int


class SessionManager:
    """HMAC-SHA256 session token minter/verifier with bounded locked revocation store."""

    def __init__(
        self,
        *,
        clock: Callable[[], float] | None = None,
        max_revocations: int = 10000,
    ) -> None:
        self._clock = clock or time.time
        self._max_revocations = max(64, int(max_revocations))
        self._revoked_jtis: OrderedDict[str, int] = OrderedDict()
        self._lock = threading.Lock()

    def mint_token(
        self,
        *,
        secret: str,
        user_id: str,
        tenant_id: str,
        role: str,
        is_admin: bool,
        auth_provider: str,
        display_name: str,
        email: str | None = None,
        ttl_seconds: int = 86400,
    ) -> tuple[str, SessionClaims]:
        if not secret or len(secret) < _MIN_SECRET_BYTES:
            raise SessionError("Session signing secret is not configured")

        now = int(self._clock())
        claims = SessionClaims(
            jti=secrets.token_urlsafe(24),
            user_id=user_id,
            tenant_id=tenant_id,
            role=role,
            is_admin=bool(is_admin),
            auth_provider=auth_provider,
            display_name=display_name,
            email=email,
            iat=now,
            exp=now + int(ttl_seconds),
        )
        payload = {
            "jti": claims.jti,
            "user_id": claims.user_id,
            "tenant_id": claims.tenant_id,
            "role": claims.role,
            "is_admin": claims.is_admin,
            "auth_provider": claims.auth_provider,
            "display_name": claims.display_name,
            "email": claims.email,
            "iat": claims.iat,
            "exp": claims.exp,
        }
        payload_bytes = json.dumps(
            payload, separators=(",", ":"), sort_keys=True
        ).encode("utf-8")
        encoded_payload = _b64url_encode(payload_bytes)
        sig = hmac.new(
            secret.encode("utf-8"),
            encoded_payload.encode("ascii"),
            hashlib.sha256,
        ).digest()
        token = f"{encoded_payload}.{_b64url_encode(sig)}"
        return token, claims

    def verify_token(
        self,
        token: str,
        *,
        secret: str,
        check_revocation: bool = True,
    ) -> SessionClaims:
        if not secret or len(secret) < _MIN_SECRET_BYTES:
            raise SessionError("Session signing secret is not configured")
        if not token or "." not in token:
            raise SessionError("Invalid session token")
        parts = token.split(".")
        if len(parts) != 2:
            raise SessionError("Invalid session token")

        encoded_payload, encoded_sig = parts
        expected_sig = hmac.new(
            secret.encode("utf-8"),
            encoded_payload.encode("ascii"),
            hashlib.sha256,
        ).digest()

        try:
            provided_sig = _b64url_decode(encoded_sig)
        except Exception as exc:
            raise SessionError("Invalid session signature") from exc

        if not hmac.compare_digest(provided_sig, expected_sig):
            raise SessionError("Invalid session signature")

        try:
            payload = json.loads(_b64url_decode(encoded_payload).decode("utf-8"))
        except Exception as exc:
            raise SessionError("Malformed session payload") from exc

        required_fields = (
            "jti",
            "user_id",
            "tenant_id",
            "role",
            "is_admin",
            "auth_provider",
            "display_name",
            "iat",
            "exp",
        )
        if not isinstance(payload, dict) or any(
            k not in payload for k in required_fields
        ):
            raise SessionError("Malformed session claims")

        now = int(self._clock())
        exp = int(payload["exp"])
        if exp <= now:
            raise SessionError("Session expired")

        jti = str(payload["jti"])
        if check_revocation:
            with self._lock:
                self._prune_revocations_locked(now)
                if jti in self._revoked_jtis:
                    raise SessionError("Session revoked")

        return SessionClaims(
            jti=jti,
            user_id=str(payload["user_id"]),
            tenant_id=str(payload["tenant_id"]),
            role=str(payload["role"]),
            is_admin=bool(payload["is_admin"]),
            auth_provider=str(payload["auth_provider"]),
            display_name=str(payload["display_name"]),
            email=payload.get("email"),
            iat=int(payload["iat"]),
            exp=exp,
        )

    def revoke(self, jti: str, *, exp: int | None = None) -> None:
        if not jti:
            return
        now = int(self._clock())
        effective_exp = exp if (exp is not None and exp > now) else (now + 86400)
        with self._lock:
            self._prune_revocations_locked(now)
            if jti in self._revoked_jtis:
                self._revoked_jtis.move_to_end(jti)
                self._revoked_jtis[jti] = effective_exp
                return
            while len(self._revoked_jtis) >= self._max_revocations:
                self._revoked_jtis.popitem(last=False)
            self._revoked_jtis[jti] = effective_exp

    def _prune_revocations_locked(self, now: int) -> None:
        expired = [k for k, exp_ts in self._revoked_jtis.items() if exp_ts <= now]
        for k in expired:
            del self._revoked_jtis[k]


@dataclass(frozen=True)
class AppleChallengeRecord:
    challenge_id: str
    nonce: str
    nonce_sha256: str
    expires_at: int


class AppleChallengeStore:
    """Bounded, thread-safe single-use CSPRNG challenge cache for Apple Sign In."""

    def __init__(
        self,
        *,
        ttl_seconds: int = 300,
        max_entries: int = 2048,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self._ttl_seconds = max(30, int(ttl_seconds))
        self._max_entries = max(16, int(max_entries))
        self._clock = clock or time.time
        self._entries: OrderedDict[str, AppleChallengeRecord] = OrderedDict()
        self._lock = threading.Lock()

    def issue_challenge(self) -> AppleChallengeRecord:
        now = int(self._clock())
        challenge_id = secrets.token_urlsafe(32)
        nonce = secrets.token_urlsafe(32)
        nonce_sha256 = hashlib.sha256(nonce.encode("utf-8")).hexdigest()
        record = AppleChallengeRecord(
            challenge_id=challenge_id,
            nonce=nonce,
            nonce_sha256=nonce_sha256,
            expires_at=now + self._ttl_seconds,
        )
        with self._lock:
            self._prune_expired_locked(now)
            while len(self._entries) >= self._max_entries:
                self._entries.popitem(last=False)
            self._entries[challenge_id] = record
        return record

    def consume_challenge(self, challenge_id: str, raw_nonce: str) -> bool:
        """Atomically delete challenge_id on first read and verify TTL + nonce."""
        if not challenge_id or not raw_nonce:
            return False
        now = int(self._clock())
        with self._lock:
            record = self._entries.pop(challenge_id, None)
        if record is None:
            return False
        if now >= record.expires_at:
            return False
        return constant_time_equals(raw_nonce, record.nonce)

    def _prune_expired_locked(self, now: int) -> None:
        expired = [
            cid for cid, rec in self._entries.items() if now >= rec.expires_at
        ]
        for cid in expired:
            del self._entries[cid]


class SlidingWindowRateLimiter:
    """In-memory sliding-window rate limiter enforcing BOTH per-IP and global limits."""

    def __init__(
        self,
        *,
        per_ip_max_attempts: int = 20,
        global_max_attempts: int = 200,
        window_seconds: int = 60,
        max_tracked_keys: int = 10000,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.per_ip_max_attempts = max(1, int(per_ip_max_attempts))
        self.global_max_attempts = max(1, int(global_max_attempts))
        self.window_seconds = max(1, int(window_seconds))
        self._max_tracked_keys = max(64, int(max_tracked_keys))
        self._clock = clock or time.monotonic
        self._ip_events: OrderedDict[str, deque[float]] = OrderedDict()
        self._global_events: dict[str, deque[float]] = {}
        self._lock = threading.Lock()

    def check_and_record(
        self,
        *,
        ip_key: str,
        global_key: str = "global",
    ) -> tuple[bool, int]:
        """Enforce both per-IP and global rate limits; record only if both allow.

        Returns (allowed, retry_after_seconds).
        """
        now = self._clock()
        cutoff = now - self.window_seconds

        with self._lock:
            # Prune global bucket
            global_bucket = self._global_events.setdefault(global_key, deque())
            while global_bucket and global_bucket[0] <= cutoff:
                global_bucket.popleft()

            # Prune IP bucket
            ip_bucket = self._ip_events.get(ip_key)
            if ip_bucket is not None:
                while ip_bucket and ip_bucket[0] <= cutoff:
                    ip_bucket.popleft()
                if not ip_bucket:
                    del self._ip_events[ip_key]
                    ip_bucket = None

            retry_after = 0
            if ip_bucket is not None and len(ip_bucket) >= self.per_ip_max_attempts:
                wait = math.ceil((ip_bucket[0] + self.window_seconds) - now)
                retry_after = max(retry_after, max(1, wait))

            if len(global_bucket) >= self.global_max_attempts:
                wait = math.ceil((global_bucket[0] + self.window_seconds) - now)
                retry_after = max(retry_after, max(1, wait))

            if retry_after > 0:
                return False, retry_after

            if ip_bucket is None:
                if len(self._ip_events) >= self._max_tracked_keys:
                    self._evict_stale_ip_keys_locked(cutoff)
                while len(self._ip_events) >= self._max_tracked_keys:
                    self._ip_events.popitem(last=False)
                ip_bucket = deque()
                self._ip_events[ip_key] = ip_bucket
            else:
                self._ip_events.move_to_end(ip_key)

            ip_bucket.append(now)
            global_bucket.append(now)
            return True, 0

    def _evict_stale_ip_keys_locked(self, cutoff: float) -> None:
        stale = [
            key
            for key, bucket in self._ip_events.items()
            if not bucket or bucket[-1] <= cutoff
        ]
        for key in stale:
            del self._ip_events[key]
