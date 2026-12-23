<script setup>
// 校正餘額（需求 3.2；2026-12-23）。沒有 Figma 稿，直接實作後截圖確認。
// 從帳戶選單打開：輸入實際金額 → 顯示和紀錄的差額 → 想得起來就補記（疊在上面的交易對話框），想不起來按「補上差額」記成一筆「漏記」。
// 點清單上的漏記打開：看差額、改「不計入收支」、刪除校正。金額不能直接改（由資料庫推導）。
// 紀錄餘額只算到今天；之後日期的交易不算（帳戶選單的餘額有算，兩邊不同時會註明）。
import { ref, computed, watch, nextTick, onMounted, onBeforeUnmount } from 'vue'
import Icon from './Icon.vue'
import { BaseButton, FormField, TextInput, Skeleton } from './ui/index.js'
import { api } from '../lib/api/index.js'
import { refs, accountsById, categoriesById, baseCurrency, dataVersion, afterTransactionChange, showToast, categoryColor, UNDO_TOAST_MS } from '../lib/store.js'
import { balanceDialog, closeBalanceCheck, openNewTransaction, openTransaction, txnDialog } from '../lib/dialog.js'
import { confirmDialog, confirmState } from '../lib/confirm.js'
import { isOnline, OFFLINE_MESSAGE } from '../lib/api/online.js'
import { outbox } from '../lib/outbox.js'
import { today } from '../lib/logic/period.js'
import { minorUnitOf } from '../lib/logic/money.js'
import { formatSigned, rowView, splitView } from '../lib/logic/display.js'
import { mergeSplits } from '../lib/logic/split.js'
import { parseBalance, txnPreset, transferPreset } from '../lib/logic/balanceCheck.js'

const account = computed(() => accountsById.value.get(balanceDialog.accountId) ?? null)
const missed = computed(() => balanceDialog.txn) // 有值＝查看已建立的漏記
const mu = computed(() => minorUnitOf(account.value?.currency ?? 'TWD', refs.currencies))
const money = (n) => formatSigned(n, account.value?.currency ?? 'TWD', refs.currencies)
const slash = (d) => d.replaceAll('-', '/')

const input = ref('')
const uncounted = ref(false)
const recorded = ref(null) // 紀錄餘額；null＝讀取中
const rows = ref([])
const total = ref(0)
const saving = ref(false)
const error = ref('')
const inputError = ref('')
const inputEl = ref(null)

const actual = computed(() => parseBalance(input.value, mu.value))
const diff = computed(() => (actual.value === null || Number.isNaN(actual.value) || recorded.value === null ? null : actual.value - recorded.value))
const checkedToday = computed(() => account.value?.last_check_date === today())
const hasFuture = computed(() => recorded.value !== null && account.value && account.value.balance !== recorded.value)
/** 這個帳戶還有沒同步的交易：現在校正會漏算 */
const queued = computed(() => outbox.items.filter((i) => [i.payload.txn.account_id, i.payload.txn.to_account_id].includes(balanceDialog.accountId)).length)
const blocked = computed(() => (!isOnline.value ? OFFLINE_MESSAGE : queued.value ? `另有 ${queued.value} 筆尚未同步，同步後再校正` : ''))

const list = computed(() => {
  const ctx = { accountsById: accountsById.value, categoriesById: categoriesById.value, currencies: refs.currencies, accountId: balanceDialog.accountId, baseCurrency: baseCurrency.value }
  const lines = new Map(rows.value.filter((t) => t.split_lines).map((t) => [t.split_id, t.split_lines]))
  return mergeSplits(rows.value, lines).map((it) =>
    it.txn
      ? { key: it.txn.id, date: it.txn.date, txn: it.txn, v: rowView(it.txn, ctx) }
      : { key: it.split.id, date: it.split.lines[0].date, txn: { ...it.split.lines[0], split_lines: it.split.all }, v: splitView(it.split, ctx) },
  )
})
const listTitle = computed(() => (account.value?.last_check_date ? `${slash(account.value.last_check_date)} 校正後的紀錄` : '最近的紀錄'))

let seq = 0
async function load() {
  const my = ++seq
  const id = balanceDialog.accountId
  try {
    const [b, l] = await Promise.all([
      api.accounts.balanceOn(id, today()),
      api.transactions.list({ accountId: id, range: { from: account.value?.last_check_date ?? null, to: today() } }),
    ])
    if (my !== seq) return
    recorded.value = b
    rows.value = l.rows
    total.value = l.total
    error.value = ''
  } catch (e) {
    if (my === seq) error.value = e.message
  }
}
watch(
  () => balanceDialog.open,
  async (open) => {
    document.documentElement.classList.toggle('balance-open', open)
    if (!open) return
    input.value = ''
    error.value = inputError.value = ''
    recorded.value = null
    rows.value = []
    uncounted.value = !!missed.value?.uncounted
    if (missed.value) return
    load()
    await nextTick()
    inputEl.value?.$el?.focus()
  },
)
// 補記之後：重算紀錄餘額與清單，輸入的實際金額留著
watch(dataVersion, () => {
  if (balanceDialog.open && !missed.value) load()
})

function add(preset) {
  openNewTransaction(preset(account.value, diff.value ?? 0, mu.value, baseCurrency.value))
}

async function save() {
  inputError.value = actual.value === null ? '請輸入實際金額' : Number.isNaN(actual.value) ? '金額格式不正確' : ''
  if (inputError.value) return inputEl.value?.$el?.focus()
  if (saving.value || blocked.value || diff.value === null) return
  saving.value = true
  error.value = ''
  try {
    await api.accounts.checkBalance({ accountId: account.value.id, actual: actual.value, date: today(), uncounted: uncounted.value })
    const text = diff.value ? `已校正，差額 ${money(diff.value)}` : '已校正，金額一致'
    closeBalanceCheck()
    afterTransactionChange()
    showToast(text)
  } catch (e) {
    error.value = e.message
  } finally {
    saving.value = false
  }
}

async function saveMissed() {
  if (uncounted.value === !!missed.value.uncounted) return closeBalanceCheck()
  saving.value = true
  error.value = ''
  try {
    await api.accounts.updateCheck(missed.value.balance_check_id, { uncounted: uncounted.value })
    closeBalanceCheck()
    afterTransactionChange()
    showToast('已更新')
  } catch (e) {
    error.value = e.message
  } finally {
    saving.value = false
  }
}

async function removeMissed() {
  const t = missed.value
  const detail = { name: '漏記', amount: money(t.type === 'income' ? t.amount : -t.amount), date: slash(t.date) }
  if (!(await confirmDialog({ title: '刪除這次校正？', message: '帳戶餘額會回到校正前的金額。', detail, confirmText: '刪除' }))) return
  saving.value = true
  error.value = ''
  try {
    const row = await api.accounts.removeCheck(t.balance_check_id)
    closeBalanceCheck()
    afterTransactionChange()
    showToast('已刪除', 'ok', {
      icon: 'delete',
      duration: UNDO_TOAST_MS,
      action: {
        label: '復原',
        run: async () => {
          try {
            await api.accounts.restoreCheck(row)
            showToast('已復原')
            afterTransactionChange()
          } catch (e) {
            showToast(e.kind === 'offline' ? '目前離線，無法復原' : '復原失敗，請重試', 'error')
          }
        },
      },
    })
  } catch (e) {
    error.value = e.message
  } finally {
    saving.value = false
  }
}

function close() {
  if (!saving.value) closeBalanceCheck()
}
// 捕獲階段：上面疊著交易或確認對話框時不處理，由它們自己關
function onKey(e) {
  if (e.key !== 'Escape' || !balanceDialog.open || txnDialog.open || confirmState.open) return
  e.stopPropagation()
  close()
}
onMounted(() => document.addEventListener('keydown', onKey, true))
onBeforeUnmount(() => {
  document.removeEventListener('keydown', onKey, true)
  document.documentElement.classList.remove('balance-open')
})
</script>

<template>
  <Transition name="pop">
    <div v-if="balanceDialog.open && account" class="overlay" @mousedown.self="close">
      <form class="dialog" role="dialog" aria-modal="true" :aria-label="missed ? '漏記' : '校正餘額'" @submit.prevent="missed ? saveMissed() : save()">
        <div class="head">
          <p class="h5">{{ missed ? '漏記' : '校正餘額' }}</p>
          <button class="close" type="button" aria-label="關閉" @click="close"><Icon name="close" :size="20" color="var(--color-text)" /></button>
        </div>

        <!-- 查看已建立的漏記 -->
        <div v-if="missed" class="body">
          <div class="box">
            <p class="line"><span class="body2 c-text">帳戶</span><span class="body2-bold">{{ account.name }}</span></p>
            <p class="line"><span class="body2 c-text">校正日期</span><span class="body2-bold">{{ slash(missed.date) }}</span></p>
            <p class="line"><span class="body2 c-text">差額</span><span class="body1-bold" :class="missed.type === 'income' ? 'c-income' : 'c-expense'">{{ money(missed.type === 'income' ? missed.amount : -missed.amount) }}</span></p>
          </div>
          <p class="caption c-text">補記 {{ slash(missed.date) }} 之前的交易時，差額會自動重算。</p>
        </div>

        <!-- 校正 -->
        <div v-else class="body">
          <FormField :label="`${account.name}的實際金額`" :error="inputError">
            <span class="amount-wrap">
              <TextInput ref="inputEl" v-model="input" class="amount" inputmode="decimal" autocomplete="off" placeholder="現在實際有多少" :invalid="!!inputError" @input="inputError = ''" />
              <span class="cur body2 c-text">{{ account.currency }}</span>
            </span>
          </FormField>
          <div class="box">
            <p class="line">
              <span class="body2 c-text">紀錄餘額</span>
              <Skeleton v-if="recorded === null" w="88" h="16" />
              <span v-else class="body2-bold">{{ money(recorded) }}</span>
            </p>
            <p class="line">
              <span class="body2 c-text">差額</span>
              <span v-if="diff === null" class="body1-bold c-text">—</span>
              <span v-else-if="diff === 0" class="body1-bold">金額一致</span>
              <span v-else class="body1-bold" :class="diff > 0 ? 'c-income' : 'c-expense'">{{ money(diff) }}</span>
            </p>
          </div>
          <p v-if="hasFuture" class="caption c-text">紀錄餘額不含日期在今天之後的交易。</p>

          <div class="recent">
            <p class="recent-head">
              <span class="body2-bold c-text">{{ listTitle }}</span>
              <span v-if="total" class="caption c-text">{{ total }} 筆</span>
            </p>
            <div class="rows">
              <button v-for="r in list" :key="r.key" type="button" class="item" :disabled="!!r.txn.balance_check_id" @click="openTransaction(r.txn)">
                <span class="caption c-text date">{{ slash(r.date.slice(5)) }}</span>
                <Icon :name="r.v.icon" :size="20" :color="r.v.tone === 'transfer' ? 'var(--color-text)' : categoryColor(categoriesById.get(r.v.categoryId))" />
                <span class="body2 title">{{ r.v.title }}</span>
                <span class="body2-bold num">{{ r.v.amountText }}</span>
              </button>
              <p v-if="recorded !== null && !list.length" class="body2 c-text empty">沒有紀錄</p>
            </div>
          </div>
          <div class="adds">
            <BaseButton size="small" icon="plus" @click="add(txnPreset)">補記交易</BaseButton>
            <BaseButton size="small" icon="transfer" @click="add(transferPreset)">補記轉帳</BaseButton>
          </div>
        </div>

        <div class="foot">
          <button v-if="missed || diff" type="button" class="keep body2" :class="{ on: uncounted }" role="checkbox" :aria-checked="uncounted" @click="uncounted = !uncounted">
            <span class="check"><Icon v-if="uncounted" name="check" :size="14" color="var(--color-card)" /></span>
            不計入收支
          </button>
          <span v-if="error || blocked" class="msg body2 c-expense">{{ error || blocked }}</span>
          <span v-else-if="!missed && checkedToday && diff" class="msg caption c-text">會併入今天的漏記</span>
          <span v-else class="msg" />
          <BaseButton v-if="missed" danger :disabled="saving || !isOnline" @click="removeMissed">刪除</BaseButton>
          <BaseButton v-else :disabled="saving" @click="close">取消</BaseButton>
          <BaseButton variant="primary" type="submit" :disabled="saving || (missed ? !isOnline : !!blocked)">{{ missed ? '儲存' : diff === 0 ? '完成校正' : '補上差額' }}</BaseButton>
        </div>
      </form>
    </div>
  </Transition>
</template>

<style scoped>
.overlay { position: fixed; inset: 0; z-index: 50; background: rgba(0, 0, 0, .55); display: grid; place-items: center; padding: var(--sp-24); }
.dialog {
  width: 100%; max-width: 480px; max-height: 100%; display: flex; flex-direction: column; gap: var(--sp-16);
  background: var(--color-card); border-radius: var(--r-20); padding: var(--sp-20); box-shadow: var(--shadow-pop);
}
.head { display: flex; align-items: center; justify-content: space-between; }
.close { display: grid; place-items: center; width: 36px; height: 36px; margin: -8px -8px -8px 0; border-radius: var(--r-8); }
.close:hover { background: var(--color-tag); }
.body { display: flex; flex-direction: column; gap: var(--sp-12); min-height: 0; }
.amount-wrap { position: relative; display: block; }
.amount-wrap :deep(.input) { width: 100%; padding-right: 56px; }
.cur { position: absolute; right: 12px; top: 50%; transform: translateY(-50%); pointer-events: none; }
.box { background: var(--color-page); border-radius: var(--r-12); padding: var(--sp-12); display: flex; flex-direction: column; gap: var(--sp-8); }
.line { display: flex; align-items: center; justify-content: space-between; gap: var(--sp-12); min-height: 24px; }
.recent { display: flex; flex-direction: column; gap: var(--sp-8); min-height: 0; margin-top: var(--sp-4); }
.recent-head { display: flex; align-items: baseline; justify-content: space-between; }
.rows { max-height: 220px; overflow-y: auto; margin: 0 calc(-1 * var(--sp-8)); scrollbar-width: thin; scrollbar-color: var(--color-line) transparent; }
.item { display: flex; align-items: center; gap: var(--sp-8); width: 100%; padding: var(--sp-8); border-radius: var(--r-8); text-align: left; color: var(--color-title); }
.item:not(:disabled):hover { background: var(--color-tag); }
.date { width: 36px; flex-shrink: 0; }
.title { flex: 1; min-width: 0; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
.num { white-space: nowrap; }
.empty { padding: var(--sp-8); }
.adds { display: flex; gap: var(--sp-8); }
.foot { display: flex; align-items: center; gap: var(--sp-12); }
.msg { flex: 1; min-width: 0; text-align: right; }
.keep { display: inline-flex; align-items: center; gap: var(--sp-8); height: 40px; flex-shrink: 0; color: var(--color-text); white-space: nowrap; }
.keep:hover, .keep.on { color: var(--color-title); }
.check { width: 16px; height: 16px; border-radius: var(--r-4); border: 1px solid var(--color-line); display: grid; place-items: center; flex-shrink: 0; }
.keep:hover .check { border-color: var(--color-line-hover); }
.keep.on .check { background: var(--color-primary); border-color: var(--color-primary); }
.pop-enter-active, .pop-leave-active { transition: opacity .15s; }
.pop-enter-from, .pop-leave-to { opacity: 0; }
:global(html.balance-open), :global(html.balance-open body) { overflow: hidden; }

/* 手機：全螢幕，按鈕列固定在底部（同交易對話框）；清單吃掉剩下的高度 */
@media (max-width: 760px) {
  .overlay { padding: 0; place-items: stretch; bottom: var(--kb, 0px); }
  .dialog { max-width: none; max-height: none; min-height: 0; border-radius: 0; padding: 0 var(--sp-16) calc(var(--sp-16) + env(safe-area-inset-bottom)); }
  .head { position: relative; justify-content: center; height: 56px; flex-shrink: 0; margin: 0 calc(-1 * var(--sp-16)); border-bottom: 1px solid var(--color-line); }
  .close { position: absolute; right: 8px; margin: 0; }
  .body { flex: 1; overflow-y: auto; }
  .recent { flex: 1; min-height: 120px; }
  .rows { flex: 1; max-height: none; }
  .foot { flex-wrap: wrap; flex-shrink: 0; }
  .keep { flex: 1 0 auto; height: 36px; }
  .msg { flex: 1 0 100%; text-align: left; order: -1; }
  .msg:empty { display: none; }
  .foot :deep(.base-btn) { flex: 1 1 40%; justify-content: center; }
  .keep { flex: 1 0 100%; }
}
</style>
