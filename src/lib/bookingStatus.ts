// ========================================================================
// 訂單狀態的單一定義來源：前端頁面（訂單管理、房況行事曆、客製訊息發送、客戶資料、排程管理）
// 跟後端 Netlify functions（line-webhook.ts、scheduled-tasks-run.ts）都從這裡取用，
// 避免各處清單/顏色/說明兜不起來。
//
// 2026-08 改版：從舊的 9 狀態改成 9 步驟主流程 + 3 步驟例外分支，新增「待確認」
// （客人已回報匯款、等客服核對）「入住中」「押金處理」「已處理」四個狀態，
// 讓「已收尾款」到「真正結案」之間的過程可以被追蹤，不再全部塞在同一個「已確認」裡。
//
// 舊值遷移（供理解 supabase_schema.sql 裡的搬遷邏輯，資料庫遷移完成後這兩個舊值不會再出現）：
//   quoted（已報價）  → 併入 inquiring（待報價）——待報價本來就涵蓋「還沒報價」跟
//                        「已報價、等客人決定」兩種情況，不需要獨立狀態。
//   confirmed（已確認）→ 改名 awaiting_checkin（待入住）——語意完全相同（已收尾款、
//                        等入住日到），只是新流程把「入住當天」「退房當天」拆成
//                        更細的 checked_in／deposit_processing 兩步，原本的「已確認」
//                        不再適合當作終點，改成入住前的等待狀態。
// ========================================================================

// V2 §21／§130：狀態的語意色調。UI 只用 Badge 呈現狀態，不整列上色；顏色數不超過五種。
//   neutral 灰（起點、結案）、info 藍（等待中、資訊性）、success 綠（已成立、進行順利）、
//   warning 琥珀（等人動手）、danger 紅（取消、退款、衝突）
export type StatusTone = 'neutral' | 'info' | 'success' | 'warning' | 'danger';

export interface BookingStatusOption {
  value: string;
  label: string;
  description: string;
  /** V2 的語意色調，MUI StatusBadge 用這個；badgeClassName 是舊 Tailwind 頁面用的，遷移完可移除 */
  tone: StatusTone;
  /** 終態：已處理、已取消、已退款。終態的訂單不再出現在待辦與提醒裡 */
  isFinal: boolean;
  badgeClassName: string;
  // 訂單清單整列的淡色底色＋左側色條，讓一整頁訂單不用逐列讀狀態標籤就能分辨進度。
  // 刻意只用 50/100 這種最淡的色階：底色要能襯托上面的文字，不是自己搶著被看見。
  // 色系跟 badgeClassName 對齊（同一個狀態在哪裡看都是同一個顏色），只有三個例外是依指定調整：
  // 待確認＝淡紅（要人工核對匯款，紅色代表「等你動手」）、待入住＝淡藍、已處理＝淡灰（結案、退居背景）。
  rowClassName: string;
  // 對應規格書裡的流程編號（1~9 主流程、20~22 例外分支），供畫面顯示「3.待確認」
  // 這種帶編號的呈現方式，跟客服原本習慣的編號對齊。系統專用狀態（pending_manual_conflict）
  // 沒有編號。
  code: number;
}

// 管理員可以在「訂單管理」手動選擇的狀態，依正常流程先後排序（1~9），
// 例外分支（取消/退款）緊接在後（20~22）。
export const BOOKING_STATUS_OPTIONS: BookingStatusOption[] = [
  { value: 'inquiring', tone: 'neutral', isFinal: false, label: '待報價', description: '客戶資訊都收集了，AI 尚未算出報價。', badgeClassName: 'bg-gray-100 text-gray-600', rowClassName: 'bg-slate-50 border-l-slate-300', code: 1 },
  { value: 'awaiting_deposit', tone: 'info', isFinal: false, label: '待預定', description: 'AI 已算出報價並送出，等待客戶回覆是否要預訂。', badgeClassName: 'bg-yellow-100 text-yellow-700', rowClassName: 'bg-yellow-50 border-l-yellow-400', code: 2 },
  { value: 'awaiting_confirmation', tone: 'warning', isFinal: false, label: '待確認', description: '客戶已回覆確認要預訂，等待客服核對匯款是否到帳。', badgeClassName: 'bg-amber-100 text-amber-700', rowClassName: 'bg-red-50 border-l-red-400', code: 3 },
  { value: 'reserved', tone: 'success', isFinal: false, label: '已預定', description: '已核對收到訂金，距離入住日還早。', badgeClassName: 'bg-purple-100 text-purple-700', rowClassName: 'bg-purple-50 border-l-purple-400', code: 4 },
  { value: 'awaiting_balance', tone: 'warning', isFinal: false, label: '待收尾款', description: '已收訂金、未收尾款，距離入住日剩 3 天內。', badgeClassName: 'bg-orange-100 text-orange-700', rowClassName: 'bg-orange-50 border-l-orange-400', code: 5 },
  { value: 'awaiting_checkin', tone: 'info', isFinal: false, label: '待入住', description: '已收尾款，等待入住日到來。', badgeClassName: 'bg-sky-100 text-sky-700', rowClassName: 'bg-sky-50 border-l-sky-400', code: 6 },
  { value: 'checked_in', tone: 'success', isFinal: false, label: '入住中', description: '入住當天，客人正在住宿期間。', badgeClassName: 'bg-teal-100 text-teal-700', rowClassName: 'bg-teal-50 border-l-teal-400', code: 7 },
  { value: 'deposit_processing', tone: 'warning', isFinal: false, label: '押金處理', description: '已退房，押金核對／退還處理中。', badgeClassName: 'bg-indigo-100 text-indigo-700', rowClassName: 'bg-indigo-50 border-l-indigo-400', code: 8 },
  { value: 'completed', tone: 'neutral', isFinal: true, label: '已處理', description: '押金已處理完畢，訂單結案。', badgeClassName: 'bg-green-100 text-green-700', rowClassName: 'bg-gray-50 border-l-gray-300', code: 9 },
  { value: 'cancelled', tone: 'danger', isFinal: true, label: '取消訂單', description: '客戶取消訂單，且沒有已收款項需要退還。', badgeClassName: 'bg-red-50 text-red-500', rowClassName: 'bg-gray-100 border-l-gray-400', code: 20 },
  { value: 'awaiting_refund', tone: 'danger', isFinal: false, label: '待退款', description: '客戶取消訂單，款項尚未退回。', badgeClassName: 'bg-red-100 text-red-600', rowClassName: 'bg-rose-100 border-l-rose-500', code: 21 },
  { value: 'refunded', tone: 'neutral', isFinal: true, label: '已退款', description: '客戶取消訂單，款項已經匯還給客戶。', badgeClassName: 'bg-gray-200 text-gray-600', rowClassName: 'bg-gray-100 border-l-gray-300', code: 22 },
];

// 系統專用狀態：不開放管理員在「訂單管理」下拉選單手動選這些狀態，只由系統自動寫入/清除。
export const SYSTEM_ONLY_STATUSES: BookingStatusOption[] = [
  {
    // LINE 自動訂房流程偵測到入住日期/房型跟其他訂單衝突時使用，需要人工核實空房狀況後改成其他狀態。
    value: 'pending_manual_conflict',
    tone: 'danger',
    isFinal: false,
    label: '待人工確認',
    description: '系統偵測到入住日期/房型跟其他訂單重疊，需要人工核實實際空房狀況。',
    badgeClassName: 'bg-red-100 text-red-700',
    // 比「待確認」的淡紅更深一階：這是系統攔下來的異常，要比常態的人工關卡更跳出來。
    rowClassName: 'bg-red-100 border-l-red-500',
    code: 0,
  },
  {
    // 第三方平台（Airbnb／Booking.com／Agoda／Trip）iCal 同步匯入時使用，代表這個日期範圍
    // 是從外部平台讀進來的既有訂單，不是透過本系統成立的，所以不走 1~9 的正常流程，
    // 也不開放手動選——要取消/修改一律要回到來源平台，這裡只是把日期擋起來避免撞期。
    value: 'external_synced',
    tone: 'info',
    isFinal: false,
    label: '外部平台已訂',
    description: '從第三方平台（Airbnb／Booking.com／Agoda／Trip）iCal 同步匯入的既有訂單，僅用來佔用日期避免雙重預訂，異動請回到來源平台操作。',
    badgeClassName: 'bg-slate-100 text-slate-600',
    rowClassName: 'bg-slate-100 border-l-slate-400',
    code: 0,
  },
];

export const ALL_BOOKING_STATUSES: BookingStatusOption[] = [...BOOKING_STATUS_OPTIONS, ...SYSTEM_ONLY_STATUSES];

/** V2 統一的狀態 metadata：label／tone／order／occupiesInventory／isFinal／description，各頁不要自己翻譯（§94）。 */
export function bookingStatusMeta(status?: string | null) {
  const found = ALL_BOOKING_STATUSES.find((s) => s.value === status);
  return {
    code: status || '',
    label: found?.label || status || '',
    tone: (found?.tone || 'neutral') as StatusTone,
    order: found?.code ?? null,
    occupiesInventory: OCCUPYING_STATUSES.includes(status || ''),
    isFinal: found?.isFinal ?? false,
    description: found?.description || '',
  };
}

export function bookingStatusLabel(status?: string | null): string {
  return ALL_BOOKING_STATUSES.find((s) => s.value === status)?.label || status || '';
}

export function bookingStatusDescription(status?: string | null): string {
  return ALL_BOOKING_STATUSES.find((s) => s.value === status)?.description || '';
}

export function bookingStatusBadgeClass(status?: string | null): string {
  return ALL_BOOKING_STATUSES.find((s) => s.value === status)?.badgeClassName || 'bg-gray-100 text-gray-600';
}

/** 訂單清單整列的淡色底色＋左側色條。認不得的狀態退回白底無色條，不要亂上色誤導。 */
export function bookingStatusRowClass(status?: string | null): string {
  return ALL_BOOKING_STATUSES.find((s) => s.value === status)?.rowClassName || 'bg-white border-l-transparent';
}

export function bookingStatusCode(status?: string | null): number | null {
  const found = ALL_BOOKING_STATUSES.find((s) => s.value === status);
  return found ? found.code : null;
}

// 房間已經鎖定、還沒進入取消/退款流程的狀態，供房況行事曆／檔期衝突檢查／OTA 匯出／
// Google 行事曆判斷「這個日期算不算被佔用」。
//
// 分界點是「客人有沒有明確表示要訂」：待報價／待預定都還只是報價階段（AI 算完價、等客人回
// 「是」），客人隨時可能不訂，房間不該因此鎖起來不讓別人訂。客人回「是」（待確認）以後才算數，
// 一路到已處理都算數（那段日期確實被住過）。
//
// 2026-08 改版曾一度把「待預定」也列進來（報價送出當下就轉待預定＝鎖房），結果是：每問一次價
// 就永久吃掉一組房間——「訂單自動取消」排程只清「待確認」且要有匯款期限，而匯款期限是客人回
// 「是」才寫入，所以停在「待預定」的訂單永遠不會自動釋放，連同一位客人重新詢問時都會被自己
// 上一筆報價擋住。改回不鎖房後，兩位客人有可能拿到同一批房的報價，先回「是」的人拿到，後回的
// 人會在確認階段被 checkBookingConflict 擋下並告知已被預訂。
export const OCCUPYING_STATUSES = [
  'awaiting_confirmation', 'reserved', 'awaiting_balance',
  'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed',
  'pending_manual_conflict', 'external_synced',
];

// 有日期、但房間還沒鎖定的狀態（報價階段）。房況行事曆要顯示這些訂單，讓管理員看得到
// 「有人在問這幾天」，但它們不參與任何「這天被佔用了嗎」的判斷——所以刻意跟
// OCCUPYING_STATUSES 分開，不要合併成同一份清單。
export const UNRESERVED_WITH_DATES_STATUSES = ['inquiring', 'awaiting_deposit'];

// 已經核對收過訂金（含）以後的狀態，供「客戶資料」頁判斷客戶是否已經「下訂」（而不只是詢問/報價）。
// 不含 awaiting_confirmation：客人「說」已經匯款了，但客服還沒核對到帳，還不能算數。
export const DEPOSIT_OR_LATER_STATUSES = ['reserved', 'awaiting_balance', 'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed'];

// 已經收齊尾款（含）以後的狀態，供房況行事曆／日曆訂閱判斷「尾款未收」警示要不要顯示。
export const BALANCE_PAID_STATUSES = ['awaiting_checkin', 'checked_in', 'deposit_processing', 'completed'];

// 選這個狀態時，「訂單管理」表單會要求填寫匯款末5碼才能儲存（前端表單驗證，不是資料庫層級限制）。
export const REQUIRES_REMIT_LAST5_STATUS = 'reserved';

// 選這個狀態時才能填寫「入住密碼」欄位（前端表單驗證），其餘狀態這個欄位鎖住不可編輯。
export const REQUIRES_CHECKIN_PASSWORD_STATUS = 'awaiting_checkin';
/**
 * 可以設定、而且存檔時會保留「入住密碼」的狀態：已預定 ~ 入住中。
 *
 * 這份清單同時是「房務能不能在訂單處理那一關設密碼」的依據，兩邊必須一致——
 * 不然房務在工作台設好的密碼，會在別人下一次編輯那張訂單存檔時被清成 null，而且沒有任何提示。
 *
 * 沒列在這裡的狀態（報價階段、取消、退款、退房之後）存檔時仍然清空：
 * 已經取消或已經結案的訂單不該留著大門密碼。
 */
export const CHECKIN_PASSWORD_STATUSES = [
  'reserved', 'awaiting_balance', 'awaiting_checkin', 'checked_in',
  // 第三方平台的客人一樣要門禁密碼。他們的狀態永遠是 external_synced，不含進來的話
  // 房務在工作台設好的密碼，會在別人下次編輯那張訂單存檔時被清成 null。
  'external_synced',
];

/**
 * 入住當天要上洗滌單的狀態：收過訂金、還沒退房的訂單，加上第三方平台的訂單。
 *
 * 必須涵蓋房務「洗滌清單」那一關開放填布巾數量的所有狀態（已預定～入住中，見 processStages）。
 * 尾款沒人勾掉的訂單會停在「待收尾款」度過入住日——它不會被轉成入住中，但客人照樣會來；
 * 只撈入住中的話，房務填好的布巾數量洗滌廠永遠收不到。
 */
export const LAUNDRY_SHEET_STATUSES = ['reserved', 'awaiting_balance', 'awaiting_checkin', 'checked_in', 'external_synced'];

/**
 * 推送到 Google 行事曆的訂單。
 *
 * LINE 訂房（本地訂單、有 LINE 聯絡人）要收過訂金才上行事曆：已預定、待收尾款以後
 * （DEPOSIT_OR_LATER_STATUSES）。待確認只是客人說要訂、錢還沒核對，常常最後沒匯款被自動取消；
 * 待人工確認是排不出房、還沒定案的單——這兩種放上行事曆，看行事曆排班備料的人會以為那幾天有客人。
 * 房間照樣算佔用（OCCUPYING_STATUSES 不變），只是不推到 Google。
 *
 * 第三方平台訂單、後台人工建的訂單（沒有 LINE 聯絡人）照舊：佔用中就推。
 */
export function isLineBooking(b: { booking_source?: string | null; line_user_id?: string | null; status?: string | null }): boolean {
  return (b.booking_source || 'direct') === 'direct' && b.status !== 'external_synced' && !!String(b.line_user_id || '').trim();
}
export function syncsToGoogleCalendar(b: { booking_source?: string | null; line_user_id?: string | null; status?: string | null }): boolean {
  if (!OCCUPYING_STATUSES.includes(b.status || '')) return false;
  return isLineBooking(b) ? DEPOSIT_OR_LATER_STATUSES.includes(b.status || '') : true;
}

// 訂單管理頁「訂單流程狀態」進度列用的 9 步驟正常流程，依序前進；取消/待退款/已退款/待人工確認
// 是例外流程，不在這個序列裡（flowStepIndex 對它們回傳 null，畫面上另外用例外樣式呈現，
// 不會出現在 1~9 的進度點上——這就是「4 已預定下一步可能走 5 待收尾款或 20 取消訂單」
// 的分支：取消永遠是獨立於進度列之外、隨時可選的動作，不需要進度列本身支援分支邏輯）。
export const FLOW_STEP_STATUSES = [
  'inquiring', 'awaiting_deposit', 'awaiting_confirmation', 'reserved', 'awaiting_balance',
  'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed',
];

export function flowStepIndex(status?: string | null): number | null {
  const idx = FLOW_STEP_STATUSES.indexOf(status || '');
  return idx === -1 ? null : idx + 1;
}

/** 正常流程裡的下一關；已經在最後一關（或根本不在流程序列上，例如已取消）回傳 null。 */
export function nextFlowStatus(status?: string | null): string | null {
  const idx = FLOW_STEP_STATUSES.indexOf(status || '');
  if (idx === -1 || idx >= FLOW_STEP_STATUSES.length - 1) return null;
  return FLOW_STEP_STATUSES[idx + 1];
}

// 「待我處理」：卡在這些狀態的訂單都在等人動手，系統自己不會把它們往前推。
//
// 正常流程 1~9 裡有三關是人工關卡：3 待確認（要核對匯款到帳）、5 待收尾款（要跟客人收尾款）、
// 8 押金處理（要核對並退還押金）。其餘關卡不是在等客人回覆（1、2），就是排程會自動推進
// （4→5、6→7）或本來就結案了（9），列進來只會讓「待我處理」變成一份看了也不知道要做什麼的清單。
export const MANUAL_ACTION_FLOW_STATUSES = ['awaiting_confirmation', 'awaiting_balance', 'deposit_processing'];

// 例外流程同樣要人工介入——這些狀態存在的目的就是叫人來看。跟上面分開列是因為它們不在
// 1~9 的進度列上（flowStepIndex 回傳 null），畫面上要用不同的樣式呈現。
export const MANUAL_ACTION_EXCEPTION_STATUSES = ['pending_manual_conflict', 'awaiting_refund'];

export const MANUAL_ACTION_STATUSES = [...MANUAL_ACTION_FLOW_STATUSES, ...MANUAL_ACTION_EXCEPTION_STATUSES];
