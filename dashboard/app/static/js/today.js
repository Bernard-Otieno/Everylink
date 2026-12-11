// Small helpers for the Today's check page. The page still works without them.

function setupSearch() {
  // Typing in the search box hides rows that don't match
  const search = document.getElementById("row-search");
  const noMatch = document.getElementById("no-match");
  const rows = [...document.querySelectorAll(".tr[data-search]")];
  if (!search) return;

  const filter = () => {
    const q = search.value.trim().toLowerCase();
    let shown = 0;
    rows.forEach(r => {
      const hit = !q || r.dataset.search.includes(q);
      r.classList.toggle("hidden", !hit);
      if (hit) shown++;
    });
    if (noMatch) noMatch.classList.toggle("hidden", !(rows.length && shown === 0));
  };
  search.addEventListener("input", filter);

  document.querySelectorAll(".js-clear-search").forEach(b =>
    b.addEventListener("click", () => { search.value = ""; filter(); search.focus(); }));
}

function setupDateJump() {
  // Picking a date in the calendar opens that day straight away
  document.querySelectorAll(".js-autosubmit").forEach(i =>
    i.addEventListener("change", () => i.form.submit()));
}


function setupPopups() {
  // One popup open at a time; a click outside or Escape closes it
  const pops = [...document.querySelectorAll("details.pop")];

  pops.forEach(p => p.addEventListener("toggle", () => {
    if (p.open) pops.forEach(o => { if (o !== p) o.open = false; });
  }));

  document.addEventListener("click", e =>
    pops.forEach(p => { if (p.open && !p.contains(e.target)) p.open = false; }));

  document.addEventListener("keydown", e => {
    if (e.key === "Escape") pops.forEach(p => (p.open = false));
  });
}

function setupNewCustomer() {
  // "New customer's name" box only shows when "New customer…" is picked
  const cust = document.querySelector(".js-customer");
  const newName = document.querySelector(".js-new-customer");
  if (!cust || !newName) return;
  const sync = () => newName.classList.toggle("hidden", cust.value !== "");
  cust.addEventListener("change", sync);
  sync();
}

function setupAddItem() {
  // "+ Add another item" copies an empty item line
  const btn = document.querySelector(".js-add-item");
  const items = document.getElementById("items");
  if (!btn || !items) return;
  btn.addEventListener("click", () => {
    const row = items.querySelector(".item-row").cloneNode(true);
    row.querySelector("select").value = "";
    row.querySelector("select").required = false;
    row.querySelector("input").value = 1;
    items.appendChild(row);
  });
}

// Start everything once the page has loaded
document.addEventListener("DOMContentLoaded", () => {
  setupSearch();
  setupDateJump();
  setupPopups();
  setupNewCustomer();
  setupAddItem();
});
