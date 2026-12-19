# 🎁 劇透暗標交換禮物

40 人派對用的即時暗標交換禮物 Web App。單一 `index.html` + Supabase。

- 賓客手機：`https://<網址>/`
- 主持大電視：`https://<網址>/?host=2048`

## 部署

1. 在 [Supabase](https://supabase.com) 開新專案，到 **SQL Editor** 貼上整份 `supabase_setup.sql` 執行。
2. 在 **Table Editor → gift_catalog** 填入 1–40 號禮物（`clues` 三個劇透字、`real_item` 真相、`owner_name` 送禮人）。
3. 到 **Project Settings → API** 複製 Project URL 與 `anon` public key，填進 `index.html` 最上方的 `SUPABASE_URL`、`SUPABASE_ANON_KEY`。
4. 部署 `index.html`（GitHub Pages / Netlify Drop / Vercel 皆可）。
5. 打開 `?host=2048` 大電視頁，按 **🔄 重置遊戲** 載入禮物，讓賓客掃 QR Code 入場。

## 規則重點

- 每人 $100 籌碼；可用籌碼 = 100 − 目前所有出價總和，落選即退。
- 每輪 2 分鐘，倒數歸零自動結算：全場最高價優先鎖定，每輪最多 5 份，最後一定留 5 份給懲罰區。
- 同一份禮物同價最高 → 暫停結算，大電視點選包剪揼勝者後續跑。
- 剩下 ≤ 5 份時，主持按「分配最後懲罰區 & 同步拆禮」：剩餘賓客與禮物隨機配對（避開自己帶來的），全場同時揭曉真相。

## 安全設計

- 所有寫入走 SQL 函式（RPC），出價上限、截標時間、結算都在伺服器端單一交易內完成。
- RLS 開啟：匿名使用者只能讀公開資料；PIN、個人出價明細、禮物真相在揭曉前都讀不到。
- Host Key `2048` 寫在 `index.html` 與 SQL `_assert_host()` 兩處，要改請一起改。任何知道網址加 `?host=2048` 的人都能控制遊戲。
