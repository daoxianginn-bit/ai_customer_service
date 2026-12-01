// Google 行事曆：LINE 訂房要收過訂金（已預定、待收尾款以後）才上行事曆；第三方平台與後台人工建單照舊。
import { syncsToGoogleCalendar, isLineBooking, OCCUPYING_STATUSES } from '../../src/lib/bookingStatus';

const checks: [string, boolean, string?][] = [];
const t = (name: string, ok: boolean, detail?: unknown) => checks.push([name, ok, ok ? undefined : JSON.stringify(detail)]);

const LINE = (status: string) => ({ status, booking_source: 'direct', line_user_id: 'U0123456789abcdef0123456789abcdef' });
const MANUAL = (status: string) => ({ status, booking_source: 'direct', line_user_id: '' });
const OTA = { status: 'external_synced', booking_source: 'airbnb', line_user_id: 'U0123456789abcdef0123456789abcdef' };

t('LINE 訂房的判斷：本地訂單＋有 LINE 聯絡人', isLineBooking(LINE('reserved')) && !isLineBooking(MANUAL('reserved')) && !isLineBooking(OTA));

for (const s of ['reserved', 'awaiting_balance', 'awaiting_checkin', 'checked_in', 'deposit_processing', 'completed']) {
  t(`LINE｜${s} 上行事曆`, syncsToGoogleCalendar(LINE(s)));
}
for (const s of ['awaiting_confirmation', 'pending_manual_conflict']) {
  t(`LINE｜${s}（還沒收訂金）不上行事曆`, !syncsToGoogleCalendar(LINE(s)));
}
for (const s of ['inquiring', 'awaiting_deposit', 'cancelled', 'awaiting_refund', 'refunded']) {
  t(`LINE｜${s} 不上行事曆`, !syncsToGoogleCalendar(LINE(s)));
}
t('人工建單（沒有 LINE）：待確認照舊上行事曆', syncsToGoogleCalendar(MANUAL('awaiting_confirmation')));
t('人工建單：取消的不上', !syncsToGoogleCalendar(MANUAL('cancelled')));
t('第三方平台訂單照舊上行事曆（連結了 LINE 聯絡人也一樣）', syncsToGoogleCalendar(OTA));
t('房間佔用規則沒變：待確認仍然算佔房', OCCUPYING_STATUSES.includes('awaiting_confirmation'));

let ok = true;
for (const [k, v, dd] of checks) { console.log((v ? '✓ ' : '✗ ') + k + (dd ? `\n    ${dd.slice(0, 700)}` : '')); if (!v) ok = false; }
console.log(`\n${checks.filter((x) => x[1]).length}/${checks.length} passed`);
process.exit(ok ? 0 : 1);
