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
