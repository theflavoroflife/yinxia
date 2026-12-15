// 音匣网页端的启动脚本（design.md §23.5）。flutter build web 会把下面两个
// 占位符换成引擎的加载器（flutter.js 的内容）和这一版的构建配置，产物里的
// flutter_bootstrap.js 就是这个文件去掉占位符的样子。
//
// 和 Flutter 缺省生成的启动脚本有两处不同：
//  · 不传 serviceWorkerSettings，也就是不注册 service worker。缺省脚本靠
//    service worker 把网页文件缓存到浏览器里离线用；这里的网页文件由音匣自己
//    提供（web_static.dart：no-cache + ETag，每次都问一下、没变就 304），
//    浏览器里再留一份缓存只会让升级之后还开着旧页面，而网页端离线本来就不能用
//    （曲库和音频都在电脑上）。Flutter 的 service worker 已经标了废弃。
//  · 加载期间页面上有一行「正在加载音匣…」（index.html 里的 #yx-loading）：
//    界面起来之后删掉，加载失败时把原因写进去，别只剩一片空白。
//
// 没有改 wasmAllowList（design.md §13.1）：加载器缺省只让 Chrome / Edge 走
// WASM，Safari 和火狐走同一份产物里的 dart2js 版本，一样能用。
{{flutter_js}}
{{flutter_build_config}}
(function () {
  var loading = document.getElementById('yx-loading');

  function fail(error) {
    var message = error && error.message ? error.message : String(error);
    console.error(error);
    if (!loading) return;
    loading.style.whiteSpace = 'pre-wrap';
    loading.style.padding = '24px';
    loading.textContent = '音匣没能加载：' + message;
  }

  // 给同一次构建产出的 main.dart.wasm / main.dart.mjs / main.dart.js 挂上同一个
  // 内容哈希查询串：GitHub Pages 对静态文件带 10 分钟 max-age=600 缓存，若浏览器
  // 把旧版 main.dart.mjs 和新版 main.dart.wasm 混在一起加载，dart2wasm 压缩后的
  // 导入表槽位会错位（表现为 TypeError: x0.xxx is not a function）。
  var wasmHash =
    _flutter &&
    _flutter.buildConfig &&
    _flutter.buildConfig.wasmHashes &&
    _flutter.buildConfig.wasmHashes['main.dart.wasm'];
  if (wasmHash && _flutter.buildConfig.builds) {
    var vTag = '?v=' + wasmHash.slice(0, 12);
    for (var i = 0; i < _flutter.buildConfig.builds.length; i++) {
      var b = _flutter.buildConfig.builds[i];
      if (b.mainWasmPath && b.mainWasmPath.indexOf('?') < 0) {
        b.mainWasmPath += vTag;
      }
      if (b.jsSupportRuntimePath && b.jsSupportRuntimePath.indexOf('?') < 0) {
        b.jsSupportRuntimePath += vTag;
      }
      if (b.mainJsPath && b.mainJsPath.indexOf('?') < 0) {
        b.mainJsPath += vTag;
      }
    }
  }

  _flutter.loader.load({
    onEntrypointLoaded: async function (engineInitializer) {
      try {
        var appRunner = await engineInitializer.initializeEngine();
        await appRunner.runApp();
        if (loading) loading.remove();
      } catch (error) {
        fail(error);
      }
    },
  }).catch(fail);
})();
