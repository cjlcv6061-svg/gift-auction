-- =====================================================================
-- 🎁 40 人劇透暗標交換禮物 — Supabase 安裝 SQL
-- 用法：整份貼進 Supabase → SQL Editor → Run。可重複執行（會清空遊戲資料，
--       但保留 gift_catalog 禮物清單）。
--
-- 與原規格的主要差異：
--   * 所有寫入都經 SQL 函式（RPC），出價上限、截標時間、結算都在伺服器端
--     單一交易內完成，不怕多按、競態或主持端斷線留下半套狀態。
--   * RLS 開啟：匿名只可「讀」公開表；PIN、出價明細、禮物真相不外露。
--   * 禮物資料放在 gift_catalog（主持在 Table Editor 編輯），
--     按「重置遊戲」時才複製進遊戲。real_item / owner_name 到 REVEAL 才公開。
--   * Host Key 寫死在 _assert_host()，要改請同時改 index.html 的 HOST_KEY。
-- =====================================================================

-- ---------- 0. 清除舊遊戲物件（保留 gift_catalog） ----------
DROP TABLE IF EXISTS bids, gift_heat, user_secrets, gifts, users, game_state CASCADE;
DROP FUNCTION IF EXISTS server_now, join_game, guest_state, place_bid,
  start_round, settle_round, resolve_tie, assign_penalty, reset_game,
  _assert_host, _guest_json, _lock_gift, _settle_continue, _refresh_heat,
  _bids_heat_trigger CASCADE;

-- ---------- 1. 禮物清單（主持編輯這張） ----------
CREATE TABLE IF NOT EXISTS gift_catalog (
  gift_number INT PRIMARY KEY,
  owner_name  TEXT,
  clues       TEXT[] NOT NULL CHECK (array_length(clues, 1) = 3),
  real_item   TEXT NOT NULL
);

-- ---------- 2. 遊戲狀態（永遠只有 id = 1） ----------
CREATE TABLE game_state (
  id INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  current_round INT NOT NULL DEFAULT 1,
  status TEXT NOT NULL DEFAULT 'WAITING'
    CHECK (status IN ('WAITING','BIDDING','TIE_BREAK','PENALTY_READY','REVEAL')),
  round_ends_at TIMESTAMPTZ,
  round_target INT NOT NULL DEFAULT 5,          -- 本輪要鎖幾份
  round_locked_count INT NOT NULL DEFAULT 0,
  tie_break_gift_id INT,
  tie_break_price INT,
  tie_break_user_ids UUID[],
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO game_state (id) VALUES (1);

-- ---------- 3. 賓客（公開：不含 PIN） ----------
CREATE TABLE users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  own_gift_number INT,                  -- 自己帶來的禮物（防自投）
  won_gift_id INT,
  joined_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_name_uniq ON users (lower(btrim(name)));

CREATE TABLE user_secrets (
  user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  pin_code TEXT NOT NULL CHECK (pin_code ~ '^[0-9]{4}$')
);

-- ---------- 4. 遊戲中的禮物 ----------
CREATE TABLE gifts (
  id SERIAL PRIMARY KEY,
  gift_number INT UNIQUE NOT NULL,
  clues TEXT[] NOT NULL,
  owner_name TEXT,                      -- REVEAL 才填
  real_item TEXT,                       -- REVEAL 才填
  status TEXT NOT NULL DEFAULT 'ACTIVE'
    CHECK (status IN ('ACTIVE','LOCKED','PENALTY','LEFTOVER')),
  winner_user_id UUID REFERENCES users(id) ON DELETE SET NULL,
  winning_price INT,
  won_round INT
);

-- ---------- 5. 出價（私密，只經 RPC 存取） ----------
CREATE TABLE bids (
  id SERIAL PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  gift_id INT NOT NULL REFERENCES gifts(id) ON DELETE CASCADE,
  amount INT NOT NULL CHECK (amount > 0 AND amount <= 100),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (user_id, gift_id)
);

-- ---------- 6. 熱度榜（公開：只有最高價與人數，不含人名） ----------
CREATE TABLE gift_heat (
  gift_id INT PRIMARY KEY REFERENCES gifts(id) ON DELETE CASCADE,
  top_amount INT NOT NULL DEFAULT 0,
  bidder_count INT NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE FUNCTION _refresh_heat(p_gift INT) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE gift_heat h
     SET top_amount   = COALESCE((SELECT max(amount) FROM bids WHERE gift_id = p_gift), 0),
         bidder_count = (SELECT count(*) FROM bids WHERE gift_id = p_gift),
         updated_at   = now()
   WHERE h.gift_id = p_gift;
$$;

CREATE FUNCTION _bids_heat_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP IN ('INSERT','UPDATE') THEN PERFORM _refresh_heat(NEW.gift_id); END IF;
  IF TG_OP IN ('DELETE','UPDATE') AND (TG_OP = 'DELETE' OR OLD.gift_id <> NEW.gift_id) THEN
    PERFORM _refresh_heat(OLD.gift_id);
  END IF;
  RETURN NULL;
END $$;

CREATE TRIGGER bids_heat AFTER INSERT OR UPDATE OR DELETE ON bids
FOR EACH ROW EXECUTE FUNCTION _bids_heat_trigger();

-- =====================================================================
-- 內部工具
-- =====================================================================
CREATE FUNCTION _assert_host(p_key TEXT) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF p_key IS DISTINCT FROM '2048' THEN
    RAISE EXCEPTION '主持密碼錯誤';
  END IF;
END $$;

CREATE FUNCTION _guest_json(p_user UUID) RETURNS json
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT json_build_object(
    'user',    (SELECT row_to_json(u) FROM users u WHERE u.id = p_user),
    'bids',    COALESCE((SELECT json_agg(json_build_object('gift_id', gift_id, 'amount', amount) ORDER BY gift_id)
                         FROM bids WHERE user_id = p_user), '[]'::json),
    'balance', 100 - COALESCE((SELECT sum(amount) FROM bids WHERE user_id = p_user), 0)
  );
$$;

-- 鎖定一份禮物：得主離場（其他出價作廢），落選者出價刪除＝即時退錢
CREATE FUNCTION _lock_gift(p_gift INT, p_user UUID, p_price INT, p_round INT) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE gifts SET status = 'LOCKED', winner_user_id = p_user,
                   winning_price = p_price, won_round = p_round
   WHERE id = p_gift AND status = 'ACTIVE';
  IF NOT FOUND THEN RAISE EXCEPTION '禮物 % 已不在競投中', p_gift; END IF;
  UPDATE users SET won_gift_id = p_gift WHERE id = p_user;
  DELETE FROM bids WHERE user_id = p_user;
  DELETE FROM bids WHERE gift_id = p_gift;
END $$;

-- 全局貪婪續跑：鎖到本輪目標，遇撞價就暫停
CREATE FUNCTION _settle_continue() RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  top RECORD;
  v_tied UUID[];
  v_active INT;
BEGIN
  SELECT * INTO gs FROM game_state WHERE id = 1;
  LOOP
    EXIT WHEN gs.round_locked_count >= gs.round_target;

    SELECT b.gift_id, b.user_id, b.amount INTO top
      FROM bids b
      JOIN users u ON u.id = b.user_id AND u.won_gift_id IS NULL
      JOIN gifts g ON g.id = b.gift_id AND g.status = 'ACTIVE'
     ORDER BY b.amount DESC, b.updated_at ASC, b.id ASC
     LIMIT 1;
    EXIT WHEN NOT FOUND;

    SELECT array_agg(b.user_id ORDER BY b.updated_at, b.id) INTO v_tied
      FROM bids b JOIN users u ON u.id = b.user_id AND u.won_gift_id IS NULL
     WHERE b.gift_id = top.gift_id AND b.amount = top.amount;

    IF array_length(v_tied, 1) > 1 THEN
      UPDATE game_state SET status = 'TIE_BREAK',
             round_locked_count = gs.round_locked_count,
             tie_break_gift_id = top.gift_id,
             tie_break_price = top.amount,
             tie_break_user_ids = v_tied,
             updated_at = now()
       WHERE id = 1;
      RETURN json_build_object('result', 'TIE_BREAK', 'gift_id', top.gift_id,
                               'price', top.amount, 'user_ids', v_tied,
                               'locked', gs.round_locked_count);
    END IF;

    PERFORM _lock_gift(top.gift_id, top.user_id, top.amount, gs.current_round);
    gs.round_locked_count := gs.round_locked_count + 1;
  END LOOP;

  -- 本輪結束
  SELECT count(*) INTO v_active FROM gifts WHERE status = 'ACTIVE';
  UPDATE game_state SET
         status = CASE WHEN v_active <= 5 THEN 'PENALTY_READY' ELSE 'WAITING' END,
         current_round = CASE WHEN v_active <= 5 THEN current_round ELSE current_round + 1 END,
         round_locked_count = gs.round_locked_count,
         round_ends_at = NULL,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('result', 'DONE', 'locked', gs.round_locked_count,
                           'active_left', v_active);
END $$;

-- =====================================================================
-- 公開 RPC：賓客
-- =====================================================================
CREATE FUNCTION server_now() RETURNS timestamptz
LANGUAGE sql STABLE AS $$ SELECT clock_timestamp(); $$;

CREATE FUNCTION join_game(p_name TEXT, p_pin TEXT, p_gift_number INT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name TEXT := btrim(COALESCE(p_name, ''));
  v_user users;
  v_status TEXT;
BEGIN
  IF v_name = '' OR length(v_name) > 20 THEN RAISE EXCEPTION '名字需為 1–20 個字'; END IF;
  IF COALESCE(p_pin, '') !~ '^[0-9]{4}$' THEN RAISE EXCEPTION 'PIN 必須是 4 位數字'; END IF;

  SELECT u.* INTO v_user FROM users u WHERE lower(btrim(u.name)) = lower(v_name);
  IF FOUND THEN
    IF NOT EXISTS (SELECT 1 FROM user_secrets WHERE user_id = v_user.id AND pin_code = p_pin) THEN
      RAISE EXCEPTION '這個名字已有人使用（或 PIN 不正確）';
    END IF;
    RETURN _guest_json(v_user.id);        -- 斷線重連
  END IF;

  SELECT status INTO v_status FROM game_state WHERE id = 1;
  IF v_status = 'REVEAL' THEN RAISE EXCEPTION '遊戲已結束，無法新加入'; END IF;
  IF NOT EXISTS (SELECT 1 FROM gifts WHERE gift_number = p_gift_number) THEN
    RAISE EXCEPTION '找不到 % 號禮物，請確認你帶來的禮物編號', p_gift_number;
  END IF;

  BEGIN
    INSERT INTO users (name, own_gift_number) VALUES (v_name, p_gift_number)
    RETURNING * INTO v_user;
  EXCEPTION WHEN unique_violation THEN
    RAISE EXCEPTION '這個名字剛被別人使用，請換一個';
  END;
  INSERT INTO user_secrets (user_id, pin_code) VALUES (v_user.id, p_pin);
  RETURN _guest_json(v_user.id);
END $$;

CREATE FUNCTION guest_state(p_user UUID, p_pin TEXT) RETURNS json
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM user_secrets WHERE user_id = p_user AND pin_code = p_pin) THEN
    RAISE EXCEPTION '登入資料失效，請重新入場';
  END IF;
  RETURN _guest_json(p_user);
END $$;

-- 出價：p_delta 為增減額（例如 +10 / -5），p_all_in = true 時把可用籌碼全押此禮物。
-- 最終金額 <= 0 即撤回出價。
CREATE FUNCTION place_bid(p_user UUID, p_pin TEXT, p_gift_id INT,
                          p_delta INT DEFAULT 0, p_all_in BOOLEAN DEFAULT false) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_user users;
  v_gift gifts;
  v_cur INT;
  v_others INT;
  v_max INT;
  v_new INT;
BEGIN
  -- 先拿 game_state 共享鎖：結算拿排他鎖，兩者自動排隊
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR SHARE;
  IF gs.status <> 'BIDDING' OR gs.round_ends_at IS NULL OR clock_timestamp() > gs.round_ends_at THEN
    RAISE EXCEPTION '本輪已截標';
  END IF;

  SELECT u.* INTO v_user FROM users u JOIN user_secrets s ON s.user_id = u.id
   WHERE u.id = p_user AND s.pin_code = p_pin
   FOR UPDATE OF u;                       -- 同一人的出價逐筆排隊，杜絕超支
  IF NOT FOUND THEN RAISE EXCEPTION '登入資料失效，請重新入場'; END IF;
  IF v_user.won_gift_id IS NOT NULL THEN RAISE EXCEPTION '你已經得到禮物了'; END IF;

  SELECT * INTO v_gift FROM gifts WHERE id = p_gift_id;
  IF NOT FOUND OR v_gift.status <> 'ACTIVE' THEN RAISE EXCEPTION '這份禮物已不在競投中'; END IF;
  IF v_gift.gift_number = v_user.own_gift_number THEN RAISE EXCEPTION '不可投自己帶來的禮物'; END IF;

  SELECT COALESCE(max(amount) FILTER (WHERE gift_id = p_gift_id), 0),
         COALESCE(sum(amount) FILTER (WHERE gift_id <> p_gift_id), 0)
    INTO v_cur, v_others
    FROM bids WHERE user_id = p_user;
  v_max := 100 - v_others;

  v_new := CASE WHEN p_all_in THEN v_max ELSE v_cur + COALESCE(p_delta, 0) END;
  IF v_new < 0 THEN v_new := 0; END IF;
  IF v_new > v_max THEN
    RAISE EXCEPTION '籌碼不足：這份禮物最多可出 $%', v_max;
  END IF;

  IF v_new = 0 THEN
    DELETE FROM bids WHERE user_id = p_user AND gift_id = p_gift_id;
  ELSIF v_new <> v_cur THEN
    INSERT INTO bids (user_id, gift_id, amount, updated_at)
    VALUES (p_user, p_gift_id, v_new, clock_timestamp())
    ON CONFLICT (user_id, gift_id)
    DO UPDATE SET amount = EXCLUDED.amount, updated_at = EXCLUDED.updated_at;
  END IF;

  RETURN _guest_json(p_user);
END $$;

-- =====================================================================
-- 公開 RPC：主持（需 Host Key）
-- =====================================================================
CREATE FUNCTION start_round(p_key TEXT, p_seconds INT DEFAULT 120) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_active INT;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF gs.status <> 'WAITING' THEN RAISE EXCEPTION '目前狀態（%）不能開新一輪', gs.status; END IF;
  SELECT count(*) INTO v_active FROM gifts WHERE status = 'ACTIVE';
  IF v_active <= 5 THEN RAISE EXCEPTION '只剩 % 份禮物，請直接分配懲罰區', v_active; END IF;

  UPDATE game_state SET status = 'BIDDING',
         round_ends_at = clock_timestamp() + make_interval(secs => GREATEST(10, LEAST(p_seconds, 1800))),
         round_target = LEAST(5, v_active - 5),   -- 最後永遠留 5 份給懲罰區
         round_locked_count = 0,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN (SELECT row_to_json(g) FROM game_state g WHERE id = 1);
END $$;

-- 截標並結算（倒數未完也可提早結算）
CREATE FUNCTION settle_round(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;   -- 等進行中的出價做完
  IF gs.status = 'TIE_BREAK' THEN RAISE EXCEPTION '請先決定撞價決鬥的勝者'; END IF;
  IF gs.status <> 'BIDDING' THEN RAISE EXCEPTION '目前不是競投中（%）', gs.status; END IF;
  UPDATE game_state SET round_ends_at = LEAST(round_ends_at, clock_timestamp()) WHERE id = 1;
  RETURN _settle_continue();
END $$;

CREATE FUNCTION resolve_tie(p_key TEXT, p_winner UUID) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF gs.status <> 'TIE_BREAK' THEN RAISE EXCEPTION '目前沒有撞價決鬥'; END IF;
  IF NOT (p_winner = ANY (gs.tie_break_user_ids)) THEN RAISE EXCEPTION '此人不在這場決鬥中'; END IF;

  PERFORM _lock_gift(gs.tie_break_gift_id, p_winner, gs.tie_break_price, gs.current_round);
  UPDATE game_state SET round_locked_count = round_locked_count + 1,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL
   WHERE id = 1;
  RETURN _settle_continue();
END $$;

-- 懲罰區：剩餘賓客 × 剩餘禮物 隨機錯排（避免抽中自己帶來的），然後同步揭曉
CREATE FUNCTION assign_penalty(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_users UUID[]; v_own INT[];
  v_gifts INT[];  v_gnum INT[];
  v_perm INT[];
  m INT; n INT; k INT; i INT; attempt INT;
  ok BOOLEAN := true;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF gs.status NOT IN ('WAITING','PENALTY_READY') THEN
    RAISE EXCEPTION '目前狀態（%）不能分配懲罰區', gs.status;
  END IF;

  SELECT array_agg(id ORDER BY r), array_agg(own_gift_number ORDER BY r)
    INTO v_users, v_own
    FROM (SELECT id, own_gift_number, random() AS r FROM users WHERE won_gift_id IS NULL) s;
  SELECT array_agg(id ORDER BY gift_number), array_agg(gift_number ORDER BY gift_number)
    INTO v_gifts, v_gnum
    FROM gifts WHERE status = 'ACTIVE';
  m := COALESCE(array_length(v_users, 1), 0);
  n := COALESCE(array_length(v_gifts, 1), 0);
  k := LEAST(m, n);

  IF k > 0 THEN
    FOR attempt IN 1..5000 LOOP
      v_perm := ARRAY(SELECT x FROM generate_series(1, n) x ORDER BY random());
      ok := true;
      FOR i IN 1..k LOOP
        IF v_own[i] IS NOT DISTINCT FROM v_gnum[v_perm[i]] THEN ok := false; EXIT; END IF;
      END LOOP;
      EXIT WHEN ok;
    END LOOP;
    -- 理論上只有「剩 1 人 1 禮而且是自己的」才會無解，此時照樣配對並回報

    FOR i IN 1..k LOOP
      UPDATE gifts SET status = 'PENALTY', winner_user_id = v_users[i],
                       winning_price = 0, won_round = NULL
       WHERE id = v_gifts[v_perm[i]];
      UPDATE users SET won_gift_id = v_gifts[v_perm[i]] WHERE id = v_users[i];
    END LOOP;
  END IF;

  UPDATE gifts SET status = 'LEFTOVER' WHERE status = 'ACTIVE';
  DELETE FROM bids;
  -- 同步揭曉：此刻才公開真相與送禮人
  UPDATE gifts g SET real_item = c.real_item, owner_name = c.owner_name
    FROM gift_catalog c WHERE c.gift_number = g.gift_number;
  UPDATE game_state SET status = 'REVEAL', round_ends_at = NULL,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('paired', k, 'leftover_gifts', n - k,
                           'guests_without_gift', m - k, 'self_match', NOT ok);
END $$;

-- 重置：清空賓客、出價，從 gift_catalog 重新載入禮物
CREATE FUNCTION reset_game(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM _assert_host(p_key);
  PERFORM 1 FROM game_state WHERE id = 1 FOR UPDATE;
  TRUNCATE bids, gift_heat, user_secrets, gifts, users RESTART IDENTITY CASCADE;
  INSERT INTO gifts (gift_number, clues)
    SELECT gift_number, clues FROM gift_catalog ORDER BY gift_number;
  INSERT INTO gift_heat (gift_id) SELECT id FROM gifts;
  UPDATE game_state SET current_round = 1, status = 'WAITING', round_ends_at = NULL,
         round_target = 5, round_locked_count = 0,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('gifts', (SELECT count(*) FROM gifts));
END $$;

-- =====================================================================
-- 權限：匿名只讀公開表、只可呼叫公開 RPC
-- =====================================================================
ALTER TABLE game_state   ENABLE ROW LEVEL SECURITY;
ALTER TABLE users        ENABLE ROW LEVEL SECURITY;
ALTER TABLE gifts        ENABLE ROW LEVEL SECURITY;
ALTER TABLE gift_heat    ENABLE ROW LEVEL SECURITY;
ALTER TABLE bids         ENABLE ROW LEVEL SECURITY;   -- 無 policy = 匿名不可讀寫
ALTER TABLE user_secrets ENABLE ROW LEVEL SECURITY;
ALTER TABLE gift_catalog ENABLE ROW LEVEL SECURITY;

CREATE POLICY public_read ON game_state FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON users      FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON gifts      FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON gift_heat  FOR SELECT TO anon, authenticated USING (true);

REVOKE ALL ON game_state, users, gifts, gift_heat, bids, user_secrets, gift_catalog FROM anon, authenticated;
GRANT SELECT ON game_state, users, gifts, gift_heat TO anon, authenticated;

REVOKE ALL ON FUNCTION _assert_host(TEXT), _guest_json(UUID), _lock_gift(INT, UUID, INT, INT),
  _settle_continue(), _refresh_heat(INT), _bids_heat_trigger() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION server_now(), join_game(TEXT, TEXT, INT), guest_state(UUID, TEXT),
  place_bid(UUID, TEXT, INT, INT, BOOLEAN), start_round(TEXT, INT), settle_round(TEXT),
  resolve_tie(TEXT, UUID), assign_penalty(TEXT), reset_game(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION server_now(), join_game(TEXT, TEXT, INT), guest_state(UUID, TEXT),
  place_bid(UUID, TEXT, INT, INT, BOOLEAN), start_round(TEXT, INT), settle_round(TEXT),
  resolve_tie(TEXT, UUID), assign_penalty(TEXT), reset_game(TEXT) TO anon, authenticated;

-- ---------- Realtime ----------
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['game_state','users','gifts','gift_heat'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                    WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END $$;

-- ---------- 範例禮物（gift_catalog 已有資料時不會覆蓋） ----------
-- 正式派對：在 Table Editor 編輯 gift_catalog（1–40 號），再到大電視按「重置遊戲」載入。
INSERT INTO gift_catalog (gift_number, clues, real_item) VALUES
(1,  ARRAY['白色','重手','會令你流淚'],   '一袋 2kg 洋蔥'),
(2,  ARRAY['長條形','會發熱','夜晚用'],   '高級恆溫暖水袋'),
(3,  ARRAY['名牌','好輕','每日都用'],     '高級牌子牙線 1 盒'),
(4,  ARRAY['圓形','好滑','大人細路都愛'], '巨型麻糬抱枕'),
(5,  ARRAY['黑色','好硬','返工必備'],     '機械鍵盤手托'),
(6,  ARRAY['液體','會起泡','香噴噴'],     'Aesop 洗手液'),
(7,  ARRAY['金屬','會反光','越用越開心'], '復古手沖咖啡壺'),
(8,  ARRAY['紅色','好刺激','小心燙口'],   '地獄級辣麵禮盒'),
(9,  ARRAY['透明','易碎','裝滿希望'],     '水晶招財貓擺設'),
(10, ARRAY['神秘','細細份','價值連城'],   '$200 超市現金券')
ON CONFLICT (gift_number) DO NOTHING;

-- 載入禮物、初始化遊戲
SELECT reset_game('2048');
