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
  RcpTransport, DavError, basicAuth, describeStatus, downloadText
} from './webdav/RcpTransport';

export {
  probeJianguoyun, ProbeReport, ProbeStep, JIANGUOYUN_DAV,
  probeConnectivity, NetCheck
} from './webdav/Probe';
