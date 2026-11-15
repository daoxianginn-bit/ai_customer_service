-- ============================================================
-- AI 客服系統完整資料庫腳本（含訂房功能）
--
-- 這是專案唯一的資料庫腳本，沒有其他分散的 migration 檔案要另外執行。
-- 全新 Supabase 專案：整份貼到 SQL Editor 執行一次即可。
-- 既有專案升級：一樣整份重新執行，全部語句都用 IF NOT EXISTS / DROP+CREATE / 條件式 UPDATE，
--   可重複執行不會出錯，也不會重複套用同一筆資料補正。
--
-- 章節順序：1~8 建立資料表與欄位 → 9 RLS 權限 → 10~11 初始資料與儲存空間 → 12 既有資料補正。
-- 新增欄位請放在對應章節的 ALTER 區塊；新增「改既有資料」的語句請放到第 12 節，
-- 那裡的前提是所有表格欄位都已經建好。
-- ============================================================

-- 1. 設定表
CREATE TABLE IF NOT EXISTS public.settings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    created_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT timezone('utc'::text, now()) NOT NULL,
    is_ai_enabled BOOLEAN DEFAULT true,
    active_ai TEXT DEFAULT 'gpt',
    gpt_api_key TEXT,
    gpt_model_name TEXT DEFAULT 'gpt-4.1-mini',
    gpt_temperature FLOAT DEFAULT 0.7,
    gpt_max_tokens INTEGER DEFAULT 2000,
    gpt_reasoning_effort TEXT DEFAULT 'none',
    gpt_verbosity TEXT DEFAULT 'medium',
    gemini_api_key TEXT,
    gemini_model_name TEXT DEFAULT 'gemini-pro',
    gemini_temperature FLOAT DEFAULT 1.0,
    gemini_max_tokens INTEGER DEFAULT 2000,
    gemini_thinking_level TEXT DEFAULT 'high',
    system_prompt TEXT DEFAULT '你是一個專業的客服助手。',
    reference_text TEXT DEFAULT '',
    reference_file_url TEXT DEFAULT '',
    line_channel_access_token TEXT,
    line_channel_secret TEXT,
    handover_keywords TEXT DEFAULT '真人,客服,人工',
    handover_timeout_minutes INTEGER DEFAULT 30,
    agent_user_ids TEXT DEFAULT '',
    conversation_retention_days INTEGER DEFAULT 3,
    business_name TEXT DEFAULT '', -- 民宿/商家名稱，客製訊息發送的 [民宿名稱] 合併欄位
    customer_service_line TEXT DEFAULT '', -- 客服 LINE 帳號/ID，客製訊息發送的 [客服LINE] 合併欄位
    booking_gift_message TEXT DEFAULT '' -- 禮金/加購項目說明，客製訊息發送的 [禮金內容] 合併欄位
);

-- 2. 用戶狀態表
CREATE TABLE IF NOT EXISTS public.user_states (
    line_user_id TEXT PRIMARY KEY,
    nickname TEXT,
    is_human_mode BOOLEAN DEFAULT false,
    last_human_interaction TIMESTAMP WITH TIME ZONE,
    last_ai_reset_at TIMESTAMP WITH TIME ZONE
    -- last_event_id / booking_session / last_message_at / first_message_at / avatar_url 由後面的 ALTER TABLE 補齊，新舊專案都適用
);

-- 3. 事件去重表 (防止 LINE Webhook 重試導致重複回覆)
CREATE TABLE IF NOT EXISTS public.processed_events (
    event_id TEXT PRIMARY KEY,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);

-- 4. 知識庫項目（可新增多筆文字或檔案，AI 回覆時參考所有已啟用項目）
CREATE TABLE IF NOT EXISTS public.knowledge_base_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    type TEXT NOT NULL CHECK (type IN ('text', 'file')),
    title TEXT NOT NULL,
    content TEXT,
    file_url TEXT,
    file_name TEXT,
    is_active BOOLEAN DEFAULT true,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

-- 5. 真人客服歷史紀錄（append-only，轉回 AI 時寫入一筆，不覆蓋）
CREATE TABLE IF NOT EXISTS public.handover_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    line_user_id TEXT NOT NULL,
    nickname TEXT,
    triggered_keyword TEXT,
    started_at TIMESTAMPTZ NOT NULL,
    ended_at TIMESTAMPTZ,
    resolved_by TEXT,
    status TEXT DEFAULT 'open' CHECK (status IN ('open', 'closed'))
);
CREATE INDEX IF NOT EXISTS idx_handover_logs_user ON public.handover_logs(line_user_id, started_at DESC);

-- 6. 完整對話紀錄（預設保留 3 天，由排程功能清除，天數見 settings.conversation_retention_days）
CREATE TABLE IF NOT EXISTS public.conversations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    line_user_id TEXT NOT NULL,
    nickname TEXT,
    direction TEXT NOT NULL CHECK (direction IN ('inbound', 'outbound')),
    content TEXT NOT NULL,
    source TEXT NOT NULL CHECK (source IN ('user', 'ai_gpt', 'ai_gemini', 'human_agent', 'system')),
    created_at TIMESTAMPTZ DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_conversations_user ON public.conversations(line_user_id, created_at DESC);
CREATE INDEX IF NOT EXISTS idx_conversations_created_at ON public.conversations(created_at);
-- 客人每一則訊息的「處理過程診斷」：bot 走了哪條路（進流程／轉真人／AI 問答／被忽略）、
-- 從訊息裡擷取到哪些欄位、還缺什麼、AI 回了什麼原文、哪裡出錯。只寫在 inbound 那一列，
-- 後台對話紀錄展開就能直接看出「bot 為什麼這樣回」，不用再去翻 Netlify 的 function log。
ALTER TABLE public.conversations ADD COLUMN IF NOT EXISTS meta JSONB;

-- 7. 管理員個人資料（銜接 Supabase Auth 帳號，之後角色權限掛在這）
CREATE TABLE IF NOT EXISTS public.admin_profiles (
    id UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
    display_name TEXT,
    role TEXT DEFAULT 'admin',
    created_at TIMESTAMPTZ DEFAULT now()
);

-- 8. 訂房功能：房型／定價／包棟方案／加人規則／日期區間／促銷
-- 設計原則：定價一律用「房型/方案 + tier 文字欄位」正規化存放，之後新增定價級距只需要多一筆資料，不需要改表結構。

CREATE TABLE IF NOT EXISTS public.room_types (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    floor TEXT DEFAULT '',
    capacity INTEGER NOT NULL,
    max_extra_persons INTEGER DEFAULT 0,
    display_order INTEGER DEFAULT 0,
    is_active BOOLEAN DEFAULT true,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
    -- type / equipment 由後面的 ALTER TABLE 補齊，新舊專案都適用
);

-- room_types 後來加的欄位：「房型與空間維護」頁面用來管理房間/空間的基本資料。
-- type 用自由文字（不是固定選項），預設「房間」；只有 type='房間' 的資料列會出現在「房型定價」的
-- 訂價/訂房邏輯裡（其他 type 例如「空間」是純設施紀錄，不能訂房、不需要價格）。
ALTER TABLE public.room_types ADD COLUMN IF NOT EXISTS type TEXT DEFAULT '房間';
ALTER TABLE public.room_types ADD COLUMN IF NOT EXISTS equipment TEXT DEFAULT ''; -- 設備說明，自由文字
-- 這個房型個別租房時的押金。訂單開了幾間房，押金就加總幾間（見「房型與定價」頁與
-- messageVariables.ts 的 computeOrderAmounts）；包棟不用這個欄位，是另外固定的
-- settings.whole_house_security_deposit。
ALTER TABLE public.room_types ADD COLUMN IF NOT EXISTS security_deposit NUMERIC NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS public.room_pricing (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    tier TEXT NOT NULL,
    price NUMERIC,
    UNIQUE (room_type_id, tier)
);

CREATE TABLE IF NOT EXISTS public.room_extra_person_pricing (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    tier TEXT NOT NULL,
    price NUMERIC,
    UNIQUE (room_type_id, tier)
);

-- 耗材維護：會被用掉、需要補貨的消耗品（例如沐浴乳、衛生紙）。跟床單/毛巾這類重複使用、
-- 每次送洗依件計價的布巾備品是不同的資料模型（耗材看庫存量，布巾看洗滌成本），
-- 各自有獨立的資料表（布巾備品見後面 8.8 節的 linen_items 等表），
-- 但前端「備品管理」頁面把兩者放在同一頁的不同分頁，方便管理員一次維護完。
CREATE TABLE IF NOT EXISTS public.consumables (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    unit TEXT DEFAULT '', -- 單位，例如：瓶、包、捲
    stock_quantity INTEGER DEFAULT 0,
    restock_threshold INTEGER DEFAULT 0, -- 低於這個數字在畫面上標示「該補貨了」
    notes TEXT DEFAULT '',
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);

-- 耗材可以對應到多個房型/空間（例如衛生紙每個房間都要），房型/空間也可以對應多種耗材
CREATE TABLE IF NOT EXISTS public.consumable_spaces (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    consumable_id UUID NOT NULL REFERENCES public.consumables(id) ON DELETE CASCADE,
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    UNIQUE (consumable_id, room_type_id)
);

CREATE TABLE IF NOT EXISTS public.whole_house_packages (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    occupancy INTEGER NOT NULL,
    display_order INTEGER DEFAULT 0,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
    -- room_layout / is_default 由後面的 ALTER TABLE 補齊，新舊專案都適用
);

-- 同一個人數（occupancy）現在可以有多筆方案，各自代表不同的房型組合（例如 8 人的「4+4」
-- 跟「2+2+4」各是獨立一筆，各自連自己的 whole_house_package_rooms 跟 whole_house_package_pricing）。
-- room_layout 是純顯示用標籤；is_default 標記客人沒有指定房型組合時系統要自動選哪一筆
-- （同一 occupancy 只能有一筆 is_default=true，由後台編輯畫面自己保證，資料庫沒有加約束——
-- 避免既有資料在升級當下就不符合約束而炸掉）。
ALTER TABLE public.whole_house_packages ADD COLUMN IF NOT EXISTS room_layout TEXT DEFAULT '';
ALTER TABLE public.whole_house_packages ADD COLUMN IF NOT EXISTS is_default BOOLEAN NOT NULL DEFAULT true;

CREATE TABLE IF NOT EXISTS public.whole_house_package_pricing (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    package_id UUID NOT NULL REFERENCES public.whole_house_packages(id) ON DELETE CASCADE,
    tier TEXT NOT NULL,
    price NUMERIC,
    UNIQUE (package_id, tier)
);

CREATE TABLE IF NOT EXISTS public.whole_house_package_rooms (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    package_id UUID NOT NULL REFERENCES public.whole_house_packages(id) ON DELETE CASCADE,
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    UNIQUE (package_id, room_type_id)
);

CREATE TABLE IF NOT EXISTS public.whole_house_extra_person_rules (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    rule_type TEXT NOT NULL, -- 'no_extra_room'（不多開房）/ 'extra_room'（多開房）
    rule_label TEXT DEFAULT '',
    tier TEXT NOT NULL,
    price NUMERIC,
    UNIQUE (rule_type, tier)
);

-- 特殊指定日期價格：日期區間（可選填人數，NULL＝不分人數都套用）直接指定一個絕對金額，
-- 優先權最高，計算包棟報價時第一個檢查，命中就直接用這個金額當「當晚基礎價」，
-- 不再跑平日/小假日/連假/旺季那套 tier 判斷（見 bookingEngine.ts 的 getSpecialPrice()）。
-- 促銷方案／連住折扣要不要繼續疊加在這個金額上面，由 settings.special_price_stacks_with_discounts 決定。
CREATE TABLE IF NOT EXISTS public.special_prices (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    start_date DATE NOT NULL,
    end_date DATE NOT NULL,
    name TEXT DEFAULT '',
    occupancy INTEGER,
    price NUMERIC NOT NULL,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_special_prices_dates ON public.special_prices(start_date, end_date);

-- 加開房費：客人實際要求的房型組合比標準房型多開的每一間，依這間房的容量收費
-- （例如雙人房 1000、四人房 1500）。每種實際存在的容量各一筆，新增房型容量時
-- 這裡也要補一筆，不然那個容量沒有加開費資料時預設視為 0。
CREATE TABLE IF NOT EXISTS public.room_capacity_pricing (
    capacity INTEGER PRIMARY KEY,
    extra_room_fee NUMERIC NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.promotions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    discount_percent NUMERIC NOT NULL DEFAULT 0,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
    -- discount_type / discount_amount 由後面的 ALTER TABLE 補齊，新舊專案都適用
);

-- 促銷除了打折 % 之外，也能設固定金額折抵（例如「早鳥折 500 元」）。
-- discount_type='percent'（預設，沿用既有的 discount_percent 欄位）；'amount' 時改用 discount_amount
-- 直接從房價扣，兩個欄位都保留、依 discount_type 決定套用哪一個，不會互相覆蓋。
ALTER TABLE public.promotions ADD COLUMN IF NOT EXISTS discount_type TEXT NOT NULL DEFAULT 'percent';
ALTER TABLE public.promotions ADD COLUMN IF NOT EXISTS discount_amount NUMERIC NOT NULL DEFAULT 0;

CREATE TABLE IF NOT EXISTS public.booking_date_ranges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    range_type TEXT NOT NULL, -- '旺季' / '連假'
    start_date DATE NOT NULL,
    end_date DATE NOT NULL,
    label TEXT DEFAULT '',
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);
-- 節日固定價：有填就代表這段日期「不看人數統一價」——每晚直接用這個金額，不算床位×基礎價、
-- 不加日期加價、也不加加開房費（跟特殊指定日期價格同一套邏輯；兩者同時命中時以特殊日期價格為準）。
-- NULL＝照公式計價（原本的行為）。要不要再疊加促銷／連住折扣，沿用 settings.special_price_stacks_with_discounts。
ALTER TABLE public.booking_date_ranges ADD COLUMN IF NOT EXISTS fixed_price NUMERIC;

-- 訂房相關的 settings 欄位（既有專案升級用；新專案 CREATE TABLE 時不含這些，靠這幾行 ALTER 補齊）
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS booking_whole_house_enabled BOOLEAN DEFAULT true;
-- 特殊指定日期價格命中時，促銷方案／連住折扣要不要繼續疊加：true＝疊加（特殊價格只是換掉基礎價，
-- 折扣照常套用，實收可能比設定的特殊價格低）；false＝不疊加（特殊價格就是當晚最終金額）。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS special_price_stacks_with_discounts BOOLEAN NOT NULL DEFAULT true;

-- 純公式驅動計價（取代同人數多方案手動定價那套）：標準房型的價格 = 床位數 × 每床基礎價，
-- 人數剛好滿載（等於床位數）再加滿載獎勵；標準房型怎麼湊見 bookingEngine.ts 的
-- computeStandardRoomLayout()。日期加價沿用 booking_date_ranges 的 tier 判斷，平日固定 +0，
-- 其餘三個 tier 各自的加價金額存在這裡。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS bed_base_rate NUMERIC NOT NULL DEFAULT 1000;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS full_occupancy_bonus NUMERIC NOT NULL DEFAULT 500;
-- 低於這個人數不自動報價，直接轉真人客服確認（見 line-webhook.ts 的「無法自動試算」訊息）。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS min_group_headcount INTEGER NOT NULL DEFAULT 1;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS date_surcharge_small_holiday NUMERIC NOT NULL DEFAULT 5000;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS date_surcharge_peak NUMERIC NOT NULL DEFAULT 8000;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS date_surcharge_long_holiday NUMERIC NOT NULL DEFAULT 12000;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS consecutive_stay_discount_cleaning NUMERIC DEFAULT 0;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS consecutive_stay_discount_no_cleaning NUMERIC DEFAULT 0;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS consecutive_stay_default_option TEXT DEFAULT 'no_cleaning';
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS peak_season_weekday_tier TEXT DEFAULT 'peak';
-- 平日算到週幾：'sun_thu'＝日~四是平日、五六是小假日（原本唯一的行為）；'sun_fri'＝日~五是平日、只有週六算小假日。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS weekday_range TEXT DEFAULT 'sun_thu';
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS booking_trigger_keywords TEXT DEFAULT '我要訂房,訂房';
-- 【已停用】quote_sheet_id / quote_sheet_gid：原本用來鏡射寫入 Google「報價」試算表，
-- 該功能已整個移除，程式不再讀寫這兩個欄位。保留欄位定義只是為了讓既有資料庫不需要跑破壞性的
-- DROP COLUMN；確定不再需要時可以自行執行：
--   ALTER TABLE public.settings DROP COLUMN IF EXISTS quote_sheet_id, DROP COLUMN IF EXISTS quote_sheet_gid;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS quote_sheet_id TEXT DEFAULT '';
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS quote_sheet_gid TEXT DEFAULT '0';

-- 訂房行事曆訂閱網址（netlify/functions/calendar-feed.ts）的通行碼。這是 2026-08 版本用的舊功能
-- （行事曆軟體訂閱一個 URL，Google/TimeTree/Apple 都適用），後來改成直接寫入指定的 Google 行事曆
-- （見下面 google_calendar_id 等欄位），程式已經不再讀寫這個欄位，比照本專案「舊欄位保留不刪」的慣例
-- （LINE 串接改多帳號時 settings 的舊 channel token 欄位也是這樣處理）留著不動，避免不必要的欄位異動。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS calendar_feed_token TEXT DEFAULT '';

-- Google 行事曆同步（服務帳號直接寫入事件，取代上面舊的訂閱網址做法）：
--   google_calendar_id：要寫入哪一個 Google 行事曆，管理員在 Google 日曆設定裡複製「行事曆 ID」貼過來。
--   google_service_account_json：GCP 服務帳號的金鑰檔（JSON）原文貼上，用來簽發存取權杖呼叫
--     Calendar API，等同密碼，不要外流。管理員要記得把上面設定的行事曆「分享」給這組服務帳號的信箱
--     （在服務帳號金鑰的 client_email 欄位可以找到），並給予「可以變更活動」的權限，否則寫入會被拒絕。
--   last_synced_at / last_sync_status / last_sync_summary：「排程管理」的 sync_calendars 排程執行完寫回，
--     供後台顯示最後一次同步的結果，跟 ota_channels 的 last_import_* 同一套設計。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_calendar_id TEXT;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_service_account_json TEXT;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_calendar_last_synced_at TIMESTAMPTZ;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_calendar_last_sync_status TEXT; -- 'success' | 'failed'，還沒同步過是 NULL
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_calendar_last_sync_summary TEXT;
-- 事件標題/內容的格式版本（對應 scheduled-tasks-run.ts 的 GOOGLE_EVENT_FORMAT_VERSION）。
-- 跟程式碼裡的版本對不起來時，同步排程會忽略「這張訂單沒異動」的判斷、整批重推一次，
-- 讓行事曆上既有的事件跟著換成新格式，不用手動去清 bookings.google_synced_at。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS google_calendar_format_version INTEGER NOT NULL DEFAULT 0;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS booking_welcome_message TEXT DEFAULT '🏡 LINE AI 訂房
若您想先詢問空房或報價，請直接回覆以下資訊，我們會協助您確認：

姓名 :
電話 :
入住日期：
退房日期：
入住人數：
大人小孩：O大O小/O幼(3歲以下)
是否包棟：';
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS booking_quote_message TEXT DEFAULT '入住日期：[入住日期]
退房日期：[退房日期]
入住人數：[人數]
是否包棟：[是否包棟]
價格：[總金額]

提醒您，實際空房與價格會依日期、人數與平台狀況為準，
確定訂房請回覆『是』或『否』，或者轉『真人客服』替您服務謝謝 😊';
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS booking_confirm_message TEXT DEFAULT '親愛的 [姓名] 您好，感謝您預訂我們的民宿！為您保留的訂房資訊如下：

🔸 入住日期： [入住日期] 15:00 後
🔸 退房日期： [退房日期] 11:00 前
🔸 房型與人數： [是否包棟] / [人數] 位 ([大人小孩])
🔸 訂單總額： [總金額]
🔸 本次需匯訂金： [訂金]

💳 【匯款帳號資訊】
銀行代碼： 808
銀行名稱： 玉山銀行
帳號： 0118979100691

⚠️ 溫馨提醒：
請於 [匯款日時間] 前完成匯款，以利為您保留房間。若逾期未匯款，系統將自動取消訂房，不另行通知喔。
匯款完成後，請回傳「帳號後五碼」或「轉帳明細截圖」，我們查帳無誤後會立即傳送【訂房成功確認信】給您！';
-- 目前生效中的促銷方案：後台選定後，LINE 訂房對話流程會自動套用同一個。放在 promotions 表格之後（要參照其 id）。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS active_promotion_id UUID REFERENCES public.promotions(id) ON DELETE SET NULL;
-- 押金：改版前是每筆訂單固定收取的可退款保證金。現在拆成兩種——個別租房用 room_types.security_deposit
-- （每個房型各自設定，訂單開了幾間房就加總幾間）；包棟不能用加總（風險是整棟的，跟開幾間房無關），
-- 沿用這個欄位當包棟專用的固定金額，語意從「每筆訂單」窄化成「包棟訂單」，欄位本身不用改名。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS security_deposit_amount NUMERIC NOT NULL DEFAULT 3000;
-- 訂金比例：以「房價」為基數，不含押金。30 代表房價的 30%。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS deposit_percent NUMERIC NOT NULL DEFAULT 30;

-- 匯款截止時間：改版前是「依送出時間算當天/隔天 21:00」寫死的邏輯，傍晚送出的客人可能只剩 3 小時，
-- 半夜的客服又看不到通知。現在改成後台可調整的「送出後 N 小時」，見 line-webhook.ts 的
-- computePaymentDeadlineDate()。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS payment_deadline_hours INTEGER NOT NULL DEFAULT 10;
-- 包棟押金：見上面 security_deposit_amount 的說明，這是給新的（個別房型押金加總 vs 包棟固定金額）
-- 兩種算法用的正式欄位名稱；security_deposit_amount 保留給包棟繼續用，新程式碼一律讀這個。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS whole_house_security_deposit NUMERIC NOT NULL DEFAULT 3000;
-- 主帳號：不能被其他管理員移除（見 delete-admin.ts）。目前先簡單存一個 user id，
-- 之後如果要做更完整的多角色權限，應該改接到上面第 7 節已經預留、但還沒接上的 admin_profiles.role，
-- 這裡只是先解決「主帳號不能被刪」這個當下的需求。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS primary_admin_id UUID REFERENCES auth.users(id) ON DELETE SET NULL;

-- user_states 後來加的欄位（新專案 CREATE TABLE 時不含這些，靠這幾行 ALTER 補齊，既有專案升級也適用）
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS last_event_id TEXT;
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS booking_session TEXT; -- 訂房對話流程：進行中的訂房詢問狀態（JSON），null＝目前沒有進行中的詢問
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS last_message_at TIMESTAMP WITH TIME ZONE; -- 最近一次跟 LINE 官方帳號互動的時間（不分是否轉真人/訂房），供「客製訊息發送」查詢聯絡人清單用
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS first_message_at TIMESTAMP WITH TIME ZONE; -- 第一次互動時間，只在 line-webhook.ts 第一次見到這個 line_user_id 時寫入一次，之後不會再更新
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS avatar_url TEXT; -- LINE 大頭貼網址，跟暱稱同時機快取（第一次互動 / 手動按「重新整理暱稱」時更新）
-- 客人要求不接收行銷群發。跟封鎖 LINE 官方帳號不一樣——封鎖會連客服/訂房管道都一起失去，
-- 這個只影響「客製訊息發送」頁挑選名單時排不排得到這個人，個別客服對話不受影響。
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS marketing_opt_out BOOLEAN NOT NULL DEFAULT false;

-- 同一位客人幾乎同時傳兩則訊息時，LINE 常常拆成兩次獨立的 webhook 呼叫送過來（不是同一次
-- events[] 陣列裡那種會被序列化處理的批次），兩次呼叫各自跑在互不相干的 function 執行環境，
-- 會同時讀寫同一份 booking_session，後寫的蓋掉先寫的。這個欄位是處理訂房流程期間搶的一個帶效期
-- 鎖位，null／逾期＝目前沒有人在處理，見 line-webhook.ts 的 acquireFlowLock()。
ALTER TABLE public.user_states ADD COLUMN IF NOT EXISTS flow_lock_at TIMESTAMP WITH TIME ZONE;

-- ========================================================================
-- 2.5 多 LINE 官方帳號（多 webhook）
--
-- 改版前整套系統假設只有一個官方帳號，憑證直接放在 settings 表。現在要同時經營三種角色：
--   customer 客戶用：既有的訂房詢問／AI 問答／轉真人，全功能。
--   vendor   廠商用：接收訂單完成統計，並可回覆簡短確認（例如「已備貨」）。
--   internal 團隊內部用：接收訂單完成統計。
--
-- ⚠️ 最關鍵的一點：LINE 的 user ID 是「每個官方帳號各自獨立」的——同一個人在客戶帳號
-- 和廠商帳號會拿到兩組完全不同的 userId，彼此無法對應。所以聯絡人、對話、訂單都必須
-- 標記自己屬於哪個 channel，user_states 的主鍵也要從 line_user_id 改成
-- (channel_id, line_user_id) 複合鍵，否則兩個帳號的同名 userId 會互相覆蓋。
-- ========================================================================
CREATE TABLE IF NOT EXISTS public.line_channels (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,                       -- 官方帳號名稱，後台各處顯示用
    role TEXT NOT NULL DEFAULT 'customer' CHECK (role IN ('customer', 'vendor', 'internal')),
    channel_access_token TEXT NOT NULL DEFAULT '',
    channel_secret TEXT NOT NULL DEFAULT '',
    is_active BOOLEAN NOT NULL DEFAULT true,
    display_order INTEGER NOT NULL DEFAULT 0,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_line_channels_role ON public.line_channels(role) WHERE is_active;

-- 既有專案升級：把 settings 裡原本那組憑證搬成第一個 customer 角色的頻道。
-- 只在 line_channels 全空時執行一次，避免重跑腳本又多長一筆重複的頻道。
INSERT INTO public.line_channels (name, role, channel_access_token, channel_secret, display_order)
SELECT '客戶用官方帳號', 'customer',
       COALESCE(s.line_channel_access_token, ''), COALESCE(s.line_channel_secret, ''), 0
FROM public.settings s
WHERE NOT EXISTS (SELECT 1 FROM public.line_channels)
LIMIT 1;

-- 各表補上 channel_id。既有資料一律歸到「第一個 customer 頻道」——升級前的資料本來就
-- 全部來自那個唯一的官方帳號，這個歸屬是事實而不是猜測。
ALTER TABLE public.user_states   ADD COLUMN IF NOT EXISTS channel_id UUID REFERENCES public.line_channels(id) ON DELETE CASCADE;
ALTER TABLE public.conversations ADD COLUMN IF NOT EXISTS channel_id UUID REFERENCES public.line_channels(id) ON DELETE SET NULL;
ALTER TABLE public.handover_logs ADD COLUMN IF NOT EXISTS channel_id UUID REFERENCES public.line_channels(id) ON DELETE SET NULL;
ALTER TABLE public.bookings      ADD COLUMN IF NOT EXISTS channel_id UUID REFERENCES public.line_channels(id) ON DELETE SET NULL;

DO $$
DECLARE
  default_channel UUID;
BEGIN
  SELECT id INTO default_channel FROM public.line_channels
   WHERE role = 'customer' ORDER BY display_order, created_at LIMIT 1;
  IF default_channel IS NULL THEN RETURN; END IF;

  UPDATE public.user_states   SET channel_id = default_channel WHERE channel_id IS NULL;
  UPDATE public.conversations SET channel_id = default_channel WHERE channel_id IS NULL;
  UPDATE public.handover_logs SET channel_id = default_channel WHERE channel_id IS NULL;
  UPDATE public.bookings      SET channel_id = default_channel WHERE channel_id IS NULL;

  -- 補完才能設 NOT NULL，也才能把它放進主鍵
  ALTER TABLE public.user_states ALTER COLUMN channel_id SET NOT NULL;

  -- 主鍵從 line_user_id 換成 (channel_id, line_user_id)。
  -- 用 DO 區塊判斷是不是已經換過，讓整份腳本重跑時不會炸掉。
  IF EXISTS (
    SELECT 1 FROM pg_constraint c
     WHERE c.conrelid = 'public.user_states'::regclass AND c.contype = 'p'
       AND (SELECT COUNT(*) FROM unnest(c.conkey)) = 1
  ) THEN
    ALTER TABLE public.user_states DROP CONSTRAINT user_states_pkey;
    ALTER TABLE public.user_states ADD CONSTRAINT user_states_pkey PRIMARY KEY (channel_id, line_user_id);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_user_states_channel ON public.user_states(channel_id, last_message_at DESC);
CREATE INDEX IF NOT EXISTS idx_conversations_channel ON public.conversations(channel_id, created_at DESC);

-- 訂單完成（退房後）統計推播用：記錄這筆訂單已經推播過，避免排程每次跑都重複發送。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS completion_notified_at TIMESTAMPTZ;

-- 通知名單：排程管理的各種自動通知（尾款提醒、待確認訂單通知、押金處理通知、洗滌排程…）
-- 要發給「某個官方帳號底下的某幾位聯絡人，或群組」，不是整個帳號的全部聯絡人。
-- 在後台勾選聯絡人存成具名清單，各排程可以共用同一份、也可以各自建立自己的名單。
CREATE TABLE IF NOT EXISTS public.notification_recipient_groups (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    channel_id UUID NOT NULL REFERENCES public.line_channels(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    line_user_ids JSONB NOT NULL DEFAULT '[]', -- 該 channel 底下被勾選的 user_states.line_user_id 陣列
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_notification_groups_channel ON public.notification_recipient_groups(channel_id);

-- 顧客喊「真人客服」時要通知誰。指到上面那張表的一筆名單，名單本身就帶了「用哪個官方帳號發、
-- 發給哪些人」，所以要通知團隊內部用帳號的聯絡人，直接在後台勾選即可，換人不用改程式。
-- 這個 ALTER 必須放在 notification_recipient_groups 建立之後，不然全新安裝時外鍵會找不到目標。
-- 沒設定時退回舊行為：用客戶用官方帳號推播給 settings.agent_user_ids，既有安裝不會突然收不到通知。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS handover_notification_group_id UUID REFERENCES public.notification_recipient_groups(id) ON DELETE SET NULL;

-- AI 忽略關鍵字（逗號分隔）：訊息只要含有其中一個字就整則跳過，不進訂房流程、不轉真人、
-- 也不呼叫 AI，純粹留一筆對話紀錄。給不該被系統接住的雜訊訊息用，跟 handover_keywords（觸發轉真人）
-- 用途相反，兩者互相獨立。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS ai_ignore_keywords TEXT DEFAULT '';

-- 自動回覆標籤：系統自動發給客人的 LINE 訊息（AI 問答、訂房流程、系統提示、排程與範本推播）
-- 第一行加上這段文字，讓客人分得出是機器人還是真人在回。客服工作台的真人回覆不加。
-- 後台「AI 引擎 → 自動回覆標籤」可關閉或改字；文字清空也等於不加。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS ai_reply_label_enabled BOOLEAN NOT NULL DEFAULT true;
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS ai_reply_label TEXT NOT NULL DEFAULT '<AI客服>';

-- LINE 群組（機器人被邀進去的群組聊天，例如內部用來接收推播通知的群組），
-- 跟上面的 notification_recipient_groups（本系統自訂的收件人名單）是完全不同的兩件事——
-- 這裡存的是「LINE 平台本身的群組」，group_id 是 LINE 那邊的群組識別碼。
-- 沒辦法主動查「機器人在哪些群組裡」，只能被動從 webhook 事件（join／群組內的訊息）
-- 收到 groupId 才記錄下來，見 line-webhook.ts 的 handleGroupEvent()。
CREATE TABLE IF NOT EXISTS public.line_groups (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    channel_id UUID NOT NULL REFERENCES public.line_channels(id) ON DELETE CASCADE,
    group_id TEXT NOT NULL,
    name TEXT, -- 呼叫 LINE 的 getGroupSummary() 取得，拿不到（權限不足／群組已解散）就留空，後台顯示群組 ID 代替
    is_active BOOLEAN NOT NULL DEFAULT true, -- 機器人被踢出/離開群組時設 false，保留歷史紀錄不刪列
    last_message_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (channel_id, group_id)
);
CREATE INDEX IF NOT EXISTS idx_line_groups_channel_active ON public.line_groups(channel_id) WHERE is_active;

-- 群組成員：排程通知要 @tag 特定成員時，需要知道對方的 LINE user ID 才能組出 mention。
--
-- 為什麼是「被動記錄有發言過的人」而不是直接跟 LINE 要完整成員名單：LINE 的
-- GET /v2/bot/group/{groupId}/members/ids 只開放給認證帳號或付費帳號，一般未認證的官方帳號
-- 呼叫會被回 403。所以這裡改成每當群組裡有人發言，就把發言者記下來（display_name 用
-- getGroupMemberProfile() 取得，這支沒有帳號等級限制）。代價是「從來沒在群組裡講過話的人」
-- 不會出現在可 tag 的名單裡，請那個人在群組隨便講一句就會被記錄到。
CREATE TABLE IF NOT EXISTS public.line_group_members (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    channel_id UUID NOT NULL REFERENCES public.line_channels(id) ON DELETE CASCADE,
    group_id TEXT NOT NULL,
    line_user_id TEXT NOT NULL,
    display_name TEXT, -- 拿不到（對方隱私設定／API 失敗）就留空，後台顯示 user ID 代替
    last_message_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (channel_id, group_id, line_user_id)
);
CREATE INDEX IF NOT EXISTS idx_line_group_members_lookup ON public.line_group_members(channel_id, group_id);

-- 客製訊息發送：後台自訂的可重複使用訊息範本
CREATE TABLE IF NOT EXISTS public.custom_message_templates (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    title TEXT NOT NULL,
    body TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);

-- 訊息變數資料維護：管理員自訂「[變數名稱]」對應到哪個資料來源的哪個欄位，
-- LINE 自定訊息流程的罐頭訊息、客製訊息發送的範本都共用這份對照表來源算合併欄位的值。
-- 「來源」限定訂單/客戶/民宿設定三種（對應 bookings / user_states / settings 三張表），
-- 「欄位」也只能從該來源的白名單選，避免管理員不小心曝光不該顯示的資料庫欄位。
CREATE TABLE IF NOT EXISTS public.message_variables (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    variable_name TEXT NOT NULL UNIQUE,
    source TEXT NOT NULL CHECK (source IN ('booking', 'customer', 'settings')),
    field_key TEXT NOT NULL,
    display_order INTEGER DEFAULT 0,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT now(),
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT now()
);

-- 預設變數：只在「這張表完全空的」時候才寫入，也就是全新專案第一次執行這份腳本時。
--
-- ⚠️ 這裡刻意不用 `INSERT ... ON CONFLICT (variable_name) DO NOTHING`（原本的寫法）。
-- ON CONFLICT 只會跳過「還存在」的資料列；管理員在「訊息變數資料維護」刪掉的變數已經不存在，
-- 不會產生衝突，於是每次重跑整份腳本就會被原封不動地種回來——管理員刪掉的變數一直復活，
-- 而且會重新出現在訊息編輯器下方的快捷插入鈕裡。這份腳本本來就設計成可以重複執行
-- （既有專案升級都是整份重跑），所以這個復活是必然會發生、不是偶發。
--
-- 改成「整張表是空的才種」之後：全新專案照樣拿到完整預設值；既有專案已經自己整理過的清單
-- （含刻意刪除的項目）不會被腳本覆寫。
--
-- 「客戶姓名」跟「姓名」、「入住人數」跟「人數」、「總報價」跟「總金額」是同一個欄位的兩種命名
-- （客製訊息發送 vs 罐頭訊息歷史上取的名字不同），兩個都保留，管理員可以自行刪除不需要的那個。
INSERT INTO public.message_variables (variable_name, source, field_key, display_order)
SELECT v.variable_name, v.source, v.field_key, v.display_order
FROM (VALUES
    ('訂單編號', 'booking', 'order_number', 1),
    ('姓名', 'booking', 'name', 2),
    ('客戶姓名', 'booking', 'name', 3),
    ('入住日期', 'booking', 'checkin_date', 4),
    ('退房日期', 'booking', 'checkout_date', 5),
    ('人數', 'booking', 'headcount', 6),
    ('入住人數', 'booking', 'headcount', 7),
    ('大人小孩', 'booking', 'adults_kids', 8),
    ('是否包棟', 'booking', 'whole_house', 9),
    ('房型', 'booking', 'room_type_label', 10),
    ('訂單狀態', 'booking', 'status', 11),
    ('總金額', 'booking', 'total_amount', 12),
    ('總報價', 'booking', 'total_amount', 13),
    ('訂金', 'booking', 'deposit', 14),
    ('押金', 'booking', 'security_deposit', 15),
    ('尾款', 'booking', 'balance_due', 16),
    ('電話', 'booking', 'phone', 17),
    ('LINE暱稱', 'customer', 'nickname', 18),
    ('LINE User ID', 'customer', 'line_user_id', 19),
    ('禮金內容', 'settings', 'booking_gift_message', 20),
    ('民宿名稱', 'settings', 'business_name', 21),
    ('客服LINE', 'settings', 'customer_service_line', 22)
) AS v(variable_name, source, field_key, display_order)
WHERE NOT EXISTS (SELECT 1 FROM public.message_variables)
ON CONFLICT (variable_name) DO NOTHING;

-- [顧客備註] 是後來才加的欄位，上面那段種子只在 message_variables 完全空的時候才會跑，
-- 既有專案升級時不會補到它，所以這裡單獨補一筆（已經有同名變數就跳過，不覆蓋管理員改過的設定）。
INSERT INTO public.message_variables (variable_name, source, field_key, display_order)
VALUES ('顧客備註', 'booking', 'guest_notes', 23)
ON CONFLICT (variable_name) DO NOTHING;

-- 8.5 動態訂房流程（可新增多組流程，各自有觸發關鍵字與最多 5 個步驟）
-- 每個步驟送出 message_template 給顧客，等顧客回覆後依 fields 定義擷取 1~3 個答案；
-- fields 是 JSON 陣列，每筆 { key, label, quote_field }，quote_field 為
-- 'checkin_date' / 'checkout_date' / 'headcount' / 'whole_house' / null（null＝純收集資訊，不影響算價）。
CREATE TABLE IF NOT EXISTS public.booking_flows (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    trigger_keywords TEXT NOT NULL DEFAULT '',
    is_active BOOLEAN DEFAULT true,
    display_order INTEGER DEFAULT 0,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.booking_flow_steps (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    flow_id UUID NOT NULL REFERENCES public.booking_flows(id) ON DELETE CASCADE,
    step_order INTEGER NOT NULL,
    message_template TEXT NOT NULL DEFAULT '',
    fields JSONB NOT NULL DEFAULT '[]',
    UNIQUE (flow_id, step_order)
);

-- booking_flows 後來加的欄位（新專案 CREATE TABLE 時不含這些，靠這幾行 ALTER 補齊，既有專案升級也適用）
--
-- trigger_rules：每個關鍵字各自決定比對方式，[{ "keyword": "訂房", "match": "exact" }, ...]
--   match = 'exact'  顧客整句話就是這個關鍵字才觸發
--   match = 'contains' 顧客句子裡出現這個關鍵字就觸發
--   舊的 trigger_keywords 欄位保留不刪，前端存檔時會同步寫入，萬一要退回舊版程式仍讀得到。
-- reply_mode：'ai' 用 AI 理解顧客回覆並擷取欄位（預設，等同改版前的行為）；
--   'system' 完全不呼叫 AI，改用純程式解析顧客回覆（省 token，但只認得標準寫法）。
-- quote_message / confirm_message：流程走完、算出金額後的報價確認與付款確認訊息。
--   改版前這兩段放在 settings 表、全站共用一份；現在每個流程各自一份，
--   webhook 讀不到流程自己的內容時會退回 settings 的舊值，所以升級過程不會有空窗。
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS trigger_rules JSONB NOT NULL DEFAULT '[]';
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS reply_mode TEXT NOT NULL DEFAULT 'ai';
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS quote_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS confirm_message TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'booking_flows_reply_mode_check') THEN
    ALTER TABLE public.booking_flows ADD CONSTRAINT booking_flows_reply_mode_check CHECK (reply_mode IN ('ai', 'system'));
  END IF;
END $$;

-- flow_type：走完所有步驟之後要做什麼，三種類型互斥。
--   'quote'（預設，等同改版前的唯一行為）：算價欄位收集齊才進報價引擎，跑報價確認／付款確認；
--     沒收集齊就送 incomplete_message 給顧客並轉真人，不進報價引擎、不建立房間/布巾成本紀錄。
--   'collect'：純問答/收集資訊用，不管有沒有算價欄位，走完最後一步直接送 completion_message 結束，
--     完全不碰 bookings 表——不建立訂單紀錄，因為這類流程本來就不是訂房（例如常見問題、需求登記），
--     硬塞進 bookings 只會在「訂單管理」留下一堆沒有入住日期的空白列。
--   'query'：純查詢既有訂單，只讀不寫。用顧客提供的訂單編號查 bookings，同時比對 line_user_id
--     （只有訂單本人的 LINE 帳號能查到自己的訂單，避免拿到別人的訂單編號就能看到別人的訂房資料）。
--     查到就用查到的那筆訂單資料組 found_message；查不到就回 not_found_message。跟 collect 一樣
--     不建立新的 bookings 紀錄，差別是這個類型會去讀既有資料、回覆內容依查詢結果動態變化。
-- incomplete_message：quote 型專用，算價欄位沒收集齊時的回覆；NULL 用程式內建的預設文字。
-- completion_message：collect 型專用，走完步驟後送給顧客的完成訊息；NULL 用程式內建的預設文字。
-- notify_agent_on_complete：collect 型專用，完成後要不要推播通知 agent_user_ids（每個流程各自決定，
--   不是全站一個開關——像「特殊需求登記」會想馬上知道，「入住須知查詢」通常不用驚動真人）。
-- found_message / not_found_message：query 型專用，查到/查無訂單時的回覆；NULL 用程式內建的預設文字。
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS flow_type TEXT NOT NULL DEFAULT 'quote';
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS incomplete_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS completion_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS notify_agent_on_complete BOOLEAN NOT NULL DEFAULT true;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS found_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS not_found_message TEXT;

-- quote 型流程在「報價之後」會用到的三則訊息，全部 NULL 時各自用程式內建的預設文字。
-- taken_message：顧客回「是」的當下才發現房間已被別人訂走時的回覆。報價階段不鎖房
--   （見 src/lib/bookingStatus.ts 的 OCCUPYING_STATUSES），所以兩個人可能同時拿到同一批房的
--   報價，先回「是」的人拿走，後回的人會收到這則訊息、訂單直接取消。
-- remittance_received_message：顧客回報匯款（末五碼或轉帳成功截圖）且確認內容真的是轉帳資訊後的回覆。
-- remittance_unclear_message：顧客傳了圖，但看不出是轉帳/交易成功、或抓不到金額與末五碼時的回覆。
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS taken_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS remittance_received_message TEXT;
ALTER TABLE public.booking_flows ADD COLUMN IF NOT EXISTS remittance_unclear_message TEXT;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'booking_flows_flow_type_check') THEN
    ALTER TABLE public.booking_flows ADD CONSTRAINT booking_flows_flow_type_check CHECK (flow_type IN ('quote', 'collect', 'query'));
  END IF;
END $$;

-- 既有流程的關鍵字回填：沿用改版前寫死在 line-webhook.ts 的規則——單字關鍵字太容易誤觸，
-- 只在整句完全相同時才算（exact）；兩字以上用包含比對（contains）。這樣升級後行為完全不變。
UPDATE public.booking_flows f
SET trigger_rules = COALESCE(
    (SELECT jsonb_agg(jsonb_build_object(
        'keyword', kw,
        'match', CASE WHEN char_length(kw) = 1 THEN 'exact' ELSE 'contains' END
     ))
     FROM (
        SELECT btrim(k) AS kw
        FROM unnest(string_to_array(replace(f.trigger_keywords, '，', ','), ',')) AS k
     ) parts
     WHERE kw <> ''),
    '[]'::jsonb)
WHERE f.trigger_rules = '[]'::jsonb AND COALESCE(f.trigger_keywords, '') <> '';

-- 報價／付款確認訊息回填：把 settings 裡原本全站共用的那一份複製給每個既有流程當起點。
-- settings 的欄位保留不刪，webhook 仍會在流程沒有自己的內容時拿它當備援。
UPDATE public.booking_flows
SET quote_message = (SELECT booking_quote_message FROM public.settings LIMIT 1)
WHERE quote_message IS NULL;

UPDATE public.booking_flows
SET confirm_message = (SELECT booking_confirm_message FROM public.settings LIMIT 1)
WHERE confirm_message IS NULL;

-- 8.6 訂房紀錄（唯一資料來源；原本另外鏡射一份到 Google「報價」試算表，該功能已移除）
CREATE TABLE IF NOT EXISTS public.bookings (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    line_user_id TEXT NOT NULL,
    flow_id UUID REFERENCES public.booking_flows(id) ON DELETE SET NULL,
    nickname TEXT,
    name TEXT,
    phone TEXT,
    checkin_date DATE,
    checkout_date DATE,
    nights INTEGER,
    headcount INTEGER,
    adults INTEGER,
    kids INTEGER,
    infants INTEGER,
    whole_house BOOLEAN,
    total_amount NUMERIC,
    deposit NUMERIC,
    status TEXT NOT NULL DEFAULT 'inquiring' CHECK (status IN ('inquiring', 'pending_confirmation', 'confirmed', 'cancelled', 'pending_manual_conflict')),
    collected_answers JSONB DEFAULT '{}',
    sheet_row_number INTEGER, -- 【已停用】原本記錄這筆訂單鏡射到 Google「報價」試算表的第幾列，該功能已移除，程式不再讀寫
    reserved_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
    -- order_number / room_type_label / notes 由後面的 ALTER TABLE 補齊，新舊專案都適用
);

-- bookings 後來加的欄位（新專案 CREATE TABLE 時不含這些，靠這幾行 ALTER 補齊，既有專案升級也適用）
-- 建立訂單時產生，供客服人員與顧客溝通時使用的可讀編號。
-- 6 碼大寫英數混和（見 src/lib/orderNumber.ts）；改版前是 YYYYMMDD-XXXX 格式，
-- 舊訂單的編號不會被改動，新舊格式並存。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS order_number TEXT UNIQUE;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS room_type_label TEXT; -- 算完報價時寫入的人類可讀房型摘要（包棟＝「包棟」，個別租房＝房型名稱組合），列表顯示用，不用每次 join booking_room_nights
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS notes TEXT; -- 訂單管理頁的管理員備註，系統不會自動寫入
-- 顧客在 LINE 訂房流程自己填的自由文字欄位（備註、特殊需求……）。
-- 刻意跟上面的 notes 分開：notes 是客服自己打的內部備註，自動流程寫進去會把人工寫的內容蓋掉。
-- 寫入時機：算完報價時，以及資料不齊改走人工報價那條路，見 line-webhook.ts 的 pickGuestNotes()。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS guest_notes TEXT;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS remit_last5 TEXT; -- 匯款末5碼，狀態改成「已預定」時訂單管理頁會要求填寫（僅前端表單驗證，不是資料庫層級限制，避免擋到 LINE 自動流程寫入）
-- 入住密碼／門禁碼，客服手動輸入的明碼（客人到現場要能報這組密碼，所以不能加密存）。
-- 只有狀態為「待入住」時前端才會開放編輯這個欄位（僅前端表單驗證，不是資料庫層級限制）。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS check_in_password TEXT;

-- ========================================================================
-- 第三方平台（Airbnb／Booking.com／Agoda／Trip）iCal 雙向同步。
--
-- 匯出：每個頻道有自己的 export_token，netlify/functions/calendar-feed.ts 依這個 token
--   產生專屬的訂閱網址給該平台貼上，內容排除「來源就是該平台自己」的訂單，避免同步迴圈
--   （平台匯出自己剛匯入的訂單，我們又原樣匯出回去）。
-- 匯入：room_type_id 決定這個頻道的日期要拿去佔用哪個房型（null＝整棟）；import_ics_url 是
--   管理員貼上的、該平台自己提供的匯出網址；scheduled_tasks 的 sync_ota_calendars 排程會定期
--   抓取、解析，寫回 bookings（status='external_synced'，見 bookingStatus.ts）。
--
-- ota_channels 要建在 bookings 拿到 external_channel_id 這個外鍵之前，所以放在這裡。
-- ========================================================================
CREATE TABLE IF NOT EXISTS public.ota_channels (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    platform TEXT NOT NULL CHECK (platform IN ('airbnb', 'booking', 'agoda', 'trip')),
    name TEXT NOT NULL, -- 顯示用名稱，同一平台有多個房源/多筆訂閱時用來區分（例如「Airbnb - 暖木」）
    room_type_id UUID REFERENCES public.room_types(id) ON DELETE SET NULL, -- null＝整棟
    import_ics_url TEXT, -- 該平台自己提供的匯出網址，管理員貼上，null＝這個頻道不匯入
    -- 我方匯出給該平台訂閱用。前端建立時用 crypto.getRandomValues() 產生（跟 settings.calendar_feed_token
    -- 同一套做法，見 SystemSettings.tsx），不用資料庫端的 gen_random_bytes()——那需要另外啟用
    -- pgcrypto 擴充套件，這個專案目前完全不依賴它，沒必要為了這一個欄位多引入一個相依性。
    export_token TEXT NOT NULL UNIQUE,
    is_active BOOLEAN NOT NULL DEFAULT true,
    display_order INTEGER NOT NULL DEFAULT 0,
    last_imported_at TIMESTAMPTZ,
    last_import_status TEXT, -- 'success' | 'failed'，還沒同步過是 NULL
    last_import_summary TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);
-- 這個頻道專屬的「關房字樣」補充清單（逗號分隔，比對時不分大小寫）。
-- 判斷「真訂單 vs 關房」的內建規則在 src/lib/otaEventFilter.ts，平台改措辭時管理員可以在後台
-- 直接補字樣、不用改程式。留空就只套內建規則。
ALTER TABLE public.ota_channels ADD COLUMN IF NOT EXISTS extra_block_keywords TEXT;
CREATE INDEX IF NOT EXISTS idx_ota_channels_active ON public.ota_channels(is_active) WHERE is_active;

-- 隔離中的 OTA 日期區間：撞期查核後判定「這一筆平台資料是錯的」時寫進來。
--
-- 為什麼不能只把那筆訂單刪掉：刪除只動我們這邊，平台的 iCal 還留著那筆事件，下一次同步
-- 在 bookings 裡找不到對應訂單就會判定成新訂單再建一次。刪除快、平台更新慢，永遠追不上。
-- 所以隔離必須是「同步時主動忽略」的規則，而不是訂單上的一個欄位。
--
-- 比對方式是「日期有重疊就忽略」（不是完全相同）：平台殘留期間常常會把同一筆的日期改來改去，
-- 要求完全相同的話每改一次就要再隔離一次。代價是這段期間平台若真的收到新訂單也會被擋掉，
-- 所以每次同步的摘要都會列出被隔離的筆數與日期，不讓它靜悄悄發生。
--
-- 自動解除：同步時若這次抓到的事件沒有任何一筆跟這個區間重疊，代表平台已經跟上了，規則自動失效
-- （released_at 寫入時間）。隔離的壽命＝平台殘留的壽命，不會留下來誤殺未來的真訂單。
CREATE TABLE IF NOT EXISTS public.ota_ignored_ranges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    channel_id UUID REFERENCES public.ota_channels(id) ON DELETE CASCADE,
    -- 頻道被刪掉之後仍然查得到這筆隔離當初是哪個平台來的
    platform TEXT NOT NULL,
    checkin_date DATE NOT NULL,
    checkout_date DATE NOT NULL,
    -- 被隔離的那張訂單編號與原因，純粹給事後追查用，不參與任何判斷
    order_number TEXT,
    reason TEXT,
    created_by TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    -- null＝隔離中；有值＝已解除（自動或人工）
    released_at TIMESTAMPTZ,
    released_by TEXT
);
CREATE INDEX IF NOT EXISTS idx_ota_ignored_active
  ON public.ota_ignored_ranges(channel_id, checkin_date, checkout_date) WHERE released_at IS NULL;

-- booking_source：這筆訂單是怎麼來的。'direct' 涵蓋 LINE 訂房流程與後台手動建單，
-- 其餘四個對應 ota_channels.platform，只有 external_synced 狀態的訂單才會是非 direct。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS booking_source TEXT NOT NULL DEFAULT 'direct'
  CHECK (booking_source IN ('direct', 'airbnb', 'booking', 'agoda', 'trip'));
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS external_channel_id UUID REFERENCES public.ota_channels(id) ON DELETE SET NULL;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS external_uid TEXT; -- 來源平台 iCal 裡的 VEVENT UID，供比對是否為同一筆、是否已從來源移除
-- 平台端的訂單確認碼（Airbnb 的 HMYSQ5EZ8R 這種，藏在 DESCRIPTION 的訂房連結裡）。
-- 跟 external_uid 是兩個不同的東西：UID 一定存在、格式穩定，所以拿它當去重鍵；確認碼可能撈不到，
-- 只用來顯示與人工對帳（Google 行事曆標題、客服到平台後台查訂單）。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS external_confirmation_code TEXT;
-- 來源事件原文（該筆 VEVENT 的完整內容），規格要求保留原始資料供日後查核與重新同步；
-- 平台改格式導致判讀出錯時，有原文才查得出當初實際收到什麼。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS external_raw_payload TEXT;
-- 第三方訂單跟其他訂單撞期時的旗標。刻意不改 status——status 表達的是訂單生命週期，
-- 而「撞期待查核」是額外的註記，混在一起會分不出「外部匯入的撞期」跟「LINE 訂房流程的撞期」。
-- 依規格：只標記第三方那一筆，本地訂單不動。處理完由人工在「訂單管理」清除。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS ota_conflict_with UUID REFERENCES public.bookings(id) ON DELETE SET NULL;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS ota_conflict_detected_at TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS idx_bookings_ota_conflict ON public.bookings(ota_conflict_detected_at) WHERE ota_conflict_detected_at IS NOT NULL;
-- 同一個頻道底下 external_uid 不能重複，但允許多個頻道各自用到相同的 UID 字串（不同平台的 UID 互不相關），
-- 也允許 external_channel_id 是 null（一般訂單，這個限制不適用）。
CREATE UNIQUE INDEX IF NOT EXISTS idx_bookings_external_uid ON public.bookings(external_channel_id, external_uid) WHERE external_channel_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS idx_bookings_external_channel ON public.bookings(external_channel_id) WHERE external_channel_id IS NOT NULL;

-- Google 行事曆同步（sync_calendars 排程）用來記錄「這筆訂單目前對應到 Google 行事曆的哪一個事件」，
-- 才能在訂單異動時用 PATCH 更新既有事件、而不是每次都重新建立一筆。google_synced_at 是「上次成功
-- 同步當下」的時間戳，排程只挑 updated_at 比它新（或還沒同步過）的訂單處理，避免每次排程執行都要
-- 把所有訂單重新 push 一次、白白浪費 Google API 額度。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS google_event_id TEXT;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS google_synced_at TIMESTAMPTZ;
-- 這趟住宿的布巾換洗次數。預設 1＝整趟只在退房後洗一次（最常見）；客人中途想再洗就填 2。
-- 放在訂單而不是房間設定，因為這是每趟住宿的實際狀況，事先決定不了。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS linen_change_count INTEGER NOT NULL DEFAULT 1;

-- 金額結構（四個欄位的關係，改動任何一個都要維持這個等式）：
--   room_amount      房價，報價引擎算出來的住宿費用
--   security_deposit 押金，每筆固定（settings.security_deposit_amount），可退款、不算房價
--   total_amount     訂單總額 ＝ room_amount + security_deposit
--   deposit          本次需匯訂金 ＝ room_amount × settings.deposit_percent%（以房價為基數，不含押金）
--   尾款             ＝ total_amount − deposit（沿用既有的 balance_due 算法）
--
-- 改版前 total_amount 存的是「房價」、deposit 要人工到 Google 試算表填。
-- 既有資料回填：把原本的 total_amount 當成房價，押金補 0（不是 3000——過去這些訂單
-- 實際上沒收押金，硬填會讓歷史金額對不上帳），total_amount 維持原值不動。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS room_amount NUMERIC;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS security_deposit NUMERIC NOT NULL DEFAULT 0;

-- 這筆訂單的匯款截止時間（真實時間戳，不是給人看的字串）。訂房確認當下寫入
-- （見 line-webhook.ts 的 computePaymentDeadlineDate()），供「排程管理」的自動取消逾期
-- 未匯款訂單使用。改版前這個期限只算出來塞進訊息文字就丟掉、沒有存下來，所以沒辦法回填舊訂單。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS payment_deadline_at TIMESTAMPTZ;

-- 候補自動回報：訂單因為排不出房/檔期衝突被系統擋下（status='pending_manual_conflict'）時，
-- 順便記下「卡住它的是哪一筆訂單」——排程管理的候補排程（process_waitlist）會定期檢查這筆
-- 被監看的訂單有沒有「有結果」了（變成已預定，或取消/待退款/已退款），一旦有結果就自動重新
-- 試算一次報價並主動推播給客人，不用客人自己再問一次。只是「監看對象」，不要求精準對應到
-- 哪個房型卡到——監看對象一有動靜就重新試算，真正可不可以訂還是看當下即時房況，抓錯監看對象
-- 頂多晚一點才重新檢查，不影響正確性。重新試算過（不管成功或放棄）就會清空，不會一直重試。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS waitlist_blocked_by UUID REFERENCES public.bookings(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_bookings_waitlist_blocked_by ON public.bookings(waitlist_blocked_by) WHERE waitlist_blocked_by IS NOT NULL;

-- 顧客在報價之後、還沒走完訂房流程之前，又丟了一組新的日期/人數要重新報價時，系統會另外開一筆
-- 新訂單，並在這裡記下它取代的是哪一筆舊訂單。兩個用途：
--   1. 重新報價時要把舊那筆排除在「這幾天哪些房被佔用」之外，否則客人會被自己上一筆訂單擋住，
--      新報價永遠算不出來。
--   2. 新訂單被顧客確認（回「是」）的當下，把舊那筆一併取消——舊訂單如果還停在「待預定」則是
--      在重新報價的當下就直接取消（那個狀態沒鎖房，留著沒有意義）。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS supersedes_booking_id UUID REFERENCES public.bookings(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS idx_bookings_supersedes ON public.bookings(supersedes_booking_id) WHERE supersedes_booking_id IS NOT NULL;

UPDATE public.bookings SET room_amount = total_amount WHERE room_amount IS NULL AND total_amount IS NOT NULL;

-- 訂單狀態改版（10 種狀態，取代原本 5 種）：
-- 待報價 inquiring／已報價 quoted／待預定 awaiting_deposit／已預定 reserved／待收尾款 awaiting_balance／
-- 已確認 confirmed／待退款 awaiting_refund／已退款 refunded／已取消 cancelled（沒收過款、不需退款的取消）／
-- 待人工確認 pending_manual_conflict（系統偵測到檔期衝突，非管理員手動可選狀態，LINE 自動流程專用）。
-- 既有資料先轉換再套用新限制，避免既有訂單違反新的 CHECK：
-- 舊 pending_confirmation（報價已送出，等客戶回覆）→ 新 quoted（意思相同）
-- 舊 confirmed（客戶已回「是」，鎖房並發送匯款資訊，不代表真的收到款項）→ 新 reserved
--   （沿用「已收到訂金」的既有語意——這批舊資料是回填歷史訂單時，依「訂金付款日有無填寫」判斷已收訂金才標記
--   confirmed，所以轉成 reserved 最接近事實；LINE 自動流程之後改成同一個時間點寫入 awaiting_deposit，
--   等後台人工核對實際匯款後再手動改成 reserved，兩者定義才會一致）。
-- 順序很重要：先把舊的 CHECK 限制拿掉，UPDATE 才能把資料改成新的狀態代碼（新代碼在舊限制下是
-- 不合法的值，UPDATE 若在拿掉舊限制之前執行會直接違反舊 CHECK 失敗），最後才套用新的限制。
DO $$
DECLARE
  con_name text;
BEGIN
  SELECT conname INTO con_name
  FROM pg_constraint
  WHERE conrelid = 'public.bookings'::regclass AND contype = 'c' AND pg_get_constraintdef(oid) LIKE '%status%';
  IF con_name IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.bookings DROP CONSTRAINT %I', con_name);
  END IF;
END $$;

UPDATE public.bookings SET status = 'quoted' WHERE status = 'pending_confirmation';
UPDATE public.bookings SET status = 'reserved' WHERE status = 'confirmed';

-- 訂單狀態第二次改版（2026-08）：9 步驟主流程＋3 步驟例外分支，取代原本 10 種狀態。
-- 新增 awaiting_confirmation（待確認）／checked_in（入住中）／deposit_processing（押金處理）／
-- completed（已處理），細分「已收尾款」到「真正結案」之間的過程。
-- 舊 quoted（已報價）→ 併入 inquiring（待報價，本來就涵蓋「還沒報價」跟「已報價、等客人決定」兩種情況）
-- 舊 confirmed（已確認：已收尾款、等入住日到）→ 改名 awaiting_checkin（語意完全相同，只是原本的
-- 「已確認」在新流程裡不再適合當終點，改成入住前的等待狀態，入住當天/退房當天由排程自動推進到
-- checked_in／deposit_processing）。
UPDATE public.bookings SET status = 'inquiring' WHERE status = 'quoted';
UPDATE public.bookings SET status = 'awaiting_checkin' WHERE status = 'confirmed';

-- external_synced：第三方平台（Airbnb／Booking.com／Agoda／Trip）iCal 同步匯入用的系統專用狀態，
-- 見 bookingStatus.ts 的 SYSTEM_ONLY_STATUSES 說明。
ALTER TABLE public.bookings ADD CONSTRAINT bookings_status_check CHECK (status IN (
  'inquiring', 'awaiting_deposit', 'awaiting_confirmation', 'reserved', 'awaiting_balance',
  'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed',
  'cancelled', 'awaiting_refund', 'refunded', 'pending_manual_conflict', 'external_synced'
));
DROP INDEX IF EXISTS idx_bookings_confirmed_dates; -- 舊索引，條件只認舊的 'confirmed' 狀態，被下面新的取代
DROP INDEX IF EXISTS idx_bookings_occupying_dates; -- 舊索引條件只認第一版的狀態集合，CREATE IF NOT EXISTS 不會更新既有索引的 WHERE 條件，要砍掉重建

CREATE INDEX IF NOT EXISTS idx_bookings_user ON public.bookings(line_user_id, created_at DESC);
-- 「佔用中」的狀態（房間已鎖定、還沒到取消/退款的訂單），供檔期衝突檢查跟房況行事曆使用
CREATE INDEX IF NOT EXISTS idx_bookings_occupying_dates ON public.bookings(checkin_date, checkout_date)
  WHERE status IN (
    'awaiting_deposit', 'awaiting_confirmation', 'reserved', 'awaiting_balance',
    'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed',
    'pending_manual_conflict', 'external_synced'
  );
CREATE INDEX IF NOT EXISTS idx_bookings_order_number ON public.bookings(order_number);
-- 排程管理新增的三個自動狀態轉換都是「狀態=X 且日期到了」的查詢，各自建一個部分索引。
CREATE INDEX IF NOT EXISTS idx_bookings_reserved_checkin ON public.bookings(checkin_date) WHERE status = 'reserved';
CREATE INDEX IF NOT EXISTS idx_bookings_awaiting_checkin_date ON public.bookings(checkin_date) WHERE status = 'awaiting_checkin';
CREATE INDEX IF NOT EXISTS idx_bookings_checked_in_checkout ON public.bookings(checkout_date) WHERE status = 'checked_in';
-- 排程管理的通知排程（尾款提醒／待預定匯款通知／押金處理通知／洗滌排程）各自的查詢條件。
CREATE INDEX IF NOT EXISTS idx_bookings_awaiting_balance_checkin ON public.bookings(checkin_date) WHERE status = 'awaiting_balance';
CREATE INDEX IF NOT EXISTS idx_bookings_awaiting_deposit_created ON public.bookings(created_at) WHERE status = 'awaiting_deposit';
CREATE INDEX IF NOT EXISTS idx_bookings_deposit_processing_checkout ON public.bookings(checkout_date) WHERE status = 'deposit_processing';

-- 8.7 個別房型每晚實際使用紀錄（顧客確認訂房當下才寫入），供「不同顧客訂到同一天/同房型」衝突檢查用。
CREATE TABLE IF NOT EXISTS public.booking_room_nights (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
    night_date DATE NOT NULL,
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE
);
CREATE INDEX IF NOT EXISTS idx_booking_room_nights_lookup ON public.booking_room_nights(night_date, room_type_id);

-- ========================================================================
-- 8.8 布巾備品洗滌成本
--
-- 跟 consumables（耗材）分開：耗材是用掉就沒了、要補貨；布巾是重複使用、每次送洗算一次錢，
-- 成本來自洗滌廠的每件單價，不需要庫存數量。
--
-- 成本怎麼算：
--   某張訂單的用量 = Σ（這張訂單開的每一間房 × 該房間的預設組合數量）× 這張訂單的換洗次數
--
--   換洗次數存在訂單上（bookings.linen_change_count），不是房間的固定屬性：
--   同樣住 3 晚，有的客人整趟只在退房後洗一次，有的中途想再洗一次，這是每趟住宿的實際
--   狀況，沒辦法在房間設定裡事先決定。
--
--   「包棟」不特別處理——它只是使用權的名稱，實際成本一律看 booking_rooms 開了幾間房。
-- ========================================================================

-- 布巾品項與洗滌單價（初始資料為艾利租時代概念有限公司的報價單）
CREATE TABLE IF NOT EXISTS public.linen_items (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    category TEXT NOT NULL,           -- 品項，例如：床包、被套、枕套
    spec TEXT NOT NULL DEFAULT '',    -- 品名-規格，例如：平紋貢緞床包-5x6.2 尺-高 28cm 紅線
    unit_price NUMERIC,               -- 每件洗滌單價；NULL＝另行報價（例如「其他布品」）
    is_active BOOLEAN NOT NULL DEFAULT true,
    display_order INTEGER NOT NULL DEFAULT 0,
    notes TEXT NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (category, spec)
);

-- 每個房間的預設布巾組合：一間房整理一次要用哪些布巾、各幾件
CREATE TABLE IF NOT EXISTS public.room_type_linen_defaults (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    linen_item_id UUID NOT NULL REFERENCES public.linen_items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL DEFAULT 1,
    UNIQUE (room_type_id, linen_item_id)
);

-- 換洗次數原本設計在這張表（幾晚換一次），後來改放到訂單上——同樣住 3 晚，有人只在
-- 退房後洗一次、有人中途想再洗一次，這是每趟住宿的狀況，不是房間的固定屬性。
-- 已經建過舊版欄位的資料庫用這行移除，沒建過的不受影響。
ALTER TABLE public.room_type_linen_defaults DROP COLUMN IF EXISTS change_every_nights;

-- 這張訂單實際開了哪幾間房。
-- 既有的 booking_room_nights 不能拿來當唯一來源：它只有 LINE 流程的「個別租房」會寫入，
-- 包棟不寫，訂單管理手動建立的訂單也不寫。這張表由訂單管理頁維護，涵蓋所有來源的訂單。
CREATE TABLE IF NOT EXISTS public.booking_rooms (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
    room_type_id UUID NOT NULL REFERENCES public.room_types(id) ON DELETE CASCADE,
    UNIQUE (booking_id, room_type_id)
);
CREATE INDEX IF NOT EXISTS idx_booking_rooms_booking ON public.booking_rooms(booking_id);

-- 這張訂單的布巾用量與成本。
-- unit_price 是「當下的單價快照」，不是即時 join linen_items——洗滌廠調價之後，
-- 歷史訂單的成本必須維持原樣，否則過去的月報表會憑空變動。
CREATE TABLE IF NOT EXISTS public.booking_linen_usage (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
    linen_item_id UUID NOT NULL REFERENCES public.linen_items(id) ON DELETE CASCADE,
    quantity INTEGER NOT NULL DEFAULT 0,
    unit_price NUMERIC NOT NULL DEFAULT 0,
    is_manual BOOLEAN NOT NULL DEFAULT false, -- true＝管理員手動改過，重算預設組合時不覆蓋
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (booking_id, linen_item_id)
);
CREATE INDEX IF NOT EXISTS idx_booking_linen_usage_booking ON public.booking_linen_usage(booking_id);

-- 訂單處理（人工關卡工作台）：每筆訂單在每個關卡「誰在何時按了確認、發了哪個範本通知客人」。
-- 沒有這張表，重新整理後就不知道這一關確認過沒、「訊息發送」鈕該不該出現，也查不到誰通知過客人。
-- stage：awaiting_confirmation／awaiting_balance／deposit_processing／awaiting_refund／checkin（待入住與入住中共用）。
CREATE TABLE IF NOT EXISTS public.booking_stage_actions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
    stage TEXT NOT NULL,
    confirmed_at TIMESTAMPTZ,
    confirmed_by TEXT,
    notified_at TIMESTAMPTZ,
    notified_by TEXT,
    template_title TEXT,          -- 發送當下用的範本名稱（範本之後改名或刪除，紀錄仍看得懂）
    message TEXT,                 -- 實際發出去的文字（變數已代入）
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (booking_id, stage)
);
CREATE INDEX IF NOT EXISTS idx_booking_stage_actions_confirmed ON public.booking_stage_actions(confirmed_at DESC);

-- 會計登錄的實際金流：訂單原本的金額欄位是「應收應退」，這幾個是「實際收到／退出去多少」，對帳看這裡。
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS balance_remit_last5 TEXT;   -- 尾款匯款末五碼（預設帶訂金那組，不同再改）
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS refund_amount NUMERIC;      -- 實退金額（押金退還或取消退款）
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS refund_note TEXT;           -- 沒退滿的原因（選填）
-- 房務退房檢查的回報，供會計決定押金退多少
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS damage_found BOOLEAN;       -- NULL＝還沒檢查
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS damage_deduction NUMERIC;   -- 建議扣款
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS damage_note TEXT;

-- 追加款：訂單成立後人工另外加收的項目（烤肉用具租借、延遲退房、代訂餐點…）。
-- 床位與人數異動不走這裡——那是照固定公式重新報價。追加款一律由後台人員手動輸入，
-- LINE 機器人（line-webhook）沒有任何寫入這張表的程式碼，也不會從對話內容自動帶入。
--
-- 編號＝訂單編號＋"-"＋字母（K7M2QX-A）。資料庫只存字母，完整編號由畫面組出來。字母 A~Z 依序配發、
-- 作廢的不回收：已經跟客人說過「B 是烤肉費」，B 就不能再變成別的東西。一筆訂單最多 26 項。
-- 寫入只走 booking-process function（service role）：權限（新增要訂單編輯或款項核對、勾已付只限款項核對）、
-- 字母配發、「已付的不能改」這些規則都在那裡檢查，前端 RLS 只開讀取。
CREATE TABLE IF NOT EXISTS public.booking_extra_charges (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    booking_id UUID NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
    seq CHAR(1) NOT NULL CHECK (seq BETWEEN 'A' AND 'Z'),
    title TEXT NOT NULL CHECK (length(btrim(title)) > 0),   -- 客人會看到
    amount NUMERIC NOT NULL CHECK (amount > 0),
    internal_note TEXT,                                     -- 只有後台看得到
    is_paid BOOLEAN NOT NULL DEFAULT false,
    paid_at TIMESTAMPTZ,
    paid_by TEXT,
    voided_at TIMESTAMPTZ,
    voided_by TEXT,
    created_by TEXT,
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    UNIQUE (booking_id, seq)
);
CREATE INDEX IF NOT EXISTS idx_booking_extra_charges_booking ON public.booking_extra_charges(booking_id);

-- 追加款彙總存回訂單本身：尾款、訊息變數、訂單列表的標記、會計的關卡都是讀訂單那一列，
-- 不用每個地方各自再去查一次明細（尾款以前就是在 5 個地方各算各的，再多一張表只會更容易算不一致）。
--   extra_unpaid_total  未付、未作廢的合計（會併進尾款）
--   extra_paid_total    已付、未作廢的合計（取消退款時要一起退）
--   extra_unpaid_detail 未付明細文字，給 [追加款明細] 變數直接用
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS extra_unpaid_total NUMERIC NOT NULL DEFAULT 0;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS extra_paid_total NUMERIC NOT NULL DEFAULT 0;
ALTER TABLE public.bookings ADD COLUMN IF NOT EXISTS extra_unpaid_detail TEXT NOT NULL DEFAULT '';
CREATE INDEX IF NOT EXISTS idx_bookings_extra_unpaid ON public.bookings(extra_unpaid_total) WHERE extra_unpaid_total > 0;

CREATE OR REPLACE FUNCTION public.refresh_booking_extra_totals() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_booking UUID := COALESCE(NEW.booking_id, OLD.booking_id);
BEGIN
  UPDATE public.bookings b SET
    extra_unpaid_total = COALESCE(t.unpaid, 0),
    extra_paid_total = COALESCE(t.paid, 0),
    extra_unpaid_detail = COALESCE(t.detail, '')
  FROM (
    SELECT
      SUM(amount) FILTER (WHERE NOT is_paid) AS unpaid,
      SUM(amount) FILTER (WHERE is_paid) AS paid,
      string_agg(
        CASE WHEN NOT is_paid THEN
          COALESCE(bk.order_number || '-', '') || c.seq || ' ' || c.title || ' NT$' || to_char(c.amount, 'FM999,999,999,990')
        END, E'\n' ORDER BY c.seq) AS detail
    FROM public.booking_extra_charges c
    JOIN public.bookings bk ON bk.id = c.booking_id
    WHERE c.booking_id = v_booking AND c.voided_at IS NULL
  ) t
  WHERE b.id = v_booking;
  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_booking_extra_totals ON public.booking_extra_charges;
CREATE TRIGGER trg_booking_extra_totals
  AFTER INSERT OR UPDATE OR DELETE ON public.booking_extra_charges
  FOR EACH ROW EXECUTE FUNCTION public.refresh_booking_extra_totals();

-- 原本「待入住／入住中」是一關（checkin），2026-09 拆成 洗滌清單(linen) 與 入住密碼(checkin_password) 兩關。
UPDATE public.booking_stage_actions SET stage = 'checkin_password' WHERE stage = 'checkin';

-- 版本升級時，把「這一版才新增的權限」補給對應的範本角色。
-- 為什麼需要：上面的 seed 只在角色權限是空的時候才套範本（避免蓋掉管理員自己調過的設定），
-- 所以既有安裝升級後，房務人員／會計會少掉這一版新增的權限，功能直接不能用。
-- 新 code 在升級前不可能被「刻意移除」，所以補上是安全的；但只補一次（template_grant_version），
-- 之後管理員把它拿掉就不會再被塞回來。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS template_grant_version INTEGER NOT NULL DEFAULT 0;

DO $template_grant$
DECLARE
  v INTEGER;
BEGIN
  SELECT COALESCE(MAX(template_grant_version), 0) INTO v FROM public.settings;
  IF v < 1 THEN
    INSERT INTO public.role_permissions (role_id, permission_id)
    SELECT r.id, p.id
    FROM (VALUES
      -- 2026-09：訂單處理拆出房務／會計的關卡
      ('housekeeping', 'booking.linen.manage'),
      ('housekeeping', 'booking.checkin_password.manage'),
      ('housekeeping', 'booking.room_check'),
      ('housekeeping', 'booking.notify'),
      ('staff',        'booking.linen.manage'),
      ('staff',        'booking.checkin_password.manage'),
      ('staff',        'booking.room_check'),
      ('staff',        'booking.notify'),
      ('accounting',   'booking.notify'),
      ('sys_admin',    'booking.linen.manage'),
      ('sys_admin',    'booking.checkin_password.manage'),
      ('sys_admin',    'booking.room_check'),
      ('sys_admin',    'booking.notify')
    ) AS t(role_code, perm_code)
    JOIN public.roles r ON r.code = t.role_code
    JOIN public.permissions p ON p.code = t.perm_code AND p.is_active
    ON CONFLICT DO NOTHING;
    UPDATE public.settings SET template_grant_version = 1 WHERE id IS NOT NULL;
  END IF;
END
$template_grant$;

-- 各關卡預設通知範本：{ "awaiting_confirmation": "<custom_message_templates.id>", ... }。
-- 沒設定的關卡由前端依範本標題（下面 seed 的五個）找預設。
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS stage_templates JSONB NOT NULL DEFAULT '{}';

-- 訂單處理各關卡的預設通知範本草稿：同名範本不存在才建（管理員改過文案不會被蓋掉）。
INSERT INTO public.custom_message_templates (title, body)
SELECT t.title, t.body FROM (VALUES
  ('訂房成功通知', E'[姓名] 您好，已收到您的訂金，訂房成功！\n訂單編號：[訂單編號]\n入住：[入住日期]　退房：[退房日期]\n人數：[入住人數]\n尾款請於入住前 3 天內匯款，匯款後再回覆我們末五碼即可。期待您的到來！'),
  ('已繳清尾款', E'[姓名] 您好，已確認收到尾款，款項已繳清。\n訂單編號：[訂單編號]\n入住：[入住日期]　退房：[退房日期]\n入住當天會再傳送入住資訊給您，謝謝！'),
  ('押金退款', E'[姓名] 您好，感謝您的入住！\n訂單編號：[訂單編號] 的押金 NT$[押金] 已辦理退還，請留意入帳。\n歡迎下次再來！'),
  ('取消退款', E'[姓名] 您好，訂單 [訂單編號] 已取消，退款已辦理，請留意入帳。\n期待未來有機會再為您服務。'),
  ('入住密碼發送', E'[姓名] 您好，今天入住的資訊如下：\n訂單編號：[訂單編號]\n入住：[入住日期]　退房：[退房日期]\n大門密碼：[入住密碼]\n有任何問題隨時聯繫我們，祝您住宿愉快！')
) AS t(title, body)
WHERE NOT EXISTS (SELECT 1 FROM public.custom_message_templates c WHERE c.title = t.title);

-- 訂單處理頁要即時看到別人改的狀態：把 bookings 加進 Supabase Realtime 的 publication（沒有 Realtime 的環境略過）。
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_publication_tables WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = 'bookings') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.bookings;
  END IF;
EXCEPTION WHEN undefined_object THEN NULL;
END $$;

-- 同 message_variables：只在整張表空的時候種預設值。
-- 用 ON CONFLICT 的話，管理員在「備品管理」刪掉的品項會在每次重跑腳本時復活。
INSERT INTO public.linen_items (category, spec, unit_price, display_order)
SELECT v.category, v.spec, v.unit_price, v.display_order
FROM (VALUES
    ('床包', '平紋貢緞床包-3.5x6.2 尺-高 28cm 紫線', 45, 1),
    ('床包', '平紋貢緞床包-5x6.2 尺-高 28cm 紅線', 45, 2),
    ('床包', '平紋貢緞床包-6x6.2 尺-高 28cm 藍線', 45, 3),
    ('床包', '平紋貢緞床包-6x7 尺-高 28cm 綠線', 45, 4),
    ('被套', '平紋貢緞被套-150*(210+10)cm', 50, 5),
    ('被套', 'CVC3cm 條紋被套-180x(210+10)cm', 50, 6),
    ('被套', 'CVC0.6cm 條紋被套-210x(210+10)cm-紅線', 50, 7),
    ('被套', 'CVC1cm 條紋被套-240x(210+10)cm', 50, 8),
    ('枕套', '平紋貢緞枕套-50x7-cm-信封式-250TC', 8, 9),
    ('大浴巾', '白色平織浴巾 16 兩-70*140 公分', 16, 10),
    ('大浴巾', '白色平織浴巾 14 兩-70*140 公分', 16, 11),
    ('中毛巾', '白色平織毛巾 4 兩-35*78 公分', 8, 12),
    ('足布', '白色平織腳墊 10 兩-78*52 公分', 12, 13),
    ('床單', '', 40, 14),
    ('保潔墊', '', 60, 15),
    ('枕頭', '', 70, 16),
    ('羽絨(毛)被', '', 150, 17),
    ('其他布品', '', NULL, 18)
) AS v(category, spec, unit_price, display_order)
WHERE NOT EXISTS (SELECT 1 FROM public.linen_items)
ON CONFLICT (category, spec) DO NOTHING;

-- 既有訂單的房間紀錄回填：LINE 個別租房的訂單有 booking_room_nights，可以直接推出開了哪幾間房。
-- 包棟與手動建立的訂單沒有任何房間資料，只能由管理員在訂單管理頁補選，這裡不亂猜。
INSERT INTO public.booking_rooms (booking_id, room_type_id)
SELECT DISTINCT booking_id, room_type_id FROM public.booking_room_nights
ON CONFLICT (booking_id, room_type_id) DO NOTHING;

-- ========================================================================
-- 8.9 排程管理
--
-- Netlify 排程函式的執行間隔是部署時寫死在 netlify.toml、後台無法動態改，所以做法是：
-- netlify/functions/scheduled-tasks-run.ts 每 15 分鐘固定跑一次（見 netlify.toml），
-- 檢查 next_run_at 到期的排程、依 task_type 執行對應邏輯，執行完再算出下一次時間。
-- 執行時間的計算邏輯見 src/lib/scheduleRecurrence.ts，後台編輯畫面跟 ticker 共用同一份，
-- 才不會兩邊算出不同答案。
--
-- task_type 目前只有 'cancel_unpaid_bookings'（取消逾期未匯款的訂單），
-- 之後新增排程類型（例如定時寄信、到期通知、LINE 分眾發送）都是多一個 task_type，
-- 不需要改這張表的結構——各類型專屬的參數放在 config JSONB 裡。
-- ========================================================================
CREATE TABLE IF NOT EXISTS public.scheduled_tasks (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    name TEXT NOT NULL,
    task_type TEXT NOT NULL,
    config JSONB NOT NULL DEFAULT '{}',
    recurrence TEXT NOT NULL DEFAULT 'daily' CHECK (recurrence IN ('once', 'daily', 'weekly', 'monthly')),
    run_at_time TEXT NOT NULL DEFAULT '09:00', -- 'HH:MM'，24 小時制，台灣時間
    run_at_date DATE,     -- recurrence='once' 專用
    weekday INTEGER,      -- recurrence='weekly' 專用，0=週日...6=週六
    day_of_month INTEGER, -- recurrence='monthly' 專用，1-31；當月天數不足時自動用該月最後一天
    is_active BOOLEAN NOT NULL DEFAULT true,
    next_run_at TIMESTAMPTZ, -- ticker 查詢到期排程用這個欄位；單次排程執行後 is_active 會自動關閉
    last_run_at TIMESTAMPTZ,
    last_run_status TEXT, -- 'success' | 'failed'，還沒執行過是 NULL
    last_run_summary TEXT, -- 執行結果摘要，例如「取消了 3 筆逾期未匯款訂單」
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_scheduled_tasks_due ON public.scheduled_tasks(next_run_at) WHERE is_active = true;

-- recurrence 的合法值後來多了 'hourly'（每小時）跟 'every_n_minutes'（每 N 分鐘，google 行事曆同步用），
-- 但建表當下的 CHECK 只認得最早的四種——用跟 bookings.status 同一套「動態找舊 CHECK 名稱再砍掉重建」
-- 手法補上，這樣不管資料庫是哪個版本開始建的，重跑這份 schema 都能補齊到最新的合法值清單。
DO $$
DECLARE
  con_name text;
BEGIN
  SELECT conname INTO con_name
  FROM pg_constraint
  WHERE conrelid = 'public.scheduled_tasks'::regclass AND contype = 'c' AND pg_get_constraintdef(oid) LIKE '%recurrence%';
  IF con_name IS NOT NULL THEN
    EXECUTE format('ALTER TABLE public.scheduled_tasks DROP CONSTRAINT %I', con_name);
  END IF;
END $$;
ALTER TABLE public.scheduled_tasks ADD CONSTRAINT scheduled_tasks_recurrence_check
  CHECK (recurrence IN ('once', 'every_n_minutes', 'hourly', 'daily', 'weekly', 'monthly'));

ALTER TABLE public.scheduled_tasks ADD COLUMN IF NOT EXISTS interval_minutes INTEGER; -- recurrence='every_n_minutes' 專用

-- ========================================================================
-- 8.9 操作紀錄（異動軌跡）
--
-- 「後台選單 → 操作紀錄」查詢用：誰在什麼時候、在哪個功能、把什麼資料從什麼改成什麼。
-- 跟 handover_logs（顧客求助真人的紀錄）、conversations（LINE 對話）是不同的東西，
-- 那兩張表記的是「跟顧客的互動」，這張記的是「系統裡的資料被改了什麼」。
--
-- before/after 只存「真的有變動的欄位」，不存整列快照——整列存下來的話，畫面上要比對
-- 出哪裡不一樣得自己逐欄掃，而且一張訂單有 30 幾個欄位，每次改一個字都留兩份完整副本，
-- 這張表會長得比 bookings 還快。欄位名稱在寫入時就換成中文（見 src/lib/operationLog.ts），
-- 查詢畫面才不用再維護一份英文欄位→中文的對照表。
-- ========================================================================
CREATE TABLE IF NOT EXISTS public.operation_logs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    feature TEXT NOT NULL,        -- 功能名稱（中文），例如「訂單管理」「計價公式設定」
    action TEXT NOT NULL,         -- 動作（中文），例如「新增」「修改」「刪除」「狀態變更」
    target TEXT,                  -- 這次異動的對象，例如訂單編號、房型名稱；沒有明確對象時是 NULL
    actor_type TEXT NOT NULL DEFAULT 'user' CHECK (actor_type IN ('user', 'system')),
    actor_name TEXT NOT NULL,     -- 使用者的登入帳號（email）；系統自動異動時是 'system'
    before JSONB,                 -- 異動前：{ 中文欄位名: 值 }，新增時是 NULL
    after JSONB,                  -- 異動後：{ 中文欄位名: 值 }，刪除時是 NULL
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- 系統錯誤也記在同一張表，用 level 區分。刻意不另開一張 error_logs：查問題時最需要的是
-- 「這張訂單 14:03 存檔失敗、14:05 才存成功」這種混在同一條時間軸上的前後文，分兩張表就得
-- 自己在兩個畫面之間對時間。查詢頁用「類型」篩選就能只看其中一種。
ALTER TABLE public.operation_logs ADD COLUMN IF NOT EXISTS level TEXT NOT NULL DEFAULT 'info';
ALTER TABLE public.operation_logs ADD COLUMN IF NOT EXISTS status_code INTEGER; -- HTTP 狀態碼（4XX/5XX）；不是 HTTP 來源的錯誤是 NULL
ALTER TABLE public.operation_logs ADD COLUMN IF NOT EXISTS error_message TEXT;  -- 錯誤訊息原文（含堆疊摘要）
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.operation_logs'::regclass AND conname = 'operation_logs_level_check'
  ) THEN
    ALTER TABLE public.operation_logs ADD CONSTRAINT operation_logs_level_check CHECK (level IN ('info', 'error'));
  END IF;
END $$;
CREATE INDEX IF NOT EXISTS idx_operation_logs_level ON public.operation_logs(level, created_at DESC);
-- 查詢畫面預設就是「最新的排前面」，再依功能/異動者篩選，這三個索引對應那三種用法。
CREATE INDEX IF NOT EXISTS idx_operation_logs_created ON public.operation_logs(created_at DESC);
CREATE INDEX IF NOT EXISTS idx_operation_logs_feature ON public.operation_logs(feature);
CREATE INDEX IF NOT EXISTS idx_operation_logs_actor ON public.operation_logs(actor_name);

-- ========================================================================
-- 9. 帳號權限、邀請制註冊與強制 2FA
--
-- 【安全定位】零公開註冊、強制 Google 身分核對、每次登入強制通過 TOTP 雙因素驗證。
--
-- 【狀態機】admin_profiles.status
--   invited      已建立邀請，對方尚未完成 Google 驗證
--   pending_mfa  已通過 Google 驗證且 email 與邀請吻合，但尚未綁定 TOTP
--   active       已綁定並驗證 TOTP，具備完整存取權
--   suspended    停權
--
-- 【角色】admin_profiles.role：admin 全部／staff 日常營運／viewer 唯讀
--
-- 【主帳號】settings.primary_admin_id 指到的那位管理員（RLS 用 is_owner() 判斷）。
-- 權限階層是 owner > admin > staff > viewer，但 owner 刻意不做成 role 的第四個值：
-- 「有且只有一個主帳號」靠單一指標欄位由結構保證，做成 role 值的話兩個人同時是
-- owner 只是一次誤操作的距離；而且 role 會出現在邀請帳號的下拉選單裡。
--
-- 【刪除權限分三層】營運表的 DELETE 跟 INSERT/UPDATE 分開給，因為客服日常跑的是
-- 狀態機（客人取消 → status 改成 cancelled，紀錄留著），不是把資料移除：
--   一般營運表（booking_rooms／布巾用量／耗材／訊息範本…）  can_operate()：編輯訂單時
--       房間與布巾是「先全刪再插入」重寫的，收緊會讓客服連存檔都失敗
--   bookings                                              is_admin()：刪掉會 CASCADE 掉
--       房間、房夜、布巾用量，而且救不回來
--   user_states／conversations／handover_logs              is_owner()：客戶的身分與對話
--       足跡，屬於個資刪除請求的層級。前端從來不刪這三張表，收緊不影響任何現有功能；
--       背景清理程式走 service role，本來就不受 RLS 管
--
-- 注意營運表不能用 FOR ALL 寫政策：permissive 政策之間是 OR 關係，只要留著一條
-- 涵蓋 DELETE 的 can_operate() 政策，上面的分層就完全失效。
--
-- 【為什麼 2FA 的關卡做在 RLS，而不是只做在 API】
-- 前端用的 anon key 是公開的，任何登入者都能自己開 devtools 直接打 supabase.from(...)。
-- 規格書把 2FA 關卡放在 API 層（發不發正式 Token），但那擋不住直接打資料庫的人。
-- 這裡改成資料庫層強制：所有資料表都要求 JWT 的 aal = 'aal2'（Supabase 用來表示
-- 「這個 session 已經通過第二因素驗證」的等級）。沒過 2FA 的 session 是 aal1，
-- 連一張表都讀不到——這比規格要求更嚴，且無法從前端繞過。
--
-- 對應規格書的 Token 職責隔離：
--   Pre-Auth Token（僅能呼叫 2FA 相關 API）→ Supabase 的 aal1 session
--   正式 Access Token                      → Supabase 的 aal2 session
-- ========================================================================

-- 9.1 admin_profiles 擴充成完整的帳號權限表
-- role 的欄位預設值改成 'staff'：萬一日後有程式沒指定 role 就插入資料，
-- 失誤的方向應該是「權限太小」而不是「意外給了最高權限」（最小權限原則）。
ALTER TABLE public.admin_profiles ALTER COLUMN role SET DEFAULT 'staff';
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS email TEXT;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'invited';
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS approved_at TIMESTAMPTZ;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS approved_by UUID;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS mfa_enrolled_at TIMESTAMPTZ;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ DEFAULT now();
-- 後台帳號綁定的 LINE：排程通知可以「依角色／個別帳號」發送（例如所有會計），執行時才找出這些帳號綁的 LINE。
-- LINE 的 user ID 是跟著官方帳號走的（同一個人在不同官方帳號是不同 ID），所以一定連同所屬官方帳號一起存；
-- 值只能從該官方帳號的聯絡人（傳過訊息的人）挑，不能手打——手打的 LINE ID 推播不出去。
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS line_channel_id UUID REFERENCES public.line_channels(id) ON DELETE SET NULL;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS line_user_id TEXT;
ALTER TABLE public.admin_profiles ADD COLUMN IF NOT EXISTS line_display_name TEXT;

-- 舊狀態值搬遷到新的狀態機。必須在套用新 CHECK 之前做完，否則既有列會違反新限制。
--   approved → pending_mfa：這批人已經是合法使用者，但都還沒綁過 2FA，
--              下次登入會被強制導去綁定頁，綁完才變 active。不是直接給 active，
--              否則等於讓既有帳號永久跳過 2FA，違背「每次登入皆強制通過」的要求。
--   pending  → suspended：這是舊版「自助註冊等待審核」留下的帳號。改成純邀請制後
--              這種來路的帳號不應該自動獲得任何權限，先停權讓管理員自己決定。
--   disabled → suspended：純改名。
UPDATE public.admin_profiles SET status = 'pending_mfa' WHERE status = 'approved';
UPDATE public.admin_profiles SET status = 'suspended'   WHERE status IN ('pending', 'disabled');
UPDATE public.admin_profiles SET role = 'admin' WHERE role IS NULL OR role NOT IN ('admin', 'staff', 'viewer');
UPDATE public.admin_profiles SET status = 'suspended'
  WHERE status IS NULL OR status NOT IN ('invited', 'pending_mfa', 'active', 'suspended');

ALTER TABLE public.admin_profiles DROP CONSTRAINT IF EXISTS admin_profiles_role_check;
ALTER TABLE public.admin_profiles ADD CONSTRAINT admin_profiles_role_check CHECK (role IN ('admin', 'staff', 'viewer'));
ALTER TABLE public.admin_profiles DROP CONSTRAINT IF EXISTS admin_profiles_status_check;
ALTER TABLE public.admin_profiles ADD CONSTRAINT admin_profiles_status_check
  CHECK (status IN ('invited', 'pending_mfa', 'active', 'suspended'));

-- 9.2 既有使用者補上 profile，避免導入權限系統後把現有的人鎖在門外。
-- 他們一律是 pending_mfa（不是 active）：下次登入要先綁 2FA 才能繼續使用。
INSERT INTO public.admin_profiles (id, email, display_name, role, status, approved_at)
SELECT u.id,
       u.email,
       COALESCE(u.raw_user_meta_data->>'full_name', u.raw_user_meta_data->>'name', u.email),
       'admin',
       'pending_mfa',
       now()
FROM auth.users u
ON CONFLICT (id) DO NOTHING;

-- 9.3 邀請名單。這是「零公開註冊」的把關依據：Google 登入回來的 email
-- 必須在這張表裡找得到有效且未使用的邀請，否則一律拒絕。
--
-- token 只存雜湊不存原文：邀請連結寄出後，只有收信人手上有原文。
-- 就算資料庫外洩，攻擊者也無法反推出可用的邀請連結。
CREATE TABLE IF NOT EXISTS public.admin_invitations (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    email TEXT NOT NULL,
    role TEXT NOT NULL DEFAULT 'staff' CHECK (role IN ('admin', 'staff', 'viewer')),
    token_hash TEXT NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    invited_by UUID,
    accepted_at TIMESTAMPTZ,
    accepted_user_id UUID,
    revoked_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ DEFAULT now()
);
CREATE INDEX IF NOT EXISTS idx_admin_invitations_token ON public.admin_invitations(token_hash);
CREATE INDEX IF NOT EXISTS idx_admin_invitations_email ON public.admin_invitations(lower(email));

-- 9.4 2FA 驗證失敗計數（規格書的速率限制：連續錯 5 次鎖 15 分鐘）。
--
-- 規格書寫用 Redis，本專案沒有 Redis，改用資料表達成同樣效果。
-- 誠實說明其侷限：實際的 TOTP 驗證是前端直接打 Supabase 的 MFA API，我們的後端不在中間，
-- 所以這張表擋的是「透過本系統介面」的連續嘗試。真正對抗暴力破解的最後防線是
-- Supabase 自己對 MFA 驗證的內建速率限制，那一層無法從前端繞過。
CREATE TABLE IF NOT EXISTS public.mfa_login_attempts (
    user_id UUID PRIMARY KEY,
    failed_count INTEGER NOT NULL DEFAULT 0,
    locked_until TIMESTAMPTZ,
    last_failed_at TIMESTAMPTZ,
    updated_at TIMESTAMPTZ DEFAULT now()
);

-- 9.5 新使用者建立時自動補 profile。
-- 純邀請制之下，正常情況都是先有邀請、再有帳號，所以預設狀態是 invited、權限最小。
-- 真正的角色與放行是在「接受邀請」的後端流程裡依邀請內容寫入的。
--
-- 例外：全新專案一個帳號都還沒有時，第一個進來的人自動成為管理員（bootstrap），
-- 否則會變成「沒有人有權限發出第一張邀請」的死結。注意仍然是 pending_mfa 而不是 active，
-- 也就是第一個管理員一樣要綁 2FA 才能使用系統。
CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $handle_new_user$
DECLARE
  has_any_account BOOLEAN;
BEGIN
  SELECT EXISTS (SELECT 1 FROM public.admin_profiles) INTO has_any_account;

  INSERT INTO public.admin_profiles (id, email, display_name, role, status, approved_at)
  VALUES (
    NEW.id,
    NEW.email,
    COALESCE(NEW.raw_user_meta_data->>'full_name', NEW.raw_user_meta_data->>'name', NEW.email),
    CASE WHEN has_any_account THEN 'staff' ELSE 'admin' END,
    CASE WHEN has_any_account THEN 'invited' ELSE 'pending_mfa' END,
    CASE WHEN has_any_account THEN NULL ELSE now() END
  )
  ON CONFLICT (id) DO NOTHING;

  RETURN NEW;
END;
$handle_new_user$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION public.handle_new_user();

-- 9.6 RLS 判斷用的輔助函式。
-- 一定要 SECURITY DEFINER：這些函式自己要讀 admin_profiles，而 admin_profiles 本身也有 RLS，
-- 用一般權限執行會變成「查權限要先有權限」的無限遞迴。SECURITY DEFINER 以函式擁有者身分執行、
-- 繞過 RLS，才能當作判斷依據。SET search_path 是必要的防護，避免被搜尋路徑劫持。

-- 這個 session 有沒有通過第二因素驗證。Supabase 在 JWT 裡用 aal（Authenticator Assurance Level）
-- 表示：aal1 = 只通過密碼/OAuth，aal2 = 另外通過了 TOTP。
CREATE OR REPLACE FUNCTION public.is_mfa_verified()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
AS $is_mfa_verified$
  SELECT COALESCE(auth.jwt() ->> 'aal', '') = 'aal2';
$is_mfa_verified$;

-- 取得目前使用者的角色。三個條件缺一不可：帳號是 active、而且這次登入已經過 2FA。
-- 沒過 2FA 就回 NULL，下面所有權限判斷因此全部為 false。
CREATE OR REPLACE FUNCTION public.current_admin_role()
RETURNS TEXT
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $current_admin_role$
  SELECT p.role
  FROM public.admin_profiles p
  WHERE p.id = auth.uid()
    AND p.status = 'active'
    AND public.is_mfa_verified();
$current_admin_role$;

CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $is_admin$
  SELECT COALESCE(public.current_admin_role() = 'admin', false);
$is_admin$;

-- 可以異動營運資料（訂單、客戶、對話、備品）：管理員與客服人員
CREATE OR REPLACE FUNCTION public.can_operate()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $can_operate$
  SELECT COALESCE(public.current_admin_role() IN ('admin', 'staff'), false);
$can_operate$;

-- 可以讀取：任何已啟用且已通過 2FA 的帳號（含唯讀）
CREATE OR REPLACE FUNCTION public.can_view()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $can_view$
  SELECT public.current_admin_role() IS NOT NULL;
$can_view$;

-- 主帳號（老闆本人）。刻意不做成 admin_profiles.role 的第四個值，理由有兩個：
--   1. 「有且只有一個主帳號」是業務上的硬性條件。存成 settings 的單一指標欄位，
--      這個條件由資料結構本身保證；做成 role 值的話，兩個人同時是 owner 只是一次誤操作的距離。
--   2. role 會出現在「邀請新帳號」的下拉選單（ROLE_OPTIONS），多一個 owner 選項
--      等於讓任何管理員都能邀請出第二個老闆。
-- 權限模型上它仍然是角色階層 owner > admin > staff > viewer，只是儲存方式是指標。
--
-- 主帳號必定同時是 admin：這裡一併檢查，避免主帳號被降級成 staff 之後
-- 還留著只有主帳號能做的權限。
CREATE OR REPLACE FUNCTION public.is_owner()
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $is_owner$
  SELECT public.is_admin()
     AND auth.uid() = (SELECT s.primary_admin_id FROM public.settings s LIMIT 1);
$is_owner$;

-- 主帳號的 user id。單獨抽成函式讓下面的政策與觸發器共用，
-- 而且 SECURITY DEFINER 可以繞過 settings 表自己的 RLS。
CREATE OR REPLACE FUNCTION public.owner_id()
RETURNS UUID
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $owner_id$
  SELECT s.primary_admin_id FROM public.settings s LIMIT 1;
$owner_id$;

-- ------------------------------------------------------------------
-- 主帳號防護。在此之前「主帳號不能被停權／移除」只寫在畫面上：
--   1. 改角色那條路連畫面都沒擋——任何管理員可以把主帳號改成「唯讀」，
--      主帳號當場失去所有特權（is_owner() 要求 is_admin()），而且自己救不回來。
--   2. 停權雖然畫面上擋了，但那是直接打 admin_profiles 的 UPDATE，
--      繞過畫面就沒有任何阻力。
--   3. settings 的 RLS 是 admin_full_access，任何管理員都能把 primary_admin_id
--      直接改成自己，等於自行升級成主帳號。
-- 這三條都是「畫面擋得住、API 擋不住」，所以防線一律下沉到資料庫。
-- ------------------------------------------------------------------

-- 觸發器而不是只用 RLS：Netlify function 用 service role 完全繞過 RLS，
-- 觸發器則是不管誰來、走哪條路都會執行，連我們自己寫錯的後端程式也擋得住。
CREATE OR REPLACE FUNCTION public.guard_owner_profile()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $guard_owner_profile$
BEGIN
  -- 只管主帳號那一列，其他帳號照常放行。
  -- BEFORE DELETE 一定要回傳 OLD——回傳 NEW（DELETE 時是 NULL）等於取消這次刪除，
  -- 會變成所有帳號都刪不掉，而且完全沒有錯誤訊息。
  IF OLD.id IS DISTINCT FROM public.owner_id() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF TG_OP = 'DELETE' THEN
    RAISE EXCEPTION '主帳號不能被移除。請先在「帳號管理」把主帳號移轉給其他人。';
  END IF;

  IF NEW.role IS DISTINCT FROM 'admin' THEN
    RAISE EXCEPTION '主帳號的角色必須維持管理員，不能改成 %。', NEW.role;
  END IF;
  IF NEW.status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION '主帳號不能被停權或改成其他狀態。';
  END IF;

  RETURN NEW;
END;
$guard_owner_profile$;

DROP TRIGGER IF EXISTS guard_owner_profile_trg ON public.admin_profiles;
CREATE TRIGGER guard_owner_profile_trg
  BEFORE UPDATE OR DELETE ON public.admin_profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_owner_profile();

-- primary_admin_id 只有三種合法異動：從無到有（第一次設定）、主帳號本人移轉、
-- 以及完全不動。其他一律擋下，避免管理員自行升級。
CREATE OR REPLACE FUNCTION public.guard_primary_admin_id()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $guard_primary_admin_id$
BEGIN
  IF NEW.primary_admin_id IS NOT DISTINCT FROM OLD.primary_admin_id THEN
    RETURN NEW; -- 沒動到這個欄位
  END IF;
  IF OLD.primary_admin_id IS NULL THEN
    RETURN NEW; -- 還沒有主帳號，第一個宣告的人取得（對應「將我設為主帳號」）
  END IF;
  IF auth.uid() = OLD.primary_admin_id THEN
    RETURN NEW; -- 現任主帳號本人移轉
  END IF;
  RAISE EXCEPTION '只有現任主帳號本人可以移轉主帳號身分。';
END;
$guard_primary_admin_id$;

DROP TRIGGER IF EXISTS guard_primary_admin_id_trg ON public.settings;
CREATE TRIGGER guard_primary_admin_id_trg
  BEFORE UPDATE ON public.settings
  FOR EACH ROW EXECUTE FUNCTION public.guard_primary_admin_id();

-- ========================================================================
-- 9.7 權限管理 V2：自訂角色 RBAC（roles／permissions／role_permissions／user_roles）
--
-- 角色是給人看的（管理員自訂、可改名），權限是給程式判斷的（固定 code，只隨版本新增，
-- 由 src/app/permissions.ts 產生下面的 seed）。使用者可有多個角色，有效權限＝聯集，不做 Deny。
--
-- 過渡策略（§75–76）：admin_profiles.role 保留。還沒被指派任何角色的帳號，has_permission()
-- 用舊角色對照到範本角色（admin→sys_admin、staff→staff、viewer→viewer）取得權限；主帳號永遠全部。
-- 所以這份腳本跑完當下，所有既有帳號的權限跟以前完全一樣，之後再逐一指派新角色。
-- ========================================================================

CREATE TABLE IF NOT EXISTS public.roles (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code TEXT UNIQUE,                              -- 範本角色的固定代碼（super_admin／sys_admin…），自訂角色是 NULL
    name TEXT NOT NULL,
    description TEXT NOT NULL DEFAULT '',
    is_system BOOLEAN NOT NULL DEFAULT false,      -- 系統角色：不可刪除、不可停用、權限不可改（super_admin）
    is_active BOOLEAN NOT NULL DEFAULT true,       -- 停用＝不能再指派、既有使用者立即失去這個角色的權限
    sort_order INTEGER NOT NULL DEFAULT 0,
    version INTEGER NOT NULL DEFAULT 1,            -- 樂觀鎖：兩位管理員同時改同一個角色時，後存的會被擋下（§55）
    created_at TIMESTAMPTZ DEFAULT now(),
    updated_at TIMESTAMPTZ DEFAULT now(),
    created_by UUID,
    updated_by UUID
);

CREATE TABLE IF NOT EXISTS public.permissions (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code TEXT UNIQUE NOT NULL,                     -- booking.refund.process
    module TEXT NOT NULL,                          -- 顯示分組（booking／service…）
    resource TEXT NOT NULL,
    action TEXT NOT NULL,
    name TEXT NOT NULL,                            -- 中文名稱
    description TEXT NOT NULL DEFAULT '',
    risk_level TEXT NOT NULL DEFAULT 'low' CHECK (risk_level IN ('low', 'medium', 'high')),
    sort_order INTEGER NOT NULL DEFAULT 0,
    is_active BOOLEAN NOT NULL DEFAULT true        -- registry 拿掉的權限標停用，不刪（保留歷史）
);

CREATE TABLE IF NOT EXISTS public.role_permissions (
    role_id UUID NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    permission_id UUID NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ DEFAULT now(),
    created_by UUID,
    PRIMARY KEY (role_id, permission_id)
);

CREATE TABLE IF NOT EXISTS public.user_roles (
    user_id UUID NOT NULL REFERENCES public.admin_profiles(id) ON DELETE CASCADE,
    role_id UUID NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    created_at TIMESTAMPTZ DEFAULT now(),
    created_by UUID,
    PRIMARY KEY (user_id, role_id)
);
CREATE INDEX IF NOT EXISTS idx_user_roles_role ON public.user_roles(role_id);

-- 未來多館 Scope（§7）：先保留設計不啟用。
CREATE TABLE IF NOT EXISTS public.role_permission_scopes (
    role_id UUID NOT NULL REFERENCES public.roles(id) ON DELETE CASCADE,
    permission_id UUID NOT NULL REFERENCES public.permissions(id) ON DELETE CASCADE,
    scope_type TEXT NOT NULL,
    scope_id UUID NOT NULL,
    PRIMARY KEY (role_id, permission_id, scope_type, scope_id)
);

-- 權限版本：角色或指派一有變動就 +1，前端用來判斷要不要重新取得權限（§26）
ALTER TABLE public.settings ADD COLUMN IF NOT EXISTS permission_version INTEGER NOT NULL DEFAULT 1;
-- 邀請時直接指定角色（§52）；舊的 role 欄位保留給還沒升級的邏輯
ALTER TABLE public.admin_invitations ADD COLUMN IF NOT EXISTS role_ids UUID[] NOT NULL DEFAULT '{}';

-- BEGIN GENERATED PERMISSIONS
-- （由 scripts/gen-permission-seed.mjs 從 src/app/permissions.ts 產生，不要手改）
INSERT INTO public.permissions (code, module, resource, action, name, description, risk_level, sort_order, is_active) VALUES
  ('dashboard.view', 'dashboard', 'dashboard', 'view', '查看工作台', '首頁的今日 KPI、待辦與未來入住。', 'low', 1, true),
  ('booking.view', 'booking', 'booking', 'view', '查看訂單', '訂單列表與詳情的基本資料。', 'low', 2, true),
  ('booking.create', 'booking', 'booking', 'create', '新增訂單', '後台手動建立訂單。', 'low', 3, true),
  ('booking.edit', 'booking', 'booking', 'edit', '修改訂單', '修改客人資料、日期、房間、金額與備註。', 'low', 4, true),
  ('booking.cancel', 'booking', 'booking', 'cancel', '取消訂單', '把訂單改成「取消」，紀錄保留。', 'medium', 5, true),
  ('booking.delete', 'booking', 'booking', 'delete', '刪除訂單', '永久刪除訂單，連同房間與布巾用量，無法復原。', 'high', 6, true),
  ('booking.payment.view', 'booking', 'booking', 'payment.view', '查看付款資料', '看得到匯款末五碼、實收與實退金額。', 'medium', 7, true),
  ('booking.payment.verify', 'booking', 'booking', 'payment.verify', '確認付款／推進狀態', '核對訂金或尾款，依流程把訂單推到下一關。', 'medium', 8, true),
  ('booking.refund.process', 'booking', 'booking', 'refund.process', '處理退款', '把待退款的訂單標記為已退款。會留下操作紀錄。', 'high', 9, true),
  ('booking.override_conflict', 'booking', 'booking', 'override_conflict', '處理撞期／候補', '清除 OTA 撞期旗標、決定系統攔下的撞期訂單怎麼走。', 'high', 10, true),
  ('booking.history.view', 'booking', 'booking', 'history.view', '查看訂單異動紀錄', '訂單詳情的操作紀錄時間軸（誰在何時改了什麼）。', 'low', 11, true),
  ('booking.linen.manage', 'booking', 'booking', 'linen.manage', '確認訂單洗滌清單', '入住前逐筆核對並調整這筆訂單的布巾用量，洗滌單依此發送。', 'low', 12, true),
  ('booking.checkin_password.manage', 'booking', 'booking', 'checkin_password.manage', '設定入住密碼', '查看與設定訂單的大門／房門密碼。', 'medium', 13, true),
  ('booking.room_check', 'booking', 'booking', 'room_check', '回報退房房況', '退房後回報有無損壞與建議扣款，供會計決定押金退多少。', 'low', 14, true),
  ('booking.notify', 'booking', 'booking', 'notify', '發送訂單通知', '訂單處理各關卡確認後，用範本推播 LINE 訊息給這筆訂單的客人。', 'medium', 15, true),
  ('calendar.view', 'booking', 'calendar', 'view', '查看房況行事曆', '月曆與手機列表檢視。', 'low', 16, true),
  ('calendar.manage', 'booking', 'calendar', 'manage', '設定旺季／連假', '維護行事曆上的旺季與連假日期。', 'medium', 17, true),
  ('conflict.view', 'booking', 'conflict', 'view', '查看待辦與候補／衝突', '待辦事項中心與候補／衝突頁。', 'low', 18, true),
  ('service.view', 'service', 'service', 'view', '查看客服工作台', '對話清單、對話內容與客戶脈絡。', 'low', 19, true),
  ('service.reply', 'service', 'service', 'reply', '回覆客人', '在工作台直接回覆客人（會用官方帳號推播）。', 'medium', 20, true),
  ('service.handover', 'service', 'service', 'handover', '接手／轉回 AI', '把客人切成真人模式、轉回 AI、標記轉接已處理。', 'medium', 21, true),
  ('conversation.diagnostic', 'service', 'conversation', 'diagnostic', '查看 AI 判斷過程', '客人訊息旁的 ⓘ：意圖、抓到的欄位、決策過程與錯誤。', 'low', 22, true),
  ('conversation.raw_ai_output', 'service', 'conversation', 'raw_ai_output', '查看 AI 原文', 'AI 回覆的原始 JSON／文字（除錯用）。', 'medium', 23, true),
  ('flow.view', 'service', 'flow', 'view', '查看對話流程', '對話流程的設定內容。', 'low', 24, true),
  ('flow.manage', 'service', 'flow', 'manage', '編輯對話流程', '新增、修改、刪除對話流程與步驟。改壞會影響客人訂房。', 'medium', 25, true),
  ('flow.test', 'service', 'flow', 'test', '測試對話', '用模擬器測試一句話會被判成什麼（會呼叫 AI）。', 'low', 26, true),
  ('knowledge.view', 'service', 'knowledge', 'view', '查看知識庫', 'AI 知識庫的條目與檔案。', 'low', 27, true),
  ('knowledge.manage', 'service', 'knowledge', 'manage', '編輯知識庫', '新增、修改、刪除、啟用／停用知識庫條目。', 'medium', 28, true),
  ('knowledge.test', 'service', 'knowledge', 'test', '測試 AI 回答', '用目前知識庫實際問 AI 一次（會呼叫 AI）。', 'low', 29, true),
  ('service_rule.view', 'service', 'service_rule', 'view', '查看客服規則', '轉接關鍵字、通知對象、逾時設定。', 'low', 30, true),
  ('service_rule.manage', 'service', 'service_rule', 'manage', '修改客服規則', '修改轉接關鍵字、通知對象、逾時設定。', 'medium', 31, true),
  ('customer.view', 'customer', 'customer', 'view', '查看客戶', '客戶列表與詳情、訂房紀錄、最近對話。', 'low', 32, true),
  ('customer.edit', 'customer', 'customer', 'edit', '修改客戶', '重新抓取暱稱、行銷拒收開關。', 'low', 33, true),
  ('customer.personal_data.delete', 'customer', 'customer', 'personal_data.delete', '清除客戶個資', '永久刪除客人的聯絡人、對話與轉接紀錄。無法復原，主帳號才可執行。', 'high', 34, true),
  ('marketing.view', 'customer', 'marketing', 'view', '查看訊息發送', '訊息發送頁、名單查詢、LINE 額度。', 'low', 35, true),
  ('marketing.send', 'customer', 'marketing', 'send', '發送訊息', '批次推播 LINE 訊息給客人（消耗官方帳號額度）。', 'medium', 36, true),
  ('marketing.template.manage', 'customer', 'marketing', 'template.manage', '管理訊息範本', '新增、修改、刪除訊息範本。', 'low', 37, true),
  ('housekeeping.view', 'housekeeping', 'housekeeping', 'view', '查看房務', '房務總覽、布巾、耗材、洗滌單。', 'low', 38, true),
  ('housekeeping.manage', 'housekeeping', 'housekeeping', 'manage', '維護房務資料', '修改布巾品項、房型預設組合、耗材與庫存。', 'low', 39, true),
  ('linen.cost.view', 'housekeeping', 'linen', 'cost.view', '查看洗滌成本統計', '房務統計的成本報表。', 'low', 40, true),
  ('inventory.view', 'inventory', 'inventory', 'view', '查看房型與空間', '房間與公共空間的基本資料。', 'low', 41, true),
  ('inventory.manage', 'inventory', 'inventory', 'manage', '維護房型與空間', '新增、修改、刪除房間與空間。影響計價與配房。', 'medium', 42, true),
  ('pricing.view', 'pricing', 'pricing', 'view', '查看價格', '價格總覽與目前設定。', 'low', 43, true),
  ('pricing.manage', 'pricing', 'pricing', 'manage', '修改價格', '基礎價、日期加價、特殊日期、包棟、加人、連住、促銷。直接影響報價。', 'high', 44, true),
  ('pricing.simulate', 'pricing', 'pricing', 'simulate', '報價模擬', '用目前設定試算報價。', 'low', 45, true),
  ('integration.view', 'integration', 'integration', 'view', '查看串接', 'LINE 官方帳號、OTA、Google 行事曆、通知對象的頁面入口（設定內容需搭配「修改串接」）。', 'low', 46, true),
  ('integration.manage', 'integration', 'integration', 'manage', '修改串接', '新增、修改、停用官方帳號、OTA 頻道、行事曆與通知名單。', 'medium', 47, true),
  ('integration.secret.view', 'integration', 'integration', 'secret.view', '顯示串接金鑰', '看見 LINE Token／Secret 等原文。', 'high', 48, true),
  ('integration.ota.sync', 'integration', 'integration', 'ota.sync', '手動同步 OTA／行事曆', '立即抓取第三方行事曆並同步。', 'medium', 49, true),
  ('automation.view', 'automation', 'automation', 'view', '查看排程', '自動化規則與執行結果。', 'low', 50, true),
  ('automation.manage', 'automation', 'automation', 'manage', '修改排程', '新增、修改、停用、刪除排程。排程會自動改訂單狀態與發訊息。', 'high', 51, true),
  ('automation.run', 'automation', 'automation', 'run', '立即執行排程', '不等排程時間直接跑一次。', 'high', 52, true),
  ('system.view', 'system', 'system', 'view', '查看系統設定', '民宿基本資料、訂房規則、安全性、進階設定的頁面入口（設定內容需搭配「修改系統設定」）。', 'low', 53, true),
  ('system.manage', 'system', 'system', 'manage', '修改系統設定', '修改民宿基本資料、訂房規則、安全性、訊息變數。', 'medium', 54, true),
  ('ai_setting.view', 'system', 'ai_setting', 'view', '查看 AI 引擎設定', 'AI 引擎頁的入口（設定內容需搭配「修改 AI 引擎設定」）。', 'low', 55, true),
  ('ai_setting.manage', 'system', 'ai_setting', 'manage', '修改 AI 引擎設定', '切換供應商、模型、金鑰、參數、系統指令。', 'medium', 56, true),
  ('ai_setting.test', 'system', 'ai_setting', 'test', '測試 AI 連線', '用畫面上的模型與金鑰實際呼叫一次。', 'low', 57, true),
  ('ai_setting.secret.view', 'system', 'ai_setting', 'secret.view', '顯示 AI 金鑰', '看見 OpenAI／Gemini API Key 原文。', 'high', 58, true),
  ('account.view', 'account', 'account', 'view', '查看使用者', '使用者清單、狀態、2FA、最後登入。', 'low', 59, true),
  ('account.invite', 'account', 'account', 'invite', '邀請使用者', '寄送邀請並指定角色。', 'medium', 60, true),
  ('account.edit', 'account', 'account', 'edit', '修改使用者', '改顯示名稱、停權與恢復。', 'medium', 61, true),
  ('account.reset_mfa', 'account', 'account', 'reset_mfa', '重置 2FA', '移除他人的驗證器，對方下次登入要重新綁定。', 'high', 62, true),
  ('account.delete', 'account', 'account', 'delete', '移除使用者', '把使用者從系統移除。', 'high', 63, true),
  ('role.view', 'account', 'role', 'view', '查看角色與權限', '角色清單與各角色的權限。', 'low', 64, true),
  ('role.manage', 'account', 'role', 'manage', '建立／修改角色', '新增角色、勾選權限、停用或刪除角色。只能授予自己擁有的權限。', 'high', 65, true),
  ('role.assign', 'account', 'role', 'assign', '指派角色', '把角色指派給使用者或移除。', 'high', 66, true),
  ('primary_admin.manage', 'account', 'primary_admin', 'manage', '設定主帳號', '指定誰是主帳號（老闆本人）。', 'high', 67, true),
  ('audit.view', 'audit', 'audit', 'view', '查看操作紀錄', '誰在何時把什麼從什麼改成什麼。', 'low', 68, true),
  ('error_log.view', 'audit', 'error_log', 'view', '查看錯誤紀錄', '系統錯誤與 AI 呼叫失敗。', 'low', 69, true)
ON CONFLICT (code) DO UPDATE SET module = EXCLUDED.module, resource = EXCLUDED.resource, action = EXCLUDED.action, name = EXCLUDED.name, description = EXCLUDED.description, risk_level = EXCLUDED.risk_level, sort_order = EXCLUDED.sort_order, is_active = true;
-- 不在 registry 裡的舊權限停用（不刪：role_permissions 的歷史還在）
UPDATE public.permissions SET is_active = false WHERE code NOT IN ('dashboard.view', 'booking.view', 'booking.create', 'booking.edit', 'booking.cancel', 'booking.delete', 'booking.payment.view', 'booking.payment.verify', 'booking.refund.process', 'booking.override_conflict', 'booking.history.view', 'booking.linen.manage', 'booking.checkin_password.manage', 'booking.room_check', 'booking.notify', 'calendar.view', 'calendar.manage', 'conflict.view', 'service.view', 'service.reply', 'service.handover', 'conversation.diagnostic', 'conversation.raw_ai_output', 'flow.view', 'flow.manage', 'flow.test', 'knowledge.view', 'knowledge.manage', 'knowledge.test', 'service_rule.view', 'service_rule.manage', 'customer.view', 'customer.edit', 'customer.personal_data.delete', 'marketing.view', 'marketing.send', 'marketing.template.manage', 'housekeeping.view', 'housekeeping.manage', 'linen.cost.view', 'inventory.view', 'inventory.manage', 'pricing.view', 'pricing.manage', 'pricing.simulate', 'integration.view', 'integration.manage', 'integration.secret.view', 'integration.ota.sync', 'automation.view', 'automation.manage', 'automation.run', 'system.view', 'system.manage', 'ai_setting.view', 'ai_setting.manage', 'ai_setting.test', 'ai_setting.secret.view', 'account.view', 'account.invite', 'account.edit', 'account.reset_mfa', 'account.delete', 'role.view', 'role.manage', 'role.assign', 'primary_admin.manage', 'audit.view', 'error_log.view');

-- 範本角色：名稱與說明只在第一次建立時寫入（管理員之後可以改名），is_system 每次同步。
INSERT INTO public.roles (code, name, description, is_system, sort_order) VALUES
  ('super_admin', 'Super Admin', '系統最高權限，不可刪除、不可停用。只給老闆本人與備援帳號。', true, 10),
  ('sys_admin', '系統管理員', '完整管理：設定、價格、串接、帳號都能改；不含清除客戶個資與設定主帳號。', false, 20),
  ('staff', '客服人員', '訂單、確認付款、房況、客服對話與客戶；價格與房型只能看，不能改系統設定。', false, 30),
  ('housekeeping', '房務人員', '入住前的洗滌清單與入住密碼、退房房況回報；房務、布巾、耗材與洗滌單。', false, 40),
  ('accounting', '會計', '訂金與尾款入款確認、押金與取消退款出款、洗滌成本。', false, 50),
  ('marketing', '行銷人員', '客戶資料、訊息發送與範本、知識庫查看。', false, 60),
  ('viewer', '唯讀主管', '只看不改：工作台、訂單、房況、客戶、價格、房務、排程狀態與操作紀錄。', false, 70)
ON CONFLICT (code) DO UPDATE SET is_system = EXCLUDED.is_system;

-- 範本角色的權限：角色剛建立（還沒有任何權限列）時才套範本，之後由後台維護，重跑不會蓋掉管理員的調整。
-- super_admin 例外：每次都補齊全部啟用中的權限。
DO $seed_roles$
DECLARE r_id UUID;
BEGIN
  SELECT id INTO r_id FROM public.roles WHERE code = 'super_admin';
  INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.is_active ON CONFLICT DO NOTHING;
  SELECT id INTO r_id FROM public.roles WHERE code = 'sys_admin';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'booking.view', 'booking.create', 'booking.edit', 'booking.cancel', 'booking.delete', 'booking.payment.view', 'booking.payment.verify', 'booking.refund.process', 'booking.override_conflict', 'booking.history.view', 'booking.linen.manage', 'booking.checkin_password.manage', 'booking.room_check', 'booking.notify', 'calendar.view', 'calendar.manage', 'conflict.view', 'service.view', 'service.reply', 'service.handover', 'conversation.diagnostic', 'conversation.raw_ai_output', 'flow.view', 'flow.manage', 'flow.test', 'knowledge.view', 'knowledge.manage', 'knowledge.test', 'service_rule.view', 'service_rule.manage', 'customer.view', 'customer.edit', 'marketing.view', 'marketing.send', 'marketing.template.manage', 'housekeeping.view', 'housekeeping.manage', 'linen.cost.view', 'inventory.view', 'inventory.manage', 'pricing.view', 'pricing.manage', 'pricing.simulate', 'integration.view', 'integration.manage', 'integration.secret.view', 'integration.ota.sync', 'automation.view', 'automation.manage', 'automation.run', 'system.view', 'system.manage', 'ai_setting.view', 'ai_setting.manage', 'ai_setting.test', 'ai_setting.secret.view', 'account.view', 'account.invite', 'account.edit', 'account.reset_mfa', 'account.delete', 'role.view', 'role.manage', 'role.assign', 'audit.view', 'error_log.view') ON CONFLICT DO NOTHING;
  END IF;
  SELECT id INTO r_id FROM public.roles WHERE code = 'staff';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'booking.view', 'booking.create', 'booking.edit', 'booking.cancel', 'booking.payment.view', 'booking.payment.verify', 'booking.history.view', 'booking.notify', 'calendar.view', 'conflict.view', 'booking.linen.manage', 'booking.checkin_password.manage', 'booking.room_check', 'service.view', 'service.reply', 'service.handover', 'conversation.diagnostic', 'customer.view', 'customer.edit', 'marketing.view', 'marketing.send', 'marketing.template.manage', 'housekeeping.view', 'housekeeping.manage', 'linen.cost.view', 'inventory.view', 'pricing.view', 'pricing.simulate') ON CONFLICT DO NOTHING;
  END IF;
  SELECT id INTO r_id FROM public.roles WHERE code = 'housekeeping';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'calendar.view', 'booking.view', 'booking.linen.manage', 'booking.checkin_password.manage', 'booking.room_check', 'booking.notify', 'housekeeping.view', 'housekeeping.manage', 'linen.cost.view', 'inventory.view') ON CONFLICT DO NOTHING;
  END IF;
  SELECT id INTO r_id FROM public.roles WHERE code = 'accounting';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'booking.view', 'booking.payment.view', 'booking.payment.verify', 'booking.refund.process', 'booking.history.view', 'booking.notify', 'customer.view', 'linen.cost.view', 'housekeeping.view') ON CONFLICT DO NOTHING;
  END IF;
  SELECT id INTO r_id FROM public.roles WHERE code = 'marketing';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'customer.view', 'marketing.view', 'marketing.send', 'marketing.template.manage', 'knowledge.view') ON CONFLICT DO NOTHING;
  END IF;
  SELECT id INTO r_id FROM public.roles WHERE code = 'viewer';
  IF NOT EXISTS (SELECT 1 FROM public.role_permissions WHERE role_id = r_id) THEN
    INSERT INTO public.role_permissions (role_id, permission_id) SELECT r_id, p.id FROM public.permissions p WHERE p.code IN ('dashboard.view', 'booking.view', 'booking.history.view', 'calendar.view', 'conflict.view', 'customer.view', 'pricing.view', 'housekeeping.view', 'linen.cost.view', 'inventory.view', 'automation.view', 'audit.view') ON CONFLICT DO NOTHING;
  END IF;
END
$seed_roles$;
-- END GENERATED PERMISSIONS

-- ------------------------------------------------------------------
-- 判斷函式。全部 SECURITY DEFINER：權限表本身也受 RLS，判斷時不能被自己擋住。
-- STABLE：同一個查詢裡對常數參數只算一次，RLS 逐列檢查時不會每列都重新 join。
-- ------------------------------------------------------------------

-- 某個帳號有沒有某個權限（不看 2FA——給 Functions 用，Functions 自己驗 aal2）。
CREATE OR REPLACE FUNCTION public.has_permission_for(p_user_id UUID, p_code TEXT)
RETURNS BOOLEAN
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $has_permission_for$
DECLARE
  v_status TEXT;
  v_role TEXT;
  v_legacy_code TEXT;
BEGIN
  IF p_user_id IS NULL OR p_code IS NULL THEN RETURN false; END IF;
  SELECT status, role INTO v_status, v_role FROM public.admin_profiles WHERE id = p_user_id;
  IF v_status IS DISTINCT FROM 'active' THEN RETURN false; END IF;
  -- 主帳號（老闆本人）永遠全部：這是最後一道「不會把自己鎖在門外」的保險
  IF p_user_id = (SELECT s.primary_admin_id FROM public.settings s LIMIT 1) THEN RETURN true; END IF;
  -- 新模型：使用者的啟用中角色 ∪ 角色的啟用中權限
  IF EXISTS (
    SELECT 1
    FROM public.user_roles ur
    JOIN public.roles r ON r.id = ur.role_id AND r.is_active
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
    WHERE ur.user_id = p_user_id AND p.code = p_code
  ) THEN RETURN true; END IF;
  -- 已經指派過角色的人不再看舊角色（只有「完全沒指派」的帳號走過渡對照）
  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = p_user_id) THEN RETURN false; END IF;
  v_legacy_code := CASE v_role WHEN 'admin' THEN 'sys_admin' WHEN 'staff' THEN 'staff' WHEN 'viewer' THEN 'viewer' ELSE NULL END;
  IF v_legacy_code IS NULL THEN RETURN false; END IF;
  RETURN EXISTS (
    SELECT 1
    FROM public.roles r
    JOIN public.role_permissions rp ON rp.role_id = r.id
    JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
    WHERE r.code = v_legacy_code AND p.code = p_code
  );
END
$has_permission_for$;

-- 目前登入者有沒有某個權限（RLS 用）：帳號啟用 ＋ 本次登入已過 2FA ＋ 權限
CREATE OR REPLACE FUNCTION public.has_permission(p_code TEXT)
RETURNS BOOLEAN
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $has_permission$
  SELECT public.is_mfa_verified() AND public.has_permission_for(auth.uid(), p_code);
$has_permission$;

-- 目前登入者的角色與有效權限（前端 PermissionProvider 用；§27 的 /me/permissions）
CREATE OR REPLACE FUNCTION public.my_permissions()
RETURNS JSONB
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $my_permissions$
DECLARE
  v_uid UUID := auth.uid();
  v_status TEXT;
  v_role TEXT;
  v_owner BOOLEAN := false;
  v_roles JSONB := '[]'::jsonb;
  v_perms JSONB := '[]'::jsonb;
  v_legacy TEXT;
  v_version INTEGER;
BEGIN
  SELECT permission_version INTO v_version FROM public.settings LIMIT 1;
  IF v_uid IS NULL OR NOT public.is_mfa_verified() THEN
    RETURN jsonb_build_object('roles', v_roles, 'permissions', v_perms, 'is_owner', false, 'version', v_version);
  END IF;
  SELECT status, role INTO v_status, v_role FROM public.admin_profiles WHERE id = v_uid;
  IF v_status IS DISTINCT FROM 'active' THEN
    RETURN jsonb_build_object('roles', v_roles, 'permissions', v_perms, 'is_owner', false, 'version', v_version);
  END IF;
  v_owner := v_uid = (SELECT s.primary_admin_id FROM public.settings s LIMIT 1);

  IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = v_uid) THEN
    SELECT COALESCE(jsonb_agg(jsonb_build_object('id', r.id, 'code', r.code, 'name', r.name, 'is_active', r.is_active) ORDER BY r.sort_order, r.name), '[]'::jsonb)
      INTO v_roles
      FROM public.user_roles ur JOIN public.roles r ON r.id = ur.role_id
      WHERE ur.user_id = v_uid;
    SELECT COALESCE(jsonb_agg(DISTINCT p.code), '[]'::jsonb)
      INTO v_perms
      FROM public.user_roles ur
      JOIN public.roles r ON r.id = ur.role_id AND r.is_active
      JOIN public.role_permissions rp ON rp.role_id = r.id
      JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
      WHERE ur.user_id = v_uid;
  ELSE
    v_legacy := CASE v_role WHEN 'admin' THEN 'sys_admin' WHEN 'staff' THEN 'staff' WHEN 'viewer' THEN 'viewer' ELSE NULL END;
    SELECT COALESCE(jsonb_agg(jsonb_build_object('id', r.id, 'code', r.code, 'name', r.name, 'is_active', r.is_active, 'legacy', true)), '[]'::jsonb)
      INTO v_roles FROM public.roles r WHERE r.code = v_legacy;
    SELECT COALESCE(jsonb_agg(DISTINCT p.code), '[]'::jsonb)
      INTO v_perms
      FROM public.roles r
      JOIN public.role_permissions rp ON rp.role_id = r.id
      JOIN public.permissions p ON p.id = rp.permission_id AND p.is_active
      WHERE r.code = v_legacy;
  END IF;

  IF v_owner THEN
    SELECT COALESCE(jsonb_agg(p.code), '[]'::jsonb) INTO v_perms FROM public.permissions p WHERE p.is_active;
  END IF;
  RETURN jsonb_build_object('roles', v_roles, 'permissions', v_perms, 'is_owner', v_owner, 'version', v_version);
END
$my_permissions$;

REVOKE ALL ON FUNCTION public.my_permissions() FROM anon;
GRANT EXECUTE ON FUNCTION public.my_permissions() TO authenticated;
REVOKE ALL ON FUNCTION public.has_permission_for(UUID, TEXT) FROM anon, authenticated;

-- 版本號：角色／權限／指派任何變動 → settings.permission_version +1；角色本身的 version 也 +1
CREATE OR REPLACE FUNCTION public.bump_permission_version()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $bump_permission_version$
BEGIN
  -- settings 只有一列，但 Supabase 的 API 連線開著 pg-safeupdate：沒有 WHERE 的 UPDATE 一律被擋
  -- （「UPDATE requires a WHERE clause」），連觸發器裡的也一樣，所以一定要帶條件。
  UPDATE public.settings SET permission_version = permission_version + 1 WHERE id IS NOT NULL;
  IF TG_TABLE_NAME = 'role_permissions' THEN
    UPDATE public.roles SET updated_at = now() WHERE id = COALESCE(NEW.role_id, OLD.role_id);
  END IF;
  RETURN NULL;
END
$bump_permission_version$;

DROP TRIGGER IF EXISTS bump_permission_version_roles ON public.roles;
CREATE TRIGGER bump_permission_version_roles AFTER INSERT OR UPDATE OR DELETE ON public.roles
  FOR EACH STATEMENT EXECUTE FUNCTION public.bump_permission_version();
DROP TRIGGER IF EXISTS bump_permission_version_role_permissions ON public.role_permissions;
CREATE TRIGGER bump_permission_version_role_permissions AFTER INSERT OR UPDATE OR DELETE ON public.role_permissions
  FOR EACH ROW EXECUTE FUNCTION public.bump_permission_version();
DROP TRIGGER IF EXISTS bump_permission_version_user_roles ON public.user_roles;
CREATE TRIGGER bump_permission_version_user_roles AFTER INSERT OR UPDATE OR DELETE ON public.user_roles
  FOR EACH STATEMENT EXECUTE FUNCTION public.bump_permission_version();

-- 系統角色保護：super_admin 不能停用、不能刪除、不能拿掉權限（§8）
CREATE OR REPLACE FUNCTION public.guard_system_role()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $guard_system_role$
BEGIN
  IF TG_TABLE_NAME = 'roles' THEN
    IF TG_OP = 'DELETE' AND OLD.is_system THEN RAISE EXCEPTION '系統角色不可刪除'; END IF;
    IF TG_OP = 'UPDATE' AND OLD.is_system AND NEW.is_active = false THEN RAISE EXCEPTION '系統角色不可停用'; END IF;
    RETURN COALESCE(NEW, OLD);
  END IF;
  IF TG_TABLE_NAME = 'role_permissions' AND TG_OP = 'DELETE' THEN
    IF EXISTS (SELECT 1 FROM public.roles WHERE id = OLD.role_id AND is_system) THEN RAISE EXCEPTION '系統角色的權限不可移除'; END IF;
  END IF;
  RETURN COALESCE(NEW, OLD);
END
$guard_system_role$;
DROP TRIGGER IF EXISTS guard_system_role_roles ON public.roles;
CREATE TRIGGER guard_system_role_roles BEFORE UPDATE OR DELETE ON public.roles FOR EACH ROW EXECUTE FUNCTION public.guard_system_role();
DROP TRIGGER IF EXISTS guard_system_role_perms ON public.role_permissions;
CREATE TRIGGER guard_system_role_perms BEFORE DELETE ON public.role_permissions FOR EACH ROW EXECUTE FUNCTION public.guard_system_role();

-- 最後管理者保護（§39）：不能把系統唯一一位「能管角色與帳號」的啟用帳號停權。
-- 停權是前端直接 UPDATE admin_profiles（RLS：account.edit），所以防線要在資料庫；主帳號另有 guard 不可停權。
CREATE OR REPLACE FUNCTION public.guard_last_admin()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $guard_last_admin$
DECLARE
  v_owner UUID := (SELECT s.primary_admin_id FROM public.settings s LIMIT 1);
BEGIN
  IF OLD.status = 'active' AND NEW.status <> 'active' THEN
    IF NEW.id = v_owner THEN RAISE EXCEPTION '主帳號不能被停權'; END IF;
    IF NOT EXISTS (
      SELECT 1 FROM public.admin_profiles p
      WHERE p.id <> NEW.id AND p.status = 'active'
        AND public.has_permission_for(p.id, 'role.manage') AND public.has_permission_for(p.id, 'account.edit')
    ) THEN
      RAISE EXCEPTION '這是系統唯一能管理角色與帳號的管理員，不能停權';
    END IF;
  END IF;
  RETURN NEW;
END
$guard_last_admin$;
DROP TRIGGER IF EXISTS guard_last_admin_trg ON public.admin_profiles;
CREATE TRIGGER guard_last_admin_trg BEFORE UPDATE OF status ON public.admin_profiles FOR EACH ROW EXECUTE FUNCTION public.guard_last_admin();

-- 一次性搬遷（§75 Phase 2）：還沒有任何角色的既有帳號依舊角色指派範本角色；主帳號給 super_admin。
-- 可重複執行：已經有角色的人不動。
DO $migrate_roles$
DECLARE
  prof RECORD;
  v_role_id UUID;
  v_owner UUID := (SELECT s.primary_admin_id FROM public.settings s LIMIT 1);
BEGIN
  FOR prof IN SELECT id, role FROM public.admin_profiles LOOP
    IF EXISTS (SELECT 1 FROM public.user_roles WHERE user_id = prof.id) THEN CONTINUE; END IF;
    IF prof.id = v_owner THEN
      SELECT id INTO v_role_id FROM public.roles WHERE code = 'super_admin';
    ELSE
      SELECT id INTO v_role_id FROM public.roles WHERE code = CASE prof.role WHEN 'admin' THEN 'sys_admin' WHEN 'staff' THEN 'staff' WHEN 'viewer' THEN 'viewer' ELSE 'viewer' END;
    END IF;
    IF v_role_id IS NOT NULL THEN
      INSERT INTO public.user_roles (user_id, role_id) VALUES (prof.id, v_role_id) ON CONFLICT DO NOTHING;
    END IF;
  END LOOP;
END
$migrate_roles$;

-- 9.8 依權限套用 RLS 政策（權限管理 V2 §34）。
-- 每張表宣告四個動作各需要哪些權限（任一個即可，逗號分隔）；特殊值：
--   ANY   ＝任何已啟用且過 2FA 的帳號（can_view()）
--   OWNER ＝主帳號（is_owner()）
--   NONE  ＝前端完全不能做（只有 service role 的 Functions 能做）
-- 用迴圈而不是逐表手寫 CREATE POLICY：近 40 張表逐條寫容易漏掉一張（漏掉的那張就是資料外洩的破口）。
-- 每次執行都先把該表所有既有政策清掉再重建，所以可以重複執行，也會確實移除舊版政策——
-- PostgreSQL 的 permissive 政策是 OR 關係，舊政策只要留著一條，新的限制就完全失效。
-- 沒列在這裡的表格＝沒有政策＝前端全部拒絕（default deny）。
DO $rls$
DECLARE
  spec RECORD;
  pol RECORD;
  -- 把 'a.b,c.d' 轉成 (has_permission('a.b') OR has_permission('c.d'))
  perm_expr TEXT;
BEGIN
  FOR spec IN
    SELECT * FROM (VALUES
      -- 表格,                              查看,                                              新增,                                   修改,                                                                                      刪除
      -- 機密／系統控制
      -- settings 與 line_channels 的列裡就有 API 金鑰／LINE 權杖，RLS 擋不了欄位：讀整列＝看得到密鑰。
      -- 所以讀取門檻是「能改」或「能看密鑰」的權限，純 *.view 讀不到整列（設定頁因此需要 manage 才開得起來，見 registry 說明）。
      ('settings',                          'system.manage,ai_setting.manage,integration.manage,ai_setting.secret.view,integration.secret.view', 'NONE', 'system.manage,ai_setting.manage,integration.manage', 'NONE'),
      ('line_channels',                     'integration.manage,integration.secret.view',      'integration.manage',                   'integration.manage',                                                                       'integration.manage'),
      ('scheduled_tasks',                   'automation.view',                                 'automation.manage',                    'automation.manage',                                                                        'automation.manage'),
      -- 操作紀錄：任何帳號都能寫自己的異動（以前只有管理員能寫，客服的操作等於沒留痕），但只有稽核權限能讀
      ('operation_logs',                    'audit.view,error_log.view',                       'ANY',                                  'NONE',                                                                                     'NONE'),
      ('processed_events',                  'NONE',                                            'NONE',                                 'NONE',                                                                                     'NONE'),
      ('admin_invitations',                 'account.view',                                    'account.invite',                       'account.invite',                                                                           'account.invite'),
      -- 設定類：所有人可讀（客服要看得到房型與價格才能回答客人），改動看各自的權限
      ('room_types',                        'ANY', 'inventory.manage,pricing.manage', 'inventory.manage,pricing.manage', 'inventory.manage'),
      ('room_pricing',                      'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('room_extra_person_pricing',         'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('room_capacity_pricing',             'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('special_prices',                    'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('whole_house_packages',              'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('whole_house_package_pricing',       'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('whole_house_package_rooms',         'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('whole_house_extra_person_rules',    'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('promotions',                        'ANY', 'pricing.manage', 'pricing.manage', 'pricing.manage'),
      ('booking_date_ranges',               'ANY', 'calendar.manage,pricing.manage', 'calendar.manage,pricing.manage', 'calendar.manage,pricing.manage'),
      ('knowledge_base_items',              'ANY', 'knowledge.manage', 'knowledge.manage', 'knowledge.manage'),
      ('booking_flows',                     'ANY', 'flow.manage', 'flow.manage', 'flow.manage'),
      ('booking_flow_steps',                'ANY', 'flow.manage', 'flow.manage', 'flow.manage'),
      ('message_variables',                 'ANY', 'system.manage', 'system.manage', 'system.manage'),
      ('linen_items',                       'ANY', 'housekeeping.manage', 'housekeeping.manage', 'housekeeping.manage'),
      ('room_type_linen_defaults',          'ANY', 'housekeeping.manage', 'housekeeping.manage', 'housekeeping.manage'),
      ('ota_channels',                      'ANY', 'integration.manage', 'integration.manage', 'integration.manage'),
      -- 隔離是撞期查核的結果，歸在「覆寫檔期衝突」那個權限底下——會做這件事的人就是在處理撞期的人。
      -- 刪除不開放：解除隔離是把 released_at 寫進去（UPDATE），留著紀錄才查得到曾經隔離過什麼。
      ('ota_ignored_ranges',                'booking.view', 'booking.override_conflict', 'booking.override_conflict', 'NONE'),
      ('notification_recipient_groups',     'ANY', 'integration.manage', 'integration.manage', 'integration.manage'),
      ('line_groups',                       'ANY', 'integration.manage', 'integration.manage', 'integration.manage'),
      ('line_group_members',                'ANY', 'integration.manage', 'integration.manage', 'integration.manage'),
      -- 營運類：依動作分開，取消／推進／退款都是 UPDATE，狀態機的細部規則在程式裡（授權 ≠ 業務規則，§67）
      ('bookings',                          'booking.view', 'booking.create', 'booking.edit,booking.payment.verify,booking.cancel,booking.refund.process,booking.override_conflict,booking.linen.manage,booking.checkin_password.manage,booking.room_check', 'booking.delete'),
      ('booking_rooms',                     'booking.view', 'booking.create,booking.edit,booking.linen.manage', 'booking.create,booking.edit,booking.linen.manage', 'booking.create,booking.edit,booking.linen.manage'),
      ('booking_room_nights',               'booking.view', 'booking.create,booking.edit', 'booking.create,booking.edit', 'booking.create,booking.edit'),
      ('booking_linen_usage',               'booking.view', 'booking.create,booking.edit,booking.linen.manage', 'booking.create,booking.edit,booking.linen.manage', 'booking.create,booking.edit,booking.linen.manage'),
      -- 追加款：前端只讀，寫入一律走 booking-process function（字母配發、已付不能改、勾已付限會計都在那裡檢查）
      ('booking_extra_charges',             'booking.view', 'NONE', 'NONE', 'NONE'),
      ('booking_stage_actions',             'booking.view', 'booking.edit,booking.payment.verify,booking.refund.process,booking.linen.manage,booking.checkin_password.manage,booking.room_check', 'booking.edit,booking.payment.verify,booking.refund.process,booking.linen.manage,booking.checkin_password.manage,booking.room_check', 'NONE'),
      ('user_states',                       'customer.view,service.view,marketing.view', 'customer.edit,service.handover', 'customer.edit,service.handover', 'OWNER'),
      ('conversations',                     'service.view,customer.view', 'NONE', 'NONE', 'OWNER'),
      ('handover_logs',                     'service.view,customer.view', 'service.handover', 'service.handover', 'OWNER'),
      -- 訊息範本本身不是機密，讀取不設權限：會計確認款項、房務發入住密碼時都要在「訂單處理」挑範本通知客人，
      -- 以前讀取要 marketing.view，沒有行銷權限的人打開通知對話框範本清單是空的。改範本仍然要 manage 權限。
      ('custom_message_templates',          'ANY', 'marketing.template.manage', 'marketing.template.manage', 'marketing.template.manage'),
      ('consumables',                       'housekeeping.view', 'housekeeping.manage', 'housekeeping.manage', 'housekeeping.manage'),
      ('consumable_spaces',                 'housekeeping.view', 'housekeeping.manage', 'housekeeping.manage', 'housekeeping.manage'),
      -- 權限表本身：角色名稱與權限目錄不是機密（側欄、邀請對話框都要用），寫入一律走 Functions
      ('roles',                             'ANY', 'NONE', 'NONE', 'NONE'),
      ('permissions',                       'ANY', 'NONE', 'NONE', 'NONE'),
      ('role_permissions',                  'ANY', 'NONE', 'NONE', 'NONE'),
      ('user_roles',                        'account.view,role.view', 'NONE', 'NONE', 'NONE'),
      ('role_permission_scopes',            'NONE', 'NONE', 'NONE', 'NONE'),
      -- 帳號：讀自己那一列另外有政策（見下方）；新增／刪除只由 Functions 做
      ('admin_profiles',                    'account.view', 'NONE', 'account.edit,role.assign', 'NONE'),
      ('mfa_login_attempts',                'NONE', 'NONE', 'NONE', 'NONE')
    ) AS t(tbl, sel, ins, upd, del)
  LOOP
    IF to_regclass('public.' || quote_ident(spec.tbl)) IS NULL THEN
      CONTINUE; -- 表格不存在就跳過，讓腳本在不同版本的資料庫上都能跑完
    END IF;

    FOR pol IN SELECT policyname FROM pg_policies WHERE schemaname = 'public' AND tablename = spec.tbl LOOP
      EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', pol.policyname, spec.tbl);
    END LOOP;
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', spec.tbl);

    -- SELECT
    IF spec.sel <> 'NONE' THEN
      perm_expr := CASE spec.sel WHEN 'ANY' THEN 'public.can_view()' WHEN 'OWNER' THEN 'public.is_owner()'
        ELSE '(' || (SELECT string_agg('public.has_permission(' || quote_literal(trim(c)) || ')', ' OR ') FROM unnest(string_to_array(spec.sel, ',')) AS c) || ')' END;
      EXECUTE format('CREATE POLICY "perm_select" ON public.%I FOR SELECT USING (%s)', spec.tbl, perm_expr);
    END IF;
    -- INSERT
    IF spec.ins <> 'NONE' THEN
      perm_expr := CASE spec.ins WHEN 'ANY' THEN 'public.can_view()' WHEN 'OWNER' THEN 'public.is_owner()'
        ELSE '(' || (SELECT string_agg('public.has_permission(' || quote_literal(trim(c)) || ')', ' OR ') FROM unnest(string_to_array(spec.ins, ',')) AS c) || ')' END;
      EXECUTE format('CREATE POLICY "perm_insert" ON public.%I FOR INSERT WITH CHECK (%s)', spec.tbl, perm_expr);
    END IF;
    -- UPDATE
    IF spec.upd <> 'NONE' THEN
      perm_expr := CASE spec.upd WHEN 'ANY' THEN 'public.can_view()' WHEN 'OWNER' THEN 'public.is_owner()'
        ELSE '(' || (SELECT string_agg('public.has_permission(' || quote_literal(trim(c)) || ')', ' OR ') FROM unnest(string_to_array(spec.upd, ',')) AS c) || ')' END;
      EXECUTE format('CREATE POLICY "perm_update" ON public.%I FOR UPDATE USING (%s) WITH CHECK (%s)', spec.tbl, perm_expr, perm_expr);
    END IF;
    -- DELETE
    IF spec.del <> 'NONE' THEN
      perm_expr := CASE spec.del WHEN 'ANY' THEN 'public.can_view()' WHEN 'OWNER' THEN 'public.is_owner()'
        ELSE '(' || (SELECT string_agg('public.has_permission(' || quote_literal(trim(c)) || ')', ' OR ') FROM unnest(string_to_array(spec.del, ',')) AS c) || ')' END;
      EXECUTE format('CREATE POLICY "perm_delete" ON public.%I FOR DELETE USING (%s)', spec.tbl, perm_expr);
    END IF;
  END LOOP;
END
$rls$;

-- admin_profiles 另外補「讀自己那一列」，而且刻意不要求 aal2：使用者剛通過 Google 驗證、還沒綁 2FA 時
-- 是 aal1，前端必須讀得到自己的 status 才知道該把他導去綁定頁還是驗證頁。
CREATE POLICY "read_own_profile" ON public.admin_profiles FOR SELECT USING (id = auth.uid());
-- user_roles 也讓使用者讀自己的（角色頁「有效權限」與側欄顯示角色名用）
CREATE POLICY "read_own_roles" ON public.user_roles FOR SELECT USING (user_id = auth.uid());

-- ------------------------------------------------------------------
-- 營運用設定的唯讀視圖。
--
-- settings 整張表是 admin_only（裡面有 OpenAI／Gemini 金鑰與 LINE 權杖），但客服在
-- 「訂單管理」建立訂單時需要讀得到保證金與訂金比例，在「行事曆」需要讀得到旺季級距。
-- 在此之前那些查詢對客服一律回空值，程式就靜靜落回寫死的預設（3000 元／30%）——
-- 老闆改過金額的話，客服開出來的單金額是錯的，而且完全沒有錯誤訊息。
--
-- 解法是只把「不敏感的欄位」開一個視圖出來。視圖預設是 security definer，
-- 讀取時不會套用 settings 自己的 RLS，所以要在 WHERE 自己補上門檻：
-- can_view() 代表帳號已啟用且本次登入通過 2FA。
-- 新增欄位到這裡之前請先確認它不是機密——這個視圖所有已登入角色都讀得到。
-- ------------------------------------------------------------------
CREATE OR REPLACE VIEW public.operational_settings AS
  SELECT
    s.id,
    s.whole_house_security_deposit,
    s.deposit_percent,
    s.peak_season_weekday_tier,
    -- 各關卡預設通知範本（只是範本 id 對照表），訂單處理的通知對話框用它帶入這一關的預設範本
    s.stage_templates
  FROM public.settings s
  WHERE public.can_view();

REVOKE ALL ON public.operational_settings FROM anon;
GRANT SELECT ON public.operational_settings TO authenticated;

-- admin_profiles／user_roles 的政策由上面 9.8 的迴圈建立（含讀自己那一列）。

-- mfa_login_attempts 只由後端以 service role 讀寫，前端完全不需要碰。
-- 不建立任何政策＝除了 service role 之外誰都存取不到（RLS 預設拒絕）。

-- 10. 初始資料
INSERT INTO public.settings (id) SELECT gen_random_uuid() WHERE NOT EXISTS (SELECT 1 FROM public.settings);

-- 11. 儲存空間權限 (Storage)：知識庫檔案上傳用
INSERT INTO storage.buckets (id, name, public) VALUES ('knowledge_base', 'knowledge_base', true) ON CONFLICT (id) DO NOTHING;

-- 讀取維持公開：bucket 本身是 public，AI 讀知識庫檔案時走的是公開網址，不帶登入身分。
DROP POLICY IF EXISTS "Allow Public Select" ON storage.objects;
CREATE POLICY "Allow Public Select" ON storage.objects FOR SELECT TO public USING (bucket_id = 'knowledge_base');
-- 上傳／覆寫／刪除限管理員：知識庫內容會直接影響 AI 對客人的回答，屬於設定類而非日常營運，
-- 跟 knowledge_base_items 資料表的權限分層保持一致（否則檔案這條路會變成繞過表格權限的破口）。
DROP POLICY IF EXISTS "Allow Auth Insert" ON storage.objects;
CREATE POLICY "Allow Auth Insert" ON storage.objects FOR INSERT TO authenticated WITH CHECK (bucket_id = 'knowledge_base' AND public.has_permission('knowledge.manage'));
DROP POLICY IF EXISTS "Allow Auth Update" ON storage.objects;
CREATE POLICY "Allow Auth Update" ON storage.objects FOR UPDATE TO authenticated USING (bucket_id = 'knowledge_base' AND public.has_permission('knowledge.manage'));
DROP POLICY IF EXISTS "Allow Auth Delete" ON storage.objects;
CREATE POLICY "Allow Auth Delete" ON storage.objects FOR DELETE TO authenticated USING (bucket_id = 'knowledge_base' AND public.has_permission('knowledge.manage'));

-- ========================================================================
-- 12. 既有資料補正
-- 這一節動的是「資料」不是「結構」，所以放在最後——上面所有表格與欄位都建好之後才執行。
-- 全新專案執行到這裡時資料表還是空的，這些語句只會影響 0 筆、不會出錯；
-- 既有專案重新執行整份腳本時才會實際補到資料。每一段都必須可重複執行不重複套用。
-- ========================================================================

-- 12.1 幫「報價訂房」類型的流程補上常見問法的觸發關鍵字，避免客人問「還有空房嗎」
-- 「一晚多少錢」這類問題時，繞過自動報價流程、掉進知識庫拿到一句「請提供資訊」
-- 卻沒有真的進入自動算價（知識庫 FAQ 只當備援，不會記住客人接下來回的日期/人數）。
--
-- 只針對啟用中、類型是「報價訂房」(flow_type='quote') 的流程加關鍵字，用 IN 比對
-- （客人句子裡出現就觸發），已經存在的關鍵字不會重複加。可重複執行不會出錯。
--
-- 關鍵字選字說明（避免跟其他常見問題誤觸發）：
--   有空房 / 還有房：對應「有空房嗎」「還有房間嗎」，避免用單獨的「房間」兩字，
--     因為「房間」也會出現在「房間設備壞了」「房間會打掃嗎」這類完全不相關的問題裡。
--   房價 / 多少錢：對應「房價多少」「一晚多少錢」，避免用單獨的「多少」，理由同上。
-- 執行完後建議自己到「LINE 自定訊息流程」頁打開這個流程看一下，確認關鍵字符合預期、
-- 也沒有跟其他流程重疊（存檔時後台會自動提醒重疊，但這裡是直接改資料庫、不會經過那個提醒）。
UPDATE public.booking_flows
SET
  trigger_rules = trigger_rules || COALESCE((
    SELECT jsonb_agg(jsonb_build_object('keyword', k, 'match', 'contains'))
    FROM unnest(ARRAY['有空房', '還有房', '房價', '多少錢']) AS k
    WHERE NOT EXISTS (
      SELECT 1 FROM jsonb_array_elements(trigger_rules) existing
      WHERE existing->>'keyword' = k
    )
  ), '[]'::jsonb),
  updated_at = now()
WHERE flow_type = 'quote' AND is_active = true;

-- 執行後查詢確認結果：
-- SELECT name, trigger_rules FROM public.booking_flows WHERE flow_type = 'quote' AND is_active = true;

-- 12.2 把既有的自家訂單補成「包棟」。
--
-- 成因：line-webhook.ts 的 finishBookingFlow() 以前把 whole_house 寫死成 false，所以
-- LINE 自動報價成立的訂單一律是非包棟。這個欄位的語意是「押金要用包棟押金，而不是各房押金
-- 加總」，而民宿的預設經營方式就是包棟——舊資料裡的 false 全部是程式寫死造成的，不是誰真的
-- 決定過要單賣個別房間，所以整批補成 true。程式已改成一律寫 true。
--
-- 只補 booking_source = 'direct'（LINE 訂房流程與後台人工建單）。第三方平台匯入的訂單不能碰：
-- 綁定特定房型的 OTA 頻道會刻意寫 false（見 syncOneOtaChannel 的 whole_house: !channel.room_type_id），
-- 那是「這筆只佔某一間房」的正確資訊，改成 true 會讓它被當成整棟訂單。
--
-- 只往 false → true 補，可重複執行；之後客服在「訂單管理」手動取消勾選的訂單，
-- 重跑這份腳本會被改回 true，真的有單賣個別房間的需求時要留意這一點。
UPDATE public.bookings
SET whole_house = true
WHERE COALESCE(whole_house, false) = false
  AND booking_source = 'direct';

-- 執行後查詢確認結果：
-- SELECT order_number, whole_house, room_type_label FROM public.bookings ORDER BY created_at DESC LIMIT 20;

-- 12.3 既有安裝補上「押金」變數。
--
-- 成因：上面 8.4 的預設變數清單漏了 security_deposit（有訂金、尾款、總金額，就是沒有押金），
-- 所以範本編輯器的「費用資訊」區一直少一個押金可以插入。清單本身已補上，但那段 INSERT 的條件
-- 是「整張表是空的才種」（刻意的，避免管理員刪掉的變數每次重跑腳本都復活），既有安裝不會生效，
-- 要在這裡單獨補。
--
-- 只在「目前沒有任何變數指向 security_deposit」時才補，已經自己建過的（不管取什麼名字）不會多一筆。
-- 跟 12.2 一樣有這個性質：之後若在「訊息變數資料維護」把押金刪掉，重跑這份腳本會被補回來。
INSERT INTO public.message_variables (variable_name, source, field_key, display_order)
SELECT '押金', 'booking', 'security_deposit',
       COALESCE((SELECT MAX(display_order) FROM public.message_variables), 0) + 1
WHERE NOT EXISTS (SELECT 1 FROM public.message_variables WHERE field_key = 'security_deposit')
ON CONFLICT (variable_name) DO NOTHING;

-- 執行後查詢確認結果：
-- SELECT variable_name, source, field_key, display_order FROM public.message_variables ORDER BY display_order;

-- 洗滌單簡稱：發給洗滌廠的訊息裡要顯示的短名稱（例如「床包(中)紅線」）。
-- linen_items 原本的 category＋spec 是給成本計算與後台辨識用的完整名稱（例如
-- 「床包－平紋貢緞床包-5x6.2尺-高28cm紅線」），直接貼進洗滌單會又長又難讀。
-- 留空時洗滌訊息會退回顯示完整名稱，所以不填也不會出錯。
ALTER TABLE public.linen_items ADD COLUMN IF NOT EXISTS short_name TEXT NOT NULL DEFAULT '';

-- LINE 的多人聊天有兩種：group（群組，有名稱）與 room（多人聊天室，沒有名稱）。
-- 兩者都記在 line_groups，用這一欄區分，後台才知道那筆沒有名稱是正常的、不是抓失敗。
ALTER TABLE public.line_groups ADD COLUMN IF NOT EXISTS chat_type TEXT NOT NULL DEFAULT 'group';
