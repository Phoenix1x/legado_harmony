/**
 * 深色模式同步（visual-ux-plan 批次 3 / 报告 V1）。
 *
 * ## 设计
 *
 * 用户拍板：**深空主题就是全局深色模式**。不另造一套 AppTheme 深色 token，
 * 非阅读页的深色直接取深空主题的配色（见 `AppTheme` 的 getter），
 * 这样书架和阅读页的深色是同源的。
 *
 * 触发链：
 *
 * ```
 * 系统深色 onConfigurationUpdate ──▶ sysDark
 * 「跟随系统深色」开关（默认开）──▶ follow
 *        follow && sysDark ──▶ 阅读主题切到深空（记住 lastLight）
 *        follow && 转浅色   ──▶ 恢复 lastLight
 *        themeIdx === 2     ──▶ appDark（AppTheme + 系统栏图标）
 * ```
 *
 * ## 为什么单独一个类
 *
 * EntryAbility（系统回调）、书架开关、阅读菜单切主题三处都要改同一组状态。
 * 分散写就会像 I1 那样：某条路径忘了同步。
 *
 * ## 注意
 *
 * `init` 会自己初始化 Db（Settings 依赖它）。页面 aboutToAppear 里重复调
 * `Db.init` 是幂等的，不影响。
 */

import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { Settings } from '../data/Settings';
import { Db } from '../data/Db';
import { AppTheme } from './ReaderTheme';
import { Immersive } from './Immersive';
import { darkSignal } from './Signals';

/** 跟随系统深色开关（settings 键） */
const K_FOLLOW: string = 'app.followDark';
/** 系统浅色时该回到哪个阅读主题（settings 键） */
const K_LAST_LIGHT: string = 'app.lastLight';
/** 阅读主题（与 ReaderPrefs 共用同一个键） */
const K_THEME: string = 'reader.themeIdx';

export class ThemeSync {
  private static sysDark: boolean = false;
  private static follow: boolean = true;
  private static themeIdx: number = 0;
  /** 系统浅色/关深色时要回到的阅读主题。内存缓存，避免同步接口回读 DB */
  private static lastLightIdx: number = 0;
  private static inited: boolean = false;

  /** 当前是否开着「跟随系统深色」 */
  static isFollow(): boolean {
    return ThemeSync.follow;
  }

  /** 当前深色模式：0=跟随系统 1=开 2=关（书架菜单显示用，同步可读） */
  static darkMode(): number {
    if (ThemeSync.follow) {
      return 0;
    }
    return ThemeSync.themeIdx === 2 ? 1 : 2;
  }

  /** 浅色主题索引（夜间快捷切换要回到的那套） */
  static lastLight(): number {
    return ThemeSync.lastLightIdx;
  }

  /**
   * 书架「深色模式」三态切换。
   *
   * 0=跟随系统：恢复跟随，并按系统深浅色对齐；
   * 1=开：固定深空，同时记住当前浅色主题；
   * 2=关：固定浅色，回到记住的那套。
   *
   * 阅读菜单的「夜间」按钮走 `toggleNight()`，两条路径都落到 `applyTheme`。
   */
  static async setDarkMode(mode: number): Promise<void> {
    ThemeSync.follow = mode === 0;
    await Settings.set(K_FOLLOW, ThemeSync.follow ? '1' : '0');
    if (mode === 1) {
      await ThemeSync.applyTheme(2);
    } else if (mode === 2) {
      await ThemeSync.applyTheme(ThemeSync.lastLightIdx);
    } else {
      await ThemeSync.reconcile(false);
    }
    await Settings.set(K_THEME, String(ThemeSync.themeIdx));
  }

  /** 阅读菜单「夜间」一键切换：深空 ↔ 上次浅色 */
  static async toggleNight(): Promise<void> {
    const next: number = ThemeSync.themeIdx === 2 ? ThemeSync.lastLightIdx : 2;
    ThemeSync.follow = false;
    await Settings.set(K_FOLLOW, '0');
    await ThemeSync.applyTheme(next);
    await Settings.set(K_THEME, String(ThemeSync.themeIdx));
  }

  /** 启动时调一次：读设置 + 按系统深浅色对齐 */
  static async init(ctx: common.UIAbilityContext): Promise<void> {
    try {
      await Db.get().init(ctx);
      ThemeSync.follow = (await Settings.getStr(K_FOLLOW, '1')) !== '0';
      ThemeSync.sysDark = ThemeSync.readSystemDark(ctx);
      ThemeSync.themeIdx = await Settings.getInt(K_THEME, 0);
      ThemeSync.lastLightIdx = await Settings.getInt(K_LAST_LIGHT, 0);
      ThemeSync.inited = true;
      // 首启只做「系统深色 → 切深空」，不做「系统浅色 → 回浅色」，
      // 否则用户手动选的深空会被每次启动重置掉。
      await ThemeSync.reconcile(true);
    } catch (e) {
      ThemeSync.push();
    }
  }

  /** 系统深浅色变化（EntryAbility.onConfigurationUpdate） */
  static async onConfig(colorMode: ConfigurationConstant.ColorMode): Promise<void> {
    ThemeSync.sysDark = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    if (!ThemeSync.inited) {
      return;
    }
    await ThemeSync.reconcile(false);
  }

  /** 书架「跟随系统深色」开关 */
  static async setFollow(on: boolean): Promise<void> {
    ThemeSync.follow = on;
    await Settings.set(K_FOLLOW, on ? '1' : '0');
    await ThemeSync.reconcile(false);
  }

  /** 当前阅读主题索引（内存唯一事实源，同步可读） */
  static currentTheme(): number {
    return ThemeSync.themeIdx;
  }

  /**
   * 阅读菜单手动切主题后调用，把全局深浅色跟过去。
   *
   * push() 必须在写库之前：`darkSignal` 会**同步**通知订阅者，
   * 页面若在回调里回读 settings 会拿到旧值（见 Reader.onAppDarkChanged）。
   * 先广播内存态，再慢慢落盘。
   */
  static async applyTheme(idx: number): Promise<void> {
    ThemeSync.themeIdx = idx;
    ThemeSync.push();
    if (idx !== 2) {
      ThemeSync.lastLightIdx = idx;
      await Settings.set(K_LAST_LIGHT, String(idx));
    }
  }

  /**
   * 按 follow/sysDark 对齐主题。
   * @param firstRun 首启时跳过「转浅色恢复」，保留用户手动选的深空
   */
  private static async reconcile(firstRun: boolean): Promise<void> {
    if (ThemeSync.follow && ThemeSync.sysDark && ThemeSync.themeIdx !== 2) {
      ThemeSync.lastLightIdx = ThemeSync.themeIdx;
      await Settings.set(K_LAST_LIGHT, String(ThemeSync.themeIdx));
      ThemeSync.themeIdx = 2;
      await Settings.set(K_THEME, '2');
    } else if (!firstRun && ThemeSync.follow && !ThemeSync.sysDark && ThemeSync.themeIdx === 2) {
      const last: number = await Settings.getInt(K_LAST_LIGHT, 0);
      ThemeSync.lastLightIdx = last === 2 ? 0 : last;
      ThemeSync.themeIdx = ThemeSync.lastLightIdx;
      await Settings.set(K_THEME, String(ThemeSync.themeIdx));
    }
    ThemeSync.push();
  }

  /** 把主题结果广播给全 App */
  private static push(): void {
    const dark: boolean = ThemeSync.themeIdx === 2;
    AppTheme.setDark(dark);
    darkSignal.set(dark);
    Immersive.setBars(dark);
  }

  private static readSystemDark(ctx: common.UIAbilityContext): boolean {
    try {
      return ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (e) {
      return false;
    }
  }
}
