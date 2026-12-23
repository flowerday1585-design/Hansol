-- Additive only. Roll back storefront to 76ffab5 first; keep private records.
create table hansol_private.member_basket(
 customer_id uuid references auth.users(id) on delete cascade, product_id bigint, qty int not null check(qty between 1 and 999999), primary key(customer_id,product_id));
create table hansol_private.member_service(
 id uuid primary key default gen_random_uuid(), customer_id uuid not null references auth.users(id) on delete cascade,
 order_id uuid not null references public.hansol_orders(id), product text not null,
 kind text not null check(kind in ('취소','교환','반품','환불','후기')),
 message text not null check(length(message) between 1 and 1500),
 rating int check(rating between 1 and 5), state text not null default '접수',
 reply text not null default '' check(length(reply)<=1500), revision int not null default 1,
 created_at timestamptz not null default now(), updated_at timestamptz not null default now());
create unique index member_open_case on hansol_private.member_service(order_id,product) where kind<>'후기' and state in ('접수','처리 중');
create unique index member_one_review on hansol_private.member_service(order_id,product) where kind='후기';
create index member_service_owner on hansol_private.member_service(customer_id,created_at desc);
alter table hansol_private.member_basket enable row level security;
alter table hansol_private.member_service enable row level security;
revoke all on hansol_private.member_basket,hansol_private.member_service from public,anon,authenticated;
insert into hansol_private.member_basket select customer_id,product_id,quantity from hansol_private.cart_holds where expires_at>now();
create function public.hansol_member_basket(p_lines jsonb default null) returns jsonb
language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); l jsonb; snapshot jsonb;
begin
 if u is null then raise exception 'LOGIN_REQUIRED'; end if;
 if p_lines is null then snapshot:=public.hansol_cart_snapshot();
 elsif p_lines='[]' then
  perform 1 from public.hansol_catalog where id=1 for update;
  perform public.hansol_cart_clear();
  delete from hansol_private.member_basket where customer_id=u;
  snapshot:=public.hansol_cart_snapshot();
 else
  snapshot:=public.hansol_cart_change(p_lines);
  for l in select value from jsonb_array_elements(p_lines) loop
   if (l->>'qty')::int=0 then delete from hansol_private.member_basket where customer_id=u and product_id=(l->>'id')::bigint;
   else insert into hansol_private.member_basket values(u,(l->>'id')::bigint,(l->>'qty')::int)
    on conflict(customer_id,product_id) do update set qty=excluded.qty;
   end if;
  end loop;
 end if;
 return (select coalesce(jsonb_agg(s.value||jsonb_build_object('saved',coalesce(b.qty,0))),'[]') from jsonb_array_elements(snapshot) s left join hansol_private.member_basket b on b.customer_id=u and b.product_id=(s.value->>'id')::bigint);
end $$;
create function hansol_private.consume_member_basket() returns trigger language plpgsql security definer set search_path='' as $$
declare l jsonb;
begin
 for l in select value from jsonb_array_elements(new.lines) loop
 delete from hansol_private.member_basket where customer_id=new.customer_id and product_id=(l->>'id')::bigint and qty<=(l->>'qty')::int;
 update hansol_private.member_basket set qty=qty-(l->>'qty')::int where customer_id=new.customer_id and product_id=(l->>'id')::bigint;
 end loop;
 return new;
end $$;
revoke all on function hansol_private.consume_member_basket() from public,anon,authenticated;
create trigger consume_member_basket after insert on public.hansol_orders for each row execute function hansol_private.consume_member_basket();
create function public.hansol_member_service(p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare u uuid:=auth.uid(); a text:=p_data->>'action'; k text:=p_data->>'kind'; o public.hansol_orders; m text:=btrim(p_data->>'message'); r hansol_private.member_service; adm boolean:=public.hansol_is_catalog_admin();
begin
 if u is null then raise exception 'LOGIN_REQUIRED'; end if;
 if a='list' then
 return (select coalesce(jsonb_agg(to_jsonb(x)-'customer_id' order by x.created_at desc),'[]') from hansol_private.member_service x where case when p_data->>'admin'='true' then adm else x.customer_id=u end);
 elsif a='new' then
 select * into strict o from public.hansol_orders where id=(p_data->>'order')::uuid and customer_id=u for update;
 if not exists(select 1 from jsonb_array_elements(o.lines) l where l->>'id'=p_data->>'product') or
 not(case when k='후기' then o.status='delivered' and p_data->>'rating' is not null
 when k='취소' then o.status in ('received','paid','preparing')
 when k in ('교환','반품') then o.status in ('shipped','delivered')
 when k='환불' then o.status in ('paid','preparing','shipped','delivered') else false end)
 then raise exception 'INVALID_REQUEST'; end if;
 insert into hansol_private.member_service(customer_id,order_id,product,kind,message,rating,state)
 values(u,o.id,p_data->>'product',k,m,case when k='후기' then (p_data->>'rating')::int end,case when k='후기' then '작성 완료' else '접수' end);
 else
 select * into strict r from hansol_private.member_service where id=(p_data->>'id')::uuid and revision=(p_data->>'revision')::int and (customer_id=u or adm) for update;
 if a='respond' and adm and r.kind<>'후기' and r.state in ('접수','처리 중') and p_data->>'state' in ('처리 중','완료','반려') and length(m)>0 then
 update hansol_private.member_service set reply=m,state=p_data->>'state',revision=revision+1,updated_at=now() where id=r.id;
 elsif r.customer_id=u and r.kind='후기' and a='edit' and p_data->>'rating' is not null then
 update hansol_private.member_service set message=m,rating=(p_data->>'rating')::int,revision=revision+1,updated_at=now() where id=r.id;
 elsif r.customer_id=u and r.kind='후기' and a='remove' then
 delete from hansol_private.member_service where id=r.id;
 else raise exception 'INVALID_REQUEST'; end if;
 end if;
 return 'true'::jsonb;
end $$;
revoke all on function public.hansol_member_basket(jsonb),public.hansol_member_service(jsonb) from public,anon;
grant execute on function public.hansol_member_basket(jsonb),public.hansol_member_service(jsonb) to authenticated;
create function public.hansol_member_orders(p_offset integer) returns jsonb language sql stable security definer set search_path='' as $$
 select coalesce(jsonb_agg(to_jsonb(t) order by t.created_at desc,t.id),'[]') from (
 select o.id,o.lines,o.subtotal,o.status,o.carrier,o.tracking,o.created_at,o.shipping_fee,o.discount_amount,o.carrier_website,o.recipient,o.phone,o.address,o.refund_amount,o.refund_processed_at,o.reviewed_at,to_jsonb(o)->>'payment_method' payment_method
 from public.hansol_orders o where o.customer_id=auth.uid() order by o.created_at desc,o.id limit 50 offset greatest(0,p_offset)) t;
$$;
revoke all on function public.hansol_member_orders(integer) from public,anon;
grant execute on function public.hansol_member_orders(integer) to authenticated;
