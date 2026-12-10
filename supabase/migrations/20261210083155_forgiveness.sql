-- =====================================================================
-- Everylink · Step 5c: Forgiveness
--   1. Undo your own delete (restore what you deleted)
--   2. Reasons only where money or stock is affected; otherwise filled in for you
--   3. "Flag a mistake" on any order you can see, even after delivery
--   4. Admin "undo this change" from the change log
--   5. Messages that say what to do next
-- =====================================================================

-- ================================================================ 3. FLAG A MISTAKE: new fields
alter table orders
  add column fix_flag       boolean not null default false,
  add column fix_note       text,
  add column fix_flagged_by text references users(user_id),
  add column fix_flagged_at timestamptz;
grant select (fix_flag, fix_note, fix_flagged_by, fix_flagged_at) on orders to authenticated;

-- My name, for automatic reasons
create function my_name() returns text
language sql stable security definer set search_path = public as $$
  select coalesce((select name from users where auth_user_id = auth.uid()), 'the system')
$$;

-- ================================================================ 1 + 2. DELETE AND RESTORE
create or replace function void_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  mine boolean := (to_jsonb(new) ->> 'entered_by') = my_user_id();
  st   text    := to_jsonb(old) ->> 'status';
  needs_reason boolean;
begin
  if new.is_voided is not distinct from old.is_voided or is_system() then
    return new;
  end if;
  -- restore: admin, or the person who entered it
  if not new.is_voided and not (is_admin() or mine) then
    raise exception 'Only the person who added this, or an admin, can bring it back.';
  end if;
  -- a reason is asked only where money or stock is affected
  needs_reason := tg_table_name in ('money_in', 'money_out', 'deliveries')
               or (tg_table_name = 'orders' and st in ('delivered', 'part_delivered', 'returned', 'cancelled'))
               or not mine;
  if change_reason() is null then
    if needs_reason then
      raise exception 'Please add a short reason: this % affects money or stock.',
        case when new.is_voided then 'delete' else 'restore' end;
    end if;
    perform set_config('everylink.reason',
      case when new.is_voided then 'Removed by ' else 'Restored by ' end || my_name(), true);
  end if;
  return new;
end $$;

-- ================================================================ 3. FLAG A MISTAKE
-- App: supabase.rpc('flag_mistake', { p_order_id: 'ORD-012', p_note: 'Wrong farmer, should be Hellen' })
create function flag_mistake(p_order_id text, p_note text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if app_role() not in ('admin', 'operations', 'driver') then
    raise exception 'Only people who enter orders can flag one.';
  end if;
  if not exists (select 1 from orders where order_id = p_order_id and not is_voided and can_see_rider(rider_id)) then
    raise exception 'Order % was not found.', p_order_id;
  end if;
  if nullif(trim(p_note), '') is null then
    raise exception 'Say in a few words what is wrong, so the admin can fix it.';
  end if;
  perform set_config('everylink.internal', 'on', true);
  perform set_config('everylink.reason', 'Flagged: ' || p_note, true);
  update orders set fix_flag = true, fix_note = trim(p_note),
                    fix_flagged_by = my_user_id(), fix_flagged_at = now()
   where order_id = p_order_id;
  perform set_config('everylink.internal', 'off', true);
end $$;

-- Admin: the mistake is fixed
create function clear_flag(p_order_id text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (is_admin() or is_system()) then raise exception 'Only an admin can clear a flag.'; end if;
  perform set_config('everylink.internal', 'on', true);
  perform set_config('everylink.reason', 'Fixed by ' || my_name(), true);
  update orders set fix_flag = false where order_id = p_order_id;
  perform set_config('everylink.internal', 'off', true);
end $$;

-- ================================================================ 4. ADMIN: UNDO THIS CHANGE
-- App: supabase.rpc('undo_change', { p_log_id: 'LOG-0042' })
create function undo_change(p_log_id text)
returns text
language plpgsql security definer set search_path = public as $$
declare
  c change_log%rowtype;
  key text;
  parts text[];
begin
  if not (is_admin() or is_system()) then raise exception 'Only an admin can undo a change.'; end if;
  select * into c from change_log where change_log_id = p_log_id;
  if not found then raise exception 'Change % was not found.', p_log_id; end if;
  perform set_config('everylink.reason', 'Undo of ' || p_log_id, true);

  -- a new record: undo = delete it (hidden, can be restored)
  if c.action = 'create' then
    perform void_record(c.table_name, c.record_id, 'Undo of ' || p_log_id);
    return 'Removed ' || c.record_id;
  end if;
  -- a status change: go back through the toggle, so stock stays right
  if c.table_name = 'orders' and c.column_name = 'status' then
    perform set_order_status(c.record_id, c.old_value, null, 'Undo of ' || p_log_id);
    return 'Status of ' || c.record_id || ' back to ' || c.old_value;
  end if;
  if c.column_name is null or c.column_name in ('order_value', 'margin') then
    raise exception 'This change cannot be undone on its own (it is worked out from other fields).';
  end if;

  key := case c.table_name
    when 'orders' then 'order_id'      when 'farmers' then 'farmer_id'   when 'riders' then 'rider_id'
    when 'goods' then 'good_id'        when 'good_prices' then 'price_id' when 'stock_log' then 'log_id'
    when 'money_in' then 'money_in_id' when 'money_out' then 'money_out_id' when 'deliveries' then 'delivery_id'
    when 'users' then 'user_id'        when 'categories' then 'category_id' when 'budget_changes' then 'change_id'
    when 'budget_settings' then 'id'   when 'order_lines' then 'order_lines' end;
  if key is null then raise exception 'Changes in % cannot be undone here.', c.table_name; end if;

  if key = 'order_lines' then
    parts := string_to_array(c.record_id, '/');
    execute format('update order_lines set %I = %L where order_id = %L and good_id = %L',
                   c.column_name, c.old_value, parts[1], parts[2]);
  else
    execute format('update %I set %I = %L where %I = %L',
                   c.table_name, c.column_name, c.old_value, key, c.record_id);
  end if;
  return c.column_name || ' of ' || c.record_id || ' back to ' || coalesce(c.old_value, '(blank)');
end $$;

-- ================================================================ 5. CLEARER MESSAGES ON ORDERS
create or replace function order_rules() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  c text;
  other record;
  role text := app_role();
  locked text[] := array['delivered', 'part_delivered', 'returned'];
begin
  -- codes: capitals, no spaces, no duplicates, right format, never on two orders
  select coalesce(array_agg(distinct upper(trim(x))) filter (where trim(x) <> ''), '{}')
    into new.mpesa_codes from unnest(new.mpesa_codes) x;
  foreach c in array new.mpesa_codes loop
    if not is_mpesa_code(c) then
      raise exception '"%" does not look like an M-Pesa code. It should be 10 letters or numbers, e.g. UK2PSBNOL8.', c;
    end if;
    select o.order_id, o.mpesa_name, o.order_date into other from orders o
     where c = any(o.mpesa_codes) and o.order_id <> new.order_id and not o.is_voided limit 1;
    if found then
      raise exception 'Code % is already on % (%, %). Check the code, or flag that order if it went on the wrong one.',
        c, other.order_id, other.mpesa_name, to_char(other.order_date, 'DD Mon');
    end if;
    if exists (select 1 from money_in where mpesa_code = c and not is_voided) then
      raise exception 'Code % is already recorded as other money in. Check the code with the admin.', c;
    end if;
  end loop;

  -- friendly versions of the two M-Pesa rules (the database still enforces them)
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

  -- UPDATE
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

create or replace function order_line_lock() returns trigger
language plpgsql security definer set search_path = public as $$
declare s text;
begin
  select status into s from orders where order_id = coalesce(new.order_id, old.order_id);
  if s in ('delivered', 'part_delivered', 'returned') and not (is_admin() or is_system()) then
    raise exception 'This order is already %, so only an admin can change its items. Use "Flag a mistake" to tell them.',
      replace(s, '_', ' ');
  end if;
  if tg_op = 'DELETE' then
    insert into change_log (user_id, action, table_name, record_id, column_name, old_value, reason)
    values (my_user_id(), 'edit', 'order_lines', old.order_id || '/' || old.good_id,
            'quantity', old.quantity::text, coalesce(change_reason(), 'Item removed by ' || my_name()));
    return old;
  end if;
  return new;
end $$;

-- Delivery needs a code: say so before the database refuses
create or replace function set_order_status(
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
  if not found then raise exception 'Order % was not found.', p_order_id; end if;
  if p_status = o.status then return o.status; end if;
  if p_status in ('delivered', 'part_delivered') and cardinality(o.mpesa_codes) = 0 and not o.is_legacy then
    raise exception 'Add the M-Pesa code before marking % delivered: no sale without a code.', p_order_id;
  end if;
  if p_status in ('cancelled', 'returned', 'preparing') and nullif(trim(p_reason), '') is null
     and o.status <> 'preparing' then
    raise exception 'Add a short reason for moving this order to %.', replace(p_status, '_', ' ');
  end if;
  perform set_config('everylink.reason', coalesce(p_reason, ''), true);

  if p_status = 'preparing' then
    update deliveries set is_voided = true where order_id = p_order_id and not is_voided;
  else
    insert into deliveries (order_id, rider_id, outcome, received_by, farmer_feedback)
    values (p_order_id, o.rider_id, p_status, p_received_by, p_feedback)
    returning delivery_id into d_id;

    if p_status = 'delivered' then
      insert into delivery_lines (delivery_id, good_id, quantity)
      select d_id, f.good_id, f.outstanding from order_fulfilment_now(p_order_id) f where f.outstanding > 0;
    elsif p_status = 'part_delivered' then
      if p_items is null then raise exception 'List the items that were handed over.'; end if;
      for it in select * from jsonb_to_recordset(p_items) as x(good_id text, quantity int) loop
        if it.quantity <= 0 or it.quantity > coalesce(
             (select outstanding from order_fulfilment_now(p_order_id) where good_id = it.good_id), 0) then
          raise exception 'Cannot hand over % of %: that is more than is still owed.', it.quantity, it.good_id;
        end if;
        insert into delivery_lines values (d_id, it.good_id, it.quantity);
      end loop;
    elsif p_status in ('returned', 'cancelled') then
      if p_status = 'returned' and p_items is not null then
        for it in select * from jsonb_to_recordset(p_items) as x(good_id text, quantity int) loop
          if it.quantity <= 0 or it.quantity > coalesce(
               (select delivered from order_fulfilment_now(p_order_id) where good_id = it.good_id), 0) then
            raise exception 'Cannot return % of %: that is more than was delivered.', it.quantity, it.good_id;
          end if;
          insert into delivery_lines values (d_id, it.good_id, -it.quantity);
        end loop;
      else
        insert into delivery_lines (delivery_id, good_id, quantity)
        select d_id, f.good_id, -f.delivered from order_fulfilment_now(p_order_id) f where f.delivered > 0;
      end if;
    end if;
  end if;

  perform set_config('everylink.status_change', 'on', true);
  update orders set status = p_status where order_id = p_order_id;
  perform set_config('everylink.status_change', 'off', true);
  return p_status;
end $$;

-- ================================================================ SHOW FLAGS IN THE VIEWS
create or replace view v_orders as
select ot.order_id, ot.order_date, ot.week_start,
       ot.rider_id, r.name as rider_name,
       ot.farmer_id, f.name as farmer_name, ot.mpesa_name, ot.phone_on_order,
       ot.source, ot.items, ot.items_summary,
       ot.order_value,
       case when can_see_money() then ot.margin end as margin,
       ot.amount_paid, ot.mpesa_codes, ot.has_code, ot.payment_state, ot.payment_label,
       ot.payment_timing, ot.shortfall_type, ot.payment_issue,
       ot.status, ot.is_sale, ot.delivery_pref, ot.note, ot.is_legacy,
       u.name as entered_by_name, ot.entered_at,
       o.fix_flag, o.fix_note, fu.name as fix_flagged_by_name, o.fix_flagged_at
from calc.order_totals ot
join orders o on o.order_id = ot.order_id
join farmers f on f.farmer_id = ot.farmer_id
left join riders r on r.rider_id = ot.rider_id
left join users u on u.user_id = ot.entered_by
left join users fu on fu.user_id = o.fix_flagged_by
where can_see_rider(ot.rider_id);

create or replace view v_data_checks as
select 'flagged' as check_name, o.order_id as record_id, o.order_date as on_date,
       'Flagged by ' || coalesce(u.name, '?') || ': ' || o.fix_note as detail, null::numeric as amount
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

-- Kinder message when there is nothing you may delete or restore
create or replace function void_record(p_table text, p_id text, p_reason text, p_restore boolean default false)
returns void
language plpgsql as $$   -- runs with the caller's rights, so the RLS rules still apply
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
  if n = 0 then
    raise exception 'You can only % what you added yourself. If % is wrong, use "Flag a mistake" or ask an admin.',
      case when p_restore then 'restore' else 'delete' end, p_id;
  end if;
end $$;

-- Recently deleted (for the "Recently deleted" list): your own, or all for admin
create view v_recently_deleted as
select c.changed_at as deleted_at, c.table_name, c.record_id, u.name as deleted_by, c.reason
from change_log c left join users u on u.user_id = c.user_id
where c.action = 'void'
  and c.changed_at > now() - interval '30 days'
  and (is_admin() or c.user_id = my_user_id())
  and not exists (select 1 from change_log r where r.table_name = c.table_name and r.record_id = c.record_id
                    and r.action = 'restore' and r.changed_at > c.changed_at)
order by c.changed_at desc;

-- ================================================================ PERMISSIONS FOR THE NEW PIECES
grant select on v_recently_deleted to authenticated;
revoke all on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;