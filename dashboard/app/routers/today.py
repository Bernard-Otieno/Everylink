"""Today's check: thin routes. Read what was clicked -> call the service -> show the page."""
from fastapi import APIRouter, Depends, Form, Request
from fastapi.responses import RedirectResponse, Response

from ..services import today_service as svc
from ..session import (User, check_csrf, csrf_token, flash, pop_flash,
                       require_editor, require_user,  require_admin)
from ..supabase import SupabaseError
from ..templating import templates


router = APIRouter()


def _back(day: str) -> RedirectResponse:
    """After any button: go back to the same day's page."""
    return RedirectResponse(f"/today?date={day}", status_code=303)


@router.get("/")
def home():
    """The site's front door goes straight to Today's check."""
    return RedirectResponse("/today", status_code=303)

@router.get("/today")
def today_page(request: Request, date: str | None = None, user: User = Depends(require_user)):
    """Shows Today's check for the chosen day."""
    day = svc.parse_day(date)
    error = None
    try:
        view = svc.load_day(user, day)
    except SupabaseError as e:
        view, error = svc.DayView(day=day), str(e)
    return templates.TemplateResponse(request, "today.html", {
        "user": user, "view": view, "csrf": csrf_token(request),
        "flash": pop_flash(request), "error": error,
        "status_choices": svc.STATUS_CHOICES, "labels": svc.DELIVERY_LABELS,
    })

@router.post("/today/orders", dependencies=[Depends(check_csrf)])
async def add_order(request: Request, user: User = Depends(require_editor)):
    """'Save order' button."""
    form = await request.form()
    data = {k: form.get(k) for k in form.keys()}
    data["item_good"] = form.getlist("item_good")     # several item lines
    data["item_qty"] = form.getlist("item_qty")
    try:
        order_id = svc.create_order(user, data)
        flash(request, f"Order {order_id} saved.", "ok")
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(data.get("date", ""))


@router.post("/today/orders/{order_id}/quantity", dependencies=[Depends(check_csrf)])
def change_quantity(request: Request, order_id: str, good_id: str = Form(...),
                    quantity: int = Form(...), date: str = Form(...), reason: str = Form(""),
                    user: User = Depends(require_editor)):
    """‹ › arrows on a row."""
    try:
        if not svc.change_quantity(user, order_id, good_id, quantity, reason or None):
            flash(request, "That quantity can't be changed. Use \"Flag a mistake\" or ask an admin.", "error")
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(date)

@router.post("/today/orders/{order_id}/status", dependencies=[Depends(check_csrf)])
def change_status(request: Request, order_id: str, status: str = Form(...), date: str = Form(...),
                  reason: str = Form(""), user: User = Depends(require_admin)):
    """Delivery pill popup (admins)."""
    try:
        svc.set_status(user, order_id, status, reason)
        flash(request, f"{order_id} is now {svc.DELIVERY_LABELS.get(status, status).lower()}.", "ok")
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(date)

@router.post("/today/orders/{order_id}/payment", dependencies=[Depends(check_csrf)])
def add_payment(request: Request, order_id: str, amount_paid: float = Form(...),
                mpesa_code: str = Form(""), date: str = Form(...),
                user: User = Depends(require_editor)):
    """'Save payment' in the payment popup."""
    try:
        svc.record_payment(user, order_id, amount_paid, mpesa_code)
        flash(request, f"Payment saved on {order_id}.", "ok")
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(date)


@router.post("/today/orders/{order_id}/delete", dependencies=[Depends(check_csrf)])
def delete_order(request: Request, order_id: str, date: str = Form(...), reason: str = Form(""),
                 user: User = Depends(require_editor)):
    """Bin on a row."""
    try:
        svc.delete_order(user, order_id, reason)
        flash(request, f"Order {order_id} removed.", "ok", undo={"order_id": order_id})
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(date)


@router.post("/today/orders/{order_id}/restore", dependencies=[Depends(check_csrf)])
def restore_order(request: Request, order_id: str, date: str = Form(...),
                  user: User = Depends(require_editor)):
    """'Undo' after a delete."""
    try:
        svc.delete_order(user, order_id, f"Undo by {user.name}", restore=True)
        flash(request, f"Order {order_id} is back.", "ok")
    except SupabaseError as e:
        flash(request, str(e), "error")
    return _back(date)

@router.get("/today/export.csv")
def export(date: str | None = None, user: User = Depends(require_user)):
    """'Export CSV' button."""
    name, content = svc.export_csv(user, svc.parse_day(date))
    return Response(content, media_type="text/csv",
                    headers={"Content-Disposition": f'attachment; filename="{name}"'})
