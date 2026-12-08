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
