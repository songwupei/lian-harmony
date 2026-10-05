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

  /** 调一次桥接方法，返回 Promise。 */
  function call(method, payload) {
    var fn = bridge[method];
    if (typeof fn !== 'function') {
      return Promise.reject(new Error('桥接方法不存在: ' + method +
        '（可能是奁的版本太旧）'));
    }
    return new Promise(function (resolve, reject) {
      var id = 'c' + (++seq) + '_' + Date.now().toString(36);
      var done = false;

      var timer = setTimeout(function () {
        if (done) { return; }
        done = true;
        delete pending[id];
        reject(new Error('[' + method + '] 桥接超时（' + CALL_TIMEOUT_MS + 'ms 未返回）'));
      }, CALL_TIMEOUT_MS);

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

  /** File / Blob / dataURL → {mime, ext, data} */
  function fileToAssetPayload(file, belongsTo) {
    return new Promise(function (resolve, reject) {
      var reader = new FileReader();
      reader.onerror = function () {
        reject(new Error('读取文件失败: ' + (file && file.name)));
      };
      reader.onload = function () {
        var url = String(reader.result);
        var comma = url.indexOf(',');
        if (comma < 0) {
          reject(new Error('FileReader 返回了意外格式'));
          return;
        }
        var meta = url.slice(0, comma);          // data:image/png;base64
        var data = url.slice(comma + 1);
        var mime = (meta.match(/data:([^;]+)/) || [])[1] || 'application/octet-stream';
        var dot = (file.name || '').lastIndexOf('.');
        var ext = dot >= 0 ? file.name.slice(dot + 1).toLowerCase() : '';
        if (!/^[a-z0-9]{1,8}$/.test(ext)) {
          // 扩展名没法用就从 MIME 推一个，否则 lian:// 给不出正确的 Content-Type
          ext = ({ 'image/png': 'png', 'image/jpeg': 'jpg', 'image/gif': 'gif',
            'image/webp': 'webp', 'image/svg+xml': 'svg',
            'application/pdf': 'pdf' })[mime] || 'bin';
        }
        resolve({ belongsTo: belongsTo || '', mime: mime, ext: ext, data: data });
      };
      reader.readAsDataURL(file);
    });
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
})();
