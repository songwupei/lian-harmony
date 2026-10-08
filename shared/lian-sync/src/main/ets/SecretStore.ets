import { huks } from '@kit.UniversalKeystoreKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const DOMAIN: number = 0x0000;
const TAG: string = 'SecretStore';

/**
 * 密钥别名。
 *
 * **改这个字符串等于把已存的凭据弄丢** —— 旧密钥打不开新别名下的数据，
 * 用户会看到"账号密码不对"，而实际上是密钥换了。
 *
 * 从咿呀毅芽搬过来时这里必须改：那台设备上是 `habit_dav_secret_v1`，
 * 沿用的话两边的密钥会互相干扰。**现在改是唯一无代价的时机** —— 奁还没发布，
 * 没有已存的数据。发布之后再改就得写迁移。
 */
const KEY_ALIAS: string = 'lian_dav_secret_v1';

/** 存储前缀。带它 = 密文，不带 = 明文（见类注释里的降级说明）。 */
const PREFIX: string = 'enc:v1:';

/**
 * HUKS 的「这个实体不存在」错误码。查询密钥时它是**异常**，不是 false。
 * 见 `ensureKey` 里那段 —— 把它和"真失败"混在一起会导致密钥永远生成不出来。
 */
const HUKS_NOT_EXIST: number = 12000011;

/**
 * GCM 的 AEAD 认证标签长度固定 16 字节，NONCE 固定 12 字节。
 * 两个都是规格写死的，不是调出来的。对不上就直接报错，别拿长度可疑的数据
 * 去解密 —— 那样只会得到"认证失败"，看不出其实是格式问题。
 */
const TAG_LEN: number = 16;
const NONCE_LEN: number = 12;

/**
 * 网盘凭据的加密存取（Huks，AES-256-GCM）。
 *
 * ## 为什么只加密、不做别的
 *
 * 要防的是**能读到应用沙箱的人**：设备被 root、被取证工具拖走、备份被解包。
 * 这类人拿到 preferences 文件就能看到明文密码，而那个密码能登进用户的网盘 ——
 * 里面是他所有应用的全部数据。
 *
 * Huks 的密钥由系统保管，**密钥本身不在应用沙箱里**，所以就算把 preferences
 * 文件整个拷走也解不开。这不是"加密了一下"，是密钥拿不到。
 *
 * ## 加密失败怎么办
 *
 * **不阻断功能。** 有些设备/系统版本上 Huks 可能不可用（没有安全芯片、
 * 系统被改动）。那种情况下退回明文存 —— 用户至少还能用。但 `available`
 * 会变成 false，**界面必须把这件事说出来**：悄悄退回明文而用户以为已经
 * 加密了，比不加密更糟。
 *
 * ## 存储格式
 *
 *   enc:v1:<base64 密文+tag+nonce>
 *
 * 没有前缀的值当明文读。奁还没发布过，磁盘上不会有历史明文，这条分支是留着
 * 给"将来某台设备上 Huks 不可用、只能明文存"的情况的 —— 那时读得回来，
 * 才不会因为一次降级就把用户的配置变成一堆打不开的数据。
 */
export class SecretStore {
  /**
   * Huks 到底能不能用。false = 正在明文存。
   * 界面据此显示提示 —— 别让用户以为加密了而其实没有。
   */
  static available: boolean = true;

  /** 已经确认过密钥存在，不用每次都问系统 */
  private static keyReady: boolean = false;

  /* ---------------- 密钥 ---------------- */

  /**
   * 密钥参数。
   *
   * **不要加 `HUKS_TAG_KEY_STORAGE_FLAG`** —— `HuksKeyStorageType` 整个枚举
   * 从 API 10 起就废弃了（编译会报 `HUKS_STORAGE_PERSISTENT has been deprecated`）。
   * `generateKeyItem` 生成的密钥默认就是持久的，不需要这个标签。
   */
  private static keyParams(): huks.HuksParam[] {
    return [
      { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
      { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
      {
        tag: huks.HuksTag.HUKS_TAG_PURPOSE,
        value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT | huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT
      },
      { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
      { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE }
    ];
  }

  /**
   * 确保设备上有一把可用于加解密的 AES 密钥。已存在就直接返回。
   *
   * ## `isKeyItemExist` 在密钥不存在时**抛异常**，不是返回 false
   *
   * 真机实测：密钥还没生成时它 reject，错误码 `12000011`
   * （"The entity does not exist."）。日志形如
   * `HksKeyExist: leave KeyExist, result = -13`。
   *
   * 第一版把它和"Huks 坏了"一起 catch 了，后果很隐蔽：**只有"密钥已存在"
   * 才能走到 `keyReady = true`，而密钥恰恰要先生成才会存在** —— 于是第一次
   * 使用永远生成不出密钥，每次都退回明文，用户看到的是"这台设备上无法加密"。
   *
   * 所以这里必须**把"不存在"和"真失败"分开**：前者是正常流程的一部分。
   */
  private static async ensureKey(): Promise<boolean> {
    if (SecretStore.keyReady) {
      return true;
    }

    let exist: boolean = false;
    try {
      exist = await huks.isKeyItemExist(KEY_ALIAS, {
        properties: SecretStore.keyParams()
      } as huks.HuksOptions);
    } catch (e) {
      const err = e as BusinessError;
      if (err.code !== HUKS_NOT_EXIST) {
        hilog.error(DOMAIN, TAG, '查询密钥失败(code=%{public}d)：%{public}s',
          err.code, err.message);
        SecretStore.available = false;
        return false;
      }
      exist = false;              // 密钥还没生成过 —— 正常，往下走去生成
    }

    if (!exist) {
      try {
        await huks.generateKeyItem(KEY_ALIAS, {
          properties: SecretStore.keyParams()
        } as huks.HuksOptions);
        hilog.info(DOMAIN, TAG, '已生成网盘凭据的加密密钥');
      } catch (e) {
        const err = e as BusinessError;
        hilog.error(DOMAIN, TAG, '生成密钥失败(code=%{public}d)：%{public}s',
          err.code, err.message);
        SecretStore.available = false;
        return false;
      }
    }

    SecretStore.keyReady = true;
    return true;
  }

  /* ---------------- 加解密 ----------------
   *
   * ## GCM 的 AE tag 为什么单独拆出来
   *
   * 官方规格（《加密/解密介绍及算法规格》）：AES/GCM/NoPadding 下，
   * **不指定 NONCE 时，返回数据按「密文 + AEAD(16) + NONCE(12)」拼接**；
   * 而解密时 **NONCE 和 AEAD 都是必选参数**，AE tag 要单独用
   * `HUKS_TAG_AE_TAG` 传进去。
   *
   * 所以这里**不自己造 nonce**，让 HUKS 按规格拼好；解密时再按同样的
   * 布局拆成三段传回去。第一版实现是自己传 nonce、把 tag 拼在密文尾巴上、
   * 解密时又没传 AE tag —— 那样是解不开的。
   */

  /** 加密。返回带前缀的字符串。失败时抛异常，不偷偷返回明文。 */
  static async encrypt(plain: string): Promise<string> {
    if (!await SecretStore.ensureKey()) {
      throw new Error('这台设备上 Huks 不可用');
    }
    const data: Uint8Array = new util.TextEncoder().encodeInto(plain);

    // 注意：**参数里不出现 HUKS_TAG_NONCE** —— 由 HUKS 生成并拼在返回数据里
    const opt: huks.HuksOptions = {
      properties: [
        { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
        { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
        { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_ENCRYPT },
        { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
        { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE }
      ]
    } as huks.HuksOptions;

    /* **一次性模式**：inData 在 initSession 就传进去，finishSession 用同一份
       options —— 中间**不调 updateSession**。
       真机实测：拆成 update + finish 两步时 finishSession 返回 null，
       报 "Cannot read property outData of null"。分段那套是给大数据（>100K）
       用的，GCM 这种短数据走一次性。 */
    const oneShot: huks.HuksOptions = {
      properties: opt.properties, inData: data
    } as huks.HuksOptions;
    const handle: huks.HuksSessionHandle = await huks.initSession(KEY_ALIAS, oneShot);
    const finished: huks.HuksReturnResult = await huks.finishSession(handle.handle, oneShot);

    const blob: Uint8Array = finished.outData === undefined ? new Uint8Array(0) : finished.outData;
    if (blob.length <= TAG_LEN + NONCE_LEN) {
      throw new Error('加密结果长度异常：' + blob.length);
    }
    const b64: util.Base64Helper = new util.Base64Helper();
    return PREFIX + b64.encodeToStringSync(blob);
  }

  /**
   * 解密。**没有前缀的值原样返回** —— 调用方不用自己判断新旧格式。
   */
  static async decrypt(stored: string): Promise<string> {
    if (!stored.startsWith(PREFIX)) {
      return stored;
    }
    if (!await SecretStore.ensureKey()) {
      throw new Error('这台设备上 Huks 不可用，解不开已加密的凭据');
    }
    const b64: util.Base64Helper = new util.Base64Helper();
    const blob: Uint8Array = b64.decodeSync(stored.substring(PREFIX.length));
    if (blob.length <= TAG_LEN + NONCE_LEN) {
      throw new Error('加密数据的长度不对');
    }

    // 按「密文 + AEAD(16) + NONCE(12)」拆回去
    const cipherLen: number = blob.length - TAG_LEN - NONCE_LEN;
    const cipher: Uint8Array = blob.subarray(0, cipherLen);
    const tag: Uint8Array = blob.subarray(cipherLen, cipherLen + TAG_LEN);
    const nonce: Uint8Array = blob.subarray(cipherLen + TAG_LEN);

    const opt: huks.HuksOptions = {
      properties: [
        { tag: huks.HuksTag.HUKS_TAG_ALGORITHM, value: huks.HuksKeyAlg.HUKS_ALG_AES },
        { tag: huks.HuksTag.HUKS_TAG_KEY_SIZE, value: huks.HuksKeySize.HUKS_AES_KEY_SIZE_256 },
        { tag: huks.HuksTag.HUKS_TAG_PURPOSE, value: huks.HuksKeyPurpose.HUKS_KEY_PURPOSE_DECRYPT },
        { tag: huks.HuksTag.HUKS_TAG_BLOCK_MODE, value: huks.HuksCipherMode.HUKS_MODE_GCM },
        { tag: huks.HuksTag.HUKS_TAG_PADDING, value: huks.HuksKeyPadding.HUKS_PADDING_NONE },
        { tag: huks.HuksTag.HUKS_TAG_NONCE, value: nonce },
        { tag: huks.HuksTag.HUKS_TAG_AE_TAG, value: tag }
      ]
    } as huks.HuksOptions;

    // 同上：解密也走一次性模式，不调 updateSession
    const oneShot: huks.HuksOptions = {
      properties: opt.properties, inData: cipher
    } as huks.HuksOptions;
    const handle: huks.HuksSessionHandle = await huks.initSession(KEY_ALIAS, oneShot);
    const finished: huks.HuksReturnResult = await huks.finishSession(handle.handle, oneShot);

    if (finished.outData === undefined) {
      throw new Error('解密没有返回数据');
    }
    return new util.TextDecoder().decodeToString(finished.outData);
  }

  /** 是不是已经加密过的值。界面用它判断要不要提示"正在明文存" */
  static isEncrypted(stored: string): boolean {
    return stored.startsWith(PREFIX);
  }
}
