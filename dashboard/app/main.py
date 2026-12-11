"""Everylink dashboard: creates the app and plugs the pieces in. No logic here.

Run (from dashboard/):  uvicorn app.main:app --reload
"""
from pathlib import Path

from fastapi import FastAPI
from fastapi.staticfiles import StaticFiles

from .config import check_settings
from .routers import auth
from .services.security import setup_security
from .routers import auth, today

check_settings()

app = FastAPI(title="Everylink", docs_url=None, redoc_url=None, openapi_url=None)
setup_security(app)

app.mount("/static", StaticFiles(directory=str(Path(__file__).parent / "static")), name="static")
app.include_router(auth.router)
app.include_router(auth.router)
app.include_router(today.router)