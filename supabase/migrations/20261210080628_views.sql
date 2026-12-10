-- =====================================================================
-- Everylink · Step 4: Views (worked out by the database, read by the dashboard)
--
-- Layer 1, schema "calc": shared maths. Not readable by the app directly.
-- Layer 2, schema "public": one or more views per screen. Each view decides
--   which rows the signed-in person may see, and blanks money columns
--   (margins, buying prices, cash, budget) for people who may not see money.
-- Period screens (Statistics) are functions: stats_summary(from, to) etc.
--
-- Metric rules follow Developer handoff v1.1 §5 and the 10/12 decisions:
--   * all metrics by order date, EAT, Monday-Sunday weeks
--   * a SALE = an order with an M-Pesa code that is delivered or part-delivered
--   * cancelled orders never count as orders, customers or payments
-- =====================================================================

-- ================================================================ WHO SEES WHAT (used by every view)
-- Money: admin, and viewers marked can_see_money (seniors). Not operations, drivers or Songa.
create function can_see_money() returns boolean
language sql stable security definer set search_path = public as $$
  select is_system() or exists (select 1 from users where auth_user_id = auth.uid() and is_active
           and (role = 'admin' or (role = 'viewer' and can_see_money)))
$$;

-- Rows of a rider: everyone signed in except drivers see all riders; drivers see their own.
create function can_see_rider(p_rider_id text) returns boolean
language sql stable security definer set search_path = public as $$
  select is_system() or app_role() in ('admin', 'operations', 'viewer')
      or (app_role() = 'driver' and p_rider_id = my_rider_id())
$$;

-- Whole-business pages (customers, stock, prices, statistics, data checks): not drivers.
create function can_see_business() returns boolean
language sql stable security definer set search_path = public as $$
  select is_system() or app_role() in ('admin', 'operations', 'viewer')
$$;

create schema calc;

-- ================================================================ CALC: ORDER TOTALS
-- One row per order (voided orders left out), with payment worked out.
create view calc.order_totals as
with lines as (
  select ol.order_id,
         sum(ol.quantity)                                        as items,
         sum(ol.quantity * ol.unit_price)                        as lines_total,
         string_agg(g.name || coalesce(' ' || g.size, '') || ' ×' || ol.quantity, ', '
                    order by g.sort_order nulls last, g.name)    as items_summary
  from order_lines ol join goods g on g.good_id = ol.good_id
  group by ol.order_id
)
select o.order_id, o.order_date, o.week_start, o.farmer_id, o.rider_id, o.mpesa_name,
       o.phone_on_order, o.source, o.status, o.delivery_pref, o.note, o.is_legacy,
       o.entered_by, o.entered_at, o.shortfall_type, o.payment_timing,
       coalesce(l.items, 0)                        as items,
       l.items_summary,
       o.order_value, o.margin,
       coalesce(l.lines_total, 0)                  as lines_total,
       o.amount_paid, o.mpesa_codes,
       cardinality(o.mpesa_codes) > 0              as has_code,
       (o.status <> 'cancelled')                   as counts,       -- counts as an order
       (cardinality(o.mpesa_codes) > 0
        and o.status in ('delivered', 'part_delivered')) as is_sale,
       (o.order_date between date '2026-10-29' and date '2026-11-04') as before_5_nov,
       case
         when o.status = 'cancelled'                         then 'cancelled'
         when o.amount_paid is null                          then 'not_recorded'
         when o.amount_paid = o.order_value                  then 'paid'
         when o.amount_paid < o.order_value                  then 'short'
         else 'over'
       end                                         as payment_state,
       case
         when o.status = 'cancelled' then 'Cancelled'
         when o.order_date between date '2026-10-29' and date '2026-11-04' then 'Before 5 Nov'
         when o.amount_paid is null then 'Not recorded'
         when o.amount_paid = o.order_value then 'Paid'
         when o.amount_paid < o.order_value then
           to_char(o.order_value - o.amount_paid, 'FM999,999,990') || ' KES short'
           || case o.shortfall_type when 'discount' then ' · discount' when 'still_owed' then ' · still owed' else '' end
         else to_char(o.amount_paid - o.order_value, 'FM999,999,990') || ' KES over'
       end                                         as payment_label,
       -- delivered with missing or mismatched payment, discounts and pre-5-Nov excluded
       (o.status in ('delivered', 'part_delivered')
        and not (o.order_date between date '2026-10-29' and date '2026-11-04')
        and (o.amount_paid is null or o.amount_paid <> o.order_value)
        and o.shortfall_type is distinct from 'discount') as payment_issue,
       -- still to collect on a sale (blank paid = the full value; discounts excluded)
       case when cardinality(o.mpesa_codes) > 0 and o.status in ('delivered', 'part_delivered')
                 and o.shortfall_type is distinct from 'discount'
            then greatest(o.order_value - coalesce(o.amount_paid, 0), 0) else 0 end as still_to_collect
from orders o
left join lines l on l.order_id = o.order_id
where not o.is_voided;

-- ================================================================ CALC: FULFILMENT
-- One row per order line: ordered vs handed over (returns subtract).
create view calc.fulfilment as
select ol.order_id, ol.good_id, ol.quantity as ordered,
       coalesce(sum(dl.quantity), 0)::int                     as delivered,
       (ol.quantity - coalesce(sum(dl.quantity), 0))::int     as outstanding
from order_lines ol
join orders o on o.order_id = ol.order_id and not o.is_voided
left join deliveries d on d.order_id = ol.order_id and not d.is_voided
left join delivery_lines dl on dl.delivery_id = d.delivery_id and dl.good_id = ol.good_id
group by ol.order_id, ol.good_id, ol.quantity;

-- ================================================================ CALC: STOCK
-- Counted per purchased pack. Half bars / pieces count against the 1 kg bar.
create view calc.stock as
with base as (
  select good_id, coalesce(parent_good_id, good_id) as base_id, coalesce(parent_fraction, 1) as f
  from goods
),
added as (
  select b.base_id, sum(s.quantity * b.f) as added, min(s.expiry_date) filter (where s.expiry_date >= today_eat()) as next_expiry,
         bool_or(s.entry_type = 'purchase') as ever_bought
  from stock_log s join base b on b.good_id = s.good_id
  where not s.is_voided group by b.base_id
),
moved as (
  select b.base_id,
         sum(f.delivered * b.f) as delivered,
         sum(case when o.status in ('preparing', 'out_for_delivery', 'part_delivered', 'not_delivered')
                  then greatest(f.outstanding, 0) * b.f else 0 end) as undelivered
  from calc.fulfilment f
  join orders o on o.order_id = f.order_id
  join base b on b.good_id = f.good_id
  group by b.base_id
)
select g.good_id, g.name, g.size, g.sort_order, g.reorder_level,
       coalesce(a.added, 0)                                             as stock_added,
       coalesce(m.delivered, 0)                                         as delivered,
       coalesce(m.undelivered, 0)                                       as undelivered,
       coalesce(a.added, 0) - coalesce(m.delivered, 0)                  as on_hand,
       coalesce(a.added, 0) - coalesce(m.delivered, 0) - coalesce(m.undelivered, 0) as available,
       a.next_expiry,
       case
         when not coalesce(a.ever_bought, false)                        then 'not_stocked'
         when coalesce(a.added,0) - coalesce(m.delivered,0) - coalesce(m.undelivered,0) < 0 then 'short'
         when g.reorder_level is not null
              and coalesce(a.added,0) - coalesce(m.delivered,0) - coalesce(m.undelivered,0) <= g.reorder_level then 'reorder'
         else 'ok'
       end                                                              as status
from goods g
left join added a on a.base_id = g.good_id
left join moved m on m.base_id = g.good_id
where not g.is_voided and g.parent_good_id is null;

-- ================================================================ CALC: WEEKS
-- Every Monday from the first record (or budget start) to the end of the budget plan.
create view calc.weeks as
with s as (select * from budget_settings where id = 1),
b as (
  select least((select min(order_date) from orders where not is_voided),
               (select min(eat_date(paid_at)) from money_in where not is_voided),
               (select min(eat_date(paid_at)) from money_out where not is_voided),
               (select start_date from s), today_eat()) as first_day,
         greatest(today_eat(), (select start_date + total_weeks * 7 - 1 from s)) as last_day
)
select w::date as week_start,
       case when (select start_date from s) is not null
            then ((w::date - (select start_date from s)) / 7) + 1 end as week_no,
       coalesce(w::date between (select start_date from s)
                and (select start_date + total_weeks * 7 - 1 from s), false) as in_plan,
       w::date = week_monday(today_eat()) as this_week
from b, generate_series(week_monday(b.first_day), week_monday(b.last_day), interval '7 days') w;

-- ================================================================ ALL SCREENS: SIDEBAR BADGES
create view v_nav_counts as
select
  (select count(*) from calc.order_totals where counts and order_date = today_eat() and can_see_rider(rider_id)) as todays_orders,
  (select count(*) from calc.order_totals where status in ('preparing','out_for_delivery') and can_see_rider(rider_id)) as open_orders,
  (select count(*) from calc.stock where status in ('short','reorder') and can_see_business())               as stock_alerts,
  (select count(*) from riders  where not is_voided and can_see_business())                                   as riders,
  (select count(*) from farmers where not is_voided and can_see_business())                                   as customers,
  app_role() as my_role, can_see_money() as sees_money;

-- ================================================================ TODAY'S CHECK
-- One row per item on today's orders (EAT).
create view v_today_orders as
select ot.order_id, ol.good_id,
       ot.rider_id, r.name as rider_name,
       ot.farmer_id, ot.mpesa_name as customer, ot.phone_on_order as contact,
       g.name || coalesce(' ' || g.size, '') as item, ol.quantity,
       ol.quantity * ol.unit_price           as revenue,
       ot.status, ot.payment_label, ot.has_code, ot.entered_at
from calc.order_totals ot
join order_lines ol on ol.order_id = ot.order_id
join goods g on g.good_id = ol.good_id
left join riders r on r.rider_id = ot.rider_id
where ot.order_date = today_eat() and can_see_rider(ot.rider_id);

create view v_today_summary as
select count(*) filter (where counts)                                   as orders,
       coalesce(sum(order_value) filter (where counts), 0)              as revenue,
       case when can_see_money() then coalesce(sum(margin) filter (where counts), 0) end as margin,
       coalesce(sum(amount_paid) filter (where counts), 0)              as payments,
       count(*) filter (where status = 'not_delivered')                 as issues,
       count(*) filter (where counts and not has_code)                  as unconfirmed,
       count(*) filter (where payment_issue)                            as payment_issues,
       count(*) filter (where counts and nullif(trim(phone_on_order), '') is null) as missing_phones
from calc.order_totals
where order_date = today_eat() and can_see_rider(rider_id);

-- ================================================================ ORDERS
-- Every order. The app filters by tab, search, period and rider (handoff §7).
create view v_orders as
select ot.order_id, ot.order_date, ot.week_start,
       ot.rider_id, r.name as rider_name,
       ot.farmer_id, f.name as farmer_name, ot.mpesa_name, ot.phone_on_order,
       ot.source, ot.items, ot.items_summary,
       ot.order_value,
       case when can_see_money() then ot.margin end as margin,
       ot.amount_paid, ot.mpesa_codes, ot.has_code, ot.payment_state, ot.payment_label,
       ot.payment_timing, ot.shortfall_type, ot.payment_issue,
       ot.status, ot.is_sale, ot.delivery_pref, ot.note, ot.is_legacy,
       u.name as entered_by_name, ot.entered_at
from calc.order_totals ot
join farmers f on f.farmer_id = ot.farmer_id
left join riders r on r.rider_id = ot.rider_id
left join users u on u.user_id = ot.entered_by
where can_see_rider(ot.rider_id);

-- What was ordered vs handed over, per item (order detail panel)
create view v_order_items as
select fu.order_id, fu.good_id, g.name || coalesce(' ' || g.size, '') as item,
       fu.ordered, fu.delivered, fu.outstanding,
       ol.unit_price, case when can_see_money() then ol.unit_cost end as unit_cost
from calc.fulfilment fu
join order_lines ol on ol.order_id = fu.order_id and ol.good_id = fu.good_id
join goods g on g.good_id = fu.good_id
join orders o on o.order_id = fu.order_id
where can_see_rider(o.rider_id);

-- ================================================================ STATISTICS (functions: one period for all cards)
-- App: supabase.rpc('stats_summary', { p_from: '2026-11-01', p_to: '2026-11-30' })
-- Leave both empty for All time. Compare with the same length just before (handoff §5).
create function stats_summary(p_from date default null, p_to date default null)
returns table (
  orders bigint, customers bigint, paid numeric, items_per_order numeric, phone_orders bigint,
  cancelled bigint, issues bigint, unconfirmed bigint,
  sales numeric, sales_count bigint, margin numeric, margin_pct numeric, avg_margin numeric,
  units_sold bigint, still_to_collect numeric)
language sql stable security definer set search_path = public as $$
  select count(*) filter (where counts),
         count(distinct farmer_id) filter (where counts),
         coalesce(sum(amount_paid) filter (where counts), 0),
         round(coalesce(sum(items) filter (where counts), 0)::numeric / nullif(count(*) filter (where counts), 0), 1),
         count(*) filter (where counts and source = 'phone_call'),
         count(*) filter (where status = 'cancelled'),
         count(*) filter (where status = 'not_delivered'),
         count(*) filter (where counts and not has_code),
         coalesce(sum(order_value) filter (where is_sale), 0),
         count(*) filter (where is_sale),
         case when can_see_money() then coalesce(sum(margin) filter (where is_sale), 0) end,
         case when can_see_money() then round(100 * sum(margin) filter (where is_sale)
              / nullif(sum(order_value) filter (where is_sale), 0), 1) end,
         case when can_see_money() then round(sum(margin) filter (where is_sale)
              / nullif(count(*) filter (where is_sale), 0), 1) end,
         coalesce(sum(items) filter (where is_sale), 0)::bigint,
         coalesce(sum(still_to_collect), 0)
  from calc.order_totals
  where can_see_business()
    and (p_from is null or order_date >= p_from) and (p_to is null or order_date <= p_to)
$$;

-- Sales per day (line chart). Days with no sales are 0, so the line never jumps.
create function stats_by_day(p_from date, p_to date)
returns table (day date, sales numeric, margin numeric, orders bigint)
language sql stable security definer set search_path = public as $$
  select d::date,
         coalesce(sum(ot.order_value) filter (where ot.is_sale), 0),
         case when can_see_money() then coalesce(sum(ot.margin) filter (where ot.is_sale), 0) end,
         count(ot.order_id) filter (where ot.counts)
  from generate_series(p_from, p_to, interval '1 day') d
  left join calc.order_totals ot on ot.order_date = d::date
  where can_see_business()
  group by d order by d
$$;

-- Orders and sales per week (bar chart; "This week" is still running)
create function stats_by_week(p_from date default null, p_to date default null)
returns table (week_start date, this_week boolean, orders bigint, sales numeric, margin numeric)
language sql stable security definer set search_path = public as $$
  select w.week_start, w.this_week,
         count(ot.order_id) filter (where ot.counts),
         coalesce(sum(ot.order_value) filter (where ot.is_sale), 0),
         case when can_see_money() then coalesce(sum(ot.margin) filter (where ot.is_sale), 0) end
  from calc.weeks w
  left join calc.order_totals ot on ot.week_start = w.week_start
  where can_see_business() and w.week_start <= week_monday(today_eat())
    and (p_from is null or w.week_start >= week_monday(p_from))
    and (p_to   is null or w.week_start <= p_to)
  group by w.week_start, w.this_week order by w.week_start
$$;

-- Units sold per item (sales only). Items with no sales show 0 ("Not sold yet").
create function stats_by_item(p_from date default null, p_to date default null)
returns table (good_id text, item text, sort_order int, units bigint, share_pct numeric,
               sales numeric, margin numeric)
language sql stable security definer set search_path = public as $$
  with s as (
    select ol.good_id, sum(ol.quantity) u, sum(ol.quantity * ol.unit_price) v,
           sum(ol.quantity * (ol.unit_price - ol.unit_cost)) m
    from calc.order_totals ot join order_lines ol on ol.order_id = ot.order_id
    where ot.is_sale and (p_from is null or ot.order_date >= p_from) and (p_to is null or ot.order_date <= p_to)
    group by ol.good_id
  )
  select g.good_id, g.name || coalesce(' ' || g.size, ''), g.sort_order,
         coalesce(s.u, 0)::bigint,
         round(100 * coalesce(s.u, 0) / nullif(sum(s.u) over (), 0), 1),
         coalesce(s.v, 0),
         case when can_see_money() then coalesce(s.m, 0) end
  from goods g left join s on s.good_id = g.good_id
  where not g.is_voided and can_see_business()
  order by coalesce(s.u, 0) desc, g.sort_order nulls last
$$;

-- Orders and sales per rider (current rider only)
create function stats_by_rider(p_from date default null, p_to date default null)
returns table (rider_id text, rider_name text, orders bigint, sales numeric)
language sql stable security definer set search_path = public as $$
  select r.rider_id, r.name,
         count(ot.order_id) filter (where ot.counts),
         coalesce(sum(ot.order_value) filter (where ot.is_sale), 0)
  from riders r
  left join calc.order_totals ot on ot.rider_id = r.rider_id
        and (p_from is null or ot.order_date >= p_from) and (p_to is null or ot.order_date <= p_to)
  where not r.is_voided and can_see_business()
  group by r.rider_id, r.name order by 4 desc, 3 desc
$$;

-- ================================================================ STOCK
create view v_stock as
select s.good_id, s.name || coalesce(' ' || s.size, '') as item, s.sort_order,
       s.available, s.on_hand, s.undelivered, s.stock_added, s.delivered,
       s.reorder_level, s.next_expiry, s.status, null::text as see_item
from calc.stock s
where can_see_business()
union all
select c.good_id, c.name || coalesce(' ' || c.size, ''), c.sort_order,
       floor(p.available / c.parent_fraction), floor(p.on_hand / c.parent_fraction),
       null, null, null, null, null, 'see_parent',
       p.name || coalesce(' ' || p.size, '')
from goods c join calc.stock p on p.good_id = c.parent_good_id
where not c.is_voided and can_see_business();

create view v_stock_alerts as
select count(*) filter (where status = 'short')    as short,
       count(*) filter (where status = 'reorder')  as reorder,
       count(*) filter (where undelivered > 0)     as awaiting_delivery
from calc.stock where can_see_business();

create view v_stock_log as
select s.log_id, s.entry_date, s.good_id, g.name || coalesce(' ' || g.size, '') as item,
       s.entry_type, s.quantity, s.reason, s.expiry_date,
       ub.name as bought_by, ue.name as entered_by
from stock_log s
join goods g on g.good_id = s.good_id
left join users ub on ub.user_id = s.bought_by
left join users ue on ue.user_id = s.entered_by
where not s.is_voided and can_see_business();

-- ================================================================ PRICES
-- Today's price per item, and the next scheduled change.
create view v_prices as
select g.good_id, g.name || coalesce(' ' || g.size, '') as item, g.sort_order,
       cur.sell_price,
       case when can_see_money() then cur.buy_price end                       as buy_price,
       case when can_see_money() then cur.sell_price - cur.buy_price end      as unit_margin,
       case when can_see_money() then round(100 * (cur.sell_price - cur.buy_price) / cur.sell_price, 1) end as margin_pct,
       cur.effective_from as since,
       nxt.effective_from as next_change_on, nxt.sell_price as next_sell_price
from goods g
left join lateral (select * from good_prices p where p.good_id = g.good_id and p.effective_from <= today_eat()
                   order by effective_from desc limit 1) cur on true
left join lateral (select * from good_prices p where p.good_id = g.good_id and p.effective_from > today_eat()
                   order by effective_from limit 1) nxt on true
where not g.is_voided and can_see_business();

create view v_price_log as
select p.price_id, p.effective_from as applies_from, p.good_id,
       g.name || coalesce(' ' || g.size, '') as item,
       p.sell_price, case when can_see_money() then p.buy_price end as buy_price,
       u.name as changed_by, p.reason as note, p.entered_at
from good_prices p join goods g on g.good_id = p.good_id
left join users u on u.user_id = p.entered_by
where can_see_business();

-- ================================================================ RIDERS
-- Incentive: KES 100 for every 10 delivered orders (sales).
create view v_riders as
with per_farmer as (
  select rider_id, farmer_id, count(distinct order_date) as days
  from calc.order_totals where counts group by rider_id, farmer_id
),
paid as (
  select rider_id, sum(amount) as amount from money_out
  where not is_voided and rider_id is not null group by rider_id
)
select r.rider_id, r.name, r.phone, r.route,
       min(ot.order_date) filter (where ot.counts)                      as first_order,
       count(ot.order_id) filter (where ot.counts)                      as orders,
       count(ot.order_id) filter (where ot.is_sale)                     as delivered,
       count(ot.order_id) filter (where ot.status = 'cancelled')        as cancelled,
       count(ot.order_id) filter (where ot.counts and ot.source = 'phone_call') as by_phone,
       coalesce(sum(ot.order_value) filter (where ot.is_sale), 0)       as sales,
       case when can_see_money() then coalesce(sum(ot.margin) filter (where ot.is_sale), 0) end as margin,
       (select count(*) from per_farmer pf where pf.rider_id = r.rider_id)               as customers,
       (select count(*) from per_farmer pf where pf.rider_id = r.rider_id and pf.days >= 2) as come_back,
       100 * (count(ot.order_id) filter (where ot.is_sale) / 10)        as incentive_earned,
       case when can_see_money() or app_role() = 'driver'    -- a driver sees their own
            then coalesce((select amount from paid where paid.rider_id = r.rider_id), 0) end as incentive_paid,
       10 - (count(ot.order_id) filter (where ot.is_sale) % 10)         as orders_to_next_100
from riders r
left join calc.order_totals ot on ot.rider_id = r.rider_id
where not r.is_voided and can_see_rider(r.rider_id)
group by r.rider_id;

-- Orders per rider per week, cancelled included (cards and heatmap)
create view v_rider_weeks as
select w.week_start, w.this_week, r.rider_id, r.name as rider_name,
       count(ot.order_id) as orders
from riders r
cross join calc.weeks w
left join calc.order_totals ot on ot.rider_id = r.rider_id and ot.week_start = w.week_start
where not r.is_voided and can_see_rider(r.rider_id)
  and w.week_start <= week_monday(today_eat())
  and w.week_start >= (select coalesce(min(week_start), week_monday(today_eat())) from calc.order_totals)
group by w.week_start, w.this_week, r.rider_id, r.name;

-- ================================================================ CUSTOMERS
-- Come back = 2+ non-cancelled orders on different dates. Spent = value of sales; Paid below.
create view v_customers as
with st as (
  select farmer_id,
         count(*) filter (where counts)                                  as orders,
         count(distinct order_date) filter (where counts)                as order_days,
         max(order_date) filter (where counts)                           as last_order,
         coalesce(sum(order_value) filter (where is_sale), 0)            as spent,
         coalesce(sum(amount_paid) filter (where counts), 0)             as paid
  from calc.order_totals group by farmer_id
),
cur_rider as (
  select distinct on (farmer_id) farmer_id, rider_id
  from calc.order_totals where counts and rider_id is not null
  order by farmer_id, order_date desc, entered_at desc
),
shared as (
  select f.farmer_id, count(*) as others
  from farmers f join farmers f2 on f2.phone = f.phone and f2.farmer_id <> f.farmer_id and not f2.is_voided
  where nullif(trim(f.phone), '') is not null
  group by f.farmer_id
)
select f.farmer_id, f.name, f.phone, cr.rider_id, r.name as rider_name,
       coalesce(st.orders, 0) as orders, st.last_order,
       coalesce(st.spent, 0) as spent, coalesce(st.paid, 0) as paid,
       coalesce(st.order_days, 0) >= 2                          as come_back,
       nullif(trim(f.phone), '') is null                         as no_phone,
       sh.others is not null                                     as same_phone,
       (sh.others is not null and f.phone_check is null)         as to_check,
       f.phone_check, f.same_as_farmer_id,
       not f.is_farmer                                           as not_farmer,
       f.note
from farmers f
left join st        on st.farmer_id = f.farmer_id
left join cur_rider cr on cr.farmer_id = f.farmer_id
left join riders r  on r.rider_id = cr.rider_id
left join shared sh on sh.farmer_id = f.farmer_id
where not f.is_voided and can_see_business();

create view v_customer_orders as
select ot.farmer_id, ot.order_id, ot.order_date, ot.items_summary,
       ot.order_value, ot.amount_paid, ot.payment_label, ot.status
from calc.order_totals ot
where ot.counts and can_see_business();

-- ================================================================ DATA CHECKS (evening check)
create view v_data_checks as
select 'payment_issue' as check_name, order_id as record_id, order_date as on_date,
       'Delivered, payment ' || lower(payment_label) as detail, order_value - coalesce(amount_paid, 0) as amount
from calc.order_totals where payment_issue
union all
select 'unconfirmed', order_id, order_date, 'No M-Pesa code yet (not a sale)', order_value
from calc.order_totals where counts and not has_code and not is_legacy
union all
select 'legacy_to_review', order_id, order_date, 'Migrated from the sheets; rules were not applied', order_value
from calc.order_totals where is_legacy and counts and status in ('delivered', 'part_delivered') and not has_code
union all
select 'value_mismatch', order_id, order_date, 'Saved value ' || order_value || ' vs items ' || lines_total, order_value - lines_total
from calc.order_totals where counts and order_value <> lines_total
union all
select 'waiting_for_rider', order_id, order_date, 'No rider assigned', null
from calc.order_totals where counts and rider_id is null
union all
select 'missing_phone', order_id, order_date, 'No phone on the order', null
from calc.order_totals where counts and nullif(trim(phone_on_order), '') is null
union all
select 'shared_phone', farmer_id, null, name || ' shares phone ' || phone || ' with another customer', null
from v_customers where to_check
union all
select 'negative_stock', good_id, null, name || coalesce(' ' || size, '') || ' available ' || available, null
from calc.stock where status = 'short';
-- (rows only appear for people who may see the business; drivers see none)

-- ================================================================ BUDGET AND CASH (money only)
-- Farmer payments come from the orders (category 'farmer_payments', by order week).
create view calc.actual as
select week_start, category_id, sum(amount) as amount from (
  select week_start, category_id, amount from money_in  where not is_voided
  union all
  select week_start, category_id, amount from money_out where not is_voided
  union all
  select week_start, 'farmer_payments', amount_paid from calc.order_totals where counts and amount_paid > 0
) x group by week_start, category_id;

create view v_budget as
with s as (select * from budget_settings where id = 1),
avg as (
  select c.category_id,
         coalesce((select sum(a.amount) from calc.actual a, s
                   where a.category_id = c.category_id
                     and a.week_start between week_monday(s.avg_from) and week_monday(s.avg_to)), 0)
         / greatest(1, (select ((week_monday(avg_to) - week_monday(avg_from)) / 7) + 1 from s)) as per_week
  from categories c
),
plan as (
  select w.week_start, w.week_no, c.category_id, c.name, c.flow,
         case when c.plan_method = 'none' then 0
              when w.week_no >= coalesce(c.start_week, 1)
                   and (w.week_no - coalesce(c.start_week, 1)) % coalesce(c.repeat_weeks, 1) = 0
              then round(case c.plan_method when 'fixed' then c.weekly_amount else a.per_week end, 0)
              else 0 end as usual
  from calc.weeks w cross join categories c join avg a on a.category_id = c.category_id
  where w.in_plan
)
select p.week_start, p.week_no, p.category_id, p.name as category, p.flow,
       coalesce(bc.amount, p.usual)                               as planned,
       bc.reason                                                  as plan_changed_because,
       coalesce(ac.amount, 0)                                     as actual,
       coalesce(ac.amount, 0) - coalesce(bc.amount, p.usual)      as variance,
       greatest(coalesce(bc.amount, p.usual) - coalesce(ac.amount, 0), 0) as still_to_come
from plan p
left join budget_changes bc on bc.week_start = p.week_start and bc.category_id = p.category_id
left join calc.actual ac   on ac.week_start = p.week_start and ac.category_id = p.category_id
where can_see_money();

-- One row per week: opening cash, in, out, closing, and the top-up needed.
-- Past and current weeks use what really happened (+ what is still to come this week);
-- future weeks use the plan.
create view v_cash as
with wk as (
  select w.week_start, w.week_no, w.this_week,
         w.week_start > week_monday(today_eat()) as future,
         coalesce((select sum(actual) from v_budget b where b.week_start = w.week_start and b.flow = 'in'), 0)
           + coalesce((select sum(a.amount) from calc.actual a join categories c on c.category_id = a.category_id
                       where a.week_start = w.week_start and c.flow = 'in' and not w.in_plan), 0) as actual_in,
         coalesce((select sum(actual) from v_budget b where b.week_start = w.week_start and b.flow = 'out'), 0)
           + coalesce((select sum(a.amount) from calc.actual a join categories c on c.category_id = a.category_id
                       where a.week_start = w.week_start and c.flow = 'out' and not w.in_plan), 0) as actual_out,
         coalesce((select sum(planned) from v_budget b where b.week_start = w.week_start and b.flow = 'in'), 0)  as plan_in,
         coalesce((select sum(planned) from v_budget b where b.week_start = w.week_start and b.flow = 'out'), 0) as plan_out,
         coalesce((select sum(still_to_come) from v_budget b where b.week_start = w.week_start and b.flow = 'in'), 0)  as to_come_in,
         coalesce((select sum(still_to_come) from v_budget b where b.week_start = w.week_start and b.flow = 'out'), 0) as to_come_out
  from calc.weeks w
),
flow as (
  select *,
         case when future then plan_in  else actual_in  end as money_in,
         case when future then plan_out else actual_out end as money_out
  from wk
),
run as (
  select *, coalesce(sum(money_in - money_out) over (order by week_start
                     rows between unbounded preceding and 1 preceding), 0) as opening
  from flow
)
select week_start, week_no, this_week, future,
       opening, money_in, money_out,
       opening + money_in - money_out                                   as closing,
       plan_in, plan_out,
       opening + money_in - money_out
         + case when this_week then to_come_in - to_come_out else 0 end as expected_closing,
       greatest(0, -(opening + money_in - money_out
         + case when this_week then to_come_in - to_come_out else 0 end)) as top_up_needed
from run
where can_see_money()
order by week_start;

-- ================================================================ CHANGE LOG (admins)
create view v_change_log as
select c.changed_at, u.name as who, c.action, c.table_name, c.record_id,
       c.column_name, c.old_value, c.new_value, c.reason
from change_log c left join users u on u.user_id = c.user_id
where is_admin() or is_system()
order by c.changed_at desc;