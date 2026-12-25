"""Google ID token verification with strict audience, issuer, and email checks.

Never trusts any client-supplied username or email string as identity. Identity
comes solely from the cryptographically verified Google ID token claims (`sub`
and `email` with `email_verified == True`).
"""

from __future__ import annotations

from dataclasses import dataclass
from typing import Any, Protocol

from google.auth.transport import requests as google_requests
from google.oauth2 import id_token as google_id_token

VALID_GOOGLE_ISSUERS = frozenset({"accounts.google.com", "https://accounts.google.com"})


class GoogleTokenVerificationError(Exception):
    """Raised when a Google ID token fails cryptographic or claim validation."""


@dataclass(frozen=True)
class VerifiedGoogleIdentity:
    """Verified identity extracted strictly from a Google ID token."""

    sub: str
    email: str
    name: str
    picture: str | None = None


class GoogleTokenVerifier(Protocol):
    """Injectable protocol for verifying Google ID tokens."""

    def verify(
        self, token: str, allowed_client_ids: tuple[str, ...]
    ) -> VerifiedGoogleIdentity: ...


def validate_google_claims(
    claims: dict[str, Any], allowed_client_ids: tuple[str, ...]
) -> VerifiedGoogleIdentity:
    """Validate required claims on a decoded Google ID token."""
    if not isinstance(claims, dict):
        raise GoogleTokenVerificationError("Invalid token claims")

    issuer = claims.get("iss")
    if issuer not in VALID_GOOGLE_ISSUERS:
        raise GoogleTokenVerificationError("Invalid token issuer")

    audience = claims.get("aud")
    if not audience or audience not in allowed_client_ids:
        raise GoogleTokenVerificationError("Invalid token audience")

    sub = claims.get("sub")
    if not isinstance(sub, str) or not sub.strip():
        raise GoogleTokenVerificationError("Missing subject claim")

    email_verified = claims.get("email_verified")
    if email_verified is not True:
        raise GoogleTokenVerificationError("Google email is not verified")

    email = claims.get("email")
    if not isinstance(email, str) or "@" not in email:
        raise GoogleTokenVerificationError("Missing verified email claim")

    normalized_email = email.strip().lower()
    display_name = str(claims.get("name") or normalized_email.split("@")[0]).strip()
    picture = claims.get("picture")
    return VerifiedGoogleIdentity(
        sub=sub.strip(),
        email=normalized_email,
        name=display_name or "Peel Studio Creator",
        picture=str(picture) if isinstance(picture, str) and picture else None,
    )


class RealGoogleTokenVerifier:
    """Production Google ID token verifier using google-auth."""

    def __init__(self) -> None:
        self._request = google_requests.Request()

    def verify(
        self, token: str, allowed_client_ids: tuple[str, ...]
    ) -> VerifiedGoogleIdentity:
        if not token or not token.strip():
            raise GoogleTokenVerificationError("Missing Google ID token")
        if not allowed_client_ids:
            raise GoogleTokenVerificationError("No Google OAuth client IDs configured")

        try:
            # Pass audience=None so google-auth verifies signature & exp, then we
            # strictly check `aud` against the full tuple of Web + iOS client IDs.
            claims = google_id_token.verify_oauth2_token(
                token.strip(),
                self._request,
                audience=None,
            )
        except Exception as exc:
            raise GoogleTokenVerificationError("Google ID token verification failed") from exc

        return validate_google_claims(claims, allowed_client_ids)
