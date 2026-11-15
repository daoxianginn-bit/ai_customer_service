// 系統自動發給客人的 LINE 訊息，第一行加上標籤（預設 <AI客服>），讓客人分得出是機器人還是真人在回。
// 開關與文字在後台「AI 引擎 → 自動回覆標籤」（settings.ai_reply_label_enabled / ai_reply_label）。
//
// 會加：AI 問答、訂房流程訊息、系統提示句（轉真人、處理中、逾時…）、排程與後台推播給客人的通知
//       （入住通知、候補通知、訂單處理「通知客人」、客製訊息發送）。
// 不加：客服工作台真人回覆、推播給客服／廠商／群組的內部通知。

export const DEFAULT_AI_REPLY_LABEL = '<AI客服>';

/** 目前生效的標籤；關閉或清空時回空字串。欄位還沒建（資料庫腳本還沒重跑）時視為開啟、用預設文字。 */
export function aiReplyLabel(settings: any): string {
  if (settings?.ai_reply_label_enabled === false) return '';
  const raw = settings?.ai_reply_label;
  return (typeof raw === 'string' ? raw : DEFAULT_AI_REPLY_LABEL).trim();
}

/** 標籤獨立一行放在最前面；已經有標籤的不重複加（同一段文字可能被送出與寫紀錄各套一次）。 */
export function withAiReplyLabel(text: string, settings: any): string {
  const label = aiReplyLabel(settings);
  if (!label || !text || text.startsWith(label)) return text;
  return `${label}\n${text}`;
}
