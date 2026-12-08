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
