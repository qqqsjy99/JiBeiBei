/* 面板通信层测试：照 KernelSU 源码（WebViewInterface.kt）的行为模拟原生桥
   ------------------------------------------------------------------
   原生侧实际做的事：
     @JavascriptInterface fun exec(cmd, options, callbackFunc: String)
     ...
     val jsCode = "javascript: (function(){ try { ${callbackFunc}(code, "out", "err"); } ... })();"
     webView.loadUrl(jsCode)

   也就是说 callbackFunc 是**名字字符串**，原生把它拼进 JS 再 eval。
   传函数对象的话会被拼成 `function(){}(0,"out","")` —— 语法错误，
   还被它自己的 try/catch 吃掉，页面永远等不到回调。
   ------------------------------------------------------------------ */

const fs = require('fs');
const vm = require('vm');
const { execSync } = require('child_process');

const APP = fs.readFileSync(__dirname + '/../op15backup/webroot/app.js', 'utf8');

let pass = 0, fail = 0;
function ok(m){ pass++; console.log('  [PASS] ' + m); }
function no(m, d){ fail++; console.log('  [FAIL] ' + m + (d ? '  ← ' + d : '')); }
function hdr(m){ console.log('\n== ' + m + ' =='); }

/* ---------- 造一个最小页面环境 ---------- */
function makePage(){
  const els = {};
  const el = id => els[id] || (els[id] = {
    id, textContent: '', innerHTML: '', className: '', disabled: false, onclick: null,
    style: {}, scrollTop: 0, scrollHeight: 0,
    classList: { add(){}, remove(){}, contains(){ return false; } }
  });
  const doc = {
    readyState: 'loading',          // 别让 boot() 自动跑
    addEventListener(){},
    getElementById: el,
    querySelectorAll(){ return []; },
    createElement(){ return el('tmp'); }
  };
  const store = {};
  const ctx = {
    console, setTimeout, clearTimeout, setInterval: () => 0, clearInterval(){},
    Promise, Math, Date, JSON, String, Number, Object, Array, Error,
    parseInt, parseFloat, isNaN, RegExp
  };
  ctx.window = ctx;
  ctx.document = doc;
  ctx.__els = els;
  ctx.localStorage = {
    getItem: k => (k in store ? store[k] : null),
    setItem: (k, v) => { store[k] = String(v); },
    removeItem: k => { delete store[k]; }
  };
  vm.createContext(ctx);
  vm.runInContext(APP, ctx);
  return ctx;
}

/* ---------- 各种管理器形态 ---------- */

/* 1. 现行 KernelSU：exec(cmd, optionsJson, callbackName)，异步 loadUrl 回调 */
function ksuModern(page){
  return {
    exec(cmd, options, cbName){
      if(typeof cbName !== 'string' || !cbName){ return; }
      let out = '', err = '', code = 0;
      try { out = execSync(cmd, { shell: '/bin/sh', encoding: 'utf8' }); }
      catch(e){
        code = e.status === undefined ? 1 : e.status;
        out = String(e.stdout || '');
        err = String(e.stderr || '');
      }
      out = out.replace(/\n+$/, '');
      err = err.replace(/\n+$/, '');
      setTimeout(function(){
        try{
          vm.runInContext(
            'try{ ' + cbName + '(' + code + ', ' + JSON.stringify(out) + ', ' + JSON.stringify(err) + '); }catch(e){ window.__cbErr = String(e); }',
            page
          );
        }catch(e){}
      }, 5);
      return undefined;
    }
  };
}

/* 2. 老实现：exec(cmd) 同步返回 stdout 字符串 */
function ksuSync(){
  return {
    exec(cmd){
      if(arguments.length > 1) return undefined;   // 多参数形态不支持
      try { return execSync(cmd, { shell: '/bin/sh', encoding: 'utf8' }).replace(/\n+$/, ''); }
      catch(e){ return String(e.stdout || ''); }
    }
  };
}

/* 3. 只认函数对象的变体：exec(cmd, opts, fn) */
function ksuFn(){
  return {
    exec(cmd, opts, fn){
      if(typeof fn !== 'function') return undefined;
      let out = '';
      try { out = execSync(cmd, { shell: '/bin/sh', encoding: 'utf8' }).replace(/\n+$/, ''); }
      catch(e){ out = String(e.stdout || ''); }
      setTimeout(function(){ fn(0, out, ''); }, 5);
      return undefined;
    }
  };
}

/* 4. 彻底坏的桥：吃掉一切，从不回调（就是真机上遇到的那种） */
function ksuDead(){
  return { exec(){ return undefined; } };
}

/* ---------- 跑一个场景 ---------- */
async function scenario(name, ksuFactory, cmd){
  hdr(name);
  const page = makePage();
  page.window.ksu = ksuFactory(page);

  const t0 = Date.now();
  const r = await page.kexec(cmd, 6000);
  const ms = Date.now() - t0;

  return { r, ms, shape: page.EXEC_SHAPE, page };
}

(async function(){
  /* 场景 1：现行 KernelSU（真机就是这个） */
  {
    const { r, shape, ms, page } = await scenario('现行 KernelSU：callbackFunc 传名字', ksuModern, 'echo op15-probe');
    if(r.errno === 0 && r.stdout.indexOf('op15-probe') >= 0) ok('命令跑通，拿到 stdout');
    else no('命令没跑通', JSON.stringify(r));
    if(shape === 'cb3') ok('识别为 cb3（exec(cmd, "{}", 回调名)）');
    else no('形态识别错误', String(shape));
    if(ms < 2000) ok('响应很快（' + ms + 'ms）'); else no('太慢', ms + 'ms');

    // 再跑一条命令，确认形态被复用而不是重新探测
    const t0 = Date.now();
    const r2 = await page.kexec('echo second', 6000);
    if(r2.errno === 0 && r2.stdout === 'second') ok('第二次调用复用形态，正常');
    else no('第二次调用失败', JSON.stringify(r2));
    if(Date.now() - t0 < 1500) ok('第二次没有再探测（快）'); else no('第二次仍在探测');
  }

  /* 场景 2：老实现同步返回字符串 */
  {
    const { r, shape } = await scenario('老实现：exec(cmd) 同步返回字符串', ksuSync, 'echo op15-probe');
    if(r.errno === 0 && r.stdout.indexOf('op15-probe') >= 0) ok('同步形态也能拿到结果');
    else no('同步形态失败', JSON.stringify(r));
    console.log('       识别形态 = ' + shape);
  }

  /* 场景 3：只认函数对象的变体 */
  {
    const { r, shape } = await scenario('变体：exec(cmd, opts, 函数对象)', ksuFn, 'echo op15-probe');
    if(r.errno === 0 && r.stdout.indexOf('op15-probe') >= 0) ok('函数对象形态也能兜住');
    else no('函数对象形态失败', JSON.stringify(r));
    if(shape === 'fn3') ok('识别为 fn3'); else no('形态识别错误', String(shape));
  }

  /* 场景 4：坏的桥 —— 必须快速失败，不能挂死 */
  {
    const t0 = Date.now();
    const { r, ms } = await scenario('坏桥：从不回调', ksuDead, 'echo op15-probe');
    const shapes = 5;
    if(r.errno === -3) ok('给出明确错误（errno=-3）：' + r.stderr.slice(0, 24) + '…');
    else no('错误码不对', JSON.stringify(r));
    if(ms < shapes * 3600 + 3000) ok('在 ' + ms + 'ms 内放弃，没有无限等待');
    else no('等太久', ms + 'ms');
  }

  /* 场景 5：命令本身失败要带回 stderr */
  {
    const page = makePage();
    page.window.ksu = ksuModern(page);
    const r = await page.kexec('echo boom >&2; exit 7', 6000);
    if(r.errno === 7 && String(r.stderr).indexOf('boom') >= 0) ok('退出码与 stderr 都带回来了');
    else no('失败信息不对', JSON.stringify(r));
  }

  /* 场景 6：形态失效后要能自愈（管理器升级） */
  {
    const page = makePage();
    let mode = 'modern';
    page.window.ksu = {
      exec(cmd, opts, cb){
        if(mode === 'modern') return ksuModern(page).exec(cmd, opts, cb);
        return undefined;   // 升级后旧形态失效
      }
    };
    const r1 = await page.kexec('echo a', 3000);
    if(r1.errno === 0) ok('第一次用 cb3 成功');
    else no('第一次失败', JSON.stringify(r1));

    mode = 'dead';
    page.localStorage.setItem('op15.shape', 'cb3');   // 缓存里是旧形态
    const r2 = await page.kexec('echo b', 1500);
    if(r2.errno === -2) ok('形态失效时明确报超时（不是静默卡死）');
    else no('失效时错误码不对', JSON.stringify(r2));
  }

  console.log('\n通过 ' + pass + ' 项，失败 ' + fail + ' 项');
  process.exit(fail ? 1 : 0);
})();
