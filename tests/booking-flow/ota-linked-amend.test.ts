// 第三方平台訂單（Agoda／Booking…）後台已連結客人的 LINE：客人在 LINE 問同一段日期時，不能說他自己的訂單
// 「已被其他客人預訂／訂滿了要排候補」。改問想補充什麼 → 下一句整句轉真人（開待人工＋通知客服），AI 照常回其他問題。
import { quoteFlowDeps, __quoteFlowTesting, flushPendingWrites, NEEDS_HUMAN_MARKER } from '../../netlify/functions/line-webhook';
import { __reset, __db } from './stubs/supabase';
import { __sent, Client } from './stubs/line';

const { runTurn, setActiveChannelId, continueBookingFlow, findLinkedOtaBooking, bookingSummaryBlock } = __quoteFlowTesting;
const { finishBookingFlow, confirmQuote } = quoteFlowDeps;

const checks: [string, boolean, string?][] = [];
const t = (name: string, ok: boolean, detail?: unknown) => checks.push([name, ok, ok ? undefined : JSON.stringify(detail)]);

const fields = [
  { key: 'checkin', label: '入住日期', quote_field: 'checkin_date' },
  { key: 'checkout', label: '退房日期', quote_field: 'checkout_date' },
  { key: 'headcount', label: '人數', quote_field: 'headcount' },
];
const flow = {
  id: 'flow1', name: 'AI報價', replyMode: 'ai', flowType: 'quote', triggerRules: [],
  quoteMessage: null, confirmMessage: null, incompleteMessage: null, completionMessage: null, notifyAgentOnComplete: false,
  foundMessage: null, notFoundMessage: null, takenMessage: null, remittanceReceivedMessage: null,
  steps: [{ step_order: 1, message_template: '請提供日期人數', fields }],
};
const settings = { active_ai: 'gpt', agent_user_ids: 'agent1', handover_notification_group_id: null };
const OTA = {
  id: 'ota1', channel_id: null, line_user_id: 'U1', status: 'external_synced', booking_source: 'agoda', order_number: 'AG123',
  checkin_date: '2027-02-02', checkout_date: '2027-02-04', headcount: 4, name: '王小明',
};

const seed = (extra: Record<string, any[]> = {}) => {
  __sent.length = 0;
  __reset({
    booking_flows: [], booking_flow_steps: [], conversations: [], message_variables: [], handover_logs: [], booking_room_nights: [],
    user_states: [{ channel_id: 'ch1', line_user_id: 'U1', nickname: '小明', booking_session: null }],
    booking_rooms: [],
    ...extra,
  });
  setActiveChannelId('ch1');
};
const savedSession = () => { try { return JSON.parse(__db.user_states[0].booking_session); } catch { return null; } };
const sent = () => ({
  replies: __sent.filter((s) => s.kind === 'reply' || s.to === 'U1').map((s) => s.text),
  agent: __sent.filter((s) => s.to === 'agent1').map((s) => s.text),
});

(async () => {
  // ===== 找得到「客人自己的」第三方訂單 =====
  seed({ bookings: [
    OTA,
    { ...OTA, id: 'ota-past', checkin_date: '2025-01-01', checkout_date: '2025-01-03' },
    { ...OTA, id: 'ota-other', line_user_id: 'U2' },
    { ...OTA, id: 'direct', status: 'reserved', booking_source: 'direct' },
  ] });
  let found = await findLinkedOtaBooking('U1', '2027-02-03', '2027-02-05');
  t('查詢｜日期重疊找得到，官方帳號欄位是空的也算', found?.id === 'ota1', found);
  found = await findLinkedOtaBooking('U1', '2027-03-01', '2027-03-02');
  t('查詢｜日期不重疊就不算（客人想另外訂別的日期照常報價）', found === null, found);
  found = await findLinkedOtaBooking('U2', '2027-02-02', '2027-02-04');
  t('查詢｜別人的第三方訂單不算是這位客人的', found?.id === 'ota-other' && found.line_user_id === 'U2', found);

  // ===== 訂房流程日期重疊：不報價、不說被訂走，改問要補充什麼 =====
  seed({ bookings: [OTA, { id: 'b1', channel_id: 'ch1', line_user_id: 'U1', status: 'inquiring' }] });
  await runTurn(async () => {
    await finishBookingFlow(
      new Client({}) as any, async (text: string) => { __sent.push({ to: 'tok', text, kind: 'reply' }); },
      settings, 'U1', '小明', flow as any, { checkin: '2027-02-02', checkout: '2027-02-03', headcount: '5' }, 'b1',
    );
  });
  await flushPendingWrites();
  let s = sent();
  t('報價｜回覆提到他自己的 Agoda 訂單並問要補充什麼', s.replies.length === 1 && s.replies[0].includes('Agoda') && s.replies[0].includes('補充'), s);
  t('報價｜不說訂滿、不排候補、不說被其他客人訂走', !/訂滿|候補|其他客人/.test(s.replies[0] || ''), s);
  t('報價｜這次開到一半的詢問單收掉', __db.bookings.find((b: any) => b.id === 'b1')?.status === 'cancelled');
  t('報價｜第三方訂單本身不動', __db.bookings.find((b: any) => b.id === 'ota1')?.status === 'external_synced');
  const session = savedSession();
  t('報價｜session 記著在等補充需求', session?.otaAmend?.bookingId === 'ota1', session);

  // ===== 客人回補充內容：整句轉真人 =====
  __sent.length = 0;
  let handled: boolean | undefined;
  await runTurn(async () => {
    handled = await continueBookingFlow(new Client({}) as any, { replyToken: 'tok' }, settings, 'U1', '小明', '想加一位大人，另外朋友也想多訂一間', session, false);
  });
  await flushPendingWrites();
  s = sent();
  t('補充｜回客人已轉專人', handled === true && s.replies.length === 1 && s.replies[0].includes('已請專人'), s);
  t('補充｜通知客服：平台、訂單編號、日期、需求原文', s.agent.length === 1 && ['Agoda', 'AG123', '2027/02/02', '想加一位大人'].every((k) => s.agent[0].includes(k)), s);
  const log = (__db.handover_logs || [])[0];
  t('補充｜開一筆待人工紀錄', log?.status === 'open' && log.triggered_keyword === '第三方訂單補充', __db.handover_logs);
  t('補充｜session 清掉，之後的訊息 AI 照常回', !savedSession(), savedSession());
  t('補充｜不切真人模式（AI 照常回其他問題）', !__db.user_states[0].is_human_mode);

  // ===== 確認訂房時才撞到自己的第三方訂單：不說「被其他客人預訂走了」 =====
  const quote = { roomNights: [{ date: '2027-02-02', roomTypeIds: ['r4a'] }] };
  const confirmSession = { flowId: 'flow1', stepIndex: 0, collected: {}, bookingId: 'b2', phase: 'awaiting_confirmation', quote, updatedAt: Date.now() };
  seed({
    bookings: [OTA, { id: 'b2', channel_id: 'ch1', line_user_id: 'U1', status: 'awaiting_deposit', checkin_date: '2027-02-02', checkout_date: '2027-02-03', whole_house: false }],
    booking_rooms: [{ booking_id: 'ota1', room_type_id: 'r4a' }],
  });
  await runTurn(async () => { await confirmQuote(new Client({}) as any, { replyToken: 'tok' }, settings, 'U1', '小明', confirmSession as any); });
  await flushPendingWrites();
  s = sent();
  t('確認｜撞到自己的第三方訂單 → 問要補充什麼', s.replies.length === 1 && s.replies[0].includes('補充') && !s.replies[0].includes('其他客人'), s);
  t('確認｜這張報價單收掉', __db.bookings.find((b: any) => b.id === 'b2')?.status === 'cancelled');

  seed({
    bookings: [
      { id: 'b2', channel_id: 'ch1', line_user_id: 'U1', status: 'awaiting_deposit', checkin_date: '2027-02-02', checkout_date: '2027-02-03', whole_house: false },
      { id: 'x', channel_id: 'ch1', line_user_id: 'U9', status: 'reserved', checkin_date: '2027-02-01', checkout_date: '2027-02-04' },
    ],
    booking_rooms: [{ booking_id: 'x', room_type_id: 'r4a' }],
  });
  await runTurn(async () => { await confirmQuote(new Client({}) as any, { replyToken: 'tok' }, settings, 'U1', '小明', confirmSession as any); });
  await flushPendingWrites();
  s = sent();
  t('確認｜真的被別的客人訂走時照舊告知', s.replies.length === 1 && s.replies[0].includes('其他客人'), s);

  // ===== AI 問答：知道這筆是他自己的第三方訂單，要改就轉真人 =====
  const block = bookingSummaryBlock({ linked_ota: OTA });
  t('AI｜沒有直接訂單時也帶出第三方訂單', block.includes('Agoda') && block.includes('2027-02-02') && block.includes('本人'), block);
  t('AI｜要改這筆訂單不答應、加需專人標記', block.includes(NEEDS_HUMAN_MARKER) && block.includes('不要報價') && block.includes('不要說房間已被別人預訂'), block);
  const both = bookingSummaryBlock({ order_number: 'D1', status: 'awaiting_deposit', linked_ota: OTA });
  t('AI｜跟最近一筆直接詢問並存', both.includes('Agoda') && both.includes('D1'), both);
  t('AI｜沒有第三方訂單時內容不變', !bookingSummaryBlock({ order_number: 'D1', linked_ota: null }).includes('Agoda'));

  let ok = true;
  for (const [k, v, dd] of checks) { console.log((v ? '✓ ' : '✗ ') + k + (dd ? `\n    ${dd.slice(0, 700)}` : '')); if (!v) ok = false; }
  console.log(`\n${checks.filter((x) => x[1]).length}/${checks.length} passed`);
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error('HARNESS CRASH', e); process.exit(2); });
