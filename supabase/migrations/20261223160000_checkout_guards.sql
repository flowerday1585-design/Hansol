-- The existing order RPC remains the authority for readiness, ownership, price and stock.
create table hansol_private.checkout_keys(
 customer_id uuid not null references auth.users(id) on delete cascade,
 attempt uuid not null, order_id uuid not null unique,
 created_at timestamptz not null default now(),primary key(customer_id,attempt));
alter table hansol_private.checkout_keys enable row level security;
revoke all on hansol_private.checkout_keys from public,anon,authenticated;
create function public.hansol_checkout_once(p_attempt uuid,p_id uuid,p_lines jsonb,p_recipient text,p_phone text,p_address text,p_customs text)
returns uuid language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); key_id uuid; prior public.hansol_orders; normalized jsonb;
begin
 if u is null or p_id is null or p_attempt is null or jsonb_typeof(p_lines) is distinct from 'array' then raise exception 'INVALID_ORDER'; end if;
 if jsonb_array_length(p_lines) not between 1 and 50 then raise exception 'INVALID_ORDER'; end if;
 insert into hansol_private.checkout_keys(customer_id,attempt,order_id) values(u,p_attempt,p_id)
 on conflict(customer_id,attempt) do nothing returning order_id into key_id;
 if found then
   if exists(select 1 from public.hansol_orders where id=p_id) then raise exception 'ORDER_KEY_CONFLICT';end if;
   return public.hansol_submit_order(p_id,p_lines,p_recipient,p_phone,p_address,p_customs);
 end if;
 select order_id into strict key_id from hansol_private.checkout_keys where customer_id=u and attempt=p_attempt;
 select * into prior from public.hansol_orders where customer_id=u and id=key_id;
 if not found then raise exception 'ORDER_CLOSED';end if;
 select jsonb_agg(jsonb_build_array(x->>'id',x->>'qty',x->>'price') order by x->>'id') into normalized from jsonb_array_elements(p_lines) x;
 if normalized is distinct from (select jsonb_agg(jsonb_build_array(x->>'id',x->>'qty',x->>'price') order by x->>'id') from jsonb_array_elements(prior.lines) x)
 or (prior.recipient,prior.phone,prior.address,prior.customs) is distinct from (trim(p_recipient),trim(p_phone),trim(p_address),coalesce(p_customs,'')) then
   raise exception 'ORDER_KEY_CONFLICT';
 end if;
 if prior.status in ('refunded','canceled') then raise exception 'ORDER_CLOSED'; end if;
 return key_id;
end $$;
revoke all on function public.hansol_checkout_once(uuid,uuid,jsonb,text,text,text,text) from public,anon,authenticated;
-- No checkout grants while the store is paused.
create function hansol_private.service_completion_guard() returns trigger language plpgsql security definer set search_path='' as $$
declare o public.hansol_orders;
begin
 if new.state<>'완료' or old.state='완료' or new.kind not in ('취소','환불','반품') then return new;end if;
 if public.hansol_is_catalog_admin() is distinct from true then raise insufficient_privilege; end if;
 perform 1 from public.hansol_catalog where id=1 for update;
 select * into strict o from public.hansol_orders where id=new.order_id and customer_id=new.customer_id for update;
 if o.status='received' and new.kind='취소' then
   if jsonb_array_length(o.lines)<>1 or o.lines->0->>'id' is distinct from new.product then raise exception 'PARTIAL_CANCEL_REVIEW';end if;
   perform public.hansol_order_action(o.id,'received','canceled',p_confirmed=>true);
 elsif o.status not in ('canceled','refunded') then
   raise exception 'REFUND_FIRST';
 end if;
 return new;
end $$;
revoke all on function hansol_private.service_completion_guard() from public,anon,authenticated;
create trigger service_completion_guard before update of state on hansol_private.member_service
 for each row execute function hansol_private.service_completion_guard();
create table hansol_private.refund_restock(order_id uuid primary key references public.hansol_orders(id),restored_at timestamptz not null default now());
alter table hansol_private.refund_restock enable row level security;
revoke all on hansol_private.refund_restock from public,anon,authenticated;
create function hansol_private.restock_full_refund() returns trigger language plpgsql security definer set search_path='' as $$
declare items_copy jsonb; l jsonb; idx int; qty integer;
begin
 if new.status<>'refunded' or old.status<>'refund_processing' or new.refund_amount is null
 or new.refund_amount is distinct from new.subtotal+new.shipping_fee-new.discount_amount
 or new.tracking is not null or exists(select 1 from public.hansol_order_status_history where order_id=new.id and status in ('shipped','delivered')) then return new;end if;
 insert into hansol_private.refund_restock(order_id) values(new.id) on conflict do nothing;
 if not found then return new;end if;
 select items into strict items_copy from public.hansol_catalog where id=1 for update;
 for l in select value from jsonb_array_elements(new.lines) loop
  select (ordinality-1)::int into strict idx from jsonb_array_elements(items_copy) with ordinality where value->>'id'=l->>'id' and jsonb_typeof(value->'stock')='number';
  qty:=(l->>'qty')::int;
  if qty is null or qty<1 then raise exception 'INVALID_QUANTITY';end if;
  items_copy:=jsonb_set(items_copy,array[idx::text,'stock'],to_jsonb((items_copy->idx->>'stock')::int+qty));
 end loop;
 update public.hansol_catalog set items=items_copy,revision=revision+1 where id=1;
 return new;
end $$;
revoke all on function hansol_private.restock_full_refund() from public,anon,authenticated;
create trigger restock_full_refund after update of status on public.hansol_orders for each row execute function hansol_private.restock_full_refund();
