import common from '@ohos.app.ability.common';
import { AbilityConstant } from '@kit.AbilityKit';
import hilog from '@ohos.hilog';
import { fileIo } from '@kit.CoreFileKit';
import SystemFaultLog from './SystemFaultLog';
import process from '@ohos.process';

const DOMAIN = 0x0001;
const TAG = 'BowelDiag';

/** 诊断日志：写在 App 沙箱里，设置页「诊断日志」可直接读出并复制 */
const DIAG_FILE = 'diag.log';
const DIAG_MAX_BYTES = 256 * 1024;
const DIAG_KEEP_CHARS = 160 * 1024;

/**
 * 沙箱内的诊断日志。
 *
 * 为什么要有它：界面「连接」「日志」空的时候，只能靠进程里发生过什么来判断
 * 是没进接管分支、还是接管了但控制面连不上。以前只能让用户在电脑上抓
 * hilog，人在外面就完全没法定位；写进沙箱文件后，设置页里就能直接看和复制。
 */
export default class DiagLog {
  private ctx: common.UIAbilityContext | null = null;

  setContext(ctx: common.UIAbilityContext | null): void {
    this.ctx = ctx;
    if (ctx) {
      SystemFaultLog.start(ctx);
    }
  }

  recordLaunch(ability: string, launch: AbilityConstant.LaunchParam): void {
    if (!this.ctx) {
      return;
    }
    const record: Record<string, Object> = {
      'ability': ability,
      'at': new Date().toISOString(),
      'pid': process.pid,
      'launchReason': launch.launchReason ?? -1,
      'lastExitReason': launch.lastExitReason ?? 0,
      'lastExitMessage': launch.lastExitMessage ?? ''
    };
    if (launch.lastExitDetailInfo !== undefined) {
      record['lastExitDetailInfo'] = launch.lastExitDetailInfo;
    }
    const text = JSON.stringify(record);
    this.append(`ability launch: ${text}`);
    try {
      const file = fileIo.openSync(`${this.ctx.filesDir}/${ability}-launch.json`,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      try {
        fileIo.writeSync(file.fd, text);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'save launch reason failed: %{public}s', JSON.stringify(err));
    }
  }

  private path(): string {
    if (!this.ctx) {
      return '';
    }
    return `${this.ctx.filesDir}/${DIAG_FILE}`;
  }

  vpn(session: string, message: string): void {
    this.append(`ts=${Date.now()} pid=${process.pid} session=${session} ${message}`);
  }

  append(line: string): void {
    const target = this.path();
    if (target.length === 0) {
      return;
    }
    try {
      let tail = '';
      let truncate = false;
      let exists = false;
      try {
        exists = fileIo.accessSync(target);
      } catch (probeErr) {
        exists = false;
      }
      if (exists) {
        const size = fileIo.statSync(target).size;
        if (size > DIAG_MAX_BYTES) {
          const old = fileIo.readTextSync(target);
          const from = Math.max(0, old.length - DIAG_KEEP_CHARS);
          tail = old.slice(from);
          truncate = true;
        }
      }
      const mode = truncate
        ? fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC
        : fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.APPEND;
      const file = fileIo.openSync(target, mode);
      try {
        if (truncate) {
          fileIo.writeSync(file.fd, `${tail}\n`);
        }
        fileIo.writeSync(file.fd, `${new Date().toISOString()} ${line}\n`);
      } finally {
        fileIo.closeSync(file);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, 'diag write failed: %{public}s', JSON.stringify(err));
    }
  }

  read(): string {
    const target = this.path();
    if (target.length === 0) {
      return '';
    }
    try {
      if (!fileIo.accessSync(target)) {
        return '';
      }
      return fileIo.readTextSync(target);
    } catch (err) {
      return `read diag failed: ${JSON.stringify(err)}`;
    }
  }

  clear(): boolean {
    const target = this.path();
    if (target.length === 0) {
      return false;
    }
    for (const path of [target, `${this.ctx!.filesDir}/vpn-events.log`]) {
      const f = fileIo.openSync(path,
        fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
      fileIo.closeSync(f);
    }
    return true;
  }

  /** 读一个小的辅助文件（如 control.txt：实际用了哪条控制通道）。 */
  readTiny(name: string): string {
    if (!this.ctx) {
      return '';
    }
    try {
      const path = `${this.ctx.filesDir}/${name}`;
      if (!fileIo.accessSync(path)) {
        return '';
      }
      return fileIo.readTextSync(path).trim();
    } catch (err) {
      return `err:${JSON.stringify(err)}`;
    }
  }
}