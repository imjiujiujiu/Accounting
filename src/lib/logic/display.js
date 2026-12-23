// 畫面顯示用的純函式：金額文字、日期標題、清單每一列要顯示什麼。手機與電腦共用。
import { minorUnitOf } from './money.js'
import { isAll } from './period.js'
import { deltaForAccount } from './transactionForm.js'
import { CATEGORY_ICON_KEYS } from './categoryIcons.js'
import { isUncountedAdvance } from './advance.js'
import { splitAmounts } from './split.js'

const WEEK = ['日', '一', '二', '三', '四', '五', '六']
const numberFormats = new Map()

function numberFormat(digits) {
  if (!numberFormats.has(digits)) {
    numberFormats.set(digits, new Intl.NumberFormat('en-US', { minimumFractionDigits: digits, maximumFractionDigits: digits }))
  }
  return numberFormats.get(digits)
}

/** 最小單位整數 → 「1,234 TWD」（不帶正負號）。null 回傳 '—' */
export function formatAmount(minor, code = 'TWD', currencies) {
  if (minor === null || minor === undefined) return '—'
  const mu = minorUnitOf(code, currencies)
  return `${numberFormat(mu).format(Math.abs(minor) / 10 ** mu)} ${code}`
}

/** 最小單位整數 → 「1,234」（不帶幣別與正負號）。null 回傳 '—' */
export function formatNumber(minor, code = 'TWD', currencies) {
  if (minor === null || minor === undefined) return '—'
  const mu = minorUnitOf(code, currencies)
  return numberFormat(mu).format(Math.abs(minor) / 10 ** mu)
}

/** 帶正負號：「+49,738 TWD」「-120 TWD」「0 TWD」 */
export function formatSigned(minor, code = 'TWD', currencies) {
  if (minor === null || minor === undefined) return '—'
  const sign = minor > 0 ? '+' : minor < 0 ? '-' : ''
  return sign + formatAmount(minor, code, currencies)
}

/** '2026-09-05' → '09/05 (六)' */
export function dayLabel(date) {
  const [y, m, d] = date.split('-').map(Number)
  const dow = new Date(Date.UTC(y, m - 1, d)).getUTCDay()
  return `${String(m).padStart(2, '0')}/${String(d).padStart(2, '0')} (${WEEK[dow]})`
}

/** 期間選擇器上的文字：「2026/10/01 ~ 2026/10/31」，全部為「全部」 */
export function rangeLabel(range) {
  if (isAll(range)) return '全部'
  const f = (s) => s.replaceAll('-', '/')
  return range.from === range.to ? f(range.from) : `${f(range.from)} ~ ${f(range.to)}`
}

// 分類圖示：有自選（categories.icon，且在可選清單裡）用自選的；
// 沒選時依名稱對應預設分類，對不到的（自訂分類）用通用的分類圖示 category（2026-11-17）。
const CATEGORY_ICONS = {
  expense: {
    餐飲: 'food', 交通: 'bus', 購物: 'shopping', 居住: 'home', 娛樂: 'entertainment', 醫療: 'medical',
    學習: 'learn', 捐贈: 'donate', 投資: 'invest', 送禮: 'gift', 代墊: 'handshake', 漏記: 'help', 其他: 'otherExpense',
  },
  // 獎金、投資收益為舊版預設，保留對應
  income: { 薪水: 'salary', 回饋: 'redeem', 投資: 'stock', 代墊: 'handshake', 漏記: 'help', 其他: 'otherIncome', 獎金: 'gift', 投資收益: 'stock' },
}
const FALLBACK_ICON = { expense: 'category', income: 'category' }

/**
 * 補上 parent_icon：小分類沒選圖示時沿用大分類的圖示（兩層分類，需求 3.3）。
 * 回傳新陣列，不改原本的物件。
 */
export function withParentIcons(categories) {
  const byId = new Map(categories.map((c) => [c.id, c]))
  return categories.map((c) => {
    const p = c.parent_id ? byId.get(c.parent_id) : null
    return p ? { ...c, parent_icon: categoryIcon(p) } : c
  })
}

export function categoryIcon(category) {
  if (!category) return 'category'
  if (category.icon && CATEGORY_ICON_KEYS.has(category.icon)) return category.icon
  // 小分類沒選圖示：沿用大分類（api.categories.list 會帶上 parent_icon）
  if (category.parent_icon) return category.parent_icon
  return CATEGORY_ICONS[category.kind]?.[category.name] ?? FALLBACK_ICON[category.kind] ?? 'category'
}

/**
 * 清單一列要顯示的內容。
 * ctx：{ accountsById: Map, categoriesById: Map, currencies, accountId（左上角選的帳戶，null＝全部）,
 *        advanceCounted（代墊是否計入收支，見 advance.js；未給＝計入）}
 * 回傳：{ title, icon, categoryId, tone, accountName, toAccountName, isPending, foreignText, amountText, amountTone }
 *   tone：'income' | 'expense' | 'transfer'（圖示顏色）
 */
export function rowView(txn, ctx) {
  const acc = ctx.accountsById.get(txn.account_id)
  const cur = acc?.currency ?? 'TWD'
  const cat = txn.category_id ? ctx.categoriesById.get(txn.category_id) : null
  const cs = ctx.currencies

  if (txn.type === 'transfer') {
    const to = ctx.accountsById.get(txn.to_account_id)
    const toCur = to?.currency ?? cur
    let amountText
    if (ctx.accountId) {
      const sel = ctx.accountsById.get(ctx.accountId)
      const delta = deltaForAccount(txn, ctx.accountId)
      amountText = formatSigned(delta, sel?.currency ?? cur, cs)
    } else {
      amountText = formatAmount(txn.amount, cur, cs)
    }
    return {
      title: txn.note || '轉帳',
      icon: 'transfer',
      tone: 'transfer',
      accountName: acc?.name ?? '—',
      toAccountName: to?.name ?? '—',
      isPending: false,
      // 跨幣別換錢：另外標出轉入的外幣金額
      foreignText: toCur !== cur ? `→ ${formatAmount(txn.to_amount, toCur, cs)}` : '',
      originalText: toCur !== cur ? `→ ${formatAmount(txn.to_amount, toCur, cs)}` : '',
      amountText,
      amountTone: 'transfer',
    }
  }

  const sign = txn.type === 'income' ? 1 : -1
  const counted = txn.counted_amount ?? null
  // 校正餘額的漏記，使用者勾了「不計入收支」
  const uncounted = !!txn.uncounted
  return {
    title: txn.note || cat?.name || (txn.type === 'income' ? '收入' : '支出'),
    icon: categoryIcon(cat),
    categoryId: cat?.id ?? null,
    tone: txn.type,
    accountName: acc?.name ?? '—',
    toAccountName: '',
    isPending: !!txn.is_pending,
    foreignText:
      txn.original_amount != null ? `${sign < 0 ? '-' : '+'} ${formatAmount(txn.original_amount, txn.original_currency, cs)}` : '',
    amountText: counted === null ? '—' : formatSigned(sign * counted, cur, cs),
    // 代墊在「全部帳戶」不計入收支：金額改灰色（同轉帳）
    amountTone: uncounted || isUncountedAdvance(txn, ctx.categoriesById, ctx.advanceCounted ?? true) ? 'transfer' : txn.type,
    // 金額下方的小字：不計入時說明（提案）
    note: uncounted || isUncountedAdvance(txn, ctx.categoriesById, ctx.advanceCounted ?? true)
      ? '不計入'
      : ctx.scopeCurrency && cur !== ctx.scopeCurrency ? '不計入' : '',
    noteTitle: uncounted
      ? '漏記：校正時選擇不計入收支'
      : isUncountedAdvance(txn, ctx.categoriesById, ctx.advanceCounted ?? true)
      ? '代墊：選「全部帳戶」時不計入收支'
      : '外幣錢包：不計入台幣合計',
    originalText: txn.original_amount != null ? `${sign < 0 ? '-' : '+'}${formatAmount(txn.original_amount, txn.original_currency, cs)}` : '',
  }
}

// 拆帳明細裡的外幣金額用符號（「晚餐 ¥3,000」）；沒有列出的幣別寫成「3,000 XXX」
const SYMBOLS = { JPY: '¥', KRW: '₩', USD: 'US$', EUR: '€', GBP: '£', CNY: 'CN¥', HKD: 'HK$', THB: '฿' }
function shortAmount(minor, code, cs) {
  const n = formatAmount(minor, code, cs).replace(/ [A-Z]+$/, '')
  return SYMBOLS[code] ? `${SYMBOLS[code]}${n}` : `${n} ${code}`
}

/**
 * 清單一列（拆帳，見 split.js 的 mergeSplits）。ctx 同 rowView，另需 categoryFiltered（有沒有篩分類）。
 * 沒篩分類：主金額＝總額，明細「午餐 $528・代墊 $770」；有篩分類：主金額＝符合的行加總，明細「午餐（共 1,298 TWD）」。
 * 明細的每一行：有行備註（line_note）就顯示行備註，否則顯示分類名稱（例：「隔天早餐 $51・宵夜 $38・其他餐飲 $45」）。
 * 外幣刷卡（2026-12-08）：預估中明細顯示原幣（「晚餐 ¥3,000・代墊 ¥3,000」），回壓後顯示台幣（含手續費）；
 *   主金額＝各行計入金額加總（預估／實際台幣），金額下方小字＝原幣總額，同一般外幣刷卡。
 */
export function splitView(split, ctx) {
  const first = split.all[0]
  const acc = ctx.accountsById.get(first.account_id)
  const cur = acc?.currency ?? 'TWD'
  const cs = ctx.currencies
  const catOf = (l) => ctx.categoriesById.get(l.category_id)
  const labelOf = (l) => l.line_note || catOf(l)?.name || '—'
  const { total, main, partial, shown } = splitAmounts(split, !!ctx.categoryFiltered)
  const num = (n) => formatAmount(n, cur, cs).replace(/ [A-Z]+$/, '')
  const foreign = first.original_amount != null
  const pending = split.all.some((l) => l.is_pending)
  const ocur = first.original_currency
  // 主幣別帳戶用「$」；外幣現金帳戶用該幣別（「¥3,000」）
  const local = (n) => (cur === (ctx.baseCurrency ?? 'TWD') ? `$${num(n)}` : shortAmount(n, cur, cs))
  const lineAmount = (l) => (foreign && pending ? shortAmount(l.original_amount, ocur, cs) : local(l.counted_amount ?? 0))
  const detailText = partial
    ? `${shown.map(labelOf).join('・')}（共 ${formatAmount(total, cur, cs)}）`
    : split.all.map((l) => `${labelOf(l)} ${lineAmount(l)}`).join('・')
  const origTotal = foreign ? split.all.reduce((a, l) => a + (l.original_amount ?? 0), 0) : null
  const allUncounted = shown.every((l) => isUncountedAdvance(l, ctx.categoriesById, ctx.advanceCounted ?? true))
  return {
    title: first.note || catOf(first)?.name || '支出',
    icon: categoryIcon(catOf(first)),
    categoryId: first.category_id ?? null,
    tone: 'expense',
    accountName: acc?.name ?? '—',
    toAccountName: '',
    isPending: pending,
    // 預估中明細已是原幣，不再重複原幣總額
    foreignText: foreign && !pending ? `- ${formatAmount(origTotal, ocur, cs)}` : '',
    originalText: foreign ? `-${formatAmount(origTotal, ocur, cs)}` : '',
    detailText,
    amountText: formatSigned(-main, cur, cs),
    amountTone: allUncounted ? 'transfer' : 'expense',
    // 部分行不計入（代墊）時，標出實際計入的金額（提案）
    // 外幣現金帳戶：不算進台幣合計（同一般外幣錢包的交易）
    note: allUncounted || (ctx.scopeCurrency && cur !== ctx.scopeCurrency)
      ? '不計入'
      : (() => {
          const c = shown.filter((l) => !isUncountedAdvance(l, ctx.categoriesById, ctx.advanceCounted ?? true))
          if (c.length === shown.length) return ''
          return `計入 ${formatSigned(-c.reduce((a, l) => a + (l.counted_amount ?? 0), 0), cur, cs).replace(/ [A-Z]+$/, '')}`
        })(),
    noteTitle: ctx.scopeCurrency && cur !== ctx.scopeCurrency ? '外幣錢包：不計入台幣合計' : '代墊：選「全部帳戶」時不計入收支',
  }
}

/**
 * 依日期分組，並算每日合計。合計規則與上方合計相同：
 * 轉帳不計；代墊在不計入時不計（ctx.advanceCounted）；只計 scopeCurrency 的帳戶（全部帳戶＝主幣別；選單一帳戶＝該帳戶幣別）；預估無預估值者不計。
 */
export function groupByDay(rows, ctx, scopeCurrency = 'TWD') {
  const groups = []
  let cur = null
  for (const t of rows) {
    if (!cur || cur.date !== t.date) {
      cur = { date: t.date, label: dayLabel(t.date), total: 0, rows: [] }
      groups.push(cur)
    }
    cur.rows.push(t)
    if (t.type === 'transfer' || t.counted_amount == null || t.uncounted) continue
    if (isUncountedAdvance(t, ctx.categoriesById ?? new Map(), ctx.advanceCounted ?? true)) continue
    const acc = ctx.accountsById.get(t.account_id)
    if ((acc?.currency ?? 'TWD') !== scopeCurrency) continue
    cur.total += t.type === 'income' ? t.counted_amount : -t.counted_amount
  }
  return groups.map((g) => ({ ...g, totalText: formatSigned(g.total, scopeCurrency, ctx.currencies) }))
}
