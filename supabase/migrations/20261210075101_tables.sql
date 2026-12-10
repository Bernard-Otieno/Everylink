-- =====================================================================
-- Everylink · Step 2: Tables (typed in by people)
-- Follows the live "Everylink data architecture" page, with the decisions
-- of 10/12/2026 (see claude/backend-decisions.md in the project).
-- Columns marked -- future stay empty during the PoC.
-- =====================================================================

-- Readable IDs, e.g. ORD-000123
create sequence seq_user;     create sequence seq_farmer;  create sequence seq_rider;
create sequence seq_good;     create sequence seq_price;   create sequence seq_order;
create sequence seq_delivery; create sequence seq_stock;   create sequence seq_money_in;
create sequence seq_money_out; create sequence seq_budget_change; create sequence seq_change_log;

-- Monday of the week a date falls in (fills week_start automatically)
create function week_monday(d date) returns date
language sql immutable parallel safe as $$
  select d - (extract(isodow from d)::int - 1)
$$;

-- Kenya date of a timestamp (EAT, UTC+3, no daylight saving)
create function eat_date(t timestamptz) returns date
language sql immutable parallel safe as $$
  select (t at time zone 'UTC' + interval '3 hours')::date
$$;

-- An M-Pesa code: 10 capital letters or digits
create function is_mpesa_code(c text) returns boolean
language sql immutable parallel safe as $$
  select c ~ '^[A-Z0-9]{10}$'
$$;

-- ================================================================ LISTS
create table riders (
  rider_id   text primary key default 'RDR-' || lpad(nextval('seq_rider')::text, 2, '0'),
  name       text not null,
  phone      text,
  route      text,                                   -- optional milk route
  is_voided  boolean not null default false
);

create table users (
  user_id        text primary key default 'USR-' || lpad(nextval('seq_user')::text, 2, '0'),
  auth_user_id   uuid unique references auth.users(id),  -- the Supabase login
  name           text not null,
  login          text,                               -- email or phone used to sign in
  role           text not null check (role in ('admin', 'operations', 'driver', 'viewer')),
  can_see_money  boolean not null default false,     -- viewers: seniors yes, Songa no (for now)
  rider_id       text references riders(rider_id),   -- drivers only: which rider they are
  is_active      boolean not null default true,
  check (role <> 'driver' or rider_id is not null)
);

create table farmers (
  farmer_id         text primary key default 'FRM-' || lpad(nextval('seq_farmer')::text, 3, '0'),
  name              text not null,
  phone             text,                            -- may be blank, wrong or shared
  is_farmer         boolean not null default true,   -- false = "Not a farmer"
  phone_check       text check (phone_check in ('same_person', 'shared_phone')),  -- admin's decision on a shared phone
  same_as_farmer_id text references farmers(farmer_id),  -- when phone_check = same_person
  note              text,
  county            text,                            -- future
  language          text,                            -- future: English or Kiswahili
  is_voided         boolean not null default false,
  check (same_as_farmer_id is distinct from farmer_id)
);

create table goods (
  good_id         text primary key default 'GD-' || lpad(nextval('seq_good')::text, 2, '0'),
  name            text not null,                     -- e.g. Sugar
  size            text,                              -- e.g. 1 kg
  sort_order      int,                               -- order on the Prices page (breaks ties in charts)
  reorder_level   int check (reorder_level >= 0),    -- "Reorder at"; blank = no threshold
  parent_good_id  text references goods(good_id),    -- half bar / piece -> 1 kg bar
  parent_fraction numeric(6,3) check (parent_fraction > 0 and parent_fraction <= 1),  -- 0.5 / 0.25
  barcode         text,                              -- future
  is_voided       boolean not null default false,
  check ((parent_good_id is null) = (parent_fraction is null)),
  check (parent_good_id is distinct from good_id)
);

create table good_prices (
  price_id       text primary key default 'PRC-' || lpad(nextval('seq_price')::text, 3, '0'),
  good_id        text not null references goods(good_id),
  sell_price     numeric(12,2) not null check (sell_price > 0),
  buy_price      numeric(12,2) not null check (buy_price >= 0),
  currency       text not null default 'KES',        -- future
  effective_from date not null,                      -- applies from 00:00 EAT that day
  reason         text,
  entered_by     text references users(user_id),     -- "changed by"
  entered_at     timestamptz not null default now(),
  unique (good_id, effective_from)                   -- one price per good per day
);

create table categories (
  category_id   text primary key,                    -- e.g. CAT-05
  name          text not null,                       -- e.g. Airtime
  flow          text not null check (flow in ('in', 'out')),
  plan_method   text not null check (plan_method in ('average', 'fixed', 'none')),
  weekly_amount numeric(12,2),                       -- only when fixed
  currency      text not null default 'KES',         -- future
  repeat_weeks  int check (repeat_weeks >= 1),       -- 1 = every week, 3 = every 3rd
  start_week    int check (start_week >= 1),         -- first budget week it appears
  check (plan_method <> 'fixed' or weekly_amount is not null)
);

create table budget_settings (
  id          int primary key default 1 check (id = 1),   -- one row only
  start_date  date not null check (extract(isodow from start_date) = 1),  -- Monday of week 1
  total_weeks int  not null check (total_weeks > 0),
  avg_from    date,
  avg_to      date,
  check (avg_to is null or avg_from is null or avg_to >= avg_from)
);

-- ================================================================ RECORDS
create table orders (
  order_id       text primary key default 'ORD-' || lpad(nextval('seq_order')::text, 3, '0'),
  order_date     date not null,
  farmer_id      text not null references farmers(farmer_id),
  rider_id       text references riders(rider_id),   -- blank = waiting for a rider
  mpesa_name     text not null,                      -- customer's M-Pesa name, as on the card
  phone_on_order text,                               -- blank allowed, no warning
  source         text not null check (source in ('card_photo', 'phone_call')),
  status         text not null default 'preparing' check (status in
                   ('preparing', 'out_for_delivery', 'delivered', 'part_delivered',
                    'not_delivered', 'returned', 'cancelled')),
  order_value    numeric(12,2) not null default 0,   -- saved, not recalculated
  margin         numeric(12,2) not null default 0,   -- saved, not recalculated
  currency       text not null default 'KES',        -- future
  -- payment (one running total; codes kept here, one code per order only)
  amount_paid    numeric(12,2) check (amount_paid >= 0),  -- blank = Not recorded
  mpesa_codes    text[] not null default '{}',
  payment_timing text check (payment_timing in ('order', 'delivery')),
  shortfall_type text check (shortfall_type in ('still_owed', 'discount')),
  delivery_pref  text check (delivery_pref in ('weekly', 'daily')),   -- optional, from the card
  note           text,
  is_legacy      boolean not null default false,     -- migrated from the sheets; rules below not applied
  entered_by     text references users(user_id),
  entered_at     timestamptz not null default now(),
  week_start     date generated always as (week_monday(order_date)) stored,
  is_voided      boolean not null default false,
  -- money can only be recorded with an M-Pesa code
  check (is_legacy or amount_paid is null or cardinality(mpesa_codes) > 0),
  -- no delivery without an M-Pesa code (a sale = code + delivered)
  check (is_legacy or status not in ('delivered', 'part_delivered') or cardinality(mpesa_codes) > 0)
);

create table order_lines (
  order_id   text not null references orders(order_id),
  good_id    text not null references goods(good_id),
  quantity   int  not null check (quantity > 0),
  unit_price numeric(12,2) not null,                 -- order-date selling price (copied, frozen)
  unit_cost  numeric(12,2) not null,                 -- order-date buying price (copied, frozen)
  currency   text not null default 'KES',            -- future
  primary key (order_id, good_id)
);

-- One row each time an admin moves an order past Preparing
create table deliveries (
  delivery_id     text primary key default 'DEL-' || lpad(nextval('seq_delivery')::text, 3, '0'),
  order_id        text not null references orders(order_id),
  rider_id        text references riders(rider_id),  -- who delivered (may differ from the order)
  delivered_at    timestamptz not null default now(),
  outcome         text not null check (outcome in
                    ('out_for_delivery', 'delivered', 'part_delivered',
                     'not_delivered', 'returned', 'cancelled')),
  received_by     text,                              -- e.g. farmer or relative
  farmer_feedback text,
  delivery_point  text,                              -- future: milk point, locker or home
  address         text,                              -- future
  gps_location    text,                              -- future: "lat,long"
  entered_by      text references users(user_id),
  week_start      date generated always as (week_monday(eat_date(delivered_at))) stored,
  is_voided       boolean not null default false
);

-- Exactly which goods changed hands on that trip (+ handed over, − brought back)
create table delivery_lines (
  delivery_id text not null references deliveries(delivery_id),
  good_id     text not null references goods(good_id),
  quantity    int  not null check (quantity <> 0),
  primary key (delivery_id, good_id)
);

create table money_out (
  money_out_id   text primary key default 'OUT-' || lpad(nextval('seq_money_out')::text, 3, '0'),
  paid_at        timestamptz not null,
  category_id    text not null references categories(category_id),
  amount         numeric(12,2) not null check (amount > 0),
  currency       text not null default 'KES',        -- future
  mpesa_code     text unique check (mpesa_code is null or is_mpesa_code(mpesa_code)),
  payment_method text not null default 'mpesa',      -- future: bank or card later
  party_name     text,                               -- who we paid
  party_phone    text,
  rider_id       text references riders(rider_id),   -- rider incentives
  order_id       text references orders(order_id),   -- refunds
  notes          text,
  entered_by     text references users(user_id),
  week_start     date generated always as (week_monday(eat_date(paid_at))) stored,
  is_voided      boolean not null default false
);

create table stock_log (
  log_id       text primary key default 'STK-' || lpad(nextval('seq_stock')::text, 3, '0'),
  entry_date   date not null,
  good_id      text not null references goods(good_id),
  entry_type   text not null check (entry_type in ('purchase', 'adjustment')),
  quantity     int  not null check (quantity <> 0),  -- purchase: +; adjustment: + or −
  reason       text,                                 -- required for adjustments
  expiry_date  date,
  bought_by    text references users(user_id),
  money_out_id text references money_out(money_out_id),  -- the payment for this purchase
  entered_by   text references users(user_id),
  is_voided    boolean not null default false,
  check (entry_type <> 'purchase' or quantity > 0),
  check (entry_type <> 'adjustment' or nullif(trim(reason), '') is not null)
);

-- ================================================================ MONEY AND BUDGET
-- Money in that is not a farmer payment (start-up capital, top-ups, ...).
-- Farmer payments live on the order.
create table money_in (
  money_in_id    text primary key default 'IN-' || lpad(nextval('seq_money_in')::text, 3, '0'),
  paid_at        timestamptz not null,
  category_id    text not null references categories(category_id),
  amount         numeric(12,2) not null check (amount > 0),
  currency       text not null default 'KES',        -- future
  mpesa_code     text unique check (mpesa_code is null or is_mpesa_code(mpesa_code)),
  payment_method text not null default 'mpesa',      -- future
  party_name     text,                               -- who paid us
  party_phone    text,
  notes          text,
  entered_by     text references users(user_id),
  week_start     date generated always as (week_monday(eat_date(paid_at))) stored,
  is_voided      boolean not null default false
);

create table budget_changes (
  change_id   text primary key default 'BCH-' || lpad(nextval('seq_budget_change')::text, 2, '0'),
  week_start  date not null check (extract(isodow from week_start) = 1),  -- a Monday
  category_id text not null references categories(category_id),
  amount      numeric(12,2) not null,                -- plan for that week instead
  currency    text not null default 'KES',           -- future
  reason      text not null,                         -- e.g. Kisii visit
  entered_by  text references users(user_id),
  unique (week_start, category_id)                   -- one change per week + category
);

-- ================================================================ ADMIN
create table change_log (
  change_log_id text primary key default 'LOG-' || lpad(nextval('seq_change_log')::text, 4, '0'),
  changed_at    timestamptz not null default now(),
  user_id       text references users(user_id),
  action        text not null check (action in ('create', 'edit', 'void', 'restore', 'status')),
  table_name    text not null,
  record_id     text not null,
  column_name   text,
  old_value     text,
  new_value     text,
  reason        text
);

-- ================================================================ INDEXES
create index on orders (order_date);
create index on orders (farmer_id);
create index on orders (rider_id);
create index on orders using gin (mpesa_codes);
create index on order_lines (good_id);
create index on deliveries (order_id);
create index on delivery_lines (good_id);
create index on good_prices (good_id, effective_from desc);
create index on stock_log (good_id);
create index on farmers (phone);
create index on change_log (table_name, record_id);