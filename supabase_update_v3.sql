-- ============================================================
-- 包飯店 · 訂單系統 更新 v3（2026-12-16）
-- 1. 年節燉湯 → 主廚燉湯；金湯羊肉爐 → 金湯藥燉羊肉爐
-- 2. 商品說明只保留三牲拜拜組
-- 3. 新設定：最後結單日 1/13、外送門檻 2500、自取時間、
--    取貨期間 1/20~1/31、排除 1/23+1/24
-- 4. place_order：外送改用外送門檻；過結單日擋單
-- 可重複執行
-- ============================================================

update order_products set cat = '🍲 主廚燉湯' where cat = '🍲 年節燉湯';
update order_products set descr = '' where name <> '包飯店三牲拜拜組' and descr <> '';
update order_products set name = '金湯藥燉羊肉爐' where name = '金湯羊肉爐';

insert into order_settings (key, value) values
  ('order_deadline',     '"2027-01-13"'),
  ('delivery_threshold', '2500'),
  ('pickup_address',     '"高雄市仁武區鳳仁路270-3號"'),
  ('pickup_hours',       '"平日上午10:00~17:00"'),
  ('pickup_start',       '"2027-01-20"'),
  ('pickup_excluded',    '["2027-01-23","2027-01-24"]')
on conflict (key) do update set value = excluded.value;

create or replace function place_order(
  p_name text, p_phone text, p_method text, p_address text,
  p_pickup_date date, p_items jsonb, p_note text default ''
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_open      boolean;
  v_deadline  date;
  v_fee       numeric;
  v_free      numeric;
  v_deliv     numeric;
  v_subtotal  numeric := 0;
  v_shipping  numeric := 0;
  v_items     jsonb   := '[]'::jsonb;
  v_no        text;
  v_qty       int;
  v_flavor    text;
  it          jsonb;
  prod        record;
begin
  select coalesce((value #>> '{}')::boolean, true) into v_open from order_settings where key = 'open';
  if coalesce(v_open, true) = false then
    raise exception '目前暫停接單，請聯絡店家';
  end if;
  select (value #>> '{}')::date into v_deadline from order_settings where key = 'order_deadline';
  if v_deadline is not null and current_date > v_deadline then
    raise exception '已超過最後結單日，暫停接單，感謝支持';
  end if;

  if coalesce(trim(p_name), '') = '' or coalesce(trim(p_phone), '') = '' then
    raise exception '請填寫訂購人姓名與電話';
  end if;
  if p_items is null or jsonb_array_length(p_items) = 0 then
    raise exception '請先選購商品';
  end if;

  for it in select * from jsonb_array_elements(p_items) loop
    v_qty := coalesce((it ->> 'qty')::int, 0);
    if v_qty < 1 then continue; end if;
    v_flavor := coalesce(it ->> 'flavor', '');
    if v_flavor not in ('', '原味', '辣味') then
      raise exception '口味不正確';
    end if;

    select * into prod from order_products
      where id = (it ->> 'id')::uuid and active
      for update;
    if not found then
      raise exception '有商品已下架，請重新整理頁面再試一次';
    end if;
    if v_flavor <> '' and not prod.has_spicy then v_flavor := ''; end if;
    if prod.stock_limit is not null and prod.sold + v_qty > prod.stock_limit then
      raise exception '「%」只剩 % 份，不夠您訂購的 % 份，請調整數量',
        prod.name, greatest(prod.stock_limit - prod.sold, 0), v_qty;
    end if;

    update order_products set sold = sold + v_qty where id = prod.id;
    v_subtotal := v_subtotal + prod.price * v_qty;
    v_items := v_items || jsonb_build_object(
      'id', prod.id,
      'name', prod.name || case when v_flavor <> '' then '（' || v_flavor || '）' else '' end,
      'price', prod.price, 'qty', v_qty, 'flavor', v_flavor);
  end loop;

  if jsonb_array_length(v_items) = 0 then
    raise exception '請先選購商品';
  end if;

  select coalesce((value #>> '{}')::numeric, 230)  into v_fee   from order_settings where key = 'shipping_fee';
  v_fee := coalesce(v_fee, 230);
  select coalesce((value #>> '{}')::numeric, 3000) into v_free  from order_settings where key = 'free_threshold';
  v_free := coalesce(v_free, 3000);
  select coalesce((value #>> '{}')::numeric, 2500) into v_deliv from order_settings where key = 'delivery_threshold';
  v_deliv := coalesce(v_deliv, 2500);

  if p_method = '外送' then
    if v_subtotal < v_deliv then
      raise exception '外送需滿 $%（限高雄地區），目前金額不足，請改選其他取貨方式', v_deliv;
    end if;
  elsif p_method in ('黑貓宅配', '7-11店到店') then
    if v_subtotal < v_free then v_shipping := v_fee; end if;
  elsif p_method <> '自取' then
    raise exception '取貨方式不正確';
  end if;

  v_no := lpad(nextval('order_no_seq')::text, 3, '0');

  insert into order_orders
    (order_no, cust_name, phone, method, address, pickup_date,
     items, subtotal, shipping, total, note)
  values
    (v_no, trim(p_name), trim(p_phone), p_method, coalesce(p_address, ''), p_pickup_date,
     v_items, v_subtotal, v_shipping, v_subtotal + v_shipping, coalesce(p_note, ''));

  return jsonb_build_object(
    'order_no', v_no, 'subtotal', v_subtotal,
    'shipping', v_shipping, 'total', v_subtotal + v_shipping);
end;
$$;

grant execute on function place_order(text,text,text,text,date,jsonb,text) to anon, authenticated;
