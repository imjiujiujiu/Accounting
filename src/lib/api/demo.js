// 示範模式（本機預覽用）：不連 Supabase，資料存在記憶體，重新整理就還原。
// 啟用：VITE_DEMO=1 npm run dev。介面與 createApi() 相同，規則比照資料庫（預估、回壓、餘額、篩選）。
// 資料皆為虛構，可放在公開 repo。
import { ApiError } from './errors.js'
import { PAGE_SIZE } from './transactions.js'
import { today, addDays } from '../logic/period.js'
import { DEFAULT_CURRENCIES, minorUnitOf } from '../logic/money.js'
import { computeTripParts } from '../logic/trip.js'
import { isAdvanceCategory } from '../logic/advance.js'
import { nextOccurrence, adjustWeekend, isRuleFinished } from '../logic/recurring.js'
import { withParentIcons } from '../logic/display.js'

const uid = () => crypto.randomUUID()
const clone = (x) => JSON.parse(JSON.stringify(x))

function seed() {
  const t = today()
  const d = (n) => addDays(t, -n)
  const now = Date.now()
  const at = (n) => new Date(now - n * 60000).toISOString()

  const accounts = [
    { id: 'a-cash', name: '現金', type: 'cash', currency: 'TWD', initial_balance: 3000, sort_order: 1 },
    { id: 'a-esun', name: '玉山', type: 'bank', currency: 'TWD', initial_balance: 52000, sort_order: 2 },
    { id: 'a-linepay', name: 'LINE Pay', type: 'e_wallet', currency: 'TWD', initial_balance: 0, sort_order: 3 },
    { id: 'a-cube', name: 'Cube', type: 'credit_card', currency: 'TWD', initial_balance: 0, sort_order: 4, statement_day: 15 },
    { id: 'a-richart', name: 'Richart', type: 'credit_card', currency: 'TWD', initial_balance: 0, sort_order: 5 },
    { id: 'a-krw', name: '韓幣', type: 'cash', currency: 'KRW', initial_balance: 0, sort_order: 6 },
    { id: 'a-post', name: '郵局', type: 'bank', currency: 'TWD', initial_balance: 0, sort_order: 7 },
  ].map((a) => ({ is_active: true, statement_day: null, created_at: at(10000), ...a }))

  const cats = [
    ['餐飲', 'expense', 1], ['交通', 'expense', 2], ['購物', 'expense', 3], ['居住', 'expense', 4],
    ['娛樂', 'expense', 5], ['醫療', 'expense', 6], ['學習', 'expense', 7], ['捐贈', 'expense', 8],
    ['投資', 'expense', 9], ['送禮', 'expense', 10], ['寵物', 'expense', 11, 'pets'], ['代墊', 'expense', 98], ['其他', 'expense', 99],
    ['薪水', 'income', 1], ['回饋', 'income', 2], ['投資', 'income', 3], ['代墊', 'income', 98], ['其他', 'income', 99],
  ]
  // 兩層分類：[小分類, 大分類, 排序, 圖示]（只示範支出；「其他X」比照資料庫自動建立的名稱）
  const subs = [
    ['早餐', '餐飲', 1, 'bakery_dining'], ['午餐', '餐飲', 2, 'bento'], ['晚餐', '餐飲', 3, 'ramen_dining'],
    ['飲料', '餐飲', 4, 'local_cafe'], ['食材', '餐飲', 5, 'grocery'], ['其他餐飲', '餐飲', 99],
    ['服飾', '購物', 1, 'checkroom'], ['美妝保養', '購物', 2, 'spa'], ['3C', '購物', 3, 'devices'], ['其他購物', '購物', 99],
  ]
  const categories = [
    ...cats.map(([name, kind, sort_order, icon = null]) => ({ id: `c-${kind}-${name}`, name, kind, sort_order, is_active: true, icon, color: null, parent_id: null })),
    ...subs.map(([name, parent, sort_order, icon = null]) => ({
      id: `c-expense-${name}`, name, kind: 'expense', sort_order, is_active: true, icon, color: null, parent_id: `c-expense-${parent}`,
    })),
  ]
  const c = (kind, name) => `c-${kind}-${name}`

  const tags = [{ id: 't-lunch', name: '午餐' }, { id: 't-jeju', name: '濟州生日慶' }, { id: 't-friends', name: '朋友聚會' }]

  const tx = (o) => ({
    id: uid(), to_account_id: null, category_id: null, amount: null, to_amount: null, estimated_amount: null,
    original_amount: null, original_currency: null, fee: null, note: '', line_note: '', settled_at: null, tags: [],
    recurring_rule_id: null, occurrence_date: null, split_id: null, ...o,
  })
  const transactions = [
    tx({ date: d(0), type: 'expense', account_id: 'a-cash', category_id: c('expense', '午餐'), amount: 120, note: '便當', tags: ['t-lunch'], created_at: at(10) }),
    tx({ date: d(0), type: 'expense', account_id: 'a-cube', category_id: c('expense', '飲料'), amount: 55, note: '清心', created_at: at(20) }),
    tx({ date: d(1), type: 'income', account_id: 'a-esun', category_id: c('income', '薪水'), amount: 49738, note: '薪水', recurring_rule_id: 'r-salary', occurrence_date: d(1), created_at: at(1500) }),
    tx({ date: d(1), type: 'expense', account_id: 'a-cube', category_id: c('expense', '交通'), estimated_amount: 455,
      original_amount: 19100, original_currency: 'KRW', note: 'KakaoT：飯店 -> 機場', tags: ['t-jeju'], created_at: at(1510) }),
    tx({ date: d(1), type: 'transfer', account_id: 'a-esun', to_account_id: 'a-krw', amount: 12375, to_amount: 520000, note: '2025 特休換錢', tags: ['t-jeju'], created_at: at(1520) }),
    tx({ date: d(1), type: 'expense', account_id: 'a-richart', category_id: c('expense', '美妝保養'), estimated_amount: 326,
      original_amount: 13690, original_currency: 'KRW', note: '機場免稅店', tags: ['t-jeju'], created_at: at(1530) }),
    tx({ date: d(1), type: 'expense', account_id: 'a-richart', category_id: c('expense', '其他購物'), estimated_amount: 281,
      original_amount: 11800, original_currency: 'KRW', note: '機場免稅店', tags: ['t-jeju'], created_at: at(1540) }),
    tx({ date: d(2), type: 'expense', account_id: 'a-richart', category_id: c('expense', '交通'), amount: 240, fee: 6,
      original_amount: 10320, original_currency: 'KRW', note: '儲值 Tmoney', tags: ['t-jeju'], settled_at: at(100), created_at: at(3000) }),
    tx({ date: d(2), type: 'expense', account_id: 'a-krw', category_id: c('expense', '晚餐'), amount: 26300, note: '清沙浦小吃', tags: ['t-jeju'], created_at: at(3010) }),
    tx({ date: d(2), type: 'expense', account_id: 'a-linepay', category_id: c('expense', '娛樂'), amount: 280, note: '電影', tags: ['t-friends'], created_at: at(3020) }),
    // 代墊：幫別人付記支出「代墊」，對方還錢記收入「代墊」（小姿還了一部分）
    tx({ date: d(3), type: 'expense', account_id: 'a-cube', category_id: c('expense', '代墊'), amount: 860, note: '幫小姿代購', created_at: at(4400) }),
    tx({ date: d(0), type: 'income', account_id: 'a-linepay', category_id: c('income', '代墊'), amount: 500, note: '小姿還款', created_at: at(30) }),
    // 拆帳：合付三人份，自己的午餐＋幫朋友墊的
    tx({ date: d(2), type: 'expense', account_id: 'a-cube', category_id: c('expense', '午餐'), amount: 528, note: '大戶屋 x3', line_note: '自己', split_id: 's-otoya', tags: ['t-friends'], created_at: at(2900) }),
    tx({ date: d(2), type: 'expense', account_id: 'a-cube', category_id: c('expense', '代墊'), amount: 770, note: '大戶屋 x3', line_note: '小姿、阿凱', split_id: 's-otoya', tags: ['t-friends'], created_at: at(2899) }),
    // 外幣刷卡拆帳（預估中）：幫旅伴一起刷，帳單上是一筆
    tx({ date: d(2), type: 'expense', account_id: 'a-cube', category_id: c('expense', '晚餐'), estimated_amount: 1001, original_amount: 42000, original_currency: 'KRW',
      note: '黑豬肉燒烤', line_note: '自己', split_id: 's-bbq', tags: ['t-jeju'], created_at: at(2950) }),
    tx({ date: d(2), type: 'expense', account_id: 'a-cube', category_id: c('expense', '代墊'), estimated_amount: 1001, original_amount: 42000, original_currency: 'KRW',
      note: '黑豬肉燒烤', line_note: '小姿', split_id: 's-bbq', tags: ['t-jeju'], created_at: at(2949) }),
    tx({ date: d(40), type: 'transfer', account_id: 'a-esun', to_account_id: 'a-cube', amount: 3200, to_amount: 3200, note: '繳 Cube 卡費', created_at: at(60000) }),
  ]

  // 固定收支規則：下一期一律排在明天以後，開啟示範時不會立刻多出交易
  const monthStart = (n) => addDays(t.slice(0, 8) + '01', -1 * 28 * n).slice(0, 8) + '01'
  const rule = (o) => {
    const r = {
      interval: 1, weekdays: null, month_day: null, month_of_year: null, weekend_adjust: 'none',
      end_date: null, max_count: null, note: '', tags: [], lines: [], last_date: null, generated_count: 3, created_at: at(90000), ...o,
    }
    if (r.next_date === undefined) r.next_date = nextOccurrence(r, addDays(t, 1))
    return r
  }
  const rules = [
    rule({ id: 'r-rent', type: 'expense', account_id: 'a-esun', category_id: c('expense', '居住'), amount: 18000, note: '房租',
      freq: 'monthly', month_day: 1, start_date: monthStart(3) }),
    rule({ id: 'r-salary', type: 'income', account_id: 'a-esun', category_id: c('income', '薪水'), amount: 49738, note: '薪水',
      freq: 'monthly', month_day: 5, weekend_adjust: 'before', start_date: monthStart(3).slice(0, 8) + '05' }),
    // 拆帳規則：訂閱費＋海外刷卡手續費同一筆（信用卡帳單上是一筆）
    rule({ id: 'r-spotify', type: 'expense', account_id: 'a-cube', category_id: c('expense', '娛樂'), amount: 272, note: 'Spotify',
      freq: 'monthly', month_day: 3, start_date: monthStart(3).slice(0, 8) + '03',
      lines: [{ category_id: c('expense', '娛樂'), amount: 268, note: '' }, { category_id: c('expense', '其他'), amount: 4, note: '手續費' }] }),
    rule({ id: 'r-lunch', type: 'expense', account_id: 'a-cash', category_id: c('expense', '午餐'), amount: 450, note: '訂便當',
      freq: 'weekly', weekdays: [1], start_date: d(60) }),
    rule({ id: 'r-laptop', type: 'expense', account_id: 'a-cube', category_id: c('expense', '3C'), amount: 3500, note: '筆電分期',
      freq: 'monthly', month_day: 15, start_date: monthStart(13).slice(0, 8) + '15', max_count: 12, generated_count: 12 }),
  ]
  return { accounts, categories, tags, transactions, rules, checks: [], defaultRates: [{ currency: 'JPY', rate: 0.21 }] }
}

/** 依比例分配（比照資料庫 split_allocate：累計四捨五入，加總＝總額） */
export function allocate(total, weights) {
  const sum = weights.reduce((a, b) => a + b, 0)
  let cum = 0
  let prev = 0
  return weights.map((w) => {
    cum += w
    const cur = Math.round((total * cum) / sum)
    const out = cur - prev
    prev = cur
    return out
  })
}
const countOnce = (rows) => new Set(rows.map((t) => t.split_id ?? t.id)).size

export function createDemoApi() {
  const db = seed()
  // 網址加 ?delay=毫秒（例：?delay=3000#/）可放慢回應，用來檢查骨架屏等讀取中畫面
  const ms = (typeof location !== 'undefined' && Number(new URLSearchParams(location.search).get('delay'))) || 80
  const delay = (v) => syncChecks() || new Promise((r) => setTimeout(() => r(clone(v)), ms))
  // 校正餘額（比照資料庫 20261223_balance_check）：每次寫入後依日期重算漏記
  const balanceOn = (a, date) =>
    db.transactions.reduce((sum, t) => {
      if (t.date > date) return sum
      const n = t.amount != null ? t.amount + (t.fee ?? 0) : t.estimated_amount ?? 0
      if (t.account_id === a.id) sum += t.type === 'income' ? n : -n
      if (t.to_account_id === a.id) sum += t.to_amount
      return sum
    }, a.initial_balance)
  function syncChecks() {
    for (const c of [...db.checks].sort((x, y) => x.date.localeCompare(y.date))) {
      const a = db.accounts.find((x) => x.id === c.account_id)
      const diff = a ? c.opening_balance - balanceOn(a, addDays(c.date, -1)) : 0
      const t = db.transactions.find((x) => x.balance_check_id === c.id)
      if (!diff) {
        if (t) db.transactions = db.transactions.filter((x) => x !== t)
        continue
      }
      const type = diff > 0 ? 'income' : 'expense'
      const id = `c-${type}-漏記`
      if (!db.categories.some((x) => x.id === id)) {
        db.categories.push({ id, name: '漏記', kind: type, sort_order: 98, is_active: true, icon: null, color: null, parent_id: null })
      }
      const patch = { type, category_id: id, amount: Math.abs(diff), uncounted: c.uncounted }
      if (t) Object.assign(t, patch)
      else {
        db.transactions.push({
          id: uid(), date: c.date, account_id: c.account_id, to_account_id: null, to_amount: null, estimated_amount: null, original_amount: null,
          original_currency: null, fee: null, note: '', line_note: '', settled_at: null, tags: [], recurring_rule_id: null, occurrence_date: null,
          split_id: null, balance_check_id: c.id, created_at: new Date().toISOString(), ...patch,
        })
      }
    }
  }
  // 比照資料庫 require_leaf_category：交易與固定收支只能用最底層的分類
  // 比照資料庫 collapse_category：大分類只剩「其他X」時，交易與規則歸回大分類並刪除「其他X」
  const collapse = (parentId) => {
    const parent = db.categories.find((x) => x.id === parentId)
    const children = db.categories.filter((x) => x.parent_id === parentId)
    if (!parent || children.length !== 1 || children[0].name !== `其他${parent.name}`) return false
    const other = children[0]
    for (const x of [...db.transactions, ...db.rules]) if (x.category_id === other.id) x.category_id = parent.id
    db.categories = db.categories.filter((x) => x.id !== other.id)
    return true
  }
  const assertLeaf = (categoryId) => {
    if (categoryId && db.categories.some((x) => x.parent_id === categoryId)) {
      const name = db.categories.find((x) => x.id === categoryId)?.name
      throw new ApiError('invalid', `「${name}」已有小分類，請選擇小分類`)
    }
  }

  const derive = (t) => {
    const is_pending = t.original_amount != null && t.amount == null
    const counted_amount = t.amount != null ? t.amount + (t.fee ?? 0) : t.estimated_amount
    const tags = t.tags.map((id) => db.tags.find((x) => x.id === id)).filter(Boolean)
    return { ...t, is_pending, counted_amount, tags }
  }
  const acc = (id) => db.accounts.find((a) => a.id === id)

  /** 與資料庫相同：被移除關聯的標籤若已沒有交易使用，就刪除 */
  function dropUnusedTags(tagIds) {
    for (const id of new Set(tagIds)) {
      if (!db.transactions.some((t) => t.tags.includes(id)) && !db.rules.some((r) => r.tags.includes(id))) db.tags = db.tags.filter((x) => x.id !== id)
    }
  }

  function estimate(currency, original) {
    const settled = db.transactions
      .filter((t) => t.original_currency === currency && t.amount != null)
      .sort((a, b) => (b.settled_at ?? '').localeCompare(a.settled_at ?? ''))[0]
    if (settled) {
      // 拆帳：整筆加總計算匯率（比照資料庫 estimate_amount）
      const rows = settled.split_id ? db.transactions.filter((t) => t.split_id === settled.split_id && t.amount != null) : [settled]
      const paid = rows.reduce((a, t) => a + t.amount + (t.fee ?? 0), 0)
      return Math.round((paid * original) / rows.reduce((a, t) => a + t.original_amount, 0))
    }
    const r = db.defaultRates.find((x) => x.currency === currency)
    if (!r) return null
    return Math.round((r.rate * original) / 10 ** minorUnitOf(currency))
  }

  function filtered(f = {}) {
    const kw = f.keyword?.trim().toLowerCase()
    return db.transactions
      .map(derive)
      .filter((t) =>
        (!f.range?.from || t.date >= f.range.from) &&
        (!f.range?.to || t.date <= f.range.to) &&
        (!f.accountId || t.account_id === f.accountId || t.to_account_id === f.accountId) &&
        (!f.types?.length || f.types.includes(t.type)) &&
        (!f.categoryIds?.length || t.type === 'transfer' || f.categoryIds.includes(t.category_id)) &&
        (!f.tagIds?.length || t.tags.some((x) => f.tagIds.includes(x.id))) &&
        (!f.pendingOnly || t.is_pending) &&
        (!kw || t.note.toLowerCase().includes(kw) || (t.line_note ?? '').toLowerCase().includes(kw)),
      )
      .sort((a, b) => b.date.localeCompare(a.date) || b.created_at.localeCompare(a.created_at))
  }
  const scopeOf = (f) => (f.accountId ? acc(f.accountId)?.currency : 'TWD')
  const inScope = (f) => (t) => t.type !== 'transfer' && acc(t.account_id)?.currency === scopeOf(f)
  // 代墊：比照資料庫 advance_counted（選單一帳戶、或分類只選代墊時才算）
  const catOf = (id) => db.categories.find((x) => x.id === id)
  const advanceCounted = (f) => !!f.accountId || (!!f.categoryIds?.length && f.categoryIds.every((id) => isAdvanceCategory(catOf(id))))
  const counts = (f) => (t) => !t.uncounted && (advanceCounted(f) || !isAdvanceCategory(catOf(t.category_id)))

  return {
    transactions: {
      async list(f = {}, page = 0, pages = 1) {
        const all = filtered(f)
        const lines = (sid) => db.transactions.filter((t) => t.split_id === sid).map(derive)
          .sort((a, b) => a.created_at.localeCompare(b.created_at))
        const rows = all.slice(page * PAGE_SIZE, (page + pages) * PAGE_SIZE)
          .map((t) => (t.split_id ? { ...t, split_lines: lines(t.split_id) } : t))
        return delay({ rows, total: all.length, page, pageCount: Math.max(1, Math.ceil(all.length / PAGE_SIZE)) })
      },
      async count(f = {}) {
        return delay(filtered(f).length)
      },
      async summary(f = {}) {
        const rows = filtered(f).filter(inScope(f)).filter(counts(f))
        const sum = (type) => rows.filter((t) => t.type === type).reduce((s, t) => s + (t.counted_amount ?? 0), 0)
        const income = sum('income')
        const expense = sum('expense')
        return delay({
          currency: scopeOf(f), income, expense, net: income - expense,
          estimatedCount: countOnce(rows.filter((t) => t.is_pending && t.estimated_amount != null)),
          excludedCount: countOnce(rows.filter((t) => t.is_pending && t.estimated_amount == null)),
        })
      },
      async byCategory(f = {}, kind = 'expense') {
        const rows = filtered({ ...f, types: [kind] }).filter(inScope(f)).filter(counts(f))
        const m = new Map()
        for (const t of rows) {
          const g = m.get(t.category_id) ?? { categoryId: t.category_id, total: 0, count: 0, estimatedCount: 0 }
          g.total += t.counted_amount ?? 0
          g.count++
          if (t.is_pending && t.estimated_amount != null) g.estimatedCount++
          m.set(t.category_id, g)
        }
        return delay([...m.values()].sort((a, b) => b.total - a.total))
      },
      async byPeriod(f = {}, kind = 'expense', bucket = 'day') {
        const rows = filtered({ ...f, types: [kind] }).filter(inScope(f)).filter(counts(f))
        const key = (d) => (bucket === 'year' ? `${d.slice(0, 4)}-01-01` : bucket === 'month' ? `${d.slice(0, 7)}-01` : d)
        const m = new Map()
        for (const t of rows) {
          const k = key(t.date)
          const g = m.get(k) ?? { bucket: k, total: 0, ids: new Set() }
          g.total += t.counted_amount ?? 0
          g.ids.add(t.split_id ?? t.id)
          m.set(k, g)
        }
        return delay([...m.values()].map((g) => ({ bucket: g.bucket, total: g.total, count: g.ids.size })).sort((a, b) => a.bucket.localeCompare(b.bucket)))
      },
      async byTag(f = {}, kind = 'expense') {
        const rows = filtered({ ...f, types: [kind] }).filter(inScope(f)).filter(counts(f))
        const m = new Map()
        for (const t of rows) {
          for (const tag of t.tags) {
            const id = tag.id ?? tag
            const g = m.get(id) ?? { tagId: id, total: 0, ids: new Set() }
            g.total += t.counted_amount ?? 0
            g.ids.add(t.split_id ?? t.id)
            m.set(id, g)
          }
        }
        return delay([...m.values()].map((g) => ({ tagId: g.tagId, total: g.total, count: g.ids.size })).sort((a, b) => b.total - a.total))
      },
      async trip(f = {}, tagId) {
        const expenses = filtered({ ...f, types: ['expense'], tagIds: [tagId] }).filter(counts(f)).map((t) => ({
          ...t, currency: acc(t.account_id)?.currency,
        }))
        const exchanges = db.transactions
          .filter((t) => t.type === 'transfer' && t.tags.includes(tagId))
          .map((t) => ({ ...t, fromCurrency: acc(t.account_id)?.currency, toCurrency: acc(t.to_account_id)?.currency }))
        return delay(computeTripParts({ expenses, exchanges, defaultRates: db.defaultRates }))
      },
      async recent() {
        const from = addDays(today(), -1)
        return delay(filtered({}).filter((t) => t.date >= from))
      },
      async get(id) {
        const t = db.transactions.find((x) => x.id === id)
        if (!t) throw new ApiError('not_found', '找不到這筆資料')
        return delay(derive(t))
      },
      async save({ txn, tagNames = [] }) {
        const prev = db.transactions.find((x) => x.id === txn.id)
        const row = { ...(prev ?? { created_at: new Date().toISOString() }), ...txn }
        assertLeaf(row.category_id)
        if (row.type === 'transfer' && row.to_amount == null) row.to_amount = row.amount
        if (row.original_amount != null && row.amount != null) {
          if (!prev || prev.amount == null) row.settled_at = new Date().toISOString()
        } else row.settled_at = null
        if (row.original_amount != null && row.amount == null) {
          if (!prev || prev.original_amount !== row.original_amount || prev.original_currency !== row.original_currency) {
            row.estimated_amount = estimate(row.original_currency, row.original_amount)
          }
        } else if (row.original_amount == null) row.estimated_amount = null
        row.tags = tagNames.map((name) => {
          let tag = db.tags.find((x) => x.name.toLowerCase() === name.toLowerCase())
          if (!tag) db.tags.push((tag = { id: uid(), name }))
          return tag.id
        })
        const removedTags = (prev?.tags ?? []).filter((id) => !row.tags.includes(id))
        if (prev) Object.assign(prev, row)
        else db.transactions.push(row)
        dropUnusedTags(removedTags)
        return delay(row.id)
      },
      async remove(id) {
        const removedTags = db.transactions.find((x) => x.id === id)?.tags ?? []
        db.transactions = db.transactions.filter((x) => x.id !== id)
        dropUnusedTags(removedTags)
        return delay(null)
      },
      // 拆帳：比照資料庫 save_split（≥ 2 行：寫入各行、刪除拿掉的行；1 行：變回一般交易）
      //   外幣刷卡：各行原幣；預估／實際台幣依原幣比例分配，手續費算在第一行
      async saveSplit({ split, tagNames = [] }) {
        const acct = acc(split.account_id)
        if (!acct) throw new ApiError('invalid', '找不到這個帳戶')
        const fcur = split.original_currency || null
        const weights = split.lines.map((l) => l.original_amount)
        let amounts = null
        let ests = null
        if (fcur) {
          if (split.amount != null) {
            amounts = allocate(split.amount, weights)
            if (amounts.some((x) => x <= 0)) throw new ApiError('invalid', '實際金額太小，無法分到每一行')
          } else {
            const old = db.transactions.filter((t) => t.split_id === split.id)
            const sig = (xs) => xs.map((x) => `${x.id}:${x.original_amount}:${x.original_currency ?? fcur}`).sort().join(',')
            const same = old.length && old.every((t) => t.amount == null && t.estimated_amount != null) && sig(old) === sig(split.lines)
            const total = same ? old.reduce((a, t) => a + t.estimated_amount, 0) : estimate(fcur, weights.reduce((a, b) => a + b, 0))
            ests = total == null ? null : allocate(total, weights)
          }
        }
        const keep = split.lines.map((l) => l.id)
        const removed = db.transactions.filter((t) => t.split_id === split.id && !keep.includes(t.id))
        db.transactions = db.transactions.filter((t) => !removed.includes(t))
        dropUnusedTags(removed.flatMap((t) => t.tags))
        const base = Date.now()
        for (const [i, l] of split.lines.entries()) {
          const exists = db.transactions.find((t) => t.id === l.id)
          await this.save({
            txn: {
              id: l.id, date: split.date, type: 'expense', account_id: split.account_id, to_account_id: null,
              category_id: l.category_id, amount: fcur ? (amounts?.[i] ?? null) : l.amount, to_amount: null,
              original_amount: fcur ? l.original_amount : null, original_currency: fcur,
              fee: fcur && amounts && i === 0 ? (split.fee ?? null) : null, note: split.note ?? '',
              ...(exists ? {} : { created_at: new Date(base + i).toISOString() }),
            },
            tagNames,
          })
          const row = db.transactions.find((t) => t.id === l.id)
          row.split_id = split.lines.length > 1 ? split.id : null
          row.line_note = split.lines.length > 1 ? (l.note ?? '').trim() : ''
          if (ests) row.estimated_amount = ests[i]
        }
        return delay(split.lines.length > 1 ? split.id : null)
      },
      async removeSplit(splitId) {
        const removed = db.transactions.filter((t) => t.split_id === splitId)
        db.transactions = db.transactions.filter((t) => t.split_id !== splitId)
        dropUnusedTags(removed.flatMap((t) => t.tags))
        return delay(null)
      },
      async snapshot({ id, splitId }) {
        const rows = db.transactions.filter((t) => (splitId ? t.split_id === splitId : t.id === id))
        return delay(rows.map(({ tags, ...row }) => ({ row, tagNames: tags.map((x) => db.tags.find((g) => g.id === x)?.name).filter(Boolean) })))
      },
      async restore(snapshot) {
        for (const { row, tagNames } of clone(snapshot)) {
          if (db.transactions.some((t) => t.id === row.id)) throw new ApiError('duplicate', '這筆交易已經存在')
          const tags = tagNames.map((name) => {
            let tag = db.tags.find((x) => x.name.toLowerCase() === name.toLowerCase())
            if (!tag) db.tags.push((tag = { id: uid(), name }))
            return tag.id
          })
          db.transactions.push({ ...row, tags })
        }
        return delay(null)
      },
      async estimate(currency, original) {
        return delay(currency && original ? estimate(currency, original) : null)
      },
      async lastUsedAccountId() {
        const last = db.transactions.filter((t) => !t.balance_check_id).sort((a, b) => b.created_at.localeCompare(a.created_at))[0]
        return delay(last?.account_id ?? null)
      },
    },

    accounts: {
      async list() {
        const rows = db.accounts.map((a) => {
          let balance = a.initial_balance
          const pending = new Set()
          const pendingNo = new Set()
          let count = 0
          for (const t of db.transactions.map(derive)) {
            if (t.account_id === a.id) {
              count++
              if (t.type === 'income') balance += t.counted_amount ?? 0
              if (t.type === 'expense') balance -= t.counted_amount ?? 0
              if (t.type === 'transfer') balance -= t.amount
              if (t.is_pending) pending.add(t.split_id ?? t.id)
              if (t.is_pending && t.estimated_amount == null) pendingNo.add(t.split_id ?? t.id)
            }
            if (t.to_account_id === a.id) {
              count++
              balance += t.to_amount
            }
          }
          const rule_count = db.rules.filter((r) => r.account_id === a.id).length
          const last_check_date = db.checks.filter((c) => c.account_id === a.id).map((c) => c.date).sort().at(-1) ?? null
          return { ...a, balance, last_check_date, pending_count: pending.size, pending_unestimated_count: pendingNo.size, txn_count: count, rule_count, canDelete: count === 0 && rule_count === 0 }
        })
        return delay(rows.sort((x, y) => x.sort_order - y.sort_order))
      },
      async create(a) {
        if (db.accounts.some((x) => x.name === a.name.trim())) throw new ApiError('duplicate', '已有同名帳戶')
        const row = { id: uid(), is_active: true, sort_order: 50, initial_balance: 0, currency: 'TWD', created_at: new Date().toISOString(), ...a, name: a.name.trim() }
        db.accounts.push(row)
        return delay(row)
      },
      async update(id, patch) {
        const a = acc(id)
        if (patch.currency && patch.currency !== a.currency && db.transactions.some((t) => t.account_id === id || t.to_account_id === id)) {
          throw new ApiError('invalid', '帳戶已有交易，不可更改幣別')
        }
        Object.assign(a, patch)
        return delay(a)
      },
      async balanceOn(id, date) {
        return delay(balanceOn(acc(id), date))
      },
      async checkBalance({ accountId, actual, date, uncounted = false }) {
        const a = acc(accountId)
        if (a.type === 'credit_card') throw new ApiError('invalid', '信用卡請用「上期帳單」核對')
        let c = db.checks.find((x) => x.account_id === accountId && x.date === date)
        // 當天已記的交易（不含漏記）算在校正日開始之後
        const adj = db.transactions.filter((t) => c && t.balance_check_id === c.id).reduce((s, t) => s + (t.type === 'income' ? t.amount : -t.amount), 0)
        const opening_balance = actual - (balanceOn(a, date) - adj - balanceOn(a, addDays(date, -1)))
        if (!c) db.checks.push((c = { id: uid(), account_id: accountId, date, created_at: new Date().toISOString() }))
        Object.assign(c, { opening_balance, uncounted })
        return delay(c.id)
      },
      async updateCheck(id, { uncounted }) {
        db.checks.find((c) => c.id === id).uncounted = uncounted
        return delay(null)
      },
      async removeCheck(id) {
        const row = db.checks.find((c) => c.id === id)
        db.checks = db.checks.filter((c) => c.id !== id)
        db.transactions = db.transactions.filter((t) => t.balance_check_id !== id)
        return delay(row)
      },
      async restoreCheck(row) {
        db.checks.push(row)
        return delay(null)
      },
      async setActive(id, isActive) {
        return this.update(id, { is_active: isActive })
      },
      async reorder(updates) {
        for (const u of updates) acc(u.id).sort_order = u.sort_order
        return delay(null)
      },
      async remove(id) {
        if (db.transactions.some((t) => t.account_id === id || t.to_account_id === id) || db.rules.some((r) => r.account_id === id)) {
          throw new ApiError('in_use', '這個帳戶已有交易，無法刪除')
        }
        db.accounts = db.accounts.filter((a) => a.id !== id)
        db.checks = db.checks.filter((c) => c.account_id !== id)
        return delay(null)
      },
    },

    categories: {
      async list() {
        return delay(
          db.categories.map((c) => {
            const txn_count = db.transactions.filter((t) => t.category_id === c.id).length
            return { ...c, txn_count, rule_count: db.rules.filter((r) => r.category_id === c.id).length, canDelete: !['其他', '漏記'].includes(c.name) }
          }),
        ).then(withParentIcons)
      },
      // 比照資料庫 recent_categories：依建立時間、不含固定收支產生的交易
      async recent(kind, limit = 5) {
        const seen = []
        const rows = [...db.transactions]
          .filter((t) => t.type === kind && t.category_id && !t.occurrence_date && !t.balance_check_id)
          .sort((a, b) => String(b.created_at).localeCompare(String(a.created_at)))
        for (const t of rows) {
          if (!seen.includes(t.category_id)) seen.push(t.category_id)
          if (seen.length >= limit) break
        }
        return delay(seen)
      },
      async create({ name, kind, sort_order = 50, icon = null }) {
        if (db.categories.some((c) => c.kind === kind && c.name === name.trim())) throw new ApiError('duplicate', '已有同名分類')
        const row = { id: uid(), name: name.trim(), kind, sort_order, is_active: true, icon, parent_id: null }
        db.categories.push(row)
        return delay(row)
      },
      async update(id, { name, icon }) {
        const c = db.categories.find((x) => x.id === id)
        if (c.name === '其他' && name !== undefined && name.trim() !== c.name) throw new ApiError('invalid', '「其他」不能改名')
        if (name !== undefined) c.name = name.trim()
        if (icon !== undefined) c.icon = icon
        return delay(c)
      },
      // 比照資料庫 save_category：新增／編輯（含換組）；第一個小分類自動建「其他X」接收大分類的交易；原大分類只剩「其他X」就收回
      async save(p) {
        const otherName = (parentName) => `其他${parentName}`
        const cur = p.id ? db.categories.find((x) => x.id === p.id) : null
        const kind = cur ? cur.kind : p.kind
        const name = (p.name ?? cur?.name ?? '').trim()
        if (!name) throw new ApiError('invalid', '請輸入名稱')
        const oldParent = cur?.parent_id ?? null
        const parentId = 'parent_id' in p ? p.parent_id || null : oldParent
        const childrenOf = (id) => db.categories.filter((x) => x.parent_id === id)
        const parentOfCur = oldParent && db.categories.find((x) => x.id === oldParent)
        if (cur && parentOfCur && cur.name === otherName(parentOfCur.name)) {
          if (name !== cur.name) throw new ApiError('invalid', `「${cur.name}」不能改名`)
          if (parentId !== oldParent) throw new ApiError('invalid', `「${cur.name}」不能換組`)
        }
        if (cur?.name === '其他' && !cur.parent_id && name !== cur.name) throw new ApiError('invalid', '「其他」不能改名')
        if (db.categories.some((x) => x.id !== cur?.id && x.kind === kind && x.name === name)) throw new ApiError('duplicate', '已有同名分類')
        let split = null
        if (parentId && parentId !== oldParent) {
          const parent = db.categories.find((x) => x.id === parentId && x.kind === kind)
          if (!parent) throw new ApiError('not_found', '找不到所屬分類')
          if (parent.parent_id) throw new ApiError('invalid', `分類只有兩層：「${parent.name}」已經是小分類`)
          if (parent.name === '其他') throw new ApiError('invalid', '「其他」不能有小分類')
          if (cur && childrenOf(cur.id).length) throw new ApiError('invalid', `「${cur.name}」底下有小分類，不能成為小分類`)
          if (cur?.name === '其他' && !cur.parent_id) throw new ApiError('invalid', '「其他」不能成為小分類')
          if (!childrenOf(parent.id).length) {
            const other = { id: uid(), name: otherName(parent.name), kind, sort_order: 99, is_active: true, icon: parent.icon, parent_id: parent.id }
            const txns = db.transactions.filter((t) => t.category_id === parent.id)
            const rules = db.rules.filter((r) => r.category_id === parent.id)
            for (const x of [...txns, ...rules]) x.category_id = other.id
            db.categories.push(other)
            if (txns.length || rules.length) split = { otherName: other.name, movedTxns: txns.length, movedRules: rules.length }
          }
        }
        let row = cur
        if (!row) {
          row = { id: p.id ?? uid(), name, kind, sort_order: p.sort_order ?? 50, is_active: true, icon: p.icon || null, color: p.color || null, parent_id: parentId }
          db.categories.push(row)
        } else {
          // 大分類改名：「其他X」跟著改
          if (!row.parent_id && name !== row.name) {
            for (const ch of childrenOf(row.id)) if (ch.name === otherName(row.name)) ch.name = otherName(name)
          }
          row.name = name
          row.parent_id = parentId
          if ('icon' in p) row.icon = p.icon || null
          if ('color' in p) row.color = p.color || null
          if (p.sort_order != null) row.sort_order = p.sort_order
        }
        const collapsed = oldParent && oldParent !== parentId && collapse(oldParent) ? { parentId: oldParent } : null
        return delay({ id: row.id, split, collapsed })
      },
      // 比照資料庫 delete_category：大分類改套同收支的「其他」、小分類改套同大分類的「其他X」，並加上同名標籤；
      // 小分類刪到只剩「其他X」就收回單層。有小分類的大分類不能刪除
      async remove(id) {
        const c = db.categories.find((x) => x.id === id)
        if (['其他', '漏記'].includes(c.name) && !c.parent_id) throw new ApiError('invalid', `「${c.name}」不能刪除`)
        if (db.categories.some((x) => x.parent_id === id)) throw new ApiError('invalid', `「${c.name}」還有小分類，請先刪除小分類`)
        const parent = c.parent_id ? db.categories.find((x) => x.id === c.parent_id) : null
        if (parent && c.name === `其他${parent.name}`) throw new ApiError('invalid', `「${c.name}」不能刪除`)
        const other = parent
          ? db.categories.find((x) => x.parent_id === parent.id && x.name === `其他${parent.name}`)
          : db.categories.find((x) => x.kind === c.kind && x.name === '其他' && !x.parent_id)
        const used = db.transactions.filter((t) => t.category_id === id)
        const usedRules = db.rules.filter((r) => r.category_id === id)
        if (used.length || usedRules.length) {
          let tag = db.tags.find((t) => t.name.trim().toLowerCase() === c.name.trim().toLowerCase())
          if (!tag) db.tags.push((tag = { id: uid(), name: c.name }))
          for (const t of used) {
            t.category_id = other.id
            if (!t.tags.includes(tag.id)) t.tags.push(tag.id)
          }
          for (const r of usedRules) {
            r.category_id = other.id
            if (!r.tags.includes(tag.id)) r.tags.push(tag.id)
          }
        }
        db.categories = db.categories.filter((x) => x.id !== id)
        if (parent) collapse(parent.id)
        return delay({ movedTxns: used.length, movedRules: usedRules.length })
      },
    },

    tags: {
      async list() {
        return delay([...db.tags].sort((a, b) => a.name.localeCompare(b.name, 'zh-Hant')))
      },
      async getOrCreate(name) {
        let tag = db.tags.find((x) => x.name.toLowerCase() === name.trim().toLowerCase())
        if (!tag) db.tags.push((tag = { id: uid(), name: name.trim() }))
        return delay(tag.id)
      },
      async rename(id, name) {
        if (db.tags.some((x) => x.id !== id && x.name.toLowerCase() === name.trim().toLowerCase())) {
          throw new ApiError('duplicate', '已有同名標籤')
        }
        const tag = db.tags.find((x) => x.id === id)
        tag.name = name.trim()
        return delay(tag)
      },
      async remove(id) {
        db.tags = db.tags.filter((x) => x.id !== id)
        for (const t of db.transactions) t.tags = t.tags.filter((x) => x !== id)
        for (const r of db.rules) r.tags = r.tags.filter((x) => x !== id)
        return delay(null)
      },
    },

    // 固定收支：比照資料庫（儲存後立刻補產生到今天；刪除規則時交易保留）
    recurring: {
      async list() {
        return delay(
          db.rules.map((r) => {
            const is_finished = isRuleFinished(r)
            return {
              ...r,
              is_finished,
              next_run_date: is_finished ? null : adjustWeekend(r.next_date, r.weekend_adjust),
              lines: r.lines ?? [],
              tags: r.tags.map((id) => db.tags.find((x) => x.id === id)).filter(Boolean),
            }
          }),
        )
      },
      async save({ rule, tagNames = [] }) {
        const t = today()
        const tags = tagNames.map((name) => {
          let tag = db.tags.find((x) => x.name.toLowerCase() === name.toLowerCase())
          if (!tag) db.tags.push((tag = { id: uid(), name }))
          return tag.id
        })
        // 拆帳規則（比照資料庫）：category_id＝第一行、amount＝總額；不到 2 行＝一般規則
        const lines = (rule.lines ?? []).length > 1 ? rule.lines.map((l) => ({ ...l, note: (l.note ?? '').trim() })) : []
        if (lines.length) {
          const acc = db.accounts.find((a) => a.id === rule.account_id)
          if (rule.type !== 'expense') throw new ApiError('invalid', '只有支出可以拆帳')
          if (acc?.currency !== 'TWD') throw new ApiError('invalid', '拆帳目前只支援台幣帳戶')
          rule = { ...rule, category_id: lines[0].category_id, amount: lines.reduce((s, l) => s + l.amount, 0) }
        }
        rule = { ...rule, lines }
        let r = db.rules.find((x) => x.id === rule.id)
        if (!r) {
          r = { ...rule, tags, generated_count: 0, last_date: null, created_at: new Date().toISOString() }
          r.next_date = nextOccurrence(r, r.start_date)
          db.rules.push(r)
        } else {
          if (rule.start_date !== r.start_date && r.generated_count > 0) throw new ApiError('invalid', '已產生過交易的固定收支不可更改開始日')
          const key = (x) => JSON.stringify([x.freq, x.interval, x.weekdays, x.month_day, x.month_of_year, x.start_date])
          const changed = key(rule) !== key(r)
          const removed = r.tags.filter((id) => !tags.includes(id))
          Object.assign(r, rule, { tags })
          if (changed) r.next_date = nextOccurrence(r, r.last_date ? (addDays(r.last_date, 1) > t ? addDays(r.last_date, 1) : t) : r.start_date)
          dropUnusedTags(removed)
        }
        while (!isRuleFinished(r) && adjustWeekend(r.next_date, r.weekend_adjust) <= t) {
          const base = {
            date: adjustWeekend(r.next_date, r.weekend_adjust), type: r.type, account_id: r.account_id, to_account_id: null,
            to_amount: null, estimated_amount: null, original_amount: null, original_currency: null, fee: null,
            note: r.note, line_note: '', settled_at: null, split_id: null, recurring_rule_id: r.id, occurrence_date: r.next_date,
          }
          if (r.lines?.length > 1) {
            // 拆帳規則：一筆拆帳（各行共用 split_id，行的順序＝created_at）
            const sid = uid()
            const now = Date.now()
            r.lines.forEach((l, i) => db.transactions.push({
              ...base, id: uid(), category_id: l.category_id, amount: l.amount, line_note: l.note, split_id: sid,
              tags: [...r.tags], created_at: new Date(now + i).toISOString(),
            }))
          } else {
            db.transactions.push({ ...base, id: uid(), category_id: r.category_id, amount: r.amount, tags: [...r.tags], created_at: new Date().toISOString() })
          }
          r.generated_count++
          r.last_date = r.next_date
          r.next_date = nextOccurrence(r, addDays(r.next_date, 1))
        }
        return delay({ id: r.id, generatedCount: r.generated_count })
      },
      async remove(id) {
        const removed = db.rules.find((x) => x.id === id)?.tags ?? []
        db.rules = db.rules.filter((x) => x.id !== id)
        for (const t of db.transactions) if (t.recurring_rule_id === id) t.recurring_rule_id = null
        dropUnusedTags(removed)
        return delay(null)
      },
      async txnCount(id) {
        return delay(new Set(db.transactions.filter((t) => t.recurring_rule_id === id).map((t) => t.split_id ?? t.id)).size)
      },
    },

    settings: {
      async currencies() {
        return delay(DEFAULT_CURRENCIES.map((c, i) => ({ ...c, sort_order: i })))
      },
      async get() {
        return delay({ base_currency: 'TWD' })
      },
      async defaultRates() {
        return delay(db.defaultRates)
      },
      async setDefaultRate(currency, rate) {
        db.defaultRates = db.defaultRates.filter((r) => r.currency !== currency).concat({ currency, rate })
        return delay({ currency, rate })
      },
      async removeDefaultRate(currency) {
        db.defaultRates = db.defaultRates.filter((r) => r.currency !== currency)
        return delay(null)
      },
    },

    export: {
      async download() {
        throw new ApiError('unknown', '示範模式無法匯出')
      },
    },
  }
}
