"""Everything the Today's check page reads and writes.

The database does the maths and the checks (Steps 3-7b); this file only asks it.
"""
import csv
import io
from dataclasses import dataclass, field
from datetime import date, datetime, timedelta, timezone

from ..session import User
from ..supabase import supabase

EAT = timezone(timedelta(hours=3))

# Delivery pill: words and colour (style guide)
DELIVERY_LABELS = {
    "preparing": "Preparing", "out_for_delivery": "On delivery", "delivered": "Delivered",
    "part_delivered": "Part-delivered", "not_delivered": "Issue", "returned": "Returned",
    "cancelled": "Cancelled",
}
DELIVERY_TONE = {   # yellow = pending, green = delivered, red = issue, gray = neutral
    "preparing": "yellow", "out_for_delivery": "yellow", "delivered": "green",
    "part_delivered": "yellow", "not_delivered": "red", "returned": "gray", "cancelled": "gray",
}
# Payment pill colour: blue = paid, red = problem, yellow = paid too much
PAYMENT_TONE = {"paid": "blue", "short": "red", "over": "yellow", "not_recorded": "red", "cancelled": "gray"}

# What an admin can pick in the status popup
STATUS_CHOICES = ["preparing", "out_for_delivery", "delivered", "not_delivered", "returned", "cancelled"]


def today_eat() -> date:
    """Today's date in Kenya time."""
    return datetime.now(EAT).date()


def parse_day(value: str | None) -> date:
    """The day to show: from the address (?date=2026-11-21), or today."""
    try:
        return date.fromisoformat(value) if value else today_eat()
    except ValueError:
        return today_eat()


@dataclass
class Row:
    order_id: str
    good_id: str
    driver: str
    customer: str
    phone: str | None
    paid_by: str
    product: str
    quantity: int
    revenue: float
    status: str
    delivery_label: str      # e.g. "Delivered"
    delivery_tone: str       # pill colour
    payment_label: str       # e.g. "20 KES short"
    payment_tone: str        # pill colour
    has_code: bool
    amount_paid: float | None
    order_value: float
    can_edit: bool           # show arrows / bin / payment popup?
    first_of_order: bool     # first item of its order? (bin only shows here)
    order_items: int         # how many items the order has
    flagged: bool            # marked "mistake to fix"




@dataclass
class DayView:
    day: date
    rows: list[Row] = field(default_factory=list)          # the table
    summary: dict = field(default_factory=dict)            # the four cards
    nav: dict = field(default_factory=dict)                # sidebar counts
    riders: list[dict] = field(default_factory=list)       # "Add order" lists ↓
    farmers: list[dict] = field(default_factory=list)
    goods: list[dict] = field(default_factory=list)
    loaded_at: datetime = field(default_factory=lambda: datetime.now(EAT))

    @property
    def is_today(self) -> bool:
        return self.day == today_eat()

    @property
    def prev_day(self) -> date:
        return self.day - timedelta(days=1)

    @property
    def next_day(self) -> date:
        return self.day + timedelta(days=1)


def _paid_by(r: dict) -> str:
    """'Paid by' column text."""
    who = r.get("paid_by")
    name = r.get("paid_by_name")
    if who == "customer":
        return "Customer"
    if who == "rider":
        return f"Rider · {name}" if name else "Rider"
    if who == "other":
        return f"Other · {name}" if name else "Other"
    return "—"



def _to_rows(raw: list[dict], user: User) -> list[Row]:
    """Database list -> table lines, ready for the page."""
    items_per_order: dict[str, int] = {}
    for r in raw:
        items_per_order[r["order_id"]] = items_per_order.get(r["order_id"], 0) + 1

    rows, seen = [], set()
    for r in raw:
        rows.append(Row(
            order_id=r["order_id"], good_id=r["good_id"],
            driver=r["rider_name"] or "—", customer=r["customer"], phone=r["phone"],
            paid_by=_paid_by(r), product=r["item"],
            quantity=r["quantity"], revenue=float(r["revenue"]),
            status=r["status"],
            delivery_label=DELIVERY_LABELS.get(r["status"], r["status"]),
            delivery_tone=DELIVERY_TONE.get(r["status"], "gray"),
            payment_label=r["payment_label"],
            payment_tone=PAYMENT_TONE.get(r["payment_state"], "gray"),
            has_code=bool(r["has_code"]), amount_paid=r["amount_paid"],
            order_value=float(r["order_value"]),
            can_edit=bool(r["can_edit"]) and user.is_editor,
            first_of_order=r["order_id"] not in seen,
            order_items=items_per_order[r["order_id"]],
            flagged=bool(r["fix_flag"]),
        ))
        seen.add(r["order_id"])
    return rows


def load_day(user: User, day: date) -> DayView:
    """Everything the page needs for one day."""
    view = DayView(day=day)
    p = {"p_date": day.isoformat()}

    view.rows = _to_rows(supabase.rpc(user.token, "day_orders", p) or [], user)

    summary = supabase.rpc(user.token, "day_summary", p) or []
    view.summary = summary[0] if summary else {}

    nav = supabase.select(user.token, "v_nav_counts", "*")
    view.nav = nav[0] if nav else {}

    if user.is_editor:   # lists for "Add new order" (viewers don't need them)
        view.riders = supabase.select(user.token, "riders", "rider_id,name",
                                      {"is_voided": "false"}, order="name")
        view.farmers = supabase.select(user.token, "farmers", "farmer_id,name,phone",
                                       {"is_voided": "false"}, order="name")
        view.goods = supabase.select(user.token, "v_prices", "good_id,item,sell_price",
                                     order="sort_order")
    return view

def create_order(user: User, form: dict) -> str:
    """Saves a new order from the form. Returns its ID, e.g. ORD-042."""
    items = []
    for good_id, qty in zip(form.get("item_good", []), form.get("item_qty", [])):
        if good_id and qty and int(qty) > 0:          # skip empty item lines
            items.append({"good_id": good_id, "quantity": int(qty)})

    amount = form.get("amount_paid")
    return supabase.rpc(user.token, "create_order", {
        "p_date": form["date"],
        "p_rider_id": form.get("rider_id") or None,
        "p_items": items,
        "p_farmer_id": form.get("farmer_id") or None,
        "p_new_farmer_name": form.get("new_farmer_name") or None,
        "p_phone": form.get("phone") or None,
        "p_source": form.get("source") or "card_photo",
        "p_paid_by": form.get("paid_by") or None,
        "p_paid_by_name": form.get("paid_by_name") or None,
        "p_amount_paid": float(amount) if amount else None,
        "p_mpesa_code": form.get("mpesa_code") or None,
    })

def change_quantity(user: User, order_id: str, good_id: str, quantity: int,
                    reason: str | None = None) -> bool:
    """Sets one item's quantity. False = not allowed (e.g. already delivered)."""
    if quantity < 1:
        return False
    rows = supabase.update(user.token, "order_lines", {"quantity": quantity},
                           {"order_id": order_id, "good_id": good_id}, "order_id", reason=reason)
    return bool(rows)


def set_status(user: User, order_id: str, status: str, reason: str | None = None) -> None:
    """Changes an order's delivery status (admins)."""
    supabase.rpc(user.token, "set_order_status",
                 {"p_order_id": order_id, "p_status": status, "p_reason": reason or None})


def record_payment(user: User, order_id: str, amount: float, code: str) -> None:
    """Saves the total paid so far + its M-Pesa code."""
    supabase.rpc(user.token, "record_payment",
                 {"p_order_id": order_id, "p_amount_paid": amount, "p_mpesa_code": code})

def delete_order(user: User, order_id: str, reason: str | None = None,
                 restore: bool = False) -> None:
    """Hides an order (restore=True brings it back). Nothing is ever truly deleted."""
    supabase.rpc(user.token, "void_record",
                 {"p_table": "orders", "p_id": order_id,
                  "p_reason": reason or None, "p_restore": restore})

def export_csv(user: User, day: date) -> tuple[str, str]:
    """The day's table as a CSV file: (file name, contents). No M-Pesa codes."""
    view = load_day(user, day)
    out = io.StringIO()
    w = csv.writer(out)
    w.writerow(["Order", "Driver", "Customer", "Paid by", "Product", "Quantity",
                "Revenue (KES)", "Delivery", "Payment"])
    for r in view.rows:
        w.writerow([r.order_id, r.driver, r.customer, r.paid_by, r.product, r.quantity,
                    f"{r.revenue:.0f}", r.delivery_label, r.payment_label])
    return f"everylink-{day.isoformat()}.csv", out.getvalue()