import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ASSETS_TABLE, RdbManager } from '../db/RdbManager';
import { assetUrl } from '../web/LianScheme';
import { errMessage, fail, ok, optString, parseEnvelope, reqString } from './Payload';
import { newAssetId, nowIso } from './IdGen';
import { readAllBytes } from '../services/FileAccess';

const TAG: string = 'AssetApi';

/** 单个资产上限。桥接只能传字符串，二进制走 base64 会膨胀 33%，太大容易 OOM。 */
const MAX_ASSET_BYTES: number = 20 * 1024 * 1024;

/** 扩展名白名单，同时决定 assetId 的后缀（lian:// 路由据此推 MIME）。 */
const EXT_RE: RegExp = /^[a-z0-9]{1,8}$/;

/**
 * 二进制资产。
 *
 * 文件落在 `filesDir/assets/{appId}/{assetId}` —— 按 appId 分目录而不是全局
 * 平铺，这样 lian:// 路由只需要 host（=当前 appId）+ 资产 ID 就能定位，
 * 不需要额外查表，也不可能读到别的应用的文件。
 *
 * assetId 自带扩展名（`asset_lx3k9a_b2c1.png`）：路由是靠路径后缀推 MIME 的，
 * 不带扩展名的话 <img src> 会收到 application/octet-stream 而显示不出来。
 *
 * 元数据在共享的 lian_assets 表里，用 app_id 列隔离 —— 和文档走同一套思路。
 * 二进制本身不入库：文档里放 BLOB 会让每次查询都拖着大字段走，
 * 而且 .lian 的增量更新是按文件哈希做的，放在文件系统才对得上。
 */
export class AssetApi {
  private db: RdbManager;
  private filesDir: string;

  constructor(db: RdbManager, filesDir: string) {
    this.db = db;
    this.filesDir = filesDir;
  }

  private dirOf(appId: string): string {
    return `${this.filesDir}/assets/${appId}`;
  }

  /**
   * 新增资产。payload:
   * `{ belongsTo, mime, ext, data: '<base64>' }`
   * 返回 `{id, url}`，H5 之后用 url 引用它。
   *
   * 为什么走 base64：registerJavaScriptProxy 的参数只支持基础类型，传不了
   * Blob/ArrayBuffer。应用侧 FileReader.readAsDataURL 拿到的本来就是 base64，
   * 直接递过来最省事。代价是 33% 体积膨胀 —— 这是文档没写、
   * 实现时才暴露的细节，记在 NOTES.md。
   */
  async add(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const belongsTo: string = optString(p, 'belongsTo') ?? '';
      const mime: string = optString(p, 'mime') ?? 'application/octet-stream';
      const ext: string = (optString(p, 'ext') ?? '').toLowerCase();
      const data: string = reqString(p, 'data');
      if (ext.length > 0 && !EXT_RE.test(ext)) {
        throw new Error(`扩展名非法: ${ext}`);
      }

      // 先粗算 base64 的原始大小，避免解码出一个巨大 buffer 才发现超限
      const approx: number = Math.floor(data.length * 3 / 4);
      if (approx > MAX_ASSET_BYTES) {
        throw new Error(`资产超过 ${Math.floor(MAX_ASSET_BYTES / 1024 / 1024)}MB 上限`);
      }

      const id: string = ext.length > 0 ? `${newAssetId()}.${ext}` : newAssetId();
      const dir: string = this.dirOf(appId);
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }

      const bytes: Uint8Array = new util.Base64Helper().decodeSync(data);
      // writeSync 只接受 ArrayBuffer；Uint8Array 可能是视图，按 byteOffset 精确切
      const ab: ArrayBuffer = bytes.buffer.slice(
        bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      const file = fs.openSync(`${dir}/${id}`,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(file.fd, ab);
      } finally {
        fs.closeSync(file);
      }

      // _updated_at 必须和 created_at 一起写：同步靠它判胜负，
      // 留空的话这一行在所有比较里都是最旧的，永远输给云端的任何版本
      const now: string = nowIso();
      await this.db.require().executeSql(
        `INSERT INTO ${ASSETS_TABLE} (app_id, _id, belongs_to, mime, bytes, created_at, _updated_at) ` +
        `VALUES (?, ?, ?, ?, ?, ?, ?)`,
        [appId, id, belongsTo, mime, bytes.byteLength, now, now]);
      hilog.info(0x0000, TAG, '资产已写入: %{public}s (%{public}d 字节)', id, bytes.byteLength);
      return ok(JSON.stringify({ id: id, url: assetUrl(id) }));
    } catch (err) {
      return fail('assets.add', errMessage(err));
    }
  }

  /**
   * 列出资产。payload: `{ belongsTo? }`，不传则列出本应用全部。
   * 返回 `[{id, url, belongsTo, mime, bytes}]`。
   */
  async list(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const belongsTo: string | null = optString(p, 'belongsTo');
      // `_deleted = 0`：软删的行是留给同步的墓碑，应用不该看见它们，
      // 否则"删掉的照片又出现在列表里"（虽然点开读不到内容）
      let sql: string = `SELECT _id, belongs_to, mime, bytes FROM ${ASSETS_TABLE} ` +
        `WHERE app_id = ? AND _deleted = 0`;
      const args: relationalStore.ValueType[] = [appId];
      if (belongsTo !== null) {
        sql += ' AND belongs_to = ?';
        args.push(belongsTo);
      }
      sql += ' ORDER BY created_at ASC';

      const rs: relationalStore.ResultSet = await this.db.require().querySql(sql, args);
      const items: string[] = [];
      try {
        while (rs.goToNextRow()) {
          const id: string = rs.getString(rs.getColumnIndex('_id'));
          const bt: string = rs.getString(rs.getColumnIndex('belongs_to'));
          const mime: string = rs.getString(rs.getColumnIndex('mime'));
          const bytes: number = rs.getLong(rs.getColumnIndex('bytes'));
          items.push(`{"id":${JSON.stringify(id)},"url":${JSON.stringify(assetUrl(id))},` +
            `"belongsTo":${JSON.stringify(bt)},"mime":${JSON.stringify(mime)},"bytes":${bytes}}`);
        }
      } finally {
        rs.close();
      }
      return ok(`[${items.join(',')}]`);
    } catch (err) {
      return fail('assets.list', errMessage(err));
    }
  }

  /**
   * 单个资产的元数据。payload: `{ id }`，不存在返回 null。
   *
   * 字段和 `list()` 里的一项保持一致 —— 同一个东西在两处有不同形状，
   * 调用方就得记两套。
   */
  async getMeta(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const id: string = reqString(p, 'id');
      const rs: relationalStore.ResultSet = await this.db.require().querySql(
        `SELECT _id, belongs_to, mime, bytes FROM ${ASSETS_TABLE} ` +
        `WHERE app_id = ? AND _id = ? AND _deleted = 0`, [appId, id]);
      try {
        if (!rs.goToNextRow()) {
          return ok('null');
        }
        const mime: string = rs.getString(rs.getColumnIndex('mime'));
        const bytes: number = rs.getLong(rs.getColumnIndex('bytes'));
        const bt: string = rs.getString(rs.getColumnIndex('belongs_to'));
        return ok(`{"id":${JSON.stringify(id)},"url":${JSON.stringify(assetUrl(id))},` +
          `"belongsTo":${JSON.stringify(bt)},"mime":${JSON.stringify(mime)},` +
          `"bytes":${bytes}}`);
      } finally {
        rs.close();
      }
    } catch (err) {
      return fail('assets.getMeta', errMessage(err));
    }
  }

  /**
   * 读出资产的字节。payload: `{ id }`，返回 `{dataBase64}` 或 null。
   *
   * 走 base64 是因为桥接只能传字符串 —— 和 `add` 那边是同一个限制，
   * 只是方向相反。垫片负责解码，应用拿到的是 Uint8Array。
   *
   * **大文件优先用 `getUrl()`**：那条走 `lian://` 资源请求，字节直接流到
   * `<img>`/`<video>`，不经过桥接、也不在两边各存一份 base64。
   */
  async readBytes(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const id: string = reqString(p, 'id');
      // 墓碑行即使文件还在（比如删除时文件删失败了、或者别的设备刚推来墓碑）
      // 也不该读得出内容 —— 列表里已经看不见它了，读得到才奇怪
      if (await this.isTombstoned(appId, id)) {
        return ok('null');
      }
      const path: string = `${this.dirOf(appId)}/${id}`;
      if (!fs.accessSync(path)) {
        return ok('null');
      }
      const bytes: ArrayBuffer = readAllBytes(path);
      const b64: string = new util.Base64Helper()
        .encodeToStringSync(new Uint8Array(bytes));
      return ok(JSON.stringify({ dataBase64: b64 }));
    } catch (err) {
      return fail('assets.readBytes', errMessage(err));
    }
  }

  /**
   * 删除单个资产。payload: `{ id }`
   *
   * ## 软删：文件立刻删，行留成墓碑
   *
   * 文件可以马上删（磁盘立刻释放，用户要的就是这个）。**行不能真删** ——
   * 行没了，同步在另一端就看不到"这个资产被删了"，下次同步会把它从云端
   * 原样下回来。用户看到的是"删掉的照片自己回来了"，这是最像数据损坏的
   * 一类 bug。
   *
   * 代价是 `lian_assets` 会持续长墓碑，将来需要按时间清理。
   */
  async remove(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const id: string = reqString(p, 'id');
      await this.deleteFile(appId, id);
      await this.db.require().executeSql(
        `UPDATE ${ASSETS_TABLE} SET _deleted = 1, _updated_at = ? ` +
        `WHERE app_id = ? AND _id = ?`, [nowIso(), appId, id]);
      return ok('true');
    } catch (err) {
      return fail('assets.delete', errMessage(err));
    }
  }

  /** 删除某个归属下的全部资产。payload: `{ belongsTo }`，返回删除条数。 */
  async deleteAll(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const belongsTo: string = reqString(p, 'belongsTo');

      const rs: relationalStore.ResultSet = await this.db.require().querySql(
        `SELECT _id FROM ${ASSETS_TABLE} WHERE app_id = ? AND belongs_to = ?`,
        [appId, belongsTo]);
      const ids: string[] = [];
      try {
        while (rs.goToNextRow()) {
          ids.push(rs.getString(rs.getColumnIndex('_id')));
        }
      } finally {
        rs.close();
      }

      for (let i = 0; i < ids.length; i++) {
        await this.deleteFile(appId, ids[i]);
      }
      // 文件删完再改行：反过来一旦中途失败，就成了"文件在但没人知道"的垃圾。
      // 同样置墓碑不删行 —— 理由见 remove()
      await this.db.require().executeSql(
        `UPDATE ${ASSETS_TABLE} SET _deleted = 1, _updated_at = ? ` +
        `WHERE app_id = ? AND belongs_to = ?`, [nowIso(), appId, belongsTo]);
      return ok(JSON.stringify(ids.length));
    } catch (err) {
      return fail('assets.deleteAll', errMessage(err));
    }
  }

  /** 这一行是不是墓碑（`_deleted = 1`）。不存在的行也算 —— 读不出内容 */
  private async isTombstoned(appId: string, id: string): Promise<boolean> {
    const rs: relationalStore.ResultSet = await this.db.require().querySql(
      `SELECT _deleted FROM ${ASSETS_TABLE} WHERE app_id = ? AND _id = ?`, [appId, id]);
    try {
      if (!rs.goToNextRow()) {
        return true;
      }
      return rs.getLong(rs.getColumnIndex('_deleted')) !== 0;
    } finally {
      rs.close();
    }
  }

  /** 文件不存在不算失败 —— 目标状态已经达成。 */
  private async deleteFile(appId: string, id: string): Promise<void> {
    const path: string = `${this.dirOf(appId)}/${id}`;
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '删除资产文件失败（继续删元数据）: %{public}s %{public}s',
        id, JSON.stringify(err));
    }
  }
}
