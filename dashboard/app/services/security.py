"""Security setup for the app: sign-in cookie, safety headers, sign-in redirect."""
from fastapi import FastAPI, Request
from fastapi.responses import RedirectResponse
from starlette.middleware.sessions import SessionMiddleware

from ..config import settings
from ..session import NotSignedIn


def add_session_cookie(app: FastAPI) -> None:
    """The signed cookie that remembers who is signed in."""
    app.add_middleware(
        SessionMiddleware,
        secret_key=settings.session_secret,
        session_cookie="everylink_session",
        max_age=60 * 60 * 12,            # signed out after 12 hours
        same_site="lax",                 # not sent when other sites post to us
        https_only=settings.https_only,  # true once online
    )

def add_safety_headers(app: FastAPI) -> None:
    """Extra browser rules on every page."""
    @app.middleware("http")
    async def safety_headers(request: Request, call_next):
        response = await call_next(request)
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "same-origin"
        response.headers["Content-Security-Policy"] = (
            "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; "
            "font-src 'self'; form-action 'self'; frame-ancestors 'none'")
        return response


def add_signin_redirect(app: FastAPI) -> None:
    """Anyone not signed in (or whose sign-in ran out) goes to the login page."""
    @app.exception_handler(NotSignedIn)
    async def not_signed_in(request: Request, exc: NotSignedIn):
        return RedirectResponse("/login", status_code=303)

def setup_security(app: FastAPI) -> None:
    """Switches on all the security pieces above."""
    add_safety_headers(app)
    add_session_cookie(app)
    add_signin_redirect(app)