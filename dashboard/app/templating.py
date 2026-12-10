"""Jinja2 templates and the small display helpers they use."""
from pathlib import Path

from fastapi.templating import Jinja2Templates

templates = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))


def kes(value) -> str:
    """12755.0 -> '12,755' (KES, no decimals, as in the style guide)."""
    if value is None or value == "":
        return "—"
    return f"{float(value):,.0f}"

templates.env.filters["kes"] = kes