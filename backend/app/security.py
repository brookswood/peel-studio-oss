"""Cryptographic primitives, password hashing, session signing, and rate limiting.

- Supports Argon2id (via argon2-cffi when installed) and stdlib scrypt with
  per-hash random salt and constant-time comparison (hmac.compare_digest).
- Signs expiring session tokens with HMAC-SHA256 and supports jti revocation.
- Enforces sliding-window per-key rate limiting returning Retry-After seconds.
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
from collections import deque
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

# Secure scrypt parameters (stdlib hashlib.scrypt)
SCRYPT_PREFIX = "scrypt"
SCRYPT_N = 2**14
SCRYPT_R = 8
SCRYPT_P = 1
SCRYPT_DKLEN = 32
SCRYPT_SALT_BYTES = 16
SCRYPT_MAXMEM = 64 * 1024 * 1024

# Dummy hash used to equalize timing when username does not match review user
_DUMMY_SCRYPT_SALT = b"\x00" * SCRYPT_SALT_BYTES


def _b64url_encode(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def _b64url_decode(data: str) -> bytes:
    padding = "=" * (-len(data) % 4)
    return base64.urlsafe_b64decode((data + padding).encode("ascii"))


def hash_password(password: str, *, algorithm: str = "auto") -> str:
    """Hash a plaintext password using a strong salted KDF.

    algorithm:
      - "auto": uses argon2id if argon2-cffi is installed, else stdlib scrypt
      - "argon2id": requires argon2-cffi
      - "scrypt": always uses Python stdlib hashlib.scrypt
    """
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

    # Enforce safe minimum KDF work factors and salt/key lengths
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
        # Format: ['', 'argon2id', 'v=19', 'm=...,t=...,p=...', '<salt>', '<hash>']
        if len(parts) != 6:
            return False
        return all(bool(segment) for segment in parts[1:])

    if stored_hash.startswith(f"{SCRYPT_PREFIX}$"):
        return _parse_scrypt_hash(stored_hash) is not None

    return False


def verify_password(password: str, stored_hash: str) -> bool:
    """Verify plaintext password against a stored strong hash in constant time."""
    if not isinstance(password, str) or not password or not is_valid_password_hash(stored_hash):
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
    """Perform constant-cost KDF work to mitigate username-timing side channels."""
    hashlib.scrypt(
        password.encode("utf-8"),
        salt=_DUMMY_SCRYPT_SALT,
        n=SCRYPT_N,
        r=SCRYPT_R,
        p=SCRYPT_P,
        maxmem=SCRYPT_MAXMEM,
        dklen=SCRYPT_DKLEN,
    )


def constant_time_equals(a: str, b: str) -> bool:
    return hmac.compare_digest(a.encode("utf-8"), b.encode("utf-8"))


@dataclass(frozen=True)
class SessionClaims:
    """Verified, tamper-evident session claims."""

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


class SessionError(Exception):
    """Raised when a session token is invalid, expired, tampered, or revoked."""


class SessionManager:
    """HMAC-SHA256 signed session tokens with expiry and jti revocation."""

    def __init__(
        self,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self._clock = clock or time.time
        self._revoked_jtis: set[str] = set()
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
        now = int(self._clock())
        claims = SessionClaims(
            jti=secrets.token_urlsafe(18),
            user_id=user_id,
            tenant_id=tenant_id,
            role=role,
            is_admin=bool(is_admin),
            auth_provider=auth_provider,
            display_name=display_name,
            email=email,
            iat=now,
            exp=now + ttl_seconds,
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

    def verify_token(self, token: str, *, secret: str) -> SessionClaims:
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
        if not isinstance(payload, dict) or any(k not in payload for k in required_fields):
            raise SessionError("Malformed session claims")

        now = int(self._clock())
        if int(payload["exp"]) <= now:
            raise SessionError("Session expired")

        jti = str(payload["jti"])
        with self._lock:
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
            exp=int(payload["exp"]),
        )

    def revoke(self, jti: str) -> None:
        with self._lock:
            self._revoked_jtis.add(jti)


class SlidingWindowRateLimiter:
    """In-memory sliding-window rate limiter supporting multiple keys per request."""

    def __init__(
        self,
        *,
        max_attempts: int = 5,
        window_seconds: int = 60,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self.max_attempts = max_attempts
        self.window_seconds = window_seconds
        self._clock = clock or time.monotonic
        self._events: dict[str, deque[float]] = {}
        self._lock = threading.Lock()

    def check_and_record(self, keys: list[str]) -> tuple[bool, int]:
        """Check whether all keys are within rate limits; if so, record this attempt.

        Returns (allowed, retry_after_seconds).
        """
        now = self._clock()
        cutoff = now - self.window_seconds
        unique_keys = [k for k in dict.fromkeys(keys) if k]

        with self._lock:
            retry_after = 0
            for key in unique_keys:
                bucket = self._events.setdefault(key, deque())
                while bucket and bucket[0] <= cutoff:
                    bucket.popleft()
                if len(bucket) >= self.max_attempts:
                    wait = math.ceil((bucket[0] + self.window_seconds) - now)
                    retry_after = max(retry_after, max(1, wait))

            if retry_after > 0:
                return False, retry_after

            for key in unique_keys:
                self._events[key].append(now)

            return True, 0
