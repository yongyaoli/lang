// ==============================================================================
// Web OTA Console — ESP32 板端信息与运行日志控制台 (单文件自包含, 可经 /api/ota 自更新)
//
// 能力:
//   1. 网页实时展示板子信息: 芯片/IDF/固件版本/主频/堆/运行时长/时间/IP/MAC/
//      WiFi/Flash 与 l_script 分区状态/模块裁剪开关/请求与日志计数
//   2. 环形运行日志: 启动、联网、每个 HTTP 请求、心跳采样、OTA 与错误均同时写串口与网页
//   3. Web OTA: 网页粘贴 L 源码 -> 口令 + CRC32 校验 -> 写入 l_script 分区 (不立即执行)
//      -> 手动重启生效, 避免未授权代码热执行
//
// 使用:
//   PC 预览:  l examples/web_ota_console.l  -> http://127.0.0.1:8080/
//   真机烧录: l -u COM3 examples/web_ota_console.l
//   OTA 口令: 不写死在仓库里, 请放 /flash/ota_token.txt 并在网页输入同一口令
// ==============================================================================

import "fs";
import "json";
import "ota";

let SERVER_PORT = 8090;
let MAX_LOGS = 60;
let OTA_TOKEN = "CHANGE_ME_OTA_TOKEN";  // 占位符: 实际口令从 /flash/ota_token.txt 读取
// WiFi 凭据不入库: 默认值仅为占位符, 板端可用 /flash/wifi.txt 覆盖
// (第一行 SSID, 第二行 密码); PC 侧桥接服务也会从本地 .local 配置注入。
let WIFI_SSID = "YOUR_WIFI_SSID";
let WIFI_PASS = "YOUR_WIFI_PASSWORD";

let logs = [];
let log_seq = 0;
let req_count = 0;
let boot_ms = ESP32.ticks_ms();

fn uptime_s() {
    return floor((ESP32.ticks_ms() - boot_ms) / 1000);
}

// 同时写串口与网页环形日志缓冲
fn weblog(level, msg) {
    log_seq = log_seq + 1;
    logs.push({"seq": log_seq, "t": uptime_s(), "date": datetime(), "level": level, "msg": str(msg)});
    if len(logs) > MAX_LOGS {
        let keep = [];
        for let i = len(logs) - MAX_LOGS; i < len(logs); i = i + 1 { keep.push(logs[i]); }
        logs = keep;
    }
    print("[", level, " ", uptime_s(), "s] ", msg);
}

// ------------------------------------------------------------------------------
// 1. 启动 / 联网 / 对时 (每一步都进日志)
// ------------------------------------------------------------------------------
set_timezone("CST-8");
weblog("INFO", "Web OTA Console 启动, 解释器 " + sys_version() + " / 平台 " + sys_platform());
let inf0 = ESP32.info();
weblog("INFO", "芯片 " + inf0.chip + " (" + inf0.arch + ", " + str(inf0.cores) + " 核 " + str(inf0.freq_mhz) + "MHz), IDF " + inf0.idf);

try {
    let tk = FS.read("/flash/ota_token.txt");
    if tk != nil and len(trim(tk)) > 0 { OTA_TOKEN = trim(tk); weblog("INFO", "已从 /flash/ota_token.txt 载入 OTA 口令"); }
} catch (e) {}

// /flash/wifi.txt: 第一行 SSID, 第二行 密码 (仅存板子, 不写进仓库)
try {
    let wc = FS.read("/flash/wifi.txt");
    if wc != nil {
        let nl = find(wc, "\n");
        if nl > 0 {
            let s = trim(substr(wc, 0, nl));
            let p = trim(substr(wc, nl + 1));
            if len(s) > 0 and len(p) > 0 {
                WIFI_SSID = s;
                WIFI_PASS = p;
                weblog("INFO", "已从 /flash/wifi.txt 载入 WiFi 配置");
            }
        }
    }
} catch (e) {}

if !wifi_is_connected() {
    if WIFI_SSID == "YOUR_WIFI_SSID" {
        weblog("WARN", "未配置 WiFi: 请写 /flash/wifi.txt 或由桥接服务注入本地凭据");
    } else {
        weblog("INFO", "正在连接 WiFi " + WIFI_SSID + " ...");
        try {
            wifi_connect(WIFI_SSID, WIFI_PASS, 15000);
            weblog("INFO", "WiFi 已连接, IP " + str(wifi_ip()));
        } catch (e) {
            weblog("WARN", "WiFi 连接失败: " + str(e) + " (仍可用串口 REPL 与本机预览)");
        }
    }
} else {
    weblog("INFO", "WiFi 已在线, IP " + str(wifi_ip()));
}

// SNTP 对时在外网不通时会阻塞 5 秒并消耗 socket, 交由网页展示本地时钟即可,
// 这里只做一次 1 秒的尽力尝试, 失败不影响 Web 服务可用性。
if wifi_is_connected() {
    try {
        sntp_sync("ntp.aliyun.com", 1000);
        weblog("INFO", "北京时间同步完成 " + datetime());
    } catch (e) {
        weblog("WARN", "SNTP 跳过 (使用本地时钟): " + str(e));
    }
}

let ota_st = OTA.status();
weblog("INFO", "l_script 分区: " + ota_st.status + " / " + str(ota_st.script_length) + "B / " + ota_st.script_crc32);

// ------------------------------------------------------------------------------
// 2. 网页 (纯内联, 无外部资源)
// ------------------------------------------------------------------------------
let PAGE_HTML =
"<!DOCTYPE html><html lang='zh-CN'><head><meta charset='UTF-8'>" +
"<meta name='viewport' content='width=device-width,initial-scale=1'>" +
"<title>ESP32 Web OTA 控制台</title><style>" +
":root{--bg:#0f172a;--card:#1e293b;--bd:#334155;--tx:#f8fafc;--mut:#94a3b8;--ac:#38bdf8;--ok:#22c55e;--warn:#f59e0b;--err:#ef4444}" +
"*{box-sizing:border-box}body{margin:0;padding:20px;background:var(--bg);color:var(--tx);font-family:'Segoe UI','Microsoft YaHei',sans-serif;line-height:1.55}" +
".wrap{max-width:1080px;margin:0 auto}h1{font-size:21px;margin:0 0 4px;color:var(--ac)}.sub{color:var(--mut);font-size:13px;margin-bottom:16px}" +
".card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:16px 18px;margin-bottom:16px}" +
"h2{font-size:15px;margin:0 0 12px;color:#e2e8f0}" +
".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:10px}" +
".kv{background:#0b1120;border:1px solid var(--bd);border-radius:8px;padding:9px 11px}" +
".kv .k{color:var(--mut);font-size:11px;letter-spacing:.4px;text-transform:uppercase}" +
".kv .v{font-size:15px;font-weight:600;margin-top:2px;word-break:break-all}" +
"button{background:var(--ac);color:#0f172a;border:0;border-radius:6px;padding:7px 13px;font-weight:600;cursor:pointer;font-size:13px}" +
"button.sec{background:#334155;color:var(--tx)}button.danger{background:var(--err);color:#fff}" +
"input,textarea{background:#0b1120;color:#e2e8f0;border:1px solid var(--bd);border-radius:6px;padding:8px;font-family:Consolas,monospace;font-size:13px}" +
"input{padding:6px 9px}textarea{width:100%;height:130px;margin:9px 0}" +
"#log{height:280px;overflow:auto;background:#020617;border:1px solid var(--bd);border-radius:8px;padding:11px;font:12px/1.65 Consolas,monospace;white-space:pre-wrap;word-break:break-word}" +
".INFO{color:#86efac}.WARN{color:#fbbf24}.ERROR{color:#fca5a5}.OTA{color:#7dd3fc}.REQ{color:#94a3b8}" +
".row{display:flex;gap:9px;align-items:center;flex-wrap:wrap}.pill{font-size:12px;background:#0b1120;border:1px solid var(--bd);border-radius:20px;padding:4px 11px;color:var(--mut)}" +
"#otaMsg{font-size:12px;color:var(--mut)}.hint{font-size:12px;color:var(--mut)}" +
"</style></head><body><div class='wrap'>" +
"<h1>ESP32 Web OTA 控制台</h1><div class='sub' id='topbar'>正在读取板子信息...</div>" +
"<div class='card'><h2>板子信息 <span class='pill' id='uPill'>-</span></h2><div class='grid' id='info'></div></div>" +
"<div class='card'><h2>运行日志 (串口同源输出)</h2>" +
"<div class='row' style='margin-bottom:9px'><button class='sec' onclick='loadLogs()'>立即刷新</button>" +
"<label class='hint'><input type='checkbox' id='autoLog' checked style='vertical-align:middle'> 每 2 秒自动刷新</label>" +
"<span class='pill' id='logCount'>-</span></div><div id='log'></div></div>" +
"<div class='card'><h2>Web OTA 热更新 (CRC32 + 口令校验, 写入后手动重启生效)</h2>" +
"<div class='row'><span class='hint'>OTA 口令</span><input id='tok' type='password' placeholder='来自 /flash/ota_token.txt' style='width:190px'>" +
"<span class='hint'>可粘贴新脚本, 或用下方按钮载入当前脚本</span></div>" +
"<textarea id='code' placeholder='在此粘贴新的 L 语言脚本源码...'></textarea>" +
"<div class='row'><button onclick='doOta()'>烧录到 l_script 分区</button>" +
"<button class='sec' onclick='document.getElementById(\"code\").value=location.href+\" (请粘贴本地 .l 文件内容)\"'>填入示例</button>" +
"<button class='danger' onclick='doRestart()'>重启板子</button><span id='otaMsg'></span></div>" +
"<p class='hint'>口令随 X-OTA-Token 发送; CRC32 由浏览器按 UTF-8 字节计算并随 X-OTA-CRC 发送, 板端复算比对后才写 Flash。</p></div>" +
"<script>" +
"function esc(s){return (s==null?'':s+'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}" +
"function fmtBytes(n){return n==null?'-':(n/1024).toFixed(1)+' KB';}" +
"function loadInfo(){fetch('/api/info').then(r=>r.json()).then(d=>{" +
"document.getElementById('topbar').innerText='在线 · '+d.ip+' · 运行 '+d.uptime_s+'s · '+d.date+' · 已处理 '+d.req_count+' 个请求';" +
"document.getElementById('uPill').innerText='每 3 秒刷新 · 日志 '+d.log_count+' 条';" +
"let a=[['固件版本',d.firmware],['IDF 框架',d.idf],['芯片型号',d.chip],['架构/核心',d.arch+' / '+d.cores+' 核'],['CPU 主频',d.freq_mhz+' MHz']," +
"['可用堆内存',fmtBytes(d.free_heap)],['运行时长',d.uptime_s+' s'],['本地时间',d.date],['时区',d.timezone],['局域网 IP',d.ip],['WiFi SSID',d.ssid]," +
"['MAC 地址',d.mac],['/flash 可用',fmtBytes(d.vfs_free)],['l_script 状态',d.ota_status],['当前脚本',d.script_bytes+' B'],['脚本 CRC32',d.script_crc32]," +
"['解释器堆',d.heap_mode],['sys 模块',d.mods.sys?'已启用':'未启用'],['宿主 OS 函数',d.mods.sys_host?'可用':'已裁剪'],['请求计数',d.req_count]];" +
"document.getElementById('info').innerHTML=a.map(x=>'<div class=kv><div class=k>'+esc(x[0])+'</div><div class=v>'+esc(x[1])+'</div></div>').join('');" +
"}).catch(e=>{document.getElementById('topbar').innerText='板子未响应: '+e;});}" +
"function loadLogs(){fetch('/api/logs').then(r=>r.json()).then(d=>{" +
"let box=document.getElementById('log');let atBottom=box.scrollTop+box.clientHeight>=box.scrollHeight-30;" +
"box.innerHTML=d.lines.map(l=>'<div class='+esc(l.level)+'>['+esc(l.t)+'s] '+esc(l.date)+' ['+esc(l.level)+'] '+esc(l.msg)+'</div>').join('');" +
"document.getElementById('logCount').innerText=d.total+' 条记录 / 缓冲 '+d.count+' 条';if(atBottom)box.scrollTop=box.scrollHeight;" +
"}).catch(()=>{});}" +
"function crc32(s){let b=new TextEncoder().encode(s),crc=0xffffffff;for(let i=0;i<b.length;i++){let c=(crc^b[i])&255;for(let k=0;k<8;k++)c=(c&1)?(c>>>1)^0xEDB88320:c>>>1;crc=(crc>>>8)^c;}return (crc^0xffffffff)|0;}" +
"function doOta(){let code=document.getElementById('code').value;if(!code.trim()){document.getElementById('otaMsg').innerText='请先粘贴脚本';return;}" +
"let m=document.getElementById('otaMsg');m.style.color='#94a3b8';m.innerText='正在推送并校验...';" +
"fetch('/api/ota',{method:'POST',headers:{'X-OTA-Token':document.getElementById('tok').value,'X-OTA-CRC':String(crc32(code))},body:code})" +
".then(r=>r.json()).then(d=>{m.style.color=d.ok?'#22c55e':'#ef4444';m.innerText=d.ok?('写入成功 '+d.bytes+'B / '+d.crc32+'，请点「重启板子」生效'):('失败: '+d.error);loadInfo();loadLogs();})" +
".catch(e=>{m.style.color='#ef4444';m.innerText='网络异常: '+e;});}" +
"function doRestart(){if(confirm('确定要重启 ESP32 吗？'))fetch('/api/restart',{method:'POST'}).then(()=>{document.getElementById('otaMsg').innerText='重启指令已发送';});}" +
"loadInfo();loadLogs();setInterval(loadInfo,3000);setInterval(function(){if(document.getElementById('autoLog').checked)loadLogs();},2000);" +
"</script></div></body></html>";

// ------------------------------------------------------------------------------
// 3. HTTP 报文读写
// ------------------------------------------------------------------------------
fn header_value(header_str, name) {
    let low = lower(header_str);
    let key = lower(name) + ":";
    let idx = find(low, key);
    if idx < 0 { return ""; }
    let sub = substr(header_str, idx + len(key));
    let nl = find(sub, "\n");
    if nl >= 0 { sub = substr(sub, 0, nl); }
    return trim(sub);
}

fn content_length(header_str) {
    let v = num(header_value(header_str, "Content-Length"));
    return v != nil ? floor(v) : 0;
}

fn read_request(client) {
    let raw = client.recv(2048, 800);
    if raw == nil or len(raw) == 0 { return nil; }
    let sep = find(raw, "\r\n\r\n");
    if sep < 0 { return raw; }
    let need = sep + 4 + content_length(substr(raw, 0, sep));
    if need > 49152 { need = 49152; }
    let tries = 0;
    while len(raw) < need and tries < 20 {
        let more = client.recv(2048, 400);
        if more == nil or len(more) == 0 { break; }
        raw = raw + more;
        tries = tries + 1;
    }
    return raw;
}

fn send_http(client, code_text, ctype, body_str) {
    client.send("HTTP/1.1 " + code_text + "\r\nContent-Type: " + ctype + "; charset=utf-8\r\n" +
                "Cache-Control: no-store\r\nConnection: close\r\nContent-Length: " + str(len(body_str)) +
                "\r\n\r\n" + body_str);
}

fn send_json(client, code_text, obj) {
    send_http(client, code_text, "application/json", JSON.stringify(obj));
}

// ------------------------------------------------------------------------------
// 4. 板子信息 / 日志 API
// ------------------------------------------------------------------------------
fn device_info() {
    let inf = ESP32.info();
    let cfg = ESP32.config();
    let fsi = FS.info();
    let ost = OTA.status();
    let hp = ESP32.heap();
    return {
        "device": "ESP32 Web OTA Console",
        "firmware": sys_version(),
        "platform": sys_platform(),
        "idf": inf.idf,
        "chip": inf.chip,
        "arch": inf.arch,
        "cores": inf.cores,
        "freq_mhz": inf.freq_mhz,
        "free_heap": ESP32.free_heap(),
        "heap_mode": hp.mode,
        "uptime_s": uptime_s(),
        "date": datetime(),
        "timezone": "CST-8",
        "ip": wifi_ip() != nil ? wifi_ip() : "127.0.0.1",
        "ssid": wifi_ssid(),
        "mac": wifi_mac(),
        "vfs_free": floor(fsi.free_bytes),
        "ota_status": ost.status,
        "script_bytes": ost.script_length,
        "script_crc32": ost.script_crc32,
        "partition": cfg.flash_partition,
        "mods": cfg.modules,
        "req_count": req_count,
        "log_count": log_seq
    };
}

// ------------------------------------------------------------------------------
// 5. 路由
// ------------------------------------------------------------------------------
fn handle_request(client) {
    let req = read_request(client);
    if req == nil or len(req) == 0 { return nil; }
    let sep = find(req, "\r\n\r\n");
    let hdr = sep >= 0 ? substr(req, 0, sep) : req;
    let first_line = hdr;
    let nl = find(first_line, "\n");
    if nl >= 0 { first_line = substr(first_line, 0, nl); }
    let body = sep >= 0 ? substr(req, sep + 4) : "";
    req_count = req_count + 1;
    weblog("REQ", trim(first_line) + " (" + str(len(body)) + "B)");

    if contains(first_line, "GET / ") or contains(first_line, "GET /index.html") {
        send_http(client, "200 OK", "text/html", PAGE_HTML);
        return nil;
    }
    if contains(first_line, "GET /api/info") {
        send_json(client, "200 OK", device_info());
        return nil;
    }
    if contains(first_line, "GET /api/logs") {
        // 流式分块发送: 避免把整份日志 (数十条, 可达 18KB) 拼成一个连续大字符串。
        // ESP32 堆碎片化时无法申请 8~18KB 连续块, 会直接 OOM 重启;
        // 每次只发送单条日志的 JSON (约 150~300B), 单块需求小, 稳定得多。
        // 无 Content-Length + Connection: close: 响应体到连接关闭为止 (HTTP/1.1 合法)。
        client.send("HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\n" +
                    "Cache-Control: no-store\r\nConnection: close\r\n\r\n" +
                    "{\"total\":" + str(log_seq) + ",\"count\":" + str(len(logs)) + ",\"lines\":[");
        for let i = 0; i < len(logs); i = i + 1 {
            if i > 0 { client.send(","); }
            client.send(JSON.stringify(logs[i]));
        }
        client.send("]}");
        return nil;
    }
    if contains(first_line, "GET /api/health") {
        send_json(client, "200 OK", {"ok": true, "uptime_s": uptime_s()});
        return nil;
    }

    if contains(first_line, "POST /api/ota") {
        let tok = header_value(hdr, "X-OTA-Token");
        if tok != OTA_TOKEN {
            weblog("WARN", "OTA 拒绝: 口令不正确");
            send_json(client, "403 Forbidden", {"ok": false, "error": "OTA 口令校验失败"});
            return nil;
        }
        if len(body) < 10 {
            send_json(client, "400 Bad Request", {"ok": false, "error": "脚本内容为空或过短"});
            return nil;
        }
        let got_crc = OTA.crc32(body);   // int32 有符号表示
        let want_crc = num(header_value(hdr, "X-OTA-CRC"));
        // 兼容浏览器传出的有符号 CRC 或无符号十进制写法
        if want_crc != nil and want_crc > 2147483647.0 { want_crc = want_crc - 4294967296.0; }
        if want_crc == nil or got_crc != want_crc {
            weblog("ERROR", "OTA CRC32 不匹配: 浏览器 " + str(want_crc) + " / 板端 " + str(got_crc));
            send_json(client, "400 Bad Request", {"ok": false, "error": "CRC32 校验失败, 数据可能在传输中损坏"});
            return nil;
        }
        try {
            // 传真实 CRC32, 且 auto_exec=false: 不允许未经重启确认的代码立即执行
            let res = OTA.update_from_string(body, got_crc, false);
            weblog("OTA", "Web OTA 写入成功 " + str(res.bytes) + "B / " + res.crc32 + " (待重启生效)");
            send_json(client, "200 OK", {"ok": true, "bytes": res.bytes, "crc32": res.crc32, "auto_exec": false});
        } catch (e) {
            weblog("ERROR", "Web OTA 写入失败: " + str(e));
            send_json(client, "500 Internal Server Error", {"ok": false, "error": str(e)});
        }
        return nil;
    }

    if contains(first_line, "POST /api/restart") {
        weblog("OTA", "收到网页重启指令");
        send_json(client, "200 OK", {"ok": true});
        client.close();
        sleep(0.3);
        ESP32.restart();
        return nil;
    }

    send_json(client, "404 Not Found", {"ok": false, "error": "Not Found"});
}

// ------------------------------------------------------------------------------
// 6. 常驻服务循环 (含心跳日志, 让网页持续看到板子在跑)
// ------------------------------------------------------------------------------
// 板端 TcpServer 为可选能力: WiFi 不稳定/堆紧张时 socket 可能创建失败,
// 但绝不能让脚本因此退出 —— 网页信息由 PC 串口桥解析本脚本的串口日志得到,
// 只要心跳持续, 网页就能实时看到板子状态。绑定失败时降级为纯心跳模式。
let srv = nil;
try {
    srv = TcpServer(SERVER_PORT);
    weblog("INFO", "HTTP 服务已监听 :" + str(SERVER_PORT) + " -> http://" +
                   (wifi_ip() != nil ? wifi_ip() : "127.0.0.1") + ":" + str(SERVER_PORT) + "/");
} catch (e) {
    weblog("WARN", "板端 HTTP 监听不可用 (" + str(e) + "), 降级为串口日志模式, 网页仍经 PC 桥可见");
}

// 服务循环采用「有限 for + accept(500) 自带让出 CPU」结构。
// 真机实测: ESP-IDF 下 while true + sleep() 的长驻循环里 accept 不会唤醒,
// 而 for 循环内轮询 accept 能稳定接入 (见 tests/manual 真机记录)。
for let loop_i = 0; loop_i < 1000000; loop_i = loop_i + 1 {
    if srv != nil {
        let client = nil;
        try { client = srv.accept(500); } catch (ae) { srv = nil; }
        if client != nil {
            weblog("REQ", "已接入客户端, 等待请求数据");
            try {
                handle_request(client);
            } catch (e) {
                weblog("ERROR", "请求处理异常: " + str(e));
            }
            try { client.close(); } catch (e2) {}
        } else if loop_i % 20 == 0 {
            weblog("INFO", "心跳: 运行 " + str(uptime_s()) + "s, 可用堆 " +
                           str(floor(ESP32.free_heap() / 1024)) + " KB, 请求 " + str(req_count) + " 次");
        }
    } else {
        sleep(0.5);
        if loop_i % 20 == 0 {
            weblog("INFO", "心跳(串口模式): 运行 " + str(uptime_s()) + "s, 可用堆 " +
                           str(floor(ESP32.free_heap() / 1024)) + " KB");
        }
    }
}
