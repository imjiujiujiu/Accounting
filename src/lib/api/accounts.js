// 帳戶：列表（含即時推導的餘額）、新增、修改、停用、刪除。
import { run, assertOnline } from './errors.js'

// 固定五種，不開放自訂
export const ACCOUNT_TYPES = [
  { key: 'cash', label: '現金' },
  { key: 'bank', label: '銀行' },
  { key: 'e_wallet', label: '電子支付' },
  { key: 'credit_card', label: '信用卡' },
  { key: 'other', label: '其他' },
]

// statement_day：信用卡結帳日（1～31，小月取月底；null＝未設定），需要 20261112_statement_day.sql
const EDITABLE = ['name', 'type', 'currency', 'initial_balance', 'sort_order', 'is_active', 'statement_day']

function pick(obj) {
  const out = {}
  for (const k of EDITABLE) if (obj[k] !== undefined) out[k] = obj[k]
  if (typeof out.name === 'string') out.name = out.name.trim()
  return out
}

export function createAccountsApi(db) {
  return {
    /**
     * 所有帳戶（含停用），依排序。每筆含：
     *   balance                   目前餘額（預估以預估值計入）
     *   pending_count             幾筆預估 → 「另有 N 筆預估」
     *   pending_unestimated_count 其中幾筆沒有預估值、未計入
     *   txn_count                 被幾筆交易使用
     *   rule_count                被幾條固定收支使用（未套用 20261023_recurring_rules.sql 時視為 0）
     *   last_check_date           上次校正餘額的日期（沒校正過為 null）
     *   canDelete                 兩者皆為 0 才能刪除
     */
    async list() {
      const { data } = await run(
        db
          .from('account_balances')
          .select('*')
          .order('sort_order', { ascending: true })
          // account_balances view 沒有 created_at，不能用它排序
          .order('name', { ascending: true })
          .order('id', { ascending: true }),
      )
      return (data ?? []).map((a) => ({
        ...a,
        balance: Number(a.balance),
        initial_balance: Number(a.initial_balance),
        rule_count: Number(a.rule_count ?? 0),
        statement_day: a.statement_day ?? null,
        last_check_date: a.last_check_date ?? null,
        canDelete: a.txn_count === 0 && Number(a.rule_count ?? 0) === 0,
      }))
    },

    /** account：{ name, type, currency, initial_balance（最小單位整數）, sort_order, statement_day（僅信用卡） } */
    async create(account) {
      assertOnline()
      const { data } = await run(
        db.from('accounts').insert(pick(account)).select().single(),
        { duplicate: '已有同名帳戶' },
      )
      return data
    },

    /** 有交易後改幣別會被資料庫擋下，訊息「帳戶已有交易，不可更改幣別」 */
    async update(id, patch) {
      assertOnline()
      const { data } = await run(db.from('accounts').update(pick(patch)).eq('id', id).select().single())
      return data
    },

    /** 某天結束時的帳面餘額（不含之後日期的交易） */
    async balanceOn(id, date) {
      const { data } = await run(db.rpc('balance_on', { p_account_id: id, p_date: date }))
      return Number(data ?? 0)
    },

    /** 校正餘額：差額由資料庫記成「漏記」，之後補記校正日以前的交易會自動重算 */
    async checkBalance({ accountId, actual, date, uncounted = false }) {
      assertOnline()
      const { data } = await run(
        db.rpc('save_balance_check', { p_account_id: accountId, p_actual: actual, p_date: date, p_uncounted: uncounted }),
      )
      return data
    },
    /** 漏記要不要計入收支 */
    async updateCheck(id, { uncounted }) {
      assertOnline()
      await run(db.from('balance_checks').update({ uncounted }).eq('id', id))
    },
    /** 刪除校正（漏記交易一起刪除）。回傳原本的紀錄，給「復原」用 */
    async removeCheck(id) {
      assertOnline()
      const { data } = await run(db.from('balance_checks').delete().eq('id', id).select().single())
      return data
    },
    async restoreCheck(row) {
      assertOnline()
      await run(db.from('balance_checks').insert(row))
    },

    async setActive(id, isActive) {
      return this.update(id, { is_active: isActive })
    },

    /** 拖曳排序：updates＝[{ id, sort_order }]（logic/accounts.js 的 moveAccount） */
    async reorder(updates) {
      assertOnline()
      await Promise.all(updates.map((u) => run(db.from('accounts').update({ sort_order: u.sort_order }).eq('id', u.id))))
    },

    /** 只有沒有交易的帳戶能刪；有交易的請改用 setActive(id, false) */
    async remove(id) {
      assertOnline()
      await run(db.from('accounts').delete().eq('id', id), { in_use: '這個帳戶已有交易，無法刪除' })
    },
  }
}
