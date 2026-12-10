# Everylink backend: decisions (10/12/2026)

Sources reconciled: live "Everylink data architecture" page (09/12), Developer handoff v1.1 (Figma), mockups, approach doc (01/12), the current Google Sheets, and Bernard's answers on 10/12. Bernard's answers win; then the handoff; then the live page.

## Storage
- Supabase (Postgres) is the database. All data in the Google Sheets (Everylink-Order-Tracker-Official and Everylink-Money-Tracker) is migrated into it.
- The mockup note "Google Sheet is the source of truth" is out of date.
- Hub: Kilgoris (fixed for the PoC).
- Main purpose: catch mismatches at once (e.g. Order Tracker vs Money Tracker: Jaclinde 1,000 vs 890; Hellen 510 vs 470; codes missing in one sheet).

## Tables
- Base: the live page's tables and column names (is_voided, quantity, entered_by, good_prices, deliveries + delivery_lines, future columns).
- Added from the mockups: reorder level on goods; soap half/piece counted against the whole bar; farmer note; "not a farmer" flag; auth_user_id on users.
- Dropped: order_payments (see Payments).

## Orders vs sales (key rule)
- An ORDER is what the farmer asked for (card photo or phone call). It can be entered with no M-Pesa code and no payment.
- A SALE is an order that has an M-Pesa code AND is delivered.
- An order cannot be marked Delivered (or Part-delivered) without at least one M-Pesa code.
- Amount paid cannot be recorded without an M-Pesa code.
- Sales, margin and still-to-collect count sales only. Orders with no code show as Unconfirmed.

## Payments (handoff model)
- One running amount_paid per order; instalments update the total. M-Pesa codes kept in their own field on the order (not a payment history). A code can be used on one order only.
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
- Admin: everything, incl. status toggles and editing delivered orders.
- Operations manager: sees everything except money (cash, budget, buying prices, margins); adds orders (incl. phone orders), deliveries, stock; edits and deletes only what they entered.
- Driver: sees own orders; adds phone orders; edits/deletes own orders only before Delivered.
- Viewer: read-only. Seniors see everything incl. money. Songa sees orders only for now (approach doc); a money privilege can be switched on later.
- Delete = hidden but kept (voided), logged, admin can restore.

## Customers
- Each farmer has an ID; links use IDs, never phones.
- Shared phones are flagged; admin resolves Same person / Shared phone; never auto-merged.
- Customers metric = unique farmers (non-cancelled). Tags: Same phone, No phone, To check, Not a farmer.
- Come back = 2+ non-cancelled orders on different dates.

## Orders
- Required: date, rider, customer's M-Pesa name, at least one item. Phone optional, no warning when blank.
- Delivery preference (Weekly / Daily): optional field per order, kept for the card data. Not shown on Statistics (farmers would buy daily if the right goods are there).
- Riders: Tukuyio (Simon Tukuiyo), Edward, Thomas Kimuria, Alex Bosire, Sankale, Musaya Joshua.

## Prices
- Price log: applies from, item, selling price, buying price, changed by, note. New prices apply today or later, from 00:00 EAT.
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

## Change log
- Every write (create, edit, void, restore, status change) logs who, when, what changed and why.