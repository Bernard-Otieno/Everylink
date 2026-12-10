-- =====================================================================
-- Everylink · Step 5b: Admin can edit everything
-- Opens the two places where even an admin was blocked:
--   1. a price that already applies (allowed for admin, with a reason;
--      past orders keep the price they were sold at)
--   2. "entered by" on a record (admin can correct who entered it)
-- =====================================================================

create or replace function good_prices_rules() returns trigger
language plpgsql as $$
begin
  if is_system() then return new; end if;
  if tg_op = 'INSERT' and new.effective_from < today_eat() and not is_admin() then
    raise exception 'A new price can apply from today or later, not from %.', new.effective_from;
  end if;
  if tg_op = 'UPDATE' and old.effective_from <= today_eat() then
    if not is_admin() then
      raise exception 'This price already applies, so it cannot change. Add a new price from today instead.';
    elsif change_reason() is null then
      raise exception 'This price already applies. Give a reason to correct it (orders already saved keep their price).';
    end if;
  end if;
  return new;
end $$;

create or replace function stamp_entered_by() returns trigger
language plpgsql as $$
begin
  if tg_op = 'INSERT' then
    new.entered_by := coalesce(my_user_id(), new.entered_by);
  elsif new.entered_by is distinct from old.entered_by and not (is_system() or is_admin()) then
    raise exception 'Only an admin can change who entered a record.';
  end if;
  return new;
end $$;