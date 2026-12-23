-- =====================================================================
-- 記帳網頁 schema v1
-- 用法：Supabase 後台 → SQL Editor → 貼上全文 → Run（在全新專案執行一次）
-- 對應需求文件第 5 節；與文件不同或補充之處以【補充】標註
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. 幣別參考表（所有人共用、唯讀）
--    minor_unit：金額存「最小單位整數」時的小數位數
--    【補充】台幣實務上不用角／分，設為 0，即台幣以「元」為單位存整數
-- ---------------------------------------------------------------------
create table public.currencies (
  code       text primary key check (code ~ '^[A-Z]{3}$'),
  name_zh    text not null,
  minor_unit smallint not null check (minor_unit between 0 and 4),
  sort_order int not null default 0
);

insert into public.currencies (code, name_zh, minor_unit, sort_order) values
  ('TWD', '新台幣', 0, 0),
  ('JPY', '日圓',   0, 1),
  ('USD', '美元',   2, 2),
  ('KRW', '韓元',   0, 3),
  ('EUR', '歐元',   2, 4),
  ('THB', '泰銖',   2, 5);


-- ---------------------------------------------------------------------
-- 1. 設定
-- ---------------------------------------------------------------------
create table public.settings (
  user_id       uuid primary key default auth.uid() references auth.users (id) on delete cascade,
  base_currency text not null default 'TWD' references public.currencies (code),
  updated_at    timestamptz not null default now()
);

-- 【補充】各外幣預設匯率拆成獨立表（一幣別一列），比塞在 settings 好查詢與擴充
-- rate：每 1 單位原幣兌主幣別（例：JPY → 0.21）
create table public.default_rates (
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  currency   text not null references public.currencies (code),
  rate       numeric(14, 6) not null check (rate > 0),
  updated_at timestamptz not null default now(),
  primary key (user_id, currency)
);


-- ---------------------------------------------------------------------
-- 2. 帳戶
--    有交易的帳戶無法刪除（由 transactions 的外鍵擋下，錯誤碼 23503）
-- ---------------------------------------------------------------------
create table public.accounts (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name            text not null check (length(trim(name)) > 0),
  type            text not null check (type in ('cash', 'bank', 'e_wallet', 'credit_card', 'other')),
  currency        text not null default 'TWD' references public.currencies (code),
  initial_balance bigint not null default 0,
  statement_day   smallint check (statement_day is null or statement_day between 1 and 31), -- 信用卡結帳日（小月取月底）
  is_active       boolean not null default true,
  sort_order      int not null default 0,
  created_at      timestamptz not null default now(),
  constraint accounts_statement_day_credit_card check (statement_day is null or type = 'credit_card'),
  unique (id, user_id)            -- 供交易表做「同一使用者」的複合外鍵
);


-- ---------------------------------------------------------------------
-- 3. 分類（沒有交易使用才能刪除：有交易時由 transactions 的外鍵擋下，錯誤碼 23503；只能停用）
-- ---------------------------------------------------------------------
create table public.categories (
  id         uuid primary key default gen_random_uuid(),
  user_id    uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name       text not null check (length(trim(name)) > 0),
  kind       text not null check (kind in ('income', 'expense')),
  is_active  boolean not null default true,
  sort_order int not null default 0,
  icon       text check (icon is null or icon ~ '^[A-Za-z0-9_]{1,40}$'),  -- 圖示代號（前端 icons.js 的 key）；null＝依名稱對應
  color      text constraint categories_color_format check (color is null or color ~ '^#[0-9A-Fa-f]{6}$'),  -- 大分類顏色；null＝依名稱／順序自動配色（20261117）
  unique (user_id, kind, name),
  unique (id, user_id, kind)      -- 讓交易的分類必須與交易類型同為收入或支出
);


-- ---------------------------------------------------------------------
-- 4. 標籤
-- ---------------------------------------------------------------------
create table public.tags (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references auth.users (id) on delete cascade,
  name    text not null check (length(trim(name)) > 0),
  unique (id, user_id)
);
-- 同一使用者下名稱不重複（不分大小寫、忽略前後空白）
create unique index tags_user_name_uniq on public.tags (user_id, lower(trim(name)));


-- ---------------------------------------------------------------------
-- 5. 交易
-- ---------------------------------------------------------------------
create table public.transactions (
  id                uuid primary key default gen_random_uuid(),
  user_id           uuid not null default auth.uid() references auth.users (id) on delete cascade,
  date              date not null,
  type              text not null check (type in ('income', 'expense', 'transfer')),
  account_id        uuid not null,           -- 收入／支出：所屬帳戶；轉帳：轉出帳戶
  to_account_id     uuid,                    -- 僅轉帳
  category_id       uuid,                    -- 轉帳為 null
  amount            bigint check (amount > 0),           -- 外幣刷卡回壓前為 null
  estimated_amount  bigint check (estimated_amount >= 0),-- 外幣刷卡預估主幣別金額
  to_amount         bigint check (to_amount > 0),        -- 僅轉帳；同幣別可省略，自動等於 amount
  original_amount   bigint check (original_amount > 0),  -- 僅外幣刷卡
  original_currency text references public.currencies (code),
  fee               bigint check (fee >= 0),             -- 僅外幣刷卡回壓時
  note              text not null default '',
  line_note         text not null default '',  -- 拆帳各行自己的備註；一般交易為空（20261118）
  settled_at        timestamptz,             -- 【補充】回壓時間，用來找「最近一次回壓」的匯率
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),

  -- 推導欄位（由資料庫自動計算，前端唯讀）
  -- 【補充】文件說「不另存」；改用 generated column，仍是推導值、不會不同步，查詢與加總更簡單
  category_kind  text    generated always as (case when type <> 'transfer' then type end) stored,
  is_pending     boolean generated always as (original_amount is not null and amount is null) stored,
  counted_amount bigint  generated always as (
                   case when amount is not null then amount + coalesce(fee, 0) else estimated_amount end
                 ) stored,               -- 計入金額：已回壓＝實際支出；待回壓＝預估（可能 null）

  unique (id, user_id),

  -- 複合外鍵：只能參照「自己的」帳戶／分類（RLS 擋不到外鍵檢查，所以用這招）
  foreign key (account_id, user_id)    references public.accounts (id, user_id),
  foreign key (to_account_id, user_id) references public.accounts (id, user_id),
  foreign key (category_id, user_id, category_kind) references public.categories (id, user_id, kind),

  -- 轉帳：有轉入帳戶與兩個金額、沒有分類、不能同帳戶、不能是外幣刷卡
  constraint transfer_shape check (
    type <> 'transfer' or (
      to_account_id is not null and to_account_id <> account_id
      and category_id is null and amount is not null and to_amount is not null
      and original_amount is null and fee is null and estimated_amount is null
    )
  ),
  -- 收入／支出：必須有分類、沒有轉入
  constraint income_expense_shape check (
    type = 'transfer' or (category_id is not null and to_account_id is null and to_amount is null)
  ),
  -- amount 為 null 時 original_amount 必須有值
  constraint amount_or_original check (amount is not null or original_amount is not null),
  -- 原幣金額與幣別成對
  constraint original_pair check ((original_amount is null) = (original_currency is null)),
  -- 外幣刷卡只用於支出
  constraint original_expense_only check (original_amount is null or type = 'expense'),
  -- 預估值只屬於外幣刷卡
  constraint estimated_only_foreign check (estimated_amount is null or original_amount is not null),
  -- 手續費只在外幣刷卡回壓後
  constraint fee_only_settled check (fee is null or (original_amount is not null and amount is not null))
);


-- ---------------------------------------------------------------------
-- 6. 交易 × 標籤
-- ---------------------------------------------------------------------
create table public.transaction_tags (
  transaction_id uuid not null,
  tag_id         uuid not null,
  user_id        uuid not null default auth.uid(),
  primary key (transaction_id, tag_id),
  foreign key (transaction_id, user_id) references public.transactions (id, user_id) on delete cascade,
  foreign key (tag_id, user_id)         references public.tags (id, user_id) on delete cascade
);


-- ---------------------------------------------------------------------
-- 6.1 固定收支規則（需求文件 3.10）
-- ---------------------------------------------------------------------
create table public.recurring_rules (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,

  -- 範本（與交易相同）
  type            text not null check (type in ('income', 'expense')),
  account_id      uuid not null,
  category_id     uuid not null,
  category_kind   text generated always as (type) stored,
  amount          bigint not null check (amount > 0),
  note            text not null default '',

  -- 週期
  --   daily   每 interval 天
  --   weekly  每 interval 週，星期幾由 weekdays 指定（1=星期一 … 7=星期日；平日＝{1,2,3,4,5}）
  --   monthly 每 interval 個月的 month_day 日（大於當月天數時為月底）
  --   yearly  每 interval 年的 month_of_year 月 month_day 日（2/29 遇平年為 2/28）
  --   間隔以 start_date 為起點計算
  freq            text not null check (freq in ('daily', 'weekly', 'monthly', 'yearly')),
  interval        int not null default 1 check (interval between 1 and 999),
  weekdays        smallint[],
  month_day       smallint check (month_day between 1 and 31),
  month_of_year   smallint check (month_of_year between 1 and 12),
  weekend_adjust  text not null default 'none' check (weekend_adjust in ('none', 'before', 'after')),

  -- 起訖
  start_date      date not null,
  end_date        date,                     -- 到這天為止（含）
  max_count       int check (max_count > 0),-- 重複 N 次

  -- 產生進度（由資料庫維護，前端唯讀）
  next_date       date,                     -- 下一期的原定日期
  last_date       date,                     -- 最近一次產生的原定日期
  generated_count int not null default 0,

  created_at      timestamptz not null default now(),
  updated_at      timestamptz not null default now(),

  unique (id, user_id),
  foreign key (account_id, user_id) references public.accounts (id, user_id),
  foreign key (category_id, user_id, category_kind) references public.categories (id, user_id, kind),

  constraint rule_weekly_shape check (
    (freq = 'weekly') = (weekdays is not null)
    and (weekdays is null or (cardinality(weekdays) between 1 and 7 and weekdays <@ '{1,2,3,4,5,6,7}'::smallint[]))
  ),
  constraint rule_monthly_shape check ((freq in ('monthly', 'yearly')) = (month_day is not null)),
  constraint rule_yearly_shape  check ((freq = 'yearly') = (month_of_year is not null)),
  constraint rule_adjust_scope  check (weekend_adjust = 'none' or freq in ('monthly', 'yearly')),
  constraint rule_one_end       check (end_date is null or max_count is null),
  constraint rule_end_after     check (end_date is null or end_date >= start_date)
);

create table public.recurring_rule_tags (
  rule_id uuid not null,
  tag_id  uuid not null,
  user_id uuid not null default auth.uid(),
  primary key (rule_id, tag_id),
  foreign key (rule_id, user_id) references public.recurring_rules (id, user_id) on delete cascade,
  foreign key (tag_id, user_id)  references public.tags (id, user_id) on delete cascade
);

create index recurring_rules_next_idx     on public.recurring_rules (next_date) where next_date is not null;
create index recurring_rules_account_idx  on public.recurring_rules (user_id, account_id);
create index recurring_rules_category_idx on public.recurring_rules (user_id, category_id);
create index recurring_rule_tags_tag_idx  on public.recurring_rule_tags (tag_id);


-- ---------------------------------------------------------------------
-- 6.2 交易表：記住由哪條規則、哪一期產生
--    刪除規則時只把 recurring_rule_id 設為 null，交易保留
-- ---------------------------------------------------------------------
alter table public.transactions add column recurring_rule_id uuid;
alter table public.transactions add column occurrence_date   date;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'transactions_recurring_rule_fk') then
    alter table public.transactions
      add constraint transactions_recurring_rule_fk
      foreign key (recurring_rule_id, user_id) references public.recurring_rules (id, user_id)
      on delete set null (recurring_rule_id);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'transactions_recurring_occurrence_uniq') then
    alter table public.transactions
      add constraint transactions_recurring_occurrence_uniq unique (recurring_rule_id, occurrence_date);
  end if;
end;
$$;



-- ---------------------------------------------------------------------
-- 7. 索引
-- ---------------------------------------------------------------------
create index transactions_user_date_idx    on public.transactions (user_id, date desc, created_at desc);
create index transactions_user_created_idx on public.transactions (user_id, created_at desc);
create index transactions_account_idx      on public.transactions (user_id, account_id);
create index transactions_to_account_idx   on public.transactions (user_id, to_account_id) where to_account_id is not null;
create index transactions_category_idx     on public.transactions (user_id, category_id);
create index transactions_pending_idx      on public.transactions (user_id, original_currency) where is_pending;
create index transactions_settled_idx      on public.transactions (user_id, original_currency, settled_at desc) where original_amount is not null and amount is not null;
create index transaction_tags_tag_idx      on public.transaction_tags (tag_id);


-- =====================================================================
-- 8. 函式與觸發器
-- =====================================================================

-- 8.1 預估主幣別金額
--   1) 該幣別最近一次回壓的實際匯率 × 原幣金額
--   2) 沒有回壓紀錄 → 設定頁的預設匯率
--   3) 都沒有 → null（不計入）
--   前端在表單即時顯示「約 $630（預估）」也呼叫這支：rpc('estimate_amount', {...})
create function public.estimate_amount(p_currency text, p_original_amount bigint)
returns bigint
language plpgsql stable
set search_path = ''
as $$
declare
  v_paid     bigint;
  v_original bigint;
  v_rate     numeric;
  v_base     text;
  v_om       int;
  v_bm       int;
begin
  if p_currency is null or p_original_amount is null then
    return null;
  end if;

  select t.amount + coalesce(t.fee, 0), t.original_amount
    into v_paid, v_original
    from public.transactions t
   where t.user_id = auth.uid()
     and t.original_currency = p_currency
     and t.original_amount is not null
     and t.amount is not null
   order by t.settled_at desc nulls last, t.updated_at desc
   limit 1;

  if found then
    -- 同一幣別對，最小單位互相抵銷，直接比例換算
    return round(v_paid::numeric * p_original_amount / v_original);
  end if;

  select r.rate into v_rate
    from public.default_rates r
   where r.user_id = auth.uid() and r.currency = p_currency;

  if v_rate is null then
    return null;
  end if;

  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD')
    into v_base;
  select c.minor_unit into v_om from public.currencies c where c.code = p_currency;
  select c.minor_unit into v_bm from public.currencies c where c.code = v_base;

  return round(v_rate * p_original_amount / power(10, v_om) * power(10, v_bm));
end;
$$;


-- 8.2 交易寫入前：補值與跨表檢查
create function public.transactions_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_from_cur text;
  v_to_cur   text;
begin
  new.updated_at := now();

  select a.currency into v_from_cur from public.accounts a where a.id = new.account_id;

  -- 轉帳：同幣別時 to_amount 自動等於 amount，且不可不同
  if new.type = 'transfer' then
    select a.currency into v_to_cur from public.accounts a where a.id = new.to_account_id;
    if v_from_cur = v_to_cur then
      if new.to_amount is null then
        new.to_amount := new.amount;
      elsif new.to_amount <> new.amount then
        raise exception '同幣別轉帳的轉出與轉入金額必須相同' using errcode = 'check_violation';
      end if;
    end if;
  end if;

  -- 外幣刷卡：原幣不可與帳戶幣別相同
  if new.original_currency is not null and new.original_currency = v_from_cur then
    raise exception '外幣消費的幣別不可與帳戶幣別相同' using errcode = 'check_violation';
  end if;

  -- 回壓時間：由待回壓變成已回壓的那一刻記下
  if new.original_amount is not null and new.amount is not null then
    if tg_op = 'INSERT' or old.amount is null then
      new.settled_at := now();
    end if;
  else
    new.settled_at := null;
  end if;

  -- 預估值：新增時，或待回壓期間改了原幣金額／幣別時，重新計算
  if new.original_amount is not null and new.amount is null then
    if tg_op = 'INSERT'
       or new.original_amount is distinct from old.original_amount
       or new.original_currency is distinct from old.original_currency then
      new.estimated_amount := public.estimate_amount(new.original_currency, new.original_amount);
    end if;
  end if;

  return new;
end;
$$;

create trigger transactions_before_write
before insert or update on public.transactions
for each row execute function public.transactions_before_write();


-- 8.3 帳戶已有交易時不可改幣別（否則歷史金額單位全錯）
create function public.accounts_before_update()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.currency is distinct from old.currency and exists (
       select 1 from public.transactions t
        where t.account_id = old.id or t.to_account_id = old.id
     ) then
    raise exception '帳戶已有交易，不可更改幣別' using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

create trigger accounts_before_update
before update on public.accounts
for each row execute function public.accounts_before_update();


-- 8.4 取得或建立標籤（記帳時邊打邊建）
create function public.get_or_create_tag(p_name text)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_id   uuid;
  v_name text := trim(p_name);
begin
  if v_name is null or v_name = '' then
    raise exception '標籤名稱不可空白' using errcode = 'check_violation';
  end if;

  select t.id into v_id from public.tags t
   where t.user_id = auth.uid() and lower(trim(t.name)) = lower(v_name);

  if v_id is null then
    insert into public.tags (name) values (v_name)
    on conflict (user_id, lower(trim(name))) do nothing
    returning id into v_id;
    if v_id is null then  -- 同時有人建了同名標籤
      select t.id into v_id from public.tags t
       where t.user_id = auth.uid() and lower(trim(t.name)) = lower(v_name);
    end if;
  end if;

  return v_id;
end;
$$;


-- 8.5 儲存交易＋標籤（同一個資料庫交易，全部成功或全部失敗）
--   標籤只移除這次被拿掉的，沒變動的不動（搭配 8.6 的自動刪除，避免標籤被刪掉重建）。
--   前端：開啟表單時 crypto.randomUUID() 產生 id 一起送出。
--   這樣「儲存失敗、手動再按一次」時，若第一次其實已寫入，只會覆蓋同一筆，不會重複新增。
--   p_txn 欄位：id, date, type, account_id, to_account_id, category_id,
--              amount, to_amount, original_amount, original_currency, fee, note
create function public.save_transaction(p_txn jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_id      uuid := coalesce((p_txn ->> 'id')::uuid, gen_random_uuid());
  v_tag     text;
  v_tag_ids uuid[] := '{}';
begin
  insert into public.transactions as t (
    id, date, type, account_id, to_account_id, category_id,
    amount, to_amount, original_amount, original_currency, fee, note
  ) values (
    v_id,
    (p_txn ->> 'date')::date,
    p_txn ->> 'type',
    (p_txn ->> 'account_id')::uuid,
    (p_txn ->> 'to_account_id')::uuid,
    (p_txn ->> 'category_id')::uuid,
    (p_txn ->> 'amount')::bigint,
    (p_txn ->> 'to_amount')::bigint,
    (p_txn ->> 'original_amount')::bigint,
    p_txn ->> 'original_currency',
    (p_txn ->> 'fee')::bigint,
    coalesce(p_txn ->> 'note', '')
  )
  on conflict (id) do update set
    date              = excluded.date,
    type              = excluded.type,
    account_id        = excluded.account_id,
    to_account_id     = excluded.to_account_id,
    category_id       = excluded.category_id,
    amount            = excluded.amount,
    to_amount         = excluded.to_amount,
    original_amount   = excluded.original_amount,
    original_currency = excluded.original_currency,
    fee               = excluded.fee,
    note              = excluded.note
  where t.user_id = auth.uid();

  if not found then
    raise exception '找不到這筆交易' using errcode = 'no_data_found';
  end if;

  foreach v_tag in array coalesce(p_tag_names, '{}') loop
    if trim(v_tag) <> '' then
      v_tag_ids := v_tag_ids || public.get_or_create_tag(v_tag);
    end if;
  end loop;

  delete from public.transaction_tags
   where transaction_id = v_id
     and not (tag_id = any (v_tag_ids));

  insert into public.transaction_tags (transaction_id, tag_id)
  select v_id, x from unnest(v_tag_ids) as x
  on conflict do nothing;

  return v_id;
end;
$$;


-- 8.6 標籤不再被任何交易使用時自動刪除
--   只有「曾被使用、最後一筆關聯被移除」的標籤才會刪除；尚未被使用的標籤不受影響。
--   觸發時機：刪除交易（關聯連帶刪除）、編輯交易拿掉標籤。以呼叫者身分執行，受 RLS 限制。
create function public.transaction_tags_after_delete()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  delete from public.tags tg
   where tg.id = old.tag_id
     and not exists (select 1 from public.transaction_tags tt where tt.tag_id = old.tag_id)
     and not exists (select 1 from public.recurring_rule_tags rt where rt.tag_id = old.tag_id);  -- 規則用到也算（見 13）
  return null;
end;
$$;

create trigger transaction_tags_after_delete
after delete on public.transaction_tags
for each row execute function public.transaction_tags_after_delete();


-- 8.7 篩選（清單、合計、分類加總共用同一套條件）
--   參數為 null 或空陣列 = 不篩選
--   p_account_id：左上角帳戶選單；轉帳的轉出或轉入任一邊符合即列出
--   p_category_ids：不套用在轉帳上（轉帳沒有分類；要不要列出轉帳由 p_types 決定）
--   p_tag_ids：含任一標籤即符合
--   p_keyword：只比對備註，不分大小寫，部分符合
--   清單用法：rpc('filter_transactions', {...}, { count: 'exact' })
--             .order('date', {ascending:false}).order('created_at', {ascending:false})
--             .range(0, 49)
create function public.filter_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns setof public.transactions
language sql stable
set search_path = ''
as $$
  select t.*
    from public.transactions t
   where t.user_id = auth.uid()
     and (p_from is null or t.date >= p_from)
     and (p_to   is null or t.date <= p_to)
     and (p_account_id is null or t.account_id = p_account_id or t.to_account_id = p_account_id)
     and (coalesce(cardinality(p_types), 0) = 0        or t.type = any (p_types))
     and (coalesce(cardinality(p_category_ids), 0) = 0 or t.type = 'transfer' or t.category_id = any (p_category_ids))
     and (coalesce(cardinality(p_tag_ids), 0) = 0 or exists (
            select 1 from public.transaction_tags tt
             where tt.transaction_id = t.id and tt.tag_id = any (p_tag_ids)))
     and (not coalesce(p_pending_only, false) or t.is_pending)
     and (coalesce(p_keyword, '') = '' or t.note ilike
            '%' || replace(replace(replace(p_keyword, '\', '\\'), '%', '\%'), '_', '\_') || '%')
$$;


-- 8.8 收支合計（不受分頁影響）
--   幣別範圍：選了單一帳戶 → 該帳戶幣別；選「全部帳戶」→ 只算主幣別帳戶（外幣錢包不併入）
--   轉帳一律不計
--   estimated_count：含幾筆預估（畫面顯示「含 N 筆預估」）
--   excluded_count ：幾筆待回壓但沒有預估值、未計入
create function public.summarize_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  income          bigint,
  expense         bigint,
  net             bigint,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  ),
  f as (
    select t.type, t.counted_amount, t.is_pending, t.estimated_amount
      from public.filter_transactions(p_from, p_to, p_account_id, p_types, p_category_ids,
                                      p_tag_ids, p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      join scope sc on sc.currency = a.currency
     where t.type <> 'transfer'
  ),
  s as (
    select coalesce(sum(counted_amount) filter (where type = 'income'), 0)::bigint  as income,
           coalesce(sum(counted_amount) filter (where type = 'expense'), 0)::bigint as expense,
           (count(*) filter (where is_pending and estimated_amount is not null))::int as estimated_count,
           (count(*) filter (where is_pending and estimated_amount is null))::int     as excluded_count
      from f
  )
  select sc.currency, s.income, s.expense, s.income - s.expense, s.estimated_count, s.excluded_count
    from scope sc cross join s
$$;


-- 8.9 依分類加總（預設支出）
create function public.summarize_by_category(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  category_id     uuid,
  total           bigint,
  txn_count       int,
  estimated_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select t.category_id,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(*)::int,
         (count(*) filter (where t.is_pending and t.estimated_amount is not null))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
   group by t.category_id
   order by 2 desc
$$;


-- 8.10 手機精簡清單：日期在最近兩天內，或最近兩天內新增（今天＋昨天，依台北時間）
create function public.recent_transactions(p_tz text default 'Asia/Taipei')
returns setof public.transactions
language sql stable
set search_path = ''
as $$
  select t.*
    from public.transactions t
   where t.user_id = auth.uid()
     and (   t.date >= (now() at time zone p_tz)::date - 1
          or t.created_at >= (((now() at time zone p_tz)::date - 1)::timestamp at time zone p_tz))
$$;


-- =====================================================================
-- 9. 帳戶餘額 view（帳戶選單用）
--   balance：待回壓以預估值計入；無預估值者略過
--   pending_count：「另有 N 筆外幣待回壓」
--   pending_unestimated_count：其中幾筆沒有預估值、未計入餘額
--   security_invoker：查詢時套用呼叫者的 RLS
-- =====================================================================
create view public.account_balances
with (security_invoker = true) as
select a.id,
       a.user_id,
       a.name,
       a.type,
       a.currency,
       a.is_active,
       a.sort_order,
       a.initial_balance,
       a.initial_balance + coalesce(o.delta, 0) + coalesce(i.delta, 0) as balance,
       coalesce(o.pending_count, 0)             as pending_count,
       coalesce(o.pending_unestimated_count, 0) as pending_unestimated_count,
       coalesce(o.txn_count, 0) + coalesce(i.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr where rr.account_id = a.id) as rule_count,
       a.statement_day
  from public.accounts a
  left join lateral (
    select sum(case t.type
                 when 'income'   then  t.counted_amount
                 when 'expense'  then -t.counted_amount
                 when 'transfer' then -t.amount
               end)::bigint as delta,
           (count(*) filter (where t.is_pending))::int as pending_count,
           (count(*) filter (where t.is_pending and t.estimated_amount is null))::int as pending_unestimated_count,
           count(*)::int as txn_count
      from public.transactions t
     where t.account_id = a.id
  ) o on true
  left join lateral (
    select sum(t.to_amount)::bigint as delta,
           count(*)::int as txn_count
      from public.transactions t
     where t.to_account_id = a.id
  ) i on true;

create view public.category_usage
with (security_invoker = true) as
select c.id,
       c.user_id,
       c.name,
       c.kind,
       c.is_active,
       c.sort_order,
       coalesce(u.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr where rr.category_id = c.id) as rule_count,
       c.icon
  from public.categories c
  left join lateral (
    select count(*)::int as txn_count
      from public.transactions t
     where t.category_id = c.id
  ) u on true;



-- =====================================================================
-- 10. 新使用者預設資料（設定列＋預設分類）
--   第一次 Google 登入建立帳號時自動執行。可重複執行，不會產生重複資料。
--   若你在執行這份 SQL 之前就已經登入過，手動補跑一次：
--     select public.seed_user_defaults(id) from auth.users;
-- =====================================================================
create function public.seed_user_defaults(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.settings (user_id) values (p_user_id)
  on conflict (user_id) do nothing;

  insert into public.categories (user_id, name, kind, sort_order)
  select p_user_id, x.name, x.kind, x.ord
    from (values
      ('餐飲', 'expense', 1), ('交通', 'expense', 2), ('購物', 'expense', 3),
      ('居住', 'expense', 4), ('娛樂', 'expense', 5), ('醫療', 'expense', 6),
      ('學習', 'expense', 7), ('捐贈', 'expense', 8), ('投資', 'expense', 9),
      ('送禮', 'expense', 10), ('其他', 'expense', 99),
      ('薪水', 'income', 1), ('回饋', 'income', 2), ('投資', 'income', 3),
      ('其他', 'income', 99)
    ) as x (name, kind, ord)
  on conflict (user_id, kind, name) do nothing;
end;
$$;

create function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform public.seed_user_defaults(new.id);
  return new;
end;
$$;

create trigger on_auth_user_created
after insert on auth.users
for each row execute function public.handle_new_user();


-- =====================================================================
-- 11. RLS：只能讀寫 user_id = auth.uid() 的資料
-- =====================================================================
alter table public.currencies       enable row level security;
alter table public.settings         enable row level security;
alter table public.default_rates    enable row level security;
alter table public.accounts         enable row level security;
alter table public.categories       enable row level security;
alter table public.tags             enable row level security;
alter table public.transactions     enable row level security;
alter table public.transaction_tags enable row level security;

create policy currencies_read on public.currencies
  for select to authenticated using (true);

create policy own_settings on public.settings
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy own_default_rates on public.default_rates
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy own_accounts on public.accounts
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

-- 分類：可讀、新增、修改、刪除（有交易使用的刪除會被外鍵擋下）
create policy own_categories_select on public.categories
  for select to authenticated using (user_id = (select auth.uid()));
create policy own_categories_insert on public.categories
  for insert to authenticated with check (user_id = (select auth.uid()));
create policy own_categories_update on public.categories
  for update to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
create policy own_categories_delete on public.categories
  for delete to authenticated using (user_id = (select auth.uid()));

create policy own_tags on public.tags
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy own_transactions on public.transactions
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));

create policy own_transaction_tags on public.transaction_tags
  for all to authenticated
  using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));


-- =====================================================================
-- 12. 權限：未登入（anon）什麼都碰不到；登入者只拿到需要的操作
-- =====================================================================
revoke all on all tables in schema public from anon, authenticated;

grant select                         on public.currencies       to authenticated;
grant select, insert, update         on public.settings         to authenticated;
grant select, insert, update, delete on public.default_rates    to authenticated;
grant select, insert, update, delete on public.accounts         to authenticated;
grant select, insert, update, delete on public.categories       to authenticated;
grant select, insert, update, delete on public.tags             to authenticated;
grant select, insert, update, delete on public.transactions     to authenticated;
grant select, insert, update, delete on public.transaction_tags to authenticated;
grant select                         on public.account_balances to authenticated;
grant select                         on public.category_usage   to authenticated;

revoke execute on all functions in schema public from public, anon, authenticated;

grant execute on function public.estimate_amount(text, bigint)                                       to authenticated;
grant execute on function public.get_or_create_tag(text)                                             to authenticated;
grant execute on function public.save_transaction(jsonb, text[])                                     to authenticated;
grant execute on function public.filter_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text)    to authenticated;
grant execute on function public.summarize_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text) to authenticated;
grant execute on function public.summarize_by_category(date, date, uuid, text, uuid[], uuid[], boolean, text)    to authenticated;
grant execute on function public.recent_transactions(text)                                           to authenticated;
-- 觸發器函式不需要 execute 權限；seed_user_defaults 為 security definer，刻意不開放給前端


-- =====================================================================
-- 13. 固定收支：日期計算、產生交易、儲存規則、排程（需求文件 3.10）
--   資料表見 6.1、6.2；對應 migrations/20261023_recurring_rules.sql
-- =====================================================================
-- ---------------------------------------------------------------------
-- 13.1 日期計算
-- ---------------------------------------------------------------------

-- 13.1.1 某年某月的第 d 日；超過當月天數時取月底
create or replace function public.clamp_month_day(p_year int, p_month int, p_day int)
returns date
language sql immutable
set search_path = ''
as $$
  select least(
    make_date(p_year, p_month, 1) + (p_day - 1),
    (make_date(p_year, p_month, 1) + interval '1 month' - interval '1 day')::date
  )
$$;

-- 13.1.2 遇週末調整（before：提前到星期五；after：延後到星期一）
create or replace function public.adjust_weekend(p_date date, p_mode text)
returns date
language sql immutable
set search_path = ''
as $$
  select case
    when p_date is null or p_mode is null or p_mode = 'none' then p_date
    when extract(isodow from p_date) = 6 then p_date + case when p_mode = 'before' then -1 else 2 end
    when extract(isodow from p_date) = 7 then p_date + case when p_mode = 'before' then -2 else 1 end
    else p_date
  end
$$;

-- 13.1.3 規則在 p_from（含）之後的第一個原定日期；找不到回傳 null
create or replace function public.rule_next_occurrence(r public.recurring_rules, p_from date)
returns date
language plpgsql immutable
set search_path = ''
as $$
declare
  v_from  date := greatest(p_from, r.start_date);
  v_d     date;
  v_k     int;
  v_wk0   date;
  v_i     int;
begin
  if v_from is null then
    return null;
  end if;

  if r.freq = 'daily' then
    v_k := ceil((v_from - r.start_date)::numeric / r.interval)::int;
    return r.start_date + v_k * r.interval;

  elsif r.freq = 'weekly' then
    v_wk0 := date_trunc('week', r.start_date)::date;            -- 起始週的星期一
    -- 從 v_from 所在週（或之後第一個符合間隔的週）開始找
    v_k := floor((date_trunc('week', v_from)::date - v_wk0) / 7.0)::int;
    v_k := v_k + ((r.interval - (v_k % r.interval)) % r.interval);
    for v_i in 0..2 loop
      for v_d in
        select (v_wk0 + (v_k + v_i * r.interval) * 7 + (wd - 1))::date
          from unnest(r.weekdays) as wd
         order by 1
      loop
        if v_d >= v_from then
          return v_d;
        end if;
      end loop;
    end loop;
    return null;

  elsif r.freq = 'monthly' then
    v_k := (extract(year from v_from)::int - extract(year from r.start_date)::int) * 12
         + (extract(month from v_from)::int - extract(month from r.start_date)::int);
    v_k := greatest(v_k, 0);
    v_k := v_k + ((r.interval - (v_k % r.interval)) % r.interval);
    for v_i in 0..2 loop
      v_d := (date_trunc('month', r.start_date) + make_interval(months => v_k + v_i * r.interval))::date;
      v_d := public.clamp_month_day(extract(year from v_d)::int, extract(month from v_d)::int, r.month_day);
      if v_d >= v_from then
        return v_d;
      end if;
    end loop;
    return null;

  else -- yearly
    v_k := greatest(extract(year from v_from)::int - extract(year from r.start_date)::int, 0);
    v_k := v_k + ((r.interval - (v_k % r.interval)) % r.interval);
    for v_i in 0..2 loop
      v_d := public.clamp_month_day(extract(year from r.start_date)::int + v_k + v_i * r.interval,
                                    r.month_of_year, r.month_day);
      if v_d >= v_from then
        return v_d;
      end if;
    end loop;
    return null;
  end if;
end;
$$;

-- 13.1.4 規則是否已結束（下一期超過結束日，或已達次數）
create or replace function public.rule_is_finished(r public.recurring_rules)
returns boolean
language sql immutable
set search_path = ''
as $$
  select r.next_date is null
      or (r.end_date is not null and r.next_date > r.end_date)
      or (r.max_count is not null and r.generated_count >= r.max_count)
$$;


-- ---------------------------------------------------------------------
-- 13.2 規則寫入前：維護產生進度
-- ---------------------------------------------------------------------
create or replace function public.recurring_rules_before_write()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_today date := (now() at time zone 'Asia/Taipei')::date;
begin
  new.updated_at := now();

  if tg_op = 'INSERT' then
    new.generated_count := 0;
    new.last_date := null;
    new.next_date := public.rule_next_occurrence(new, new.start_date);
    return new;
  end if;

  -- 進度欄位只能由產生函式改（它會設定這個旗標）
  if coalesce(current_setting('app.recurring_generating', true), '') <> 'on' then
    new.generated_count := old.generated_count;
    new.last_date       := old.last_date;
    new.next_date       := old.next_date;

    if new.start_date is distinct from old.start_date and old.generated_count > 0 then
      raise exception '已產生過交易的固定收支不可更改開始日' using errcode = 'check_violation';
    end if;

    -- 週期改了：從下一次開始生效
    if (new.freq, new.interval, new.weekdays, new.month_day, new.month_of_year, new.start_date)
       is distinct from
       (old.freq, old.interval, old.weekdays, old.month_day, old.month_of_year, old.start_date) then
      new.next_date := public.rule_next_occurrence(
        new,
        case when old.last_date is null then new.start_date
             else greatest(old.last_date + 1, v_today) end
      );
    end if;
  end if;

  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'recurring_rules_before_write'
       and tgrelid = 'public.recurring_rules'::regclass
  ) then
    create trigger recurring_rules_before_write
    before insert or update on public.recurring_rules
    for each row execute function public.recurring_rules_before_write();
  end if;
end;
$$;


-- ---------------------------------------------------------------------
-- 13.3 產生交易
-- ---------------------------------------------------------------------

-- 13.3.1 為某位使用者產生到 p_today 為止的交易（內部用，不開放給前端）
create or replace function public.generate_recurring_for(p_user_id uuid, p_today date default null)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date := coalesce(p_today, (now() at time zone 'Asia/Taipei')::date);
  r       public.recurring_rules;
  v_txn   uuid;
  v_n     int := 0;
  v_loop  int;
begin
  perform set_config('app.recurring_generating', 'on', true);

  for r in
    select * from public.recurring_rules
     where user_id = p_user_id
       and next_date is not null
       and next_date <= v_today + 3          -- 遇週末提前最多 2 天
     order by id
     for update
  loop
    v_loop := 0;
    while not public.rule_is_finished(r)
          and public.adjust_weekend(r.next_date, r.weekend_adjust) <= v_today
          and v_loop < 5000 loop
      v_loop := v_loop + 1;

      v_txn := gen_random_uuid();
      insert into public.transactions (
        id, user_id, date, type, account_id, category_id, amount, note,
        recurring_rule_id, occurrence_date
      ) values (
        v_txn, r.user_id, public.adjust_weekend(r.next_date, r.weekend_adjust), r.type,
        r.account_id, r.category_id, r.amount, r.note,
        r.id, r.next_date
      )
      on conflict (recurring_rule_id, occurrence_date) do nothing;

      if found then
        insert into public.transaction_tags (transaction_id, tag_id, user_id)
        select v_txn, rt.tag_id, r.user_id
          from public.recurring_rule_tags rt
         where rt.rule_id = r.id;
        v_n := v_n + 1;
      end if;

      r.generated_count := r.generated_count + 1;
      r.last_date       := r.next_date;
      r.next_date       := public.rule_next_occurrence(r, r.next_date + 1);
    end loop;

    if v_loop > 0 then
      update public.recurring_rules
         set generated_count = r.generated_count,
             last_date       = r.last_date,
             next_date       = r.next_date
       where id = r.id;
    end if;
  end loop;

  perform set_config('app.recurring_generating', '', true);
  return v_n;
end;
$$;

-- 13.3.2 排程用：所有使用者
create or replace function public.generate_recurring_all()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_user uuid;
  v_n    int := 0;
begin
  for v_user in
    select distinct user_id from public.recurring_rules where next_date is not null
  loop
    v_n := v_n + public.generate_recurring_for(v_user);
  end loop;
  return v_n;
end;
$$;

-- 13.3.3 前端用：只產生自己的
create or replace function public.generate_my_recurring()
returns int
language plpgsql
security definer
set search_path = ''
as $$
begin
  if auth.uid() is null then
    raise exception '尚未登入' using errcode = 'insufficient_privilege';
  end if;
  return public.generate_recurring_for(auth.uid());
end;
$$;


-- ---------------------------------------------------------------------
-- 13.4 儲存規則＋標籤，並立刻補產生到今天
--   前端：表單開啟時 crypto.randomUUID() 產生 id 一起送出（重按儲存不會重複建立）
--   p_rule 欄位：id, type, account_id, category_id, amount, note,
--               freq, interval, weekdays, month_day, month_of_year, weekend_adjust,
--               start_date, end_date, max_count
-- ---------------------------------------------------------------------
create or replace function public.save_recurring_rule(p_rule jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_id      uuid := coalesce((p_rule ->> 'id')::uuid, gen_random_uuid());
  v_tag     text;
  v_tag_ids uuid[] := '{}';
  v_wd      smallint[];
begin
  if jsonb_typeof(p_rule -> 'weekdays') = 'array' then
    select array_agg(distinct x::smallint order by x::smallint) into v_wd
      from jsonb_array_elements_text(p_rule -> 'weekdays') as x;
  end if;

  insert into public.recurring_rules as r (
    id, type, account_id, category_id, amount, note,
    freq, interval, weekdays, month_day, month_of_year, weekend_adjust,
    start_date, end_date, max_count
  ) values (
    v_id,
    p_rule ->> 'type',
    (p_rule ->> 'account_id')::uuid,
    (p_rule ->> 'category_id')::uuid,
    (p_rule ->> 'amount')::bigint,
    coalesce(p_rule ->> 'note', ''),
    p_rule ->> 'freq',
    coalesce((p_rule ->> 'interval')::int, 1),
    v_wd,
    (p_rule ->> 'month_day')::smallint,
    (p_rule ->> 'month_of_year')::smallint,
    coalesce(p_rule ->> 'weekend_adjust', 'none'),
    (p_rule ->> 'start_date')::date,
    (p_rule ->> 'end_date')::date,
    (p_rule ->> 'max_count')::int
  )
  on conflict (id) do update set
    type           = excluded.type,
    account_id     = excluded.account_id,
    category_id    = excluded.category_id,
    amount         = excluded.amount,
    note           = excluded.note,
    freq           = excluded.freq,
    interval       = excluded.interval,
    weekdays       = excluded.weekdays,
    month_day      = excluded.month_day,
    month_of_year  = excluded.month_of_year,
    weekend_adjust = excluded.weekend_adjust,
    start_date     = excluded.start_date,
    end_date       = excluded.end_date,
    max_count      = excluded.max_count
  where r.user_id = auth.uid();

  if not found then
    raise exception '找不到這筆固定收支' using errcode = 'no_data_found';
  end if;

  foreach v_tag in array coalesce(p_tag_names, '{}') loop
    if trim(v_tag) <> '' then
      v_tag_ids := v_tag_ids || public.get_or_create_tag(v_tag);
    end if;
  end loop;

  delete from public.recurring_rule_tags
   where rule_id = v_id
     and not (tag_id = any (v_tag_ids));

  insert into public.recurring_rule_tags (rule_id, tag_id)
  select v_id, x from unnest(v_tag_ids) as x
  on conflict do nothing;

  perform public.generate_my_recurring();

  return v_id;
end;
$$;


-- 規則的標籤刪除後，同樣檢查標籤是否還有人用（函式見 8.6）
do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'recurring_rule_tags_after_delete'
       and tgrelid = 'public.recurring_rule_tags'::regclass
  ) then
    create trigger recurring_rule_tags_after_delete
    after delete on public.recurring_rule_tags
    for each row execute function public.transaction_tags_after_delete();
  end if;
end;
$$;


-- ---------------------------------------------------------------------
-- 13.5 管理頁列表 view：下次產生日（調整後）、是否已結束
-- ---------------------------------------------------------------------
create or replace view public.recurring_rule_list
with (security_invoker = true) as
select r.*,
       public.rule_is_finished(r) as is_finished,
       case when public.rule_is_finished(r) then null
            else public.adjust_weekend(r.next_date, r.weekend_adjust) end as next_run_date,
       coalesce((select array_agg(rt.tag_id) from public.recurring_rule_tags rt where rt.rule_id = r.id), '{}') as tag_ids
  from public.recurring_rules r;


-- ---------------------------------------------------------------------
-- 13.6 RLS 與權限
-- ---------------------------------------------------------------------
alter table public.recurring_rules     enable row level security;
alter table public.recurring_rule_tags enable row level security;

do $$
begin
  if not exists (select 1 from pg_policies where policyname = 'own_recurring_rules') then
    create policy own_recurring_rules on public.recurring_rules
      for all to authenticated
      using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
  end if;
  if not exists (select 1 from pg_policies where policyname = 'own_recurring_rule_tags') then
    create policy own_recurring_rule_tags on public.recurring_rule_tags
      for all to authenticated
      using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
  end if;
end;
$$;

-- 新增與修改請走 save_recurring_rule（它以呼叫者身分寫入，所以需要 insert／update）；
-- 產生進度欄位由觸發器保護，直接寫入也改不動
-- Supabase 預設會把新表開給 anon，先全部收回再開需要的
revoke all on public.recurring_rules, public.recurring_rule_tags, public.recurring_rule_list from anon, authenticated;
grant select, insert, update, delete on public.recurring_rules     to authenticated;
grant select, insert, delete         on public.recurring_rule_tags to authenticated;
grant select                         on public.recurring_rule_list to authenticated;
grant select                         on public.account_balances    to authenticated;
grant select                         on public.category_usage      to authenticated;

revoke execute on function public.recurring_rules_before_write()      from public, anon, authenticated;
revoke execute on function public.generate_recurring_for(uuid, date)  from public, anon, authenticated;
revoke execute on function public.generate_recurring_all()            from public, anon, authenticated;
revoke execute on function public.clamp_month_day(int, int, int)                     from public, anon;
revoke execute on function public.adjust_weekend(date, text)                          from public, anon;
revoke execute on function public.rule_next_occurrence(public.recurring_rules, date) from public, anon;
revoke execute on function public.rule_is_finished(public.recurring_rules)           from public, anon;
revoke execute on function public.generate_my_recurring()                            from public, anon;
revoke execute on function public.save_recurring_rule(jsonb, text[])                 from public, anon;

-- 純日期計算：觸發器與 view 以呼叫者身分執行，需要能呼叫
grant execute on function public.clamp_month_day(int, int, int)                     to authenticated;
grant execute on function public.adjust_weekend(date, text)                          to authenticated;
grant execute on function public.rule_next_occurrence(public.recurring_rules, date) to authenticated;
grant execute on function public.rule_is_finished(public.recurring_rules)           to authenticated;
grant execute on function public.generate_my_recurring()                            to authenticated;
grant execute on function public.save_recurring_rule(jsonb, text[])                 to authenticated;


-- ---------------------------------------------------------------------
-- 13.7 排程：每天台北時間 00:05（UTC 16:05）產生到期的交易
-- ---------------------------------------------------------------------
do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('generate-recurring', '5 16 * * *', 'select public.generate_recurring_all()');
  else
    raise notice '此資料庫沒有 pg_cron，略過排程（請改由前端呼叫 generate_my_recurring）';
  end if;
end;
$$;


-- =====================================================================
-- 分類刪除（對應 migrations/20261028_category_delete.sql）
-- =====================================================================
-- 1. 刪除分類：搬移交易與規則 → 加標籤 → 刪除，同一個資料庫交易內完成
--    回傳搬了幾筆交易、幾條規則
create or replace function public.delete_category(p_id uuid)
returns table (moved_txns int, moved_rules int)
language plpgsql
set search_path = ''
as $$
declare
  v_cat   public.categories%rowtype;
  v_other uuid;
  v_tag   uuid;
  v_txns  int := 0;
  v_rules int := 0;
begin
  select * into v_cat
    from public.categories c
   where c.id = p_id and c.user_id = auth.uid()
     for update;
  if not found then
    raise exception '找不到這個分類' using errcode = 'no_data_found';
  end if;
  if v_cat.name = '其他' then
    raise exception '「其他」不能刪除' using errcode = 'check_violation';
  end if;

  -- 同收支的「其他」；萬一不存在就補建
  select c.id into v_other
    from public.categories c
   where c.user_id = auth.uid() and c.kind = v_cat.kind and c.name = '其他';
  if v_other is null then
    insert into public.categories (name, kind, sort_order) values ('其他', v_cat.kind, 99)
    returning id into v_other;
  end if;

  if exists (select 1 from public.transactions t where t.user_id = auth.uid() and t.category_id = p_id)
     or exists (select 1 from public.recurring_rules r where r.user_id = auth.uid() and r.category_id = p_id) then
    v_tag := public.get_or_create_tag(v_cat.name);

    insert into public.transaction_tags (transaction_id, tag_id)
    select t.id, v_tag from public.transactions t
     where t.user_id = auth.uid() and t.category_id = p_id
    on conflict do nothing;

    update public.transactions t set category_id = v_other
     where t.user_id = auth.uid() and t.category_id = p_id;
    get diagnostics v_txns = row_count;

    insert into public.recurring_rule_tags (rule_id, tag_id)
    select r.id, v_tag from public.recurring_rules r
     where r.user_id = auth.uid() and r.category_id = p_id
    on conflict do nothing;

    update public.recurring_rules r set category_id = v_other
     where r.user_id = auth.uid() and r.category_id = p_id;
    get diagnostics v_rules = row_count;
  end if;

  delete from public.categories c where c.id = p_id;

  return query select v_txns, v_rules;
end;
$$;


-- 2. 保護「其他」：使用者不能直接刪除或改名
--    （以呼叫者身分判斷；帳號刪除時的連帶刪除沒有 auth.uid()，不受影響）
create or replace function public.categories_protect_other()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if auth.uid() is null then
    return coalesce(new, old);
  end if;
  if tg_op = 'DELETE' then
    if old.name = '其他' then
      raise exception '「其他」不能刪除' using errcode = 'check_violation';
    end if;
    return old;
  end if;
  if old.name = '其他' and new.name is distinct from old.name then
    raise exception '「其他」不能改名' using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'categories_protect_other'
       and tgrelid = 'public.categories'::regclass
  ) then
    create trigger categories_protect_other
    before update or delete on public.categories
    for each row execute function public.categories_protect_other();
  end if;
end;
$$;


-- 3. 不再有停用的分類
update public.categories set is_active = true where not is_active;


-- 4. 權限
grant execute on function public.delete_category(uuid) to authenticated;
revoke execute on function public.delete_category(uuid)        from public, anon;
revoke execute on function public.categories_protect_other()   from public, anon, authenticated;


-- =====================================================================
-- 20261028_trip_summary.sql
-- =====================================================================
-- 旅程總覽：篩選單一標籤時，把這趟所有支出換算成主幣別（台幣）合計
--   只算支出；轉帳不計
--   主幣別帳戶（含外幣刷卡）：用計入金額（已回壓＝實際台幣＋手續費；預估中＝預估台幣；沒有預估值不計入）
--   外幣帳戶（外幣現金錢包）：依「這趟的換錢」匯率換算
--     ＝帶同一個標籤、從主幣別帳戶轉入該外幣帳戶的轉帳：Σ 轉出台幣 ÷ Σ 轉入外幣（加權平均）
--     這趟沒有換錢紀錄 → 改用設定頁的預設匯率；兩者都沒有 → converted 為 null（不計入）
--   換錢不受期間等篩選條件影響（出發前換的錢也算）
--   其餘篩選條件（期間、帳戶、分類、預估、關鍵字）與清單相同
--   每個幣別一列；rate 為每 1 單位外幣兌主幣別（主幣別本身為 1）
--   rate_source：'base' | 'exchange'（這趟換錢）| 'default'（預設匯率）| null（無法換算）
create or replace function public.summarize_trip(
  p_tag_id       uuid,
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_category_ids uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  expense         bigint,
  converted       bigint,
  rate            numeric,
  rate_source     text,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with base as (
    select coalesce(
      (select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD'
    ) as code
  ),
  e as (
    select a.currency as cur, t.counted_amount, t.is_pending, t.estimated_amount
      from public.filter_transactions(p_from, p_to, p_account_id, array['expense'], p_category_ids,
                                      array[p_tag_id], p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
  ),
  g as (
    select e.cur,
           coalesce(sum(e.counted_amount), 0)::bigint                                       as expense,
           (count(*) filter (where e.is_pending and e.estimated_amount is not null))::int   as estimated_count,
           (count(*) filter (where e.is_pending and e.estimated_amount is null))::int       as excluded_count
      from e
     group by e.cur
  ),
  x as (
    select ta.currency as cur, sum(t.amount)::numeric as paid, sum(t.to_amount)::numeric as got
      from public.transactions t
      join public.transaction_tags tt on tt.transaction_id = t.id and tt.tag_id = p_tag_id
      join public.accounts fa on fa.id = t.account_id
      join public.accounts ta on ta.id = t.to_account_id
      cross join base b
     where t.user_id = auth.uid()
       and t.type = 'transfer'
       and fa.currency = b.code
       and ta.currency <> b.code
     group by ta.currency
  )
  select g.cur,
         g.expense,
         case
           when g.cur = b.code then g.expense
           when x.got > 0 then round(g.expense * x.paid / x.got)::bigint
           when r.rate is not null then round(r.rate * g.expense / power(10::numeric, cf.minor_unit) * power(10::numeric, cb.minor_unit))::bigint
         end,
         case
           when g.cur = b.code then 1::numeric
           when x.got > 0 then round(x.paid / x.got * power(10::numeric, cf.minor_unit) / power(10::numeric, cb.minor_unit), 4)
           else r.rate
         end,
         case
           when g.cur = b.code then 'base'
           when x.got > 0 then 'exchange'
           when r.rate is not null then 'default'
         end,
         g.estimated_count,
         g.excluded_count
    from g
   cross join base b
    left join x on x.cur = g.cur
    left join public.default_rates r on r.user_id = auth.uid() and r.currency = g.cur
    left join public.currencies cf on cf.code = g.cur
    left join public.currencies cb on cb.code = b.code
   order by (g.cur = b.code) desc, g.cur
$$;

revoke execute on function public.summarize_trip(uuid, date, date, uuid, uuid[], boolean, text) from public, anon;
grant execute on function public.summarize_trip(uuid, date, date, uuid, uuid[], boolean, text) to authenticated;


-- =====================================================================
-- 20261113 兩層分類（需求 3.3）
--   - categories.parent_id：所屬大分類（null＝大分類）。只有兩層，大小分類同收支
--   - 交易與固定收支只能記在最底層（有小分類的大分類不能直接記帳）
--   - 名稱：沿用 unique (user_id, kind, name)，同一收支內大、小分類都不能重名
--   - 「其他X」（例：「其他餐飲」）：大分類拆開時自動建立，接收大分類原有的交易與固定收支；
--     還有其他小分類時不能刪、不能改名、不能換組；大分類改名時跟著改名
--   - save_category(p_category jsonb)：新增／編輯分類（含換組、拆分、收回）
--   - delete_category(p_id)：刪除小分類 → 移到「其他X」＋同名標籤；只剩「其他X」時收回單層
--   - recent_categories(p_kind, p_limit)：「最近使用」（依建立時間，不含固定收支產生的）
--   - category_usage 最後多回傳 parent_id
--   不動既有資料（目前沒有任何小分類）。可重複執行
-- =====================================================================


-- 1. 欄位與限制 ----------------------------------------------------------
alter table public.categories add column if not exists parent_id uuid;

do $$
begin
  -- 大小分類必須同一使用者、同收支；有小分類的大分類不能直接刪除（no action）
  if not exists (select 1 from pg_constraint where conname = 'categories_parent_fk') then
    alter table public.categories add constraint categories_parent_fk
      foreign key (parent_id, user_id, kind) references public.categories (id, user_id, kind);
  end if;
  if not exists (select 1 from pg_constraint where conname = 'categories_parent_not_self') then
    alter table public.categories add constraint categories_parent_not_self
      check (parent_id is null or parent_id <> id);
  end if;
end;
$$;

create index if not exists categories_parent_idx
  on public.categories (parent_id) where parent_id is not null;


-- 2. 共用小工具 ----------------------------------------------------------
-- 大分類 X 的收容小分類名稱：「其他X」
create or replace function public.category_other_name(p_parent_name text)
returns text
language sql
immutable
set search_path = ''
as $$ select '其他' || p_parent_name $$;

-- save_category／delete_category 執行中（交易內有效）：允許改所屬分類、刪除與改名「其他X」
create or replace function public.category_op_active()
returns boolean
language sql
stable
set search_path = ''
as $$ select coalesce(current_setting('app.category_op', true), '') = 'on' $$;


-- 3. 結構檢查：只有兩層、改所屬分類只能透過 save_category -------------------
create or replace function public.categories_tree_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_parent public.categories%rowtype;
begin
  if new.parent_id is not distinct from (case when tg_op = 'UPDATE' then old.parent_id end) then
    return new;
  end if;

  if auth.uid() is not null and not public.category_op_active() then
    raise exception '請在管理頁設定所屬分類' using errcode = 'check_violation';
  end if;

  if new.parent_id is null then
    return new;
  end if;

  select * into v_parent from public.categories c where c.id = new.parent_id;
  if v_parent.parent_id is not null then
    raise exception '分類只有兩層：「%」已經是小分類', v_parent.name using errcode = 'check_violation';
  end if;
  if v_parent.name = '其他' then
    raise exception '「其他」不能有小分類' using errcode = 'check_violation';
  end if;
  if new.name = '其他' then
    raise exception '「其他」不能成為小分類' using errcode = 'check_violation';
  end if;
  if tg_op = 'UPDATE' and exists (select 1 from public.categories c where c.parent_id = new.id) then
    raise exception '「%」底下有小分類，不能成為小分類', new.name using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.transactions t where t.category_id = new.parent_id)
     or exists (select 1 from public.recurring_rules r where r.category_id = new.parent_id) then
    raise exception '「%」還有交易，請透過管理頁新增小分類', v_parent.name using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'categories_tree_guard' and tgrelid = 'public.categories'::regclass
  ) then
    create trigger categories_tree_guard
    before insert or update of parent_id on public.categories
    for each row execute function public.categories_tree_guard();
  end if;
end;
$$;


-- 4. 保護「其他」與「其他X」（取代 20261028 的版本） ----------------------
--    以呼叫者身分判斷；帳號刪除時的連帶刪除沒有 auth.uid()，不受影響
create or replace function public.categories_protect_other()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_parent_name text;
begin
  if auth.uid() is null then
    return coalesce(new, old);
  end if;

  if tg_op = 'DELETE' then
    if old.name = '其他' and old.parent_id is null then
      raise exception '「其他」不能刪除' using errcode = 'check_violation';
    end if;
    -- 小分類的刪除要經過 delete_category（搬移交易、收回單層）
    if old.parent_id is not null and not public.category_op_active() then
      raise exception '請在管理頁刪除小分類' using errcode = 'check_violation';
    end if;
    return old;
  end if;

  if old.name = '其他' and old.parent_id is null and new.name is distinct from old.name then
    raise exception '「其他」不能改名' using errcode = 'check_violation';
  end if;
  if old.parent_id is not null and new.name is distinct from old.name and not public.category_op_active() then
    select c.name into v_parent_name from public.categories c where c.id = old.parent_id;
    if old.name = public.category_other_name(v_parent_name) then
      raise exception '「%」不能改名', old.name using errcode = 'check_violation';
    end if;
  end if;
  return new;
end;
$$;

-- 觸發器本身已由 20261028 建立（before update or delete）


-- 5. 大分類改名時，「其他X」跟著改名 ---------------------------------------
create or replace function public.categories_rename_other()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.parent_id is null and new.name is distinct from old.name then
    perform set_config('app.category_op', 'on', true);
    update public.categories c
       set name = public.category_other_name(new.name)
     where c.parent_id = new.id
       and c.name = public.category_other_name(old.name);
  end if;
  return null;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'categories_rename_other' and tgrelid = 'public.categories'::regclass
  ) then
    create trigger categories_rename_other
    after update of name on public.categories
    for each row execute function public.categories_rename_other();
  end if;
end;
$$;


-- 6. 交易與固定收支只能用最底層的分類 --------------------------------------
create or replace function public.require_leaf_category()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_name text;
begin
  if new.category_id is not null
     and exists (select 1 from public.categories c where c.parent_id = new.category_id) then
    select c.name into v_name from public.categories c where c.id = new.category_id;
    raise exception '「%」已有小分類，請選擇小分類', v_name using errcode = 'check_violation';
  end if;
  return new;
end;
$$;

do $$
begin
  if not exists (
    select 1 from pg_trigger
     where tgname = 'transactions_leaf_category' and tgrelid = 'public.transactions'::regclass
  ) then
    create trigger transactions_leaf_category
    before insert or update of category_id on public.transactions
    for each row execute function public.require_leaf_category();
  end if;
  if not exists (
    select 1 from pg_trigger
     where tgname = 'recurring_rules_leaf_category' and tgrelid = 'public.recurring_rules'::regclass
  ) then
    create trigger recurring_rules_leaf_category
    before insert or update of category_id on public.recurring_rules
    for each row execute function public.require_leaf_category();
  end if;
end;
$$;


-- 7. 收回單層：大分類只剩「其他X」時，交易與規則歸回大分類並刪除「其他X」 ------
--    回傳是否有收回（內部使用，不開放給前端）
create or replace function public.collapse_category(p_parent_id uuid)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  v_parent public.categories%rowtype;
  v_other  uuid;
begin
  select * into v_parent from public.categories c
   where c.id = p_parent_id and c.user_id = auth.uid() for update;
  if not found or v_parent.parent_id is not null then
    return false;
  end if;
  -- 只剩一個小分類，且就是「其他X」
  if (select count(*) from public.categories c where c.parent_id = p_parent_id) <> 1 then
    return false;
  end if;
  select c.id into v_other from public.categories c
   where c.parent_id = p_parent_id and c.name = public.category_other_name(v_parent.name);
  if v_other is null then
    return false;
  end if;

  perform set_config('app.category_op', 'on', true);
  update public.categories c set parent_id = null where c.id = v_other;   -- 先讓大分類回到最底層
  update public.transactions t set category_id = p_parent_id
   where t.user_id = auth.uid() and t.category_id = v_other;
  update public.recurring_rules r set category_id = p_parent_id
   where r.user_id = auth.uid() and r.category_id = v_other;
  delete from public.categories c where c.id = v_other;
  return true;
end;
$$;


-- 8. 新增／編輯分類 --------------------------------------------------------
--   p_category：{ id?, name?, kind?（新增時必填）, parent_id?（有給才改；null＝大分類）, icon?, sort_order? }
--   沒有給的欄位維持原值（新增時 sort_order 預設 50）
--   回傳 jsonb：
--     id
--     split     { other_id, other_name, moved_txns, moved_rules }：這次拆開了一個有交易的大分類（否則 null）
--     collapsed { parent_id }：原本的大分類只剩「其他X」而收回單層（否則 null）
create or replace function public.save_category(p_category jsonb)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_id         uuid := nullif(p_category ->> 'id', '')::uuid;
  v_cur        public.categories%rowtype;
  v_is_new     boolean;
  v_kind       text;
  v_name       text;
  v_parent_id  uuid;
  v_old_parent uuid;
  v_parent     public.categories%rowtype;
  v_old_name   text;
  v_other_id   uuid;
  v_other_name text;
  v_txns       int := 0;
  v_rules      int := 0;
  v_split      jsonb;
  v_collapsed  jsonb;
begin
  if auth.uid() is null then
    raise exception '請先登入' using errcode = 'insufficient_privilege';
  end if;
  perform set_config('app.category_op', 'on', true);

  if v_id is not null then
    select * into v_cur from public.categories c
     where c.id = v_id and c.user_id = auth.uid() for update;
  end if;
  v_is_new := v_cur.id is null;

  if v_is_new then
    v_kind := p_category ->> 'kind';
    if v_kind is null or v_kind not in ('income', 'expense') then
      raise exception '請選擇收入或支出' using errcode = 'check_violation';
    end if;
    v_old_parent := null;
    v_parent_id := nullif(p_category ->> 'parent_id', '')::uuid;
  else
    v_kind := v_cur.kind;
    if p_category ? 'kind' and p_category ->> 'kind' is distinct from v_cur.kind then
      raise exception '分類建立後不能改收支' using errcode = 'check_violation';
    end if;
    v_old_parent := v_cur.parent_id;
    -- 「其他X」不能改名（還有其他小分類時才會存在）
    if v_cur.parent_id is not null and p_category ? 'name'
       and trim(p_category ->> 'name') is distinct from v_cur.name then
      select c.name into v_old_name from public.categories c where c.id = v_cur.parent_id;
      if v_cur.name = public.category_other_name(v_old_name) then
        raise exception '「%」不能改名', v_cur.name using errcode = 'check_violation';
      end if;
    end if;
    v_parent_id := case when p_category ? 'parent_id'
                        then nullif(p_category ->> 'parent_id', '')::uuid
                        else v_cur.parent_id end;
  end if;

  v_name := coalesce(nullif(trim(p_category ->> 'name'), ''), v_cur.name);
  if v_name is null then
    raise exception '請輸入名稱' using errcode = 'check_violation';
  end if;

  -- 換組（或新增在某個大分類底下）
  if v_parent_id is not null and v_parent_id is distinct from v_old_parent then
    select * into v_parent from public.categories c
     where c.id = v_parent_id and c.user_id = auth.uid() and c.kind = v_kind for update;
    if not found then
      raise exception '找不到所屬分類' using errcode = 'no_data_found';
    end if;
    if not v_is_new then
      -- 「其他X」在還有其他小分類時不能換組
      if v_old_parent is not null then
        select c.name into v_old_name from public.categories c where c.id = v_old_parent;
        if v_cur.name = public.category_other_name(v_old_name) then
          raise exception '「%」不能換組', v_cur.name using errcode = 'check_violation';
        end if;
      end if;
      if v_cur.name = '其他' and v_cur.parent_id is null then
        raise exception '「其他」不能成為小分類' using errcode = 'check_violation';
      end if;
    end if;

    -- 第一個小分類：先建「其他X」接收大分類原有的交易與固定收支
    if v_parent.parent_id is null and v_parent.name <> '其他'
       and not exists (select 1 from public.categories c where c.parent_id = v_parent.id) then
      v_other_name := public.category_other_name(v_parent.name);
      insert into public.categories (name, kind, sort_order, icon)
      values (v_other_name, v_kind, 99, v_parent.icon)
      returning id into v_other_id;

      update public.transactions t set category_id = v_other_id
       where t.user_id = auth.uid() and t.category_id = v_parent.id;
      get diagnostics v_txns = row_count;
      update public.recurring_rules r set category_id = v_other_id
       where r.user_id = auth.uid() and r.category_id = v_parent.id;
      get diagnostics v_rules = row_count;

      update public.categories c set parent_id = v_parent.id where c.id = v_other_id;

      if v_txns > 0 or v_rules > 0 then
        v_split := jsonb_build_object('other_id', v_other_id, 'other_name', v_other_name,
                                      'moved_txns', v_txns, 'moved_rules', v_rules);
      end if;
    end if;
  end if;

  if v_is_new then
    insert into public.categories (id, name, kind, parent_id, icon, color, sort_order)
    values (coalesce(v_id, gen_random_uuid()), v_name, v_kind, v_parent_id,
            nullif(p_category ->> 'icon', ''),
            nullif(p_category ->> 'color', ''),
            coalesce((p_category ->> 'sort_order')::int, 50))
    returning id into v_id;
  else
    update public.categories c
       set name       = v_name,
           parent_id  = v_parent_id,
           icon       = case when p_category ? 'icon' then nullif(p_category ->> 'icon', '') else c.icon end,
           color      = case when p_category ? 'color' then nullif(p_category ->> 'color', '') else c.color end,
           sort_order = coalesce((p_category ->> 'sort_order')::int, c.sort_order)
     where c.id = v_id;
  end if;

  -- 離開原本的大分類後，原大分類只剩「其他X」就收回
  if v_old_parent is not null and v_old_parent is distinct from v_parent_id then
    if public.collapse_category(v_old_parent) then
      v_collapsed := jsonb_build_object('parent_id', v_old_parent);
    end if;
  end if;

  return jsonb_build_object('id', v_id, 'split', v_split, 'collapsed', v_collapsed);
end;
$$;


-- 9. 刪除分類（取代 20261028 的版本；回傳欄位不變） ------------------------
--   大分類（沒有小分類）：交易與規則改套同收支的「其他」＋同名標籤（同現行）
--   有小分類的大分類：不能刪除
--   小分類：改套同大分類的「其他X」＋同名標籤；之後只剩「其他X」就收回單層
create or replace function public.delete_category(p_id uuid)
returns table (moved_txns int, moved_rules int)
language plpgsql
set search_path = ''
as $$
declare
  v_cat    public.categories%rowtype;
  v_parent public.categories%rowtype;
  v_other  uuid;
  v_tag    uuid;
  v_txns   int := 0;
  v_rules  int := 0;
begin
  select * into v_cat
    from public.categories c
   where c.id = p_id and c.user_id = auth.uid()
     for update;
  if not found then
    raise exception '找不到這個分類' using errcode = 'no_data_found';
  end if;
  if v_cat.name = '其他' and v_cat.parent_id is null then
    raise exception '「其他」不能刪除' using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.categories c where c.parent_id = p_id) then
    raise exception '「%」還有小分類，請先刪除小分類', v_cat.name using errcode = 'check_violation';
  end if;
  perform set_config('app.category_op', 'on', true);

  if v_cat.parent_id is null then
    -- 同收支的「其他」；萬一不存在就補建
    select c.id into v_other
      from public.categories c
     where c.user_id = auth.uid() and c.kind = v_cat.kind and c.name = '其他' and c.parent_id is null;
    if v_other is null then
      insert into public.categories (name, kind, sort_order) values ('其他', v_cat.kind, 99)
      returning id into v_other;
    end if;
  else
    select * into v_parent from public.categories c where c.id = v_cat.parent_id for update;
    if v_cat.name = public.category_other_name(v_parent.name) then
      raise exception '「%」不能刪除', v_cat.name using errcode = 'check_violation';
    end if;
    -- 同大分類的「其他X」；萬一不存在就補建
    select c.id into v_other
      from public.categories c
     where c.parent_id = v_parent.id and c.name = public.category_other_name(v_parent.name);
    if v_other is null then
      insert into public.categories (name, kind, sort_order, icon, parent_id)
      values (public.category_other_name(v_parent.name), v_cat.kind, 99, v_parent.icon, v_parent.id)
      returning id into v_other;
    end if;
  end if;

  if exists (select 1 from public.transactions t where t.user_id = auth.uid() and t.category_id = p_id)
     or exists (select 1 from public.recurring_rules r where r.user_id = auth.uid() and r.category_id = p_id) then
    v_tag := public.get_or_create_tag(v_cat.name);

    insert into public.transaction_tags (transaction_id, tag_id)
    select t.id, v_tag from public.transactions t
     where t.user_id = auth.uid() and t.category_id = p_id
    on conflict do nothing;

    update public.transactions t set category_id = v_other
     where t.user_id = auth.uid() and t.category_id = p_id;
    get diagnostics v_txns = row_count;

    insert into public.recurring_rule_tags (rule_id, tag_id)
    select r.id, v_tag from public.recurring_rules r
     where r.user_id = auth.uid() and r.category_id = p_id
    on conflict do nothing;

    update public.recurring_rules r set category_id = v_other
     where r.user_id = auth.uid() and r.category_id = p_id;
    get diagnostics v_rules = row_count;
  end if;

  delete from public.categories c where c.id = p_id;

  if v_cat.parent_id is not null then
    perform public.collapse_category(v_cat.parent_id);
  end if;

  return query select v_txns, v_rules;
end;
$$;


-- 10. 最近使用 -------------------------------------------------------------
--   依建立時間（記帳的時間）由新到舊，取不重複的分類；固定收支產生的交易（有 occurrence_date）不算
create or replace function public.recent_categories(p_kind text, p_limit int default 5)
returns table (category_id uuid, last_used_at timestamptz)
language sql
stable
set search_path = ''
as $$
  select t.category_id, max(t.created_at) as last_used_at
    from public.transactions t
   where t.user_id = auth.uid()
     and t.type = p_kind
     and t.category_id is not null
     and t.occurrence_date is null
   group by t.category_id
   order by max(t.created_at) desc
   limit greatest(1, least(coalesce(p_limit, 5), 20))
$$;


-- 11. category_usage 最後多回傳 parent_id（加在最後一欄，create or replace 才能沿用原 view）
create or replace view public.category_usage
with (security_invoker = true) as
select c.id,
       c.user_id,
       c.name,
       c.kind,
       c.is_active,
       c.sort_order,
       coalesce(u.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr where rr.category_id = c.id) as rule_count,
       c.icon,
       c.parent_id,
       c.color
  from public.categories c
  left join lateral (
    select count(*)::int as txn_count
      from public.transactions t
     where t.category_id = c.id
  ) u on true;


-- 12. 權限 -----------------------------------------------------------------
grant execute on function public.save_category(jsonb)          to authenticated;
grant execute on function public.recent_categories(text, int)  to authenticated;
grant execute on function public.delete_category(uuid)         to authenticated;
grant execute on function public.category_other_name(text)     to authenticated;
grant execute on function public.category_op_active()          to authenticated;
revoke execute on function public.save_category(jsonb)          from public, anon;
revoke execute on function public.recent_categories(text, int)  from public, anon;
revoke execute on function public.delete_category(uuid)         from public, anon;
grant execute on function public.collapse_category(uuid)        to authenticated;   -- 由 save_category／delete_category 以呼叫者身分執行
revoke execute on function public.collapse_category(uuid)       from public, anon;
revoke execute on function public.categories_tree_guard()       from public, anon, authenticated;
revoke execute on function public.categories_protect_other()    from public, anon, authenticated;
revoke execute on function public.categories_rename_other()     from public, anon, authenticated;
revoke execute on function public.require_leaf_category()       from public, anon, authenticated;


-- =====================================================================
-- 20261113_advance_category.sql
-- =====================================================================
-- 代墊改為分類（2026-11-13，見專案文件 claude/advance-and-split.md）
--   「代墊」以分類名稱辨認（支出、收入各一個），不加資料庫欄位。
--   什麼時候算進收支：
--     - 選了單一帳戶（p_account_id 有值）→ 算：照實反映帳戶進出，信用卡對帳金額才對
--     - 分類篩選只選了「代墊」→ 算：支出＝墊出去的、收入＝收回的
--     - 其他（「全部帳戶」）→ 不算：收入、支出、分類加總、旅程合計都不含
--   清單（filter_transactions）不變：代墊交易照常列出，只是不計入合計。
--   可重複執行。

create or replace function public.is_advance_name(p_name text)
returns boolean
language sql immutable
set search_path = ''
as $$ select coalesce(trim(p_name) = '代墊', false) $$;

create or replace function public.advance_counted(p_account_id uuid, p_category_ids uuid[])
returns boolean
language sql stable
set search_path = ''
as $$
  select p_account_id is not null
      or (coalesce(cardinality(p_category_ids), 0) > 0
          and not exists (
            select 1 from unnest(p_category_ids) as x(id)
              left join public.categories c on c.id = x.id and c.user_id = auth.uid()
             where not public.is_advance_name(c.name)))
$$;

revoke execute on function public.is_advance_name(text) from public, anon;
revoke execute on function public.advance_counted(uuid, uuid[]) from public, anon;
grant execute on function public.is_advance_name(text) to authenticated;
grant execute on function public.advance_counted(uuid, uuid[]) to authenticated;

create or replace function public.summarize_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  income          bigint,
  expense         bigint,
  net             bigint,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  ),
  f as (
    select t.type, t.counted_amount, t.is_pending, t.estimated_amount
      from public.filter_transactions(p_from, p_to, p_account_id, p_types, p_category_ids,
                                      p_tag_ids, p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      join scope sc on sc.currency = a.currency
      left join public.categories c on c.id = t.category_id
     where t.type <> 'transfer'
       and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
  ),
  s as (
    select coalesce(sum(counted_amount) filter (where type = 'income'), 0)::bigint  as income,
           coalesce(sum(counted_amount) filter (where type = 'expense'), 0)::bigint as expense,
           (count(*) filter (where is_pending and estimated_amount is not null))::int as estimated_count,
           (count(*) filter (where is_pending and estimated_amount is null))::int     as excluded_count
      from f
  )
  select sc.currency, s.income, s.expense, s.income - s.expense, s.estimated_count, s.excluded_count
    from scope sc cross join s
$$;

create or replace function public.summarize_by_category(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  category_id     uuid,
  total           bigint,
  txn_count       int,
  estimated_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select t.category_id,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(*)::int,
         (count(*) filter (where t.is_pending and t.estimated_amount is not null))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name)
   group by t.category_id
   order by 2 desc
$$;

create or replace function public.summarize_trip(
  p_tag_id       uuid,
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_category_ids uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  expense         bigint,
  converted       bigint,
  rate            numeric,
  rate_source     text,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with base as (
    select coalesce(
      (select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD'
    ) as code
  ),
  e as (
    select a.currency as cur, t.counted_amount, t.is_pending, t.estimated_amount
      from public.filter_transactions(p_from, p_to, p_account_id, array['expense'], p_category_ids,
                                      array[p_tag_id], p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      left join public.categories c on c.id = t.category_id
     where public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name)
  ),
  g as (
    select e.cur,
           coalesce(sum(e.counted_amount), 0)::bigint                                       as expense,
           (count(*) filter (where e.is_pending and e.estimated_amount is not null))::int   as estimated_count,
           (count(*) filter (where e.is_pending and e.estimated_amount is null))::int       as excluded_count
      from e
     group by e.cur
  ),
  x as (
    select ta.currency as cur, sum(t.amount)::numeric as paid, sum(t.to_amount)::numeric as got
      from public.transactions t
      join public.transaction_tags tt on tt.transaction_id = t.id and tt.tag_id = p_tag_id
      join public.accounts fa on fa.id = t.account_id
      join public.accounts ta on ta.id = t.to_account_id
      cross join base b
     where t.user_id = auth.uid()
       and t.type = 'transfer'
       and fa.currency = b.code
       and ta.currency <> b.code
     group by ta.currency
  )
  select g.cur,
         g.expense,
         case
           when g.cur = b.code then g.expense
           when x.got > 0 then round(g.expense * x.paid / x.got)::bigint
           when r.rate is not null then round(r.rate * g.expense / power(10::numeric, cf.minor_unit) * power(10::numeric, cb.minor_unit))::bigint
         end,
         case
           when g.cur = b.code then 1::numeric
           when x.got > 0 then round(x.paid / x.got * power(10::numeric, cf.minor_unit) / power(10::numeric, cb.minor_unit), 4)
           else r.rate
         end,
         case
           when g.cur = b.code then 'base'
           when x.got > 0 then 'exchange'
           when r.rate is not null then 'default'
         end,
         g.estimated_count,
         g.excluded_count
    from g
   cross join base b
    left join x on x.cur = g.cur
    left join public.default_rates r on r.user_id = auth.uid() and r.currency = g.cur
    left join public.currencies cf on cf.code = g.cur
    left join public.currencies cb on cb.code = b.code
   order by (g.cur = b.code) desc, g.cur
$$;

revoke execute on function public.summarize_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text) from public, anon;
revoke execute on function public.summarize_by_category(date, date, uuid, text, uuid[], uuid[], boolean, text) from public, anon;
grant execute on function public.summarize_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text) to authenticated;
grant execute on function public.summarize_by_category(date, date, uuid, text, uuid[], uuid[], boolean, text)    to authenticated;
revoke execute on function public.summarize_trip(uuid, date, date, uuid, uuid[], boolean, text) from public, anon;
grant execute on function public.summarize_trip(uuid, date, date, uuid, uuid[], boolean, text) to authenticated;


-- =====================================================================
-- 20261113_split.sql
-- =====================================================================
-- 拆帳（2026-11-13，見專案文件 claude/advance-and-split.md）
--   一筆消費分多行，各有分類與金額。每一行存成一筆一般交易，以 split_id（同一筆消費）綁在一起；
--   篩選、統計、匯出、餘額都沿用現有邏輯（每一行各自計算），只有表單與清單顯示把同一個 split_id 併成一列。
--   同一筆拆帳的各行：日期、帳戶、備註、標籤相同；第一版只能是主幣別（台幣）支出、不能是外幣刷卡。
--   行的順序＝created_at（save_split 依序寫入，每行差 1 微秒）。
--   可重複執行。

alter table public.transactions add column if not exists split_id uuid;
create index if not exists transactions_user_split_idx on public.transactions (user_id, split_id) where split_id is not null;


-- 儲存拆帳（新增或修改）
--   p_split：{ id（split_id）, date, account_id, note, lines: [{ id, category_id, amount }] }
--   - 行數 ≥ 2：寫入每一行（沿用 save_transaction，標籤每行相同），刪除這次被拿掉的行
--   - 行數 = 1：取消拆帳，剩下那一行變回一般交易（split_id 設為 null），其餘行刪除
--   - 把一筆既有的一般交易改成拆帳：第一行沿用它的 id
--   回傳 split_id（取消拆帳時回傳 null）
create or replace function public.save_split(p_split jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_split   uuid := coalesce((p_split ->> 'id')::uuid, gen_random_uuid());
  v_lines   jsonb := coalesce(p_split -> 'lines', '[]'::jsonb);
  v_n       int := jsonb_array_length(coalesce(p_split -> 'lines', '[]'::jsonb));
  v_line    jsonb;
  v_ids     uuid[] := '{}';
  v_id      uuid;
  v_i       int := 0;
  v_base    timestamptz := clock_timestamp();
  v_acc_cur text;
  v_main    text;
begin
  if v_n < 1 then
    raise exception '拆帳至少要一行' using errcode = 'check_violation';
  end if;

  select a.currency into v_acc_cur from public.accounts a
   where a.id = (p_split ->> 'account_id')::uuid and a.user_id = auth.uid();
  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
  if v_n > 1 and v_acc_cur is distinct from v_main then
    raise exception '拆帳目前只支援台幣帳戶' using errcode = 'check_violation';
  end if;

  -- 行 id 不能屬於別筆拆帳
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
      join public.transactions t on t.id = (l ->> 'id')::uuid
     where t.split_id is not null and t.split_id <> v_split
  ) then
    raise exception '這一行屬於另一筆拆帳' using errcode = 'check_violation';
  end if;

  for v_line in select value from jsonb_array_elements(v_lines) loop
    v_i := v_i + 1;
    v_id := coalesce((v_line ->> 'id')::uuid, gen_random_uuid());
    -- 新的一行：依序給 created_at，讓行的順序固定
    if not exists (select 1 from public.transactions t where t.id = v_id) then
      insert into public.transactions (id, date, type, account_id, category_id, amount, note, created_at)
      values (v_id, (p_split ->> 'date')::date, 'expense', (p_split ->> 'account_id')::uuid,
              (v_line ->> 'category_id')::uuid, (v_line ->> 'amount')::bigint,
              coalesce(p_split ->> 'note', ''), v_base + make_interval(secs => v_i / 1000000.0));
    end if;
    perform public.save_transaction(
      jsonb_build_object(
        'id', v_id,
        'date', p_split ->> 'date',
        'type', 'expense',
        'account_id', p_split ->> 'account_id',
        'category_id', v_line ->> 'category_id',
        'amount', v_line ->> 'amount',
        'note', coalesce(p_split ->> 'note', '')
      ),
      p_tag_names
    );
    v_ids := v_ids || v_id;
  end loop;

  delete from public.transactions t
   where t.split_id = v_split and t.user_id = auth.uid() and not (t.id = any (v_ids));

  if v_n = 1 then
    update public.transactions t set split_id = null
     where t.id = v_ids[1] and t.user_id = auth.uid() and t.split_id is not null;
    return null;
  end if;

  update public.transactions t set split_id = v_split
   where t.id = any (v_ids) and t.user_id = auth.uid() and t.split_id is distinct from v_split;
  return v_split;
end;
$$;

revoke execute on function public.save_split(jsonb, text[]) from public, anon;
grant execute on function public.save_split(jsonb, text[]) to authenticated;
-- 統計頁（2026-11-17，統計批次第二、三步）
--   summarize_by_period：趨勢圖，依日／月／年加總（篩選條件與 summarize_by_category 相同）
--   summarize_by_tag   ：依標籤統計，每個標籤一列（一筆交易可有多個標籤，各列相加可能超過總額）
--   金額規則與 summarize_by_category 相同：只計目前範圍的幣別（全部帳戶＝主幣別）、預估以預估值計入、
--   代墊依 advance_counted 決定算不算。筆數以「筆」計：拆帳的各行算一筆。
--   只新增函式，不動資料；可重複執行

create or replace function public.summarize_by_period(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null,
  p_bucket       text    default 'day'
)
returns table (
  bucket    date,
  total     bigint,
  txn_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select date_trunc(case when p_bucket in ('day', 'month', 'year') then p_bucket else 'day' end, t.date)::date,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(distinct coalesce(t.split_id, t.id))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name)
   group by 1
   order by 1
$$;

create or replace function public.summarize_by_tag(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  tag_id    uuid,
  total     bigint,
  txn_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select tt.tag_id,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(distinct coalesce(t.split_id, t.id))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.transaction_tags tt on tt.transaction_id = t.id
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name)
   group by tt.tag_id
   order by 2 desc
$$;

revoke execute on function public.summarize_by_period(date, date, uuid, text, uuid[], uuid[], boolean, text, text) from public, anon;
revoke execute on function public.summarize_by_tag(date, date, uuid, text, uuid[], uuid[], boolean, text) from public, anon;
grant execute on function public.summarize_by_period(date, date, uuid, text, uuid[], uuid[], boolean, text, text) to authenticated;
grant execute on function public.summarize_by_tag(date, date, uuid, text, uuid[], uuid[], boolean, text) to authenticated;


-- =====================================================================
-- 20261118_split_line_note.sql
-- =====================================================================
-- 拆帳每一行的備註（2026-11-18，需求 3.1）
--   transactions.line_note：拆帳各行自己的備註（例：「隔天早餐」「宵夜」）；一般交易一律為空字串
--   整筆共用的備註仍在 note（例：「7-11」）
--   save_split 的每一行多收 note → 寫入 line_note；取消拆帳（剩一行）時清空 line_note
--   filter_transactions 的關鍵字同時比對 note 與 line_note
--   可重複執行

alter table public.transactions add column if not exists line_note text not null default '';


-- 篩選：關鍵字比對備註與拆帳行備註（其餘同 20261022_filter_transfer.sql）
create or replace function public.filter_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns setof public.transactions
language sql stable
set search_path = ''
as $$
  select t.*
    from public.transactions t
   where t.user_id = auth.uid()
     and (p_from is null or t.date >= p_from)
     and (p_to   is null or t.date <= p_to)
     and (p_account_id is null or t.account_id = p_account_id or t.to_account_id = p_account_id)
     and (coalesce(cardinality(p_types), 0) = 0        or t.type = any (p_types))
     and (coalesce(cardinality(p_category_ids), 0) = 0 or t.type = 'transfer' or t.category_id = any (p_category_ids))
     and (coalesce(cardinality(p_tag_ids), 0) = 0 or exists (
            select 1 from public.transaction_tags tt
             where tt.transaction_id = t.id and tt.tag_id = any (p_tag_ids)))
     and (not coalesce(p_pending_only, false) or t.is_pending)
     and (coalesce(p_keyword, '') = '' or exists (
            select 1 from (select '%' || replace(replace(replace(p_keyword, '\', '\\'), '%', '\%'), '_', '\_') || '%' as pat) k
             where t.note ilike k.pat or t.line_note ilike k.pat))
$$;


-- 儲存拆帳（同 20261113_split.sql，每一行多了 note）
--   p_split：{ id（split_id）, date, account_id, note, lines: [{ id, category_id, amount, note }] }
create or replace function public.save_split(p_split jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_split   uuid := coalesce((p_split ->> 'id')::uuid, gen_random_uuid());
  v_lines   jsonb := coalesce(p_split -> 'lines', '[]'::jsonb);
  v_n       int := jsonb_array_length(coalesce(p_split -> 'lines', '[]'::jsonb));
  v_line    jsonb;
  v_ids     uuid[] := '{}';
  v_id      uuid;
  v_i       int := 0;
  v_base    timestamptz := clock_timestamp();
  v_acc_cur text;
  v_main    text;
begin
  if v_n < 1 then
    raise exception '拆帳至少要一行' using errcode = 'check_violation';
  end if;

  select a.currency into v_acc_cur from public.accounts a
   where a.id = (p_split ->> 'account_id')::uuid and a.user_id = auth.uid();
  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
  if v_n > 1 and v_acc_cur is distinct from v_main then
    raise exception '拆帳目前只支援台幣帳戶' using errcode = 'check_violation';
  end if;

  -- 行 id 不能屬於別筆拆帳
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
      join public.transactions t on t.id = (l ->> 'id')::uuid
     where t.split_id is not null and t.split_id <> v_split
  ) then
    raise exception '這一行屬於另一筆拆帳' using errcode = 'check_violation';
  end if;

  for v_line in select value from jsonb_array_elements(v_lines) loop
    v_i := v_i + 1;
    v_id := coalesce((v_line ->> 'id')::uuid, gen_random_uuid());
    -- 新的一行：依序給 created_at，讓行的順序固定
    if not exists (select 1 from public.transactions t where t.id = v_id) then
      insert into public.transactions (id, date, type, account_id, category_id, amount, note, created_at)
      values (v_id, (p_split ->> 'date')::date, 'expense', (p_split ->> 'account_id')::uuid,
              (v_line ->> 'category_id')::uuid, (v_line ->> 'amount')::bigint,
              coalesce(p_split ->> 'note', ''), v_base + make_interval(secs => v_i / 1000000.0));
    end if;
    perform public.save_transaction(
      jsonb_build_object(
        'id', v_id,
        'date', p_split ->> 'date',
        'type', 'expense',
        'account_id', p_split ->> 'account_id',
        'category_id', v_line ->> 'category_id',
        'amount', v_line ->> 'amount',
        'note', coalesce(p_split ->> 'note', '')
      ),
      p_tag_names
    );
    -- 行備註：取消拆帳（只剩一行）時清空
    update public.transactions t
       set line_note = case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end
     where t.id = v_id and t.user_id = auth.uid()
       and t.line_note is distinct from case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end;
    v_ids := v_ids || v_id;
  end loop;

  delete from public.transactions t
   where t.split_id = v_split and t.user_id = auth.uid() and not (t.id = any (v_ids));

  if v_n = 1 then
    update public.transactions t set split_id = null
     where t.id = v_ids[1] and t.user_id = auth.uid() and t.split_id is not null;
    return null;
  end if;

  update public.transactions t set split_id = v_split
   where t.id = any (v_ids) and t.user_id = auth.uid() and t.split_id is distinct from v_split;
  return v_split;
end;
$$;

revoke execute on function public.save_split(jsonb, text[]) from public, anon;
grant execute on function public.save_split(jsonb, text[]) to authenticated;
revoke execute on function public.filter_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text) from public, anon;
grant execute on function public.filter_transactions(date, date, uuid, text[], uuid[], uuid[], boolean, text) to authenticated;


-- =====================================================================
-- 20261126_recurring_split.sql
-- =====================================================================
-- 固定收支支援拆帳（需求 3.10；使用者 2026-11-24 提出、2026-11-26 grill-me 定案）
--   例：Spotify $268＋卡片手續費 $4 每月同一筆（信用卡帳單上是一筆）。
--   1. 新表 recurring_rule_lines：規則的拆帳各行（分類、金額、行備註）。有 2 行以上＝拆帳規則；
--      此時 recurring_rules.category_id＝第一行的分類、amount＝總額，只能是支出（同交易的拆帳：只限主幣別帳戶）。
--   2. 每期產生「一筆拆帳交易」：各行共用一個 split_id，每一行都記 recurring_rule_id／occurrence_date。
--      原本 transactions (recurring_rule_id, occurrence_date) 的唯一限制改成只限一般交易（split_id is null）；
--      拆帳那一期是否已產生，在規則鎖住（for update）的情況下用 exists 判斷。
--   3. save_recurring_rule 多收 p_rule.lines：[{ category_id, amount, note }]（不到 2 行＝一般規則，清掉舊的各行）。
--   4. 分類搬移（刪除分類、第一次拆開大分類、收回單層）也搬規則的各行；刪除分類時，用到它的拆帳規則也加上同名標籤。
--   5. recurring_rule_list 最後多 lines（jsonb 陣列，依 position）；category_usage.rule_count 也算各行用到的規則。
--   6. save_split：同一筆拆帳裡有任何一行來自固定收支時，其他行（例：編輯時新增的一行）也補上同樣的關聯。
-- 可重複執行。

-- 1. 規則的拆帳各行 -----------------------------------------------------------
create table if not exists public.recurring_rule_lines (
  id            uuid primary key default gen_random_uuid(),
  rule_id       uuid not null,
  user_id       uuid not null default auth.uid() references auth.users (id) on delete cascade,
  position      smallint not null,
  category_id   uuid not null,
  category_kind text generated always as ('expense') stored,
  amount        bigint not null check (amount > 0),
  note          text not null default '',
  unique (rule_id, position),
  foreign key (rule_id, user_id) references public.recurring_rules (id, user_id) on delete cascade,
  foreign key (category_id, user_id, category_kind) references public.categories (id, user_id, kind)
);
create index if not exists recurring_rule_lines_category_idx on public.recurring_rule_lines (user_id, category_id);

alter table public.recurring_rule_lines enable row level security;
do $$
begin
  if not exists (select 1 from pg_policies where policyname = 'own_recurring_rule_lines') then
    create policy own_recurring_rule_lines on public.recurring_rule_lines
      for all using (user_id = auth.uid()) with check (user_id = auth.uid());
  end if;
  if not exists (
    select 1 from pg_trigger
     where tgname = 'recurring_rule_lines_leaf_category' and tgrelid = 'public.recurring_rule_lines'::regclass
  ) then
    create trigger recurring_rule_lines_leaf_category
    before insert or update of category_id on public.recurring_rule_lines
    for each row execute function public.require_leaf_category();
  end if;
end;
$$;
revoke all on public.recurring_rule_lines from anon, authenticated;
-- 寫入請走 save_recurring_rule（以呼叫者身分寫入，所以需要 insert／delete）
grant select, insert, update, delete on public.recurring_rule_lines to authenticated;


-- 2. 同一期只產生一次：一般交易照舊用唯一限制；拆帳由產生函式自己檢查 -----------
alter table public.transactions drop constraint if exists transactions_recurring_occurrence_uniq;
drop index if exists public.transactions_recurring_occurrence_uniq;
create unique index transactions_recurring_occurrence_uniq
  on public.transactions (recurring_rule_id, occurrence_date) where split_id is null;
create index if not exists transactions_recurring_rule_idx
  on public.transactions (recurring_rule_id) where recurring_rule_id is not null;


-- 3. 產生函式（同 20261023_recurring_rules.sql，多了拆帳規則） -----------------
create or replace function public.generate_recurring_for(p_user_id uuid, p_today date default null)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_today date := coalesce(p_today, (now() at time zone 'Asia/Taipei')::date);
  r       public.recurring_rules;
  v_txn   uuid;
  v_split uuid;
  v_date  date;
  v_base  timestamptz;
  v_n     int := 0;
  v_loop  int;
begin
  perform set_config('app.recurring_generating', 'on', true);

  for r in
    select * from public.recurring_rules
     where user_id = p_user_id
       and next_date is not null
       and next_date <= v_today + 3          -- 遇週末提前最多 2 天
     order by id
     for update
  loop
    v_loop := 0;
    while not public.rule_is_finished(r)
          and public.adjust_weekend(r.next_date, r.weekend_adjust) <= v_today
          and v_loop < 5000 loop
      v_loop := v_loop + 1;
      v_date := public.adjust_weekend(r.next_date, r.weekend_adjust);

      if (select count(*) from public.recurring_rule_lines l where l.rule_id = r.id) > 1 then
        -- 拆帳規則：一筆拆帳交易（各行共用 split_id；行的順序＝created_at）
        if not exists (
          select 1 from public.transactions t
           where t.recurring_rule_id = r.id and t.occurrence_date = r.next_date
        ) then
          v_split := gen_random_uuid();
          v_base  := clock_timestamp();
          insert into public.transactions (
            id, user_id, date, type, account_id, category_id, amount, note, line_note, split_id,
            recurring_rule_id, occurrence_date, created_at
          )
          select gen_random_uuid(), r.user_id, v_date, 'expense', r.account_id, l.category_id, l.amount, r.note, l.note,
                 v_split, r.id, r.next_date, v_base + make_interval(secs => l.position / 1000000.0)
            from public.recurring_rule_lines l
           where l.rule_id = r.id
           order by l.position;

          insert into public.transaction_tags (transaction_id, tag_id, user_id)
          select t.id, rt.tag_id, r.user_id
            from public.transactions t
            join public.recurring_rule_tags rt on rt.rule_id = r.id
           where t.split_id = v_split;
          v_n := v_n + 1;
        end if;
      else
        v_txn := gen_random_uuid();
        insert into public.transactions (
          id, user_id, date, type, account_id, category_id, amount, note,
          recurring_rule_id, occurrence_date
        ) values (
          v_txn, r.user_id, v_date, r.type,
          r.account_id, r.category_id, r.amount, r.note,
          r.id, r.next_date
        )
        on conflict (recurring_rule_id, occurrence_date) where split_id is null do nothing;

        if found then
          insert into public.transaction_tags (transaction_id, tag_id, user_id)
          select v_txn, rt.tag_id, r.user_id
            from public.recurring_rule_tags rt
           where rt.rule_id = r.id;
          v_n := v_n + 1;
        end if;
      end if;

      r.generated_count := r.generated_count + 1;
      r.last_date       := r.next_date;
      r.next_date       := public.rule_next_occurrence(r, r.next_date + 1);
    end loop;

    if v_loop > 0 then
      update public.recurring_rules
         set generated_count = r.generated_count,
             last_date       = r.last_date,
             next_date       = r.next_date
       where id = r.id;
    end if;
  end loop;

  perform set_config('app.recurring_generating', '', true);
  return v_n;
end;
$$;
revoke execute on function public.generate_recurring_for(uuid, date) from public, anon, authenticated;


-- 4. 儲存規則（同 20261023_recurring_rules.sql，多了 p_rule.lines） ------------
--   lines：[{ category_id, amount, note }]，2 行以上＝拆帳規則（category_id＝第一行、amount＝總額，只能是支出、主幣別帳戶）
create or replace function public.save_recurring_rule(p_rule jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_id      uuid := coalesce((p_rule ->> 'id')::uuid, gen_random_uuid());
  v_tag     text;
  v_tag_ids uuid[] := '{}';
  v_wd      smallint[];
  v_lines   jsonb := case when jsonb_typeof(p_rule -> 'lines') = 'array' then p_rule -> 'lines' else '[]'::jsonb end;
  v_split   boolean;
  v_cat     uuid := (p_rule ->> 'category_id')::uuid;
  v_amount  bigint := (p_rule ->> 'amount')::bigint;
  v_acc_cur text;
  v_main    text;
begin
  if jsonb_typeof(p_rule -> 'weekdays') = 'array' then
    select array_agg(distinct x::smallint order by x::smallint) into v_wd
      from jsonb_array_elements_text(p_rule -> 'weekdays') as x;
  end if;

  v_split := jsonb_array_length(v_lines) > 1;
  if v_split then
    if p_rule ->> 'type' is distinct from 'expense' then
      raise exception '只有支出可以拆帳' using errcode = 'check_violation';
    end if;
    select a.currency into v_acc_cur from public.accounts a
     where a.id = (p_rule ->> 'account_id')::uuid and a.user_id = auth.uid();
    select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
    if v_acc_cur is distinct from v_main then
      raise exception '拆帳目前只支援台幣帳戶' using errcode = 'check_violation';
    end if;
    if exists (select 1 from jsonb_array_elements(v_lines) l
                where coalesce((l ->> 'amount')::bigint, 0) <= 0 or l ->> 'category_id' is null) then
      raise exception '拆帳的每一行都要有分類與金額' using errcode = 'check_violation';
    end if;
    v_cat    := (v_lines -> 0 ->> 'category_id')::uuid;
    v_amount := (select sum((l ->> 'amount')::bigint) from jsonb_array_elements(v_lines) l);
  end if;

  insert into public.recurring_rules as r (
    id, type, account_id, category_id, amount, note,
    freq, interval, weekdays, month_day, month_of_year, weekend_adjust,
    start_date, end_date, max_count
  ) values (
    v_id,
    p_rule ->> 'type',
    (p_rule ->> 'account_id')::uuid,
    v_cat,
    v_amount,
    coalesce(p_rule ->> 'note', ''),
    p_rule ->> 'freq',
    coalesce((p_rule ->> 'interval')::int, 1),
    v_wd,
    (p_rule ->> 'month_day')::smallint,
    (p_rule ->> 'month_of_year')::smallint,
    coalesce(p_rule ->> 'weekend_adjust', 'none'),
    (p_rule ->> 'start_date')::date,
    (p_rule ->> 'end_date')::date,
    (p_rule ->> 'max_count')::int
  )
  on conflict (id) do update set
    type           = excluded.type,
    account_id     = excluded.account_id,
    category_id    = excluded.category_id,
    amount         = excluded.amount,
    note           = excluded.note,
    freq           = excluded.freq,
    interval       = excluded.interval,
    weekdays       = excluded.weekdays,
    month_day      = excluded.month_day,
    month_of_year  = excluded.month_of_year,
    weekend_adjust = excluded.weekend_adjust,
    start_date     = excluded.start_date,
    end_date       = excluded.end_date,
    max_count      = excluded.max_count
  where r.user_id = auth.uid();

  if not found then
    raise exception '找不到這筆固定收支' using errcode = 'no_data_found';
  end if;

  -- 拆帳各行：整組換掉（不到 2 行＝一般規則）
  delete from public.recurring_rule_lines l where l.rule_id = v_id;
  if v_split then
    insert into public.recurring_rule_lines (rule_id, position, category_id, amount, note)
    select v_id, (x.ord - 1)::smallint, (x.l ->> 'category_id')::uuid, (x.l ->> 'amount')::bigint,
           btrim(coalesce(x.l ->> 'note', ''))
      from jsonb_array_elements(v_lines) with ordinality as x(l, ord);
  end if;

  foreach v_tag in array coalesce(p_tag_names, '{}') loop
    if trim(v_tag) <> '' then
      v_tag_ids := v_tag_ids || public.get_or_create_tag(v_tag);
    end if;
  end loop;

  delete from public.recurring_rule_tags
   where rule_id = v_id
     and not (tag_id = any (v_tag_ids));

  insert into public.recurring_rule_tags (rule_id, tag_id)
  select v_id, x from unnest(v_tag_ids) as x
  on conflict do nothing;

  perform public.generate_my_recurring();

  return v_id;
end;
$$;
revoke execute on function public.save_recurring_rule(jsonb, text[]) from public, anon;
grant execute on function public.save_recurring_rule(jsonb, text[]) to authenticated;


-- 5. 規則清單：最後多 lines ------------------------------------------------------
create or replace view public.recurring_rule_list
with (security_invoker = true) as
select r.*,
       public.rule_is_finished(r) as is_finished,
       case when public.rule_is_finished(r) then null
            else public.adjust_weekend(r.next_date, r.weekend_adjust) end as next_run_date,
       coalesce((select array_agg(rt.tag_id) from public.recurring_rule_tags rt where rt.rule_id = r.id), '{}') as tag_ids,
       coalesce((select jsonb_agg(jsonb_build_object('category_id', l.category_id, 'amount', l.amount, 'note', l.note)
                                  order by l.position)
                   from public.recurring_rule_lines l where l.rule_id = r.id), '[]'::jsonb) as lines
  from public.recurring_rules r;
grant select on public.recurring_rule_list to authenticated;


-- 6. 分類用量：規則數也算拆帳各行用到的 ------------------------------------------
create or replace view public.category_usage
with (security_invoker = true) as
select c.id,
       c.user_id,
       c.name,
       c.kind,
       c.is_active,
       c.sort_order,
       coalesce(u.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr
         where rr.category_id = c.id
            or exists (select 1 from public.recurring_rule_lines l where l.rule_id = rr.id and l.category_id = c.id)) as rule_count,
       c.icon,
       c.parent_id,
       c.color
  from public.categories c
  left join lateral (
    select count(*)::int as txn_count
      from public.transactions t
     where t.category_id = c.id
  ) u on true;


-- 7. 結構檢查：有規則（含拆帳各行）用到的大分類不能直接掛小分類 -------------------
create or replace function public.categories_tree_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_parent public.categories%rowtype;
begin
  if new.parent_id is not distinct from (case when tg_op = 'UPDATE' then old.parent_id end) then
    return new;
  end if;

  if auth.uid() is not null and not public.category_op_active() then
    raise exception '請在管理頁設定所屬分類' using errcode = 'check_violation';
  end if;

  if new.parent_id is null then
    return new;
  end if;

  select * into v_parent from public.categories c where c.id = new.parent_id;
  if v_parent.parent_id is not null then
    raise exception '分類只有兩層：「%」已經是小分類', v_parent.name using errcode = 'check_violation';
  end if;
  if v_parent.name = '其他' then
    raise exception '「其他」不能有小分類' using errcode = 'check_violation';
  end if;
  if new.name = '其他' then
    raise exception '「其他」不能成為小分類' using errcode = 'check_violation';
  end if;
  if tg_op = 'UPDATE' and exists (select 1 from public.categories c where c.parent_id = new.id) then
    raise exception '「%」底下有小分類，不能成為小分類', new.name using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.transactions t where t.category_id = new.parent_id)
     or exists (select 1 from public.recurring_rules r where r.category_id = new.parent_id)
     or exists (select 1 from public.recurring_rule_lines l where l.category_id = new.parent_id) then
    raise exception '「%」還有交易，請透過管理頁新增小分類', v_parent.name using errcode = 'check_violation';
  end if;
  return new;
end;
$$;


-- 8. 收回單層：規則的拆帳各行一起歸回大分類 ----------------------------------------
create or replace function public.collapse_category(p_parent_id uuid)
returns boolean
language plpgsql
set search_path = ''
as $$
declare
  v_parent public.categories%rowtype;
  v_other  uuid;
begin
  select * into v_parent from public.categories c
   where c.id = p_parent_id and c.user_id = auth.uid() for update;
  if not found or v_parent.parent_id is not null then
    return false;
  end if;
  -- 只剩一個小分類，且就是「其他X」
  if (select count(*) from public.categories c where c.parent_id = p_parent_id) <> 1 then
    return false;
  end if;
  select c.id into v_other from public.categories c
   where c.parent_id = p_parent_id and c.name = public.category_other_name(v_parent.name);
  if v_other is null then
    return false;
  end if;

  perform set_config('app.category_op', 'on', true);
  update public.categories c set parent_id = null where c.id = v_other;   -- 先讓大分類回到最底層
  update public.transactions t set category_id = p_parent_id
   where t.user_id = auth.uid() and t.category_id = v_other;
  update public.recurring_rules r set category_id = p_parent_id
   where r.user_id = auth.uid() and r.category_id = v_other;
  update public.recurring_rule_lines l set category_id = p_parent_id
   where l.user_id = auth.uid() and l.category_id = v_other;
  delete from public.categories c where c.id = v_other;
  return true;
end;
$$;


-- 9. 新增／編輯分類：第一次拆開大分類時，規則的拆帳各行也移到「其他X」 --------------
create or replace function public.save_category(p_category jsonb)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  v_id         uuid := nullif(p_category ->> 'id', '')::uuid;
  v_cur        public.categories%rowtype;
  v_is_new     boolean;
  v_kind       text;
  v_name       text;
  v_parent_id  uuid;
  v_old_parent uuid;
  v_parent     public.categories%rowtype;
  v_old_name   text;
  v_other_id   uuid;
  v_other_name text;
  v_txns       int := 0;
  v_rules      int := 0;
  v_split      jsonb;
  v_collapsed  jsonb;
begin
  if auth.uid() is null then
    raise exception '請先登入' using errcode = 'insufficient_privilege';
  end if;
  perform set_config('app.category_op', 'on', true);

  if v_id is not null then
    select * into v_cur from public.categories c
     where c.id = v_id and c.user_id = auth.uid() for update;
  end if;
  v_is_new := v_cur.id is null;

  if v_is_new then
    v_kind := p_category ->> 'kind';
    if v_kind is null or v_kind not in ('income', 'expense') then
      raise exception '請選擇收入或支出' using errcode = 'check_violation';
    end if;
    v_old_parent := null;
    v_parent_id := nullif(p_category ->> 'parent_id', '')::uuid;
  else
    v_kind := v_cur.kind;
    if p_category ? 'kind' and p_category ->> 'kind' is distinct from v_cur.kind then
      raise exception '分類建立後不能改收支' using errcode = 'check_violation';
    end if;
    v_old_parent := v_cur.parent_id;
    -- 「其他X」不能改名（還有其他小分類時才會存在）
    if v_cur.parent_id is not null and p_category ? 'name'
       and trim(p_category ->> 'name') is distinct from v_cur.name then
      select c.name into v_old_name from public.categories c where c.id = v_cur.parent_id;
      if v_cur.name = public.category_other_name(v_old_name) then
        raise exception '「%」不能改名', v_cur.name using errcode = 'check_violation';
      end if;
    end if;
    v_parent_id := case when p_category ? 'parent_id'
                        then nullif(p_category ->> 'parent_id', '')::uuid
                        else v_cur.parent_id end;
  end if;

  v_name := coalesce(nullif(trim(p_category ->> 'name'), ''), v_cur.name);
  if v_name is null then
    raise exception '請輸入名稱' using errcode = 'check_violation';
  end if;

  -- 換組（或新增在某個大分類底下）
  if v_parent_id is not null and v_parent_id is distinct from v_old_parent then
    select * into v_parent from public.categories c
     where c.id = v_parent_id and c.user_id = auth.uid() and c.kind = v_kind for update;
    if not found then
      raise exception '找不到所屬分類' using errcode = 'no_data_found';
    end if;
    if not v_is_new then
      -- 「其他X」在還有其他小分類時不能換組
      if v_old_parent is not null then
        select c.name into v_old_name from public.categories c where c.id = v_old_parent;
        if v_cur.name = public.category_other_name(v_old_name) then
          raise exception '「%」不能換組', v_cur.name using errcode = 'check_violation';
        end if;
      end if;
      if v_cur.name = '其他' and v_cur.parent_id is null then
        raise exception '「其他」不能成為小分類' using errcode = 'check_violation';
      end if;
    end if;

    -- 第一個小分類：先建「其他X」接收大分類原有的交易與固定收支
    if v_parent.parent_id is null and v_parent.name <> '其他'
       and not exists (select 1 from public.categories c where c.parent_id = v_parent.id) then
      v_other_name := public.category_other_name(v_parent.name);
      insert into public.categories (name, kind, sort_order, icon)
      values (v_other_name, v_kind, 99, v_parent.icon)
      returning id into v_other_id;

      update public.transactions t set category_id = v_other_id
       where t.user_id = auth.uid() and t.category_id = v_parent.id;
      get diagnostics v_txns = row_count;
      select count(*)::int into v_rules from public.recurring_rules r
       where r.user_id = auth.uid()
         and (r.category_id = v_parent.id
              or exists (select 1 from public.recurring_rule_lines l where l.rule_id = r.id and l.category_id = v_parent.id));
      update public.recurring_rule_lines l set category_id = v_other_id
       where l.user_id = auth.uid() and l.category_id = v_parent.id;
      update public.recurring_rules r set category_id = v_other_id
       where r.user_id = auth.uid() and r.category_id = v_parent.id;

      update public.categories c set parent_id = v_parent.id where c.id = v_other_id;

      if v_txns > 0 or v_rules > 0 then
        v_split := jsonb_build_object('other_id', v_other_id, 'other_name', v_other_name,
                                      'moved_txns', v_txns, 'moved_rules', v_rules);
      end if;
    end if;
  end if;

  if v_is_new then
    insert into public.categories (id, name, kind, parent_id, icon, color, sort_order)
    values (coalesce(v_id, gen_random_uuid()), v_name, v_kind, v_parent_id,
            nullif(p_category ->> 'icon', ''),
            nullif(p_category ->> 'color', ''),
            coalesce((p_category ->> 'sort_order')::int, 50))
    returning id into v_id;
  else
    update public.categories c
       set name       = v_name,
           parent_id  = v_parent_id,
           icon       = case when p_category ? 'icon' then nullif(p_category ->> 'icon', '') else c.icon end,
           color      = case when p_category ? 'color' then nullif(p_category ->> 'color', '') else c.color end,
           sort_order = coalesce((p_category ->> 'sort_order')::int, c.sort_order)
     where c.id = v_id;
  end if;

  -- 離開原本的大分類後，原大分類只剩「其他X」就收回
  if v_old_parent is not null and v_old_parent is distinct from v_parent_id then
    if public.collapse_category(v_old_parent) then
      v_collapsed := jsonb_build_object('parent_id', v_old_parent);
    end if;
  end if;

  return jsonb_build_object('id', v_id, 'split', v_split, 'collapsed', v_collapsed);
end;
$$;


-- 10. 刪除分類：規則的拆帳各行也改套「其他」／「其他X」，該規則加上同名標籤 -------------
create or replace function public.delete_category(p_id uuid)
returns table (moved_txns int, moved_rules int)
language plpgsql
set search_path = ''
as $$
declare
  v_cat    public.categories%rowtype;
  v_parent public.categories%rowtype;
  v_other  uuid;
  v_tag    uuid;
  v_txns   int := 0;
  v_rules  int := 0;
begin
  select * into v_cat
    from public.categories c
   where c.id = p_id and c.user_id = auth.uid()
     for update;
  if not found then
    raise exception '找不到這個分類' using errcode = 'no_data_found';
  end if;
  if v_cat.name = '其他' and v_cat.parent_id is null then
    raise exception '「其他」不能刪除' using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.categories c where c.parent_id = p_id) then
    raise exception '「%」還有小分類，請先刪除小分類', v_cat.name using errcode = 'check_violation';
  end if;
  perform set_config('app.category_op', 'on', true);

  if v_cat.parent_id is null then
    -- 同收支的「其他」；萬一不存在就補建
    select c.id into v_other
      from public.categories c
     where c.user_id = auth.uid() and c.kind = v_cat.kind and c.name = '其他' and c.parent_id is null;
    if v_other is null then
      insert into public.categories (name, kind, sort_order) values ('其他', v_cat.kind, 99)
      returning id into v_other;
    end if;
  else
    select * into v_parent from public.categories c where c.id = v_cat.parent_id for update;
    if v_cat.name = public.category_other_name(v_parent.name) then
      raise exception '「%」不能刪除', v_cat.name using errcode = 'check_violation';
    end if;
    -- 同大分類的「其他X」；萬一不存在就補建
    select c.id into v_other
      from public.categories c
     where c.parent_id = v_parent.id and c.name = public.category_other_name(v_parent.name);
    if v_other is null then
      insert into public.categories (name, kind, sort_order, icon, parent_id)
      values (public.category_other_name(v_parent.name), v_cat.kind, 99, v_parent.icon, v_parent.id)
      returning id into v_other;
    end if;
  end if;

  if exists (select 1 from public.transactions t where t.user_id = auth.uid() and t.category_id = p_id)
     or exists (select 1 from public.recurring_rules r where r.user_id = auth.uid() and r.category_id = p_id)
     or exists (select 1 from public.recurring_rule_lines l where l.user_id = auth.uid() and l.category_id = p_id) then
    v_tag := public.get_or_create_tag(v_cat.name);

    insert into public.transaction_tags (transaction_id, tag_id)
    select t.id, v_tag from public.transactions t
     where t.user_id = auth.uid() and t.category_id = p_id
    on conflict do nothing;

    update public.transactions t set category_id = v_other
     where t.user_id = auth.uid() and t.category_id = p_id;
    get diagnostics v_txns = row_count;

    select count(*)::int into v_rules from public.recurring_rules r
     where r.user_id = auth.uid()
       and (r.category_id = p_id
            or exists (select 1 from public.recurring_rule_lines l where l.rule_id = r.id and l.category_id = p_id));

    insert into public.recurring_rule_tags (rule_id, tag_id)
    select r.id, v_tag from public.recurring_rules r
     where r.user_id = auth.uid()
       and (r.category_id = p_id
            or exists (select 1 from public.recurring_rule_lines l where l.rule_id = r.id and l.category_id = p_id))
    on conflict do nothing;

    update public.recurring_rule_lines l set category_id = v_other
     where l.user_id = auth.uid() and l.category_id = p_id;
    update public.recurring_rules r set category_id = v_other
     where r.user_id = auth.uid() and r.category_id = p_id;
  end if;

  delete from public.categories c where c.id = p_id;

  if v_cat.parent_id is not null then
    perform public.collapse_category(v_cat.parent_id);
  end if;

  return query select v_txns, v_rules;
end;
$$;


-- 11. 儲存拆帳：來自固定收支的拆帳，新增的行也補上關聯 ------------------------------------
create or replace function public.save_split(p_split jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_split   uuid := coalesce((p_split ->> 'id')::uuid, gen_random_uuid());
  v_lines   jsonb := coalesce(p_split -> 'lines', '[]'::jsonb);
  v_n       int := jsonb_array_length(coalesce(p_split -> 'lines', '[]'::jsonb));
  v_line    jsonb;
  v_ids     uuid[] := '{}';
  v_id      uuid;
  v_i       int := 0;
  v_base    timestamptz := clock_timestamp();
  v_acc_cur text;
  v_main    text;
begin
  if v_n < 1 then
    raise exception '拆帳至少要一行' using errcode = 'check_violation';
  end if;

  select a.currency into v_acc_cur from public.accounts a
   where a.id = (p_split ->> 'account_id')::uuid and a.user_id = auth.uid();
  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
  if v_n > 1 and v_acc_cur is distinct from v_main then
    raise exception '拆帳目前只支援台幣帳戶' using errcode = 'check_violation';
  end if;

  -- 行 id 不能屬於別筆拆帳
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
      join public.transactions t on t.id = (l ->> 'id')::uuid
     where t.split_id is not null and t.split_id <> v_split
  ) then
    raise exception '這一行屬於另一筆拆帳' using errcode = 'check_violation';
  end if;

  for v_line in select value from jsonb_array_elements(v_lines) loop
    v_i := v_i + 1;
    v_id := coalesce((v_line ->> 'id')::uuid, gen_random_uuid());
    -- 新的一行：依序給 created_at，讓行的順序固定
    if not exists (select 1 from public.transactions t where t.id = v_id) then
      insert into public.transactions (id, date, type, account_id, category_id, amount, note, created_at)
      values (v_id, (p_split ->> 'date')::date, 'expense', (p_split ->> 'account_id')::uuid,
              (v_line ->> 'category_id')::uuid, (v_line ->> 'amount')::bigint,
              coalesce(p_split ->> 'note', ''), v_base + make_interval(secs => v_i / 1000000.0));
    end if;
    perform public.save_transaction(
      jsonb_build_object(
        'id', v_id,
        'date', p_split ->> 'date',
        'type', 'expense',
        'account_id', p_split ->> 'account_id',
        'category_id', v_line ->> 'category_id',
        'amount', v_line ->> 'amount',
        'note', coalesce(p_split ->> 'note', '')
      ),
      p_tag_names
    );
    -- 行備註：取消拆帳（只剩一行）時清空
    update public.transactions t
       set line_note = case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end
     where t.id = v_id and t.user_id = auth.uid()
       and t.line_note is distinct from case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end;
    v_ids := v_ids || v_id;
  end loop;

  delete from public.transactions t
   where t.split_id = v_split and t.user_id = auth.uid() and not (t.id = any (v_ids));

  if v_n = 1 then
    update public.transactions t set split_id = null
     where t.id = v_ids[1] and t.user_id = auth.uid() and t.split_id is not null;
    return null;
  end if;

  update public.transactions t set split_id = v_split
   where t.id = any (v_ids) and t.user_id = auth.uid() and t.split_id is distinct from v_split;

  -- 來自固定收支的拆帳：新增的行也補上同樣的關聯（清單不論顯示哪一行都有重複小圖示）
  update public.transactions t
     set recurring_rule_id = s.recurring_rule_id, occurrence_date = s.occurrence_date
    from (select x.recurring_rule_id, x.occurrence_date from public.transactions x
           where x.split_id = v_split and x.user_id = auth.uid() and x.recurring_rule_id is not null
           limit 1) s
   where t.split_id = v_split and t.user_id = auth.uid() and t.recurring_rule_id is null;
  return v_split;
end;
$$;
revoke execute on function public.save_split(jsonb, text[]) from public, anon;
grant execute on function public.save_split(jsonb, text[]) to authenticated;


-- =====================================================================
-- 20261208_foreign_split.sql
-- =====================================================================
-- 外幣刷卡也可以拆帳（需求 3.1；使用者 2026-12-08 提出：海外刷卡幫旅伴一起付，帳單上是一筆，記帳也要一筆）
--   例：Cube 刷 ¥6,000＝晚餐 ¥3,000＋代墊 ¥3,000。
--   1. save_split 多收 p_split.original_currency（null＝主幣別，跟原本一樣）。外幣時：
--      - 各行金額為原幣（lines[].original_amount），總額＝各行相加。
--      - 預估：整筆原幣算一次預估台幣，再依各行原幣比例分到各行（累計四捨五入，加總一定等於整筆預估）。
--        原幣與各行都沒變時沿用原本存的預估（預估存檔後不隨匯率變動，同一般外幣刷卡）。
--      - 回壓：p_split.amount（帳單上的實際台幣）依各行原幣比例分到各行；p_split.fee（手續費）全部算在第一行。
--        整筆一起回壓，不會一行已回壓、一行還在預估。
--      - 只限主幣別帳戶（信用卡）；外幣現金帳戶仍不能拆。
--   2. estimate_amount 的「最近一次回壓匯率」：那一筆是拆帳時，用整筆加總（實際台幣＋手續費）÷（原幣）計算，
--      避免小的一行四捨五入讓匯率偏掉。
--   3. 新函式 split_allocate(總額, 各行權重)：依比例分配，回傳各行金額（加總＝總額）。
--   4. 預估筆數（summarize_transactions、summarize_trip 的 estimated_count／excluded_count，
--      account_balances 的 pending_count／pending_unestimated_count）：拆帳整筆算一筆。
-- 不新增欄位；可重複執行。

-- 3. 依比例分配 -----------------------------------------------------------------
create or replace function public.split_allocate(p_total bigint, p_weights bigint[])
returns bigint[]
language plpgsql immutable
set search_path = ''
as $$
declare
  v_sum  numeric := 0;
  v_cum  numeric := 0;
  v_prev bigint := 0;
  v_cur  bigint;
  v_out  bigint[] := '{}';
  v_w    bigint;
begin
  if p_total is null or p_weights is null then
    return null;
  end if;
  select coalesce(sum(w), 0) into v_sum from unnest(p_weights) as w;
  if v_sum <= 0 then
    return null;
  end if;
  -- 累計四捨五入：第 i 行＝round(總額 × 前 i 行權重 ÷ 權重和) − round(總額 × 前 i−1 行 …)
  foreach v_w in array p_weights loop
    v_cum := v_cum + v_w;
    v_cur := round(p_total::numeric * v_cum / v_sum);
    v_out := v_out || (v_cur - v_prev);
    v_prev := v_cur;
  end loop;
  return v_out;
end;
$$;
revoke execute on function public.split_allocate(bigint, bigint[]) from public, anon;
grant execute on function public.split_allocate(bigint, bigint[]) to authenticated;


-- 2. 預估：最近一次回壓是拆帳時，用整筆計算匯率 ------------------------------------
create or replace function public.estimate_amount(p_currency text, p_original_amount bigint)
returns bigint
language plpgsql stable
set search_path = ''
as $$
declare
  v_paid     bigint;
  v_original bigint;
  v_split    uuid;
  v_rate     numeric;
  v_base     text;
  v_om       int;
  v_bm       int;
begin
  if p_currency is null or p_original_amount is null then
    return null;
  end if;

  select t.amount + coalesce(t.fee, 0), t.original_amount, t.split_id
    into v_paid, v_original, v_split
    from public.transactions t
   where t.user_id = auth.uid()
     and t.original_currency = p_currency
     and t.original_amount is not null
     and t.amount is not null
   order by t.settled_at desc nulls last, t.updated_at desc
   limit 1;

  if found then
    -- 拆帳：整筆加總（各行的四捨五入互相抵銷，手續費只在第一行也一併算進去）
    if v_split is not null then
      select sum(t.amount + coalesce(t.fee, 0)), sum(t.original_amount)
        into v_paid, v_original
        from public.transactions t
       where t.user_id = auth.uid() and t.split_id = v_split
         and t.original_currency = p_currency and t.amount is not null;
    end if;
    -- 同一幣別對，最小單位互相抵銷，直接比例換算
    return round(v_paid::numeric * p_original_amount / v_original);
  end if;

  select r.rate into v_rate
    from public.default_rates r
   where r.user_id = auth.uid() and r.currency = p_currency;

  if v_rate is null then
    return null;
  end if;

  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD')
    into v_base;
  select c.minor_unit into v_om from public.currencies c where c.code = p_currency;
  select c.minor_unit into v_bm from public.currencies c where c.code = v_base;

  return round(v_rate * p_original_amount / power(10, v_om) * power(10, v_bm));
end;
$$;


-- 1. 儲存拆帳：外幣刷卡 ------------------------------------------------------------
create or replace function public.save_split(p_split jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_split    uuid := coalesce((p_split ->> 'id')::uuid, gen_random_uuid());
  v_lines    jsonb := coalesce(p_split -> 'lines', '[]'::jsonb);
  v_n        int := jsonb_array_length(coalesce(p_split -> 'lines', '[]'::jsonb));
  v_line     jsonb;
  v_ids      uuid[] := '{}';
  v_id       uuid;
  v_i        int := 0;
  v_base     timestamptz := clock_timestamp();
  v_acc_cur  text;
  v_main     text;
  -- 外幣刷卡
  v_fcur     text := nullif(p_split ->> 'original_currency', '');
  v_orig     bigint[];   -- 各行原幣
  v_paid     bigint := (p_split ->> 'amount')::bigint;  -- 回壓：帳單上的實際台幣（null＝預估）
  v_fee      bigint := (p_split ->> 'fee')::bigint;
  v_amounts  bigint[];   -- 各行實際台幣
  v_est      bigint;
  v_ests     bigint[];
  v_old_sig  text;
  v_new_sig  text;
  v_old_est  bigint;
  v_old_ok   boolean;
begin
  if v_n < 1 then
    raise exception '拆帳至少要一行' using errcode = 'check_violation';
  end if;

  select a.currency into v_acc_cur from public.accounts a
   where a.id = (p_split ->> 'account_id')::uuid and a.user_id = auth.uid();
  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
  if v_n > 1 and v_acc_cur is distinct from v_main then
    raise exception '拆帳目前只支援台幣帳戶' using errcode = 'check_violation';
  end if;

  -- 行 id 不能屬於別筆拆帳
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
      join public.transactions t on t.id = (l ->> 'id')::uuid
     where t.split_id is not null and t.split_id <> v_split
  ) then
    raise exception '這一行屬於另一筆拆帳' using errcode = 'check_violation';
  end if;

  if v_fcur is not null then
    if v_fcur = v_acc_cur then
      raise exception '外幣消費的幣別不可與帳戶幣別相同' using errcode = 'check_violation';
    end if;
    select array_agg((l ->> 'original_amount')::bigint order by o) into v_orig
      from jsonb_array_elements(v_lines) with ordinality as x(l, o);
    if exists (select 1 from unnest(v_orig) w where w is null or w <= 0) then
      raise exception '每一行的外幣金額都必須大於 0' using errcode = 'check_violation';
    end if;
    if v_paid is null and v_fee is not null then
      raise exception '請先填實際金額，再填手續費' using errcode = 'check_violation';
    end if;
    if v_paid is not null then
      v_amounts := public.split_allocate(v_paid, v_orig);
      if exists (select 1 from unnest(v_amounts) a where a <= 0) then
        raise exception '實際金額太小，無法分到每一行' using errcode = 'check_violation';
      end if;
    else
      -- 預估：原幣與各行都沒變時沿用原本存的預估
      select string_agg(t.id::text || ':' || t.original_amount || ':' || t.original_currency, ',' order by t.id::text),
             sum(t.estimated_amount),
             bool_and(t.amount is null and t.estimated_amount is not null)
        into v_old_sig, v_old_est, v_old_ok
        from public.transactions t
       where t.split_id = v_split and t.user_id = auth.uid();
      select string_agg((l ->> 'id') || ':' || (l ->> 'original_amount') || ':' || v_fcur, ',' order by l ->> 'id')
        into v_new_sig
        from jsonb_array_elements(v_lines) l;
      v_est := case when v_old_ok and v_old_sig = v_new_sig then v_old_est
                    else public.estimate_amount(v_fcur, (select sum(w) from unnest(v_orig) w)::bigint) end;
      v_ests := public.split_allocate(v_est, v_orig);
    end if;
  end if;

  for v_line in select value from jsonb_array_elements(v_lines) loop
    v_i := v_i + 1;
    v_id := coalesce((v_line ->> 'id')::uuid, gen_random_uuid());
    -- 新的一行：依序給 created_at，讓行的順序固定
    if not exists (select 1 from public.transactions t where t.id = v_id) then
      insert into public.transactions (id, date, type, account_id, category_id, amount, original_amount, original_currency, note, created_at)
      values (v_id, (p_split ->> 'date')::date, 'expense', (p_split ->> 'account_id')::uuid,
              (v_line ->> 'category_id')::uuid,
              case when v_fcur is null then (v_line ->> 'amount')::bigint else v_amounts[v_i] end,
              v_orig[v_i], v_fcur,
              coalesce(p_split ->> 'note', ''), v_base + make_interval(secs => v_i / 1000000.0));
    end if;
    perform public.save_transaction(
      jsonb_build_object(
        'id', v_id,
        'date', p_split ->> 'date',
        'type', 'expense',
        'account_id', p_split ->> 'account_id',
        'category_id', v_line ->> 'category_id',
        'amount', case when v_fcur is null then (v_line ->> 'amount')::bigint else v_amounts[v_i] end,
        'original_amount', v_orig[v_i],
        'original_currency', v_fcur,
        -- 手續費全部算在第一行
        'fee', case when v_fcur is not null and v_paid is not null and v_i = 1 then v_fee end,
        'note', coalesce(p_split ->> 'note', '')
      ),
      p_tag_names
    );
    -- 行備註：取消拆帳（只剩一行）時清空
    update public.transactions t
       set line_note = case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end
     where t.id = v_id and t.user_id = auth.uid()
       and t.line_note is distinct from case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end;
    -- 預估：依比例分到各行（觸發器只在原幣改變時重算，這裡直接寫入不會被蓋掉）
    if v_fcur is not null and v_paid is null and v_ests is not null then
      update public.transactions t set estimated_amount = v_ests[v_i]
       where t.id = v_id and t.user_id = auth.uid() and t.estimated_amount is distinct from v_ests[v_i];
    end if;
    v_ids := v_ids || v_id;
  end loop;

  delete from public.transactions t
   where t.split_id = v_split and t.user_id = auth.uid() and not (t.id = any (v_ids));

  if v_n = 1 then
    update public.transactions t set split_id = null
     where t.id = v_ids[1] and t.user_id = auth.uid() and t.split_id is not null;
    return null;
  end if;

  update public.transactions t set split_id = v_split
   where t.id = any (v_ids) and t.user_id = auth.uid() and t.split_id is distinct from v_split;

  -- 來自固定收支的拆帳：新增的行也補上同樣的關聯（清單不論顯示哪一行都有重複小圖示）
  update public.transactions t
     set recurring_rule_id = s.recurring_rule_id, occurrence_date = s.occurrence_date
    from (select x.recurring_rule_id, x.occurrence_date from public.transactions x
           where x.split_id = v_split and x.user_id = auth.uid() and x.recurring_rule_id is not null
           limit 1) s
   where t.split_id = v_split and t.user_id = auth.uid() and t.recurring_rule_id is null;
  return v_split;
end;
$$;
revoke execute on function public.save_split(jsonb, text[]) from public, anon;
grant execute on function public.save_split(jsonb, text[]) to authenticated;


-- 4. 「含 N 筆預估」「另有 N 筆預估」：拆帳整筆算一筆（原本以行計，外幣刷卡拆兩行會算成 2 筆）-----------
--   只改計數，其餘與原本相同（由 schema.sql 取出最後一版再修改）。
create or replace function public.summarize_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  income          bigint,
  expense         bigint,
  net             bigint,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  ),
  f as (
    select t.type, t.counted_amount, t.is_pending, t.estimated_amount, coalesce(t.split_id, t.id) as one
      from public.filter_transactions(p_from, p_to, p_account_id, p_types, p_category_ids,
                                      p_tag_ids, p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      join scope sc on sc.currency = a.currency
      left join public.categories c on c.id = t.category_id
     where t.type <> 'transfer'
       and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
  ),
  s as (
    select coalesce(sum(counted_amount) filter (where type = 'income'), 0)::bigint  as income,
           coalesce(sum(counted_amount) filter (where type = 'expense'), 0)::bigint as expense,
           (count(distinct one) filter (where is_pending and estimated_amount is not null))::int as estimated_count,
           (count(distinct one) filter (where is_pending and estimated_amount is null))::int as excluded_count
      from f
  )
  select sc.currency, s.income, s.expense, s.income - s.expense, s.estimated_count, s.excluded_count
    from scope sc cross join s
$$;

create or replace function public.summarize_trip(
  p_tag_id       uuid,
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_category_ids uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  expense         bigint,
  converted       bigint,
  rate            numeric,
  rate_source     text,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with base as (
    select coalesce(
      (select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD'
    ) as code
  ),
  e as (
    select a.currency as cur, t.counted_amount, t.is_pending, t.estimated_amount, coalesce(t.split_id, t.id) as one
      from public.filter_transactions(p_from, p_to, p_account_id, array['expense'], p_category_ids,
                                      array[p_tag_id], p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      left join public.categories c on c.id = t.category_id
     where public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name)
  ),
  g as (
    select e.cur,
           coalesce(sum(e.counted_amount), 0)::bigint                                       as expense,
           (count(distinct e.one) filter (where e.is_pending and e.estimated_amount is not null))::int   as estimated_count,
           (count(distinct e.one) filter (where e.is_pending and e.estimated_amount is null))::int       as excluded_count
      from e
     group by e.cur
  ),
  x as (
    select ta.currency as cur, sum(t.amount)::numeric as paid, sum(t.to_amount)::numeric as got
      from public.transactions t
      join public.transaction_tags tt on tt.transaction_id = t.id and tt.tag_id = p_tag_id
      join public.accounts fa on fa.id = t.account_id
      join public.accounts ta on ta.id = t.to_account_id
      cross join base b
     where t.user_id = auth.uid()
       and t.type = 'transfer'
       and fa.currency = b.code
       and ta.currency <> b.code
     group by ta.currency
  )
  select g.cur,
         g.expense,
         case
           when g.cur = b.code then g.expense
           when x.got > 0 then round(g.expense * x.paid / x.got)::bigint
           when r.rate is not null then round(r.rate * g.expense / power(10::numeric, cf.minor_unit) * power(10::numeric, cb.minor_unit))::bigint
         end,
         case
           when g.cur = b.code then 1::numeric
           when x.got > 0 then round(x.paid / x.got * power(10::numeric, cf.minor_unit) / power(10::numeric, cb.minor_unit), 4)
           else r.rate
         end,
         case
           when g.cur = b.code then 'base'
           when x.got > 0 then 'exchange'
           when r.rate is not null then 'default'
         end,
         g.estimated_count,
         g.excluded_count
    from g
   cross join base b
    left join x on x.cur = g.cur
    left join public.default_rates r on r.user_id = auth.uid() and r.currency = g.cur
    left join public.currencies cf on cf.code = g.cur
    left join public.currencies cb on cb.code = b.code
   order by (g.cur = b.code) desc, g.cur
$$;

create or replace view public.account_balances
with (security_invoker = true) as
select a.id,
       a.user_id,
       a.name,
       a.type,
       a.currency,
       a.is_active,
       a.sort_order,
       a.initial_balance,
       a.initial_balance + coalesce(o.delta, 0) + coalesce(i.delta, 0) as balance,
       coalesce(o.pending_count, 0)             as pending_count,
       coalesce(o.pending_unestimated_count, 0) as pending_unestimated_count,
       coalesce(o.txn_count, 0) + coalesce(i.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr where rr.account_id = a.id) as rule_count,
       a.statement_day
  from public.accounts a
  left join lateral (
    select sum(case t.type
                 when 'income'   then  t.counted_amount
                 when 'expense'  then -t.counted_amount
                 when 'transfer' then -t.amount
               end)::bigint as delta,
           (count(distinct coalesce(t.split_id, t.id)) filter (where t.is_pending))::int as pending_count,
           (count(distinct coalesce(t.split_id, t.id)) filter (where t.is_pending and t.estimated_amount is null))::int as pending_unestimated_count,
           count(*)::int as txn_count
      from public.transactions t
     where t.account_id = a.id
  ) o on true
  left join lateral (
    select sum(t.to_amount)::bigint as delta,
           count(*)::int as txn_count
      from public.transactions t
     where t.to_account_id = a.id
  ) i on true;


-- =====================================================================
-- 20261208_foreign_cash_split.sql
-- =====================================================================
-- 外幣現金帳戶也可以拆帳（需求 3.1；使用者 2026-12-08 提出，接在 20261208_foreign_split 之後）
--   例：日幣現金錢包付 ¥6,000＝晚餐 ¥3,000＋代墊 ¥3,000。各行金額為帳戶幣別（日圓），沒有預估與回壓。
--   save_split 拿掉「只限主幣別帳戶」的限制；外幣刷卡（original_currency）仍不能是帳戶本身的幣別（觸發器檢查）。
--   固定收支的拆帳規則仍只限主幣別帳戶（save_recurring_rule 不變）。
-- 不新增欄位；可重複執行。

create or replace function public.save_split(p_split jsonb, p_tag_names text[] default '{}')
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_split    uuid := coalesce((p_split ->> 'id')::uuid, gen_random_uuid());
  v_lines    jsonb := coalesce(p_split -> 'lines', '[]'::jsonb);
  v_n        int := jsonb_array_length(coalesce(p_split -> 'lines', '[]'::jsonb));
  v_line     jsonb;
  v_ids      uuid[] := '{}';
  v_id       uuid;
  v_i        int := 0;
  v_base     timestamptz := clock_timestamp();
  v_acc_cur  text;
  v_main     text;
  -- 外幣刷卡
  v_fcur     text := nullif(p_split ->> 'original_currency', '');
  v_orig     bigint[];   -- 各行原幣
  v_paid     bigint := (p_split ->> 'amount')::bigint;  -- 回壓：帳單上的實際台幣（null＝預估）
  v_fee      bigint := (p_split ->> 'fee')::bigint;
  v_amounts  bigint[];   -- 各行實際台幣
  v_est      bigint;
  v_ests     bigint[];
  v_old_sig  text;
  v_new_sig  text;
  v_old_est  bigint;
  v_old_ok   boolean;
begin
  if v_n < 1 then
    raise exception '拆帳至少要一行' using errcode = 'check_violation';
  end if;

  select a.currency into v_acc_cur from public.accounts a
   where a.id = (p_split ->> 'account_id')::uuid and a.user_id = auth.uid();
  select coalesce((select s.base_currency from public.settings s where s.user_id = auth.uid()), 'TWD') into v_main;
  -- 外幣現金帳戶也可以拆（2026-12-08）：各行金額為帳戶幣別（例：日幣錢包填日圓）
  if v_acc_cur is null then
    raise exception '找不到這個帳戶' using errcode = 'check_violation';
  end if;

  -- 行 id 不能屬於別筆拆帳
  if exists (
    select 1 from jsonb_array_elements(v_lines) l
      join public.transactions t on t.id = (l ->> 'id')::uuid
     where t.split_id is not null and t.split_id <> v_split
  ) then
    raise exception '這一行屬於另一筆拆帳' using errcode = 'check_violation';
  end if;

  if v_fcur is not null then
    if v_fcur = v_acc_cur then
      raise exception '外幣消費的幣別不可與帳戶幣別相同' using errcode = 'check_violation';
    end if;
    select array_agg((l ->> 'original_amount')::bigint order by o) into v_orig
      from jsonb_array_elements(v_lines) with ordinality as x(l, o);
    if exists (select 1 from unnest(v_orig) w where w is null or w <= 0) then
      raise exception '每一行的外幣金額都必須大於 0' using errcode = 'check_violation';
    end if;
    if v_paid is null and v_fee is not null then
      raise exception '請先填實際金額，再填手續費' using errcode = 'check_violation';
    end if;
    if v_paid is not null then
      v_amounts := public.split_allocate(v_paid, v_orig);
      if exists (select 1 from unnest(v_amounts) a where a <= 0) then
        raise exception '實際金額太小，無法分到每一行' using errcode = 'check_violation';
      end if;
    else
      -- 預估：原幣與各行都沒變時沿用原本存的預估
      select string_agg(t.id::text || ':' || t.original_amount || ':' || t.original_currency, ',' order by t.id::text),
             sum(t.estimated_amount),
             bool_and(t.amount is null and t.estimated_amount is not null)
        into v_old_sig, v_old_est, v_old_ok
        from public.transactions t
       where t.split_id = v_split and t.user_id = auth.uid();
      select string_agg((l ->> 'id') || ':' || (l ->> 'original_amount') || ':' || v_fcur, ',' order by l ->> 'id')
        into v_new_sig
        from jsonb_array_elements(v_lines) l;
      v_est := case when v_old_ok and v_old_sig = v_new_sig then v_old_est
                    else public.estimate_amount(v_fcur, (select sum(w) from unnest(v_orig) w)::bigint) end;
      v_ests := public.split_allocate(v_est, v_orig);
    end if;
  end if;

  for v_line in select value from jsonb_array_elements(v_lines) loop
    v_i := v_i + 1;
    v_id := coalesce((v_line ->> 'id')::uuid, gen_random_uuid());
    -- 新的一行：依序給 created_at，讓行的順序固定
    if not exists (select 1 from public.transactions t where t.id = v_id) then
      insert into public.transactions (id, date, type, account_id, category_id, amount, original_amount, original_currency, note, created_at)
      values (v_id, (p_split ->> 'date')::date, 'expense', (p_split ->> 'account_id')::uuid,
              (v_line ->> 'category_id')::uuid,
              case when v_fcur is null then (v_line ->> 'amount')::bigint else v_amounts[v_i] end,
              v_orig[v_i], v_fcur,
              coalesce(p_split ->> 'note', ''), v_base + make_interval(secs => v_i / 1000000.0));
    end if;
    perform public.save_transaction(
      jsonb_build_object(
        'id', v_id,
        'date', p_split ->> 'date',
        'type', 'expense',
        'account_id', p_split ->> 'account_id',
        'category_id', v_line ->> 'category_id',
        'amount', case when v_fcur is null then (v_line ->> 'amount')::bigint else v_amounts[v_i] end,
        'original_amount', v_orig[v_i],
        'original_currency', v_fcur,
        -- 手續費全部算在第一行
        'fee', case when v_fcur is not null and v_paid is not null and v_i = 1 then v_fee end,
        'note', coalesce(p_split ->> 'note', '')
      ),
      p_tag_names
    );
    -- 行備註：取消拆帳（只剩一行）時清空
    update public.transactions t
       set line_note = case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end
     where t.id = v_id and t.user_id = auth.uid()
       and t.line_note is distinct from case when v_n > 1 then btrim(coalesce(v_line ->> 'note', '')) else '' end;
    -- 預估：依比例分到各行（觸發器只在原幣改變時重算，這裡直接寫入不會被蓋掉）
    if v_fcur is not null and v_paid is null and v_ests is not null then
      update public.transactions t set estimated_amount = v_ests[v_i]
       where t.id = v_id and t.user_id = auth.uid() and t.estimated_amount is distinct from v_ests[v_i];
    end if;
    v_ids := v_ids || v_id;
  end loop;

  delete from public.transactions t
   where t.split_id = v_split and t.user_id = auth.uid() and not (t.id = any (v_ids));

  if v_n = 1 then
    update public.transactions t set split_id = null
     where t.id = v_ids[1] and t.user_id = auth.uid() and t.split_id is not null;
    return null;
  end if;

  update public.transactions t set split_id = v_split
   where t.id = any (v_ids) and t.user_id = auth.uid() and t.split_id is distinct from v_split;

  -- 來自固定收支的拆帳：新增的行也補上同樣的關聯（清單不論顯示哪一行都有重複小圖示）
  update public.transactions t
     set recurring_rule_id = s.recurring_rule_id, occurrence_date = s.occurrence_date
    from (select x.recurring_rule_id, x.occurrence_date from public.transactions x
           where x.split_id = v_split and x.user_id = auth.uid() and x.recurring_rule_id is not null
           limit 1) s
   where t.split_id = v_split and t.user_id = auth.uid() and t.recurring_rule_id is null;
  return v_split;
end;
$$;
revoke execute on function public.save_split(jsonb, text[]) from public, anon;
grant execute on function public.save_split(jsonb, text[]) to authenticated;


-- =====================================================================
-- 20261223_balance_check.sql
-- =====================================================================
-- 校正餘額（需求 3.2；使用者 2026-12-23 提出）
--   輸入帳戶現在的實際金額，差額自動記成一筆「漏記」（少錢＝支出、多錢＝收入），之後補記舊帳時自動重算。
--   規則：
--     - 校正當天記的 opening_balance＝「校正日一開始（不含當天交易）應有的餘額」，之後固定不變。
--       漏記金額＝opening_balance −（校正日之前所有交易推導的餘額），所以補記、修改、刪除校正日之前的交易都會自動重算。
--     - 校正日當天與之後的交易一律算「校正之後」，不影響漏記。
--     - 差額為 0 時沒有漏記交易，只留下校正日期。
--     - uncounted：不計入收支（合計、統計、趨勢都不含；餘額照算）。由使用者每次自己勾，沒有第一次的特例。
--     - 信用卡不能校正（帳單一筆對一筆，用「上期帳單」核對）。
--     - 同一帳戶同一天只有一筆校正，再校正一次會覆蓋。
--   「漏記」分類（支出、收入各一個）第一次用到時建立；不能刪除、改名、有小分類（同「其他」）。
-- 只新增資料表與欄位，不改既有交易。可重複執行。

-- 1. 資料表與欄位 ----------------------------------------------------------
create table if not exists public.balance_checks (
  id              uuid primary key default gen_random_uuid(),
  user_id         uuid not null default auth.uid() references auth.users (id) on delete cascade,
  account_id      uuid not null,
  date            date not null,
  opening_balance bigint not null,          -- 校正日一開始（不含當天交易）應有的餘額，帳戶幣別最小單位
  uncounted       boolean not null default false,
  created_at      timestamptz not null default now(),
  unique (id, user_id),
  unique (account_id, date),
  foreign key (account_id, user_id) references public.accounts (id, user_id) on delete cascade
);

alter table public.transactions add column if not exists balance_check_id uuid;
alter table public.transactions add column if not exists uncounted boolean not null default false;

do $$
begin
  if not exists (select 1 from pg_constraint where conname = 'transactions_balance_check_fk') then
    alter table public.transactions
      add constraint transactions_balance_check_fk
      foreign key (balance_check_id, user_id) references public.balance_checks (id, user_id) on delete cascade;
  end if;
end;
$$;
create unique index if not exists transactions_balance_check_uniq
  on public.transactions (balance_check_id) where balance_check_id is not null;

alter table public.balance_checks enable row level security;
drop policy if exists own_balance_checks on public.balance_checks;
create policy own_balance_checks on public.balance_checks
  for all to authenticated using (user_id = (select auth.uid())) with check (user_id = (select auth.uid()));
revoke all on public.balance_checks from anon, authenticated;
grant select, insert, update, delete on public.balance_checks to authenticated;


-- 2. 某天結束時的餘額（含當天；預估中的外幣刷卡以預估值計入，同 account_balances） ----------
create or replace function public.balance_on(p_account_id uuid, p_date date)
returns bigint
language sql stable
set search_path = ''
as $$
  select (a.initial_balance
    + coalesce((select sum(case t.type when 'income' then t.counted_amount
                                       when 'expense' then -t.counted_amount
                                       else -t.amount end)
                  from public.transactions t where t.account_id = a.id and t.date <= p_date), 0)
    + coalesce((select sum(t.to_amount)
                  from public.transactions t where t.to_account_id = a.id and t.date <= p_date), 0))::bigint
    from public.accounts a where a.id = p_account_id
$$;


-- 3. 依校正紀錄更新它的漏記交易 ----------------------------------------------
create or replace function public.apply_balance_check(p_id uuid)
returns void
language plpgsql
set search_path = ''
as $$
declare
  c       public.balance_checks%rowtype;
  t       public.transactions%rowtype;
  v_diff  bigint;
  v_kind  text;
  v_cat   uuid;
begin
  select * into c from public.balance_checks b where b.id = p_id for update;
  if not found then return; end if;

  v_diff := c.opening_balance - public.balance_on(c.account_id, c.date - 1);
  select * into t from public.transactions x where x.balance_check_id = c.id;

  if v_diff = 0 then
    if t.id is not null then
      delete from public.transactions x where x.id = t.id;
    end if;
    return;
  end if;

  v_kind := case when v_diff > 0 then 'income' else 'expense' end;
  if t.id is not null and t.type = v_kind and t.amount = abs(v_diff) and t.uncounted = c.uncounted then
    return;
  end if;

  select x.id into v_cat from public.categories x
   where x.user_id = c.user_id and x.kind = v_kind and x.name = '漏記';
  if v_cat is null then
    insert into public.categories (user_id, name, kind, sort_order)
    values (c.user_id, '漏記', v_kind, 98) returning id into v_cat;
  end if;

  if t.id is null then
    insert into public.transactions (user_id, date, type, account_id, category_id, amount, balance_check_id, uncounted)
    values (c.user_id, c.date, v_kind, c.account_id, v_cat, abs(v_diff), c.id, c.uncounted);
  else
    update public.transactions x
       set type = v_kind, category_id = v_cat, amount = abs(v_diff), uncounted = c.uncounted
     where x.id = t.id;
  end if;
end;
$$;

-- 某帳戶在 p_after 之後的所有校正，依日期重算（前一次的漏記會影響後一次）
create or replace function public.sync_balance_checks(p_account_id uuid, p_after date)
returns void
language plpgsql
set search_path = ''
as $$
declare
  v_id uuid;
begin
  for v_id in
    select b.id from public.balance_checks b
     where b.account_id = p_account_id and b.date > p_after order by b.date
  loop
    perform public.apply_balance_check(v_id);
  end loop;
end;
$$;


-- 4. 觸發器：交易、帳戶初始餘額、校正紀錄變動時重算 --------------------------------
create or replace function public.transactions_sync_balance_checks()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_acc uuid;
begin
  -- 帳號刪除時的連帶刪除沒有 auth.uid()，不需要重算
  if tg_op = 'DELETE' and auth.uid() is null then
    return null;
  end if;
  if tg_op in ('UPDATE', 'DELETE') then
    foreach v_acc in array array_remove(array[old.account_id, old.to_account_id], null) loop
      perform public.sync_balance_checks(v_acc, old.date);
    end loop;
  end if;
  if tg_op in ('INSERT', 'UPDATE') then
    foreach v_acc in array array_remove(array[new.account_id, new.to_account_id], null) loop
      perform public.sync_balance_checks(v_acc, new.date);
    end loop;
  end if;
  return null;
end;
$$;
drop trigger if exists transactions_sync_balance_checks on public.transactions;
create trigger transactions_sync_balance_checks
  after insert or delete or update of date, type, account_id, to_account_id, amount, to_amount, fee,
                                      estimated_amount, original_amount, original_currency
  on public.transactions
  for each row execute function public.transactions_sync_balance_checks();

create or replace function public.accounts_sync_balance_checks()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.currency is distinct from old.currency then
    -- 只有沒有交易的帳戶能改幣別；舊幣別的校正沒有意義
    delete from public.balance_checks b where b.account_id = new.id;
  elsif new.initial_balance is distinct from old.initial_balance then
    perform public.sync_balance_checks(new.id, '-infinity'::date);
  end if;
  return null;
end;
$$;
drop trigger if exists accounts_sync_balance_checks on public.accounts;
create trigger accounts_sync_balance_checks
  after update of initial_balance, currency on public.accounts
  for each row execute function public.accounts_sync_balance_checks();

create or replace function public.balance_checks_after_write()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  perform public.apply_balance_check(new.id);
  return null;
end;
$$;
drop trigger if exists balance_checks_after_write on public.balance_checks;
create trigger balance_checks_after_write
  after insert or update on public.balance_checks
  for each row execute function public.balance_checks_after_write();


-- 5. 校正（前端呼叫） ---------------------------------------------------------
--   p_actual：帳戶現在的實際金額（最小單位，可為負）；p_date：使用者當地的今天
create or replace function public.save_balance_check(
  p_account_id uuid, p_actual bigint, p_date date, p_uncounted boolean default false)
returns uuid
language plpgsql
set search_path = ''
as $$
declare
  v_type  text;
  v_today bigint;   -- 當天已記的交易（不含漏記）
  v_id    uuid;
begin
  if p_actual is null or p_date is null then
    raise exception '請輸入實際金額' using errcode = 'check_violation';
  end if;
  select a.type into v_type from public.accounts a
   where a.id = p_account_id and a.user_id = auth.uid() for update;
  if v_type is null then
    raise exception '找不到這個帳戶' using errcode = 'check_violation';
  end if;
  if v_type = 'credit_card' then
    raise exception '信用卡請用「上期帳單」核對' using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.balance_checks b where b.account_id = p_account_id and b.date > p_date) then
    raise exception '這個帳戶之後已經校正過' using errcode = 'check_violation';
  end if;

  select coalesce(sum(case
           when t.to_account_id = p_account_id then t.to_amount
           when t.type = 'income' then t.counted_amount
           when t.type = 'expense' then -t.counted_amount
           else -t.amount end), 0)
    into v_today
    from public.transactions t
   where t.date = p_date and t.balance_check_id is null
     and (t.account_id = p_account_id or t.to_account_id = p_account_id);

  insert into public.balance_checks (account_id, date, opening_balance, uncounted)
  values (p_account_id, p_date, p_actual - v_today, coalesce(p_uncounted, false))
  on conflict (account_id, date) do update
     set opening_balance = excluded.opening_balance, uncounted = excluded.uncounted
  returning id into v_id;
  return v_id;
end;
$$;


-- 6. 不計入收支的漏記：合計與統計都不含；「漏記」分類保護；帳戶清單多回傳上次校正日 ------------
create or replace function public.summarize_transactions(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_types        text[]  default null,
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  currency        text,
  income          bigint,
  expense         bigint,
  net             bigint,
  estimated_count int,
  excluded_count  int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  ),
  f as (
    select t.type, t.counted_amount, t.is_pending, t.estimated_amount, coalesce(t.split_id, t.id) as one
      from public.filter_transactions(p_from, p_to, p_account_id, p_types, p_category_ids,
                                      p_tag_ids, p_pending_only, p_keyword) t
      join public.accounts a on a.id = t.account_id
      join scope sc on sc.currency = a.currency
      left join public.categories c on c.id = t.category_id
     where t.type <> 'transfer'
       and not t.uncounted
       and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
  ),
  s as (
    select coalesce(sum(counted_amount) filter (where type = 'income'), 0)::bigint  as income,
           coalesce(sum(counted_amount) filter (where type = 'expense'), 0)::bigint as expense,
           (count(distinct one) filter (where is_pending and estimated_amount is not null))::int as estimated_count,
           (count(distinct one) filter (where is_pending and estimated_amount is null))::int as excluded_count
      from f
  )
  select sc.currency, s.income, s.expense, s.income - s.expense, s.estimated_count, s.excluded_count
    from scope sc cross join s
$$;


create or replace function public.summarize_by_category(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  category_id     uuid,
  total           bigint,
  txn_count       int,
  estimated_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select t.category_id,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(*)::int,
         (count(*) filter (where t.is_pending and t.estimated_amount is not null))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where not t.uncounted
     and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
   group by t.category_id
   order by 2 desc
$$;


create or replace function public.summarize_by_period(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null,
  p_bucket       text    default 'day'
)
returns table (
  bucket    date,
  total     bigint,
  txn_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select date_trunc(case when p_bucket in ('day', 'month', 'year') then p_bucket else 'day' end, t.date)::date,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(distinct coalesce(t.split_id, t.id))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where not t.uncounted
     and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
   group by 1
   order by 1
$$;


create or replace function public.summarize_by_tag(
  p_from         date    default null,
  p_to           date    default null,
  p_account_id   uuid    default null,
  p_kind         text    default 'expense',
  p_category_ids uuid[]  default null,
  p_tag_ids      uuid[]  default null,
  p_pending_only boolean default false,
  p_keyword      text    default null
)
returns table (
  tag_id    uuid,
  total     bigint,
  txn_count int
)
language sql stable
set search_path = ''
as $$
  with scope as (
    select coalesce(
      (select a.currency from public.accounts a where a.id = p_account_id),
      (select s.base_currency from public.settings s where s.user_id = auth.uid()),
      'TWD'
    ) as currency
  )
  select tt.tag_id,
         coalesce(sum(t.counted_amount), 0)::bigint,
         count(distinct coalesce(t.split_id, t.id))::int
    from public.filter_transactions(p_from, p_to, p_account_id, array[p_kind], p_category_ids,
                                    p_tag_ids, p_pending_only, p_keyword) t
    join public.transaction_tags tt on tt.transaction_id = t.id
    join public.accounts a on a.id = t.account_id
    join scope sc on sc.currency = a.currency
    left join public.categories c on c.id = t.category_id
   where not t.uncounted
     and (public.advance_counted(p_account_id, p_category_ids) or not public.is_advance_name(c.name))
   group by tt.tag_id
   order by 2 desc
$$;


create or replace function public.recent_categories(p_kind text, p_limit int default 5)
returns table (category_id uuid, last_used_at timestamptz)
language sql
stable
set search_path = ''
as $$
  select t.category_id, max(t.created_at) as last_used_at
    from public.transactions t
   where t.user_id = auth.uid()
     and t.type = p_kind
     and t.category_id is not null
     and t.occurrence_date is null
     and t.balance_check_id is null
   group by t.category_id
   order by max(t.created_at) desc
   limit greatest(1, least(coalesce(p_limit, 5), 20))
$$;


create or replace function public.categories_protect_other()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_parent_name text;
begin
  if auth.uid() is null then
    return coalesce(new, old);
  end if;

  if tg_op = 'DELETE' then
    if old.name in ('其他', '漏記') and old.parent_id is null then
      raise exception '「%」不能刪除', old.name using errcode = 'check_violation';
    end if;
    -- 小分類的刪除要經過 delete_category（搬移交易、收回單層）
    if old.parent_id is not null and not public.category_op_active() then
      raise exception '請在管理頁刪除小分類' using errcode = 'check_violation';
    end if;
    return old;
  end if;

  if old.name in ('其他', '漏記') and old.parent_id is null and new.name is distinct from old.name then
    raise exception '「%」不能改名', old.name using errcode = 'check_violation';
  end if;
  if old.parent_id is not null and new.name is distinct from old.name and not public.category_op_active() then
    select c.name into v_parent_name from public.categories c where c.id = old.parent_id;
    if old.name = public.category_other_name(v_parent_name) then
      raise exception '「%」不能改名', old.name using errcode = 'check_violation';
    end if;
  end if;
  return new;
end;
$$;


create or replace function public.categories_tree_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_parent public.categories%rowtype;
begin
  if new.parent_id is not distinct from (case when tg_op = 'UPDATE' then old.parent_id end) then
    return new;
  end if;

  if auth.uid() is not null and not public.category_op_active() then
    raise exception '請在管理頁設定所屬分類' using errcode = 'check_violation';
  end if;

  if new.parent_id is null then
    return new;
  end if;

  select * into v_parent from public.categories c where c.id = new.parent_id;
  if v_parent.parent_id is not null then
    raise exception '分類只有兩層：「%」已經是小分類', v_parent.name using errcode = 'check_violation';
  end if;
  if v_parent.name in ('其他', '漏記') then
    raise exception '「%」不能有小分類', v_parent.name using errcode = 'check_violation';
  end if;
  if new.name in ('其他', '漏記') then
    raise exception '「%」不能成為小分類', new.name using errcode = 'check_violation';
  end if;
  if tg_op = 'UPDATE' and exists (select 1 from public.categories c where c.parent_id = new.id) then
    raise exception '「%」底下有小分類，不能成為小分類', new.name using errcode = 'check_violation';
  end if;
  if exists (select 1 from public.transactions t where t.category_id = new.parent_id)
     or exists (select 1 from public.recurring_rules r where r.category_id = new.parent_id)
     or exists (select 1 from public.recurring_rule_lines l where l.category_id = new.parent_id) then
    raise exception '「%」還有交易，請透過管理頁新增小分類', v_parent.name using errcode = 'check_violation';
  end if;
  return new;
end;
$$;


create or replace view public.account_balances
with (security_invoker = true) as
select a.id,
       a.user_id,
       a.name,
       a.type,
       a.currency,
       a.is_active,
       a.sort_order,
       a.initial_balance,
       a.initial_balance + coalesce(o.delta, 0) + coalesce(i.delta, 0) as balance,
       coalesce(o.pending_count, 0)             as pending_count,
       coalesce(o.pending_unestimated_count, 0) as pending_unestimated_count,
       coalesce(o.txn_count, 0) + coalesce(i.txn_count, 0) as txn_count,
       (select count(*)::int from public.recurring_rules rr where rr.account_id = a.id) as rule_count,
       a.statement_day,
       (select max(b.date) from public.balance_checks b where b.account_id = a.id) as last_check_date
  from public.accounts a
  left join lateral (
    select sum(case t.type
                 when 'income'   then  t.counted_amount
                 when 'expense'  then -t.counted_amount
                 when 'transfer' then -t.amount
               end)::bigint as delta,
           (count(distinct coalesce(t.split_id, t.id)) filter (where t.is_pending))::int as pending_count,
           (count(distinct coalesce(t.split_id, t.id)) filter (where t.is_pending and t.estimated_amount is null))::int as pending_unestimated_count,
           count(*)::int as txn_count
      from public.transactions t
     where t.account_id = a.id
  ) o on true
  left join lateral (
    select sum(t.to_amount)::bigint as delta,
           count(*)::int as txn_count
      from public.transactions t
     where t.to_account_id = a.id
  ) i on true;



-- 7. 權限 -------------------------------------------------------------------
revoke execute on function public.balance_on(uuid, date)                          from public, anon;
revoke execute on function public.apply_balance_check(uuid)                       from public, anon;
revoke execute on function public.sync_balance_checks(uuid, date)                 from public, anon;
revoke execute on function public.save_balance_check(uuid, bigint, date, boolean) from public, anon;
revoke execute on function public.transactions_sync_balance_checks()              from public, anon, authenticated;
revoke execute on function public.accounts_sync_balance_checks()                  from public, anon, authenticated;
revoke execute on function public.balance_checks_after_write()                    from public, anon, authenticated;
grant execute on function public.balance_on(uuid, date)                           to authenticated;
grant execute on function public.apply_balance_check(uuid)                        to authenticated; -- 觸發器以呼叫者身分執行
grant execute on function public.sync_balance_checks(uuid, date)                  to authenticated;
grant execute on function public.save_balance_check(uuid, bigint, date, boolean)  to authenticated;
