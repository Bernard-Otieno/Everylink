-- =====================================================================
-- Everylink · Step 3: Rules (run automatically inside the database)
--
--  1. Who is signed in (helpers used by the rules and by Step 5)
--  2. Prices: order lines copy the order-date price; old prices never change
--  3. Order value and margin are worked out and saved on the order
--  4. M-Pesa codes: cleaned, checked, and never used on two orders
--  5. Status: only admins change it, through set_order_status(), which
--     also writes the delivery record so stock stays exact
--  6. Locks: after Delivered only an admin can change an order
--  7. Drivers: phone orders, always for their own rider
--  8. Nothing is deleted: void / restore with a reason
--  9. Change log: every create, edit, void, restore and status change
--
-- Reasons: the app sends a reason in the request header "x-change-reason"
-- (or SQL can run: select set_config('everylink.reason', '...', true)).
-- Migrations and seeds run without a login and skip the role checks.
-- =====================================================================

-- ================================================================ 1. WHO IS SIGNED IN
create function my_user_id() returns text
language sql stable security definer set search_path = public as $$
  select user_id from users where auth_user_id = auth.uid() and is_active
$$;

create function app_role() returns text
language sql stable security definer set search_path = public as $$
  select role from users where auth_user_id = auth.uid() and is_active
$$;

create function my_rider_id() returns text
language sql stable security definer set search_path = public as $$
  select rider_id from users where auth_user_id = auth.uid() and is_active
$$;

create function is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(app_role() = 'admin', false)
$$;

-- No login = migration / seed / Supabase dashboard
create function is_system() returns boolean
language sql stable as $$
  select auth.uid() is null
$$;

create function today_eat() returns date
language sql stable as $$
  select eat_date(now())
$$;

-- The reason sent with this change, if any
create function change_reason() returns text
language sql stable as $$
  select coalesce(
    nullif(trim(current_setting('everylink.reason', true)), ''),
    nullif(trim(current_setting('request.headers', true)::json ->> 'x-change-reason'), ''))
$$;

-- Price of a good on a date (latest price that applies on or before it)
create function price_on(p_good_id text, p_date date)
returns table (sell_price numeric, buy_price numeric)
language sql stable security definer set search_path = public as $$
  select sell_price, buy_price from good_prices
  where good_id = p_good_id and effective_from <= p_date
  order by effective_from desc limit 1
$$;

-- ================================================================ 2. PRICES
-- New prices apply from today or later; a price that already applies never changes.
create function good_prices_rules() returns trigger
language plpgsql as $$
begin
  if is_system() then return new; end if;
  if tg_op = 'INSERT' and new.effective_from < today_eat() then
    raise exception 'A new price can apply from today or later, not from %.', new.effective_from;
  end if;
  if tg_op = 'UPDATE' and old.effective_from <= today_eat() then
    raise exception 'This price already applies, so it cannot change. Add a new price from today instead.';
  end if;
  return new;
end $$;

-- Order lines copy the price that applied on the order date.
create function order_line_prices() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  o orders%rowtype;
  p record;
begin
  select * into o from orders where order_id = new.order_id;
  -- migrated orders keep the values they had in the sheet
  if o.is_legacy and new.unit_price is not null and new.unit_cost is not null then
    return new;
  end if;
  if tg_op = 'INSERT' or new.good_id <> old.good_id then
    select * into p from price_on(new.good_id, o.order_date);
    if p is null then
      raise exception 'No price for % on %. Add it on the Prices page first.', new.good_id, o.order_date;
    end if;
    new.unit_price := p.sell_price;
    new.unit_cost  := p.buy_price;
  elsif (new.unit_price, new.unit_cost) is distinct from (old.unit_price, old.unit_cost)
        and not (is_admin() or is_system()) then
    raise exception 'Order prices are frozen. Only an admin can correct them.';
  end if;
  return new;
end $$;

-- ================================================================ 3. ORDER VALUE AND MARGIN
create function order_totals_refresh() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  id text := coalesce(new.order_id, old.order_id);
begin
  perform set_config('everylink.internal', 'on', true);
  update orders o
     set order_value = coalesce(t.v, 0), margin = coalesce(t.m, 0)
    from (select sum(quantity * unit_price) v, sum(quantity * (unit_price - unit_cost)) m
            from order_lines where order_id = id) t
   where o.order_id = id and not o.is_legacy;
  perform set_config('everylink.internal', 'off', true);
  return null;
end $$;

-- ================================================================ 4. M-PESA CODES
create function clean_mpesa_code() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.mpesa_code is not null then
    new.mpesa_code := nullif(upper(trim(new.mpesa_code)), '');
  end if;
  if tg_table_name = 'money_in' and new.mpesa_code is not null and exists (
       select 1 from orders where new.mpesa_code = any(mpesa_codes) and not is_voided) then
    raise exception 'M-Pesa code % is already used on an order.', new.mpesa_code;
  end if;
  return new;
end $$;

-- ================================================================ 5-7. ORDERS
create function order_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c text;
  role text := app_role();
  locked text[] := array['delivered', 'part_delivered', 'returned'];
begin
  -- codes: capitals, no spaces, no duplicates, right format, never on two orders
  select coalesce(array_agg(distinct upper(trim(x))) filter (where trim(x) <> ''), '{}')
    into new.mpesa_codes from unnest(new.mpesa_codes) x;
  foreach c in array new.mpesa_codes loop
    if not is_mpesa_code(c) then
      raise exception '"%" is not an M-Pesa code (10 letters or digits).', c;
    end if;
    if exists (select 1 from orders where c = any(mpesa_codes)
                 and order_id <> new.order_id and not is_voided) then
      raise exception 'M-Pesa code % is already used on another order.', c;
    end if;
    if exists (select 1 from money_in where mpesa_code = c and not is_voided) then
      raise exception 'M-Pesa code % is already recorded in money in.', c;
    end if;
  end loop;

  if tg_op = 'INSERT' then
    new.status := case when is_system() then new.status else 'preparing' end;
    if role = 'driver' then                     -- 7. drivers add phone orders for themselves
      new.rider_id := my_rider_id();
      new.source   := 'phone_call';
    end if;
    return new;
  end if;

  -- UPDATE
  if is_system() or current_setting('everylink.internal', true) = 'on'
     or current_setting('everylink.status_change', true) = 'on' then
    return new;                                 -- worked-out totals, or the admin status toggle
  end if;
  if new.status is distinct from old.status
     and current_setting('everylink.status_change', true) is distinct from 'on' then
    raise exception 'Change the status with set_order_status() (admins only).';
  end if;
  if (new.order_value, new.margin, new.is_legacy) is distinct from (old.order_value, old.margin, old.is_legacy)
     and not is_admin() then
    raise exception 'Order value and margin are worked out from the items.';
  end if;
  if old.status = any(locked) and not is_admin() then   -- 6. lock after delivery
    raise exception 'This order is %. Only an admin can change it now.', replace(old.status, '_', ' ');
  end if;
  if old.status = any(locked) and change_reason() is null then
    raise exception 'This order is %. Give a reason to change it.', replace(old.status, '_', ' ');
  end if;
  if role = 'driver' and (new.rider_id, new.source) is distinct from (old.rider_id, old.source) then
    raise exception 'Drivers cannot move an order to another rider.';
  end if;
  return new;
end $$;

-- Items can only change while the order is not yet delivered (admins can fix later).
create function order_line_lock() returns trigger
language plpgsql security definer set search_path = public as $$
declare s text;
begin
  select status into s from orders where order_id = coalesce(new.order_id, old.order_id);
  if s in ('delivered', 'part_delivered', 'returned') and not (is_admin() or is_system()) then
    raise exception 'This order is %. Only an admin can change its items now.', replace(s, '_', ' ');
  end if;
  if tg_op = 'DELETE' then
    insert into change_log (user_id, action, table_name, record_id, column_name, old_value, reason)
    values (my_user_id(), 'edit', 'order_lines', old.order_id || '/' || old.good_id,
            'quantity', old.quantity::text, coalesce(change_reason(), 'item removed'));
    return old;
  end if;
  return new;
end $$;

-- ================================================================ 5. STATUS TOGGLE
-- Admins move an order to a new status. This also writes the delivery record:
--   out_for_delivery / not_delivered : a trip with no goods
--   delivered        : everything not yet handed over
--   part_delivered   : the items given, e.g. '[{"good_id":"GD-05","quantity":1}]'
--   returned         : the items given back (or everything delivered, if none given)
--   cancelled        : brings back anything delivered (stock restored)
--   preparing        : undoes earlier trips (they are voided, not deleted)
-- App: supabase.rpc('set_order_status', { p_order_id, p_status, p_items, p_reason })
create function set_order_status(
  p_order_id text, p_status text, p_items jsonb default null, p_reason text default null,
  p_received_by text default null, p_feedback text default null)
returns text
language plpgsql security definer set search_path = public as $$
declare
  o orders%rowtype;
  d_id text;
  it record;
begin
  if not (is_admin() or is_system()) then
    raise exception 'Only an admin can change an order''s status.';
  end if;
  select * into o from orders where order_id = p_order_id and not is_voided for update;
  if not found then raise exception 'Order % not found.', p_order_id; end if;
  if p_status = o.status then return o.status; end if;
  if p_status in ('cancelled', 'returned', 'preparing') and nullif(trim(p_reason), '') is null
     and o.status <> 'preparing' then
    raise exception 'Give a reason to move this order to %.', p_status;
  end if;
  perform set_config('everylink.reason', coalesce(p_reason, ''), true);

  if p_status = 'preparing' then
    update deliveries set is_voided = true where order_id = p_order_id and not is_voided;
  else
    insert into deliveries (order_id, rider_id, outcome, received_by, farmer_feedback)
    values (p_order_id, o.rider_id, p_status, p_received_by, p_feedback)
    returning delivery_id into d_id;

    if p_status = 'delivered' then              -- hand over everything still outstanding
      insert into delivery_lines (delivery_id, good_id, quantity)
      select d_id, f.good_id, f.outstanding from order_fulfilment_now(p_order_id) f where f.outstanding > 0;
    elsif p_status = 'part_delivered' then
      if p_items is null then raise exception 'List the items that were handed over.'; end if;
      for it in select * from jsonb_to_recordset(p_items) as x(good_id text, quantity int) loop
        if it.quantity <= 0 or it.quantity > coalesce(
             (select outstanding from order_fulfilment_now(p_order_id) where good_id = it.good_id), 0) then
          raise exception 'Cannot hand over % of %: more than is still owed.', it.quantity, it.good_id;
        end if;
        insert into delivery_lines values (d_id, it.good_id, it.quantity);
      end loop;
    elsif p_status in ('returned', 'cancelled') then
      if p_status = 'returned' and p_items is not null then
        for it in select * from jsonb_to_recordset(p_items) as x(good_id text, quantity int) loop
          if it.quantity <= 0 or it.quantity > coalesce(
               (select delivered from order_fulfilment_now(p_order_id) where good_id = it.good_id), 0) then
            raise exception 'Cannot return % of %: more than was delivered.', it.quantity, it.good_id;
          end if;
          insert into delivery_lines values (d_id, it.good_id, -it.quantity);
        end loop;
      else                                       -- bring back everything delivered
        insert into delivery_lines (delivery_id, good_id, quantity)
        select d_id, f.good_id, -f.delivered from order_fulfilment_now(p_order_id) f where f.delivered > 0;
      end if;
    end if;
  end if;

  perform set_config('everylink.status_change', 'on', true);
  update orders set status = p_status where order_id = p_order_id;   -- refused here if no M-Pesa code
  perform set_config('everylink.status_change', 'off', true);
  return p_status;
end $$;

-- Ordered vs handed over, per item, for one order (used by set_order_status)
create function order_fulfilment_now(p_order_id text)
returns table (good_id text, ordered int, delivered int, outstanding int)
language sql stable security definer set search_path = public as $$
  select ol.good_id, ol.quantity,
         coalesce(sum(dl.quantity), 0)::int,
         (ol.quantity - coalesce(sum(dl.quantity), 0))::int
  from order_lines ol
  left join deliveries d on d.order_id = ol.order_id and not d.is_voided
  left join delivery_lines dl on dl.delivery_id = d.delivery_id and dl.good_id = ol.good_id
  where ol.order_id = p_order_id
  group by ol.good_id, ol.quantity
$$;

-- Deliveries are written by set_order_status, not by hand (except admins fixing them).
create function deliveries_rules() returns trigger
language plpgsql as $$
begin
  if is_system() or is_admin() then return new; end if;
  raise exception 'Delivery records are written when an admin changes the order status.';
end $$;

-- ================================================================ 8. NOTHING IS DELETED
create function block_delete() returns trigger
language plpgsql as $$
begin
  raise exception 'Nothing is deleted in Everylink. Void the record instead (it stays, hidden).';
end $$;

-- Voiding or restoring needs a reason. Non-admins can only void orders before delivery.
create function void_rules() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.is_voided is distinct from old.is_voided and not is_system() then
    if change_reason() is null then
      raise exception 'Give a reason to % this record.', case when new.is_voided then 'delete' else 'restore' end;
    end if;
    if not new.is_voided and not is_admin() then
      raise exception 'Only an admin can restore a deleted record.';
    end if;
  end if;
  return new;
end $$;

-- App: supabase.rpc('void_record', { p_table: 'orders', p_id: 'ORD-012', p_reason: 'Entered twice' })
create function void_record(p_table text, p_id text, p_reason text, p_restore boolean default false)
returns void
language plpgsql as $$   -- runs with the caller's rights, so Step 5's rules still apply
declare
  key text := case p_table
    when 'orders' then 'order_id'   when 'farmers' then 'farmer_id' when 'riders' then 'rider_id'
    when 'goods' then 'good_id'     when 'stock_log' then 'log_id'  when 'money_in' then 'money_in_id'
    when 'money_out' then 'money_out_id' when 'deliveries' then 'delivery_id' end;
  n int;
begin
  if key is null then raise exception 'Records in % cannot be deleted or restored.', p_table; end if;
  perform set_config('everylink.reason', coalesce(p_reason, ''), true);
  execute format('update %I set is_voided = $1 where %I = $2', p_table, key)
    using not p_restore, p_id;
  get diagnostics n = row_count;
  if n = 0 then raise exception 'Nothing found to change (% %), or you are not allowed to.', p_table, p_id; end if;
end $$;

-- ================================================================ WHO ENTERED IT
create function stamp_entered_by() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    new.entered_by := coalesce(my_user_id(), new.entered_by);
  elsif new.entered_by is distinct from old.entered_by and not is_system() then
    raise exception 'Who entered a record cannot be changed.';
  end if;
  return new;
end $$;

-- ================================================================ 9. CHANGE LOG
-- Trigger argument: the key column(s), comma separated.
create function log_changes() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op = 'UPDATE' then to_jsonb(old) end;
  n jsonb := to_jsonb(new);
  k text;
  rec_id text;
begin
  select string_agg(n ->> trim(c), '/') into rec_id from unnest(string_to_array(tg_argv[0], ',')) c;
  if tg_op = 'INSERT' then
    insert into change_log (user_id, action, table_name, record_id, reason)
    values (my_user_id(), 'create', tg_table_name, rec_id, change_reason());
    return null;
  end if;
  for k in select jsonb_object_keys(n) loop
    continue when k in ('week_start', 'entered_at');
    if (o -> k) is distinct from (n -> k) then
      insert into change_log (user_id, action, table_name, record_id, column_name, old_value, new_value, reason)
      values (my_user_id(),
              case when k = 'is_voided' then case when (n ->> k)::boolean then 'void' else 'restore' end
                   when k = 'status' then 'status' else 'edit' end,
              tg_table_name, rec_id, k, o ->> k, n ->> k, change_reason());
    end if;
  end loop;
  return null;
end $$;

-- ================================================================ ATTACH THE RULES
-- no deletes (order_lines handled by order_line_lock)
do $$
declare t text;
begin
  foreach t in array array['riders','users','farmers','goods','good_prices','categories','budget_settings',
                           'orders','deliveries','delivery_lines','money_out','stock_log','money_in',
                           'budget_changes','change_log'] loop
    execute format('create trigger %I before delete on %I for each row execute function block_delete()', t || '_no_delete', t);
  end loop;
  foreach t in array array['riders','farmers','goods','orders','deliveries','money_out','stock_log','money_in'] loop
    execute format('create trigger %I before update on %I for each row execute function void_rules()', t || '_void', t);
  end loop;
  foreach t in array array['good_prices','orders','deliveries','money_out','stock_log','money_in','budget_changes'] loop
    execute format('create trigger %I before insert or update on %I for each row execute function stamp_entered_by()', t || '_entered_by', t);
  end loop;
end $$;

create trigger good_prices_rules  before insert or update on good_prices for each row execute function good_prices_rules();
create trigger orders_rules       before insert or update on orders      for each row execute function order_rules();
create trigger order_lines_price  before insert or update on order_lines for each row execute function order_line_prices();
create trigger order_lines_lock   before insert or update or delete on order_lines for each row execute function order_line_lock();
create trigger order_lines_totals after insert or update or delete on order_lines for each row execute function order_totals_refresh();
create trigger deliveries_rules   before insert or update on deliveries  for each row execute function deliveries_rules();
create trigger money_in_code      before insert or update on money_in    for each row execute function clean_mpesa_code();
create trigger money_out_code     before insert or update on money_out   for each row execute function clean_mpesa_code();

-- change log on every table people type into
create trigger riders_log          after insert or update on riders          for each row execute function log_changes('rider_id');
create trigger users_log           after insert or update on users           for each row execute function log_changes('user_id');
create trigger farmers_log         after insert or update on farmers         for each row execute function log_changes('farmer_id');
create trigger goods_log           after insert or update on goods           for each row execute function log_changes('good_id');
create trigger good_prices_log     after insert or update on good_prices     for each row execute function log_changes('price_id');
create trigger categories_log      after insert or update on categories      for each row execute function log_changes('category_id');
create trigger budget_settings_log after insert or update on budget_settings for each row execute function log_changes('id');
create trigger orders_log          after insert or update on orders          for each row execute function log_changes('order_id');
create trigger order_lines_log     after insert or update on order_lines     for each row execute function log_changes('order_id,good_id');
create trigger deliveries_log      after insert or update on deliveries      for each row execute function log_changes('delivery_id');
create trigger money_out_log       after insert or update on money_out       for each row execute function log_changes('money_out_id');
create trigger stock_log_log       after insert or update on stock_log       for each row execute function log_changes('log_id');
create trigger money_in_log        after insert or update on money_in        for each row execute function log_changes('money_in_id');
create trigger budget_changes_log  after insert or update on budget_changes  for each row execute function log_changes('change_id');

-- ================================================================ CLEAR NAMES FOR THE M-PESA RULES
-- (the app shows these names when a save is refused)
alter table orders drop constraint if exists orders_check,
                   drop constraint if exists orders_check1;
alter table orders
  add constraint payment_needs_mpesa_code
      check (is_legacy or amount_paid is null or cardinality(mpesa_codes) > 0),
  add constraint delivery_needs_mpesa_code
      check (is_legacy or status not in ('delivered', 'part_delivered') or cardinality(mpesa_codes) > 0);