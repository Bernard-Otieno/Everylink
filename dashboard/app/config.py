"""Settings, read from environment variables (or the .env file in dashboard/).

Only the PUBLIC anon key is used here. The service_role key never belongs in this app.
"""
import os
from dataclasses import dataclass
from pathlib import Path


def _load_dotenv() -> None:
    env = Path(__file__).resolve().parent.parent / ".env"
    if not env.exists():
        return
    for line in env.read_text(encoding="utf-8").splitlines():
        line = line.strip()
        if line and not line.startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            os.environ.setdefault(key.strip(), value.strip().strip('"').strip("'"))


_load_dotenv()


@dataclass(frozen=True)
class Settings:
    supabase_url: str = os.environ.get("SUPABASE_URL", "").rstrip("/")
    supabase_anon_key: str = os.environ.get("SUPABASE_ANON_KEY", "")
    session_secret: str = os.environ.get("SESSION_SECRET", "")
    # True when the site runs on https (online). Keep False on your laptop.
    https_only: bool = os.environ.get("HTTPS_ONLY", "false").lower() == "true"
    hub_name: str = os.environ.get("HUB_NAME", "Kilgoris hub")

def check_settings() -> None:
    """Stops the app starting with missing or weak settings."""
    if not settings.supabase_url or not settings.supabase_anon_key:
        raise RuntimeError("Set SUPABASE_URL and SUPABASE_ANON_KEY in .env.")
    if len(settings.session_secret) < 32:
        raise RuntimeError("Set SESSION_SECRET in .env to a long random value.")

settings = Settings()