// 分類：區分收入／支出；可新增、改名、刪除（需求 3.3）。
// 刪除時使用中的交易與固定收支改套同收支的「其他」，並加上與原分類同名的標籤（資料庫函式 delete_category）。
// 「其他」不能刪除、不能改名。分類不再有停用（is_active 欄位保留但不再使用）。
import { run, assertOnline, ApiError } from './errors.js'
import { withParentIcons } from '../logic/display.js'

// 資料表或 view 不存在（PostgREST／PostgreSQL）
const MISSING_RELATION = ['PGRST205', '42P01']
// 資料庫函式不存在
const MISSING_FUNCTION = ['PGRST202', '42883']
// 刪除後的收容分類
export const OTHER = '其他'
/** 校正餘額的差額分類，第一次用到時由資料庫建立 */
export const MISSED = '漏記'

export function createCategoriesApi(db) {
  return {
    /**
     * 全部分類，依收支、排序、名稱。
     * 每筆含 txn_count（被幾筆交易使用）、rule_count（被幾條固定收支使用）與 canDelete（「其他」以外都能刪除）。
     */
    async list() {
      const query = (from) =>
        db
          .from(from)
          .select('*')
          .order('kind', { ascending: true })
          .order('sort_order', { ascending: true })
          .order('name', { ascending: true })
      let data
      try {
        ;({ data } = await run(query('category_usage')))
      } catch (e) {
        // 還沒執行 20261022_manage_categories.sql（沒有 category_usage）：退回讀 categories，暫時都不能刪除
        if (!MISSING_RELATION.includes(e.code)) throw e
        ;({ data } = await run(query('categories')))
        return (data ?? []).map((c) => ({ ...c, txn_count: null, canDelete: false }))
      }
      return withParentIcons(
        (data ?? []).map((c) => {
          const txn_count = Number(c.txn_count ?? 0)
          const rule_count = Number(c.rule_count ?? 0)
          return { ...c, parent_id: c.parent_id ?? null, txn_count, rule_count, canDelete: c.name !== OTHER }
        }),
      )
    },

    /**
     * 新增或編輯分類（兩層分類，資料庫函式 save_category）。
     * payload：{ id?, name?, kind?（新增時必填）, parent_id?（有給才改；null＝大分類）, icon?, color?（#RRGGBB；null＝自動配色）, sort_order? }
     * 回傳 { id, split, collapsed }：
     *   split     { otherName, movedTxns, movedRules }：第一次拆開有交易的大分類，原有交易移到「其他X」（否則 null）
     *   collapsed { parentId }：原大分類只剩「其他X」而收回單層（否則 null）
     */
    async save(payload) {
      assertOnline()
      const body = { ...payload }
      if (typeof body.name === 'string') body.name = body.name.trim()
      if (body.icon === undefined) delete body.icon
      if (body.color === undefined) delete body.color
      let data
      try {
        ;({ data } = await run(db.rpc('save_category', { p_category: body }), { duplicate: '已有同名分類' }))
      } catch (e) {
        if (MISSING_FUNCTION.includes(e.code)) {
          throw new ApiError('auth', '無法儲存：資料庫尚未更新，請先執行 20261113_category_tree.sql', e)
        }
        throw e
      }
      const r = data ?? {}
      return {
        id: r.id,
        split: r.split ? { otherName: r.split.other_name, movedTxns: Number(r.split.moved_txns ?? 0), movedRules: Number(r.split.moved_rules ?? 0) } : null,
        collapsed: r.collapsed ? { parentId: r.collapsed.parent_id } : null,
      }
    },

    /**
     * 「最近使用」：依記帳時間由新到舊、不重複的分類 id（固定收支產生的不算）。
     * 讀不到（離線、資料庫尚未更新）時回傳空陣列，不影響記帳。
     */
    async recent(kind, limit = 5) {
      try {
        const { data } = await run(db.rpc('recent_categories', { p_kind: kind, p_limit: limit }))
        return (data ?? []).map((r) => r.category_id)
      } catch {
        return []
      }
    },

    /** kind：'income' 或 'expense'；新分類排在「其他」之前。icon：圖示代號（icons.js 的 key），沒給＝依名稱對應 */
    async create({ name, kind, sort_order = 50, icon }) {
      assertOnline()
      const row = { name: name.trim(), kind, sort_order }
      if (icon) row.icon = icon
      const { data } = await run(
        db.from('categories').insert(row).select().single(),
        { duplicate: '已有同名分類' },
      )
      return data
    },

    /** 可改名稱、圖示與排序；收支種類建立後不可改（已有交易時會不一致） */
    async update(id, { name, sort_order, icon }) {
      assertOnline()
      const patch = {}
      if (name !== undefined) patch.name = name.trim()
      if (sort_order !== undefined) patch.sort_order = sort_order
      if (icon !== undefined) patch.icon = icon
      const { data } = await run(db.from('categories').update(patch).eq('id', id).select().single(), {
        duplicate: '已有同名分類',
      })
      return data
    },

    /**
     * 刪除分類；回傳 { movedTxns, movedRules }：改套「其他」的交易筆數與固定收支條數。
     * 「其他」由資料庫擋下（訊息為中文）。
     */
    async remove(id) {
      assertOnline()
      let data
      try {
        ;({ data } = await run(db.rpc('delete_category', { p_id: id })))
      } catch (e) {
        if (MISSING_FUNCTION.includes(e.code)) {
          throw new ApiError('auth', '無法刪除：資料庫尚未更新，請先執行 20261028_category_delete.sql', e)
        }
        throw e
      }
      const r = Array.isArray(data) ? data[0] : data
      return { movedTxns: Number(r?.moved_txns ?? 0), movedRules: Number(r?.moved_rules ?? 0) }
    },
  }
}
