// 交易：清單、合計、分類加總、近兩天清單、存檔、刪除、預估金額。
import { run, assertOnline } from './errors.js'

export const PAGE_SIZE = 50

/** 資料庫自動算的欄位（generated column），寫入時不能帶 */
const GENERATED = ['category_kind', 'is_pending', 'counted_amount']

/**
 * 畫面上的篩選狀態 → 資料庫函式參數。所有條件同時生效；空值＝不篩選。
 * filters：{
 *   range: { from, to },      期間（'YYYY-MM-DD'，含頭尾；null＝全部）
 *   accountId,                左上角帳戶選單（null＝全部帳戶）
 *   types: ['expense', ...],
 *   categoryIds: [...],
 *   tagIds: [...],            含任一標籤即符合
 *   pendingOnly: false,       只看「預估」
 *   keyword: '',              只比對備註
 * }
 */
export function toFilterArgs(filters = {}) {
  const arr = (v) => (Array.isArray(v) && v.length ? v : null)
  return {
    p_from: filters.range?.from ?? null,
    p_to: filters.range?.to ?? null,
    p_account_id: filters.accountId ?? null,
    p_types: arr(filters.types),
    p_category_ids: arr(filters.categoryIds),
    p_tag_ids: arr(filters.tagIds),
    p_pending_only: !!filters.pendingOnly,
    p_keyword: filters.keyword?.trim() || null,
  }
}

export function createTransactionsApi(db) {
  /** 幫每筆交易加上 tags: [{ id, name }]（一次查完，不是每筆查一次） */
  async function attachTags(rows) {
    if (!rows?.length) return rows ?? []
    const ids = rows.map((r) => r.id)
    const [links, tags] = await Promise.all([
      run(db.from('transaction_tags').select('transaction_id, tag_id').in('transaction_id', ids)),
      run(db.from('tags').select('id, name')),
    ])
    const byId = new Map((tags.data ?? []).map((t) => [t.id, t]))
    const byTxn = new Map()
    for (const l of links.data ?? []) {
      const tag = byId.get(l.tag_id)
      if (!tag) continue
      if (!byTxn.has(l.transaction_id)) byTxn.set(l.transaction_id, [])
      byTxn.get(l.transaction_id).push(tag)
    }
    for (const list of byTxn.values()) list.sort((a, b) => a.name.localeCompare(b.name, 'zh-Hant'))
    return rows.map((r) => ({ ...r, tags: byTxn.get(r.id) ?? [] }))
  }

  /**
   * 拆帳：清單只拿到符合篩選的行（也可能被分頁切開），補上同一筆拆帳的全部行（split_lines，依 created_at）。
   * 畫面用來算總額、列明細、開啟編輯。
   */
  async function withSplitLines(rows) {
    const ids = [...new Set(rows.filter((r) => r.split_id).map((r) => r.split_id))]
    if (!ids.length) return rows
    const { data } = await run(
      db.from('transactions').select('*').in('split_id', ids).order('created_at', { ascending: true }),
    )
    const by = new Map()
    for (const t of data ?? []) {
      if (!by.has(t.split_id)) by.set(t.split_id, [])
      by.get(t.split_id).push(t)
    }
    return rows.map((r) => (r.split_id ? { ...r, split_lines: by.get(r.split_id) ?? [r] } : r))
  }

  return {
    /**
     * 符合條件的筆數（清單空狀態放寬條件後用）。只取 1 筆的 id；
     * 不用 head: true——那會把參數放進網址，null 會變成字串 'null'
     */
    async count(filters = {}) {
      const { count } = await run(
        db.rpc('filter_transactions', toFilterArgs(filters), { count: 'exact' }).select('id').range(0, 0),
      )
      return count ?? 0
    },

    /**
     * 清單（往下捲動時一批一批讀取）。page 從 0 開始，每頁 50 筆，日期新到舊、同日依建立時間新到舊。
     * pages：一次讀幾頁（重讀已載入的部分時用；Supabase 單次最多 1000 筆）。
     * 回傳 { rows, total, page, pageCount }
     */
    async list(filters = {}, page = 0, pages = 1) {
      const start = page * PAGE_SIZE
      const { data, count } = await run(
        db
          .rpc('filter_transactions', toFilterArgs(filters), { count: 'exact' })
          .order('date', { ascending: false })
          .order('created_at', { ascending: false })
          .order('id', { ascending: false })
          .range(start, start + PAGE_SIZE * pages - 1),
      )
      const total = count ?? 0
      return { rows: await withSplitLines(await attachTags(data)), total, page, pageCount: Math.max(1, Math.ceil(total / PAGE_SIZE)) }
    },

    /**
     * 收入、支出、結餘合計（整個篩選結果，不受分頁影響）。
     * 回傳 { currency, income, expense, net, estimatedCount, excludedCount }
     *   estimatedCount：含幾筆預估 → 顯示「含 N 筆預估」
     *   excludedCount ：幾筆預估沒有預估值、未計入
     */
    async summary(filters = {}) {
      const { data } = await run(db.rpc('summarize_transactions', toFilterArgs(filters)))
      const r = data?.[0] ?? {}
      return {
        currency: r.currency ?? 'TWD',
        income: Number(r.income ?? 0),
        expense: Number(r.expense ?? 0),
        net: Number(r.net ?? 0),
        estimatedCount: r.estimated_count ?? 0,
        excludedCount: r.excluded_count ?? 0,
      }
    },

    /**
     * 依分類加總（預設支出），由大到小。
     * 回傳 [{ categoryId, total, count, estimatedCount }]
     */
    async byCategory(filters = {}, kind = 'expense') {
      const { p_types, ...rest } = toFilterArgs(filters)
      const { data } = await run(db.rpc('summarize_by_category', { ...rest, p_kind: kind }))
      return (data ?? []).map((r) => ({
        categoryId: r.category_id,
        total: Number(r.total),
        count: r.txn_count,
        estimatedCount: r.estimated_count,
      }))
    },

    /**
     * 趨勢圖：依日／月／年加總（bucket：'day' | 'month' | 'year'），日期由舊到新；沒有交易的期間不回傳。
     * 回傳 [{ bucket: 'YYYY-MM-DD'（該期間第一天）, total, count }]
     */
    async byPeriod(filters = {}, kind = 'expense', bucket = 'day') {
      const { p_types, ...rest } = toFilterArgs(filters)
      const { data } = await run(db.rpc('summarize_by_period', { ...rest, p_kind: kind, p_bucket: bucket }))
      return (data ?? []).map((r) => ({ bucket: r.bucket, total: Number(r.total), count: r.txn_count }))
    },

    /**
     * 依標籤加總，由大到小（一筆交易可有多個標籤，各列相加可能超過總額）。
     * 回傳 [{ tagId, total, count }]
     */
    async byTag(filters = {}, kind = 'expense') {
      const { p_types, ...rest } = toFilterArgs(filters)
      const { data } = await run(db.rpc('summarize_by_tag', { ...rest, p_kind: kind }))
      return (data ?? []).map((r) => ({ tagId: r.tag_id, total: Number(r.total), count: r.txn_count }))
    },

    /**
     * 旅程總覽（篩選單一標籤時）：這個標籤的支出，依幣別各一列，外幣已換算成主幣別。
     * 規則見 supabase/migrations/20261028_trip_summary.sql；畫面用 logic/trip.js 的 tripView 整理。
     * 回傳 [{ currency, expense, converted, rate, rate_source, estimated_count, excluded_count }]
     */
    async trip(filters = {}, tagId) {
      const { p_types, p_tag_ids, ...rest } = toFilterArgs(filters)
      const { data } = await run(db.rpc('summarize_trip', { ...rest, p_tag_id: tagId }))
      return data ?? []
    },

    /** 手機精簡清單：日期在最近兩天內，或最近兩天內新增 */
    async recent() {
      const { data } = await run(
        db
          .rpc('recent_transactions', { p_tz: 'Asia/Taipei' })
          .order('date', { ascending: false })
          .order('created_at', { ascending: false }),
      )
      return attachTags(data)
    },

    /** 單筆（編輯用），含 tags */
    async get(id) {
      const { data } = await run(db.from('transactions').select('*').eq('id', id).single())
      return (await attachTags([data]))[0]
    },

    /**
     * 存檔（新增與修改同一支）。參數為 formToPayload() 的結果 { txn, tagNames }。
     * txn.id 在開表單時就產生，重按儲存只會覆蓋同一筆。
     * 不自動重試；失敗丟出 ApiError，表單內容由畫面保留。
     */
    async save({ txn, tagNames = [] }) {
      assertOnline()
      const { data } = await run(db.rpc('save_transaction', { p_txn: txn, p_tag_names: tagNames }))
      return data
    },

    /**
     * 拆帳：新增或修改（資料庫 save_split，各行同一個資料庫交易）。
     * payload：{ split: { id, date, account_id, note, lines: [{ id, category_id, amount, note }] }, tagNames }
     *   外幣刷卡（2026-12-08）：split 另帶 original_currency、amount（帳單上的實際台幣，null＝預估）、fee；
     *   各行改帶 original_amount（原幣）。預估與實際台幣由資料庫依各行原幣比例分配，手續費算在第一行。
     * 只剩一行時資料庫會把它變回一般交易。回傳 split_id（取消拆帳時 null）
     */
    async saveSplit({ split, tagNames = [] }) {
      assertOnline()
      const { data } = await run(db.rpc('save_split', { p_split: split, p_tag_names: tagNames }))
      return data
    },

    /** 硬刪除（畫面要先確認） */
    async remove(id) {
      assertOnline()
      await run(db.from('transactions').delete().eq('id', id))
    },

    /** 刪除整筆拆帳（所有行） */
    async removeSplit(splitId) {
      assertOnline()
      await run(db.from('transactions').delete().eq('split_id', splitId))
    },

    /**
     * 刪除前先記下整筆（拆帳為所有行），給 toast 的「復原」用。
     * 回傳 [{ row, tagNames }]：row 為資料表原始欄位（不含推導欄位），標籤以名稱記（刪除後沒人用的標籤會被自動刪掉）
     */
    async snapshot({ id, splitId }) {
      const q = db.from('transactions').select('*')
      const { data } = await run(splitId ? q.eq('split_id', splitId) : q.eq('id', id))
      return (await attachTags(data)).map(({ tags, ...r }) => {
        for (const k of GENERATED) delete r[k]
        return { row: r, tagNames: tags.map((t) => t.name) }
      })
    },

    /**
     * 復原剛刪除的交易：用同樣的 id、建立時間、固定收支關聯寫回，再補上標籤。
     * 資料庫觸發器會重設 updated_at；預估值與回壓時間寫回後會被觸發器重算，所以再改回原本的值
     * （外幣刷卡的拆帳：各行預估是依比例分配的，逐行重算加起來可能差 1）。
     */
    async restore(snapshot) {
      assertOnline()
      await run(db.from('transactions').insert(snapshot.map((s) => s.row)))
      for (const { row } of snapshot) {
        if (row.original_amount == null) continue
        const keep = row.amount == null ? { estimated_amount: row.estimated_amount } : { settled_at: row.settled_at }
        await run(db.from('transactions').update(keep).eq('id', row.id))
      }
      const names = [...new Set(snapshot.flatMap((s) => s.tagNames))]
      if (!names.length) return
      const ids = new Map()
      for (const name of names) {
        const { data } = await run(db.rpc('get_or_create_tag', { p_name: name }))
        ids.set(name, data)
      }
      const links = snapshot.flatMap((s) => s.tagNames.map((n) => ({ transaction_id: s.row.id, tag_id: ids.get(n) })))
      await run(db.from('transaction_tags').insert(links))
    },

    /** 外幣刷卡的預估台幣（表單即時顯示「約 $630（預估）」），沒有預估來源回傳 null */
    async estimate(currency, originalAmount) {
      if (!currency || !originalAmount) return null
      const { data } = await run(
        db.rpc('estimate_amount', { p_currency: currency, p_original_amount: originalAmount }),
      )
      return data === null ? null : Number(data)
    },

    /** 上一筆使用的帳戶（新增交易時自動帶入），以最後建立的交易為準，跨裝置一致 */
    async lastUsedAccountId() {
      const { data } = await run(
        db.from('transactions').select('account_id').is('balance_check_id', null).order('created_at', { ascending: false }).limit(1),
      )
      return data?.[0]?.account_id ?? null
    },
  }
}
