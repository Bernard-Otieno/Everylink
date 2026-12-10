-- "Paid by" on orders
alter table orders
  add column paid_by      text check (paid_by in ('customer', 'rider', 'other')),
  add column paid_by_name text;   -- e.g. the rider's or relative's name
grant select (paid_by, paid_by_name) on orders to authenticated;

-- People who enter data (they may see M-Pesa codes; viewers never do)
create function is_editor() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(app_role() in ('admin', 'operations', 'driver'), false)
$$;





-- One day's orders: one row per item (the page's date switcher uses it)
create function day_orders(p_date date)
returns table (
  order_id text, good_id text, rider_id text, rider_name text,
  farmer_id text, customer text, phone text,
  paid_by text, paid_by_name text,
  item text, quantity int, unit_price numeric, revenue numeric,
  status text, payment_state text, payment_label text,
  has_code boolean, mpesa_codes text[], amount_paid numeric, order_value numeric,
  is_legacy boolean, fix_flag boolean, can_edit boolean, entered_at timestamptz)
language sql stable security definer set search_path = public as $$
  select ot.order_id, ol.good_id, ot.rider_id, r.name,
         ot.farmer_id, coalesce(f.name, ot.mpesa_name), ot.phone_on_order,
         o.paid_by, o.paid_by_name,
         g.name || coalesce(' ' || g.size, ''), ol.quantity, ol.unit_price,
         ol.quantity * ol.unit_price,
         ot.status, ot.payment_state, ot.payment_label,
         ot.has_code,
         case when is_editor() then ot.mpesa_codes end,     -- viewers never see codes
         ot.amount_paid, ot.order_value,
         ot.is_legacy, o.fix_flag,
         -- may this person change the row?
         (is_admin() or (app_role() in ('operations', 'driver') and ot.entered_by = my_user_id()
                         and ot.status not in ('delivered', 'part_delivered', 'returned'))),
         ot.entered_at
  from calc.order_totals ot
  join orders o       on o.order_id = ot.order_id
  join order_lines ol on ol.order_id = ot.order_id
  join goods g        on g.good_id = ol.good_id
  left join farmers f on f.farmer_id = ot.farmer_id
  left join riders r  on r.rider_id = ot.rider_id
  where ot.order_date = p_date and can_see_rider(ot.rider_id)
  order by ot.entered_at, ot.order_id, g.sort_order
$$;

-- Signed-in people only
revoke all on function day_orders(date) from public, anon;
grant execute on function day_orders(date) to authenticated;


-- The four cards for one day
-- Orders  = orders that day, cancelled left out
-- Revenue = value of those orders
-- Margin  = only people allowed to see money (blank for others)
-- Issues  = missing payments + payment differences + missing phones
--           + names sharing a phone + items with negative stock
create function day_summary(p_date date)
returns table (
  orders bigint, revenue numeric, margin numeric, paid numeric,
  issues bigint, missing_payments bigint, payment_differences bigint,
  missing_phones bigint, shared_phones bigint, negative_stock bigint)
language sql stable security definer set search_path = public as $$
  with d as (
    select * from calc.order_totals
    where order_date = p_date and counts and can_see_rider(rider_id)
  ),
  x as (
    select count(*)                                                                  as orders,
           coalesce(sum(order_value), 0)                                             as revenue,
           case when can_see_money() then coalesce(sum(margin), 0) end               as margin,
           coalesce(sum(amount_paid), 0)                                             as paid,
           count(*) filter (where amount_paid is null and not before_5_nov)          as missing_payments,
           count(*) filter (where amount_paid is not null and amount_paid <> order_value
                              and shortfall_type is distinct from 'discount' and not before_5_nov) as payment_differences,
           count(*) filter (where nullif(trim(phone_on_order), '') is null)          as missing_phones,
           count(*) filter (where farmer_id in (select farmer_id from v_customers where to_check)) as shared_phones
    from d
  ),
  s as (select count(*) as negative_stock from calc.stock where status = 'short' and can_see_business())
  select x.orders, x.revenue, x.margin, x.paid,
         x.missing_payments + x.payment_differences + x.missing_phones + x.shared_phones + s.negative_stock,
         x.missing_payments, x.payment_differences, x.missing_phones, x.shared_phones, s.negative_stock
  from x, s
$$;

-- Signed-in people only
revoke all on function day_summary(date) from public, anon;
grant execute on function day_summary(date) to authenticated;



-- Save a new order, its items and payment in one go (all or nothing)
-- Runs with the person's own rights, so every Step 3-5 rule still applies.
create function create_order(
  p_date date, p_rider_id text, p_items jsonb,
  p_farmer_id text default null, p_new_farmer_name text default null,
  p_phone text default null, p_source text default 'card_photo',
  p_paid_by text default null, p_paid_by_name text default null,
  p_amount_paid numeric default null, p_mpesa_code text default null,
  p_payment_timing text default null, p_delivery_pref text default null, p_note text default null)
returns text
language plpgsql as $$
declare
  f_id text := nullif(trim(p_farmer_id), '');
  f_name text;
  o_id text;
  it record;
  n int := 0;
begin
  if not is_editor() then raise exception 'Viewers can look, but not add orders.'; end if;
  if p_rider_id is null then raise exception 'Choose a rider from the list.'; end if;
  if nullif(trim(p_mpesa_code), '') is not null and p_amount_paid is null then
    raise exception 'Add the amount paid with the M-Pesa code.';
  end if;

  -- new customer? create them first
  if f_id is null then
    if nullif(trim(p_new_farmer_name), '') is null then
      raise exception 'Choose a customer, or type a new customer''s name.';
    end if;
    insert into farmers (name, phone) values (trim(p_new_farmer_name), nullif(trim(p_phone), ''))
    returning farmer_id into f_id;
  end if;
  select name into f_name from farmers where farmer_id = f_id;

  -- the order
  insert into orders (order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source,
                      paid_by, paid_by_name, payment_timing, delivery_pref, note)
  values (p_date, f_id, p_rider_id, f_name, nullif(trim(p_phone), ''), coalesce(p_source, 'card_photo'),
          p_paid_by, nullif(trim(p_paid_by_name), ''), p_payment_timing, p_delivery_pref, nullif(trim(p_note), ''))
  returning order_id into o_id;

  -- its items (prices come from the price list automatically)
  for it in select * from jsonb_to_recordset(coalesce(p_items, '[]')) as x(good_id text, quantity int) loop
    continue when it.good_id is null or coalesce(it.quantity, 0) <= 0;
    insert into order_lines (order_id, good_id, quantity) values (o_id, it.good_id, it.quantity);
    n := n + 1;
  end loop;
  if n = 0 then raise exception 'Add at least one item.'; end if;

  -- payment, if given now
  if p_amount_paid is not null or nullif(trim(p_mpesa_code), '') is not null then
    update orders
       set amount_paid = p_amount_paid,
           mpesa_codes = case when nullif(trim(p_mpesa_code), '') is null then '{}'
                              else array[upper(trim(p_mpesa_code))] end
     where order_id = o_id;
  end if;
  return o_id;
end $$;

-- Signed-in people only
revoke all on function create_order(date, text, jsonb, text, text, text, text, text, text, numeric, text, text, text, text) from public, anon;
grant execute on function create_order(date, text, jsonb, text, text, text, text, text, text, numeric, text, text, text, text) to authenticated;

-- Record a payment on an existing order
-- (adds the code and sets the total paid so far)
create function record_payment(p_order_id text, p_amount_paid numeric, p_mpesa_code text)
returns void
language plpgsql as $$
begin
  if not is_editor() then raise exception 'Viewers can look, but not record payments.'; end if;
  if nullif(trim(p_mpesa_code), '') is null then
    raise exception 'Add the M-Pesa code: a payment needs its code.';
  end if;
  if p_amount_paid is null or p_amount_paid < 0 then
    raise exception 'Add the total amount paid so far.';
  end if;
  update orders                       -- same code again = just correcting the amount
     set amount_paid = p_amount_paid,
         mpesa_codes = case when upper(trim(p_mpesa_code)) = any(mpesa_codes) then mpesa_codes
                            else array_append(mpesa_codes, upper(trim(p_mpesa_code))) end
   where order_id = p_order_id;
  if not found then
    raise exception 'You can only add payments to orders you can change.';
  end if;
end $$;

-- Signed-in people only (also locks down is_editor from Part 1)
revoke all on function record_payment(text, numeric, text), is_editor() from public, anon;
grant execute on function record_payment(text, numeric, text), is_editor() to authenticated;