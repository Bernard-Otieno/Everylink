"""Who is signed in, kept in a signed, http-only cookie.

- The cookie holds the Supabase tokens; JavaScript on the page cannot read it.
- Tokens are refreshed automatically shortly before they expire.
- Every form carries a CSRF token, so other websites cannot post on your behalf.
"""
import secrets
import time
from dataclasses import dataclass

from fastapi import Depends, HTTPException, Request

from .supabase import SupabaseError, supabase

ROLE_LABELS = {"admin": "Admin", "operations": "Operations manager", "driver": "Driver", "viewer": "Viewer"}


@dataclass
class User:
    token: str
    user_id: str
    name: str
    role: str
    can_see_money: bool

    @property
    def is_admin(self) -> bool:
        return self.role == "admin"

    @property
    def is_editor(self) -> bool:
        return self.role in ("admin", "operations", "driver")

    @property
    def role_label(self) -> str:
        return ROLE_LABELS.get(self.role, self.role)


class NotSignedIn(Exception):
    pass


def start_session(request: Request, auth: dict) -> None:
    request.session.clear()
    request.session.update({
        "access_token": auth["access_token"],
        "refresh_token": auth["refresh_token"],
        "expires_at": auth.get("expires_at") or int(time.time()) + int(auth.get("expires_in", 3600)),
        "csrf": secrets.token_urlsafe(24),
        "auth_uid": (auth.get("user") or {}).get("id"),
    })


def _fresh_token(request: Request) -> str:
    s = request.session
    if "access_token" not in s:
        raise NotSignedIn()
    if int(s.get("expires_at", 0)) - 60 < time.time():      # refresh a minute early
        try:
            auth = supabase.refresh(s["refresh_token"])
        except SupabaseError:
            s.clear()
            raise NotSignedIn()
        csrf, uid = s.get("csrf"), s.get("auth_uid")
        start_session(request, auth)
        s["csrf"] = csrf or s["csrf"]
        s["auth_uid"] = s.get("auth_uid") or uid
    return s["access_token"]


def current_user(request: Request) -> User:
    token = _fresh_token(request)
    try:
        rows = supabase.select(token, "users", "user_id,name,role,can_see_money,is_active",
                               {"auth_user_id": request.session.get("auth_uid")})
    except SupabaseError:
        request.session.clear()
        raise NotSignedIn()
    me = [r for r in rows if r.get("is_active")]
    if not me:                        # login exists but no active Everylink user
        request.session.clear()
        raise NotSignedIn()
    row = me[0]
    return User(token=token, user_id=row["user_id"], name=row["name"], role=row["role"],
                can_see_money=bool(row["can_see_money"]) or row["role"] == "admin")


def csrf_token(request: Request) -> str:
    if "csrf" not in request.session:
        request.session["csrf"] = secrets.token_urlsafe(24)
    return request.session["csrf"]


async def check_csrf(request: Request) -> None:
    form = await request.form()
    if not secrets.compare_digest(str(form.get("csrf", "")), str(request.session.get("csrf", ""))):
        raise HTTPException(status_code=400, detail="This form has expired. Reload the page and try again.")


def require_user(request: Request) -> User:
    return current_user(request)


def require_editor(user: User = Depends(require_user)) -> User:
    if not user.is_editor:
        raise HTTPException(status_code=403, detail="Viewers can look, but not change anything.")
    return user


def require_admin(user: User = Depends(require_user)) -> User:
    if not user.is_admin:
        raise HTTPException(status_code=403, detail="Only an admin can change delivery status.")
    return user


def flash(request: Request, message: str, kind: str = "info", undo: dict | None = None) -> None:
    """A one-time message shown at the top of the next page (with an optional Undo)."""
    request.session["flash"] = {"message": message, "kind": kind, "undo": undo}


def pop_flash(request: Request) -> dict | None:
    return request.session.pop("flash", None)