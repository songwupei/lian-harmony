/*
 * 奁 · 桥接垫片
 *
 * 由容器在入口 HTML 的 <head> 之后注入（见 ShimInjector.ets），保证它一定
 * 先于应用自己的脚本执行。应用不需要知道它的存在，只用 window.capsule。
 *
 * 它干三件事：
 *   1. 把平铺的 capsuleBridge.collectionInsert 包装成分层、语义化的
 *      window.capsule.collection('books').insert()
 *   2. 解掉 ArkTS 侧的 {ok, data} 信封：ok 时返回 data，失败时抛 Error
 *   3. 处理 ArkTS 侧做不了的事 —— 比如把 File 读成 base64
 *
 * ## 为什么是回调而不是 Promise
 *
 * ArkTS 侧的桥接方法**全部是同步的**：调用的瞬间返回，活派下去，算完再调
 * 本文件的 window.__capsuleDeliver(id, json) 送回来。这里用一个 pending 表
 * 把回调 ID 对回 Promise。
 *
 * 原本的设计是 ArkTS 方法声明成 async、登记进 asyncMethodList，JS 直接拿到
 * Promise。真机实测这条路不通 —— 同样的对象、同样的注册时机，
 * `ping()` 返回 'pong'，`pingAsync()` 却返回数字 0，Promise 和结果都被丢弃。
 * 详见 CapsuleBridge.ets 的类注释。
 */
(function () {
  'use strict';

  if (window.capsule) {
    return; // 已经装过了
  }

  var bridge = window.capsuleBridge;
  if (!bridge) {
    console.error('[capsule] 桥接未注入。这个页面不是通过奁打开的吗？');
    return;
  }

  var API_VERSION = 1;

  /** 等待回调的请求：id → settle(rawJson) */
  var pending = Object.create(null);
  var seq = 0;

  /** 单次调用最长等多久。超时不清理的话失败的请求会永远挂着。 */
  var CALL_TIMEOUT_MS = 30000;

  /**
   * **需要人来操作**的调用用这个超时。
   *
   * 文件保存要弹系统保存框，用户得在文件树里翻位置、可能还要改名字、
   * 撞上同名文件还得确认替换。真机实测一次就用了 **33 秒**，直接把 30 秒的
   * 默认预算撑爆了。
   *
   * 后果很隐蔽：**文件存下来了，应用却收到"桥接超时"**。用户看着保存框点了
   * 确认、文件也确实出现在文件管理器里，回到应用却发现"未保存"标记还在 ——
   * 他会以为没存上，再存一遍。
   *
   * 10 分钟是兜底：长到任何真人操作都碰不到，短到万一回调真丢了也不会
   * 永远挂着一个请求。
   */
  var HUMAN_TIMEOUT_MS = 10 * 60 * 1000;

  /**
   * 容器把结果送回来的入口。由 AppRunner 通过 runJavaScript 调用。
   * 必须是挂在 window 上的全局函数 —— runJavaScript 只能执行脚本片段。
   */
  window.__capsuleDeliver = function (id, rawJson) {
    var settle = pending[id];
    if (!settle) {
      // 超时后迟到的结果，直接丢
      return;
    }
    delete pending[id];
    settle(rawJson);
  };

  /**
   * 调一次桥接方法，返回 Promise。
   *
   * `timeoutMs` 省略时用默认预算；要等人操作的调用（比如弹保存框）得传
   * `HUMAN_TIMEOUT_MS`，否则会在用户还没选完的时候就超时。
   */
  function call(method, payload, timeoutMs) {
    var fn = bridge[method];
    if (typeof fn !== 'function') {
      return Promise.reject(new Error('桥接方法不存在: ' + method +
        '（可能是奁的版本太旧）'));
    }
    var budget = timeoutMs || CALL_TIMEOUT_MS;
    return new Promise(function (resolve, reject) {
      var id = 'c' + (++seq) + '_' + Date.now().toString(36);
      var done = false;

      var timer = setTimeout(function () {
        if (done) { return; }
        done = true;
        delete pending[id];
        reject(new Error('[' + method + '] 桥接超时（' + budget + 'ms 未返回）'));
      }, budget);

      pending[id] = function (raw) {
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        var res;
        try {
          res = JSON.parse(raw);
        } catch (e) {
          reject(new Error('[' + method + '] 桥接返回了非 JSON: ' +
            String(raw).slice(0, 200)));
          return;
        }
        if (!res || res.ok !== true) {
          var err = new Error('[' + method + '] ' +
            ((res && res.message) || '桥接拒绝了这次调用'));
          err.code = (res && res.error) || 'unknown';
          reject(err);
          return;
        }
        resolve(res.data);
      };

      try {
        fn.call(bridge, JSON.stringify(payload), id);
      } catch (e) {
        if (done) { return; }
        done = true;
        clearTimeout(timer);
        delete pending[id];
        reject(new Error('[' + method + '] 调用抛异常: ' + (e && e.message)));
      }
    });
  }

  /** 查询参数统一整理：允许 find() / find(query) / find(query, options)。 */
  function packQuery(name, query, options) {
    var p = { c: name };
    if (query) { p.q = query; }
    if (options) {
      if (options.sort) { p.sort = options.sort; }
      if (options.limit) { p.limit = options.limit; }
      if (options.skip) { p.skip = options.skip; }
      if (options.includeDeleted) { p.includeDeleted = true; }
    }
    return p;
  }

  function makeCollection(name) {
    if (typeof name !== 'string' || !/^[a-z][a-z0-9_]{0,31}$/.test(name)) {
      throw new Error('集合名非法（小写字母开头，只含小写字母/数字/下划线）: ' + name);
    }
    return {
      name: name,
      insert: function (doc) {
        // doc 先在这里序列化，ArkTS 侧只当字符串搬运，不做解析
        return call('collectionInsert', { c: name, doc: JSON.stringify(doc) });
      },
      find: function (query, options) {
        return call('collectionFind', packQuery(name, query, options));
      },
      findOne: function (query, options) {
        return call('collectionFindOne', packQuery(name, query, options));
      },
      update: function (query, patch) {
        return call('collectionUpdate',
          { c: name, q: query, patch: JSON.stringify(patch) });
      },
      remove: function (query) {
        return call('collectionDelete', { c: name, q: query });
      },
      count: function (query) {
        return call('collectionCount', { c: name, q: query });
      }
    };
  }

  /**
   * §4.1 的接口里这个方法是 delete()，但 delete 是 JS 保留字，
   * 写成方法名在部分解析器下不合法。内部叫 remove，对外两个名字都挂上。
   */
  function collectionWithAlias(name) {
    var c = makeCollection(name);
    c['delete'] = c.remove;
    return c;
  }

  /**
   * Blob/File → `{mime, data}`，data 是 base64（不含 `data:` 前缀）。
   *
   * 桥接只能传字符串，而这里要传的可能是任意二进制 —— 所以任何字节
   * 进出容器都要经过这个编解码。`assets.add` 和文件导出共用它。
   */
  function readAsBase64(blob) {
    return new Promise(function (resolve, reject) {
      var reader = new FileReader();
      reader.onerror = function () {
        reject(new Error('读取文件失败: ' + (blob && blob.name)));
      };
      reader.onload = function () {
        var url = String(reader.result);
        var comma = url.indexOf(',');
        if (comma < 0) {
          reject(new Error('FileReader 返回了意外格式'));
          return;
        }
        var mime = (url.slice(0, comma).match(/data:([^;]+)/) || [])[1] ||
          'application/octet-stream';
        resolve({ mime: mime, data: url.slice(comma + 1) });
      };
      reader.readAsDataURL(blob);
    });
  }

  /** 从文件名后缀推，推不出来就从 MIME 推。容器靠它给 Content-Type。 */
  function extOf(fileName, mime) {
    var dot = (fileName || '').lastIndexOf('.');
    var ext = dot >= 0 ? fileName.slice(dot + 1).toLowerCase() : '';
    if (/^[a-z0-9]{1,8}$/.test(ext)) {
      return ext;
    }
    return ({
      'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif',
      'image/webp': 'webp', 'image/svg+xml': 'svg',
      'application/pdf': 'pdf', 'text/plain': 'txt',
      'text/html': 'html', 'application/json': 'json'
    })[mime] || 'bin';
  }

  /** File / Blob → assets.add 的入参。 */
  function fileToAssetPayload(file, belongsTo) {
    return readAsBase64(file).then(function (r) {
      return {
        belongsTo: belongsTo || '',
        mime: r.mime,
        ext: extOf(file.name, r.mime),
        data: r.data
      };
    });
  }

  /**
   * 接管 `showSaveFilePicker` —— 让应用**自己的保存流程**能用。
   *
   * ## 为什么要接管，而不是让应用自己调
   *
   * ArkWeb 里 `showSaveFilePicker` 是**存在**的，但它继承了浏览器的规定：
   * 必须在真实用户手势里调用。bento 的自动更新流程是
   * 「点击 → await 下载 → 弹保存框」，那个 await 把手势消耗掉了，于是报：
   *
   *     Fail to execute showSaveFilePicker on window,
   *     must be handling a user gesture to show a file picker
   *
   * 这是浏览器定的规矩，从容器外面绕不过去。但**容器里的实现可以不遵守它**——
   * 真机验证过：`DocumentViewPicker.save()` 在没有手势的上下文里照样弹出保存框
   * （测法是从 onCreate 直接调，上下文里连一个触摸事件都没有）。
   *
   * ## 假 handle 的形状
   *
   * 应用拿到的对象要像 `FileSystemFileHandle`，因为它会按那个接口用：
   *
   *     const handle = await showSaveFilePicker({ suggestedName })
   *     const w = await handle.createWritable()
   *     await w.write(chunk)      // 可能多次
   *     await w.close()           // ← 到这里才真的过桥
   *
   * 数据先收在内存里，`close()` 时一次性交出去 —— 因为容器只能整份保存，
   * 没有"追加写入用户文件"的接口。
   *
   * **取消时抛 AbortError**，名字和真正的 API 一致：应用普遍会判断
   * `e.name === 'AbortError'` 来区分"用户取消"和"出错了"，如果这里抛一个
   * 普通 Error，用户每取消一次都会看到一条错误提示。
   */
  function installSaveFilePicker() {
    window.showSaveFilePicker = function (options) {
      var name = (options && options.suggestedName) || 'export.bin';

      function createWritable() {
        var chunks = [];
        var done = false;

        function flush() {
          var blob = new Blob(chunks);
          chunks = [];
          return readAsBase64(blob).then(function (r) {
            return call('fileSave', { name: name, mime: r.mime, data: r.data },
              HUMAN_TIMEOUT_MS);
          }).then(function (res) {
            if (!res || res.saved !== true) {
              throw abortError();
            }
            return undefined;
          });
        }

        return Promise.resolve({
          write: function (data) {
            if (done) { return Promise.reject(new Error('writable 已经关闭')); }
            chunks.push(data);
            return Promise.resolve();
          },
          close: function () {
            if (done) { return Promise.resolve(); }
            done = true;
            return flush();
          },
          abort: function () {
            done = true;
            chunks = [];
            return Promise.resolve();
          },
          // 有些实现会顺手调这两个，给个无害的空实现比让它报"不是函数"强
          seek: function () { return Promise.resolve(); },
          truncate: function () { return Promise.resolve(); }
        });
      }

      return Promise.resolve({
        kind: 'file',
        name: name,
        createWritable: createWritable,
        getFile: function () {
          return Promise.resolve(new Blob([]));
        }
      });
    };

    console.log('[capsule] showSaveFilePicker 已接管，保存会走容器的系统保存框');
  }

  /** 和浏览器同名同义的取消错误。 */
  function abortError() {
    try {
      return new DOMException('用户取消了保存', 'AbortError');
    } catch (e) {
      var err = new Error('用户取消了保存');
      err.name = 'AbortError';
      return err;
    }
  }

  window.capsule = {
    apiVersion: API_VERSION,

    /**
     * 容器信息。同步方法，不走回调通道 —— 桥接就绪检测用它，
     * 不该依赖一个可能还没接上的异步通道。
     */
    info: function () {
      try {
        return JSON.parse(bridge.infoSync());
      } catch (e) {
        return { appId: null, apiVersion: API_VERSION };
      }
    },

    /** SQLite/JSON1 能力自检。装机后第一件事就该跑它。 */
    diagnostics: function () { return call('diagnostics', {}); },

    collection: collectionWithAlias,

    assets: {
      /** add({belongsTo, file}) —— file 是 <input type=file> 拿到的 File/Blob */
      add: function (opts) {
        if (!opts || !opts.file) {
          return Promise.reject(new Error('assets.add 需要 { belongsTo, file }'));
        }
        return fileToAssetPayload(opts.file, opts.belongsTo)
          .then(function (payload) { return call('assetAdd', payload); });
      },
      list: function (opts) {
        return call('assetList', { belongsTo: (opts && opts.belongsTo) || null });
      },
      delete: function (id) {
        return call('assetDelete', { id: id });
      },
      deleteAll: function (opts) {
        if (!opts || !opts.belongsTo) {
          return Promise.reject(new Error('assets.deleteAll 需要 { belongsTo }'));
        }
        return call('assetDeleteAll', { belongsTo: opts.belongsTo });
      },
      /**
       * 同步返回，不用等桥接 —— 资产 URL 是纯拼装，没有 IO。
       * 立刻可用对 <img src> 很重要（渲染时机不能等 Promise）。
       */
      getUrl: function (assetId) {
        return 'lian://asset/' + assetId;
      }
    },

    meta: {
      get: function (key) { return call('metaGet', { key: key }); },
      set: function (key, value) { return call('metaSet', { key: key, value: value }); },
      remove: function (key) { return call('metaRemove', { key: key }); }
    },

    /**
     * 把内容存到用户选的位置。
     *
     *     await capsule.file.save('成绩单.csv', csvText)
     *     await capsule.file.save('画.png', canvas.toBlob(...))
     *
     * content 可以是字符串、Blob、ArrayBuffer。
     *
     * 返回 `{ saved, name, uri, size }` —— **用户取消时 saved 为 false，
     * 不抛异常**。取消是正常操作，不该和"出错了"用同一条通道，
     * 否则调用方每次都要先判断这是不是取消。
     *
     * 不知道 window.capsule 的应用（比如 bento）走的是上面接管过的
     * `showSaveFilePicker`，两条路最后都汇到 `fileSave` 这一个桥接方法。
     */
    file: {
      save: function (name, content) {
        var blob = (typeof Blob !== 'undefined' && content instanceof Blob)
          ? content : new Blob([content]);
        return readAsBase64(blob).then(function (r) {
          return call('fileSave', { name: name, mime: r.mime, data: r.data },
            HUMAN_TIMEOUT_MS);
        });
      }
    },

    // 尚未实现的模块。做成函数而不是 undefined，应用的报错信息会清楚得多。
    sync: {
      isConfigured: function () { return call('syncIsConfigured', {}); },
      export: function () { return call('syncExport', {}); },
      listRemote: function () { return call('syncList', {}); },
      import: function () { return call('syncImport', {}); }
    },

    peer: {
      send: function () { return call('peerSend', {}); },
      on: function () {
        throw new Error('peer.on 尚未实现（当前版本只提供 collection / assets / meta）');
      }
    }
  };

  /**
   * 把 window.localStorage 换成走容器的实现 —— 让**老一代应用**零改动就能持久化。
   *
   * 现有的 `.capsule` 应用（电梯小司机就是）不调 window.capsule，用的是
   * `localStorage.setItem(KEY, JSON.stringify(state))`。桌面版 Capsule 把这些
   * 内容存进 .capsule 的 doc_storage 表；这里存进 RDB 的 capsule_localstorage。
   *
   * 三条约束决定了这个实现的样子：
   *
   *  1. **读必须同步**。应用第一行就可能 getItem()，而 localStorage 的接口
   *     本来就没有异步版本。所以数据在服务端渲染时已经同步注入到
   *     window.__capsuleLSSeed（见 ShimInjector），这里只做内存副本。
   *  2. **写不能阻塞**。原生的 setItem 是同步返回的，应用写完就往下走。
   *     落盘是 fire-and-forget，失败只记日志、不抛 —— 抛出去会打乱应用的
   *     控制流，而原生的 setItem 只有在配额溢出时才抛。
   *  3. **键序要稳**。原生 Storage 的 key(i) 按插入顺序，应用可能靠它遍历。
   */
  function installLocalStorageMirror() {
    var seed = window.__capsuleLSSeed;
    if (!seed || typeof seed !== 'object') {
      seed = {};
    }

    var data = Object.create(null);
    var keys = [];
    Object.keys(seed).forEach(function (k) {
      data[k] = String(seed[k]);
      keys.push(k);
    });

    function persist(method, payload) {
      try {
        call(method, payload).catch(function (e) {
          console.warn('[capsule] localStorage 落盘失败: ' + (e && e.message));
        });
      } catch (e) {
        console.warn('[capsule] localStorage 落盘异常: ' + e.message);
      }
    }

    var mirror = {
      get length() { return keys.length; },
      key: function (i) {
        var n = Number(i) || 0;
        return (n >= 0 && n < keys.length) ? keys[n] : null;
      },
      getItem: function (k) {
        var s = String(k);
        return Object.prototype.hasOwnProperty.call(data, s) ? data[s] : null;
      },
      setItem: function (k, v) {
        var s = String(k);
        var val = String(v);
        if (!Object.prototype.hasOwnProperty.call(data, s)) {
          keys.push(s);
        }
        data[s] = val;
        persist('lsSet', { key: s, value: val });
      },
      removeItem: function (k) {
        var s = String(k);
        if (!Object.prototype.hasOwnProperty.call(data, s)) {
          return;
        }
        delete data[s];
        var i = keys.indexOf(s);
        if (i >= 0) { keys.splice(i, 1); }
        persist('lsRemove', { key: s });
      },
      clear: function () {
        data = Object.create(null);
        keys = [];
        persist('lsClear', {});
      }
    };

    // 优先用 defineProperty 覆写 getter（原生 localStorage 就是这么挂上去的）；
    // 某些实现下 window.localStorage 不可配置，退回直接赋值。
    try {
      Object.defineProperty(window, 'localStorage', {
        configurable: true,
        get: function () { return mirror; }
      });
    } catch (e) {
      try {
        window.localStorage = mirror;
      } catch (e2) {
        console.error('[capsule] 无法接管 localStorage，应用数据不会持久化: ' +
          e2.message);
        return;
      }
    }
    console.log('[capsule] localStorage 已接管，种子 ' + keys.length + ' 个键');
  }

  // 让应用知道现在是跑在容器里，而不是浏览器降级路径
  document.documentElement.setAttribute('data-capsule', '1');

  installLocalStorageMirror();
  installSaveFilePicker();
})();
