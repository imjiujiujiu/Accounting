// 校正餘額（需求 3.2）的純邏輯：輸入解析、差額、補記時帶入的欄位。
import { parseAmount, toInputString } from './money.js'

/** 「-1,200」→ 最小單位整數；空白回傳 null；格式不對回傳 NaN */
export function parseBalance(input, minorUnit) {
  const raw = String(input ?? '').trim()
  if (!raw) return null
  const n = parseAmount(raw.replace(/^[-−]/, ''), minorUnit)
  if (n === null || Number.isNaN(n)) return NaN
  return /^[-−]/.test(raw) && n !== 0 ? -n : n
}

/** 補記交易：差額是少錢就帶支出、多錢帶收入 */
export function txnPreset(account, diff, minorUnit) {
  return { type: diff > 0 ? 'income' : 'expense', accountId: account.id, amount: diff ? toInputString(Math.abs(diff), minorUnit) : '' }
}

/** 補記轉帳：少錢＝從這個帳戶轉出；多錢＝轉入這個帳戶。外幣帳戶轉入時金額是轉入金額 */
export function transferPreset(account, diff, minorUnit, baseCurrency) {
  const amount = diff ? toInputString(Math.abs(diff), minorUnit) : ''
  if (diff <= 0) return { type: 'transfer', accountId: account.id, amount }
  const foreign = account.currency !== baseCurrency
  return { type: 'transfer', accountId: null, toAccountId: account.id, amount: foreign ? '' : amount, toAmount: foreign ? amount : '' }
}
