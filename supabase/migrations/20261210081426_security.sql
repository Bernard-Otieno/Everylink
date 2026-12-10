-- =====================================================================
-- Everylink · Step 5: Who can do what (Row Level Security)
--
-- After this step every table checks who is asking, row by row.
--
--                     Admin   Operations          Driver               Viewer (seniors / Songa)
--  Orders + items     all     add; edit own        own rider only;      read all
--                                                  add phone orders;
--                                                  edit own
--  Status toggle      yes     -                    -                    -
--  Farmers            all     add; edit own        read; add; edit own  read
--  Stock              all     add; edit own        -                    read
--  Goods, riders      all     read                 read goods           read
--  Prices             all     read selling price   -                    read selling price
--  Money in/out,      all     -                    -                    seniors read; Songa -
--  budget, categories
--  Users              all     own row              own row              own row
--  Change log         read    -                    -                    -
--
-- Money columns (order margin, item cost, buying price) cannot be read from
-- the tables at all; the Step 4 views show them to admin and seniors only.
-- Nothing at all for visitors who are not signed in.
-- =====================================================================

-- ================================================================ FARMERS: WHO ADDED THEM
-- (needed for "edit only what you added")
alter table farmers add column entered_by text references users(user_id);
create trigger farmers_entered_by before insert or update on farmers
  for each row execute function stamp_entered_by();

-- ================================================================ NOTHING FOR VISITORS
revoke all on all tables    in schema public from anon;
revoke all on all sequences in schema public from anon;
revoke all on schema calc from anon, authenticated, public;
alter default privileges in schema public revoke all on tables    from anon;

-- ================================================================ SIGNED-IN PEOPLE
grant usage on schema public to authenticated;
-- tables: read and write (RLS below decides which rows); views: read only
grant select, insert, update, delete on
  riders, users, farmers, goods, good_prices, categories, budget_settings, orders, order_lines,
  deliveries, delivery_lines, money_out, stock_log, money_in, budget_changes, change_log
  to authenticated;
grant select on
  v_nav_counts, v_today_orders, v_today_summary, v_orders, v_order_items,
  v_stock, v_stock_alerts, v_stock_log, v_prices, v_price_log,
  v_riders, v_rider_weeks, v_customers, v_customer_orders,
  v_data_checks, v_budget, v_cash, v_change_log
  to authenticated;
grant usage on all sequences in schema public to authenticated;

-- Money columns: closed on the tables (the views show them to the right people)
revoke select on orders, order_lines, good_prices from authenticated;
grant select (order_id, order_date, farmer_id, rider_id, mpesa_name, phone_on_order, source, status,
              order_value, currency, amount_paid, mpesa_codes, payment_timing, shortfall_type,
              delivery_pref, note, is_legacy, entered_by, entered_at, week_start, is_voided)
  on orders to authenticated;                                    -- not margin
grant select (order_id, good_id, quantity, unit_price, currency)
  on order_lines to authenticated;                               -- not unit_cost
grant select (price_id, good_id, sell_price, currency, effective_from, reason, entered_by, entered_at)
  on good_prices to authenticated;                               -- not buy_price

-- The change log is written by the database only
revoke insert, update, delete on change_log from authenticated;

-- ================================================================ TURN ON RLS EVERYWHERE
do $$
declare t text;
begin
  foreach t in array array['riders','users','farmers','goods','good_prices','categories','budget_settings',
                           'orders','order_lines','deliveries','delivery_lines','money_out','stock_log',
                           'money_in','budget_changes','change_log'] loop
    execute format('alter table %I enable row level security', t);
  end loop;
end $$;

-- Small helpers for the policies
create function is_role(variadic p_roles text[]) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce(app_role() = any(p_roles), false)
$$;

-- Can I see this order? (drivers: their own rider's orders only)
create function can_see_order(p_order_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from orders o where o.order_id = p_order_id and can_see_rider(o.rider_id))
$$;

-- Can I change this order? (admin: any; operations and drivers: the ones they entered)
create function can_edit_order(p_order_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select is_admin() or exists (select 1 from orders o where o.order_id = p_order_id
           and o.entered_by = my_user_id() and app_role() in ('operations', 'driver'))
$$;

-- ================================================================ USERS
create policy users_read  on users for select to authenticated using (auth_user_id = auth.uid() or is_admin());
create policy users_add   on users for insert to authenticated with check (is_admin());
create policy users_edit  on users for update to authenticated using (is_admin()) with check (is_admin());

-- ================================================================ RIDERS
create policy riders_read on riders for select to authenticated using (can_see_rider(rider_id));
create policy riders_add  on riders for insert to authenticated with check (is_admin());
create policy riders_edit on riders for update to authenticated using (is_admin()) with check (is_admin());

-- ================================================================ FARMERS
create policy farmers_read on farmers for select to authenticated
  using (can_see_business() or (is_role('driver') and not is_voided));
create policy farmers_add  on farmers for insert to authenticated
  with check (is_role('admin', 'operations', 'driver'));
create policy farmers_edit on farmers for update to authenticated
  using (is_admin() or (is_role('operations', 'driver') and entered_by = my_user_id()))
  with check (is_admin() or (is_role('operations', 'driver') and entered_by = my_user_id()));

-- ================================================================ GOODS AND PRICES
create policy goods_read on goods for select to authenticated using (app_role() is not null);
create policy goods_add  on goods for insert to authenticated with check (is_admin());
create policy goods_edit on goods for update to authenticated using (is_admin()) with check (is_admin());

create policy prices_read on good_prices for select to authenticated using (can_see_business());
create policy prices_add  on good_prices for insert to authenticated with check (is_admin());
create policy prices_edit on good_prices for update to authenticated using (is_admin()) with check (is_admin());

-- ================================================================ ORDERS
create policy orders_read on orders for select to authenticated using (can_see_rider(rider_id));
create policy orders_add  on orders for insert to authenticated
  with check (is_role('admin', 'operations') or (is_role('driver') and rider_id = my_rider_id()));
create policy orders_edit on orders for update to authenticated
  using (is_admin() or (is_role('operations', 'driver') and entered_by = my_user_id()))
  with check (is_admin() or (is_role('operations', 'driver') and entered_by = my_user_id()));

create policy order_lines_read   on order_lines for select to authenticated using (can_see_order(order_id));
create policy order_lines_add    on order_lines for insert to authenticated with check (can_edit_order(order_id));
create policy order_lines_edit   on order_lines for update to authenticated
  using (can_edit_order(order_id)) with check (can_edit_order(order_id));
create policy order_lines_remove on order_lines for delete to authenticated using (can_edit_order(order_id));

-- ================================================================ DELIVERIES (written by set_order_status)
create policy deliveries_read on deliveries for select to authenticated using (can_see_order(order_id));
create policy deliveries_fix  on deliveries for update to authenticated using (is_admin()) with check (is_admin());
create policy delivery_lines_read on delivery_lines for select to authenticated
  using (exists (select 1 from deliveries d where d.delivery_id = delivery_lines.delivery_id
                   and can_see_order(d.order_id)));

-- ================================================================ STOCK
create policy stock_read on stock_log for select to authenticated using (can_see_business());
create policy stock_add  on stock_log for insert to authenticated with check (is_role('admin', 'operations'));
create policy stock_edit on stock_log for update to authenticated
  using (is_admin() or (is_role('operations') and entered_by = my_user_id()))
  with check (is_admin() or (is_role('operations') and entered_by = my_user_id()));

-- ================================================================ MONEY AND BUDGET (admin writes; money viewers read)
create policy money_in_read  on money_in  for select to authenticated using (can_see_money());
create policy money_in_add   on money_in  for insert to authenticated with check (is_admin());
create policy money_in_edit  on money_in  for update to authenticated using (is_admin()) with check (is_admin());

create policy money_out_read on money_out for select to authenticated using (can_see_money());
create policy money_out_add  on money_out for insert to authenticated with check (is_admin());
create policy money_out_edit on money_out for update to authenticated using (is_admin()) with check (is_admin());

create policy categories_read on categories for select to authenticated using (can_see_money());
create policy categories_add  on categories for insert to authenticated with check (is_admin());
create policy categories_edit on categories for update to authenticated using (is_admin()) with check (is_admin());

create policy budget_settings_read on budget_settings for select to authenticated using (can_see_money());
create policy budget_settings_add  on budget_settings for insert to authenticated with check (is_admin());
create policy budget_settings_edit on budget_settings for update to authenticated using (is_admin()) with check (is_admin());

create policy budget_changes_read on budget_changes for select to authenticated using (can_see_money());
create policy budget_changes_add  on budget_changes for insert to authenticated with check (is_admin());
create policy budget_changes_edit on budget_changes for update to authenticated using (is_admin()) with check (is_admin());

-- ================================================================ CHANGE LOG
create policy change_log_read on change_log for select to authenticated using (is_admin());

-- ================================================================ A NOTE ON THE VIEWS
-- The views run as their owner and check the person themselves (Step 4), which is how
-- they can show margins to seniors while the tables keep them closed. Supabase's
-- Security Advisor will flag them as "security definer views": that is expected here.

-- ================================================================ FUNCTIONS: SIGNED-IN PEOPLE ONLY
-- (last, so it covers every helper above)
revoke all on all functions in schema public from anon, public;
grant execute on all functions in schema public to authenticated;