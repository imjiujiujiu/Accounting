import { describe, it, expect } from 'vitest'
import { parseBalance, txnPreset, transferPreset } from './balanceCheck.js'
import { createDemoApi } from '../api/demo.js'
import { today, addDays } from './period.js'
import { rowView, groupByDay } from './display.js'

describe('校正餘額：輸入與補記帶入', () => {
  it('解析實際金額', () => {
    expect(parseBalance('4,650', 0)).toBe(4650)
    expect(parseBalance('-1200', 0)).toBe(-1200)
    expect(parseBalance('0', 0)).toBe(0)
    expect(parseBalance(' ', 0)).toBe(null)
    expect(parseBalance('abc', 0)).toBeNaN()
  })
  it('少錢帶支出／轉出，多錢帶收入／轉入', () => {
    const a = { id: 'a', currency: 'TWD' }
    expect(txnPreset(a, -350, 0)).toEqual({ type: 'expense', accountId: 'a', amount: '350' })
    expect(txnPreset(a, 20, 0).type).toBe('income')
    expect(transferPreset(a, -350, 0, 'TWD')).toEqual({ type: 'transfer', accountId: 'a', amount: '350' })
    expect(transferPreset(a, 350, 0, 'TWD')).toMatchObject({ accountId: null, toAccountId: 'a', amount: '350', toAmount: '' })
    expect(transferPreset({ id: 'k', currency: 'KRW' }, 500, 0, 'TWD')).toMatchObject({ toAccountId: 'k', amount: '', toAmount: '500' })
  })
})

describe('校正餘額（示範模式比照資料庫）', () => {
  const cash = async (api) => (await api.accounts.list()).find((a) => a.id === 'a-cash')
  const missed = async (api) => (await api.transactions.list({})).rows.find((t) => t.balance_check_id)
  const spend = (id, date, amount) => ({
    txn: { id, date, type: 'expense', account_id: 'a-cash', to_account_id: null, category_id: 'c-expense-午餐', amount, original_amount: null, note: '' },
  })

  it('差額記成漏記；補記之前的扣掉、當天的不扣；歸零時交易消失但保留日期', async () => {
    const api = createDemoApi()
    const before = (await cash(api)).balance
    await api.accounts.checkBalance({ accountId: 'a-cash', actual: before - 350, date: today() })
    expect(await missed(api)).toMatchObject({ type: 'expense', amount: 350, category_id: 'c-expense-漏記' })
    await api.transactions.save(spend('x1', addDays(today(), -1), 120))
    expect((await missed(api)).amount).toBe(230)
    expect((await cash(api)).balance).toBe(before - 350)
    await api.transactions.save(spend('x2', today(), 50))
    expect((await missed(api)).amount).toBe(230)
    expect((await cash(api)).balance).toBe(before - 400)
    await api.transactions.save(spend('x3', addDays(today(), -3), 230))
    expect(await missed(api)).toBeUndefined()
    expect(await cash(api)).toMatchObject({ balance: before - 400, last_check_date: today() })
  })

  it('不計入收支：合計不變、清單標「不計入」；同一天再校正會覆蓋；刪除可復原', async () => {
    const api = createDemoApi()
    const before = (await cash(api)).balance
    const sum = await api.transactions.summary({})
    await api.accounts.checkBalance({ accountId: 'a-cash', actual: before - 100, date: today(), uncounted: true })
    expect((await api.transactions.summary({})).expense).toBe(sum.expense)
    const t = await missed(api)
    const ctx = { accountsById: new Map([['a-cash', { currency: 'TWD', name: '現金' }]]), categoriesById: new Map(), currencies: undefined }
    expect(rowView(t, ctx)).toMatchObject({ note: '不計入', amountTone: 'transfer' })
    expect(groupByDay([t], ctx)[0].total).toBe(0)
    await api.accounts.checkBalance({ accountId: 'a-cash', actual: before - 150, date: today() })
    expect((await missed(api)).amount).toBe(150)
    expect((await api.transactions.summary({})).expense).toBe(sum.expense + 150)
    const row = await api.accounts.removeCheck(t.balance_check_id)
    expect((await cash(api)).balance).toBe(before)
    await api.accounts.restoreCheck(row)
    expect((await cash(api)).balance).toBe(before - 150)
  })

  it('信用卡不能校正', async () => {
    await expect(createDemoApi().accounts.checkBalance({ accountId: 'a-cube', actual: 0, date: today() })).rejects.toThrow('上期帳單')
  })
})
