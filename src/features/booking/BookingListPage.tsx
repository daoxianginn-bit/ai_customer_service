import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useNavigate, useSearchParams } from 'react-router-dom';
import {
  Accordion, AccordionDetails, AccordionSummary, Box, Button, Card, CardActionArea, CardContent, Chip, Drawer, IconButton, LinearProgress, MenuItem, Paper, Skeleton, Stack,
  TextField, Tooltip, Typography,
} from '@mui/material';
import { useSnackbar } from 'notistack';
import { ChevronDown, ChevronLeft, ChevronRight, ListFilter, Pencil, Plus, RefreshCw, RotateCcw, Rows, Search, Trash2 } from 'lucide-react';
import {
  BOOKING_STATUS_OPTIONS, SYSTEM_ONLY_STATUSES, FLOW_STEP_STATUSES, MANUAL_ACTION_FLOW_STATUSES, MANUAL_ACTION_STATUSES,
  bookingStatusLabel, nextFlowStatus,
} from '../../lib/bookingStatus';
import { formatMoney, formatShortDate } from '../../lib/format';
import { useBreakpoint } from '../../app/useBreakpoint';
import { Can, usePermission } from '../../app/Can';
import PageHeaderV2 from '../../components/ui-mui/PageHeaderV2';
import StatusBadge from '../../components/ui-mui/StatusBadge';
import { CustomerCell, DatesCell, ExtraUnpaidTag, MoneyCell, RoomCell, StatusCell, checkinHint, paymentState, rowRailSx, tableRailSx, tracksPayment } from './bookingListCells';
import DataTableMui, { type Column } from '../../components/ui-mui/DataTableMui';
import BatchActionBar from '../../components/ui-mui/BatchActionBar';
import ResultState from '../../components/ui-mui/ResultState';
import { useConfirm } from '../../components/ui-mui/ConfirmDialogProvider';
import {
  BOOKING_PAGE_SIZE, BOOKING_SORT_OPTIONS, DEFAULT_BOOKING_SORT, EMPTY_FILTERS, QUICK_VIEW_OPTIONS, bookingSourceLabel, fetchBooking, fetchRooms,
  fetchStatusCounts, listBookings, listQuoteBookings, showsQuoteSection, type BookingFilters, type BookingQuickView, type BookingRow, type BookingSort,
} from './bookingQueries';
import { deleteBooking, deleteBookings } from './bookingActions';
import BookingEditDialog from './BookingEditDialog';
import BatchCreateDialog from './BatchCreateDialog';
import AdvanceStatusDialog from './AdvanceStatusDialog';
import { FAB_BOTTOM } from '../../app/badgeInsets';

// ========================================================================
// 訂單列表（V2 §20–21、§101、§143）。
//
// 篩選條件全部放在網址（?view=manual&q=王&status=reserved&page=2），重新整理、分享連結、
// 從詳情頁按上一頁都會回到同一個檢視。狀態只用 Badge 呈現，整列不上色（§21）。
// 手機：表格轉卡片、篩選收進底部抽屜、主要操作固定右下。
//
// 資料查詢在 bookingQueries.ts、寫入在 bookingActions.ts，這個檔案只組畫面。
// ========================================================================

// 訂單清單自動刷新的間隔。LINE 自動成立的訂單會在客服沒有操作的情況下出現，
// 固定重新查詢才不會讓畫面停在半分鐘前的狀態。
const AUTO_REFRESH_MS = 30000;
const QUOTES_OPEN_KEY = 'bookings.quotesOpen';

const FILTER_STATUS_OPTIONS = [{ value: '', label: '全部狀態（不含已取消、報價中）' }, ...BOOKING_STATUS_OPTIONS, ...SYSTEM_ONLY_STATUSES];

const QUICK_VIEWS = new Set<string>(QUICK_VIEW_OPTIONS.map((o) => o.value));
const SORTS = new Set<string>(BOOKING_SORT_OPTIONS.map((o) => o.value));

function readFilters(params: URLSearchParams): BookingFilters & { page: number } {
  const view = params.get('view') || 'all';
  const sort = params.get('sort') || '';
  return {
    sort: (SORTS.has(sort) ? sort : DEFAULT_BOOKING_SORT) as BookingSort,
    keyword: params.get('q') || '',
    startDate: params.get('from') || '',
    endDate: params.get('to') || '',
    status: params.get('status') || '',
    roomType: params.get('room') || '',
    view: (QUICK_VIEWS.has(view) ? view : 'all') as BookingQuickView,
    page: Math.max(0, Number(params.get('page') || 0) || 0),
  };
}

function writeFilters(f: BookingFilters, page: number, keep: URLSearchParams): URLSearchParams {
  const next = new URLSearchParams();
  if (f.view !== 'all') next.set('view', f.view);
  if (f.keyword) next.set('q', f.keyword);
  if (f.startDate) next.set('from', f.startDate);
  if (f.endDate) next.set('to', f.endDate);
  if (f.status) next.set('status', f.status);
  if (f.roomType) next.set('room', f.roomType);
  if (f.sort && f.sort !== DEFAULT_BOOKING_SORT) next.set('sort', f.sort);
  if (page > 0) next.set('page', String(page));
  // 對話框深連結（?edit= / ?new=）不屬於篩選，原樣保留
  for (const k of ['edit', 'new']) if (keep.get(k)) next.set(k, keep.get(k)!);
  return next;
}

export default function BookingListPage() {
  const navigate = useNavigate();
  const { enqueueSnackbar } = useSnackbar();
  const confirm = useConfirm();
  const { isMobile, isWide } = useBreakpoint();
  const canDelete = usePermission('booking.delete');
  const canEdit = usePermission('booking.edit');
  const canAdvance = usePermission('booking.payment.verify');

  const [params, setParams] = useSearchParams();
  const urlState = useMemo(() => readFilters(params), [params]);
  // 篩選輸入框是「草稿」，按查詢才寫進網址並重新查；跟網址上生效中的條件分開存，
  // 否則每打一個字就重查一次資料庫。
  const [draft, setDraft] = useState<BookingFilters>(() => {
    const { page: _p, ...f } = readFilters(params);
    return f;
  });
  useEffect(() => {
    const { page: _p, ...f } = urlState;
    setDraft(f);
  }, [urlState]);

  const [rows, setRows] = useState<BookingRow[]>([]);
  const [loading, setLoading] = useState(true);
  const [loadError, setLoadError] = useState('');
  const [hasMore, setHasMore] = useState(false);
  const [statusCounts, setStatusCounts] = useState<Record<string, number>>({});
  const [roomOptions, setRoomOptions] = useState<string[]>([]);
  const [selectedIds, setSelectedIds] = useState<string[]>([]);
  const [filterOpen, setFilterOpen] = useState(false);
  // 下方「報價中」區塊（待報價、待預定）：自己的分頁；收合狀態記在這台瀏覽器
  const [quotes, setQuotes] = useState<{ rows: BookingRow[]; hasMore: boolean; total: number }>({ rows: [], hasMore: false, total: 0 });
  const [quotePage, setQuotePage] = useState(0);
  const [quotesOpen, setQuotesOpenState] = useState<boolean>(() => { try { return localStorage.getItem(QUOTES_OPEN_KEY) === '1'; } catch { return false; } });
  const setQuotesOpen = (open: boolean) => { setQuotesOpenState(open); try { localStorage.setItem(QUOTES_OPEN_KEY, open ? '1' : '0'); } catch { /* 存不了就算了 */ } };
  const quoteSection = showsQuoteSection(urlState);
  // 換了篩選條件，報價區塊回到第 1 頁
  useEffect(() => { setQuotePage(0); }, [urlState]);

  const [editing, setEditing] = useState<{ open: boolean; booking: BookingRow | null }>({ open: false, booking: null });
  const [advanceTarget, setAdvanceTarget] = useState<{ order: BookingRow; nextStatus: string } | null>(null);
  const [busyId, setBusyId] = useState<string | null>(null);

  const applyFilters = (f: BookingFilters, page = 0) => setParams(writeFilters(f, page, params));

  // opts.silent：每 30 秒自動刷新用。背景刷新不能表現得像使用者自己按了「查詢」——
  // 不顯示「載入中」、不清掉批次勾選。
  const load = useCallback(async (opts?: { silent?: boolean }) => {
    const silent = !!opts?.silent;
    if (!silent) { setLoading(true); setLoadError(''); }
    try {
      const { page, ...f } = urlState;
      const [list, counts, quoteList] = await Promise.all([
        listBookings(page, f),
        fetchStatusCounts(),
        showsQuoteSection(f) ? listQuoteBookings(quotePage, f) : Promise.resolve(null),
      ]);
      setRows(list.rows);
      setQuotes(quoteList || { rows: [], hasMore: false, total: 0 });
      setHasMore(list.hasMore);
      setStatusCounts(counts);
      if (!silent) setSelectedIds([]);
    } catch (err: any) {
      if (!silent) setLoadError(err.message || '載入失敗');
    } finally {
      if (!silent) setLoading(false);
    }
  }, [urlState, quotePage]);

  useEffect(() => { load(); }, [load]);
  useEffect(() => { fetchRooms().then((r) => setRoomOptions(r.map((x) => x.name))); }, []);

  // 用 ref 存「當下這一版的刷新動作」，setInterval 只負責固定時間呼叫它（避免依賴變動重設計時器）。
  const autoRefreshRef = useRef<() => void>(() => {});
  autoRefreshRef.current = () => {
    // 編輯視窗開著時不動：使用者正在改這張單，背景把底下的資料換掉只會造成混淆。
    if (editing.open || advanceTarget) return;
    if (typeof document !== 'undefined' && document.visibilityState !== 'visible') return;
    load({ silent: true });
  };
  useEffect(() => {
    const timer = setInterval(() => autoRefreshRef.current(), AUTO_REFRESH_MS);
    return () => clearInterval(timer);
  }, []);

  // 深連結：?new=1 開新增；?edit=<id> 開編輯（工作台、詳情頁都用這個進來）
  useEffect(() => {
    const editId = params.get('edit');
    if (params.get('new')) {
      setEditing({ open: true, booking: null });
    } else if (editId) {
      const local = rows.find((r) => r.id === editId);
      if (local) setEditing({ open: true, booking: local });
      else fetchBooking(editId).then((b) => { if (b) setEditing({ open: true, booking: b }); });
    }
    // rows 不列進依賴：只在網址參數變動時開，列表背景刷新不該重複開視窗
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [params.get('edit'), params.get('new')]);

  const closeDialog = () => {
    setEditing((e) => ({ ...e, open: false }));
    if (params.get('edit') || params.get('new')) {
      const next = new URLSearchParams(params);
      next.delete('edit');
      next.delete('new');
      setParams(next, { replace: true });
    }
  };

  const [batchOpen, setBatchOpen] = useState(false);

  const openNew = () => setEditing({ open: true, booking: null });
  const openEdit = (row: BookingRow) => setEditing({ open: true, booking: row });

  const onSaved = () => {
    closeDialog();
    enqueueSnackbar('訂單已儲存', { variant: 'success' });
    load({ silent: true });
  };

  const onAdvanced = () => {
    setAdvanceTarget(null);
    enqueueSnackbar('狀態已更新', { variant: 'success' });
    load({ silent: true });
  };

  const removeOne = async (row: BookingRow) => {
    const ok = await confirm({
      title: '刪除訂單',
      message: `確定要刪除訂單「${row.order_number || row.name || ''}」嗎？此操作無法復原，會連同房間與布巾用量一起刪除。`,
      confirmLabel: '刪除',
      danger: true,
    });
    if (!ok) return;
    setBusyId(row.id);
    try {
      await deleteBooking(row);
      enqueueSnackbar('訂單已刪除', { variant: 'success' });
      load({ silent: true });
    } catch (err: any) {
      enqueueSnackbar(`刪除失敗：${err.message}`, { variant: 'error' });
    } finally {
      setBusyId(null);
    }
  };

  const removeSelected = async () => {
    const targets = rows.filter((r) => selectedIds.includes(r.id));
    if (!targets.length) return;
    const ok = await confirm({
      title: `批次刪除 ${targets.length} 筆訂單`,
      message: `將刪除：${targets.map((r) => r.order_number || r.name || r.id).join('、')}。此操作無法復原。`,
      confirmLabel: '全部刪除',
      danger: true,
    });
    if (!ok) return;
    try {
      await deleteBookings(targets);
      enqueueSnackbar(`已刪除 ${targets.length} 筆`, { variant: 'success' });
      setSelectedIds([]);
      load({ silent: true });
    } catch (err: any) {
      enqueueSnackbar(`批次刪除失敗：${err.message}`, { variant: 'error' });
    }
  };

  // 快速檢視的即時筆數。「即將入住」要看日期，statusCounts 算不出來，不顯示數字。
  const quickCount = (view: BookingQuickView): number | null => {
    const sum = (list: string[]) => list.reduce((s, k) => s + (statusCounts[k] || 0), 0);
    switch (view) {
      case 'manual': return sum(MANUAL_ACTION_STATUSES);
      case 'staying': return statusCounts.checked_in || 0;
      case 'completed': return statusCounts.completed || 0;
      case 'cancelled': return sum(['cancelled', 'awaiting_refund', 'refunded']);
      case 'ota': return statusCounts.external_synced || 0;
      default: return null;
    }
  };

  const selectView = (view: BookingQuickView) => applyFilters({ ...draft, view, status: '' });
  const selectStatus = (status: string) => applyFilters({ ...draft, view: 'all', status: draft.status === status ? '' : status });

  // 欄位刻意比以前少：訂單編號併進客戶、晚數與來源併進日期、人數併進房型，
  // 每一格都有主副兩層，掃的時候眼睛只需要跳過五個點而不是十一個。
  const columns = useMemo<Column<BookingRow>[]>(() => {
    const cols: Column<BookingRow>[] = [
      { key: 'customer', header: '客戶', render: (r) => <CustomerCell r={r} /> },
      { key: 'dates', header: '入住 → 退房', nowrap: true, width: 210, render: (r) => <DatesCell r={r} /> },
    ];
    // 1024–1439 加上側欄塞不下，人數房型那一欄讓給金額與狀態
    if (isWide) cols.push({ key: 'room', header: '人數・房型', width: 190, render: (r) => <RoomCell r={r} /> });
    cols.push(
      { key: 'total_amount', header: '金額・收款', align: 'right', width: 150, render: (r) => <MoneyCell r={r} /> },
      { key: 'status', header: '狀態', nowrap: true, width: 150, render: (r) => <StatusCell r={r} /> },
    );
    return cols;
  }, [isWide]);

  const rowActions = (r: BookingRow) => {
    const next = nextFlowStatus(r.status);
    return (
      <>
        {canAdvance && next && (
          <Button size="small" variant="text" onClick={() => setAdvanceTarget({ order: r, nextStatus: next })} sx={{ whiteSpace: 'nowrap' }}>
            → {bookingStatusLabel(next)}
          </Button>
        )}
        {canEdit && (
          <Tooltip title="編輯"><IconButton size="small" onClick={() => openEdit(r)}><Pencil size={16} /></IconButton></Tooltip>
        )}
        {canDelete && (
          <Tooltip title="刪除"><span><IconButton size="small" color="error" disabled={busyId === r.id} onClick={() => removeOne(r)}><Trash2 size={16} /></IconButton></span></Tooltip>
        )}
      </>
    );
  };

  const filterFields = (
    <>
      <TextField
        size="small" label="關鍵字" placeholder="姓名／暱稱／電話／訂單編號"
        value={draft.keyword} onChange={(e) => setDraft({ ...draft, keyword: e.target.value })}
        InputProps={{ startAdornment: <Search size={16} style={{ marginRight: 6, opacity: 0.5 }} /> }}
        sx={{ minWidth: { md: 240 } }} fullWidth={isMobile}
      />
      <TextField size="small" type="date" label="入住起" InputLabelProps={{ shrink: true }} value={draft.startDate} onChange={(e) => setDraft({ ...draft, startDate: e.target.value })} fullWidth={isMobile} />
      <TextField size="small" type="date" label="入住迄" InputLabelProps={{ shrink: true }} value={draft.endDate} onChange={(e) => setDraft({ ...draft, endDate: e.target.value })} fullWidth={isMobile} />
      <TextField select size="small" label="狀態" value={draft.status} onChange={(e) => setDraft({ ...draft, status: e.target.value, view: 'all' })} sx={{ minWidth: { md: 180 } }} fullWidth={isMobile}>
        {FILTER_STATUS_OPTIONS.map((o) => <MenuItem key={o.value} value={o.value}>{o.label}</MenuItem>)}
      </TextField>
      <TextField select size="small" label="房型" value={draft.roomType} onChange={(e) => setDraft({ ...draft, roomType: e.target.value })} sx={{ minWidth: { md: 150 } }} fullWidth={isMobile}>
        <MenuItem value="">全部房型</MenuItem>
        <MenuItem value="包棟">包棟</MenuItem>
        {roomOptions.map((n) => <MenuItem key={n} value={n}>{n}</MenuItem>)}
      </TextField>
    </>
  );

  const renderCard = (r: BookingRow) => {
            const hint = checkinHint(r.checkin_date);
            const pay = paymentState(r);
            return (
              <Card key={r.id} variant="outlined" sx={{ ...rowRailSx(r.status), borderRadius: 2 }}>
                <CardActionArea onClick={() => navigate(`/bookings/${r.id}`)}>
                  <CardContent sx={{ p: 1.75, '&:last-child': { pb: 1.75 } }}>
                    <Stack direction="row" justifyContent="space-between" alignItems="flex-start" spacing={1}>
                      <Box sx={{ minWidth: 0 }}>
                        <Typography variant="subtitle1" fontWeight={600} noWrap sx={{ fontSize: 16 }}>{r.name || r.nickname || '未取得'}</Typography>
                        <Typography variant="caption" color="text.disabled" sx={{ fontFamily: 'monospace' }}>{r.order_number || '—'}</Typography>
                      </Box>
                      <Stack alignItems="flex-end" spacing={0.5}><StatusBadge status={r.status} /><ExtraUnpaidTag r={r} /></Stack>
                    </Stack>

                    <Stack direction="row" spacing={0.75} alignItems="center" sx={{ mt: 1.25 }}>
                      <Typography variant="body2" fontWeight={500}>
                        {formatShortDate(r.checkin_date) || '—'}<Box component="span" sx={{ color: 'text.disabled', mx: 0.5 }}>→</Box>{formatShortDate(r.checkout_date) || '—'}
                      </Typography>
                      {hint && (
                        <Box component="span" sx={{ px: 0.75, py: 0.125, borderRadius: 0.75, fontSize: 11, fontWeight: 700, bgcolor: hint.urgent ? 'warning.light' : 'grey.100', color: hint.urgent ? 'warning.dark' : 'text.secondary' }}>{hint.label}</Box>
                      )}
                      <Typography variant="caption" color="text.secondary">{r.nights ? `${r.nights} 晚` : ''}</Typography>
                    </Stack>

                    <Stack direction="row" justifyContent="space-between" alignItems="center" spacing={1} sx={{ mt: 0.5 }}>
                      <Typography variant="caption" color="text.secondary" noWrap sx={{ minWidth: 0 }}>
                        {r.headcount != null ? `${r.headcount} 人・` : ''}{r.whole_house ? '包棟' : r.room_type_label || '—'}・{bookingSourceLabel(r)}
                      </Typography>
                      <Typography variant="subtitle2" fontWeight={700} sx={{ whiteSpace: 'nowrap' }}>{formatMoney(r.total_amount) || '—'}</Typography>
                    </Stack>

                    {pay.total > 0 && tracksPayment(r.status) && (
                      <Stack direction="row" spacing={1} alignItems="center" sx={{ mt: 0.75 }}>
                        <LinearProgress
                          variant="determinate" value={pay.percent}
                          sx={{ flex: 1, height: 5, borderRadius: 3, bgcolor: 'grey.200', '& .MuiLinearProgress-bar': { borderRadius: 3, bgcolor: pay.due === 0 ? 'success.main' : pay.percent > 0 ? 'warning.main' : 'grey.300' } }}
                        />
                        <Typography variant="caption" color={pay.due === 0 ? 'success.main' : 'text.secondary'} sx={{ whiteSpace: 'nowrap' }}>
                          {pay.due === 0 ? '已結清' : `未收 ${formatMoney(pay.due, { withCurrency: false })}`}
                        </Typography>
                      </Stack>
                    )}
                  </CardContent>
                </CardActionArea>
              </Card>
            );
  };

  const submitFilters = () => { applyFilters(draft); setFilterOpen(false); };
  // 重設只清篩選條件，排序留著：排序是「怎麼看」，不是「看哪些」
  const resetFilters = () => { applyFilters({ ...EMPTY_FILTERS, sort: urlState.sort }); setFilterOpen(false); };
  // 換排序立刻生效，用網址上生效中的條件（不是還沒按查詢的草稿），回到第 1 頁
  const changeSort = (sort: BookingSort) => { const { page: _p, ...current } = urlState; applyFilters({ ...current, sort }); };
  const sortSelect = (
    <TextField select size="small" label="排序" value={urlState.sort} onChange={(e) => changeSort(e.target.value as BookingSort)}
      sx={{ minWidth: 170, flexShrink: 0 }}>
      {BOOKING_SORT_OPTIONS.map((o) => <MenuItem key={o.value} value={o.value}>{o.label}</MenuItem>)}
    </TextField>
  );
  const activeFilterCount = [urlState.keyword, urlState.startDate, urlState.endDate, urlState.status, urlState.roomType].filter(Boolean).length;

  return (
    <Box>
      <PageHeaderV2
        action={
          <Stack direction="row" spacing={1}>
            {/* 批次匯入一次寫入幾十張訂單，弄錯要一筆一筆刪回去，所以綁在「管理系統設定」
                權限上，不開給日常客服。 */}
            <Can permission="system.manage">
              {isMobile ? null : <Button variant="outlined" startIcon={<Rows size={16} />} onClick={() => setBatchOpen(true)}>批次新建訂單</Button>}
            </Can>
            <Can permission="booking.create">
              {isMobile ? null : <Button variant="contained" startIcon={<Plus size={16} />} onClick={openNew}>新增訂單</Button>}
            </Can>
          </Stack>
        }
        secondary={
          <Tooltip title="重新整理"><IconButton onClick={() => load()} aria-label="重新整理"><RefreshCw size={18} /></IconButton></Tooltip>
        }
      />

      {/* 快速檢視（§20）：一列 Chip，手機可橫向捲動 */}
      <Stack direction="row" spacing={1} sx={{ overflowX: 'auto', pb: 1, mb: 1.5, '&::-webkit-scrollbar': { display: 'none' } }}>
        {QUICK_VIEW_OPTIONS.map((o) => {
          const count = quickCount(o.value);
          const active = urlState.view === o.value && !urlState.status;
          return (
            <Tooltip key={o.value} title={o.hint}>
              <Chip
                label={count != null && count > 0 ? `${o.label} ${count}` : o.label}
                clickable
                color={active ? 'primary' : 'default'}
                variant={active ? 'filled' : 'outlined'}
                onClick={() => selectView(o.value)}
              />
            </Tooltip>
          );
        })}
      </Stack>

      {/* 篩選列：桌面常駐；手機收成一顆「篩選」按鈕，點開底部抽屜（§17 Mobile） */}
      {isMobile ? (
        <Stack direction="row" spacing={1} sx={{ mb: 1.5 }}>
          <Button variant="outlined" color="inherit" startIcon={<ListFilter size={16} />} onClick={() => setFilterOpen(true)} sx={{ flex: 1, minWidth: 0 }}>
            篩選{activeFilterCount > 0 ? `（${activeFilterCount}）` : ''}
          </Button>
          {activeFilterCount > 0 && <Button color="inherit" onClick={resetFilters}>清除</Button>}
          {sortSelect}
        </Stack>
      ) : (
        <Paper variant="outlined" sx={{ p: 2, mb: 2 }}>
          <Stack component="form" direction="row" spacing={1.5} flexWrap="wrap" useFlexGap alignItems="center" onSubmit={(e) => { e.preventDefault(); submitFilters(); }}>
            {filterFields}
            <Box sx={{ flexGrow: 1 }} />
            {sortSelect}
            <Button type="submit" variant="contained" disabled={loading}>查詢</Button>
            <Button color="inherit" startIcon={<RotateCcw size={14} />} onClick={resetFilters}>重設</Button>
          </Stack>
          {/* 流程 1~9 的即時筆數：點一關就只看那一關，再點一次清掉 */}
          <Stack direction="row" spacing={0.75} sx={{ mt: 1.5, overflowX: 'auto', '&::-webkit-scrollbar': { display: 'none' } }} alignItems="center">
            <Typography variant="caption" color="text.secondary" sx={{ flexShrink: 0, mr: 0.5 }}>依狀態</Typography>
            {FLOW_STEP_STATUSES.map((s, i) => (
              <Chip
                key={s} size="small" clickable
                label={`${i + 1} ${bookingStatusLabel(s)}${statusCounts[s] ? ` ${statusCounts[s]}` : ''}`}
                color={urlState.status === s ? 'primary' : 'default'}
                variant={urlState.status === s ? 'filled' : 'outlined'}
                onClick={() => selectStatus(s)}
                sx={{ flexShrink: 0, ...(MANUAL_ACTION_FLOW_STATUSES.includes(s) && urlState.status !== s ? { borderColor: 'warning.main' } : {}) }}
              />
            ))}
            {['pending_manual_conflict', 'awaiting_refund', 'refunded'].map((s) => (
              <Chip
                key={s} size="small" clickable
                label={`${bookingStatusLabel(s)}${statusCounts[s] ? ` ${statusCounts[s]}` : ''}`}
                color={urlState.status === s ? 'primary' : 'default'}
                variant={urlState.status === s ? 'filled' : 'outlined'}
                onClick={() => selectStatus(s)}
                sx={{ flexShrink: 0 }}
              />
            ))}
          </Stack>
        </Paper>
      )}

      <Drawer anchor="bottom" open={filterOpen} onClose={() => setFilterOpen(false)} PaperProps={{ sx: { borderTopLeftRadius: 12, borderTopRightRadius: 12, p: 2, maxHeight: '85vh' } }}>
        <Typography variant="h6" sx={{ mb: 2 }}>篩選條件</Typography>
        <Stack spacing={1.5} component="form" onSubmit={(e) => { e.preventDefault(); submitFilters(); }}>
          {filterFields}
          <Stack direction="row" spacing={1} sx={{ pt: 1 }}>
            <Button color="inherit" onClick={resetFilters} fullWidth>重設</Button>
            <Button type="submit" variant="contained" fullWidth>套用</Button>
          </Stack>
        </Stack>
      </Drawer>

      {canDelete && (
        <Box sx={{ mb: 1.5 }}>
          <BatchActionBar selectedCount={selectedIds.length} pageCount={rows.length} onClear={() => setSelectedIds([])}>
            <Button size="small" color="error" variant="contained" startIcon={<Trash2 size={14} />} onClick={removeSelected}>批次刪除</Button>
          </BatchActionBar>
        </Box>
      )}

      {loadError ? (
        <ResultState status={500} description={loadError} onRetry={() => load()} backTo={false} />
      ) : isMobile ? (
        <Stack spacing={1.25}>
          {loading && [0, 1, 2].map((i) => <Skeleton key={i} variant="rounded" height={96} />)}
          {!loading && rows.length === 0 && <ResultState status="empty" description="沒有符合條件的訂單" backTo={false} />}
          {!loading && rows.map(renderCard)}
        </Stack>
      ) : (
        <DataTableMui<BookingRow>
          columns={columns}
          rows={rows}
          rowKey={(r) => r.id}
          loading={loading}
          emptyMessage="沒有符合條件的訂單"
          rowSx={(r) => ({ ...tableRailSx(r.status), '& td': { py: 1.25 } })}
          selected={canDelete ? selectedIds : undefined}
          onSelectedChange={canDelete ? setSelectedIds : undefined}
          rowActions={canEdit || canDelete ? rowActions : undefined}
          onRowClick={(r) => navigate(`/bookings/${r.id}`)}
          dense
        />
      )}

      {/* 分頁：沒有總筆數（不另外 count 一次），只做上一頁／下一頁 */}
      {!loadError && (urlState.page > 0 || hasMore) && (
        <Stack direction="row" justifyContent="flex-end" alignItems="center" spacing={1} sx={{ mt: 1.5 }}>
          <Typography variant="caption" color="text.secondary">第 {urlState.page + 1} 頁・每頁 {BOOKING_PAGE_SIZE} 筆</Typography>
          <IconButton size="small" disabled={urlState.page === 0 || loading} onClick={() => applyFilters(draft, urlState.page - 1)} aria-label="上一頁"><ChevronLeft size={18} /></IconButton>
          <IconButton size="small" disabled={!hasMore || loading} onClick={() => applyFilters(draft, urlState.page + 1)} aria-label="下一頁"><ChevronRight size={18} /></IconButton>
        </Stack>
      )}

      {/* 報價中（待報價、待預定）：還不是實際訂單，跟上方分開；上方的篩選與排序一樣套用 */}
      {!loadError && quoteSection && (
        <Accordion disableGutters variant="outlined" expanded={quotesOpen} onChange={(_, open) => setQuotesOpen(open)} sx={{ mt: 3, '&:before': { display: 'none' } }}>
          <AccordionSummary expandIcon={<ChevronDown size={18} />}>
            <Stack direction={isMobile ? 'column' : 'row'} spacing={isMobile ? 0.25 : 1.5} alignItems={isMobile ? 'flex-start' : 'center'}>
              <Typography variant="subtitle1" fontWeight={600}>報價中<Typography component="span" variant="body2" color="text.secondary" sx={{ ml: 1 }}>{quotes.total} 筆</Typography></Typography>
              <Typography variant="caption" color="text.secondary">待報價、待預定：客人還沒確認要訂，房間也還沒保留</Typography>
            </Stack>
          </AccordionSummary>
          <AccordionDetails sx={{ pt: 0 }}>
            {isMobile ? (
              <Stack spacing={1.25}>
                {!loading && quotes.rows.length === 0 && <ResultState status="empty" description="沒有報價中的詢問" backTo={false} />}
                {quotes.rows.map(renderCard)}
              </Stack>
            ) : (
              <DataTableMui<BookingRow>
                columns={columns}
                rows={quotes.rows}
                rowKey={(r) => r.id}
                loading={loading}
                emptyMessage="沒有報價中的詢問"
                rowSx={(r) => ({ ...tableRailSx(r.status), '& td': { py: 1.25 } })}
                rowActions={canEdit || canDelete ? rowActions : undefined}
                onRowClick={(r) => navigate(`/bookings/${r.id}`)}
                dense
              />
            )}
            {(quotePage > 0 || quotes.hasMore) && (
              <Stack direction="row" justifyContent="flex-end" alignItems="center" spacing={1} sx={{ mt: 1.5 }}>
                <Typography variant="caption" color="text.secondary">第 {quotePage + 1} 頁・每頁 {BOOKING_PAGE_SIZE} 筆</Typography>
                <IconButton size="small" disabled={quotePage === 0 || loading} onClick={() => setQuotePage(quotePage - 1)} aria-label="報價上一頁"><ChevronLeft size={18} /></IconButton>
                <IconButton size="small" disabled={!quotes.hasMore || loading} onClick={() => setQuotePage(quotePage + 1)} aria-label="報價下一頁"><ChevronRight size={18} /></IconButton>
              </Stack>
            )}
          </AccordionDetails>
        </Accordion>
      )}

      {/* 手機：主要操作固定右下（§15 Mobile） */}
      {isMobile && (
        <Can permission="booking.create">
          <Box sx={{ position: 'fixed', right: 16, bottom: FAB_BOTTOM, zIndex: (t) => t.zIndex.speedDial }}>
            <Button variant="contained" startIcon={<Plus size={16} />} onClick={openNew} sx={{ boxShadow: 3, borderRadius: 999, px: 2.5 }}>新增訂單</Button>
          </Box>
        </Can>
      )}

      <BookingEditDialog open={editing.open} booking={editing.booking} onClose={closeDialog} onSaved={onSaved} />

      <BatchCreateDialog
        open={batchOpen}
        onClose={() => setBatchOpen(false)}
        onCreated={(n) => { enqueueSnackbar(`已批次建立 ${n} 筆訂單`, { variant: 'success' }); load({ silent: true }); }}
      />
      <AdvanceStatusDialog target={advanceTarget} onClose={() => setAdvanceTarget(null)} onDone={onAdvanced} />
    </Box>
  );
}
