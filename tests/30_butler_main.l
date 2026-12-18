// =========================================================================
// 测试 30: L-Butler 主程序级回归 (examples/smart_butler.l 真实运行路径)
// 说明: 先置 L_BUTLER_TEST_MODE 再 import 主程序, 只跳过 WiFi/HTTP 监听,
//       被测函数、驱动复用和 Web 路由仍是板端执行的同一份代码。
// =========================================================================

let L_BUTLER_TEST_MODE = true;
import "fs";
import "json";

let TEST_SCHED_PATH = "/flash/test_butler_main_sched.json";
if (FS.exists(TEST_SCHED_PATH)) { FS.remove(TEST_SCHED_PATH); }
import "../examples/smart_butler.l" as Butler;

fn assert(cond, msg) {
    if not cond {
        print("[断言失败]", msg);
        exit(1);
    }
}

fn pad2(n) {
    return (n < 10 ? "0" : "") + str(n);
}

fn mock_request(req) {
    let client = {
        "req": req,
        "sent": "",
        "recv": fn(max_len, timeout_ms) { return self.req; },
        "send": fn(resp) { self.sent = resp; },
        "close": fn() {}
    };
    Butler.handle_request(client);
    return client.sent;
}

fn json_body(resp) {
    let sep = find(resp, "\r\n\r\n");
    return substr(resp, sep + 4);
}

let LOCAL_HOST = "HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n\r\n";

print("--- 1. 主程序模块初始化与驱动复用验证 ---");
assert(Butler.TEST_MODE == true, "主程序应识别测试模式");
assert(len(Butler.get_schedules()) == 0, "测试模式日程表应为空");
assert(Butler.buzzer != nil and Butler.sched != nil and Butler.llm != nil, "主程序应复用三个 drivers 实例");
print("L-Butler 主程序已复用 Buzzer/Scheduler/LLM 驱动");

print("--- 2. 日程 Web API: 非法时间拒绝与复杂周期落库 ---");
let bad = mock_request("POST /api/schedules/add " + LOCAL_HOST + "{\"time\":\"25:00\",\"title\":\"非法时间\",\"repeat\":\"once\",\"day_rule\":\"\"}");
let bad_json = JSON.parse(json_body(bad));
assert(bad_json.ok == false, "25:00 非法时间应被日程 API 拒绝");

let good = mock_request("POST /api/schedules/add " + LOCAL_HOST + "{\"time\":\"09:30\",\"title\":\"主程序级测试\",\"repeat\":\"monthly\",\"day_rule\":\"L4\"}");
let good_json = JSON.parse(json_body(good));
assert(good_json.ok == true and good_json.item.repeat == "monthly", "每月最后周四日程应写入成功");
assert(len(Butler.get_schedules()) == 1 and Butler.get_schedules()[0].day_rule == "L4", "主程序日程表应保留 L4 规则");

let listed = JSON.parse(json_body(mock_request("GET /api/schedules HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")));
assert(len(listed) == 1 and listed[0].title == "主程序级测试", "GET /api/schedules 应返回主程序日程表");
print("日程 API 非法时间拒绝与复杂周期落库正常");

print("--- 3. /api/state 字段完整性验证 ---");
let state = JSON.parse(json_body(mock_request("GET /api/state HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")));
assert(state.device_name != nil and state.chip != nil and state.env != nil, "/api/state 缺少设备或环境字段");
assert(state.history != nil and state.sched_total == 1 and state.sched_enabled == 1, "/api/state 缺少历史或日程计数字段");
print("/api/state 字段完整性与日程计数正常");

print("--- 4. 离线 AI 经主程序解析并落库 ---");
let ans = Butler.ask_butler_ai("提醒我每月28号 计算个人账目");
assert(ans.ok == true and ans.mode == "offline", "无 Key 应走驱动离线模式");
assert(len(ans.created) == 1, "离线问答应经主程序落库 1 条日程");
assert(ans.created[0].repeat == "monthly" and ans.created[0].day_rule == "28", "应解析每月28号复杂周期");
assert(len(Butler.get_schedules()) == 2, "主程序日程表应累计到 2 条");
print("离线问答经主程序落库与复杂周期解析正常");

print("--- 5. 补触发窗口与同日幂等验证 ---");
let now_lt = localtime();
let cur_min = floor(now_lt.hour) * 60 + floor(now_lt.minute);
let late_min = 5;
if cur_min < late_min { late_min = cur_min; }
let fire_min = cur_min - late_min;
let fire_time = pad2(floor(fire_min / 60)) + ":" + pad2(fire_min % 60);
Butler.add_schedule(fire_time, "补触发验证", "once", "");
Butler.check_schedules();
let alarm = Butler.get_active_alarm();
assert(alarm != nil and alarm.title == "补触发验证", "过点 5 分钟的日程应在补触发窗口内响铃");
assert(Butler.get_schedules()[2].last_fired != "", "补触发后应写入 last_fired 防止重复响铃");
Butler.check_schedules();
assert(Butler.get_schedules()[2].enabled == false, "单次日程补触发后应自动关闭");
print("20 分钟补触发窗口与同日幂等正常");

print("--- 6. OTA 鉴权与配置脱敏验证 ---");
Butler.config.admin_token = "secret";
let denied = mock_request("POST /api/ota?crc=1 " + LOCAL_HOST + "payload");
assert(find(denied, "403 Forbidden") >= 0, "无令牌 OTA 请求应返回 403");
let authorized = mock_request("POST /api/ota?crc=1 HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Admin-Token: secret\r\n\r\npayload");
assert(find(authorized, "CRC32 校验失败") >= 0, "带令牌 OTA 应进入 CRC 校验而非鉴权拒绝");
let safe_cfg = JSON.parse(json_body(mock_request("GET /api/config HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")));
assert(safe_cfg.admin_token == "******", "GET /api/config 不得回传管理令牌明文");
print("OTA 令牌鉴权、CRC 前置校验与配置脱敏正常");

print("--- 7. Web 首页与聊天历史入口验证 ---");
let home = mock_request("GET / HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
assert(find(home, "L-Butler 智能家居桌面管家") >= 0, "首页应返回 Web 控制中心");
let cleared = mock_request("POST /api/chat/clear HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
assert(find(cleared, "\"ok\":true") >= 0, "清空对话应复用 LLM 驱动历史");
print("Web 首页与聊天历史清理入口正常");

FS.remove(TEST_SCHED_PATH);
print("=== L-Butler 主程序级回归全部通过 ===");
