-- ============================================================
-- 包飯店 · 訂單系統 更新 v2（2026-12-09）
-- 1. 商品加「份量 spec」「可選辣味 has_spicy」欄位
-- 2. 匯入滷味菜單全品項（經典醇滷／獨門煙燻／乾鍋麻香）
-- 3. place_order 支援口味（原味／辣味）
-- 4. 新增 cancel_my_order：客人未付款前可自助取消
-- 可重複執行
-- ============================================================

alter table order_products add column if not exists spec text not null default '';
alter table order_products add column if not exists has_spicy boolean not null default false;

insert into order_products (sort, cat, name, descr, price, stock_limit, spec, has_spicy) values
  (11, '🥘 經典醇滷', '滷米血',     '🔥 人氣TOP',   80,  null, '2片',  true),
  (12, '🥘 經典醇滷', '滷豆乾',     '🔥 人氣TOP',   100, null, '250g', true),
  (13, '🥘 經典醇滷', '滷豬腱肉',   '',             240, null, '200g', true),
  (14, '🥘 經典醇滷', '滷豬筋肉',   '👨‍🍳 主廚推薦', 240, null, '200g', true),
  (15, '🥘 經典醇滷', '滷豆皮',     '',             110, null, '200g', true),
  (16, '🥘 經典醇滷', '滷百頁豆腐', '',             110, null, '250g', true),
  (17, '🥘 經典醇滷', '滷鵪鶉蛋',   '',             150, null, '200g', false),
  (18, '🥘 經典醇滷', '滷牛腱心',   '',             260, null, '180g', false),
  (19, '🥘 經典醇滷', '滷牛肚',     '',             250, null, '180g', false),
  (20, '🥘 經典醇滷', '滷牛筋',     '',             360, null, '300g', false),
  (21, '🍖 獨門煙燻', '煙燻雞心',   '',             160, null, '150g', true),
  (22, '🍖 獨門煙燻', '煙燻雞胗',   '',             150, null, '150g', true),
  (23, '🍖 獨門煙燻', '煙燻鴨翅',   '🏆 銷售冠軍',  180, null, '5支',  true),
  (24, '🍖 獨門煙燻', '煙燻雞爪',   '🔥 人氣TOP',   140, null, '300g', true),
  (25, '🍖 獨門煙燻', '煙燻豬耳朵', '🔥 人氣TOP',   150, null, '200g', true),
  (26, '🍖 獨門煙燻', '煙燻二節翅', '',             150, null, '230g', true),
  (27, '🍖 獨門煙燻', '煙燻鴨腱頭', '',             150, null, '150g', false),
  (28, '🍖 獨門煙燻', '煙燻鴨舌',   '',             150, null, '10支', false),
  (31, '🌶 乾鍋麻香', '乾鍋鴨翅',   '',             190, null, '5支',  false),
  (32, '🌶 乾鍋麻香', '乾鍋雞爪',   '',             150, null, '300g', false),
  (33, '🌶 乾鍋麻香', '乾鍋米血',   '👨‍🍳 主廚推薦', 130, null, '250g', false),
  (34, '🌶 乾鍋麻香', '乾鍋肥腸',   '',             180, null, '150g', false)
on conflict (name) do nothing;

-- place_order 支援口味：items 可帶 flavor（原味／辣味），品名自動加註
create or replace function place_order(
  p_name text, p_phone text, p_method text, p_address text,
  p_pickup_date date, p_items jsonb, p_note text default ''
) returns jsonb
language plpgsql security definer set search_path = public
as $$
declare
  v_open      boolean;
  v_fee       numeric;
  v_free      numeric;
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

  select coalesce((value #>> '{}')::numeric, 230)  into v_fee  from order_settings where key = 'shipping_fee';
  v_fee := coalesce(v_fee, 230);
  select coalesce((value #>> '{}')::numeric, 3000) into v_free from order_settings where key = 'free_threshold';
  v_free := coalesce(v_free, 3000);

  if p_method = '外送' then
    if v_subtotal < v_free then
      raise exception '外送需滿 $%（限高雄地區），目前金額不足，請改選其他取貨方式', v_free;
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

-- 客人自助取消：只有「待付款」「已回報」能取消；限量會由 trigger 自動加回
create or replace function cancel_my_order(p_order_no text, p_phone text)
returns boolean
language plpgsql security definer set search_path = public
as $$
declare v_ok boolean := false;
begin
  update order_orders
    set status = '已取消', updated_at = now()
    where order_no = trim(p_order_no) and phone = trim(p_phone)
      and status in ('待付款', '已回報');
  v_ok := found;
  return v_ok;
end;
$$;

grant execute on function place_order(text,text,text,text,date,jsonb,text) to anon, authenticated;
grant execute on function cancel_my_order(text,text) to anon, authenticated;
