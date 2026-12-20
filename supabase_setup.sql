-- =====================================================================
-- 🎁 劇透暗標交換禮物 — Supabase 安裝 SQL（v6：落標燒一半籌碼，籌碼跨輪累積）
-- 用法：整份貼進 Supabase → SQL Editor → Run。可重複執行（會清空所有遊戲資料）。
--
-- 設計重點：
--   * 賓客自己登記：名字 + 4 位 PIN + 包裝相片 + 3 個劇透字，系統自動配禮物編號，
--     禮物和登記人綁定（伺服器端防自投，不靠自報編號）。
--   * 包裝相片放 Storage 公開 bucket「gift-photos」，一開始就公開。
--   * 禮物編號照登記順序。
--   * 送禮人身分：得標者在鎖定那一刻就能在自己頁面看到（經 PIN 驗證）；
--     大電視和其他人到「同步拆禮」才看到。
--   * 籌碼：每人起始 $100，跨輪累積。可出價上限 = 籌碼 − 目前所有出價總和。
--     某份禮物鎖定時，對它出價但沒得標的人退回一半（0.5 四捨五入），其餘燒掉。
--     沒鎖定的禮物上的出價保留到下一輪、不燒；自己按 −1 / −10 / 撤回不燒；得標者其他出價作廢、不燒。
--   * 同價時最先出到該價者得標（不再暫停決鬥）；熱度榜公開每份禮物目前的最高價、人數與領先者名字。
--   * Supabase 開了 safeupdate：所有 DELETE / UPDATE 都要有 WHERE（全表就寫 WHERE true）。
--   * 所有寫入都經 SQL 函式（RPC）；出價上限、截標時間、結算都在伺服器端單一交易內完成。
--   * RLS 開啟：匿名只可讀公開表；PIN、出價明細、送禮人對應不外露。
--   * Host Key 寫死在 _assert_host()，要改請同時改 index.html 的 HOST_KEY。
-- =====================================================================

-- ---------- 0. 清除舊物件（含 v1 的 gift_catalog / join_game / reset_game） ----------
DROP TABLE IF EXISTS bids, gift_heat, gift_secrets, user_secrets, gifts, users, game_state, gift_catalog CASCADE;
DROP FUNCTION IF EXISTS server_now, join_game, register_guest, login_guest, guest_state, update_my_gift,
  place_bid, start_round, settle_round, resolve_tie, assign_penalty, reset_game, reset_bidding, reset_all,
  set_registration, _assert_host, _guest_json, _check_gift_input, _lock_gift, _settle_continue,
  _refresh_heat, _bids_heat_trigger CASCADE;

-- ---------- 1. 遊戲狀態（永遠只有 id = 1） ----------
CREATE TABLE game_state (
  id INT PRIMARY KEY DEFAULT 1 CHECK (id = 1),
  current_round INT NOT NULL DEFAULT 1,
  status TEXT NOT NULL DEFAULT 'WAITING'
    CHECK (status IN ('WAITING','BIDDING','TIE_BREAK','PENALTY_READY','REVEAL')),
  registration_open BOOLEAN NOT NULL DEFAULT true,
  max_gifts INT NOT NULL DEFAULT 1000,           -- 登記上限（實際上不設限），可在 Table Editor 改
  round_ends_at TIMESTAMPTZ,
  round_target INT NOT NULL DEFAULT 5,
  round_locked_count INT NOT NULL DEFAULT 0,
  tie_break_gift_id INT,
  tie_break_price INT,
  tie_break_user_ids UUID[],
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO game_state (id) VALUES (1);

-- ---------- 2. 賓客（公開：不含 PIN、不含自己帶哪份禮物） ----------
CREATE TABLE users (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name TEXT NOT NULL,
  won_gift_id INT,
  joined_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX users_name_uniq ON users (lower(btrim(name)));

CREATE TABLE user_secrets (
  user_id UUID PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  pin_code TEXT NOT NULL CHECK (pin_code ~ '^[0-9]{4}$'),
  chips INT NOT NULL DEFAULT 100 CHECK (chips >= 0)   -- 籌碼（私密；落標燒掉的會從這裡扣）
);

-- ---------- 3. 禮物（公開：編號、相片、劇透字、競投結果） ----------
CREATE TABLE gifts (
  id SERIAL PRIMARY KEY,
  gift_number INT UNIQUE NOT NULL,
  clues TEXT[] NOT NULL,
  photo_path TEXT,                      -- Storage gift-photos 內的路徑
  owner_name TEXT,                      -- REVEAL 才填
  status TEXT NOT NULL DEFAULT 'ACTIVE'
    CHECK (status IN ('ACTIVE','LOCKED','PENALTY','LEFTOVER')),
  winner_user_id UUID REFERENCES users(id) ON DELETE SET NULL,
  winning_price INT,
  won_round INT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 送禮人對應（私密）
CREATE TABLE gift_secrets (
  gift_id INT PRIMARY KEY REFERENCES gifts(id) ON DELETE CASCADE,
  owner_user_id UUID UNIQUE REFERENCES users(id) ON DELETE SET NULL
);

-- ---------- 4. 出價（私密，只經 RPC 存取） ----------
CREATE TABLE bids (
  id SERIAL PRIMARY KEY,
  user_id UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  gift_id INT NOT NULL REFERENCES gifts(id) ON DELETE CASCADE,
  amount INT NOT NULL CHECK (amount > 0 AND amount <= 100),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
  UNIQUE (user_id, gift_id)
);

-- ---------- 5. 熱度榜（公開：最高價、人數、目前領先者） ----------
CREATE TABLE gift_heat (
  gift_id INT PRIMARY KEY REFERENCES gifts(id) ON DELETE CASCADE,
  top_amount INT NOT NULL DEFAULT 0,
  bidder_count INT NOT NULL DEFAULT 0,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  leader_name TEXT                      -- 目前最高價且最早出到該價的人
);

CREATE FUNCTION _refresh_heat(p_gift INT) RETURNS void
LANGUAGE sql SECURITY DEFINER SET search_path = public AS $$
  UPDATE gift_heat h
     SET top_amount   = COALESCE((SELECT max(amount) FROM bids WHERE gift_id = p_gift), 0),
         bidder_count = (SELECT count(*) FROM bids WHERE gift_id = p_gift),
         leader_name  = (SELECT u.name FROM bids b JOIN users u ON u.id = b.user_id
                          WHERE b.gift_id = p_gift
                          ORDER BY b.amount DESC, b.updated_at ASC, b.id ASC LIMIT 1),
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
  IF p_key IS DISTINCT FROM '2048' THEN RAISE EXCEPTION '主持密碼錯誤'; END IF;
END $$;

CREATE FUNCTION _guest_json(p_user UUID) RETURNS json
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT json_build_object(
    'user',     (SELECT row_to_json(u) FROM users u WHERE u.id = p_user),
    'own_gift', (SELECT row_to_json(g) FROM gifts g JOIN gift_secrets s ON s.gift_id = g.id
                  WHERE s.owner_user_id = p_user),
    'won_from', (SELECT ou.name FROM users me
                   JOIN gift_secrets s ON s.gift_id = me.won_gift_id
                   JOIN users ou ON ou.id = s.owner_user_id
                  WHERE me.id = p_user),
    'bids',     COALESCE((SELECT json_agg(json_build_object('gift_id', gift_id, 'amount', amount) ORDER BY gift_id)
                          FROM bids WHERE user_id = p_user), '[]'::json),
    'chips',    (SELECT chips FROM user_secrets WHERE user_id = p_user),
    'balance',  (SELECT chips FROM user_secrets WHERE user_id = p_user)
                - COALESCE((SELECT sum(amount) FROM bids WHERE user_id = p_user), 0)
  );
$$;

-- 檢查劇透字與相片路徑，回傳整理後的劇透字
CREATE FUNCTION _check_gift_input(p_clues TEXT[], p_photo_path TEXT) RETURNS TEXT[]
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v TEXT[];
  c TEXT;
BEGIN
  IF p_clues IS NULL OR array_length(p_clues, 1) IS DISTINCT FROM 3 THEN
    RAISE EXCEPTION '請填 3 個劇透字';
  END IF;
  v := ARRAY[]::TEXT[];
  FOREACH c IN ARRAY p_clues LOOP
    c := btrim(COALESCE(c, ''));
    IF c = '' THEN RAISE EXCEPTION '3 個劇透字都要填'; END IF;
    IF length(c) > 12 THEN RAISE EXCEPTION '每個劇透字最多 12 個字'; END IF;
    v := v || c;
  END LOOP;
  IF p_photo_path IS NOT NULL THEN
    IF p_photo_path !~ '^uploads/[0-9a-f-]{36}\.(jpg|jpeg|png|webp)$' THEN
      RAISE EXCEPTION '相片路徑不正確';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM storage.objects WHERE bucket_id = 'gift-photos' AND name = p_photo_path) THEN
      RAISE EXCEPTION '相片還沒上傳完成，請再試一次';
    END IF;
  END IF;
  RETURN v;
END $$;

-- 鎖定一份禮物：得主離場（其他出價作廢、不燒）；落標者退一半、燒一半
CREATE FUNCTION _lock_gift(p_gift INT, p_user UUID, p_price INT, p_round INT) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE gifts SET status = 'LOCKED', winner_user_id = p_user,
                   winning_price = p_price, won_round = p_round
   WHERE id = p_gift AND status = 'ACTIVE';
  IF NOT FOUND THEN RAISE EXCEPTION '禮物 % 已不在競投中', p_gift; END IF;
  UPDATE users SET won_gift_id = p_gift WHERE id = p_user;
  DELETE FROM bids WHERE user_id = p_user;
  -- 落標燒籌碼：退回出價的一半（0.5 四捨五入，即向上），燒掉其餘 = floor(a/2)
  -- 例：$30 → 退 15 燒 15；$7 → 退 4 燒 3；$1 → 退 1 燒 0
  UPDATE user_secrets s SET chips = GREATEST(0, s.chips - b.amount / 2)
    FROM bids b WHERE b.gift_id = p_gift AND b.user_id = s.user_id;
  DELETE FROM bids WHERE gift_id = p_gift;
END $$;

-- 全局貪婪：鎖到本輪目標。同價時最先出到該價者得標。
CREATE FUNCTION _settle_continue() RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  top RECORD;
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

    -- 同價：最先出到這個價的人得標（ORDER BY updated_at ASC），不再暫停決鬥
    PERFORM _lock_gift(top.gift_id, top.user_id, top.amount, gs.current_round);
    gs.round_locked_count := gs.round_locked_count + 1;
  END LOOP;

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

-- 登記入場：建立賓客 + 禮物，自動配編號。同名同 PIN 再送一次 = 直接登入（防重送）。
CREATE FUNCTION register_guest(p_name TEXT, p_pin TEXT, p_clues TEXT[], p_photo_path TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_name TEXT := btrim(COALESCE(p_name, ''));
  v_user users;
  v_clues TEXT[];
  gs game_state;
  v_num INT;
  v_gift INT;
BEGIN
  IF v_name = '' OR length(v_name) > 20 THEN RAISE EXCEPTION '名字需為 1–20 個字'; END IF;
  IF COALESCE(p_pin, '') !~ '^[0-9]{4}$' THEN RAISE EXCEPTION 'PIN 必須是 4 位數字'; END IF;

  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;   -- 登記逐筆排隊，編號不會撞

  SELECT u.* INTO v_user FROM users u WHERE lower(btrim(u.name)) = lower(v_name);
  IF FOUND THEN
    IF EXISTS (SELECT 1 FROM user_secrets WHERE user_id = v_user.id AND pin_code = p_pin) THEN
      RETURN _guest_json(v_user.id);
    END IF;
    RAISE EXCEPTION '這個名字已有人使用（或 PIN 不正確）';
  END IF;

  IF NOT gs.registration_open OR gs.status <> 'WAITING' THEN
    RAISE EXCEPTION '登記已截止';
  END IF;
  v_clues := _check_gift_input(p_clues, p_photo_path);

  IF (SELECT count(*) FROM gifts) >= gs.max_gifts THEN
    RAISE EXCEPTION '禮物已滿 % 份，登記已截止', gs.max_gifts;
  END IF;
  SELECT COALESCE(max(gift_number), 0) + 1 INTO v_num FROM gifts;   -- 照登記順序編號

  INSERT INTO users (name) VALUES (v_name) RETURNING * INTO v_user;
  INSERT INTO user_secrets (user_id, pin_code) VALUES (v_user.id, p_pin);
  INSERT INTO gifts (gift_number, clues, photo_path) VALUES (v_num, v_clues, p_photo_path)
  RETURNING id INTO v_gift;
  INSERT INTO gift_secrets (gift_id, owner_user_id) VALUES (v_gift, v_user.id);
  INSERT INTO gift_heat (gift_id) VALUES (v_gift);
  RETURN _guest_json(v_user.id);
END $$;

CREATE FUNCTION login_guest(p_name TEXT, p_pin TEXT) RETURNS json
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id UUID;
BEGIN
  SELECT u.id INTO v_id FROM users u JOIN user_secrets s ON s.user_id = u.id
   WHERE lower(btrim(u.name)) = lower(btrim(COALESCE(p_name, ''))) AND s.pin_code = p_pin;
  IF NOT FOUND THEN RAISE EXCEPTION '找不到這個名字，或 PIN 不正確'; END IF;
  RETURN _guest_json(v_id);
END $$;

CREATE FUNCTION guest_state(p_user UUID, p_pin TEXT) RETURNS json
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM user_secrets WHERE user_id = p_user AND pin_code = p_pin) THEN
    RAISE EXCEPTION '登入資料失效，請重新登入';
  END IF;
  RETURN _guest_json(p_user);
END $$;

-- 登記期間修改自己的禮物（p_photo_path 為 NULL = 保留原相片）
CREATE FUNCTION update_my_gift(p_user UUID, p_pin TEXT, p_clues TEXT[], p_photo_path TEXT DEFAULT NULL) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_clues TEXT[];
BEGIN
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR SHARE;
  IF NOT EXISTS (SELECT 1 FROM user_secrets WHERE user_id = p_user AND pin_code = p_pin) THEN
    RAISE EXCEPTION '登入資料失效，請重新登入';
  END IF;
  IF NOT gs.registration_open OR gs.status <> 'WAITING' THEN RAISE EXCEPTION '登記已截止，不能再修改'; END IF;
  v_clues := _check_gift_input(p_clues, p_photo_path);
  UPDATE gifts g SET clues = v_clues, photo_path = COALESCE(p_photo_path, g.photo_path)
    FROM gift_secrets s WHERE s.gift_id = g.id AND s.owner_user_id = p_user;
  RETURN _guest_json(p_user);
END $$;

-- 出價：p_delta 為增減額，只收 -10 / -1 / +1 / +10；-100 = 撤回這份的出價。
-- p_all_in 參數保留只為相容舊版網頁，傳 true 一律拒絕。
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
  IF COALESCE(p_all_in, false) THEN RAISE EXCEPTION '不允許 All-in'; END IF;
  IF p_delta IS NULL OR p_delta NOT IN (-100, -10, -1, 1, 10) THEN
    RAISE EXCEPTION '出價只能 -10、-1、+1、+10';
  END IF;

  -- 先拿 game_state 共享鎖：結算拿排他鎖，兩者自動排隊
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR SHARE;
  IF gs.status <> 'BIDDING' OR gs.round_ends_at IS NULL OR clock_timestamp() > gs.round_ends_at THEN
    RAISE EXCEPTION '本輪已截標';
  END IF;

  SELECT u.* INTO v_user FROM users u JOIN user_secrets s ON s.user_id = u.id
   WHERE u.id = p_user AND s.pin_code = p_pin
   FOR UPDATE OF u;                       -- 同一人的出價逐筆排隊，杜絕超支
  IF NOT FOUND THEN RAISE EXCEPTION '登入資料失效，請重新登入'; END IF;
  IF v_user.won_gift_id IS NOT NULL THEN RAISE EXCEPTION '你已經得到禮物了'; END IF;

  SELECT * INTO v_gift FROM gifts WHERE id = p_gift_id;
  IF NOT FOUND OR v_gift.status <> 'ACTIVE' THEN RAISE EXCEPTION '這份禮物已不在競投中'; END IF;
  IF EXISTS (SELECT 1 FROM gift_secrets WHERE gift_id = p_gift_id AND owner_user_id = p_user) THEN
    RAISE EXCEPTION '不可投自己帶來的禮物';
  END IF;

  SELECT COALESCE(max(amount) FILTER (WHERE gift_id = p_gift_id), 0),
         COALESCE(sum(amount) FILTER (WHERE gift_id <> p_gift_id), 0)
    INTO v_cur, v_others
    FROM bids WHERE user_id = p_user;
  v_max := (SELECT chips FROM user_secrets WHERE user_id = p_user) - v_others;

  v_new := v_cur + p_delta;
  IF v_new < 0 THEN v_new := 0; END IF;
  IF v_new > v_max THEN RAISE EXCEPTION '籌碼不足：這份禮物最多可出 $%', GREATEST(v_max, 0); END IF;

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
CREATE FUNCTION set_registration(p_key TEXT, p_open BOOLEAN) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE gs game_state;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF p_open AND (gs.status <> 'WAITING' OR gs.current_round <> 1
                 OR EXISTS (SELECT 1 FROM gifts WHERE status <> 'ACTIVE')) THEN
    RAISE EXCEPTION '競投已開始，不能重開登記';
  END IF;
  UPDATE game_state SET registration_open = p_open, updated_at = now() WHERE id = 1;
  RETURN json_build_object('registration_open', p_open);
END $$;

CREATE FUNCTION start_round(p_key TEXT, p_seconds INT DEFAULT 60) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_active INT;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF gs.status <> 'WAITING' THEN RAISE EXCEPTION '目前狀態（%）不能開新一輪', gs.status; END IF;
  SELECT count(*) INTO v_active FROM gifts WHERE status = 'ACTIVE';
  IF v_active <= 5 THEN RAISE EXCEPTION '只有 % 份禮物，請直接分配懲罰區', v_active; END IF;

  UPDATE game_state SET status = 'BIDDING',
         registration_open = false,               -- 開第一輪即截止登記
         round_ends_at = clock_timestamp() + make_interval(secs => GREATEST(10, LEAST(p_seconds, 1800))),
         round_target = LEAST(5, v_active - 5),   -- 最後永遠留 5 份給懲罰區
         round_locked_count = 0,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN (SELECT row_to_json(g) FROM game_state g WHERE id = 1);
END $$;

CREATE FUNCTION settle_round(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE gs game_state;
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
DECLARE gs game_state;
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

-- 懲罰區：剩餘賓客 × 剩餘禮物 隨機錯排（避免抽中自己帶來的），然後同步揭曉送禮人
CREATE FUNCTION assign_penalty(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  gs game_state;
  v_users UUID[]; v_own INT[];
  v_gifts INT[];
  v_perm INT[];
  m INT; n INT; k INT; i INT; attempt INT;
  ok BOOLEAN := true;
BEGIN
  PERFORM _assert_host(p_key);
  SELECT * INTO gs FROM game_state WHERE id = 1 FOR UPDATE;
  IF gs.status NOT IN ('WAITING','PENALTY_READY') THEN
    RAISE EXCEPTION '目前狀態（%）不能分配懲罰區', gs.status;
  END IF;

  SELECT array_agg(s.id ORDER BY s.r), array_agg(s.own ORDER BY s.r)
    INTO v_users, v_own
    FROM (SELECT u.id, gsec.gift_id AS own, random() AS r
            FROM users u LEFT JOIN gift_secrets gsec ON gsec.owner_user_id = u.id
           WHERE u.won_gift_id IS NULL) s;
  SELECT array_agg(id ORDER BY gift_number) INTO v_gifts FROM gifts WHERE status = 'ACTIVE';
  m := COALESCE(array_length(v_users, 1), 0);
  n := COALESCE(array_length(v_gifts, 1), 0);
  k := LEAST(m, n);

  IF k > 0 THEN
    FOR attempt IN 1..5000 LOOP
      v_perm := ARRAY(SELECT x FROM generate_series(1, n) x ORDER BY random());
      ok := true;
      FOR i IN 1..k LOOP
        IF v_own[i] IS NOT DISTINCT FROM v_gifts[v_perm[i]] THEN ok := false; EXIT; END IF;
      END LOOP;
      EXIT WHEN ok;
    END LOOP;
    -- 只有「剩 1 人 1 禮而且是自己的」才會無解，此時照樣配對並回報

    FOR i IN 1..k LOOP
      UPDATE gifts SET status = 'PENALTY', winner_user_id = v_users[i],
                       winning_price = 0, won_round = NULL
       WHERE id = v_gifts[v_perm[i]];
      UPDATE users SET won_gift_id = v_gifts[v_perm[i]] WHERE id = v_users[i];
    END LOOP;
  END IF;

  UPDATE gifts SET status = 'LEFTOVER' WHERE status = 'ACTIVE';
  DELETE FROM bids WHERE true;
  -- 同步揭曉：此刻才公開送禮人
  UPDATE gifts g SET owner_name = u.name
    FROM gift_secrets s JOIN users u ON u.id = s.owner_user_id
   WHERE s.gift_id = g.id;
  UPDATE game_state SET status = 'REVEAL', registration_open = false, round_ends_at = NULL,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('paired', k, 'leftover_gifts', n - k,
                           'guests_without_gift', m - k, 'self_match', NOT ok);
END $$;

-- 重置競投（僅管理者在 SQL Editor 用：SELECT reset_bidding('2048');）：保留所有登記，清掉出價與結果，重開登記
CREATE FUNCTION reset_bidding(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM _assert_host(p_key);
  PERFORM 1 FROM game_state WHERE id = 1 FOR UPDATE;
  DELETE FROM bids WHERE true;
  UPDATE gifts SET status = 'ACTIVE', winner_user_id = NULL, winning_price = NULL,
                   won_round = NULL, owner_name = NULL WHERE true;
  UPDATE users SET won_gift_id = NULL WHERE true;
  UPDATE user_secrets SET chips = 100 WHERE true;
  UPDATE gift_heat SET top_amount = 0, bidder_count = 0, updated_at = now() WHERE true;
  UPDATE game_state SET current_round = 1, status = 'WAITING', registration_open = true,
         round_ends_at = NULL, round_target = 5, round_locked_count = 0,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('gifts', (SELECT count(*) FROM gifts));
END $$;

-- 清空全部（僅管理者在 SQL Editor 用：SELECT reset_all('2048');）：刪除所有賓客、禮物與出價（Storage 相片檔不會刪）
CREATE FUNCTION reset_all(p_key TEXT) RETURNS json
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  PERFORM _assert_host(p_key);
  PERFORM 1 FROM game_state WHERE id = 1 FOR UPDATE;
  TRUNCATE bids, gift_heat, gift_secrets, user_secrets, gifts, users RESTART IDENTITY CASCADE;
  UPDATE game_state SET current_round = 1, status = 'WAITING', registration_open = true,
         round_ends_at = NULL, round_target = 5, round_locked_count = 0,
         tie_break_gift_id = NULL, tie_break_price = NULL, tie_break_user_ids = NULL,
         updated_at = now()
   WHERE id = 1;
  RETURN json_build_object('ok', true);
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
ALTER TABLE gift_secrets ENABLE ROW LEVEL SECURITY;

CREATE POLICY public_read ON game_state FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON users      FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON gifts      FOR SELECT TO anon, authenticated USING (true);
CREATE POLICY public_read ON gift_heat  FOR SELECT TO anon, authenticated USING (true);

REVOKE ALL ON game_state, users, gifts, gift_heat, bids, user_secrets, gift_secrets FROM anon, authenticated;
GRANT SELECT ON game_state, users, gifts, gift_heat TO anon, authenticated;

REVOKE ALL ON FUNCTION _assert_host(TEXT), _guest_json(UUID), _check_gift_input(TEXT[], TEXT),
  _lock_gift(INT, UUID, INT, INT), _settle_continue(), _refresh_heat(INT), _bids_heat_trigger()
  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION server_now(), register_guest(TEXT, TEXT, TEXT[], TEXT), login_guest(TEXT, TEXT),
  guest_state(UUID, TEXT), update_my_gift(UUID, TEXT, TEXT[], TEXT), place_bid(UUID, TEXT, INT, INT, BOOLEAN),
  set_registration(TEXT, BOOLEAN), start_round(TEXT, INT), settle_round(TEXT), resolve_tie(TEXT, UUID),
  assign_penalty(TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION server_now(), register_guest(TEXT, TEXT, TEXT[], TEXT), login_guest(TEXT, TEXT),
  guest_state(UUID, TEXT), update_my_gift(UUID, TEXT, TEXT[], TEXT), place_bid(UUID, TEXT, INT, INT, BOOLEAN),
  set_registration(TEXT, BOOLEAN), start_round(TEXT, INT), settle_round(TEXT), resolve_tie(TEXT, UUID),
  assign_penalty(TEXT) TO anon, authenticated;

-- 重置函式只給管理者（SQL Editor / service role），網頁不能呼叫
REVOKE ALL ON FUNCTION reset_bidding(TEXT), reset_all(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION reset_bidding(TEXT), reset_all(TEXT) TO service_role;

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

-- =====================================================================
-- Storage：包裝相片（公開 bucket，限圖片、5 MB）
-- 匿名只可上傳到 uploads/ 資料夾，不可覆寫或刪除。
-- =====================================================================
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('gift-photos', 'gift-photos', true, 5242880, ARRAY['image/jpeg','image/png','image/webp'])
ON CONFLICT (id) DO UPDATE SET public = EXCLUDED.public,
  file_size_limit = EXCLUDED.file_size_limit, allowed_mime_types = EXCLUDED.allowed_mime_types;

DROP POLICY IF EXISTS gift_photos_upload ON storage.objects;
DROP POLICY IF EXISTS gift_photos_read ON storage.objects;
CREATE POLICY gift_photos_upload ON storage.objects FOR INSERT TO anon, authenticated
  WITH CHECK (bucket_id = 'gift-photos' AND (storage.foldername(name))[1] = 'uploads');
CREATE POLICY gift_photos_read ON storage.objects FOR SELECT TO anon, authenticated
  USING (bucket_id = 'gift-photos');
