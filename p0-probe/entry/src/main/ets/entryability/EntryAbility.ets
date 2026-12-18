/*
 * Copyright (c) 2026 Huawei Device Co., Ltd.
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import { AbilityConstant, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { Immersive } from 'appcore';
import { AppTheme } from 'appcore';
import { ThemeSync } from 'appcore';
import { inBackgroundSignal, winWpxSignal } from 'appcore';
import { Settings } from 'appcore';

const DOMAIN = 0x0000;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch (err) {
      hilog.error(DOMAIN, 'testTag', 'Failed to set colorMode. Cause: %{public}s', JSON.stringify(err));
    }
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onCreate');
  }

  onDestroy(): void {
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onDestroy');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    // Main window is created, set main page for this ability
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageCreate');

    // 启动页是**书架**，不是探针台。
    //
    // 探针台是独立 Ability（`probe/ProbeAbility`），从书架「⋯ → 验证台」进。
    // 以前把它当首页，每次启动都先看到一堆探针按钮，正常读书反而要多点一次。
    //
    // 先对齐深浅色再加载页面：深色系统上否则会先闪一帧浅色（V1）。
    const load = (): void => {
      // 铺满窗口要在 loadContent **之前**做：等回调里做会先画一帧灰带。
      // setup 幂等，回调里再调一次兜底（极端情况下这一刻窗口还没就绪）。
      Immersive.setup(this.context, AppTheme.isDark()).then(() => {
        windowStage.loadContent('pages/Shelf', (err) => {
          if (err.code) {
            hilog.error(DOMAIN, 'testTag', 'Failed to load the content. Cause: %{public}s',
              JSON.stringify(err));
            return;
          }
          hilog.info(DOMAIN, 'testTag', 'Succeeded in loading the content.');
          Immersive.setup(this.context, AppTheme.isDark());
        });
      });
    };
    // 偏好全量预载后再对齐主题：之后所有 get* 都是内存读，DB 只在写时用。
    // 预载失败不能阻断主题初始化（ThemeSync 自己也会再试一次打开库）。
    const boot = async (): Promise<void> => {
      try {
        await Settings.init(this.context);
      } catch (e) {
        hilog.error(DOMAIN, 'testTag', '偏好预载失败: %{public}s', (e as Error).message);
      }
      await ThemeSync.init(this.context);
    };
    boot().then(load).catch(load);

    // 窗口宽度写进 winWpxSignal，供页面做宽屏/折叠适配。
    //
    // 为什么在 Ability 里挂：折叠屏展开/合上、分屏、旋转都会改窗口尺寸，
    // 而页面只关心「够不够宽」。挂一次 `windowSizeChange` 比每个页面各写一份
    // onAreaChange 更省，也不会漏掉「页面已经在了、窗口才变宽」的情况。
    // 存 px 是因为 Ability 里没有 px2vp（那是 UI 上下文的全局函数），
    // 页面读出来自己换算。
    try {
      const win: window.Window = windowStage.getMainWindowSync();
      const info: window.WindowProperties = win.getWindowProperties();
      winWpxSignal.set(info.windowRect.width);
      win.on('windowSizeChange', (size: window.Size) => {
        winWpxSignal.set(size.width);
      });
      hilog.info(DOMAIN, 'testTag', '窗口宽度监听已挂上，初始 %{public}d px', info.windowRect.width);
    } catch (e) {
      hilog.error(DOMAIN, 'testTag', '窗口宽度监听失败: %{public}s', (e as Error).message);
    }
  }

  onWindowStageDestroy(): void {
    // Main window is destroyed, release UI related resources
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onWindowStageDestroy');
    // 窗口引用随窗口一起失效，下次 onWindowStageCreate 必须重新走完整 setup
    Immersive.reset();
  }

  onForeground(): void {
    // Ability has brought to foreground
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onForeground');
    // 前台了：把「在后台」标记翻掉，预取可以恢复
    inBackgroundSignal.set(false);
  }

  onBackground(): void {
    // Ability has back to background
    hilog.info(DOMAIN, 'testTag', '%{public}s', 'Ability onBackground');
    // 后台了：停掉预取。
    //
    // 官方《长时任务约束与限制》：「若运行长时任务的进程后台负载持续高于
    // 所申请类型的典型负载，系统会对应用进行管控，即应用退至后台会被挂起或终止。」
    // 我们申请的是 AUDIO_PLAYBACK，预取干的却是下载 + 解析（跑规则引擎），
    // 两者对不上。后台朗读时再叠加预取，就会被系统收走长时任务。
    inBackgroundSignal.set(true);
    // 顺手把在途的偏好写入落盘。此刻不占前台，失败也只是少一次持久化。
    Settings.flush().catch((e: Error) => {
      hilog.warn(DOMAIN, 'testTag', '偏好落盘失败: %{public}s', e.message);
    });
  }

  /**
   * 系统深浅色切换。
   *
   * 用户开了「跟随系统深色」时，这里把阅读主题切到深空/切回上次的浅色主题，
   * 全 App 跟着变（visual-ux-plan 批次 3 / V1）。
   */
  onConfigurationUpdate(newConfig: Configuration): void {
    const mode: ConfigurationConstant.ColorMode | undefined = newConfig.colorMode;
    if (mode !== undefined) {
      ThemeSync.onConfig(mode);
    }
  }
}