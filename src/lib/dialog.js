// 交易對話框的開關狀態（新增：txn = null；編輯：txn = 清單上的那筆）
import { reactive } from 'vue'

// preset：新增時預先帶入的欄位（校正餘額的「補記交易」「補記轉帳」）
export const txnDialog = reactive({ open: false, txn: null, preset: null })
// 校正餘額：account＝要校正的帳戶；txn＝點開清單上的漏記（只能改「不計入收支」或刪除）
export const balanceDialog = reactive({ open: false, accountId: null, txn: null })

export function openBalanceCheck(accountId) {
  Object.assign(balanceDialog, { open: true, accountId, txn: null })
}
export function closeBalanceCheck() {
  balanceDialog.open = false
}

// 直接當 @click 用時會收到事件物件，只認一般物件的 preset
export function openNewTransaction(preset) {
  Object.assign(txnDialog, { open: true, txn: null, preset: preset?.type && !(preset instanceof Event) ? preset : null })
}
export function openTransaction(txn) {
  if (txn.balance_check_id) return Object.assign(balanceDialog, { open: true, accountId: txn.account_id, txn })
  Object.assign(txnDialog, { open: true, txn, preset: null })
}
export function closeTransaction() {
  txnDialog.open = false
}
