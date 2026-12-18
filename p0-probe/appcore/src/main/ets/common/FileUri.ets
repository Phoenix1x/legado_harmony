/**
 * 按 URI 读写文本（给系统文件选择器用）。
 *
 * ## 为什么不直接用 `fileIo.readTextSync(uri)`
 *
 * 实测（2026-10-19，模拟器 API 26）：picker 返回的是
 * `file://docs/storage/Users/currentUser/Download/xxx.json` 这种 **URI**，
 * 直接丢给 `readTextSync` 会报 `No such file or directory`——
 * 它按**文件路径**去 open，不认 URI 协议头。
 *
 * 正确姿势是 `openSync(uri)` 拿 fd，再 `statSync(fd)` 取大小，
 * 读进 ArrayBuffer，最后用 `util.TextDecoder` 解 UTF-8。
 * 写同理：`openSync(uri, READ_WRITE | TRUNC)` + `writeSync(fd, text)`。
 *
 * ## 权限从哪来
 *
 * 用户在 picker 里选中/新建文件的那一刻，系统给本应用一个**临时**的
 * 读写授权（仅针对这个 URI）。所以这里不需要任何权限声明，
 * 也不能把 URI 存起来以后再用——授权不是永久的。
 */

import { fileIo } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';

export class FileUri {
  /** 读整个文件并按 UTF-8 解码。空文件返回空串 */
  static readText(uri: string): string {
    const f: fileIo.File = fileIo.openSync(uri, fileIo.OpenMode.READ_ONLY);
    try {
      const st: fileIo.Stat = fileIo.statSync(f.fd);
      const size: number = st.size;
      if (size <= 0) {
        return '';
      }
      const buf: ArrayBuffer = new ArrayBuffer(size);
      const read: number = fileIo.readSync(f.fd, buf);
      const bytes: Uint8Array = new Uint8Array(buf.slice(0, read));
      // ignoreBOM: picker 里有些编辑器会写 BOM，留着会让 JSON.parse 失败
      const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
      return decoder.decodeToString(bytes);
    } finally {
      fileIo.closeSync(f);
    }
  }

  /** 覆盖写文本 */
  static writeText(uri: string, text: string): void {
    const f: fileIo.File =
      fileIo.openSync(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.TRUNC);
    try {
      fileIo.writeSync(f.fd, text);
    } finally {
      fileIo.closeSync(f);
    }
  }
}
