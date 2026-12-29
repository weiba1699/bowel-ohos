export const startBridge: (dir: string, onEmit: (name: string, payload: string) => void) => number;
/** 只设置 Go 内核的 appDir，不启动 bridge。供 :vpn 扩展跑隧道时使用。 */
export const setAppDir: (dir: string) => number;
export const detachBridge: () => void;
export const callBridge: (method: string, payload: string) => string;
export const setVpnStatus: (status: string, error: string) => void;
export const setAppRules: (on: boolean) => void;
export const listenTun: (sockPath: string) => number;
/** 直接启动 TUN：C++ 侧 dup fd 后交给 Go，原 fd 仍归平台。返回 0 或负 errno。 */
export const startTunnel: (fd: number, session?: string) => number;
/** 提交有序异步停止；tunnelStopping 变 false 后才能销毁平台连接。 */
export const stopTunnel: () => void;
export const tunnelStopping: () => boolean;
export const tunnelRunning: () => boolean;
export const tunnelStats: () => string;
export const sendTunFd: (sockPath: string, fd: number, timeoutMs?: number) => number;
