"""Sign in with Apple identity token verifier using PyJWT[crypto].

Security invariants:
- Strictly enforces RS256 (rejects alg=none, HS256, or any non-RS256 algorithm).
- Fetches Apple JWKS strictly from the fixed HTTPS URL
  https://appleid.apple.com/auth/keys (never user-supplied).
- Caches JWKS with TTL and cooldown-gated single refresh on unknown kid.
- Enforces iss == "https://appleid.apple.com", aud == bundle_id, required claims
  (sub, exp, iat, iss, aud, nonce), future iat rejection beyond small clock skew,
  and constant-time nonce == sha256(raw_nonce).hexdigest().
- Zero dependency on email claim (works seamlessly with Hide My Email or omitted email).
"""

from __future__ import annotations

import hashlib
import threading
import time
from dataclasses import dataclass
from typing import Any, Callable

import httpx
import jwt
from jwt import PyJWK

from app.config import APPLE_ISSUER, APPLE_JWKS_URL, DEFAULT_APPLE_BUNDLE_ID
from app.security import constant_time_equals


class AppleTokenVerificationError(ValueError):
    """Raised when an Apple identity token fails cryptographic or claim validation."""


@dataclass(frozen=True)
class AppleIdentity:
    sub: str
    email: str | None = None


def _default_jwks_fetcher(timeout_seconds: float) -> dict[str, Any]:
    response = httpx.get(
        APPLE_JWKS_URL,
        timeout=timeout_seconds,
        follow_redirects=False,
        headers={"Accept": "application/json"},
    )
    response.raise_for_status()
    payload = response.json()
    if not isinstance(payload, dict) or not isinstance(payload.get("keys"), list):
        raise AppleTokenVerificationError("Malformed Apple JWKS response")
    return payload


class AppleTokenVerifier:
    """Verifies Apple Sign In identity JWTs against Apple's cached RS256 JWKS."""

    def __init__(
        self,
        *,
        bundle_id: str = DEFAULT_APPLE_BUNDLE_ID,
        jwks_ttl_seconds: int = 3600,
        jwks_timeout_seconds: float = 5.0,
        refresh_cooldown_seconds: int = 30,
        iat_max_skew_seconds: int = 60,
        jwks_fetcher: Callable[[], dict[str, Any]] | None = None,
        clock: Callable[[], float] | None = None,
    ) -> None:
        self._bundle_id = bundle_id
        self._jwks_ttl_seconds = max(60, int(jwks_ttl_seconds))
        self._jwks_timeout_seconds = max(1.0, float(jwks_timeout_seconds))
        self._refresh_cooldown_seconds = max(1, int(refresh_cooldown_seconds))
        self._iat_max_skew_seconds = max(0, int(iat_max_skew_seconds))
        self._jwks_fetcher = jwks_fetcher or (
            lambda: _default_jwks_fetcher(self._jwks_timeout_seconds)
        )
        self._clock = clock or time.time

        self._lock = threading.Lock()
        self._keys_by_kid: dict[str, Any] = {}
        self._cache_expires_at: float = 0.0
        self._last_refresh_at: float = 0.0

    def verify_identity_token(
        self,
        identity_token: str,
        *,
        raw_nonce: str,
    ) -> AppleIdentity:
        if not isinstance(identity_token, str) or not identity_token.strip():
            raise AppleTokenVerificationError("Missing Apple identity token")
        if not isinstance(raw_nonce, str) or not raw_nonce:
            raise AppleTokenVerificationError("Missing nonce")

        try:
            header = jwt.get_unverified_header(identity_token)
        except jwt.PyJWTError as exc:
            raise AppleTokenVerificationError("Malformed JWT header") from exc

        alg = header.get("alg")
        if alg != "RS256":
            raise AppleTokenVerificationError("Unsupported JWT algorithm")

        kid = header.get("kid")
        if not isinstance(kid, str) or not kid.strip():
            raise AppleTokenVerificationError("Missing JWT kid header")

        signing_key = self._resolve_signing_key(kid)

        try:
            claims = jwt.decode(
                identity_token,
                key=signing_key,
                algorithms=["RS256"],
                audience=self._bundle_id,
                issuer=APPLE_ISSUER,
                options={
                    "require": ["sub", "exp", "iat", "iss", "aud", "nonce"],
                    "verify_signature": True,
                    "verify_exp": True,
                    "verify_iat": True,
                    "verify_iss": True,
                    "verify_aud": True,
                },
            )
        except jwt.PyJWTError as exc:
            raise AppleTokenVerificationError("Invalid Apple identity token") from exc

        now = self._clock()

        iat = claims.get("iat")
        if not isinstance(iat, (int, float)) or isinstance(iat, bool):
            raise AppleTokenVerificationError("Invalid iat claim")
        if float(iat) > now + self._iat_max_skew_seconds:
            raise AppleTokenVerificationError("Token iat is too far in the future")

        exp = claims.get("exp")
        if not isinstance(exp, (int, float)) or isinstance(exp, bool):
            raise AppleTokenVerificationError("Invalid exp claim")
        if float(exp) <= now:
            raise AppleTokenVerificationError("Token has expired")

        sub = claims.get("sub")
        if not isinstance(sub, str) or not sub.strip():
            raise AppleTokenVerificationError("Missing or empty sub claim")

        token_nonce = claims.get("nonce")
        if not isinstance(token_nonce, str) or not token_nonce:
            raise AppleTokenVerificationError("Missing nonce claim")

        expected_nonce_hash = hashlib.sha256(raw_nonce.encode("utf-8")).hexdigest()
        if not constant_time_equals(token_nonce, expected_nonce_hash):
            raise AppleTokenVerificationError("Nonce mismatch")

        raw_email = claims.get("email")
        email = (
            raw_email.strip()
            if isinstance(raw_email, str) and raw_email.strip()
            else None
        )
        return AppleIdentity(sub=sub.strip(), email=email)

    def _resolve_signing_key(self, kid: str) -> Any:
        now = self._clock()
        with self._lock:
            if now < self._cache_expires_at and kid in self._keys_by_kid:
                return self._keys_by_kid[kid]

            needs_initial_or_expired_refresh = (
                not self._keys_by_kid or now >= self._cache_expires_at
            )
            can_cooldown_refresh = (
                now - self._last_refresh_at >= self._refresh_cooldown_seconds
            )

            if not needs_initial_or_expired_refresh and not can_cooldown_refresh:
                raise AppleTokenVerificationError("Unknown Apple signing key")

            self._refresh_jwks_locked(now)
            key = self._keys_by_kid.get(kid)
            if key is None:
                raise AppleTokenVerificationError("Unknown Apple signing key")
            return key

    def _refresh_jwks_locked(self, now: float) -> None:
        self._last_refresh_at = now
        try:
            jwks_payload = self._jwks_fetcher()
        except AppleTokenVerificationError:
            raise
        except Exception as exc:
            raise AppleTokenVerificationError("Failed to fetch Apple JWKS") from exc

        keys = jwks_payload.get("keys")
        if not isinstance(keys, list):
            raise AppleTokenVerificationError("Malformed Apple JWKS payload")

        parsed_keys: dict[str, Any] = {}
        for jwk_dict in keys:
            if not isinstance(jwk_dict, dict):
                continue
            jwk_kid = jwk_dict.get("kid")
            jwk_kty = jwk_dict.get("kty")
            if not isinstance(jwk_kid, str) or not jwk_kid.strip() or jwk_kty != "RSA":
                continue
            try:
                parsed_keys[jwk_kid] = PyJWK.from_dict(jwk_dict).key
            except Exception:
                continue

        if not parsed_keys:
            raise AppleTokenVerificationError("No valid RSA keys in Apple JWKS")

        self._keys_by_kid = parsed_keys
        self._cache_expires_at = now + self._jwks_ttl_seconds
