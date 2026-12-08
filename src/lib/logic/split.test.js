import { describe, it, expect } from 'vitest'
import { createEmptyForm, validateForm } from './transactionForm.js'
import { startSplit, addLine, removeLine, editLineAmount, fillAuto, validateSplit, splitToPayload, unsplitPayload, linesToSplit, splitTotals, mergeSplits, splitAmounts, canSplit, endSplit } from './split.js'
import { splitView } from './display.js'

const ctx = { baseCurrency: 'TWD', currencies: [{ code: 'TWD', minor_unit: 0 }], accounts: [{ id: 'cube', name: 'Cube', currency: 'TWD' }] }
const form = () => ({ ...createEmptyForm({ lastAccountId: 'cube' }), categoryId: 'lunch', amount: '1298' })

describe('拆帳表單', () => {
  it('開始拆帳：第一行沿用分類與表單 id，第二行自動補差額', () => {
    const f = form()
    startSplit(f, ctx)
    expect(f.split.lines).toHaveLength(2)
    expect(f.split.lines[0]).toMatchObject({ id: f.id, categoryId: 'lunch', amount: '', auto: false })
    expect(f.split.lines[1]).toMatchObject({ amount: '1298', auto: true })
  })

  it('填第一行 → 最後一行補差額；總額改了也重算', () => {
    const f = form()
    startSplit(f, ctx)
    editLineAmount(f, 0, '528', ctx)
    expect(f.split.lines[1].amount).toBe('770')
    f.amount = '1300'
    fillAuto(f, ctx)
    expect(f.split.lines[1].amount).toBe('772')
  })

  it('手動改最後一行後不再自動補；差額提示', () => {
    const f = form()
    startSplit(f, ctx)
    f.split.lines[1].categoryId = 'adv'
    editLineAmount(f, 0, '528', ctx)
    editLineAmount(f, 1, '700', ctx)
    expect(f.split.lines[1].auto).toBe(false)
    const { ok, errors } = validateSplit(f, ctx)
    expect(ok).toBe(false)
    expect(errors.splitSum).toBe('各行加起來 1,228 TWD，還差 70 TWD')
  })

  it('新增一行：原本自動那行清空改手動，新的一行接手', () => {
    const f = form()
    startSplit(f, ctx)
    editLineAmount(f, 0, '500', ctx)
    addLine(f, ctx)
    expect(f.split.lines[1]).toMatchObject({ amount: '', auto: false })
    expect(f.split.lines[2]).toMatchObject({ amount: '798', auto: true })
  })

  it('刪到只剩一行 → 變回一般交易，記住原本的 split id', () => {
    const f = form()
    startSplit(f, ctx)
    const sid = f.split.id
    f.split.lines[0].categoryId = 'food'
    removeLine(f, 1, ctx)
    expect(f.split).toBeNull()
    expect(f.categoryId).toBe('food')
    expect(f.splitWas).toBe(sid)
  })

  it('刪除自動那一行 → 新的最後一行變自動', () => {
    const f = form()
    startSplit(f, ctx)
    addLine(f, ctx)
    editLineAmount(f, 0, '500', ctx)
    removeLine(f, 2, ctx)
    expect(f.split.lines[1].auto).toBe(true)
    expect(f.split.lines[1].amount).toBe('798')
  })

  it('驗證：分類必填；拆帳時一般的分類欄位不檢查', () => {
    const f = form()
    startSplit(f, ctx)
    f.categoryId = null
    const r = validateSplit(f, ctx)
    expect(r.errors.lines[1].categoryId).toBe('請選擇分類')
    expect(validateForm(f, ctx).errors.categoryId).toBeUndefined()
  })

  it('轉成 save_split 參數', () => {
    const f = form()
    startSplit(f, ctx)
    f.split.lines[1].categoryId = 'adv'
    editLineAmount(f, 0, '528', ctx)
    f.note = ' 大戶屋 '
    const p = splitToPayload(f, ['朋友'], ctx)
    expect(p.split).toMatchObject({ id: f.split.id, account_id: 'cube', note: '大戶屋' })
    expect(p.split.lines.map((l) => [l.category_id, l.amount])).toEqual([['lunch', 528], ['adv', 770]])
    expect(p.tagNames).toEqual(['朋友'])
  })

  it('每一行有自己的備註（可空白、去頭尾空白），整筆備註照舊共用', () => {
    const f = form()
    startSplit(f, ctx)
    expect(f.split.lines.map((l) => l.note)).toEqual(['', ''])
    addLine(f, ctx)
    expect(f.split.lines[2].note).toBe('')
    f.note = '7-11'
    f.split.lines[0].note = ' 隔天早餐 '
    f.split.lines[1].note = '宵夜'
    const p = splitToPayload(f, [], ctx)
    expect(p.split.note).toBe('7-11')
    expect(p.split.lines.map((l) => l.note)).toEqual(['隔天早餐', '宵夜', ''])
  })

  it('既有拆帳載入表單：行備註來自 line_note', () => {
    const s = linesToSplit('s', [
      { id: 'a', category_id: 'lunch', amount: 51, line_note: '隔天早餐' },
      { id: 'b', category_id: 'adv', amount: 38 },
    ], ctx)
    expect(s.lines.map((l) => l.note)).toEqual(['隔天早餐', ''])
  })

  it('能不能拆', () => {
    expect(canSplit({ type: 'expense' }, { accountCurrency: 'TWD' })).toBe(true)
    expect(canSplit({ type: 'income' }, {})).toBe(false)
    // 外幣刷卡也可以拆（2026-12-08）；外幣現金帳戶不行
    expect(canSplit({ type: 'expense', isForeign: true }, { accountCurrency: 'TWD' })).toBe(true)
    expect(canSplit({ type: 'expense' }, { online: false })).toBe(false)
    // 外幣現金帳戶也可以拆（2026-12-08）；設了重複時只限主幣別帳戶
    expect(canSplit({ type: 'expense' }, { accountCurrency: 'JPY' })).toBe(true)
    expect(canSplit({ type: 'expense' }, { accountCurrency: 'JPY', repeating: true })).toBe(false)
    // 固定收支也可以拆（2026-11-26）
    expect(canSplit({ type: 'expense' }, { repeating: true })).toBe(true)
    expect(canSplit({ type: 'expense', split: {} }, { online: false })).toBe(true)
  })

  it('endSplit 沒在拆帳時不出錯', () => {
    const f = form()
    endSplit(f)
    expect(f.categoryId).toBe('lunch')
  })
})

describe('拆帳清單', () => {
  const l1 = { id: 'l1', split_id: 's', date: '2026-11-08', type: 'expense', account_id: 'cube', category_id: 'lunch', amount: 528, counted_amount: 528, note: '大戶屋', created_at: '1', tags: [] }
  const l2 = { ...l1, id: 'l2', category_id: 'adv', amount: 770, counted_amount: 770, created_at: '2' }
  const other = { ...l1, id: 'x', split_id: null }
  const cats = new Map([['lunch', { id: 'lunch', name: '午餐', kind: 'expense' }], ['adv', { id: 'adv', name: '代墊', kind: 'expense' }]])
  const vctx = (extra) => ({ accountsById: new Map([['cube', ctx.accounts[0]]]), categoriesById: cats, currencies: ctx.currencies, ...extra })

  it('同一個 split_id 併成一列（第一次出現的位置），行依建立順序', () => {
    const items = mergeSplits([other, l2, l1])
    expect(items).toHaveLength(2)
    expect(items[1].split.lines.map((l) => l.id)).toEqual(['l1', 'l2'])
  })

  it('沒篩分類：主金額＝總額，明細列出每一行', () => {
    const [it0] = mergeSplits([l1, l2])
    const v = splitView(it0.split, vctx({}))
    expect(v.amountText).toBe('-1,298 TWD')
    expect(v.detailText).toBe('午餐 $528・代墊 $770')
    expect(v.title).toBe('大戶屋')
  })

  it('篩了分類：主金額＝符合的行，小字標總額', () => {
    const [it0] = mergeSplits([l1], new Map([['s', [l1, l2]]]))
    const v = splitView(it0.split, vctx({ categoryFiltered: true }))
    expect(v.amountText).toBe('-528 TWD')
    expect(v.detailText).toBe('午餐（共 1,298 TWD）')
    expect(splitAmounts(it0.split, true)).toMatchObject({ total: 1298, main: 528, partial: true })
  })

  it('有行備註就顯示行備註，沒有時顯示分類名稱', () => {
    const n1 = { ...l1, line_note: '自己' }
    const [it0] = mergeSplits([n1, l2])
    expect(splitView(it0.split, vctx({})).detailText).toBe('自己 $528・代墊 $770')
    const [it1] = mergeSplits([n1], new Map([['s', [n1, l2]]]))
    expect(splitView(it1.split, vctx({ categoryFiltered: true })).detailText).toBe('自己（共 1,298 TWD）')
  })
})

describe('外幣刷卡拆帳（2026-12-08）', () => {
  const fctx = { ...ctx, currencies: [{ code: 'TWD', minor_unit: 0 }, { code: 'JPY', minor_unit: 0 }, { code: 'USD', minor_unit: 2 }] }
  const jpy = () => ({ ...createEmptyForm({ lastAccountId: 'cube' }), categoryId: 'dinner', isForeign: true, originalCurrency: 'JPY', originalAmount: '6000' })

  it('總額與各行都是原幣：最後一行補差額、差額提示用原幣', () => {
    const f = jpy()
    startSplit(f, fctx)
    expect(f.split.lines[1].amount).toBe('6000')
    editLineAmount(f, 0, '3000', fctx)
    expect(f.split.lines[1].amount).toBe('3000')
    editLineAmount(f, 1, '2000', fctx)
    expect(validateSplit(f, fctx).errors.splitSum).toBe('各行加起來 5,000 JPY，還差 1,000 JPY')
  })

  it('小數位依原幣：日幣不能有小數、美金可以兩位', () => {
    const f = jpy()
    startSplit(f, fctx)
    editLineAmount(f, 0, '10.5', fctx)
    expect(validateSplit(f, fctx).errors.lines[0].amount).toBe('請輸入整數金額')
    const u = { ...jpy(), originalCurrency: 'USD', originalAmount: '20.50' }
    startSplit(u, fctx)
    editLineAmount(u, 0, '10.25', fctx)
    expect(u.split.lines[1].amount).toBe('10.25')
  })

  it('payload：預估中不帶實際金額；各行帶 original_amount', () => {
    const f = jpy()
    startSplit(f, fctx)
    f.split.lines[1].categoryId = 'adv'
    editLineAmount(f, 0, '3000', fctx)
    const { split } = splitToPayload(f, [], fctx)
    expect(split).toMatchObject({ original_currency: 'JPY', amount: null, fee: null })
    expect(split.lines.map((l) => [l.original_amount, l.amount])).toEqual([[3000, undefined], [3000, undefined]])
  })

  it('payload：回壓帶整筆實際台幣與手續費；沒填實際金額時手續費不送', () => {
    const f = { ...jpy(), amount: '1290', fee: '19' }
    startSplit(f, fctx)
    expect(splitToPayload(f, [], fctx).split).toMatchObject({ amount: 1290, fee: 19 })
    f.amount = ''
    expect(splitToPayload(f, [], fctx).split).toMatchObject({ amount: null, fee: null })
  })

  it('取消拆帳：一行帶原幣總額', () => {
    const f = { ...jpy(), splitWas: 's1', amount: '1290', fee: '19' }
    const { split } = unsplitPayload(f, [], fctx)
    expect(split).toMatchObject({ id: 's1', original_currency: 'JPY', amount: 1290, fee: 19 })
    expect(split.lines).toEqual([{ id: f.id, category_id: 'dinner', original_amount: 6000 }])
  })

  it('既有拆帳載入：各行為原幣；整筆的原幣總額、實際台幣、手續費', () => {
    const lines = [
      { id: 'a', category_id: 'dinner', original_amount: 3000, original_currency: 'JPY', amount: 645, fee: 19 },
      { id: 'b', category_id: 'adv', original_amount: 3000, original_currency: 'JPY', amount: 645, fee: null },
    ]
    expect(linesToSplit('s', lines, fctx).lines.map((l) => l.amount)).toEqual(['3000', '3000'])
    expect(splitTotals(lines, fctx)).toEqual({ originalAmount: '6000', amount: '1290', fee: '19' })
    const pending = lines.map((l) => ({ ...l, amount: null, fee: null, estimated_amount: 650 }))
    expect(splitTotals(pending, fctx)).toEqual({ originalAmount: '6000', amount: '', fee: '' })
    expect(splitTotals([{ amount: 51 }, { amount: 38 }], fctx)).toEqual({ amount: '89' })
  })

  it('清單：預估中明細顯示原幣、回壓後顯示台幣；預估標記、原幣總額', () => {
    const view = (all) =>
      splitView({ id: 's', lines: all, all }, {
        accountsById: new Map([['cube', { id: 'cube', name: 'Cube', currency: 'TWD' }]]),
        categoriesById: new Map([['dinner', { id: 'dinner', name: '晚餐' }], ['adv', { id: 'adv', name: '代墊' }]]),
        currencies: fctx.currencies,
      })
    const base = { account_id: 'cube', original_currency: 'JPY', original_amount: 3000, note: '燒肉' }
    const pending = [
      { ...base, category_id: 'dinner', is_pending: true, counted_amount: 650 },
      { ...base, category_id: 'adv', is_pending: true, counted_amount: 650 },
    ]
    expect(view(pending)).toMatchObject({ detailText: '晚餐 ¥3,000・代墊 ¥3,000', isPending: true, amountText: '-1,300 TWD', originalText: '-6,000 JPY' })
    const settled = [
      { ...base, category_id: 'dinner', is_pending: false, counted_amount: 664 },
      { ...base, category_id: 'adv', is_pending: false, counted_amount: 645 },
    ]
    expect(view(settled)).toMatchObject({ detailText: '晚餐 $664・代墊 $645', isPending: false, amountText: '-1,309 TWD' })
  })
})

describe('外幣現金帳戶拆帳（2026-12-08）', () => {
  const cctx = { ...ctx, currencies: [{ code: 'TWD', minor_unit: 0 }, { code: 'JPY', minor_unit: 0 }], accounts: [...ctx.accounts, { id: 'jpy', name: '日幣', currency: 'JPY' }] }
  it('差額提示、載入用帳戶幣別', () => {
    const f = { ...createEmptyForm({ lastAccountId: 'jpy' }), categoryId: 'dinner', amount: '6000' }
    startSplit(f, cctx)
    editLineAmount(f, 0, '2000', cctx)
    editLineAmount(f, 1, '3000', cctx)
    expect(validateSplit(f, cctx).errors.splitSum).toBe('各行加起來 5,000 JPY，還差 1,000 JPY')
    expect(splitTotals([{ account_id: 'jpy', amount: 3000 }, { account_id: 'jpy', amount: 3000 }], cctx)).toEqual({ amount: '6000' })
  })
  it('清單明細用該幣別符號、全部帳戶時標「不計入」', () => {
    const all = [
      { account_id: 'jpy', category_id: 'dinner', amount: 3000, counted_amount: 3000, note: '居酒屋' },
      { account_id: 'jpy', category_id: 'adv', amount: 3000, counted_amount: 3000, note: '居酒屋' },
    ]
    const v = splitView({ id: 's', lines: all, all }, {
      accountsById: new Map([['jpy', { id: 'jpy', name: '日幣', currency: 'JPY' }]]),
      categoriesById: new Map([['dinner', { id: 'dinner', name: '晚餐' }], ['adv', { id: 'adv', name: '代墊' }]]),
      currencies: cctx.currencies,
      scopeCurrency: 'TWD',
    })
    expect(v).toMatchObject({ detailText: '晚餐 ¥3,000・代墊 ¥3,000', amountText: '-6,000 JPY', note: '不計入' })
  })
})
