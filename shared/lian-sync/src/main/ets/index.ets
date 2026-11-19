/**
 * lian-sync —— 奁·简 共用的同步层。
 *
 * 目前只有 WebDAV 传输和连通性探针。后续按 `ARCHITECTURE.md` §4.1 补齐：
 *   auth/    加密与配置存取（HUKS / PBKDF2）
 *   webdav/  MockTransport、WebDavClient（重试+限流）、ETagCache
 *   pack/    .lian 打包、Merkle 树、Ed25519 验签
 *   sync/    SyncService 统一入口
 */

export {
  DavResponse, TransportEntry, RequestOptions, WebDavTransport,
  joinPath, parseMultiStatus
} from './webdav/Transport';

export {
  RcpTransport, DavError, basicAuth, downloadText, downloadBytes
} from './webdav/RcpTransport';

// 同步用的存储后端抽象。和上面的 WebDavTransport 是两条线：
// 那个只有 test/mkcol/put/get/propfind，表达不了条件写，同步用不上。
export {
  Backend, StorageEntry, WriteOutcome, CheckStep,
  retryableStatus, describeStatus as describeHttpStatus, RETRY_BACKOFF_MS
} from './webdav/Backend';

export { WebDavBackend } from './webdav/WebDavBackend';

// 本机目录当成网盘。**用途是测试替身** —— 一个能直接打开、手改、再同步的
// 假网盘，把合并逻辑的验证从"编译装机看屏幕"里拿出来。见文件头。
export { LocalBackend } from './webdav/LocalBackend';

// 凭据加密（Huks AES-256-GCM）。放在模块根而不是 webdav/ 下：
// 它存的是"网盘凭据"，不是 WebDAV 协议的一部分——换个后端也照样用它。
export { SecretStore } from './SecretStore';

export { diagnose, diagnoseWebDav } from './webdav/Diagnose';

export {
  probeJianguoyun, ProbeReport, ProbeStep, JIANGUOYUN_DAV,
  probeConnectivity, NetCheck
} from './webdav/Probe';
