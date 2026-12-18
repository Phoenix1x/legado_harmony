/**
 * 单元测试入口。
 *
 * 这里是**所有**测试的总入口：`List.test.ets` 会被 `TestAbility` 引用，
 * hypium 通过它来发现并执行测试。新增测试文件要在下面 import + 调用。
 *
 * ## 为什么用 hypium 而不是探针
 *
 * 探针是**跑在 App 里**的：要点开、要看屏幕、要看日志，跑一次几十秒，
 * 而且只能人工触发。
 *
 * hypium 单元测试是**框架级**的：一条命令跑完、有明确的通过/失败断言、
 * 失败直接报到哪一条。纯逻辑的算法（分页、窗口模型、段落切分、九宫格
 * 分区）本来就不需要设备，用探针测是浪费。
 *
 * 所以分工是：
 * - **纯逻辑** → 这里（hypium 单元测试）
 * - **要设备/平台能力**（DB、TTS、后台任务）→ 探针
 * - **要真的看屏幕**（交互、布局）→ ohosTest 的 UI 测试
 */

import readerWindowTest from './reader-window.test';
import paraSplitterTest from './para-splitter.test';
import bodyTapTest from './body-tap.test';
import readerFootTest from './reader-foot.test';
import speakerMetaTest from './speaker-meta.test';
import themeSyncTest from './theme-sync.test';
import settingsTest from './settings.test';
import signalsTest from './signals.test';
import searchMergeTest from './search-merge.test';
import dbBatchTest from './db-batch.test';
import chapterNoTest from './chapter-no.test';
import chapterIndexTest from './chapter-index.test';
import chapterProgressTest from './chapter-progress.test';
import bookProgressTest from './book-progress.test';
import ruleContentTest from './rule-content.test';
import ruleBasicTest from './rule-basic.test';
import rulePagingTest from './rule-paging.test';
import ruleGapsTest from './rule-gaps.test';
import dbCrudTest from './db-crud.test';
import contentCacheTest from './content-cache.test';

export default function testsuite() {
  readerWindowTest();
  paraSplitterTest();
  bodyTapTest();
  readerFootTest();
  speakerMetaTest();
  themeSyncTest();
  settingsTest();
  signalsTest();
  searchMergeTest();
  dbBatchTest();
  chapterNoTest();
  chapterIndexTest();
  chapterProgressTest();
  bookProgressTest();
  ruleContentTest();
  ruleBasicTest();
  rulePagingTest();
  ruleGapsTest();
  dbCrudTest();
  contentCacheTest();
}
