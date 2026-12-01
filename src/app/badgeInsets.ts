// Netlify 在每一頁右下角疊了一顆「Powered by Netlify」標章（Free 方案關不掉，由 Netlify 在伺服器端
// 加進網頁，網站自己的 CSS 也碰不到它）。固定在畫面底部的按鈕要讓開它，不然手機上會被擋住點不到。
//
// 做法是「我們讓位」，不是藏標章：
//   手機：整條底部工具列、浮動按鈕往上推，按鈕落在標章上方
//   桌機：底部工具列右側留空，按鈕往左讓開（工具列不用變高）
//   一般頁面：內容底部多留一段空白，捲到最底時分頁按鈕不會被蓋住
//
// 之後標章拿掉了（升級方案或在 Netlify 後台關閉），把下面兩個數字改成 0 即可，各處會一起恢復。
export const BADGE_RESERVE_BOTTOM = 64; // 標章高約 40px＋離底約 16px＋一點間距
export const BADGE_RESERVE_RIGHT = 232; // 標章寬約 200px＋離右約 16px＋一點間距

/** 固定在底部的整條工具列（儲存列、訂單詳情操作列）：放在原本的 px／py 之後，覆蓋右側與底部內距。 */
export const bottomBarInsetSx = {
  pb: { xs: `${12 + BADGE_RESERVE_BOTTOM}px`, md: '12px' },
  pr: { xs: '12px', md: `${24 + BADGE_RESERVE_RIGHT}px` },
} as const;

/** 右下角的浮動按鈕：往上推到標章上方 */
export const FAB_BOTTOM = 16 + BADGE_RESERVE_BOTTOM;

/** 頁面內容底部多留的空白：捲到最底時，右下角的分頁按鈕不會被標章蓋住 */
export const PAGE_BOTTOM_RESERVE = BADGE_RESERVE_BOTTOM;
