"""Talks to Supabase: sign-in (Auth) and data (the REST API).

Every data call is made WITH THE SIGNED-IN PERSON'S TOKEN, so the database's
own rules (RLS, Steps 3-5) decide what they may see and change.
"""
from typing import Any

import httpx

from .config import settings


class SupabaseError(Exception):
    """A refusal or error from Supabase, with a message people can read."""


def _message(resp: httpx.Response) -> str:
    try:
        body = resp.json()
    except ValueError:
        return resp.text or f"Error {resp.status_code}"
    if isinstance(body, dict):
        return (body.get("message") or body.get("msg") or body.get("error_description")
                or body.get("error") or f"Error {resp.status_code}")
    return str(body)


class SupabaseClient:
    def __init__(self, url: str = settings.supabase_url, anon_key: str = settings.supabase_anon_key):
        self.url = url
        self.anon_key = anon_key
        self.http = httpx.Client(timeout=15)

    # ------------------------------------------------------------ sign-in
    def sign_in(self, email: str, password: str) -> dict:
        r = self.http.post(f"{self.url}/auth/v1/token", params={"grant_type": "password"},
                           headers={"apikey": self.anon_key}, json={"email": email, "password": password})
        if r.status_code != 200:
            raise SupabaseError("Wrong email or password.")
        return r.json()

    def refresh(self, refresh_token: str) -> dict:
        r = self.http.post(f"{self.url}/auth/v1/token", params={"grant_type": "refresh_token"},
                           headers={"apikey": self.anon_key}, json={"refresh_token": refresh_token})
        if r.status_code != 200:
            raise SupabaseError("Your session ended. Please sign in again.")
        return r.json()

    def sign_out(self, token: str) -> None:
        try:
            self.http.post(f"{self.url}/auth/v1/logout", headers=self._headers(token))
        except httpx.HTTPError:
            pass

    # ------------------------------------------------------------ data
    def _headers(self, token: str, reason: str | None = None) -> dict:
        h = {"apikey": self.anon_key, "Authorization": f"Bearer {token}"}
        if reason:
            h["x-change-reason"] = reason
        return h

    def rpc(self, token: str, fn: str, params: dict | None = None, reason: str | None = None) -> Any:
        """Calls a database function, e.g. day_orders."""
        r = self.http.post(f"{self.url}/rest/v1/rpc/{fn}", headers=self._headers(token, reason), json=params or {})
        if r.status_code >= 400:
            raise SupabaseError(_message(r))
        return r.json() if r.content else None

    def select(self, token: str, table: str, columns: str, filters: dict | None = None,
               order: str | None = None) -> list[dict]:
        """Reads rows. filters = {"column": value} means column equals value."""
        params = {"select": columns}
        for k, v in (filters or {}).items():
            params[k] = f"eq.{v}"
        if order:
            params["order"] = order
        r = self.http.get(f"{self.url}/rest/v1/{table}", headers=self._headers(token), params=params)
        if r.status_code >= 400:
            raise SupabaseError(_message(r))
        return r.json()

    def update(self, token: str, table: str, values: dict, filters: dict, returning: str,
               reason: str | None = None) -> list[dict]:
        """Changes rows. An empty list back means the person may not change them."""
        params = {k: f"eq.{v}" for k, v in filters.items()}
        params["select"] = returning
        h = self._headers(token, reason) | {"Prefer": "return=representation"}
        r = self.http.patch(f"{self.url}/rest/v1/{table}", headers=h, params=params, json=values)
        if r.status_code >= 400:
            raise SupabaseError(_message(r))
        return r.json()


supabase = SupabaseClient()