"""Google ID token RS256 verification against fixed Google JWKS endpoint."""

from __future__ import annotations

import threading
import time
from dataclasses import dataclass
from typing import Any, Callable

import httpx
import jwt
from jwt.algorithms import RSAAlgorithm

GOOGLE_JWKS_URL = "https://www.googleapis.com/oauth2/v3/certs"
GOOGLE_ISSUERS = ("https://accounts.google.com", "accounts.google.com")
ALLOWED_ALGORITHMS = ("RS256",)
CLOCK_SKEW_SECONDS = 60
MAX_TOKEN_BYTES = 8192


class GoogleTokenError(Exception):
    """Raised when a Google ID token fails signature or claim verification."""


class JwksFetchError(Exception):
    """Raised when Google JWKS cannot be retrieved or parsed."""


@dataclass(frozen=True)
class VerifiedGoogleIdentity:
    """Verified identity claims extracted from a Google ID token."""

    sub: str
    email: str
    nonce: str


JwksFetcher = Callable[[str], dict[str, Any]]


def default_jwks_fetcher(url: str) -> dict[str, Any]:
    """Fetch Google JWKS JSON with strict no-redirect and timeout limits."""
    if url != GOOGLE_JWKS_URL:
        raise JwksFetchError("Unexpected JWKS URL")
    try:
        with httpx.Client(follow_redirects=False, timeout=5.0) as client:
            response = client.get(url, headers={"Accept": "application/json"})
    except httpx.HTTPError as exc:
        raise JwksFetchError("Failed to fetch Google JWKS") from exc

    if response.status_code != 200:
        raise JwksFetchError(f"Google JWKS returned status {response.status_code}")

    try:
        payload = response.json()
    except ValueError as exc:
        raise JwksFetchError("Google JWKS response was not valid JSON") from exc

    if not isinstance(payload, dict) or not isinstance(payload.get("keys"), list):
        raise JwksFetchError("Google JWKS payload missing keys list")

    return payload


class GoogleIdTokenVerifier:
    """Verifies Google RS256 ID tokens using cached JWKS with cooldown refresh."""

    def __init__(
        self,
        *,
        client_id: str,
        jwks_fetcher: JwksFetcher | None = None,
        cache_ttl_seconds: int = 3600,
        refresh_cooldown_seconds: int = 60,
        clock: Callable[[], float] = time.time,
    ) -> None:
        self._client_id = client_id
        self._jwks_fetcher = jwks_fetcher or default_jwks_fetcher
        self._cache_ttl_seconds = cache_ttl_seconds
        self._refresh_cooldown_seconds = refresh_cooldown_seconds
        self._clock = clock
        self._lock = threading.Lock()
        self._keys_by_kid: dict[str, Any] = {}
        self._cache_expires_at: float = 0.0
        self._last_fetch_at: float = 0.0

    def _parse_jwks(self, jwks: dict[str, Any]) -> dict[str, Any]:
        raw_keys = jwks.get("keys")
        if not isinstance(raw_keys, list):
            raise JwksFetchError("JWKS payload missing keys list")

        parsed: dict[str, Any] = {}
        for item in raw_keys:
            if not isinstance(item, dict):
                continue
            kid = item.get("kid")
            if not isinstance(kid, str) or not kid:
                continue
            if item.get("kty") != "RSA":
                continue
            use = item.get("use")
            if use is not None and use != "sig":
                continue
            alg = item.get("alg")
            if alg is not None and alg != "RS256":
                continue
            try:
                parsed[kid] = RSAAlgorithm.from_jwk(item)
            except Exception:
                continue

        if not parsed:
            raise JwksFetchError("No usable RSA signing keys found in JWKS")
        return parsed

    def _get_signing_key(self, kid: str) -> Any:
        now = self._clock()
        with self._lock:
            if now < self._cache_expires_at and kid in self._keys_by_kid:
                return self._keys_by_kid[kid]

            # Refresh if cache is expired, or if kid is unknown and cooldown has elapsed.
            should_refresh = now >= self._cache_expires_at or (
                now - self._last_fetch_at >= self._refresh_cooldown_seconds
            )
            if should_refresh:
                jwks = self._jwks_fetcher(GOOGLE_JWKS_URL)
                self._keys_by_kid = self._parse_jwks(jwks)
                self._last_fetch_at = now
                self._cache_expires_at = now + self._cache_ttl_seconds

            key = self._keys_by_kid.get(kid)

        if key is None:
            raise GoogleTokenError("Unknown signing key")
        return key

    def verify(self, token: str) -> VerifiedGoogleIdentity:
        """Verify a Google RS256 ID token and return validated identity claims."""
        if not isinstance(token, str) or not token or len(token) > MAX_TOKEN_BYTES:
            raise GoogleTokenError("Invalid ID token format")
        if token.count(".") != 2:
            raise GoogleTokenError("Invalid ID token structure")

        try:
            header = jwt.get_unverified_header(token)
        except jwt.PyJWTError as exc:
            raise GoogleTokenError("Malformed ID token header") from exc

        if header.get("alg") != "RS256":
            raise GoogleTokenError("Unsupported ID token algorithm")

        kid = header.get("kid")
        if not isinstance(kid, str) or not kid:
            raise GoogleTokenError("Missing signing key identifier")

        signing_key = self._get_signing_key(kid)

        try:
            claims = jwt.decode(
                token,
                key=signing_key,
                algorithms=list(ALLOWED_ALGORITHMS),
                audience=self._client_id,
                issuer=GOOGLE_ISSUERS,
                leeway=CLOCK_SKEW_SECONDS,
                options={
                    "require": [
                        "sub",
                        "exp",
                        "iat",
                        "iss",
                        "aud",
                        "nonce",
                        "email",
                        "email_verified",
                    ],
                    "verify_signature": True,
                    "verify_exp": True,
                    "verify_iat": True,
                    "verify_aud": True,
                    "verify_iss": True,
                },
            )
        except jwt.PyJWTError as exc:
            raise GoogleTokenError("ID token verification failed") from exc

        now = self._clock()
        iat = claims.get("iat")
        exp = claims.get("exp")
        if not isinstance(iat, (int, float)) or not isinstance(exp, (int, float)):
            raise GoogleTokenError("Invalid token timestamps")
        if iat > now + CLOCK_SKEW_SECONDS:
            raise GoogleTokenError("ID token issued in the future")
        if exp <= now - CLOCK_SKEW_SECONDS:
            raise GoogleTokenError("ID token expired")

        if claims.get("iss") not in GOOGLE_ISSUERS:
            raise GoogleTokenError("Invalid token issuer")
        if claims.get("aud") != self._client_id:
            raise GoogleTokenError("Invalid token audience")

        sub = claims.get("sub")
        if not isinstance(sub, str) or not sub.strip():
            raise GoogleTokenError("Invalid token subject")

        nonce = claims.get("nonce")
        if not isinstance(nonce, str) or not nonce:
            raise GoogleTokenError("Missing token nonce")

        if claims.get("email_verified") is not True:
            raise GoogleTokenError("Google account email is not verified")

        email = claims.get("email")
        if not isinstance(email, str) or not email.strip():
            raise GoogleTokenError("Missing token email")

        return VerifiedGoogleIdentity(
            sub=sub.strip(),
            email=email.strip().lower(),
            nonce=nonce,
        )
