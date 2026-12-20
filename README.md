# 🎁 劇透暗標交換禮物

40 人派對用的即時暗標交換禮物 Web App。單一 `index.html` + Supabase。

- 賓客手機：`https://<網址>/`
- 主持大電視：`https://<網址>/?host=2048`

## 流程

1. **登記**：賓客掃 QR Code，輸入名字、4 位 PIN、拍禮物包裝相片、填 3 個劇透字。系統自動配禮物編號（上限 40 份，可改 `game_state.max_gifts`）。登記期間可修改。
2. **開波**：主持按「開始第 1 輪」即截止登記。每人 $100 籌碼，每輪 2 分鐘暗標，倒數歸零自動結算，全場最高價優先，每輪最多鎖 5 份，最後一定留 5 份。
3. **同價**：同一份禮物同價最高時，最先出到該價的人得標。熱度榜即時顯示每份禮物的最高價、人數與目前領先者。
4. **懲罰區 & 同步拆禮**：剩餘賓客與禮物隨機配對（避開自己帶來的），全場同時揭曉每份禮物的送禮人。

## 部署

1. Supabase SQL Editor 執行 `supabase_setup.sql`（會建立資料表、函式、Realtime 與 `gift-photos` 相片 bucket）。
2. 把 Project URL 與 anon key 填進 `index.html` 最上方。
3. 部署 `index.html`（GitHub Pages / Netlify / Vercel 皆可）。

## 主持按鈕

- **截止 / 重開登記**：第 1 輪開始前可手動切換。
- 網頁上沒有重置功能。管理者要清測試資料，可在 SQL Editor 執行 `SELECT reset_bidding('2048');`（保留登記）或 `SELECT reset_all('2048');`（全部清空）。

## 安全設計

- 所有寫入走 SQL 函式（RPC），出價上限、截標時間、結算都在伺服器端單一交易內完成。
- 禮物和登記人綁定，伺服器端擋自投。
- RLS 開啟：匿名只能讀公開資料；PIN、出價明細、送禮人對應在揭曉前都讀不到。
- 相片 bucket 公開可讀；匿名只能上傳到 `uploads/`，限 JPG / PNG / WebP、5 MB，不能覆寫或刪除。
- Host Key `2048` 寫在 `index.html` 與 SQL `_assert_host()` 兩處。任何知道網址加 `?host=2048` 的人都能控制遊戲。
