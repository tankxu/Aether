#if DEBUG
import Foundation

/// 调试用的代理自检插件（启动参数 -AetherMITMProto）：一个 Surge 模块，覆盖规则引擎的每类规则和脚本接口。
/// 打开 https://example.com/ 后页面底部显示每一项的结果（也写在 window.__mitmResults）
@MainActor
enum PluginSelfTest {
    static func install() {
        let files = [
            "harness.js": "const html = \(jsString(harness));\n" + #"""
            let body = $response.body;
            if (typeof body === 'string') body = body.replace(/<\/body>/i, html + '</body>');
            $done({ body });
            """#,
            "request.js": #"""
            const n = Number($persistentStore.read('aether-selftest-count') || 0) + 1;
            $persistentStore.write(String(n), 'aether-selftest-count');
            const headers = $request.headers;
            headers['X-Aether-Script'] = $argument;
            headers['X-Aether-Count'] = String(n);
            $done({ headers });
            """#,
            "json.js": #"""
            const j = JSON.parse($response.body);
            j.aether = 1;
            $done({ body: JSON.stringify(j) });
            """#,
            "fetch.js": #"""
            $httpClient.get('https://httpbin.org/uuid', (err, resp, data) => {
              setTimeout(() => {
                const uuid = err ? null : JSON.parse(data).uuid;
                $done({ response: { status: 200, headers: { 'Content-Type': 'application/json' },
                                    body: JSON.stringify({ ok: !err && resp.status === 200, uuid }) } });
              }, 50);
            });
            """#,
            "qx.js": #"""
            $task.fetch({ url: 'https://httpbin.org/uuid' }).then((r) => {
              $done({ status: 'HTTP/1.1 200 OK', headers: { 'Content-Type': 'application/json' },
                      body: JSON.stringify({ ok: r.statusCode === 200 && !!JSON.parse(r.body).uuid, count: $prefs.valueForKey('aether-selftest-count') }) });
            });
            """#,
        ].mapValues { Data($0.utf8) }
        let package = PluginStore.Package(text: module, source: nil, files: files, set: RuleSet.parse(module) { files[$0] })
        do {
            try PluginStore.shared.install(package, id: "aether-selftest")
        } catch {
            DebugLog.log("selftest install failed: \(error.localizedDescription)")
        }
    }

    private static func jsString(_ s: String) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [s])
        return String(String(data: data, encoding: .utf8)!.dropFirst().dropLast())
    }

    private static let module = #"""
    #!name=Aether 代理自检
    #!desc=调试用：验证规则引擎和代理的各条路径
    #!arguments=tag:aether

    [URL Rewrite]
    ^https://httpbin\.org/aether-redirect https://httpbin.org/get?redirected=1 302
    ^https://httpbin\.org/aether-reject - reject-dict
    ^https://httpbin\.org/aether-rewrite https://httpbin.org/anything/rewritten header
    ^https://httpbin\.org/anything/aether-qx url script-echo-response qx.js

    [Map Local]
    ^https://httpbin\.org/status/418 data="blocked by aether" data-type=text header="Content-Type:text/plain"

    [Header Rewrite]
    http-request ^https://httpbin\.org/ header-add X-Aether-Req 1
    http-response ^https?://(www\.)?example\.com/ header-add X-Aether-MITM {{{tag}}}

    [Body Rewrite]
    http-response ^https://httpbin\.org/robots\.txt Disallow Aether

    [Script]
    harness = type=http-response, pattern=^https?://(www\.)?example\.com/$|^https?://httpbin\.org/html, requires-body=1, script-path=harness.js
    request = type=http-request, pattern=^https://httpbin\.org/headers, script-path=request.js, argument=v=42
    json = type=http-response, pattern=^https://httpbin\.org/(gzip|brotli|deflate), requires-body=1, script-path=json.js
    fetch = type=http-request, pattern=^https://httpbin\.org/anything/aether-fetch, script-path=fetch.js, timeout=15

    [MITM]
    hostname = %APPEND% example.com, www.example.com, httpbin.org, ws.postman-echo.com
    """#

    /// 注入网页的自检：各种规则、子资源和连接方式都走一遍
    private static let harness = """
    <div id="aether-mitm" style="position:fixed;left:8px;right:8px;bottom:110px;z-index:99999;background:#6e56f8;color:#fff;font:600 12px -apple-system;padding:10px 12px;border-radius:12px;word-break:break-all">Aether 代理：响应已改写，自检中…</div>
    <script>
    (async () => {
      const t = (p, ms = 10000) => Promise.race([p, new Promise((r) => setTimeout(() => r('timeout'), ms))]);
      const img = (u) => new Promise((r) => { const i = new Image(); i.onload = () => r('ok'); i.onerror = () => r('fail'); i.src = u + (u.includes('?') ? '&' : '?') + 't=' + Date.now(); });
      const json = (u, check, opts) => t(fetch(u, opts).then((r) => r.json()).then((j) => check(j) ? 'ok' : 'bad ' + JSON.stringify(j).slice(0, 80)).catch((e) => 'fail ' + e));
      const text = (u, check) => t(fetch(u).then((r) => r.text()).then((s) => check(s) ? 'ok' : 'got ' + s.slice(0, 60)).catch((e) => 'fail ' + e));
      const ws = () => new Promise((r) => {
        try {
          const s = new WebSocket('wss://ws.postman-echo.com/raw');
          s.onopen = () => s.send('aether');
          s.onmessage = (e) => { r(e.data === 'aether' ? 'ok' : 'got ' + e.data); s.close(); };
          s.onerror = () => r('error');
        } catch (e) { r('throw ' + e); }
      });
      const H = 'https://httpbin.org';
      const results = {
        img: await t(img(H + '/image/png')),
        imgTunnel: await t(img('https://www.google.com/favicon.ico')),
        reqHeader: await json(H + '/get', (j) => j.headers['X-Aether-Req'] === '1'),
        gzip: await json(H + '/gzip', (j) => j.gzipped === true && j.aether === 1),
        brotli: await json(H + '/brotli', (j) => j.brotli === true && j.aether === 1),
        deflate: await json(H + '/deflate', (j) => j.deflated === true && j.aether === 1),
        chunked: await text(H + '/stream/3', (s) => s.trim().split('\\n').length === 3),
        post: await json(H + '/post', (j) => j.json && j.json.a === 1 && j.json.s.length === 100000,
                         { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ a: 1, s: 'x'.repeat(100000) }) }),
        mapLocal: await text(H + '/status/418', (s) => s === 'blocked by aether'),
        redirect: await json(H + '/aether-redirect', (j) => j.args && j.args.redirected === '1'),
        reject: await text(H + '/aether-reject', (s) => s === '{}'),
        urlRewrite: await json(H + '/aether-rewrite', (j) => j.url.endsWith('/anything/rewritten')),
        bodyRewrite: await text(H + '/robots.txt', (s) => s.includes('Aether') && !s.includes('Disallow')),
        reqScript: await json(H + '/headers', (j) => j.headers['X-Aether-Script'] === 'v=42' && Number(j.headers['X-Aether-Count']) >= 1),
        asyncScript: await json(H + '/anything/aether-fetch', (j) => j.ok === true && !!j.uuid),
        qxScript: await json(H + '/anything/aether-qx', (j) => j.ok === true),
        websocket: await t(ws()),
      };
      window.__mitmResults = results;
      const failed = Object.entries(results).filter(([, v]) => v !== 'ok');
      document.getElementById('aether-mitm').textContent = failed.length
        ? 'Aether 代理 ✗ ' + JSON.stringify(Object.fromEntries(failed))
        : 'Aether 代理 ✓ 全部 ' + Object.keys(results).length + ' 项通过';
    })();
    </script>
    """
}
#endif
