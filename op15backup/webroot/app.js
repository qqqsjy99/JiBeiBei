"use strict";

/* ================================================================
   OP15 备份 · 模块控制面板
   ----------------------------------------------------------------
   通信说明（这一块是之前面板不动的原因）：
   KernelSU / SukiSU / APatch 各版本暴露的 ksu.exec 签名不一致：

     旧版  ksu.exec(cmd, opts, callback(errno, stdout, stderr))   同步返回
     新版  ksu.exec(cmd, opts) -> Promise<{errno, stdout, stderr}>
     个别  ksu.exec(cmd, opts) -> {errno, stdout, stderr}         同步返回
     极少数 只吃 2 个参数、无返回值，结果只能等 callback

   之前的实现只认「callback」和「同步返回」，遇到返回 Promise 的版本
   时 ret 是个 Promise 对象，既没有 errno 也不是字符串，Promise 永远
   不 resolve —— 界面就一直停在「检测中…」，点按钮毫无反应。

   现在四种形态全部覆盖，并且带超时兜底：任何情况都会在限定时间内
   返回结果或明确报错，不会静默卡死。
   ================================================================ */

var BASED  = "/data/adb/op15_backup";
var BIN    = BASED + "/bin/op15backup";
var BINBG  = BASED + "/bin/op15bg";
var LOGF   = BASED + "/state/task.log";
var DONEF  = BASED + "/state/task.done";
var PROGF  = BASED + "/state/progress";
var LOCKD  = BASED + "/state/backup.lock";

var busy = false;
var pollTimer = null;
var pollTick = 0;
var refreshing = false;
var info = {};
var headText = "";
var ksuShape = "未检测";

function $(id){ return document.getElementById(id); }
function txt(el, v){ if(el) el.textContent = v; }

/* ---------------- 与 KernelSU 通信（真正的实现，v1.4.5 重写） ----------------
   真机上遇到的实际情况：ksu.exec 的调用签名各管理器版本不一样，
   传错一个参数不会报错，而是一条命令下去**根本没有回调**，
   面板只能干等到超时（截图里就是「命令超过 25 秒没有返回」）。

   所以不再猜：先用一个绝对无害的 `echo op15-probe` 把四种常见形态
   逐个试一遍（每种最多 3.5 秒），谁能跑通就记下来，后面全部用它。
      obj3  ksu.exec(cmd, {}, cb)      ← KernelSU 官方文档的写法
      cb2   ksu.exec(cmd, cb)
      ret1  ksu.exec(cmd)              返回值里带结果
      str3  ksu.exec(cmd, "{}", cb)    早期实现
   形态记在 localStorage 里，下次进来直接复用；万一管理器升级后失效了，
   会自动清掉重探一次。
   ------------------------------------------------------------------- */

var EXEC_SHAPE = null;

/* 五种形态，按真机上的可能性排序。
   已核对 KernelSU 源码（WebViewInterface.kt）：
     @JavascriptInterface fun exec(cmd: String, options: String?, callbackFunc: String)
   callbackFunc 是**回调函数的名字字符串**，原生侧拼成
     javascript: (function(){ try { <callbackFunc>(errno, "stdout", "stderr"); } ... })();
   再 loadUrl 执行 —— 所以必须先把回调挂到 window 上，再传名字。
   以前传的是函数对象：被拼进 JS 后是 `function(){...}(0,"out","")`，
   一个语法错误，还被它自己的 try/catch 吞了，于是**永远没有回调**，
   界面只能等到超时（这就是截图里那句 25 秒没返回）。 */
var SHAPES = ["cb3", "cb2", "sync1", "fn3", "fn2"];

var cbSeq = 0;

function norm(errno, stdout, stderr){
  return {
    errno: (errno === undefined || errno === null) ? 0 : Number(errno),
    stdout: (stdout === undefined || stdout === null) ? "" : String(stdout),
    stderr: (stderr === undefined || stderr === null) ? "" : String(stderr)
  };
}

function makeCbName(cb){
  var name = "__op15cb_" + (++cbSeq) + "_" + (Date.now() % 100000);
  window[name] = function(e, o, er){
    try{ delete window[name]; }catch(x){}
    cb(e, o, er);
  };
  return name;
}

function rawExec(cmd, shape, cb){
  var k = window.ksu;
  if(!k || typeof k.exec !== "function") throw new Error("window.ksu 不存在");
  if(shape === "cb3")  return k.exec(cmd, "{}", makeCbName(cb));  // 现行 KernelSU
  if(shape === "cb2")  return k.exec(cmd, makeCbName(cb));
  if(shape === "sync1") return k.exec(cmd);                       // 同步返回 stdout 字符串
  if(shape === "fn3")  return k.exec(cmd, {}, cb);                // 某些分支要函数对象
  return k.exec(cmd, cb);
}

/* 按指定形态跑一次；超时返回 null（= 这条形态没反应，不是命令失败） */
function once(cmd, shape, ms){
  return new Promise(function(resolve){
    var done = false;
    function fin(o){ if(!done){ done = true; resolve(o); } }
    var t = setTimeout(function(){ fin(null); }, ms);

    var ret;
    try{
      ret = rawExec(cmd, shape, function(e, o, er){
        clearTimeout(t);
        fin(norm(e, o, er));
      });
    }catch(e){
      clearTimeout(t);
      fin(null);
      return;
    }

    if(ret && typeof ret.then === "function"){
      ret.then(function(o){
        clearTimeout(t);
        o = o || {};
        fin(norm(o.errno, o.stdout, o.stderr));
      }, function(e){
        clearTimeout(t);
        fin(norm(-1, "", String(e)));
      });
      return;
    }
    if(ret && typeof ret === "object" && ("errno" in ret)){
      clearTimeout(t);
      fin(norm(ret.errno, ret.stdout, ret.stderr));
      return;
    }
    if(typeof ret === "string"){
      clearTimeout(t);
      fin(norm(0, ret, ""));
      return;
    }
    /* 其它情况：等 callback，等不到就由上面的定时器判为「没反应」 */
  });
}

var probePromise = null;

/* 只探测一次；并发调用共享同一次探测，避免面板刚打开时连开好几条 echo */
function probeShape(){
  if(EXEC_SHAPE) return Promise.resolve(EXEC_SHAPE);
  if(probePromise) return probePromise;

  probePromise = probeOnce().then(function(s){
    probePromise = null;
    return s;
  });
  return probePromise;
}

function probeOnce(){
  var cached = null;
  try{ cached = localStorage.getItem("op15.shape"); }catch(e){}
  if(cached && SHAPES.indexOf(cached) >= 0){
    EXEC_SHAPE = cached;
    return Promise.resolve(cached);
  }

  var i = 0;
  function next(){
    if(i >= SHAPES.length) return Promise.resolve(null);
    var sh = SHAPES[i++];
    return once("echo op15-probe", sh, 2500).then(function(r){
      if(r && r.errno === 0 && String(r.stdout).indexOf("op15-probe") >= 0){
        EXEC_SHAPE = sh;
        try{ localStorage.setItem("op15.shape", sh); }catch(e){}
        return sh;
      }
      return next();
    });
  }
  return next();
}

function forgetShape(){
  EXEC_SHAPE = null;
  try{ localStorage.removeItem("op15.shape"); }catch(e){}
}

function kexec(cmd, timeoutMs){
  var limit = timeoutMs || 20000;

  return probeShape().then(function(sh){
    if(!sh){
      return { errno: -3, stdout: "",
               stderr: "五种调用方式都试过了，KernelSU 没有任何响应（面板拿不到 root 通道）" };
    }
    return once(cmd, sh, limit).then(function(r){
      if(r) return r;
      // 记住的形态失效了（管理器升级过），清掉，下次调用重新探测
      forgetShape();
      return { errno: -2, stdout: "",
               stderr: "命令超过 " + Math.round(limit/1000) + " 秒没有返回（形态 " + sh + "）" };
    });
  });
}

function toast(m){
  try{ if(window.ksu && typeof window.ksu.toast === "function") window.ksu.toast(m); }catch(e){}
}

/* ---------------- 环境自述（出问题时方便截图定位） ---------------- */
function describeKsu(){
  var k = window.ksu;
  if(!k) return "ksu=缺失";
  var s = "ksu=有";
  try{
    s += " exec=" + (typeof k.exec);
    if(typeof k.exec === "function" && typeof k.exec.length === "number"){
      s += "(" + k.exec.length + "参)";
    }
  }catch(e){ s += " exec=? "; }
  try{ if(typeof k.spawn === "function") s += " spawn"; }catch(e){}
  return s;
}

function diag(extra){
  var parts = [describeKsu(), "exec=" + (EXEC_SHAPE || "未探明") + (ksuShape === "未检测" ? "" : "(" + ksuShape + ")")];
  if(extra) parts.push(extra);
  txt($("diag"), parts.join(" · "));
}

/* ---------------- 输出区 ---------------- */
function paint(t){
  var el = $("out");
  el.textContent = (headText ? headText + "\n" : "") + t;
  el.scrollTop = el.scrollHeight;
}

function setRun(on, title, isErr){
  busy = on;
  var d = $("dot");
  d.className = "dot" + (on ? " on" : "") + (!on && isErr ? " err" : "");
  txt($("ctitle"), title || (on ? "运行中…" : "空闲"));

  ["bIncr","bFull","bRestore","bDoctor","bList","bLogs","bPrune","bReload"].forEach(function(id){
    var el = $(id);
    if(el) el.disabled = on;
  });
  var bs = document.querySelectorAll("#snaps button");
  for(var i = 0; i < bs.length; i++){ bs[i].disabled = on; }

  // 任务结束就收起进度条：留一个停在 100% 的条会让人以为还没完
  if(!on) showProg(false);
}

/* ---------------- 状态读取 ---------------- */
function parseKV(t){
  var o = {};
  String(t || "").split("\n").forEach(function(line){
    var i = line.indexOf("=");
    if(i > 0) o[line.slice(0, i).trim()] = line.slice(i + 1).trim();
  });
  return o;
}

function shellQuote(s){
  return "'" + String(s).replace(/'/g, "'\\''") + "'";
}

function refresh(){
  if(refreshing) return Promise.resolve(info);
  refreshing = true;

  return kexec(BIN + " info 2>/dev/null", 25000).then(function(r){
    refreshing = false;
    ksuShape = r.errno === 0 ? "ok" : ("errno=" + r.errno);

    info = parseKV(r.stdout);

    if(info.ver){
      txt($("ver"), "v" + info.ver);
    }else{
      txt($("ver"), "v—");
    }
    txt($("model"), info.model || "");

    var dEl = $("disk"), fEl = $("free"), sEl = $("snap");

    if(info.disk){
      txt(dEl, (info.disktype ? String(info.disktype).toUpperCase() : "已连接"));
      dEl.className = "v ok";
      txt(fEl, info.diskfree || "—");
      fEl.className = "v";
    }else{
      txt(dEl, info.ver ? "未连接" : "未知");
      dEl.className = "v warn";
      txt(fEl, "—");
      fEl.className = "v";
    }

    var n = parseInt(info.snapcount || "0", 10);
    if(n > 0){
      txt(sEl, n + " 个 · " + (info.lastsnap || ""));
      sEl.className = "v mono";
    }else{
      txt(sEl, info.disk ? "还没有备份" : "—");
      sEl.className = "v";
    }

    txt($("hint"), info.autobk === "1"
      ? "插上硬盘会自动开始备份（默认开启）"
      : (info.autobk === "0"
          ? "自动备份已关闭，需要手动点「立即备份」"
          : "插上硬盘会自动开始备份（默认开启）"));

    diag(info.ver ? ("bin=" + (info.bin === "1" ? "有" : "缺失")) : "无输出");

    // 命令跑不起来：直接把真实原因摆出来，别让用户猜
    if(!info.ver){
      var why = [];
      why.push("读不到模块状态。");
      why.push("");
      if(r.errno === -1 || r.errno === -2 || r.errno === -3){
        why.push("接口层出错：" + (r.stderr || "无详细信息"));
        if(r.errno === -3){
          why.push("");
          why.push("面板已经把 5 种调用方式都试过了（回调名 / 两参数 / 同步返回 / 函数对象），");
          why.push("KernelSU 一次都没回话。试试：关掉面板重新打开；");
          why.push("或在管理器里点「模块」→ 本模块卡片 →「打开」重新进入。");
        }
      }else{
        why.push("命令返回码 " + r.errno);
        if(r.stderr) why.push("错误输出：" + r.stderr);
        if(r.stdout) why.push("原始输出：" + r.stdout.slice(0, 500));
      }
      why.push("");
      why.push("常见原因：");
      why.push("  1. 模块刚装上还没重启（第一次必须重启才生效）");
      why.push("  2. 模块在「模块更新」里，需要重启才会真正启用");
      why.push("  3. 面板没有拿到 root 权限");
      paint(why.join("\n"));
      txt($("ctitle"), "未就绪");
      $("dot").className = "dot err";
      deepDiag();
      return info;
    }

    if(info.bin === "0"){
      paint("模块文件不完整：找不到 " + BIN + "\n请重新刷入模块并重启。");
      txt($("ctitle"), "文件缺失");
      $("dot").className = "dot err";
      return info;
    }

    loadSnaps();

    // 面板开着的时候，插盘自动备份 / 卡片「执行」也可能把任务跑起来。
    // 不接管的话进度条永远不出现，用户只看到日志区一直是上一次的内容。
    if(info.busy === "1" && !busy){
      headText = "";
      paint("检测到后台任务，显示实时进度…");
      setRun(true, "运行中");
      pollTick = 0;
      kexec("rm -f " + DONEF + " 2>/dev/null; echo ok", 8000).then(poll);
    }
    return info;
  });
}

/* 状态读不到时，再抓一次底层信息，把根因显示在底部诊断行 */
function deepDiag(){
  var cmd = 'echo "BIN:"; ls -l ' + BIN + ' 2>&1; ' +
            'echo "MOD:"; ls -d /data/adb/modules/op15backup /data/adb/modules_update/op15backup 2>&1; ' +
            'echo "UID:"; id -u 2>&1';
  kexec(cmd, 12000).then(function(r){
    var s = String(r.stdout || "") + String(r.stderr || "");
    s = s.replace(/\n+/g, " | ").trim();
    txt($("diag"), describeKsu() + " · " + (s || "底层命令也无输出"));
  });
}

function snapDir(){
  if(!info.disk) return null;
  return String(info.disk).replace(/\/+$/, "") + "/" + (info.snapname || "OP15Backup") + "/snapshots";
}

var lastSnapKey = null;

function loadSnaps(){
  var box = $("snaps");
  var d = snapDir();

  if(!d){
    if(lastSnapKey === "@nodisk") return;
    lastSnapKey = "@nodisk";
    box.innerHTML = "";
    box.appendChild(plainRow("插上硬盘后才能读取快照"));
    return;
  }

  kexec("ls -1 " + shellQuote(d) + " 2>/dev/null | sort", 20000).then(function(r){
    var names = String(r.stdout || "").split("\n").map(function(s){
      return s.trim();
    }).filter(function(s){
      return s && s.charAt(0) !== ".";
    });

    // 每 15 秒刷新一次，内容没变就别重建 DOM，否则列表会闪
    var key = d + "|" + names.join(",");
    if(key === lastSnapKey) return;
    lastSnapKey = key;

    box.innerHTML = "";
    if(!names.length){
      box.appendChild(plainRow("硬盘上还没有备份快照"));
      return;
    }

    names.slice().reverse().forEach(function(nm){
      var isFull = /-full$/.test(nm);
      var row = document.createElement("div");
      row.className = "snap";

      var nmEl = document.createElement("span");
      nmEl.className = "nm";
      nmEl.textContent = nm;

      var tag = document.createElement("span");
      tag.className = "tag" + (isFull ? " f" : "");
      tag.textContent = isFull ? "全量" : "增量";

      var btn = document.createElement("button");
      btn.textContent = "还原";
      btn.disabled = busy;
      btn.onclick = function(){ askRestore(nm); };

      row.appendChild(nmEl);
      row.appendChild(tag);
      row.appendChild(btn);
      box.appendChild(row);
    });
  });
}

function plainRow(msg){
  var row = document.createElement("div");
  row.className = "snap";
  var sp = document.createElement("span");
  sp.className = "nm muted";
  sp.textContent = msg;
  row.appendChild(sp);
  return row;
}

/* ---------------- 进度条 ---------------- */
/* 数据来自 $BASE/state/progress，由后端每 2 秒刷一次：
     st= running|done|error|cancel     当前状态
     ph= 阶段名                        例如「应用数据」
     item= 当前项                      例如某个包名
     done/total= KB                    已写入 / 预计总量
     speed= KB/s                       平滑后的写入速度
     pc= 0..100  eta= 剩余秒数
   单位是 KB 而不是字节：mksh 的算术是 32 位的，190GB 用字节会溢出。 */

function fmtKB(kb){
  var n = Number(kb) || 0;
  if(n < 1024) return Math.round(n) + " KB";
  var mb = n / 1024;
  if(mb < 1024) return (mb < 10 ? mb.toFixed(1) : Math.round(mb)) + " MB";
  var gb = mb / 1024;
  return (gb < 10 ? gb.toFixed(2) : gb.toFixed(1)) + " GB";
}

function fmtSpeed(kb){
  var n = Number(kb) || 0;
  if(n <= 0) return "—";
  var mb = n / 1024;
  if(mb >= 1) return (mb < 10 ? mb.toFixed(1) : Math.round(mb)) + " MB/s";
  return Math.round(n) + " KB/s";
}

function fmtEta(sec){
  var s = Number(sec) || 0;
  if(s <= 0) return "";
  if(s < 90) return "剩余约 " + Math.round(s) + " 秒";
  var m = Math.round(s / 60);
  if(m < 60) return "剩余约 " + m + " 分钟";
  return "剩余约 " + Math.floor(m / 60) + " 小时 " + (m % 60) + " 分";
}

function showProg(on){
  var c = $("pcard");
  if(c) c.className = "pcard" + (on ? " on" : "");
}

function paintProg(kv){
  if(!kv || !kv.st) return;
  var done  = Number(kv.done || 0);
  var total = Number(kv.total || 0);
  var pc    = Number(kv.pc || 0);
  var running = (kv.st === "running");
  var card = $("pcard");

  // 扫描阶段要单独判：应用数据扫两遍（/data/data 和 /data/user_de/0），
  // 第二遍扫的时候 done 不动、total 还没算全，按字节算会得到一个假的 99%，
  // 停在那儿几分钟 —— 谁看了都以为卡死。这时一律用扫动，不显示百分比。
  var scanning = (kv.scan === "1");

  // 没有总量（单包解包），或者还一个字节都没写出去，也用来回扫动表示「在动但算不出百分比」。
  var ind = (total <= 0) || (running && pc <= 0) || scanning;
  if(card) card.className = "pcard on" + (ind ? " ind" : "");

  txt($("pphase"), kv.ph || "处理中");
  txt($("ppct"), (!scanning && total > 0 && pc > 0) ? (pc + "%") : "");
  if(scanning){
    txt($("pbytes"), done > 0 ? ("已处理 " + fmtKB(done) + "，正在扫描…") : "正在扫描…");
  } else if(total > 0 && done > total){
    // done 超过 total 是估算偏小，照实写会让「已完成」比「总量」还大
    txt($("pbytes"), fmtKB(done) + " / 约 " + fmtKB(total));
  } else if(total > 0){
    txt($("pbytes"), fmtKB(done) + " / " + fmtKB(total));
  } else {
    txt($("pbytes"), done > 0 ? ("已写入 " + fmtKB(done)) : "统计中…");
  }
  txt($("pspeed"), scanning ? "扫描中"
                 : (running ? fmtSpeed(kv.speed)
                    : (kv.st === "done" ? "完成" : (kv.st === "cancel" ? "已中断" : "已中止"))));
  txt($("pitem"), kv.item ? String(kv.item) : "");
  txt($("peta"), scanning ? "—" : (running ? fmtEta(kv.eta) : ""));

  var f = $("pfill");
  if(f && total > 0 && !scanning) f.style.width = Math.max(2, pc) + "%";

  if(running){
    txt($("ctitle"), (kv.ph || "运行中") + (!scanning && total > 0 && pc > 0 ? " · " + pc + "%" : ""));
  }
}

/* ---------------- 长任务（后台跑 + 轮询日志） ---------------- */
function runTask(args, label){
  if(busy) return;
  setRun(true, label);
  headText = "$ op15backup " + args;
  paint("启动中…");
  toast(label);

  // 后台化有两层原因：
  //   1. 不能一直等进程结束（首次全量几个小时，ksu.exec 早就超时了）；
  //   2. 必须脱离当前会话，否则面板一关，几个小时的备份会被整组收走。
  // op15bg 内部用 setsid 另开会话，并把退出码写进 DONEF。
  // 这里不清日志：op15bg 在真正启动时才清，避免把正在跑的任务的进度抹掉。
  kexec("sh " + BINBG + " " + args + " 2>&1", 15000).then(function(r){
    if(r.errno !== 0 && r.errno !== -2){
      paint("任务启动失败：\n" + (r.stderr || ("返回码 " + r.errno)));
      setRun(false, "启动失败", true);
      return;
    }
    pollTick = 0;
    pollTimer = setTimeout(poll, 700);
  });
}

var PSEP = "@@OP15PROG@@";

/* 一次 exec 同时取「日志尾巴」和「进度文件」：
   轮询每 1.1 秒一次，分开取就是两倍的内核往返，手机上这两下加起来
   能吃掉几百毫秒，进度条会一顿一顿的。 */
function tickCmd(){
  return "tail -c 12000 " + LOGF + " 2>/dev/null; echo '" + PSEP + "'; cat " + PROGF + " 2>/dev/null";
}

function fetchTick(){
  return kexec(tickCmd(), 15000).then(function(r){
    var s = String(r.stdout || "");
    var i = s.indexOf(PSEP);
    var logTxt = (i >= 0 ? s.slice(0, i) : s).replace(/^\n+/, "");
    var pg = parseKV(i >= 0 ? s.slice(i + PSEP.length) : "");
    if(pg.st){ showProg(true); paintProg(pg); }
    return logTxt;
  });
}

function poll(){
  if(pollTimer){ clearTimeout(pollTimer); pollTimer = null; }
  pollTick++;

  fetchTick().then(function(logTxt){
    paint(logTxt || "…");
    return kexec("cat " + DONEF + " 2>/dev/null", 10000);
  }).then(function(d){
    var code = String(d.stdout || "").trim();

    if(code !== ""){
      fetchTick().then(function(logTxt){
        var okDone = (code === "0");
        paint(logTxt + "\n" + (okDone ? "── 完成 ──" : "── 失败，退出码 " + code + " ──"));
        setRun(false, okDone ? "完成" : "失败", !okDone);
        refresh();
      });
      return;
    }

    // 有别的进程在跑（比如插盘自动备份）时，DONEF 永远不会出现。
    // 跑够 10 秒后回头确认锁还在不在，不在就说明任务已结束。
    if(pollTick > 8 && pollTick % 6 === 0){
      kexec("test -d " + LOCKD + " && echo 1 || echo 0", 8000).then(function(l){
        if(String(l.stdout || "").trim() === "0"){
          fetchTick().then(function(logTxt){
            paint(logTxt + "\n── 任务已结束 ──");
            setRun(false, "完成");
            refresh();
          });
          return;
        }
        pollTimer = setTimeout(poll, 1100);
      });
      return;
    }

    // 兜底：跑太久就停掉轮询，避免页面一直转
    if(pollTick > 14000){
      paint("轮询超时，任务可能仍在后台运行。\n可以点「查看日志」手动确认。");
      setRun(false, "未确认", true);
      return;
    }

    pollTimer = setTimeout(poll, 1100);
  });
}

/* ---------------- 快命令 ---------------- */
function runQuick(args, label){
  if(busy) return;
  setRun(true, label);
  headText = "$ op15backup " + args;
  paint("…");

  kexec(BIN + " " + args + " 2>&1", 90000).then(function(r){
    var t = String(r.stdout || "") + String(r.stderr || "");
    paint(t.trim() || ("（无输出，返回码 " + r.errno + "）"));
    setRun(false, r.errno === 0 ? "完成" : "失败", r.errno !== 0);
    refresh();
  });
}

/* ---------------- 确认框 ---------------- */
function ask(title, msg, yesText, fn){
  txt($("dt"), title);
  txt($("dm"), msg);
  txt($("dYes"), yesText);
  $("mask").classList.add("show");
  $("dYes").onclick = function(){ $("mask").classList.remove("show"); fn(); };
  $("dNo").onclick = function(){ $("mask").classList.remove("show"); };
}

function safeSnap(id){
  return /^[A-Za-z0-9._-]+$/.test(id);
}

function askRestore(id){
  if(id !== "latest" && !safeSnap(id)){
    toast("快照名异常，已取消");
    return;
  }
  var label = (id === "latest")
    ? ("最新快照 " + (info.lastsnap || ""))
    : id;

  ask("确认还原",
    "将用 " + label + " 覆盖手机上的对应数据。\n" +
    "用户文件按快照还原，应用数据会先清空再解包。\n\n" +
    "还原完必须重启手机，否则应用可能读不到数据。",
    "开始还原",
    function(){ runTask('restore "' + id + '" --yes', "还原中"); });
}

/* ---------------- 事件绑定 ---------------- */
function bind(){
  $("bIncr").onclick = function(){ runTask("backup", "增量备份"); };

  $("bFull").onclick = function(){
    ask("全量备份",
      "会对所有内容重新打一份完整基线，耗时较长（你的数据约 190GB，可能要 40-90 分钟）。\n" +
      "增量备份已经能覆盖日常使用，只有怀疑旧快照损坏时才需要全量。",
      "仍然全量",
      function(){ runTask("backup --full", "全量备份"); });
  };

  $("bRestore").onclick = function(){ askRestore("latest"); };
  $("bDoctor").onclick  = function(){ runQuick("doctor", "自检"); };
  $("bList").onclick    = function(){ runQuick("list", "快照列表"); };
  $("bLogs").onclick    = function(){ runQuick("logs", "日志"); };

  $("bPrune").onclick = function(){
    ask("清理旧快照",
      "按配置里的 KEEP_FULL 删除更早的整条快照链，删除后无法恢复。\n\n" +
      "一条链可能有上百 GB、上百万个文件，清理要跑几分钟，别退出面板。",
      "清理",
      // 用 runTask 而不是 runQuick：清理几百 GB 会超过 runQuick 的 90 秒上限，
      // 到点后界面会误报「失败」，而磁盘上的删除其实还在继续。
      function(){ runTask("prune", "清理中"); });
  };

  $("bReload").onclick = function(){ refresh(); };
  $("bClear").onclick  = function(){ headText = ""; paint(""); };
}

/* ---------------- 启动 ---------------- */
function boot(){
  bind();
  setRun(false, "空闲");
  diag();

  if(!window.ksu || typeof window.ksu.exec !== "function"){
    paint("这个页面没有拿到 KernelSU 接口，所以按钮点了不会动。\n\n" +
          "正确打开方式：在 KernelSU / SukiSU 管理器里，进入「模块」页面，\n" +
          "找到 OP15 一键备份，点卡片上的「打开」。\n\n" +
          "直接用浏览器打开这个文件是不行的（没有 root 通道）。");
    txt($("ctitle"), "缺少接口");
    $("dot").className = "dot err";
    txt($("disk"), "无法访问");
    $("disk").className = "v err";
    diag();
    return;
  }

  refresh().then(function(){
    if(info.busy === "1"){
      headText = "";
      paint("检测到有备份任务正在后台运行，显示实时进度…");
      setRun(true, "运行中");
      pollTick = 0;
      // 上一次面板留下的「已完成」标记要先清掉，
      // 否则一进来就看到上一轮的退出码，以为这轮已经结束了。
      kexec("rm -f " + DONEF + " 2>/dev/null; echo ok", 8000).then(poll);
    }
  });

  setInterval(function(){ if(!busy && !refreshing) refresh(); }, 15000);
}

if(document.readyState === "loading"){
  document.addEventListener("DOMContentLoaded", boot);
}else{
  boot();
}
