"""Web OTA Console 本地桥: 浏览器 -> 本机 HTTP -> COM3 串口 -> ESP32.

能力:
  1. 网页实时展示板子信息 (固件/IDF/芯片/IP/堆/运行时长/脚本分区) 与串口日志
  2. 网页一键 Web OTA: 把 L 脚本经 __L_UPLOAD_BEGIN__ 协议写入 l_script 分区,
     写入成功后自动复位让新脚本生效
  3. 网页重启板子

背景: 板端 L 脚本的 TcpServer 在 ESP-IDF 长驻循环下 accept 不唤醒, 因此把
      「信息与日志网页」放在 PC 侧, 通过串口与板子直连, 功能仍然闭环。

用法: python tools/web_ota_bridge.py COM3 [port=8099]
"""
import sys, os, re, json, time, zlib, threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

try:
    import serial
except ImportError:
    print("需要 pyserial: pip install pyserial")
    sys.exit(1)

COM = sys.argv[1] if len(sys.argv) > 1 else "COM3"
PORT = int(sys.argv[2]) if len(sys.argv) > 2 else 8099
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DEFAULT_SCRIPT = os.path.join(ROOT, "examples", "web_ota_console.l")
# 本地 WiFi 凭据 (被 .gitignore 的 *.local 规则忽略), 形如 {"ssid":"...","pass":"..."}
# 存在时, /api/default-script 会把仓库里的占位符替换成本地真实值, 功能不退化且不泄露。
CREDS_LOCAL = os.path.join(ROOT, "tools", "web_ota_bridge.local")

ser = serial.Serial()
ser.port = COM
ser.baudrate = 115200
ser.timeout = 0.05
ser.dtr = False
ser.rts = False
ser.open()

lines = []          # {"t","level","msg"}
seq = 0
lock = threading.Lock()          # 保护 lines / capture, 只做短暂占用
op_lock = threading.Lock()       # 串口控制操作互斥 (复位/烧录), 与 lock 分离避免死锁
MAX_LINES = 400
BOOT = time.time()
capture = bytearray()            # 控制操作期间的原始串口字节
capture_on = False
last_serial_ts = time.time()     # 最近一次收到板子数据的时间


def push(level, msg):
    global seq
    msg = msg.rstrip("\r\n")
    if not msg:
        return
    seq += 1
    with lock:
        lines.append({"seq": seq, "t": time.strftime("%H:%M:%S"), "level": level, "msg": msg})
        if len(lines) > MAX_LINES:
            del lines[:len(lines) - MAX_LINES]


def classify(msg):
    if re.search(r"assert failed|Guru|abort|运行时错误|\[ FAIL \]|\[ERROR\]", msg):
        return "ERROR"
    if re.search(r"\[ WARN |\[WARN\]|W \(|\[WARN\]|失败|跳过", msg):
        return "WARN"
    if re.search(r"\[ INFO |\[INFO\]|\[ REQ |\[REQ\]|\[ OTA |\[OTA\]", msg):
        return "INFO"
    return "LOG"


def set_capture(on):
    global capture_on
    with lock:
        capture_on = on
        if on:
            capture.clear()


def capture_text():
    with lock:
        return bytes(capture).decode("utf-8", "replace")


def serial_reader():
    """唯一的串口读取者: 所有收包都进日志缓冲, 控制操作期间同时进 capture。"""
    global last_serial_ts
    buf = b""
    while True:
        try:
            d = ser.read(4096)
            if d:
                last_serial_ts = time.time()
                with lock:
                    if capture_on:
                        capture.extend(d)
                buf += d
                while b"\n" in buf:
                    raw, buf = buf.split(b"\n", 1)
                    txt = raw.decode("utf-8", "replace")
                    txt = re.sub(r"\x1b\[[0-9;]*m", "", txt).rstrip("\r")
                    push(classify(txt), txt)
            else:
                time.sleep(0.01)
        except Exception as e:
            push("ERROR", "串口读取异常: " + str(e))
            time.sleep(0.2)


threading.Thread(target=serial_reader, daemon=True).start()


def snapshot():
    with lock:
        return list(lines)


def device_info():
    snap = snapshot()
    txt = "\n".join(x["msg"] for x in snap)

    def last(pattern, default=""):
        m = re.findall(pattern, txt)
        return m[-1] if m else default

    scr = last(r"l_script 分区脚本,?\s*\(([^)]*)\)", "")
    sb = re.search(r"(\d+)\s*字节", scr)
    sc = re.search(r"CRC32=(0x[0-9A-Fa-f]+)", scr)
    arch = re.findall(r"芯片 ESP32 \(([^,]+), (\d+) 核 (\d+)MHz\)", txt)
    a = arch[-1] if arch else ("", "", "")
    up = last(r"心跳: 运行 (\d+)s", "")
    fresh = time.time() - last_serial_ts
    return {
        "device": "ESP32 Web OTA Console (串口桥)",
        "serial_port": COM,
        "baud": 115200,
        "online": fresh < 30,
        "last_serial_s": int(fresh),
        "firmware": last(r"L 语言 ESP32 固件 ([0-9.]+)", ""),
        "idf": last(r"IDF (v[0-9][^\s,)\]]*)", last(r"ESP-IDF:\s*(v[0-9.\w-]+)", "")),
        "chip": last(r"芯片 (ESP32[^\s(,]*)", ""),
        "arch": a[0],
        "cores": a[1],
        "freq_mhz": a[2],
        "ip": last(r"sta ip: ([0-9.]+)", last(r"WiFi 已(?:连接|在线), IP ([0-9.]+)", "")),
        "ssid": last(r"正在连接 WiFi (\S+)", ""),
        "vfs_free_kb": last(r"(?:剩余|总计) (\d+) KB", ""),
        "uptime_s": up,
        "free_heap_kb": last(r"可用堆 (\d+) KB", ""),
        "boot_check": "ok" if scr else "",
        "ota_status": last(r"l_script 分区: (\S+) /", ""),
        "script_bytes": sb.group(1) if sb else "",
        "script_crc32": sc.group(1) if sc else "",
        "board_http": last(r"HTTP 服务已监听 :(\d+)", ""),
        "bridge_uptime_s": int(time.time() - BOOT),
        "log_count": seq,
        "log_lines": len(snap)
    }


def default_script_text():
    """返回网页默认脚本; 若有本地凭据配置, 用真实值替换仓库占位符。"""
    txt = open(DEFAULT_SCRIPT, encoding="utf-8").read()
    if os.path.exists(CREDS_LOCAL):
        try:
            with open(CREDS_LOCAL, encoding="utf-8") as f:
                cfg = json.load(f)
            # 只替换 let 声明行; 守卫里的 WIFI_SSID == "YOUR_WIFI_SSID" 必须保留,
            # 否则注入真实值后守卫反而命中, 板子会误判「未配置 WiFi」。
            for key, decl in (("ssid", 'let WIFI_SSID = "YOUR_WIFI_SSID";'),
                              ("pass", 'let WIFI_PASS = "YOUR_WIFI_PASSWORD";')):
                val = str(cfg.get(key, "")).replace('"', '\\"')
                if val:
                    txt = txt.replace(decl, decl.split('= "')[0] + '= "' + val + '";')
        except Exception as e:
            push("WARN", "本地 WiFi 配置读取失败, 使用占位符: " + str(e))
    return txt


def read_until(pattern, timeout_s):
    """等待 capture 中出现 pattern, 返回累计文本 (不再与 serial_reader 抢读串口)。"""
    end = time.time() + timeout_s
    while time.time() < end:
        txt = capture_text()
        if pattern in txt:
            return txt
        time.sleep(0.02)
    return capture_text()


def reset_board(skip_script=False):
    """RTS 脉冲复位板子; skip_script=True 时在 1 秒逃生窗口内发 Ctrl+C 跳过自启。"""
    push("OTA", "正在复位板子" + ("并进入 REPL (跳过自启脚本) ..." if skip_script else " (正常运行自启脚本) ..."))
    ser.rts = True
    ser.dtr = False
    time.sleep(0.15)
    ser.rts = False
    ser.dtr = False
    if skip_script:
        end = time.time() + 5
        while time.time() < end:
            ser.write(b"\x03")
            ser.flush()
            txt = capture_text()
            if "esp32>>>" in txt or "^C" in txt:
                break
            time.sleep(0.1)
        time.sleep(0.3)
        return "esp32>>>" in capture_text() or "^C" in capture_text()
    return True


def serial_upload(data):
    """复刻 l -u 的 __L_UPLOAD_BEGIN__ 协议, 返回 (ok, 信息)。"""
    data = data.replace(b"\r", b"")
    crc = zlib.crc32(data) & 0xFFFFFFFF
    if not (0 < len(data) < 128 * 1024):
        return False, "脚本长度无效"
    with op_lock:
        set_capture(True)
        try:
            reset_board(skip_script=True)
            ser.reset_input_buffer()
            hdr = ("__L_UPLOAD_BEGIN__ %d 0x%08X 1\n" % (len(data), crc)).encode("ascii")
            ser.write(hdr)
            ser.flush()
            txt = read_until("__L_UPLOAD_READY__", 5)
            if "__L_UPLOAD_READY__" not in txt:
                return False, "板子未响应 __L_UPLOAD_READY__: " + txt[-200:].strip()
            for i in range(0, len(data), 64):
                ser.write(data[i:i + 64])
                ser.flush()
                time.sleep(0.006)
            out = read_until("__L_UPLOAD_OK__", 10)
            if "__L_UPLOAD_OK__" not in out:
                return False, "烧录失败: " + out[-200:].strip()
            push("OTA", "Web OTA 写入成功 %d 字节 (CRC32=0x%08X)" % (len(data), crc))
        finally:
            set_capture(False)
        # 复位让新脚本自启生效, 同时把启动日志收进网页
        set_capture(True)
        try:
            reset_board(skip_script=False)
            read_until("检测到 l_script 分区脚本", 8)
        finally:
            set_capture(False)
        return True, "已写入 %d 字节, CRC32=0x%08X, 板子已重启生效" % (len(data), crc)


PAGE = """<!DOCTYPE html><html lang="zh-CN"><head><meta charset="UTF-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>ESP32 Web OTA 控制台</title>
<style>
:root{--bg:#0f172a;--card:#1e293b;--bd:#334155;--tx:#f8fafc;--mut:#94a3b8;--ac:#38bdf8;--ok:#22c55e;--warn:#fbbf24;--err:#fca5a5}
*{box-sizing:border-box}body{margin:0;padding:20px;background:var(--bg);color:var(--tx);font-family:'Segoe UI','Microsoft YaHei',sans-serif;line-height:1.55}
.wrap{max-width:1080px;margin:0 auto}h1{font-size:21px;margin:0 0 4px;color:var(--ac)}.sub{color:var(--mut);font-size:13px;margin-bottom:16px}
.card{background:var(--card);border:1px solid var(--bd);border-radius:10px;padding:16px 18px;margin-bottom:16px}h2{font-size:15px;margin:0 0 12px;color:#e2e8f0}
.grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(190px,1fr));gap:10px}
.kv{background:#0b1120;border:1px solid var(--bd);border-radius:8px;padding:9px 11px}
.kv .k{color:var(--mut);font-size:11px;letter-spacing:.4px}.kv .v{font-size:15px;font-weight:600;margin-top:2px;word-break:break-all}
button{background:var(--ac);color:#0f172a;border:0;border-radius:6px;padding:7px 13px;font-weight:600;cursor:pointer;font-size:13px}
button.sec{background:#334155;color:var(--tx)}button.danger{background:#ef4444;color:#fff}
textarea{width:100%;height:140px;background:#0b1120;color:#e2e8f0;border:1px solid var(--bd);border-radius:6px;padding:9px;font:12px/1.5 Consolas,monospace;margin:9px 0}
#log{height:300px;overflow:auto;background:#020617;border:1px solid var(--bd);border-radius:8px;padding:11px;font:12px/1.6 Consolas,monospace;white-space:pre-wrap;word-break:break-word}
.ERROR{color:var(--err)}.WARN{color:var(--warn)}.INFO{color:#86efac}.OTA{color:#7dd3fc}.LOG{color:#94a3b8}
.row{display:flex;gap:9px;align-items:center;flex-wrap:wrap}.pill{font-size:12px;background:#0b1120;border:1px solid var(--bd);border-radius:20px;padding:4px 11px;color:var(--mut)}.hint{font-size:12px;color:var(--mut)}#otaMsg{font-size:12px;color:var(--mut)}
.on{color:#86efac;border-color:#166534}.off{color:#fca5a5;border-color:#7f1d1d}
</style></head><body><div class="wrap">
<h1>ESP32 Web OTA 控制台</h1><div class="sub" id="top">正在读取板子信息...</div>
<div class="card"><h2>板子信息 <span class="pill" id="pill">-</span></h2><div class="grid" id="info"></div></div>
<div class="card"><h2>板子运行日志 (COM3 串口同源)</h2>
<div class="row" style="margin-bottom:9px"><button class="sec" onclick="loadLogs()">立即刷新</button>
<label class="hint"><input type="checkbox" id="auto" checked style="vertical-align:middle"> 每 1.5 秒自动刷新</label><span class="pill" id="lc">-</span></div><div id="log"></div></div>
<div class="card"><h2>Web OTA (网页写入 l_script 分区)</h2>
<div class="row"><button class="sec" onclick="loadDefault()">载入 web_ota_console.l</button><span class="hint">CRC32 由板端串口协议复算校验, 写入后自动复位生效</span></div>
<textarea id="code" placeholder="在此粘贴 L 语言脚本源码..."></textarea>
<div class="row"><button onclick="doOta()">一键烧录到板子</button><button class="danger" onclick="doRestart()">重启板子</button><span id="otaMsg"></span></div></div>
<script>
function esc(s){return (s==null?'':String(s)).replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}
function loadInfo(){fetch('/api/info').then(r=>r.json()).then(d=>{
let p=document.getElementById('pill');p.innerText=(d.online?'在线':'离线')+' · '+d.last_serial_s+'s 前有数据 · 每 3 秒刷新';p.className='pill '+(d.online?'on':'off');
document.getElementById('top').innerText='串口 '+d.serial_port+' @'+d.baud+' · 桥接运行 '+d.bridge_uptime_s+'s · 日志 '+d.log_count+' 条';
let a=[['固件版本',d.firmware],['IDF 框架',d.idf],['芯片',d.chip],['架构/核心',d.arch+(d.cores?' / '+d.cores+' 核':'')],['CPU 主频',d.freq_mhz?d.freq_mhz+' MHz':'-'],
['局域网 IP',d.ip],['WiFi SSID',d.ssid],['脚本运行时长',d.uptime_s?d.uptime_s+' s':'-'],['可用堆',d.free_heap_kb?d.free_heap_kb+' KB':'-'],
['/flash 容量',d.vfs_free_kb?d.vfs_free_kb+' KB':'-'],['启动自检',d.boot_check||'-'],['l_script 脚本',d.script_bytes?d.script_bytes+' B':'-'],['脚本 CRC32',d.script_crc32],
['板端 OTA.status()',d.ota_status],['板端 HTTP 端口',d.board_http],['串口',d.serial_port],['日志条数',d.log_count]];
document.getElementById('info').innerHTML=a.map(x=>'<div class=kv><div class=k>'+esc(x[0])+'</div><div class=v>'+esc(x[1]||'-')+'</div></div>').join('');
}).catch(e=>{document.getElementById('top').innerText='桥接未响应: '+e;});}
function loadLogs(){fetch('/api/logs').then(r=>r.json()).then(d=>{let b=document.getElementById('log');
let bottom=b.scrollTop+b.clientHeight>=b.scrollHeight-30;
b.innerHTML=d.lines.map(l=>'<div class='+esc(l.level)+'>'+esc(l.t)+' ['+esc(l.level)+'] '+esc(l.msg)+'</div>').join('');
document.getElementById('lc').innerText=d.total+' 条记录 / 缓冲 '+d.count;if(bottom)b.scrollTop=b.scrollHeight;});}
function loadDefault(){fetch('/api/default-script').then(r=>r.text()).then(t=>{document.getElementById('code').value=t;document.getElementById('otaMsg').innerText='已载入默认脚本 '+t.length+' 字符';});}
function doOta(){let code=document.getElementById('code').value;if(!code.trim()){document.getElementById('otaMsg').innerText='请先粘贴脚本';return;}
let m=document.getElementById('otaMsg');m.style.color='#94a3b8';m.innerText='正在通过串口写入并校验 CRC32 (约 15 秒) ...';
fetch('/api/ota',{method:'POST',body:code}).then(r=>r.json()).then(d=>{m.style.color=d.ok?'#22c55e':'#ef4444';m.innerText=(d.ok?'✅ ':'❌ ')+d.msg;loadInfo();loadLogs();}).catch(e=>{m.style.color='#ef4444';m.innerText='桥接异常: '+e;});}
function doRestart(){if(confirm('确定要复位 ESP32 吗？'))fetch('/api/restart',{method:'POST'}).then(r=>r.json()).then(d=>{document.getElementById('otaMsg').innerText=d.msg;});}
loadInfo();loadLogs();setInterval(loadInfo,3000);setInterval(function(){if(document.getElementById('auto').checked)loadLogs();},1500);
</script></div></body></html>"""


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def send(self, code, ctype, body):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", ctype + "; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.startswith("/api/info"):
            self.send(200, "application/json", json.dumps(device_info(), ensure_ascii=False))
        elif self.path.startswith("/api/logs"):
            snap = snapshot()
            self.send(200, "application/json", json.dumps({"total": seq, "count": len(snap), "lines": snap}, ensure_ascii=False))
        elif self.path.startswith("/api/health"):
            self.send(200, "application/json", json.dumps({"ok": True, "port": COM, "log_count": seq}, ensure_ascii=False))
        elif self.path.startswith("/api/default-script"):
            try:
                self.send(200, "text/plain", default_script_text())
            except Exception as e:
                self.send(404, "text/plain", str(e))
        else:
            self.send(200, "text/html", PAGE)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        body = self.rfile.read(n)
        if self.path.startswith("/api/ota"):
            ok, msg = serial_upload(body)
            self.send(200 if ok else 500, "application/json", json.dumps({"ok": ok, "msg": msg}, ensure_ascii=False))
        elif self.path.startswith("/api/restart"):
            with op_lock:
                set_capture(True)
                try:
                    reset_board(skip_script=False)
                    read_until("检测到 l_script 分区脚本", 8)
                finally:
                    set_capture(False)
            self.send(200, "application/json", json.dumps({"ok": True, "msg": "板子已复位, 自启脚本运行中"}, ensure_ascii=False))
        else:
            self.send(404, "application/json", '{"ok":false,"error":"Not Found"}')


print("Web OTA Console 桥接服务: http://127.0.0.1:%d/  (串口 %s)" % (PORT, COM), flush=True)
ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
