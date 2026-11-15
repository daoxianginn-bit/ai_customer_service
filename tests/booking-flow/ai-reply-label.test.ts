// 自動回覆標籤：系統自動發給客人的訊息第一行加 <AI客服>（可關、可改字），對話紀錄跟客人收到的一樣；
// 推播給客服的通知、廠商／團隊帳號的自動回覆不加。
import { __quoteFlowTesting, flushPendingWrites } from '../../netlify/functions/line-webhook';
import { __scheduledTaskTesting } from '../../netlify/functions/scheduled-tasks-run';
import { aiReplyLabel, withAiReplyLabel } from '../../src/lib/aiReplyLabel';
import { __reset, __db } from './stubs/supabase';
import { __sent, Client } from './stubs/line';

const { runTurn, processLineEvent, withCustomerLabels } = __quoteFlowTesting;
const { checkinNotice, taiwanTodayIso } = __scheduledTaskTesting;
const checks: [string, boolean, string?][] = [];
const t = (name: string, ok: boolean, detail?: unknown) => checks.push([name, ok, ok ? undefined : JSON.stringify(detail)]);

const CUSTOMER = 'U0123456789abcdef0123456789abcdef';
const AGENT = 'Uaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

async function chat(msg: string, labelSettings: Record<string, unknown>, channelRole = 'customer') {
  __sent.length = 0;
  __reset({
    booking_flows: [], booking_flow_steps: [], processed_events: [], knowledge_base_items: [], conversations: [], message_variables: [], room_types: [], handover_logs: [],
    user_states: [{ channel_id: 'ch1', line_user_id: CUSTOMER, nickname: '客人', booking_session: null, flow_lock_at: null }],
    line_channels: [], bookings: [],
  });
  // AI 關閉：回「稍後由專人回覆」並推播客服——一次就能看到「回給客人」與「推給客服」兩種
  const settings = { is_ai_enabled: false, ai_ignore_keywords: '', handover_keywords: '', agent_user_ids: AGENT, handover_notification_group_id: null, ...labelSettings };
  await runTurn(async () => {
    await processLineEvent(
      { type: 'message', message: { type: 'text', text: msg }, source: { type: 'user', userId: CUSTOMER }, replyToken: 'tok', webhookEventId: `evt-${Math.random()}` } as any,
      settings, withCustomerLabels(new Client({}) as any), { id: 'ch1', name: '測試帳號', role: channelRole } as any,
    );
  });
  await flushPendingWrites();
  return {
    toCustomer: __sent.filter((x) => x.kind === 'reply' || x.to === CUSTOMER).map((x) => x.text),
    toAgent: __sent.filter((x) => x.to === AGENT).map((x) => x.text),
    logged: (__db.conversations || []).filter((c: any) => c.direction === 'outbound').map((c: any) => c.content),
  };
}

(async () => {
  // ===== 標籤規則 =====
  t('規則｜預設 <AI客服> 獨立一行', withAiReplyLabel('您好', {}) === '<AI客服>\n您好');
  t('規則｜關閉就不加', withAiReplyLabel('您好', { ai_reply_label_enabled: false }) === '您好');
  t('規則｜文字清空等於不加', withAiReplyLabel('您好', { ai_reply_label: '  ' }) === '您好' && aiReplyLabel({ ai_reply_label: '' }) === '');
  t('規則｜可改字', withAiReplyLabel('您好', { ai_reply_label: '【AI 小幫手】' }) === '【AI 小幫手】\n您好');
  t('規則｜已經有標籤不重複加', withAiReplyLabel('<AI客服>\n您好', {}) === '<AI客服>\n您好');

  // ===== LINE 對話（webhook）=====
  let r = await chat('早餐幾點', {});
  t('對話｜回給客人的訊息第一行是 <AI客服>', r.toCustomer.length === 1 && r.toCustomer[0].startsWith('<AI客服>\n已收到您的訊息'), r);
  t('對話｜推給客服的通知不加標籤', r.toAgent.length >= 1 && r.toAgent.every((x) => !x.includes('<AI客服>')), r);
  t('對話｜對話紀錄跟客人收到的一樣（含標籤）', r.logged.length === 1 && r.logged[0] === r.toCustomer[0], r);

  r = await chat('早餐幾點', { ai_reply_label_enabled: false });
  t('對話｜後台關閉：客人收到與紀錄都不加', r.toCustomer[0]?.startsWith('已收到您的訊息') && r.logged[0] === r.toCustomer[0], r);

  r = await chat('早餐幾點', { ai_reply_label: '【AI 小幫手】' });
  t('對話｜後台改字：用新的文字', r.toCustomer[0]?.startsWith('【AI 小幫手】\n'), r);

  r = await chat('已備貨', {}, 'vendor');
  t('對話｜廠商帳號的「收到」回覆不加', r.toCustomer.length === 1 && r.toCustomer[0] === '收到，謝謝您的回覆！', r);

  // ===== 排程推播給客人（入住通知）=====
  const runNotice = async (labelSettings: Record<string, unknown>) => {
    __sent.length = 0;
    __reset({
      settings: [{ id: 's', ...labelSettings }],
      bookings: [{ id: 'b1', order_number: 'A001', name: '王先生', line_user_id: CUSTOMER, status: 'awaiting_checkin', checkin_date: taiwanTodayIso(), check_in_password: '1234' }],
      custom_message_templates: [{ id: 'tpl', body: '您好 [姓名]，入住密碼 [入住密碼]' }],
      line_channels: [{ id: 'ch', role: 'customer', is_active: true, display_order: 1, channel_access_token: 'tok', channel_secret: 's' }],
      message_variables: [{ variable_name: '姓名', source: 'booking', field_key: 'name', display_order: 1 }],
    });
    await checkinNotice({ template_id: 'tpl' }, { id: 's', ...labelSettings });
    return __sent.map((x) => x.text);
  };
  let sent = await runNotice({});
  t('排程｜入住通知第一行是 <AI客服>', sent.length === 1 && sent[0].startsWith('<AI客服>\n您好 王先生') && sent[0].includes('1234'), sent);
  sent = await runNotice({ ai_reply_label_enabled: false });
  t('排程｜關閉後入住通知不加', sent.length === 1 && sent[0].startsWith('您好 王先生'), sent);

  let ok = true;
  for (const [k, v, dd] of checks) { console.log((v ? '✓ ' : '✗ ') + k + (dd ? `\n    ${dd.slice(0, 700)}` : '')); if (!v) ok = false; }
  console.log(`\n${checks.filter((x) => x[1]).length}/${checks.length} passed`);
  process.exit(ok ? 0 : 1);
})().catch((e) => { console.error('HARNESS CRASH', e); process.exit(2); });
