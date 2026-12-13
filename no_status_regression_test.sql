-- Test for no_status_regression.sql. Changes nothing: the block always ends with
-- an error on purpose, so the whole run is rolled back and the "error" text shown
-- by the SQL editor is the test result.
-- Uses order 2611 #180 (id 2051), whose slowest bag (WW4) is still "purchased".
-- Before the fix, step b gives "purchased" (the bug). After it, every line is OK.
do $$
declare s text; res text := ''; v_bag bigint;
begin
    select id into v_bag from bags where order_id = 2051 and status = 'at_dubai' limit 1;

    update orders set status = 'in_transit' where id = 2051;                 -- forward
    select status into s from orders where id = 2051;
    res := res || 'a forward to in_transit: ' || s;

    update bags set tracking_no = tracking_no where id = v_bag;              -- what a SHEIN email does
    select status into s from orders where id = 2051;
    res := res || ' | b after bag touch (want in_transit): ' || s;

    update orders set status = 'at_dubai' where id = 2051;                   -- job / SQL going back
    select status into s from orders where id = 2051;
    res := res || ' | c automatic backward (want in_transit): ' || s;

    perform set_config('request.jwt.claims',
                       '{"sub":"0f19ea56-1e63-41be-b119-cf257d1827bf"}', true);
    update orders set status = 'at_dubai' where id = 2051;                   -- staff in admin
    select status into s from orders where id = 2051;
    res := res || ' | d staff backward (want at_dubai): ' || s;
    perform set_config('request.jwt.claims', '', true);

    update bags set status = 'at_erbil' where order_id = 2051;               -- bags still pull forward
    select status into s from orders where id = 2051;
    res := res || ' | e all bags at_erbil (want at_erbil): ' || s;

    perform set_config('orderspo.allow_backward', 'on', true);
    update orders set status = 'purchased' where id = 2051;                  -- SQL with the override
    select status into s from orders where id = 2051;
    res := res || ' | f override backward (want purchased): ' || s;
    perform set_config('orderspo.allow_backward', '', true);

    raise exception 'TEST (rolled back) %', res;
end $$;
