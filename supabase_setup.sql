-- ============================================================
-- 包飯店 · 過年預購訂單系統 — Supabase 建表
-- 專案：dtlwettqrimzkdlapuam（與庫存 app、製程 app 共用，沿用同一批帳號）
-- 用法：Supabase 後台 → SQL Editor → 貼上 → Run
-- 可重複執行，不會弄壞既有資料
-- ============================================================

-- ---------- 商品 ----------
create table if not exists order_products (
  id          uuid primary key default gen_random_uuid(),
  sort        int         not null default 0,
  cat         text        not null default '',
  name        text        not null unique,
  descr       text        not null default '',
  price       numeric     not null default 0,
  stock_limit int,                                -- null = 不限量
  sold        int         not null default 0,     -- 已售出（含待付款的訂單）
  active      boolean     not null default true,
  created_at  timestamptz not null default now()
);

-- ---------- 設定（匯款帳號、自取地點、取貨日期…） ----------
create table if not exists order_settings (
  key   text primary key,
  value jsonb not null
);

-- ---------- 訂單 ----------
create sequence if not exists order_no_seq start 1;

create table if not exists order_orders (
  id          uuid primary key default gen_random_uuid(),
  order_no    text        not null unique,
  cust_name   text        not null,
  phone       text        not null,
  method      text        not null,               -- 自取 / 外送 / 黑貓宅配 / 7-11店到店
  address     text        not null default '',
  pickup_date date,
  items       jsonb       not null,               -- [{id,name,price,qty}]
  subtotal    numeric     not null,
  shipping    numeric     not null default 0,
  total       numeric     not null,
  pay_last5   text        not null default '',
  status      text        not null default '待付款', -- 待付款/已回報/已付款/已出貨/已取消
  note        text        not null default '',
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create index if not exists order_orders_created_idx on order_orders (created_at desc);
create index if not exists order_orders_phone_idx   on order_orders (phone);

-- ---------- 權限 ----------
alter table order_products enable row level security;
alter table order_settings enable row level security;
alter table order_orders   enable row level security;

-- 商品：訪客只能看上架中的；登入者（老闆）全權管理
drop policy if exists "訪客可看上架商品" on order_products;
create policy "訪客可看上架商品" on order_products
  for select to anon using (active);
drop policy if exists "登入者可管理商品" on order_products;
create policy "登入者可管理商品" on order_products
  for all to authenticated using (true) with check (true);

-- 設定：訪客可讀（要顯示匯款帳號、取貨日期）；登入者可改
drop policy if exists "訪客可讀設定" on order_settings;
create policy "訪客可讀設定" on order_settings
  for select to anon using (true);
drop policy if exists "登入者可管理設定" on order_settings;
create policy "登入者可管理設定" on order_settings
  for all to authenticated using (true) with check (true);

-- 訂單：訪客完全看不到（保護客人個資），下單走 place_order()；登入者全權管理
drop policy if exists "登入者可管理訂單" on order_orders;
create policy "登入者可管理訂單" on order_orders
  for all to authenticated using (true) with check (true);

-- ---------- 下單（訪客呼叫；在同一交易內檢查限量、鎖庫存、算金額） ----------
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

    select * into prod from order_products
      where id = (it ->> 'id')::uuid and active
      for update;
    if not found then
      raise exception '有商品已下架，請重新整理頁面再試一次';
    end if;
    if prod.stock_limit is not null and prod.sold + v_qty > prod.stock_limit then
      raise exception '「%」只剩 % 份，不夠您訂購的 % 份，請調整數量',
        prod.name, greatest(prod.stock_limit - prod.sold, 0), v_qty;
    end if;

    update order_products set sold = sold + v_qty where id = prod.id;
    v_subtotal := v_subtotal + prod.price * v_qty;
    v_items := v_items || jsonb_build_object(
      'id', prod.id, 'name', prod.name, 'price', prod.price, 'qty', v_qty);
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

-- ---------- 回報匯款後五碼（訪客呼叫；須單號＋電話相符） ----------
create or replace function report_last5(p_order_no text, p_phone text, p_last5 text)
returns boolean
language plpgsql security definer set search_path = public
as $$
declare v_ok boolean := false;
begin
  if p_last5 !~ '^[0-9]{5}$' then
    raise exception '後五碼須為 5 位數字';
  end if;
  update order_orders
    set pay_last5 = p_last5,
        status = case when status = '待付款' then '已回報' else status end,
        updated_at = now()
    where order_no = trim(p_order_no) and phone = trim(p_phone)
      and status <> '已取消';
  v_ok := found;
  return v_ok;
end;
$$;

-- ---------- 用電話查自己的訂單（訪客呼叫；只回該電話的訂單） ----------
create or replace function my_orders(p_phone text)
returns jsonb
language plpgsql security definer set search_path = public
as $$
declare v jsonb;
begin
  if coalesce(trim(p_phone), '') = '' then return '[]'::jsonb; end if;
  select coalesce(jsonb_agg(o order by o.created_at desc), '[]'::jsonb) into v
  from (
    select order_no, status, method, pickup_date, items,
           subtotal, shipping, total, pay_last5, created_at
    from order_orders
    where phone = trim(p_phone)
    order by created_at desc
    limit 20
  ) o;
  return v;
end;
$$;

grant execute on function place_order(text,text,text,text,date,jsonb,text) to anon, authenticated;
grant execute on function report_last5(text,text,text) to anon, authenticated;
grant execute on function my_orders(text) to anon, authenticated;

-- ---------- 取消訂單時自動把限量加回去（後台改狀態觸發） ----------
create or replace function order_restock()
returns trigger
language plpgsql security definer set search_path = public
as $$
declare it jsonb;
begin
  if old.status <> '已取消' and new.status = '已取消' then
    for it in select * from jsonb_array_elements(new.items) loop
      update order_products
        set sold = greatest(sold - (it ->> 'qty')::int, 0)
        where id = (it ->> 'id')::uuid;
    end loop;
  elsif old.status = '已取消' and new.status <> '已取消' then
    for it in select * from jsonb_array_elements(new.items) loop
      update order_products
        set sold = sold + (it ->> 'qty')::int
        where id = (it ->> 'id')::uuid;
    end loop;
  end if;
  new.updated_at := now();
  return new;
end;
$$;

drop trigger if exists order_restock_tg on order_orders;
create trigger order_restock_tg
  before update on order_orders
  for each row execute function order_restock();

-- ---------- 預設設定（已存在就跳過） ----------
insert into order_settings (key, value) values
  ('open',            'true'),
  ('bank_info',       '{"bank":"（請到後台「設定」填銀行名稱）","account":"（請到後台填帳號）","holder":""}'),
  ('pickup_address',  '"（請到後台「設定」填自取地點與時間）"'),
  ('pickup_dates',    '["2027-02-01","2027-02-02","2027-02-03","2027-02-04"]'),
  ('shipping_fee',    '230'),
  ('free_threshold',  '3000'),
  ('notice',          '"下單後請完成匯款並回報帳號後五碼，店家對帳完成後訂單才算成立。"')
on conflict (key) do nothing;

-- ---------- 匯入第一批商品（已存在的品名會跳過） ----------
insert into order_products (sort, cat, name, descr, price, stock_limit) values
  (1, '🍲 年節燉湯',   '金華火腿干貝燉雞湯',     '✨ 群組限定優惠價', 1500, 50),
  (2, '🍲 年節燉湯',   '百菇黑蒜燉黑羽土雞湯',   '✨ 群組限定優惠價', 1400, 50),
  (3, '🍱 祭拜必備',   '包飯店三牲拜拜組',       '黑羽土雞全雞、富貴魚、鹹豬肉（省去備料麻煩，誠意滿分！）', 1300, null),
  (4, '🔥 圍爐熱銷',   '豪華百福聚佛跳牆',       '✨ 群組限定優惠價', 1300, 100),
  (5, '🥢 經典手路菜', '御釀膠香滷豬腳',         '', 430, null),
  (6, '🥢 經典手路菜', '五更腸旺',               '', 290, null),
  (7, '🥢 經典手路菜', '金湯羊肉爐',             '', 690, null)
on conflict (name) do nothing;
