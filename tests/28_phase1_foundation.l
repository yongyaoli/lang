// =========================================================================
// 测试 28: Phase 1 真机底层四项地基验证 (时区 / 软重启 / VFS / HTTP 请求头)
// =========================================================================

import "fs";
import "json";

fn assert(cond, msg) {
    if not cond {
        print("[断言失败]", msg);
        exit(1);
    }
}

print("--- 1. 时区设置 (set_timezone) 与时间格式化 ---");
let tz_ok = set_timezone("CST-8");
assert(tz_ok == true, "set_timezone 应返回 true");
let dt = datetime(1700000000);
assert(len(dt) == 19, "datetime 长度应为 19 字符 (YYYY-MM-DD HH:MM:SS)");
print("set_timezone(CST-8) 成功, 格式化时间有效:", len(dt) == 19);

print("--- 2. 系统软重启接口 (ESP32.restart) ---");
let rst = ESP32.restart();
assert(rst == true, "ESP32.restart() 模拟环境应返回 true");

print("--- 3. VFS 持久化存储 (日程 JSON 读写与 stat 兼容检查) ---");
let sched_path = "/flash/test_schedules.json";
if FS.exists(sched_path) {
    FS.remove(sched_path);
}
assert(FS.exists(sched_path) == false, "删除后文件不应存在");

let schedules = [
    {"id": 1, "time": "08:30", "title": "晨间温湿度播报", "repeat": "daily"},
    {"id": 2, "time": "20:00", "title": "提醒喝水与休息", "repeat": "daily"}
];
let written = FS.write(sched_path, JSON.stringify(schedules));
assert(written > 0, "写入日程 JSON 应大于 0 字节");
assert(FS.exists(sched_path) == true, "写入后 FS.exists 应返回 true");

let loaded = JSON.parse(FS.read(sched_path));
assert(len(loaded) == 2, "重新加载日程数量应为 2");
assert(loaded[0].title == "晨间温湿度播报", "日程标题内容应完整还原");
assert(loaded[1].time == "20:00", "日程时间应完整还原");
assert(FS.remove(sched_path) == true, "清理日程文件应返回 true");
assert(FS.exists(sched_path) == false, "清理后文件应不存在");

let fs_info = FS.info();
assert(fs_info.total_bytes > 0 and fs_info.free_bytes > 0, "FS.info 容量信息应有效");
print("VFS 日程持久化读写校验通过");

print("--- 4. HTTP 客户端 Map/String 请求头参数兼容检查 ---");
// 使用不可达本地保留端口快速检验参数类型接受度 (string/map/timeout_ms 均不报类型错)
let r1 = http_get("http://127.0.0.1:1/test", {"Authorization": "Bearer sk-demo", "X-Device": "ESP32-S3"}, 200);
assert(r1.status != nil, "http_get(url, map_headers, timeout) 应正常返回响应字典");
let r2 = http_get("http://127.0.0.1:1/test", "Accept: application/json", 200);
assert(r2.status != nil, "http_get(url, str_headers, timeout) 应正常返回响应字典");
let r3 = http_post("http://127.0.0.1:1/v1/chat", "{\"model\":\"deepseek-chat\"}", {"Authorization": "Bearer sk-demo", "Content-Type": "application/json"}, 200);
assert(r3.status != nil, "http_post(url, json_body, map_headers, timeout) 应正常返回响应字典");
print("HTTP/HTTPS 自定义请求头接口校验通过");

print("=== Phase 1 四项底层地基测试全部通过 ===");
