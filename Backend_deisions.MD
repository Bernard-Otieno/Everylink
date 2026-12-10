# Everylink backend: decisions (10/12/2026)

Sources reconciled: live "Everylink data architecture" page (09/12), Developer handoff v1.1 (Figma), mockups, approach doc (01/12), the current Google Sheets, and Bernard's answers on 10/12. Bernard's answers win; then the handoff; then the live page.

## Guiding principle: forgiveness
- Making a mistake should never feel like a catastrophe. Everything can be undone or flagged; nothing is lost.
- Nothing is deleted for good (records are hidden and can be restored); every change is logged with the old value.
- Strict only where it protects people: one M-Pesa code per order; no Delivered without a code; no permanent deletes.
- Built (Step 5c): undo your own delete; reasons only where money or stock is affected; "Flag a mistake" on any order you can see, even after delivery; admin "undo this change" from the change log; messages that say what to do next.
- For the dashboard: an Undo button for a few seconds after each save or delete; a "Recently deleted" list; confirm boxes that say "You can undo this".

## Guiding principle: security first
- Basic security now, then step it up. Never trade it away for convenience.
- Passwords are never stored by us: Supabase Auth keeps only a salted bcrypt hash. Never write passwords in sheets, chats or code.
- Strong, unique passwords kept in a password manager, including the shared viewer account.
- Two-step login (MFA) on the accounts that control everything: Supabase dashboard and GitHub.
- Public sign-ups turned off in Supabase Auth: only an admin creates logins.
- Only the public (anon) key ever goes in the app. The service_role key and database password never go in the app or on GitHub.
- GitHub repo private (the data load contains farmers' names and phones). .gitignore keeps out node_modules, .env, supabase/.temp.
- RLS on every table (Step 5); money columns closed on the tables.
- Later, as we grow: MFA for admins in the app, shorter sessions, login alerts, regular backups (supabase db dump), a security review before more users join.

## Storage
- Supabase (Postgres) is the database. All data in the Google Sheets (Everylink-Order-Tracker-Official and Everylink-Money-Tracker) is migrated into it.
- The mockup note "Google Sheet is the source of truth" is out of date.
- Hub: Kilgoris (fixed for the PoC).
- Main purpose: catch mismatches at once (e.g. Order Tracker vs Money Tracker: Jaclinde 1,000 vs 890; Hellen 510 vs 470; codes missing in one sheet).

## Tables
- Base: the live page's tables and column names (is_voided, quantity, entered_by, good_prices, deliveries + delivery_lines, future columns).
- Added from the mockups: reorder level on goods; soap half/piece counted against the whole bar; farmer note; "not a farmer" flag; auth_user_id on users; entered_by on farmers; fix_flag / fix_note on orders.
- Dropped: order_payments (see Payments).

## Orders vs sales (key rule)
- An ORDER is what the farmer asked for (card photo or phone call). It can be entered with no M-Pesa code and no payment.
- A SALE is an order that has an M-Pesa code AND is delivered.
- An order cannot be marked Delivered (or Part-delivered) without at least one M-Pesa code.
- Amount paid cannot be recorded without an M-Pesa code.
- Sales, margin and still-to-collect count sales only. Orders with no code show as Unconfirmed.

## Payments (handoff model)
- One running amount_paid per order; instalments update the total. M-Pesa codes kept in their own field on the order (not a payment history). A code can be used on one order only (old migrated orders may share one, e.g. one farmer paying for two).
- Equal to order value = Paid; different = "N KES short/over"; blank = Not recorded (not zero).
- Payment timing: Order or Delivery. Short payments marked Still owed or Discount, with a note.
- Payment issues = delivered orders with missing or mismatched payment, excluding discounts.
- Orders 29/10-04/11: skip the amount check, show "Before 5 Nov".
- Farmer payments live on the order. money_in holds other money in (start-up capital, top-ups). Cash = money_in + amount paid on orders - money_out, by order date for farmer payments.

## Order status
- New order = Preparing. Admins toggle: Out for delivery, Delivered, Part-delivered, Not delivered / issue, Returned, Cancelled. Changes can go both ways.
- Every change after Preparing writes a delivery record; part-delivered and returned record exact items.
- Returns restock through the delivery record only (not a separate stock entry), so stock is never restocked twice.
- Issue reported = Not delivered / issue.
- Cancel after delivery: confirm, restore stock, note any refund.

## Roles
- Admin: edits everything (incl. delivered orders with a reason, prices that already apply with a reason, who entered a record), toggles status, restores anything. Cannot delete for good or edit the change log (on purpose).
- Operations manager: sees everything except money (cash, budget, buying prices, margins); adds orders (incl. phone orders), stock; edits and deletes only what they entered.
- Driver: sees own orders; adds phone orders; edits/deletes own orders only before Delivered.
- Viewer: read-only. Seniors see everything incl. money. Songa sees orders only for now (approach doc); a money privilege can be switched on later (users.can_see_money).
- Delete = hidden but kept (voided), logged, can be restored.
- Edits made directly in the Supabase Table Editor skip role rules and are logged with no name: emergencies only.

## Logins (Step 7)
- First: Bernard and Collins (admin), and one shared viewer account (no money). The viewer login uses an address on our own domain (e.g. bernard+viewer@rift.africa), so any password-reset email comes back to us, never to a stranger.
- Later: drivers, operations manager, and seniors with their own emails.

## Security (Step 5)
- RLS on all 16 tables; visitors with only the public key get nothing.
- Margin, item cost and buying price cannot be read from the tables; the views show them to admin and seniors only.
- Views always show "Unrestricted" in Supabase (Postgres cannot put RLS on views). They are protected because visitors are refused and each view checks the person itself. Expected Security Advisor warning: "security definer views".
- A refused edit can change 0 rows without an error; the app should tell the person when nothing changed.

## Customers
- Each farmer has an ID; links use IDs, never phones.
- Shared phones are flagged; admin resolves Same person / Shared phone; never auto-merged.
- Customers metric = unique farmers (non-cancelled). Tags: Same phone, No phone, To check, Not a farmer.
- Come back = 2+ non-cancelled orders on different dates.

## Orders
- Required: date, rider, customer's M-Pesa name, at least one item. Phone optional, no warning when blank.
- Delivery preference (Weekly / Daily): optional field per order, kept for the card data. Not shown on Statistics (farmers would buy daily if the right goods are there).
- Riders: Tukuyio (Simon Tukuiyo), Edward (Edward Morira), Thomas Kimuria, Alex Bosire, Sankale, Musaya Joshua.

## Prices
- Price log: applies from, item, selling price, buying price, changed by, note. New prices apply today or later, from 00:00 EAT (admin can correct with a reason).
- Seed the 15 items in the Prices tab, effective 05/11/2026. Orders 29/10-04/11 keep their existing values.
- Order lines copy order-date prices; values are saved, not recalculated.
- Unit margin = selling - buying; margin % = margin / selling. Salt 1 kg cost 42.5. Soap half/piece cost 0 (margin 100%). No transport, incentives, airtime or printing in margin.

## Stock
- Unit = purchased pack. Added = purchases + signed adjustments (reason required).
- On hand = added - delivered; available = on hand - undelivered (excluding cancelled).
- Status: Short (< 0, red), Reorder (<= threshold, orange), OK, Not stocked (never purchased, grey), "-" (no threshold). Negative stock never blocks an order.
- Soap: buy whole 1 kg bars only (confirmed in the Prices and Stock tabs); half = 0.5, piece = 0.25 ("See 1 kg bar").

## Metrics (handoff section 5)
- All metrics by order date, EAT, Mon-Sun weeks.
- Exclude cancellations: orders, customers, paid, items per order, phone calls.
- Sales only (code + delivered): sales, margin, margin %, average margin per sale, units sold, still to collect.
- Compare with the preceding equal period; zero prior = New; All time = no comparison.

## Incentive
- KES 100 per 10 delivered orders; incentive payments are money_out rows with rider_id.

## Budget
- Plan from the Budget plan tab: start 16/11/2026, 15 weeks, averages from 26/10 to 15/11.
- Field visits (e.g. Kisii) are rare one-offs kept out of the plan (category field_visit).

## Data load (Step 6)
- Order Tracker gives items, rider, date; Money Tracker gives order IDs, M-Pesa codes, amounts paid. All old orders are is_legacy.
- Odd records loaded and flagged "Import" in Data checks: missing codes (Dismas ORD-016, Tukuyio ORD-033), 11-character codes (Musaya ORD-030, airtime 28/10), ORD-018 items missing, one 800 payment for Nkaina (ORD-025) + Charity (ORD-038), Nickson Peter ORD-036 and Thomas ORD-037 not in the Money Tracker.
- Checked: stock per item matches the Stock tab; week-1 opening cash 5,925 matches the Budget plan.

## Change log
- Every write (create, edit, void, restore, status change) logs who, when, what changed and why.

## Build steps
1. Supabase project - done
2. Tables - done
3. Rules - done
4. Views - done
5. Security (RLS) + 5b admin edits everything + 5c forgiveness - done
6. Move data from the Google Sheets - sent
7. Logins (admins + shared viewer first) and role testing - in progress
Then: visual rule map, then the dashboard.