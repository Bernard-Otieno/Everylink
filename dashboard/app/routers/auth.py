"""Sign in and sign out."""
from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import RedirectResponse

from ..session import check_csrf, csrf_token, start_session
from ..supabase import SupabaseError, supabase
from ..templating import templates

router = APIRouter()


@router.get("/login")
def login_page(request: Request, error: str | None = None):
    return templates.TemplateResponse(request, "login.html", {"error": error, "csrf": csrf_token(request)})


@router.post("/login", dependencies=[Depends(check_csrf)])
def login(request: Request, email: str = Form(...), password: str = Form(...)):
    try:
        auth = supabase.sign_in(email.strip().lower(), password)
    except SupabaseError as e:
        return templates.TemplateResponse(request, "login.html",
                                          {"error": str(e), "csrf": csrf_token(request), "email": email},
                                          status_code=401)
    start_session(request, auth)
    return RedirectResponse("/today", status_code=303)

@router.post("/logout", dependencies=[Depends(check_csrf)])
def logout(request: Request):
    token = request.session.get("access_token")
    if token:
        supabase.sign_out(token)
    request.session.clear()
    return RedirectResponse("/login", status_code=303)