<script setup>
// 搜尋的字剛好是分類名稱時（例：代墊），清單上方提供「只看「代墊」分類」。
// 搜尋只比對備註，分類名稱不在備註裡就找不到；按下後改用分類篩選（支出、收入同名的都勾）、清掉關鍵字，
// 期間、帳戶、標籤、預估不動。
import { computed } from 'vue'
import Icon from './Icon.vue'
import { filters, refs, categoryColor } from '../lib/store.js'
import { categoryByName } from '../lib/logic/categoryFilter.js'
import { categoryIcon } from '../lib/logic/display.js'

const match = computed(() => categoryByName(filters.keyword, refs.categories))
function apply() {
  const { types, categoryIds } = match.value
  Object.assign(filters, { types, categoryIds, keyword: '' })
}
</script>

<template>
  <button v-if="match" class="suggest body2-bold" type="button" @click="apply">
    <Icon :name="categoryIcon(match.category)" :size="20" :color="categoryColor(match.category)" />
    <span class="text">只看「{{ match.category.name }}」分類</span>
    <Icon name="right" :size="16" color="var(--color-text)" />
  </button>
</template>

<style scoped>
.suggest {
  display: flex; align-items: center; gap: var(--sp-8); width: 100%; min-height: 44px; padding: 0 var(--sp-12);
  background: var(--color-tag); border-radius: var(--r-8); color: var(--color-title); text-align: left;
}
.suggest:hover { filter: brightness(1.15); }
.text { flex: 1; min-width: 0; overflow-wrap: anywhere; }
</style>
