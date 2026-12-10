-- =====================================================================
-- Everylink · Step 6: Move the Google Sheets data in
-- Source: Everylink-Order-Tracker-Official and Everylink-Money-Tracker, read 10/12/2026.
--   Order Tracker  -> items, rider, date (and value + margin as the sheet had them)
--   Money Tracker  -> order IDs, M-Pesa codes, amounts paid
-- Every old order is marked is_legacy. Anything odd is loaded and flagged
-- ("...") so it shows in Data checks to fix in the app.
-- Run once, on the empty database, after Steps 2-5c.
-- =====================================================================

-- ================================================================ 1. OLD ORDERS MAY SHARE A CODE
-- One farmer sometimes paid for two people in one go (UKOI938I3Z). Allowed on old orders only.
create or replace function order_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c text;
  other record;
  role text := app_role();
  locked text[] := array['delivered', 'part_delivered', 'returned'];
begin
  select coalesce(array_agg(distinct upper(trim(x))) filter (where trim(x) <> ''), '{}')
    into new.mpesa_codes from unnest(new.mpesa_codes) x;
  foreach c in array new.mpesa_codes loop
    if not is_mpesa_code(c) then
      raise exception '"%" does not look like an M-Pesa code. It should be 10 letters or numbers, e.g. UK2PSBNOL8.', c;
    end if;
    select o.order_id, o.mpesa_name, o.order_date, o.is_legacy into other from orders o
     where c = any(o.mpesa_codes) and o.order_id <> new.order_id and not o.is_voided limit 1;
    if found and not (new.is_legacy and other.is_legacy) then
      raise exception 'Code % is already on % (%, %). Check the code, or flag that order if it went on the wrong one.',
        c, other.order_id, other.mpesa_name, to_char(other.order_date, 'DD Mon');
    end if;
    if exists (select 1 from money_in where mpesa_code = c and not is_voided) then
      raise exception 'Code % is already recorded as other money in. Check the code with the admin.', c;
    end if;
  end loop;

  if not new.is_legacy and new.amount_paid is not null and cardinality(new.mpesa_codes) = 0 then
    raise exception 'Add the M-Pesa code first: an amount paid needs its code.';
  end if;

  if tg_op = 'INSERT' then
    new.status := case when is_system() then new.status else 'preparing' end;
    if role = 'driver' then
      new.rider_id := my_rider_id();
      new.source   := 'phone_call';
    end if;
    return new;
  end if;

  if is_system() or current_setting('everylink.internal', true) = 'on'
     or current_setting('everylink.status_change', true) = 'on' then
    return new;
  end if;
  if new.status is distinct from old.status then
    raise exception 'Use the status buttons to change the status (admins only).';
  end if;
  if (new.order_value, new.margin, new.is_legacy) is distinct from (old.order_value, old.margin, old.is_legacy)
     and not is_admin() then
    raise exception 'Order value and margin are worked out from the items. Change the items instead.';
  end if;
  if (new.fix_flag, new.fix_note, new.fix_flagged_by, new.fix_flagged_at)
     is distinct from (old.fix_flag, old.fix_note, old.fix_flagged_by, old.fix_flagged_at) and not is_admin() then
    raise exception 'Use "Flag a mistake" to flag an order.';
  end if;
  if old.status = any(locked) and not is_admin() then
    raise exception 'This order is already %, so only an admin can change it. Use "Flag a mistake" to tell them what is wrong.',
      replace(old.status, '_', ' ');
  end if;
  if old.status = any(locked) and change_reason() is null then
    raise exception 'This order is already %. Add a short reason for the change.', replace(old.status, '_', ' ');
  end if;
  if role = 'driver' and (new.rider_id, new.source) is distinct from (old.rider_id, old.source) then
    raise exception 'Orders you add stay on your route. Ask the admin to move it to another rider.';
  end if;
  return new;
end $$;

-- Flags raised by the import show as "Flagged by Import"
create or replace view v_data_checks as
select 'flagged' as check_name, o.order_id as record_id, o.order_date as on_date,
       'Flagged by ' || coalesce(u.name, 'Import') || ': ' || o.fix_note as detail, null::numeric as amount
from orders o left join users u on u.user_id = o.fix_flagged_by
where o.fix_flag and not o.is_voided and can_see_business()
union all
select 'payment_issue', order_id, order_date,
       'Delivered, payment ' || lower(payment_label), order_value - coalesce(amount_paid, 0)
from calc.order_totals where payment_issue and can_see_business()
union all
select 'unconfirmed', order_id, order_date, 'No M-Pesa code yet (not a sale)', order_value
from calc.order_totals where counts and not has_code and not is_legacy and can_see_business()
union all
select 'legacy_to_review', order_id, order_date, 'Migrated from the sheets; rules were not applied', order_value
from calc.order_totals where is_legacy and counts and status in ('delivered', 'part_delivered') and not has_code and can_see_business()
union all
select 'value_mismatch', order_id, order_date, 'Saved value ' || order_value || ' vs items ' || lines_total, order_value - lines_total
from calc.order_totals where counts and order_value <> lines_total and can_see_business()
union all
select 'waiting_for_rider', order_id, order_date, 'No rider assigned', null
from calc.order_totals where counts and rider_id is null and can_see_business()
union all
select 'missing_phone', order_id, order_date, 'No phone on the order', null
from calc.order_totals where counts and nullif(trim(phone_on_order), '') is null and can_see_business()
union all
select 'shared_phone', farmer_id, null, name || ' shares phone ' || phone || ' with another customer', null
from v_customers where to_check
union all
select 'negative_stock', good_id, null, name || coalesce(' ' || size, '') || ' available ' || available, null
from calc.stock where status = 'short' and can_see_business();

-- ================================================================ 2. RIDERS
insert into riders (rider_id, name) values
  ('RDR-01', 'Tukuyio'),
  ('RDR-02', 'Edward'),
  ('RDR-03', 'Thomas Kimuria'),
  ('RDR-04', 'Alex Bosire'),
  ('RDR-05', 'Sankale'),
  ('RDR-06', 'Musaya Joshua');
-- Tukuyio = Simon Tukuiyo; Edward = Edward Morira

-- ================================================================ 3. GOODS AND PRICES (Prices tab; apply from 05/11/2026)
insert into goods (good_id, name, size, sort_order, reorder_level, parent_good_id, parent_fraction) values
  ('GD-01', 'Cooking oil', '1 L', 1, 3, null, null),
  ('GD-02', 'Cooking oil', '500 ml', 2, 3, null, null),
  ('GD-03', 'Cooking oil', '250 ml', 3, 3, null, null),
  ('GD-04', 'Sugar', '½ kg', 4, 3, null, null),
  ('GD-05', 'Sugar', '1 kg', 5, 3, null, null),
  ('GD-06', 'Sugar', '2 kg', 6, 3, null, null),
  ('GD-07', 'Salt', '1 kg', 7, 3, null, null),
  ('GD-08', 'Salt', '½ kg', 8, 3, null, null),
  ('GD-09', 'Salt', '¼ kg', 9, 3, null, null),
  ('GD-10', 'Solid cooking oil', '1 kg', 10, 3, null, null),
  ('GD-11', 'Flour (Unga ya maandazi)', '1 kg', 11, 3, null, null),
  ('GD-12', 'Solid cooking oil', '2 kg', 12, 3, null, null),
  ('GD-13', 'Bar soap', '1 kg bar', 13, 3, null, null),
  ('GD-14', 'Bar soap', 'Half bar', 14, null, 'GD-13', 0.5),
  ('GD-15', 'Bar soap', 'Piece', 15, null, 'GD-13', 0.25);
insert into good_prices (good_id, sell_price, buy_price, effective_from, reason) values
  ('GD-01', 340, 300, '2026-11-05', 'Prices tab at migration'),
  ('GD-02', 210, 170, '2026-11-05', 'Prices tab at migration'),
  ('GD-03', 125, 90, '2026-11-05', 'Prices tab at migration'),
  ('GD-04', 80, 69, '2026-11-05', 'Prices tab at migration'),
  ('GD-05', 160, 137, '2026-11-05', 'Prices tab at migration'),
  ('GD-06', 300, 274, '2026-11-05', 'Prices tab at migration'),
  ('GD-07', 55, 42.5, '2026-11-05', 'Prices tab at migration'),
  ('GD-08', 30, 25, '2026-11-05', 'Prices tab at migration'),
  ('GD-09', 15, 9, '2026-11-05', 'Prices tab at migration'),
  ('GD-10', 370, 350, '2026-11-05', 'Prices tab at migration'),
  ('GD-11', 100, 90, '2026-11-05', 'Prices tab at migration'),
  ('GD-12', 740, 700, '2026-11-05', 'Prices tab at migration'),
  ('GD-13', 170, 160, '2026-11-05', 'Prices tab at migration'),
  ('GD-14', 80, 0, '2026-11-05', 'Prices tab at migration'),
  ('GD-15', 40, 0, '2026-11-05', 'Prices tab at migration');

-- ================================================================ 4. FARMERS (customers)
insert into farmers (farmer_id, name, phone, is_farmer, note) values
  ('FRM-001', 'Emily Moriaso', '185214132', true, 'Also used phone 102615061 (29/10 order).'),
  ('FRM-002', 'Noonchumari Enole', '710835796', true, 'Family member of Tukuyio (mother).'),
  ('FRM-003', 'Hellen Rongo', '725303538', true, 'Also written as Hellen Kipkosgei / Helen Rongo.'),
  ('FRM-004', 'Abraham Ronko', '726543821', true, 'Heavily depends on weekly payments.'),
  ('FRM-005', 'Jaclinde Nyakundi', '799673227', false, 'Not a farmer. Saw a driver offering one farmer and joined in.'),
  ('FRM-006', 'Charity Shilla', '759202112', true, null),
  ('FRM-007', 'Leonard Sore', '704257863', false, 'Not a Songa farmer; uses this as an extra way to get goods. 07/11 order used 704237863 (same as Lekuta Leonard).'),
  ('FRM-008', 'Parakuo Yiampoi', '798691430', true, 'Also written as Parkuo Yiampoi.'),
  ('FRM-009', 'Ledama Paranai', '704363985', true, 'Works at the dispensary; saw the offer and took it up.'),
  ('FRM-010', 'David Saitoti Ruta', '183544887', true, null),
  ('FRM-011', 'Jackline Koidunga', '762530012', true, null),
  ('FRM-012', 'Lilian Nayioma', '798086110', true, 'Payments sent by Edward Morira (rider).'),
  ('FRM-013', 'Dismas Naiguran', '727241779', true, null),
  ('FRM-014', 'Thomas Kimuria', '758893936', true, 'Also a rider (Thomas Kimuria). Written as Thomas Kimura in the Order Tracker.'),
  ('FRM-015', 'Peter Lekishin', '745960661', true, 'M-Pesa name Sairowua Peter.'),
  ('FRM-016', 'Nickson Peter', '745960661', true, null),
  ('FRM-017', 'Kintika Sanduku', null, true, null),
  ('FRM-018', 'Rael Mepetu', null, true, 'Also written as Rael Maputu.'),
  ('FRM-019', 'Nkaina', '718039720', true, null),
  ('FRM-020', 'Eveline Kemunto', '726219712', true, 'M-Pesa name Eveline Monari.'),
  ('FRM-021', 'Lekuta Leonard', '704237863', true, null),
  ('FRM-022', 'Musaya Joshua', '728773784', true, 'Also a rider (Musaya Joshua).'),
  ('FRM-023', 'Tukuyio Simon', '702582540', true, 'Also a rider (Tukuyio).'),
  ('FRM-024', 'Edward Beka', '793583081', true, null),
  ('FRM-025', 'Emanuel Mogeni', null, true, 'M-Pesa name Emanuel Kamanda.');
-- Thomas Kimuria (FRM-014) and rider Thomas Kimuria share 758893936; Peter Lekishin and Nickson Peter share 745960661 (flagged automatically).

-- ================================================================ 5. ORDERS
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-003', '2026-10-29', 'FRM-001', 'RDR-01', 'Emily Moriaso', '102615061', 'card_photo', 'preparing', 630, 59, null, '{}', 'delivery', 'weekly', 'Lack of funds. Cancelled due to delayed milk payments.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-003', 'GD-05', 1, 160, 137), ('ORD-003', 'GD-06', 1, 300, 274), ('ORD-003', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-004', '2026-10-29', 'FRM-002', 'RDR-01', 'Noonchumari Enole', '710835796', 'card_photo', 'preparing', 470, 30, null, '{}', 'delivery', 'daily', 'Cancelled due to delayed milk payments.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-004', 'GD-10', 1, 370, 350), ('ORD-004', 'GD-11', 1, 100, 90);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-001', '2026-11-02', 'FRM-003', 'RDR-01', 'Hellen Kipkosgei', '725303538', 'phone_call', 'preparing', 510, 50, 470, '{UK2PSBNOL8}', 'order', null, 'Prices were lower at the beginning before we adjusted for an acceptable margin.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-001', 'GD-01', 1, 340, 300), ('ORD-001', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-002', '2026-11-02', 'FRM-004', 'RDR-01', 'Abraham Ronko', '726543821', 'phone_call', 'preparing', 300, 26, 280, '{UK2AL0E5HI}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-002', 'GD-06', 1, 300, 274);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-005', '2026-11-02', 'FRM-005', 'RDR-02', 'Jaclinde Nyakundi', '799673227', 'card_photo', 'preparing', 1000, 123, 890, '{UK2D10AGLQ}', 'order', 'weekly', 'Money Tracker dated this 04/11.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-005', 'GD-05', 2, 160, 137), ('ORD-005', 'GD-07', 2, 55, 42.5), ('ORD-005', 'GD-11', 4, 100, 90), ('ORD-005', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-006', '2026-11-04', 'FRM-006', 'RDR-02', 'Charity Shilla', '759202112', 'card_photo', 'preparing', 385, 46, 340, '{UK4QV0I2U2}', 'order', null, 'Paid from Thomas Kimuria''s M-Pesa. Prices were lower at the beginning.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-006', 'GD-05', 1, 160, 137), ('ORD-006', 'GD-07', 1, 55, 42.5), ('ORD-006', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-007', '2026-11-06', 'FRM-007', 'RDR-01', 'Leonard Sore', '704257863', 'card_photo', 'preparing', 160, 23, 160, '{UK64R1JCN1}', 'order', 'weekly', null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-007', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-008', '2026-11-06', 'FRM-001', 'RDR-01', 'Emily Moriaso', '185214132', 'card_photo', 'preparing', 300, 26, 300, '{UK6Q00MQ2H}', 'order', 'weekly', null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-008', 'GD-06', 1, 300, 274);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-009', '2026-11-06', 'FRM-008', 'RDR-02', 'Parakuo Yiampoi', '798691430', 'card_photo', 'preparing', 370, 20, 370, '{UK6LW18INL}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-009', 'GD-10', 1, 370, 350);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-010', '2026-11-06', 'FRM-003', 'RDR-01', 'Helen Rongo', '725303538', 'phone_call', 'preparing', 460, 49, 460, '{UK6PS0ATRO}', 'order', 'daily', 'Farmers extremely reliant on weekly payments. Delays in payment mean no orders.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-010', 'GD-05', 1, 160, 137), ('ORD-010', 'GD-06', 1, 300, 274);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-011', '2026-11-07', 'FRM-009', 'RDR-01', 'Ledama Paranai', '704363985', 'card_photo', 'preparing', 725, 86, 725, '{UK7D10Y4AL,UK7D10YDPS}', 'order', 'weekly', 'Paid in two parts (385 + 340) from KCB.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-011', 'GD-01', 1, 340, 300), ('ORD-011', 'GD-05', 1, 160, 137), ('ORD-011', 'GD-07', 1, 55, 42.5), ('ORD-011', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-012', '2026-11-07', 'FRM-007', 'RDR-01', 'Leonard Sore', '704237863', 'card_photo', 'preparing', 160, 23, 160, '{UK74R1QUBE}', 'order', 'weekly', null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-012', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-013', '2026-11-15', 'FRM-010', 'RDR-02', 'David Saitoti Ruta', null, 'card_photo', 'preparing', 480, 69, 480, '{UKF282US9V}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-013', 'GD-05', 3, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-014', '2026-11-15', 'FRM-011', 'RDR-02', 'Jackline Koidunga', '762530012', 'card_photo', 'preparing', 170, 10, 170, '{UKFGT34O0C}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-014', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-015', '2026-11-17', 'FRM-012', 'RDR-02', 'Lilian Nayioma', '798086110', 'card_photo', 'preparing', 510, 30, 510, '{UKHI92BFG8}', 'order', null, 'Paid by Edward Morira.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-015', 'GD-13', 3, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-016', '2026-11-19', 'FRM-013', 'RDR-01', 'Dismas Naiguran', '727241779', 'card_photo', 'preparing', 200, 21, 200, '{}', 'order', null, null, true, true, 'paid 200 with no M-Pesa code. Add the code.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-016', 'GD-11', 2, 100, 90);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-023', '2026-11-20', 'FRM-014', 'RDR-01', 'Thomas Kimura', '758893936', 'card_photo', 'preparing', 100, 10, 100, '{UKKJH2LMW1}', 'order', null, 'Paid from Simon Tukuyio''s M-Pesa. Money Tracker dated this 21/11.', true, true, 'Order Tracker says 200 paid, M-Pesa shows 100. Check which is right.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-023', 'GD-11', 1, 100, 90);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-019', '2026-11-21', 'FRM-015', 'RDR-04', 'Peter Lekishin', '745960661', 'card_photo', 'preparing', 840, 56, 860, '{UKLM534XBN}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-019', 'GD-06', 1, 300, 274), ('ORD-019', 'GD-10', 1, 370, 350), ('ORD-019', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-036', '2026-11-21', 'FRM-016', 'RDR-04', 'Nickson Peter', '745960661', 'card_photo', 'preparing', 860, 76, 840, '{}', 'order', null, 'Not in the Money Tracker.', true, true, 'Order Tracker says 840 paid, but no M-Pesa payment was found. Add the code.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-036', 'GD-05', 2, 160, 137), ('ORD-036', 'GD-10', 1, 370, 350), ('ORD-036', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-028', '2026-11-21', 'FRM-017', 'RDR-03', 'Kintika Sanduku', null, 'card_photo', 'preparing', 160, 23, 160, '{UKLFC3HVVV}', 'order', null, 'Paid from Thomas Kimuria''s M-Pesa.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-028', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-020', '2026-11-21', 'FRM-018', 'RDR-03', 'Rael Mepetu', null, 'card_photo', 'preparing', 160, 23, 160, '{UKL1231EI5,UKL643YC8Q}', 'order', null, '100 paid by Rael, 60 topped up by Jeremiah Tare.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-020', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-037', '2026-11-21', 'FRM-014', 'RDR-03', 'Thomas Kimura', '758893936', 'card_photo', 'preparing', 160, 23, null, '{}', 'order', null, 'Not in the Money Tracker.', true, true, 'no payment recorded. Add the M-Pesa code and amount.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-037', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-018', '2026-11-21', 'FRM-014', 'RDR-03', 'Thomas Kimuria', '758893936', 'card_photo', 'preparing', 640, 0, 660, '{UKLQV2PPUF}', 'order', null, 'Only in the Money Tracker (not recorded in the Order Tracker).', true, true, 'items missing. Add what was ordered (value 640, paid 660).', now());
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-024', '2026-11-23', 'FRM-012', 'RDR-02', 'Lilian Nayioma', '798086110', 'card_photo', 'preparing', 490, 56, 490, '{UKNI934276}', 'order', null, 'Paid by Edward Morira.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-024', 'GD-05', 2, 160, 137), ('ORD-024', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-025', '2026-11-24', 'FRM-019', 'RDR-02', 'Nkaina', '718039720', 'card_photo', 'preparing', 395, 33, 320, '{UKOI938I3Z}', 'order', null, 'One payment of 800 (UKOI938I3Z, from Edward Morira) paid for Nkaina and Charity Shilla (ORD-038).', true, true, 'one payment of 800 covered this order and ORD-038. 320 put here, 480 on ORD-038.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-025', 'GD-07', 1, 55, 42.5), ('ORD-025', 'GD-13', 2, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-038', '2026-11-24', 'FRM-006', 'RDR-02', 'Charity Shilla', '759202112', 'card_photo', 'preparing', 480, 69, 480, '{UKOI938I3Z}', 'order', null, 'Paid together with Nkaina (ORD-025): one payment of 800.', true, true, 'one payment of 800 covered this order and ORD-025.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-038', 'GD-05', 3, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-026', '2026-11-26', 'FRM-010', 'RDR-02', 'David Saitoti Ruta', '183544887', 'card_photo', 'preparing', 340, 40, 280, '{UKQ284A2O0}', 'delivery', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-026', 'GD-01', 1, 340, 300);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-027', '2026-11-27', 'FRM-014', 'RDR-02', 'Thomas Kimura', '758893936', 'card_photo', 'preparing', 460, 49, 460, '{UKRQVEFYW0,UKRQV3GD6A}', 'order', null, 'Paid in two parts (360 + 100).', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-027', 'GD-05', 1, 160, 137), ('ORD-027', 'GD-06', 1, 300, 274);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-029', '2026-11-30', 'FRM-020', 'RDR-04', 'Eveline Kemunto', '726219712', 'card_photo', 'preparing', 1480, 155, 1680, '{UKU9F3RVHC}', 'order', null, 'Money Tracker value was 1,680.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-029', 'GD-05', 5, 160, 137), ('ORD-029', 'GD-13', 4, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-032', '2026-12-07', 'FRM-014', 'RDR-03', 'Thomas Kimura', '758893936', 'card_photo', 'preparing', 470, 36, 480, '{UL7QV4ST88}', 'delivery', null, 'Money Tracker value was 480.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-032', 'GD-06', 1, 300, 274), ('ORD-032', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-031', '2026-12-07', 'FRM-021', 'RDR-05', 'Lekuta Leonard', '704237863', 'card_photo', 'preparing', 300, 26, 310, '{UL7D14SALA}', 'delivery', null, 'Paid from CO-OP Bank. Money Tracker value was 310.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-031', 'GD-06', 1, 300, 274);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-030', '2026-12-07', 'FRM-022', 'RDR-06', 'Musaya Joshua', '728773784', 'card_photo', 'preparing', 540, 30, 540, '{}', 'order', null, 'M-Pesa code as written: UL7GG4VV8XL.', true, true, 'M-Pesa code UL7GG4VV8XL has 11 characters. Correct it and add it.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-030', 'GD-10', 1, 370, 350), ('ORD-030', 'GD-13', 1, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-033', '2026-12-08', 'FRM-023', 'RDR-01', 'Tukuyio Simon', '702582540', 'card_photo', 'preparing', 160, 23, 160, '{}', 'delivery', null, 'Money Tracker dated this 07/12.', true, true, 'paid 160 with no M-Pesa code. Add the code.', now());
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-033', 'GD-05', 1, 160, 137);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-034', '2026-12-08', 'FRM-024', 'RDR-02', 'Edward Beka', '793583081', 'card_photo', 'preparing', 500, 43, 500, '{UL8I951S1R}', 'delivery', null, 'Paid by Edward Morira. Money Tracker dated this 07/12.', true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-034', 'GD-05', 1, 160, 137), ('ORD-034', 'GD-13', 2, 170, 160);
insert into orders (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status, order_value, margin, amount_paid, mpesa_codes, payment_timing, delivery_pref, note, is_legacy, fix_flag, fix_note, fix_flagged_at) values ('ORD-035', '2026-12-08', 'FRM-025', 'RDR-02', 'Emanuel Mogeni', null, 'card_photo', 'preparing', 340, 20, 340, '{UL8GR4RDHW}', 'order', null, null, true, false, null, null);
insert into order_lines (order_id, good_id, quantity, unit_price, unit_cost) values ('ORD-035', 'GD-13', 2, 170, 160);

-- Status: delivered / cancelled through the toggle, so the delivery records keep stock right.
-- Each delivery is then dated on its order date.
select set_order_status('ORD-003', 'cancelled', null, 'Cancelled due to delayed milk payments');
select set_order_status('ORD-004', 'cancelled', null, 'Cancelled due to delayed milk payments');
select set_order_status('ORD-001', 'delivered');
select set_order_status('ORD-002', 'delivered');
select set_order_status('ORD-005', 'delivered');
select set_order_status('ORD-006', 'delivered');
select set_order_status('ORD-007', 'delivered');
select set_order_status('ORD-008', 'delivered');
select set_order_status('ORD-009', 'delivered');
select set_order_status('ORD-010', 'delivered');
select set_order_status('ORD-011', 'delivered');
select set_order_status('ORD-012', 'delivered');
select set_order_status('ORD-013', 'delivered');
select set_order_status('ORD-014', 'delivered');
select set_order_status('ORD-015', 'delivered');
select set_order_status('ORD-016', 'delivered');
select set_order_status('ORD-023', 'delivered');
select set_order_status('ORD-019', 'delivered');
select set_order_status('ORD-036', 'delivered');
select set_order_status('ORD-028', 'delivered');
select set_order_status('ORD-020', 'delivered');
select set_order_status('ORD-037', 'delivered');
select set_order_status('ORD-018', 'delivered');
select set_order_status('ORD-024', 'delivered');
select set_order_status('ORD-025', 'delivered');
select set_order_status('ORD-038', 'delivered');
select set_order_status('ORD-026', 'delivered');
select set_order_status('ORD-027', 'delivered');
select set_order_status('ORD-029', 'delivered');
select set_order_status('ORD-032', 'delivered');
select set_order_status('ORD-031', 'delivered');
select set_order_status('ORD-030', 'delivered');
select set_order_status('ORD-033', 'delivered');
select set_order_status('ORD-034', 'delivered');
select set_order_status('ORD-035', 'delivered');
update deliveries d set delivered_at = (o.order_date + time '12:00') at time zone 'Africa/Nairobi'
  from orders o where o.order_id = d.order_id;
select setval('seq_order', 38);

-- ================================================================ 6. STOCK (Stock tab, right-hand side)
insert into stock_log (entry_date, good_id, entry_type, quantity, reason) values
  ('2026-10-30', 'GD-10', 'purchase', 1, null),
  ('2026-10-30', 'GD-06', 'purchase', 1, null),
  ('2026-10-30', 'GD-05', 'purchase', 1, null),
  ('2026-10-30', 'GD-11', 'purchase', 1, null),
  ('2026-10-30', 'GD-13', 'purchase', 1, null),
  ('2026-11-04', 'GD-01', 'purchase', 12, null),
  ('2026-11-04', 'GD-13', 'purchase', 10, null),
  ('2026-11-04', 'GD-05', 'purchase', 20, null),
  ('2026-11-04', 'GD-04', 'purchase', 40, null),
  ('2026-11-04', 'GD-11', 'purchase', 24, null),
  ('2026-11-04', 'GD-07', 'purchase', 20, null),
  ('2026-11-21', 'GD-13', 'purchase', 10, null),
  ('2026-11-21', 'GD-10', 'purchase', 6, null),
  ('2026-12-01', 'GD-05', 'purchase', 20, null),
  ('2026-12-02', 'GD-06', 'purchase', 14, null),
  ('2026-12-01', 'GD-13', 'purchase', 12, null),
  ('2026-12-03', 'GD-04', 'adjustment', -28, 'Adjusting stock to reflect ground numbers'),
  ('2026-12-05', 'GD-06', 'purchase', 10, null),
  ('2026-12-09', 'GD-11', 'adjustment', -3, 'Adjusting stock to reflect ground numbers (sheet said 15/12; meant 09/12)');
-- (skipped: 04/12/2026 Sugar 1 kg row with no quantity)

-- ================================================================ 7. BUDGET (Budget plan tab)
insert into categories (category_id, name, flow, plan_method, weekly_amount, repeat_weeks, start_week) values
  ('capital', 'Capital / funding received', 'in', 'none', null, null, null),
  ('farmer_payments', 'Cash sales (farmer M-Pesa payments)', 'in', 'none', null, null, null),
  ('other_in', 'Other receipts', 'in', 'none', null, null, null),
  ('stock_purchase', 'Cash purchases (stock)', 'out', 'fixed', 4927, 3, 3),
  ('rider_incentive', 'Rider incentives', 'out', 'fixed', 500, 1, 1),
  ('ops_incentive', 'Operations incentives', 'out', 'fixed', 1000, 1, 1),
  ('airtime', 'Airtime', 'out', 'fixed', 417, 1, 1),
  ('transport', 'Transport', 'out', 'none', null, null, null),
  ('printing', 'Printing', 'out', 'fixed', 667, 3, 3),
  ('bags_labels', 'Bags and labels', 'out', 'fixed', 83, 3, 3),
  ('other_out', 'Other payments', 'out', 'none', null, null, null),
  ('field_visit', 'Field visits (rare, not planned)', 'out', 'none', null, null, null);
insert into budget_settings (id, start_date, total_weeks, avg_from, avg_to) values (1, '2026-11-16', 15, '2026-10-26', '2026-11-15');
-- Stock, printing and bags repeat every 3rd week from week 3, plus weeks 13 and 14 (as in the sheet)
insert into budget_changes (week_start, category_id, amount, reason) values
  ('2027-02-08', 'stock_purchase', 4927, 'As planned in the Budget plan tab'),
  ('2027-02-08', 'printing', 667, 'As planned in the Budget plan tab'),
  ('2027-02-08', 'bags_labels', 83, 'As planned in the Budget plan tab'),
  ('2027-02-15', 'stock_purchase', 4927, 'As planned in the Budget plan tab'),
  ('2027-02-15', 'printing', 667, 'As planned in the Budget plan tab'),
  ('2027-02-15', 'bags_labels', 83, 'As planned in the Budget plan tab');
-- Kisii field visit: a rare one-off, kept out of the plan (category field_visit).

-- ================================================================ 8. MONEY IN (other than farmer payments)
insert into money_in (paid_at, category_id, amount, mpesa_code, party_name, notes) values
  ('2026-10-28 10:44+03', 'capital', 20000, 'UJSA8BVBG9', 'Peter Frykman', 'Starting capital');
-- Farmer payments are on the orders above (amount_paid + M-Pesa codes).

-- ================================================================ 9. MONEY OUT
insert into money_out (paid_at, category_id, amount, mpesa_code, party_name, rider_id, notes) values
  ('2026-10-28 12:00+03', 'airtime', 500, null, 'Bernard Otieno', null, 'Purchasing airtime. CHECK: M-Pesa code UJSUD1BJGDK has 11 characters, correct it.'),
  ('2026-10-30 12:00+03', 'stock_purchase', 1080, 'UJUD1BSQYQ', 'Faith Mwangi Nderitu', null, '2 orders made from Tukuyio. Our first 2 orders'),
  ('2026-11-02 12:00+03', 'airtime', 500, 'UK2D108VPQ', 'Bernard Otieno', null, 'Week 2 airtime purchase'),
  ('2026-11-04 12:00+03', 'stock_purchase', 13700, 'UK46D15U49', 'Faith Mwangi Nderitu', null, 'Purchases of goods in bulk. First bulk purchase'),
  ('2026-11-04 12:00+03', 'bags_labels', 250, 'UK46D15NUL', 'KCB account 7961604', null, 'Purchase of carrier bags in bulk'),
  ('2026-11-04 12:00+03', 'ops_incentive', 200, 'UK4D10IC47', 'Benson Leshan', null, 'Operations incentive'),
  ('2026-11-05 12:00+03', 'printing', 850, 'UK5D10MQWK', 'Dice Digital Solutions', null, 'Printing payment'),
  ('2026-11-05 12:00+03', 'printing', 1150, 'UK5D10NSXN', 'Dice Digital Solutions', null, 'Printing payment'),
  ('2026-11-06 12:00+03', 'rider_incentive', 100, 'UK6D00MQ2H', 'Simion Tukuyio', 'RDR-01', 'Tukuyio incentive'),
  ('2026-11-06 12:00+03', 'rider_incentive', 100, 'UK6D10SBYL', 'Edward Morira', 'RDR-02', 'Edward incentive'),
  ('2026-11-06 12:00+03', 'rider_incentive', 100, 'UK6D10SH7G', 'Stephen Meuti', null, 'Stephen incentive'),
  ('2026-11-06 12:00+03', 'rider_incentive', 100, 'UK6D10SLYD', 'Simon Leteipa', null, 'Simon incentive'),
  ('2026-11-11 12:00+03', 'airtime', 250, 'UK9D116P9A', 'Bernard Otieno', null, 'Purchasing airtime'),
  ('2026-11-21 12:00+03', 'rider_incentive', 200, 'UKLD12NXHH', 'Edward Morira', 'RDR-02', 'Edward incentive'),
  ('2026-11-21 12:00+03', 'rider_incentive', 200, 'UKLD12NXAG', 'Simion Tukuyio', 'RDR-01', 'Tukuyio incentive'),
  ('2026-11-21 12:00+03', 'airtime', 500, 'UKLD12O3DU', 'Bernard Otieno', null, 'Purchasing airtime'),
  ('2026-11-21 12:00+03', 'stock_purchase', 3650, 'UKLD12O32L', 'Faith Mwangi Nderitu', null, 'Carton of bar soap & half a carton of 1kg cooking fat'),
  ('2026-11-24 12:00+03', 'rider_incentive', 150, 'UKOD1329M2', 'Tukuyio Simon', 'RDR-01', 'Incentive for rider who organised Olesentu visit'),
  ('2026-11-24 12:00+03', 'rider_incentive', 200, 'UKOD132DRQ', 'Evalaine Seriani', null, 'Incentive for rider who took us to Olesentu'),
  ('2026-11-30 12:00+03', 'stock_purchase', 4300, 'UKUD13UKE8', 'Faith Mwangi Nderitu', null, 'Buying soap and sugar in bulk. Sugar 1kg and bar soap 1kg'),
  ('2026-12-02 12:00+03', 'stock_purchase', 2750, 'UL2D143NID', 'Adow Gabane', null, '2kg sugar bulk'),
  ('2026-12-08 12:00+03', 'ops_incentive', 200, 'UL8D14V73E', 'Benson Leshan', null, 'Operation incentive. Listed under Rider incentive in the sheet.'),
  ('2026-12-08 12:00+03', 'rider_incentive', 200, 'UL8D14VBHF', 'Tukuyio Simon', 'RDR-01', 'Driver incentive'),
  ('2026-12-08 12:00+03', 'rider_incentive', 100, 'UL8D14V9WG', 'Musaya Joshua', 'RDR-06', 'Driver incentive'),
  ('2026-12-08 12:00+03', 'rider_incentive', 100, 'UL8D14V9U5', 'Ondieki Alex', null, 'Driver incentive'),
  ('2026-12-08 12:00+03', 'rider_incentive', 100, 'UL8D14V9TJ', 'Thomas Kimuria', 'RDR-03', 'Driver incentive'),
  ('2026-12-08 12:00+03', 'rider_incentive', 100, 'UL8D14V8F7', 'Evalaine Seriani', null, 'Driver incentive'),
  ('2026-12-08 12:00+03', 'rider_incentive', 100, 'UL8D14V6QY', 'Edward Morira', 'RDR-02', 'Driver incentive');

-- ================================================================ 10. NUMBERING CONTINUES AFTER THE OLD DATA
select setval('seq_rider', 6), setval('seq_good', 15), setval('seq_farmer', 25);