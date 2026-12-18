/**
 * appcore 对外出口。
 *
 * entry（主 App）、probe（探针台 feature HAP）与 hypium 单测都通过
 * `import { X } from "appcore"` 使用；模块内部相对 import 保持不变。
 */

export { ChapterIndex } from './src/main/ets/common/ChapterIndex';
export { ChapterNo } from './src/main/ets/common/ChapterNo';
export { ChapterProgress } from './src/main/ets/common/ChapterProgress';
export { FileUri } from './src/main/ets/common/FileUri';
export { Immersive } from './src/main/ets/common/Immersive';
export { CONTENT_MAX_W, Layout, SHELF_GAP } from './src/main/ets/common/Layout';
export { PrefsSnapshot, ReaderPrefs } from './src/main/ets/common/ReaderPrefs';
export { AppTheme, ReaderTheme } from './src/main/ets/common/ReaderTheme';
export { NavSignals, Signal, SignalListener, UiSnapshot, darkSignal, inBackgroundSignal, insetBottomSignal, insetTopSignal, winWpxSignal } from './src/main/ets/common/Signals';
export { ThemeSync } from './src/main/ets/common/ThemeSync';
export { AppButton, BTN_DANGER, BTN_FILLED, BTN_OUTLINE, BTN_TEXT } from './src/main/ets/components/AppButton';
export { ArrayDataSource } from './src/main/ets/components/ArrayDataSource';
export { ConfirmDialog } from './src/main/ets/components/ConfirmDialog';
export { EmptyState, SkeletonList } from './src/main/ets/components/EmptyState';
export { NOTICE_ERR, NOTICE_INFO, NOTICE_OK, NOTICE_WARN, NoticeBar } from './src/main/ets/components/NoticeBar';
export { ReaderFooter } from './src/main/ets/components/ReaderFooter';
export { ReaderCacheDialog, ReaderNotice, ReaderTtsLine } from './src/main/ets/components/ReaderOverlays';
export { ReaderPageView } from './src/main/ets/components/ReaderPageView';
export { ReaderPlaceholder } from './src/main/ets/components/ReaderPlaceholder';
export { ReaderSheet, SheetActions } from './src/main/ets/components/ReaderSheet';
export { ReaderStatusView } from './src/main/ets/components/ReaderStatusView';
export { AddSheetActions, MODE_PASTE, SourceAddSheet } from './src/main/ets/components/SourceAddSheet';
export { TOP_CENTER, TOP_LARGE, TOP_NAV, TopBar } from './src/main/ets/components/TopBar';
export { Db, Row } from './src/main/ets/data/Db';
export { BookSource, Chapter, Progress, SearchItem, ShelfBook, SourceBrief } from './src/main/ets/data/Models';
export { Settings } from './src/main/ets/data/Settings';
export { JsEngine } from './src/main/ets/engine/JsEngine';
export { BodyTap, TAP_MODE_CLASSIC, TAP_MODE_SIDES, TapZone } from './src/main/ets/reader/BodyTap';
export { NavHooks } from './src/main/ets/reader/NavHooks';
export { MAX_PARA, ParaRange, ParaSplitter } from './src/main/ets/reader/ParaSplitter';
export { AUTO_PREFETCH_N, DOMAIN, PAGE_ANIM_MS, ReaderParams, TAG } from './src/main/ets/reader/ReaderConst';
export { FootPos, ReaderFoot } from './src/main/ets/reader/ReaderFoot';
export { ReaderNavigator } from './src/main/ets/reader/ReaderNavigator';
export { ReaderSpeaker, SpeakerHooks } from './src/main/ets/reader/ReaderSpeaker';
export { ReaderTrace } from './src/main/ets/reader/ReaderTrace';
export { ReaderTypographer, Repaginated, TypoHooks } from './src/main/ets/reader/ReaderTypographer';
export { ReaderWindow, SLOT_HEAD, SLOT_TAIL, WindowInput, WindowPage } from './src/main/ets/reader/ReaderWindow';
export { TextMeasure } from './src/main/ets/reader/TextMeasure';
export { BackgroundService } from './src/main/ets/service/BackgroundService';
export { BackupCounts, BackupService, RestoreResult } from './src/main/ets/service/BackupService';
export { BookService, SwitchResult } from './src/main/ets/service/BookService';
export { ContentCache } from './src/main/ets/service/ContentCache';
export { FALLBACK_NEVER, FALLBACK_RULE_ONLY, MultiProgress, MultiSearch, RunOptions, SearchBatch, SourceOutcome } from './src/main/ets/service/MultiSearch';
export { CHANGE_ADD, CHANGE_UPDATE, MergeChange, MergedBook, SearchMerger } from './src/main/ets/service/SearchMerge';
export { CheckResult, SourceCheck } from './src/main/ets/service/SourceCheck';
export { ImportResult, SourceService } from './src/main/ets/service/SourceService';
export { TtsService } from './src/main/ets/service/TtsService';
export { FIXTURE_MARK, Fixture, FixtureBook, FixtureOpts } from './src/main/ets/test/Fixture';
