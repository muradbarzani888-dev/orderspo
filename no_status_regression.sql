-- Order status is forward-only for every automatic writer (2026-12-13)
--
-- What happened (code 180, cycle 2611, and 836 other orders since August):
-- trigger bags_sync -> sync_order_from_bags set the ORDER to its slowest bag on
-- ANY bag update. A SHEIN email that only logs a tracking number on one bag was
-- enough: the order dropped back to the stage of its slowest bag.
--   * 180: nightly job puts it at_dubai, the next SHEIN email (bag WW8, 27 Nov and
--     5 Dec) drops it to purchased because bag WW4 never got its "delivered" email.
--     Each bounce restarted the 7-day Dubai clock, so it never left Dubai.
--   * elsewhere: dubai-7day-advance moves the order to in_transit, its bags stay
--     at_dubai, the next email pulls the order back to at_dubai (943 times).
-- The guard of 2026-12-04 only protected orders at_erbil or later.
--
-- Rule from now on:
--   * bag changes, SHEIN emails, nightly jobs and plain SQL can only move an
--     order FORWARD (received -> purchased -> at_dubai -> in_transit -> at_erbil
--     -> out_for_delivery -> delivered). A backward write is silently ignored.
--   * a logged-in staff member changing the order itself in the admin page can
--     still move it back (deliberate correction of a mistake).
--   * in the SQL editor a deliberate backward fix needs, in the same run:
--       set local orderspo.allow_backward = 'on';
--
-- Run the whole file once in the Supabase SQL editor (it is one transaction).

-- 1) Guard on orders (same trigger as before: orders_0_no_bag_regression,
--    BEFORE UPDATE OF status, runs first because of the "0").
create or replace function public.orders_no_bag_regression() returns trigger
language plpgsql as $$
declare
  rank constant text[] := array['received','purchased','at_dubai','in_transit',
                                'at_erbil','out_for_delivery','delivered'];
begin
  if new.status is distinct from old.status
     and array_position(rank, new.status::text) < array_position(rank, old.status::text)
     and coalesce(current_setting('orderspo.allow_backward', true), '') <> 'on'
     and (pg_trigger_depth() > 1        -- caused by a bag change / another trigger
          or auth.uid() is null)        -- nightly job, SHEIN email RPC, SQL editor
  then
    new.status    := old.status;
    new.status_at := old.status_at;
  end if;
  return new;
end $$;

-- 2) The bag -> order sync only ever raises the order (the source of the bounce).
create or replace function public.sync_order_from_bags(p_order bigint) returns void
language plpgsql security definer set search_path to 'public' as $function$
declare
  rank constant order_status[] := array['received','purchased','at_dubai','in_transit',
                                        'at_erbil','out_for_delivery','delivered']::order_status[];
  slowest order_status;
begin
  select b.status into slowest
    from bags b where b.order_id = p_order
   order by array_position(rank, b.status) limit 1;
  if slowest is null then return; end if;

  update orders
     set status = slowest
   where id = p_order
     and status not in ('out_for_delivery','delivered','cancelled')
     and array_position(rank, slowest) > array_position(rank, status);   -- forward only
end $function$;

-- 3) Repair. Open orders that an automatic write pulled back go to the highest
--    stage they had reached (Dubai or on the road only), and an order whose first
--    arrival in Dubai is more than 7 days old goes on the road, as the Dubai rule
--    would have done without the bounces. Orders last moved back by a staff
--    member are left alone. No rows are deleted.
with r(a) as (select array['received','purchased','at_dubai','in_transit',
                           'at_erbil','out_for_delivery','delivered']),
ev as (
  select e.order_id, e.id, e.status::text st, e.staff_id, e.occurred_at,
         array_position(r.a, e.status::text) rk,
         lag(array_position(r.a, e.status::text)) over (partition by e.order_id order by e.id) prk
    from order_events e join orders o on o.id = e.order_id, r
   where o.status not in ('delivered','cancelled')),
agg as (
  select order_id,
         max(rk) as top,
         min(occurred_at) filter (where st = 'at_dubai') as dubai1,
         count(*) filter (where rk < prk and staff_id is null) as auto_drops,
         (array_agg(staff_id order by id desc) filter (where rk < prk))[1] as last_drop_staff
    from ev group by order_id),
fix as (
  select o.id,
         case when greatest(array_position(r.a, o.status::text), least(g.top, 4)) = 3
                   and g.dubai1 < now() - interval '7 days' then 4
              else greatest(array_position(r.a, o.status::text), least(g.top, 4)) end as want
    from orders o join agg g on g.order_id = o.id, r
   where o.status in ('received','purchased','at_dubai')
     and g.auto_drops > 0 and g.last_drop_staff is null)
update orders o
   set status = ((r.a)[f.want])::order_status
  from fix f, r
 where o.id = f.id
   and f.want > array_position(r.a, o.status::text)
returning o.cycle_code, o.seq, o.status;
