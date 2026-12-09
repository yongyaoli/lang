// ==============================================================================
// L-Butler: ESP32-S3 智能家居桌面管家 (Phase 2 MVP — 单文件自包含, 支持 Web OTA 一键烧录)
//
// 核心能力:
//   1. 环境感知引擎: 自动识别 I2C AHT20 温湿度传感器 (未接时优雅仿真), 舒适度评级 + 历史曲线
//   2. 持久化日程管家: 基于北京时间 (CST-8 + SNTP) + /flash/schedules.json, 到点蜂鸣器响铃 + 网页弹窗 + Webhook 推送
//   3. AI 智能问答中枢: 兼容 DeepSeek / 通义千问 / 智谱 GLM / Ollama (无 Key 自动离线演示),
//      自动注入实时室温/湿度/日程上下文, 支持“一句话创建日程提醒”
//   4. 手机/电脑 Web 管家控制中心 (8080 端口): 4 大页签 + 在线持久化配置 + 保留无线 OTA 热更新
//
// 使用方式:
//   - PC 模拟预览: l examples/smart_butler.l -> 打开 http://127.0.0.1:8080/
//   - ESP32 烧录:  先在 /flash/wifi_config.json 配置 WiFi (见下方说明), 再执行
//                  l -u COM4 examples/smart_butler.l, 或直接复制到 Web OTA 网页一键更新。
//
// WiFi 配置 (敏感凭据不写入源码, 避免提交到 Git 泄露):
//   将以下内容保存为 ESP32 /flash 分区中的 wifi_config.json, 或 PC 宿主 ./flash/wifi_config.json:
//     {"ssid":"你的2.4G热点名","password":"你的密码"}
//   未配置时可临时设置环境变量 L_WIFI_SSID / L_WIFI_PASS (仅 PC 宿主可用)。
// ==============================================================================

import "fs";
import "json";
import "ota";

print("==========================================================");
print("     🏠 L-Butler ESP32-S3 智能家居桌面管家启动中...");
print("==========================================================");

// ------------------------------------------------------------------------------
// 1. 基础网络配置与时区初始化 (WiFi 凭据从外部文件读取, 源码零敏感信息)
// ------------------------------------------------------------------------------
let WIFI_CFG_PATH = "/flash/wifi_config.json";
let CONFIG_WIFI_SSID = "";
let CONFIG_WIFI_PASS = "";

fn load_wifi_credentials() {
    if (FS.exists(WIFI_CFG_PATH)) {
        try {
            let wc = JSON.parse(FS.read(WIFI_CFG_PATH));
            if (type(wc) == "map") {
                if (wc.ssid != nil) { CONFIG_WIFI_SSID = str(wc.ssid); }
                if (wc.password != nil) { CONFIG_WIFI_PASS = str(wc.password); }
                print("[网络] √ 已从 /flash/wifi_config.json 加载 WiFi 凭据");
                return;
            }
        } catch (e) {
            print("[网络] × 读取 WiFi 配置失败:", e);
        }
    }
    // PC 宿主开发便利: 尝试读取环境变量 (真机无 sys_getenv 时忽略)
    try {
        let ev_ssid = sys_getenv("L_WIFI_SSID");
        let ev_pass = sys_getenv("L_WIFI_PASS");
        if (ev_ssid != nil and len(ev_ssid) > 0) {
            CONFIG_WIFI_SSID = ev_ssid;
            CONFIG_WIFI_PASS = ev_pass != nil ? ev_pass : "";
            print("[网络] √ 已从环境变量 L_WIFI_SSID/L_WIFI_PASS 加载 WiFi 凭据");
        }
    } catch (e) {}
    if (len(CONFIG_WIFI_SSID) == 0) {
        print("[网络] ℹ 未找到 WiFi 凭据, 将以离线模式运行。");
        print("[网络]   请创建 /flash/wifi_config.json: {\"ssid\":\"...\",\"password\":\"...\"}");
    }
}

load_wifi_credentials();
let SERVER_PORT = 8080;

set_timezone("CST-8");

if (!wifi_is_connected() and len(CONFIG_WIFI_SSID) > 0) {
    print("[网络] 正在连接 WiFi:", CONFIG_WIFI_SSID, "...");
    try {
        wifi_connect(CONFIG_WIFI_SSID, CONFIG_WIFI_PASS, 15000);
        print("[网络] √ WiFi 连接成功, IP:", wifi_ip());
    } catch (e) {
        print("[网络] × WiFi 连接失败:", e);
    }
}

if (wifi_is_connected()) {
    try {
        sntp_sync("ntp.aliyun.com", 5000);
        print("[时间] √ 北京时间同步完成:", datetime());
    } catch (e) {
        print("[时间] 提示: SNTP 同步跳过或超时, 使用当前系统时间:", datetime());
    }
}

// ------------------------------------------------------------------------------
// 2. 持久化配置管理 (/flash/butler_config.json)
// ------------------------------------------------------------------------------
let CFG_PATH = "/flash/butler_config.json";
let SCHED_PATH = "/flash/schedules.json";
let ENV_LOG_PATH = "/flash/env_log.csv";

let config = {
    "device_name": "L-Butler 智能管家",
    "api_url": "https://api.deepseek.com/chat/completions",
    "api_key": "",
    "model": "deepseek-chat",
    "temp_high": 30.0,
    "humi_high": 75.0,
    "humi_low": 30.0,
    "webhook_url": "",
    "buzzer_pin": 15,
    "buzzer_muted": false,
    // 管理接口令牌: 非空时 /api/ota、/api/config(POST)、/api/restart、/api/beep 需在
    // 请求头 X-Admin-Token 中携带此值。留空则仅允许本机(127.0.0.1)访问这些接口。
    "admin_token": ""
};

fn load_config() {
    if FS.exists(CFG_PATH) {
        try {
            let loaded = JSON.parse(FS.read(CFG_PATH));
            if type(loaded) == "map" {
                let ks = keys(loaded);
                for let i = 0; i < len(ks); i = i + 1 {
                    let k = ks[i];
                    if loaded[k] != nil { config[k] = loaded[k]; }
                }
            }
            print("[配置] √ 已从 /flash 加载持久化管家配置");
        } catch (e) {
            print("[配置] 读取配置文件异常, 使用默认配置:", e);
        }
    }
}

fn save_config() {
    try {
        FS.write(CFG_PATH, JSON.stringify(config));
        return true;
    } catch (e) {
        print("[配置] 保存失败:", e);
        return false;
    }
}

load_config();

// ------------------------------------------------------------------------------
// 3. 无源蜂鸣器提示音模块 (PWM)
// ------------------------------------------------------------------------------
let buzzer_pwm = nil;
let is_hw = ESP32.info().is_hardware;

try {
    buzzer_pwm = PWM(config.buzzer_pin, 2000, 0);
} catch (e) {
    buzzer_pwm = nil;
}

fn buzzer_tone(freq, dur_ms) {
    if config.buzzer_muted { return nil; }
    if buzzer_pwm != nil and freq > 0 {
        try {
            buzzer_pwm.freq(freq);
            buzzer_pwm.duty_percent(50);
        } catch (e) {}
    }
    ESP32.delay_ms(is_hw ? dur_ms : 5);
    if buzzer_pwm != nil {
        try { buzzer_pwm.duty(0); } catch (e) {}
    }
}

fn play_alarm_melody() {
    if config.buzzer_muted { return nil; }
    let notes = [[523, 110], [659, 110], [784, 110], [1047, 220], [784, 110], [1047, 240]];
    for let i = 0; i < len(notes); i = i + 1 {
        buzzer_tone(notes[i][0], notes[i][1]);
        if is_hw { ESP32.delay_ms(20); }
    }
}

fn play_short_beep() {
    buzzer_tone(1047, 80);
}

// ------------------------------------------------------------------------------
// 4. 环境温湿度传感器模块 (自动探测 AHT20 0x38, 缺省平滑仿真)
// ------------------------------------------------------------------------------
let i2c_bus = nil;
let has_aht20 = false;
let env_state = {
    "temp_c": 24.6,
    "humidity": 55.2,
    "comfort": "舒适宜人",
    "alert": "",
    "source": "仿真演示 (未接 AHT20)",
    "updated_at": datetime()
};
let env_history = []; // 保留最近 20 条记录供折线图展示
let sim_tick = 0;

try {
    let def_i2c = ESP32.pins().default_i2c;
    i2c_bus = I2C(0, def_i2c.sda, def_i2c.scl, 100000);
    if is_hw {
        let addrs = i2c_bus.scan();
        for let i = 0; i < len(addrs); i = i + 1 {
            if addrs[i] == 0x38 {
                has_aht20 = true;
                try { i2c_bus.write(0x38, [0xBE, 0x08, 0x00]); } catch (e) {}
                ESP32.delay_ms(20);
                print("[传感器] √ 检测到物理 AHT20 温湿度传感器 (I2C 0x38)");
            }
        }
    }
} catch (e) {
    i2c_bus = nil;
}

fn evaluate_comfort(t, h) {
    if t > config.temp_high { return "室内偏热 · 建议通风或开空调"; }
    if t < 16.0 { return "室内偏冷 · 注意添衣保暖"; }
    if h > config.humi_high { return "湿度偏高 · 注意除湿防潮"; }
    if h < config.humi_low { return "空气偏干 · 建议开启加湿器"; }
    return "舒适宜人";
}

fn pad2(n) {
    let v = floor(n);
    return (v < 10 ? "0" : "") + str(v);
}

fn sample_environment() {
    let t = env_state.temp_c;
    let h = env_state.humidity;

    if has_aht20 and i2c_bus != nil {
        try {
            i2c_bus.write(0x38, [0xAC, 0x33, 0x00]);
            ESP32.delay_ms(80);
            let data = i2c_bus.read(0x38, 6);
            if len(data) >= 6 and (data[0] & 0x80) == 0 {
                let h_raw = (data[1] << 12) | (data[2] << 4) | (data[3] >> 4);
                let t_raw = ((data[3] & 0x0F) << 16) | (data[4] << 8) | data[5];
                h = round(((h_raw * 100.0) / 1048576.0) * 10.0) / 10.0;
                t = round((((t_raw * 200.0) / 1048576.0) - 50.0) * 10.0) / 10.0;
                env_state.source = "AHT20 实测 (0x38)";
            }
        } catch (e) {}
    } else {
        // 离线或未接物理传感器时生成温和的室内仿真波动曲线
        sim_tick = sim_tick + 1;
        let wave = ((sim_tick % 10) - 5) * 0.1;
        t = round((24.6 + wave) * 10.0) / 10.0;
        h = round((55.0 - wave * 2.0) * 10.0) / 10.0;
        env_state.source = is_hw ? "未检测到 AHT20 (仿真演示)" : "PC 仿真模式";
    }

    env_state.temp_c = t;
    env_state.humidity = h;
    env_state.comfort = evaluate_comfort(t, h);
    env_state.updated_at = datetime();

    let alert_msg = "";
    if t > config.temp_high {
        alert_msg = "高温告警: 当前 " + str(t) + "℃ 超过阈值 " + str(config.temp_high) + "℃";
    } else if h > config.humi_high {
        alert_msg = "高湿告警: 当前 " + str(h) + "% 超过阈值 " + str(config.humi_high) + "%";
    }
    env_state.alert = alert_msg;

    let lt = localtime();
    let label = pad2(lt.hour) + ":" + pad2(lt.minute);
    env_history.push({"t": label, "temp": t, "humi": h});
    if len(env_history) > 20 {
        let trimmed = [];
        for let i = 1; i < len(env_history); i = i + 1 { trimmed.push(env_history[i]); }
        env_history = trimmed;
    }

    // 记录持久化日志 (限制体积防写满 Flash)
    try {
        if !FS.exists(ENV_LOG_PATH) {
            FS.write(ENV_LOG_PATH, "datetime,temp_c,humidity\n");
        } else {
            let fsz = FS.size(ENV_LOG_PATH);
            if fsz != nil and fsz > 32768 {
                FS.write(ENV_LOG_PATH, "datetime,temp_c,humidity\n");
            }
        }
        FS.append(ENV_LOG_PATH, env_state.updated_at + "," + str(t) + "," + str(h) + "\n");
    } catch (e) {}
}

sample_environment();

// ------------------------------------------------------------------------------
// 5. 持久化日程提醒引擎 (/flash/schedules.json)
// ------------------------------------------------------------------------------
let schedules = [];
let next_sched_id = 1;
let active_alarm = nil; // 当前响铃中的提醒弹窗对象

fn normalize_hhmm(time_str) {
    if time_str == nil { return nil; }
    let s = trim(replace(str(time_str), "：", ":"));
    let parts = split(s, ":");
    if len(parts) != 2 { return nil; }
    let h = num(trim(parts[0]));
    let m = num(trim(parts[1]));
    if h == nil or m == nil { return nil; }
    let hi = floor(h);
    let mi = floor(m);
    if hi < 0 or hi > 23 or mi < 0 or mi > 59 { return nil; }
    return pad2(hi) + ":" + pad2(mi);
}

fn days_in_month(year, month) {
    if month == 2 {
        let is_leap = ((year % 4 == 0) and (year % 100 != 0)) or (year % 400 == 0);
        return is_leap ? 29 : 28;
    }
    if month == 4 or month == 6 or month == 9 or month == 11 { return 30; }
    return 31;
}

fn validate_monthly_rule(raw) {
    let dr = upper(trim(str(raw)));
    if dr == "L" { return "L"; }
    if len(dr) == 2 and substr(dr, 0, 1) == "L" {
        let w = num(substr(dr, 1, 1));
        if w != nil and floor(w) >= 1 and floor(w) <= 7 { return "L" + str(floor(w)); }
        return nil;
    }
    if len(dr) == 3 and substr(dr, 1, 1) == "W" {
        let nth = num(substr(dr, 0, 1));
        let w = num(substr(dr, 2, 1));
        if nth != nil and w != nil and floor(nth) >= 1 and floor(nth) <= 5 and floor(w) >= 1 and floor(w) <= 7 {
            return str(floor(nth)) + "W" + str(floor(w));
        }
        return nil;
    }
    let d_num = num(dr);
    if d_num != nil and floor(d_num) >= 1 and floor(d_num) <= 31 { return str(floor(d_num)); }
    return nil;
}

fn format_repeat_label(rep, day_rule) {
    let wn = {"1": "周一", "2": "周二", "3": "周三", "4": "周四", "5": "周五", "6": "周六", "7": "周日"};
    let dr = day_rule != nil ? upper(trim(str(day_rule))) : "";
    if rep == "daily" { return "每天"; }
    if rep == "workday" { return "每个工作日"; }
    if rep == "weekend" { return "每周末"; }
    if rep == "weekly" { return wn[dr] != nil ? ("每" + wn[dr]) : "每周"; }
    if rep == "monthly" {
        if dr == "L" { return "每月最后一天"; }
        if len(dr) == 2 and substr(dr, 0, 1) == "L" {
            let w = wn[substr(dr, 1, 1)];
            return w != nil ? ("每月最后一个" + w) : "每月最后一周";
        }
        if len(dr) == 3 and substr(dr, 1, 1) == "W" {
            let w = wn[substr(dr, 2, 1)];
            return w != nil ? ("每月第" + substr(dr, 0, 1) + "个" + w) : "每月";
        }
        return len(dr) > 0 ? ("每月" + dr + "号") : "每月";
    }
    return len(dr) > 0 ? (dr + " 单次") : "单次";
}

fn matches_day_rule(it, lt, cur_date) {
    let rep = it.repeat;
    let dr = it.day_rule != nil ? upper(trim(str(it.day_rule))) : "";
    let cur_wd = lt.weekday == 0 ? 7 : lt.weekday;
    if rep == "daily" { return true; }
    if rep == "workday" { return cur_wd >= 1 and cur_wd <= 5; }
    if rep == "weekend" { return cur_wd == 6 or cur_wd == 7; }
    if rep == "weekly" {
        if len(dr) == 0 { return true; }
        let tw = num(dr);
        return tw != nil and floor(tw) == cur_wd;
    }
    if rep == "monthly" {
        if len(dr) == 0 { return true; }
        let dim = days_in_month(lt.year, lt.month);
        if dr == "L" { return lt.day == dim; }
        if len(dr) == 2 and substr(dr, 0, 1) == "L" {
            let tw = num(substr(dr, 1, 1));
            return tw != nil and cur_wd == floor(tw) and (lt.day + 7 > dim);
        }
        if len(dr) == 3 and substr(dr, 1, 1) == "W" {
            let nth = num(substr(dr, 0, 1));
            let tw = num(substr(dr, 2, 1));
            let cur_nth = floor((lt.day - 1) / 7) + 1;
            return nth != nil and tw != nil and cur_wd == floor(tw) and cur_nth == floor(nth);
        }
        let td = num(dr);
        return td != nil and floor(td) == lt.day;
    }
    if len(dr) > 0 { return dr == cur_date; }
    return true;
}

fn load_schedules() {
    if FS.exists(SCHED_PATH) {
        try {
            let parsed = JSON.parse(FS.read(SCHED_PATH));
            if type(parsed) == "array" {
                schedules = parsed;
                let mx = 0;
                for let i = 0; i < len(schedules); i = i + 1 {
                    if schedules[i].day_rule == nil { schedules[i].day_rule = ""; }
                    if schedules[i].id != nil and schedules[i].id > mx { mx = schedules[i].id; }
                }
                next_sched_id = mx + 1;
            }
        } catch (e) { schedules = []; }
    }
    // 首次启动内置 1 条示例日程
    if len(schedules) == 0 {
        schedules.push({
            "id": next_sched_id, "time": "08:30", "title": "晨间温湿度播报与日程检查",
            "repeat": "daily", "day_rule": "", "enabled": true, "last_fired": ""
        });
        next_sched_id = next_sched_id + 1;
        try { FS.write(SCHED_PATH, JSON.stringify(schedules)); } catch (e) {}
    }
}

fn save_schedules() {
    try { FS.write(SCHED_PATH, JSON.stringify(schedules)); } catch (e) {}
}

fn add_schedule(time_str, title, repeat, day_rule) {
    let nt = normalize_hhmm(time_str);
    if nt == nil { throw "时间格式无效, 需为 24 小时制 HH:MM (如 09:00 或 20:30)"; }
    let ct = trim(str(title));
    if len(ct) == 0 { throw "日程内容不能为空"; }
    if repeat != "daily" and repeat != "weekly" and repeat != "monthly" and repeat != "workday" and repeat != "weekend" {
        repeat = "once";
    }
    let dr = day_rule != nil ? trim(str(day_rule)) : "";
    if repeat == "monthly" {
        let vm = validate_monthly_rule(dr);
        if vm == nil { throw "每月规则无效 (支持 1~31 / L / L1~L7 / 1W1~5W7，如 L4=每月最后一个周四)"; }
        dr = vm;
    } else if repeat == "weekly" {
        let w_num = num(dr);
        if w_num == nil or floor(w_num) < 1 or floor(w_num) > 7 { throw "每周重复星期须在 1~7 之间"; }
        dr = str(floor(w_num));
    } else if repeat == "workday" or repeat == "weekend" or repeat == "daily" {
        dr = "";
    }
    let it = {
        "id": next_sched_id, "time": nt, "title": ct,
        "repeat": repeat, "day_rule": dr, "enabled": true, "last_fired": ""
    };
    next_sched_id = next_sched_id + 1;
    schedules.push(it);
    save_schedules();
    return it;
}

fn remove_schedule(tid) {
    let arr = [];
    let ok = false;
    for let i = 0; i < len(schedules); i = i + 1 {
        if schedules[i].id == tid { ok = true; } else { arr.push(schedules[i]); }
    }
    if ok { schedules = arr; save_schedules(); }
    return ok;
}

fn toggle_schedule(tid) {
    for let i = 0; i < len(schedules); i = i + 1 {
        if schedules[i].id == tid {
            schedules[i].enabled = !schedules[i].enabled;
            save_schedules();
            return schedules[i];
        }
    }
    return nil;
}

fn schedules_summary() {
    if len(schedules) == 0 { return "当前无待办日程"; }
    let lines = [];
    for let i = 0; i < len(schedules); i = i + 1 {
        let it = schedules[i];
        lines.push("- " + format_repeat_label(it.repeat, it.day_rule) + " " + it.time + " [" + (it.enabled ? "开启" : "暂停") + "] " + it.title);
    }
    return join(lines, "\n");
}

fn send_webhook_notify(title, text) {
    if config.webhook_url == nil or len(trim(config.webhook_url)) == 0 { return nil; }
    try {
        // 兼容飞书/钉钉/通用 JSON Webhook 格式
        let body = JSON.stringify({
            "msg_type": "text",
            "msgtype": "text",
            "content": {"text": "【" + title + "】" + text},
            "text": {"content": "【" + title + "】" + text}
        });
        http_post(trim(config.webhook_url), body, {"Content-Type": "application/json"}, 8000);
    } catch (e) {}
}

// 将 "HH:MM" 解析为当天分钟数; 非法格式返回 nil
fn hhmm_to_min(s) {
    let t = trim(str(s));
    if len(t) < 5 { return nil; }
    let h = num(substr(t, 0, 2));
    let m = num(substr(t, 3, 2));
    if h == nil or m == nil { return nil; }
    h = floor(h); m = floor(m);
    if h < 0 or h > 23 or m < 0 or m > 59 { return nil; }
    return h * 60 + m;
}

// 补触发窗口 (分钟): 主循环被 http_post 等同步请求阻塞时可能跨过整分钟,
// 只要在窗口内且当天该日程未触发过, 就补响一次, 避免永久漏报。
let ALARM_CATCHUP_MIN = 20;

fn check_schedules() {
    let lt = localtime();
    let cur_date = str(lt.year) + "-" + pad2(lt.month) + "-" + pad2(lt.day);
    let cur_min = floor(lt.hour) * 60 + floor(lt.minute);
    let fkey = cur_date + " " + pad2(lt.hour) + ":" + pad2(lt.minute);
    let changed = false;
    let fired_now = [];

    for let i = 0; i < len(schedules); i = i + 1 {
        let it = schedules[i];
        let sched_min = hhmm_to_min(it.time);
        if sched_min == nil { continue; }
        let late = cur_min - sched_min;
        // 触发条件: 已到点或刚过点(补触发窗口内), 且当天未触发过, 且符合周期规则。
        // last_fired 用「日期 + 计划时刻」作 key, 确保同一日程同一天只响一次。
        let fire_key = cur_date + " " + str(it.time);
        if it.enabled and late >= 0 and late <= ALARM_CATCHUP_MIN and it.last_fired != fire_key and matches_day_rule(it, lt, cur_date) {
            it.last_fired = fire_key;
            if it.repeat == "once" { it.enabled = false; }
            changed = true;
            let alarm = {"id": it.id, "time": it.time, "title": it.title, "fired_at": datetime()};
            fired_now.push(alarm);
            if active_alarm == nil { active_alarm = alarm; }
            print("🔔 [日程提醒触发]", format_repeat_label(it.repeat, it.day_rule), it.time, "-", it.title, (late > 0 ? "(补触发, 延迟 " + str(late) + " 分钟)" : ""));
            play_alarm_melody();
            send_webhook_notify("L-Butler 日程提醒", format_repeat_label(it.repeat, it.day_rule) + " " + it.time + " " + it.title);
        }
    }
    // 同分钟多条命中: 不再互相覆盖, 首条为主并在 more 中记录同时触发数量
    if len(fired_now) > 0 {
        if active_alarm == nil { active_alarm = fired_now[0]; }
        active_alarm.more = len(fired_now);
    }
    if changed { save_schedules(); }
}

load_schedules();

// ------------------------------------------------------------------------------
// 6. AI 智能问答中枢 (支持在线大模型 + 离线兜底 + 中文自然语言创建日程)
// ------------------------------------------------------------------------------
let chat_history = [];

fn is_digit_ch(ch) {
    return ch != nil and len(ch) == 1 and ch >= "0" and ch <= "9";
}

fn read_leading_int(s) {
    let n = 0;
    let i = 0;
    while i < len(s) {
        let ch = substr(s, i, 1);
        if not is_digit_ch(ch) { break; }
        n = n * 10 + floor(num(ch));
        i = i + 1;
    }
    if i == 0 { return nil; }
    return {"val": n, "len": i};
}

fn read_trailing_int(s) {
    let end = len(s);
    let i = end;
    while i > 0 {
        let ch = substr(s, i - 1, 1);
        if not is_digit_ch(ch) { break; }
        i = i - 1;
    }
    if i == end { return nil; }
    let v = num(substr(s, i, end - i));
    if v == nil { return nil; }
    return {"val": floor(v), "start": i};
}

// 提取中文自然时间 ("20:30"、"晚上8点半"、"上午9点"、"下午3点15分")
fn extract_cn_time(text) {
    let t = replace(text, "：", ":");
    let colon = find(t, ":");
    if colon >= 1 and colon + 2 < len(t) {
        let ln = read_trailing_int(substr(t, 0, colon));
        let rn = read_leading_int(substr(t, colon + 1));
        if ln != nil and rn != nil {
            let h = ln.val;
            let m = rn.val;
            if (contains(t, "下午") or contains(t, "晚上") or contains(t, "傍晚")) and h >= 1 and h <= 11 { h = h + 12; }
            if h >= 0 and h <= 23 and m >= 0 and m <= 59 {
                return {"time": pad2(h) + ":" + pad2(m), "span": substr(t, ln.start, (colon - ln.start) + 1 + rn.len)};
            }
        }
    }
    let dian = find(t, "点");
    if dian >= 1 {
        let ln = read_trailing_int(substr(t, 0, dian));
        if ln != nil {
            let h = ln.val;
            let m = 0;
            let after = substr(t, dian + len("点"));
            let ex = len("点");
            if len(after) >= len("半") and substr(after, 0, len("半")) == "半" {
                m = 30; ex = ex + len("半");
            } else {
                let mn = read_leading_int(after);
                if mn != nil and mn.val >= 0 and mn.val <= 59 {
                    m = mn.val; ex = ex + mn.len;
                    let am = substr(after, mn.len);
                    if len(am) >= len("分") and substr(am, 0, len("分")) == "分" { ex = ex + len("分"); }
                }
            }
            if (contains(t, "下午") or contains(t, "晚上") or contains(t, "傍晚")) and h >= 1 and h <= 11 { h = h + 12; }
            if h >= 0 and h <= 23 {
                return {"time": pad2(h) + ":" + pad2(m), "span": substr(t, ln.start, (dian - ln.start) + ex)};
            }
        }
    }
    return nil;
}

// 解析中文自然语言待办/日程意图 (支持 每月最后一个周四 / 每月最后一天 / 每月第N个周几 / 工作日 / 周末 / 每月N号 / 每周几 / 每天 / 明天)
fn parse_cn_schedule(question) {
    let work = trim(replace(str(question), "：", ":"));
    let repeat = "once";
    let day_rule = "";
    let matched = false;
    let wm = [["一","1"],["二","2"],["三","3"],["四","4"],["五","5"],["六","6"],["日","7"],["天","7"]];
    let mps = ["每个月", "每月"];
    let wps = ["星期", "礼拜", "周"];

    // 1. 每月最后一个周X / 每个月最后一个星期X -> monthly + L1..L7
    for let mi = 0; mi < len(mps) and not matched; mi = mi + 1 {
        let mp = mps[mi];
        if contains(work, mp) {
            let lks = ["最后一个", "最后的", "最后", "月末", "月底"];
            for let li = 0; li < len(lks) and not matched; li = li + 1 {
                for let wi = 0; wi < len(wps) and not matched; wi = wi + 1 {
                    for let di = 0; di < len(wm); di = di + 1 {
                        let pat = mp + lks[li] + wps[wi] + wm[di][0];
                        if contains(work, pat) {
                            repeat = "monthly"; day_rule = "L" + wm[di][1]; matched = true;
                            work = replace(work, pat, " "); break;
                        }
                    }
                }
            }
        }
    }
    // 2. 每月最后一天 / 每月底 -> monthly + L
    if not matched {
        let ep = ["每个月最后一天", "每月最后一天", "每个月底", "每月底", "每个月末", "每月末"];
        for let i = 0; i < len(ep); i = i + 1 {
            if contains(work, ep[i]) {
                repeat = "monthly"; day_rule = "L"; matched = true;
                work = replace(work, ep[i], " "); break;
            }
        }
    }
    // 3. 每月第N个周X -> monthly + NWX (如 1W1, 3W5)
    if not matched {
        let nm = [["一","1"],["二","2"],["三","3"],["四","4"],["五","5"],["1","1"],["2","2"],["3","3"],["4","4"],["5","5"]];
        for let mi = 0; mi < len(mps) and not matched; mi = mi + 1 {
            let mp = mps[mi];
            if contains(work, mp + "第") {
                for let ni = 0; ni < len(nm) and not matched; ni = ni + 1 {
                    for let wi = 0; wi < len(wps) and not matched; wi = wi + 1 {
                        for let di = 0; di < len(wm); di = di + 1 {
                            let p1 = mp + "第" + nm[ni][0] + "个" + wps[wi] + wm[di][0];
                            let p2 = mp + "第" + nm[ni][0] + wps[wi] + wm[di][0];
                            if contains(work, p1) {
                                repeat = "monthly"; day_rule = nm[ni][1] + "W" + wm[di][1]; matched = true;
                                work = replace(work, p1, " "); break;
                            } else if contains(work, p2) {
                                repeat = "monthly"; day_rule = nm[ni][1] + "W" + wm[di][1]; matched = true;
                                work = replace(work, p2, " "); break;
                            }
                        }
                    }
                }
            }
        }
    }
    // 4. 每月 N 号/日
    if not matched {
        let mk = contains(work, "每个月") ? "每个月" : (contains(work, "每月") ? "每月" : "");
        if len(mk) > 0 {
            let idx = find(work, mk);
            let di = read_leading_int(trim(substr(work, idx + len(mk))));
            if di != nil and di.val >= 1 and di.val <= 31 {
                repeat = "monthly"; day_rule = str(di.val); matched = true;
                let ns = str(di.val);
                work = replace(work, mk + ns + "号", " ");
                work = replace(work, mk + ns + "日", " ");
                work = replace(work, mk + " " + ns + "号", " ");
                work = replace(work, mk + " " + ns + "日", " ");
                work = replace(work, mk + ns, " ");
            }
        }
    }
    // 5. 每个工作日 / 每周末
    if not matched and (contains(work, "每个工作日") or contains(work, "工作日")) {
        repeat = "workday"; matched = true;
        work = replace(replace(work, "每个工作日", " "), "工作日", " ");
    }
    if not matched and (contains(work, "每个周末") or contains(work, "每周末")) {
        repeat = "weekend"; matched = true;
        work = replace(replace(work, "每个周末", " "), "每周末", " ");
    }
    // 6. 每周一..日
    if not matched {
        let wk = contains(work, "每星期") ? "每星期" : (contains(work, "每礼拜") ? "每礼拜" : (contains(work, "每周") ? "每周" : ""));
        if len(wk) > 0 {
            for let i = 0; i < len(wm); i = i + 1 {
                let pat = wk + wm[i][0];
                if contains(work, pat) {
                    repeat = "weekly"; day_rule = wm[i][1]; matched = true;
                    work = replace(work, pat, " "); break;
                }
            }
        }
    }
    // 7. 每天 / 每日
    if not matched and (contains(work, "每天") or contains(work, "每日")) {
        repeat = "daily"; matched = true;
        work = replace(replace(work, "每天", " "), "每日", " ");
    }
    // 8. 明天
    if not matched and contains(work, "明天") {
        let tmr = localtime(time() + 86400);
        repeat = "once";
        day_rule = str(tmr.year) + "-" + pad2(tmr.month) + "-" + pad2(tmr.day);
        matched = true;
        work = replace(work, "明天", " ");
    }

    // 9. 提取时刻 (若已识别日期/周期但未写几点, 默认 09:00)
    let ti = extract_cn_time(work);
    let t_str = nil;
    if ti != nil {
        t_str = ti.time;
        work = replace(work, ti.span, " ");
    } else if matched {
        t_str = "09:00";
    }
    if t_str == nil { return nil; }

    let stops = [
        "请帮我", "帮我", "提醒我", "记一下", "记录一下", "添加日程", "新建日程", "创建日程",
        "添加待办", "新建待办", "创建待办", "定个闹钟", "设个闹钟", "设置提醒", "提醒",
        "早上", "上午", "中午", "下午", "傍晚", "晚上", "凌晨", "在", "去", "，", ","
    ];
    for let i = 0; i < len(stops); i = i + 1 { work = replace(work, stops[i], " "); }
    let title = trim(work);
    if len(title) == 0 { title = "管家待办提醒"; }
    return {"time": t_str, "title": title, "repeat": repeat, "day_rule": day_rule};
}

fn parse_and_exec_actions(reply_text) {
    let created = [];
    let cursor = 0;
    let total = len(reply_text);
    while cursor < total {
        let rest = substr(reply_text, cursor);
        let s_idx = find(rest, "[ACTION:");
        if s_idx < 0 { break; }
        let after = substr(rest, s_idx + 8);
        let e_idx = find(after, "]");
        if e_idx < 0 { break; }
        let parts = split(substr(after, 0, e_idx), "|");
        if len(parts) >= 3 and trim(parts[0]) == "ADD_SCHEDULE" {
            try {
                let rep = len(parts) >= 4 ? trim(parts[3]) : "once";
                let dr = len(parts) >= 5 ? trim(parts[4]) : "";
                let item = add_schedule(trim(parts[1]), trim(parts[2]), rep, dr);
                created.push(item);
            } catch (e) {}
        }
        cursor = cursor + s_idx + 8 + e_idx + 1;
    }
    return created;
}

fn build_live_context() {
    return "当前北京时间: " + datetime() + "\n" +
           "室内温度: " + str(env_state.temp_c) + "℃, 相对湿度: " + str(env_state.humidity) + "% (" + env_state.comfort + ", 数据来源: " + env_state.source + ")\n" +
           "用户日程表:\n" + schedules_summary();
}

fn ask_butler_ai(question) {
    let q = trim(str(question));
    if len(q) == 0 { return {"ok": false, "error": "请输入您的问题"}; }

    let ctx = build_live_context();
    let key_str = config.api_key != nil ? trim(str(config.api_key)) : "";
    let is_ollama = contains(config.api_url, "11434");

    // 无 API Key 时自动启用离线智能管家演示引擎
    if len(key_str) == 0 and not is_ollama {
        let created = [];
        let reply = "";
        if contains(q, "提醒") or contains(q, "日程") or contains(q, "闹钟") or contains(q, "待办") or contains(q, "每月") or contains(q, "每个月") or contains(q, "每周") or contains(q, "工作日") or contains(q, "每周末") {
            let intent = parse_cn_schedule(q);
            if intent != nil {
                try {
                    let it = add_schedule(intent.time, intent.title, intent.repeat, intent.day_rule);
                    created.push(it);
                    play_short_beep();
                    reply = "好的！已为您创建待办提醒：" + format_repeat_label(it.repeat, it.day_rule) + " " + it.time + "「" + it.title + "」，到点我会响铃并弹窗提醒您。";
                } catch (e) {
                    reply = "创建日程失败: " + str(e);
                }
            } else {
                reply = "【当前日程清单】\n" + schedules_summary() + "\n\n您也可以直接说「提醒我每月28号 计算个人账目」或「提醒我 20:00 吃药」让我自动记录！";
            }
        } else if contains(q, "温") or contains(q, "湿") or contains(q, "舒服") or contains(q, "环境") {
            reply = "当前室内温度 " + str(env_state.temp_c) + "℃，相对湿度 " + str(env_state.humidity) + "%，体感评估：【" + env_state.comfort + "】。\n（在「设置与 OTA」填入 DeepSeek / 通义千问等 API Key 可解锁全能力 AI 大模型）";
        } else if contains(q, "几点") or contains(q, "时间") {
            reply = "现在是北京时间 " + datetime() + "。室内温度 " + str(env_state.temp_c) + "℃，一切运行平稳。";
        } else {
            reply = "您好！我是 L-Butler 智能管家（离线演示模式）。\n当前室内 " + str(env_state.temp_c) + "℃ / " + str(env_state.humidity) + "% (" + env_state.comfort + ")。\n您可以问我“家里舒服吗”、“查看日程”，或直接说“提醒我每月28号 计算个人账目”。在「设置与 OTA」配置 API Key 即可开启在线 AI 大模型深度问答！";
        }
        return {"ok": true, "mode": "offline", "reply": reply, "created": created};
    }

    // 在线大模型 OpenAI 兼容调用
    let sys_prompt = "你是驻留在用户家中的 ESP32-S3 智能家居桌面管家 L-Butler，回答简洁温暖、控制在 180 字以内。" +
                     "当用户要求添加提醒/待办/闹钟/日程时，先友好确认，并在回复末尾附加动作标签：" +
                     "[ACTION:ADD_SCHEDULE|HH:MM|提醒事项|repeat|day_rule]。" +
                     "规则：HH:MM 为 24 小时制(未提几点默认 09:00)；repeat 为 once/daily/workday/weekend/weekly/monthly；" +
                     "monthly 的 day_rule 支持：几号(如 28)、月末最后一天(L)、每月最后一个周几(L1~L7，如 L4=每月最后一个周四)、每月第N个周几(1W1~5W7，如 1W1=每月第一个周一)；" +
                     "weekly 填 1~7(1=周一,7=周日)；once 可填 YYYY-MM-DD 或留空；daily/workday/weekend 留空。\n\n【设备实时状态】\n" + ctx;

    let msgs = [{"role": "system", "content": sys_prompt}];
    for let i = 0; i < len(chat_history); i = i + 1 { msgs.push(chat_history[i]); }
    msgs.push({"role": "user", "content": q});

    let req_json = JSON.stringify({
        "model": config.model,
        "messages": msgs,
        "temperature": 0.7,
        "max_tokens": 360
    });

    let hdrs = {"Content-Type": "application/json"};
    if len(key_str) > 0 { hdrs["Authorization"] = "Bearer " + key_str; }

    // 缩短同步阻塞: 单线程 Web 服务, 超时过久会拖垮主循环响应与日程检查, 12s 足够大多数大模型
    let resp = http_post(config.api_url, req_json, hdrs, 12000);
    if not resp.ok {
        let emsg = resp.error != nil ? str(resp.error) : ("HTTP " + str(resp.status));
        return {"ok": false, "mode": "online", "error": "大模型请求失败: " + emsg};
    }

    let parsed = nil;
    try { parsed = JSON.parse(resp.body); } catch (e) {
        return {"ok": false, "mode": "online", "error": "大模型响应 JSON 解析失败"};
    }
    if parsed == nil or parsed.choices == nil or len(parsed.choices) == 0 {
        return {"ok": false, "mode": "online", "error": "大模型未返回有效回复"};
    }

    let raw_reply = str(parsed.choices[0].message.content);
    let created = parse_and_exec_actions(raw_reply);
    // 若大模型漏附 [ACTION:...] 标签, 但用户确实在创建提醒, 使用本地自然语言解析器自动兜底落地!
    if len(created) == 0 and (contains(q, "提醒") or contains(q, "待办") or contains(q, "闹钟")) {
        let fb = parse_cn_schedule(q);
        if fb != nil {
            try { created.push(add_schedule(fb.time, fb.title, fb.repeat, fb.day_rule)); } catch (e) {}
        }
    }
    if len(created) > 0 { play_short_beep(); }

    let clean_reply = raw_reply;
    let tag_pos = find(clean_reply, "[ACTION:");
    if tag_pos >= 0 { clean_reply = trim(substr(clean_reply, 0, tag_pos)); }

    // 保留最近 4 轮对话历史 (节省 ESP32 SRAM)
    chat_history.push({"role": "user", "content": q});
    chat_history.push({"role": "assistant", "content": clean_reply});
    while len(chat_history) > 8 {
        let n_hist = [];
        for let k = 2; k < len(chat_history); k = k + 1 { n_hist.push(chat_history[k]); }
        chat_history = n_hist;
    }

    return {"ok": true, "mode": "online", "reply": clean_reply, "created": created};
}

// ------------------------------------------------------------------------------
// 7. 现代化暗夜玻璃态 Web 管家控制中心 HTML (零外链依赖, 手机/电脑自适应)
// ------------------------------------------------------------------------------
let BUTLER_HTML = "<!DOCTYPE html><html lang='zh-CN'><head><meta charset='utf-8'>" +
"<meta name='viewport' content='width=device-width,initial-scale=1'>" +
"<title>L-Butler 智能家居桌面管家</title><style>" +
":root{--bg:#080d1a;--card:#11192c;--bdr:#1f2d47;--acc:#38bdf8;--acc2:#818cf8;--ok:#10b981;--warn:#f59e0b;--err:#ef4444;--txt:#f1f5f9;--dim:#94a3b8}" +
"*{box-sizing:border-box;margin:0;padding:0}body{font-family:-apple-system,BlinkMacSystemFont,'Segoe UI','PingFang SC',sans-serif;background:var(--bg);color:var(--txt);padding:14px 18px 40px;max-width:1080px;margin:0 auto}" +
"header{display:flex;justify-content:space-between;align-items:center;padding-bottom:12px;border-bottom:1px solid var(--bdr);margin-bottom:14px;flex-wrap:wrap;gap:10px}" +
".logo{display:flex;align-items:center;gap:10px}.logo-i{width:38px;height:38px;border-radius:10px;background:linear-gradient(135deg,#0284c7,#6366f1);display:flex;align-items:center;justify-content:center;font-size:20px}" +
".logo h1{font-size:18px}.logo p{font-size:12px;color:var(--dim)}" +
".pill{display:inline-flex;align-items:center;gap:6px;padding:4px 12px;border-radius:99px;background:rgba(16,185,129,.12);border:1px solid rgba(16,185,129,.3);color:var(--ok);font-size:12px;font-family:monospace}" +
".alarm-banner{display:none;background:linear-gradient(90deg,rgba(245,158,11,.22),rgba(239,68,68,.2));border:1px solid var(--warn);border-radius:10px;padding:12px 16px;margin-bottom:14px;justify-content:space-between;align-items:center;gap:10px}" +
".tabs{display:flex;gap:8px;margin-bottom:16px;overflow-x:auto;padding-bottom:6px;border-bottom:1px solid var(--bdr)}" +
".tab{background:transparent;border:1px solid transparent;color:var(--dim);padding:8px 16px;border-radius:8px;font-size:13px;font-weight:600;cursor:pointer;white-space:nowrap}" +
".tab.active{color:var(--acc);background:rgba(56,189,248,.12);border-color:rgba(56,189,248,.3)}" +
".pane{display:none}.pane.active{display:block}" +
".grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(210px,1fr));gap:12px;margin-bottom:14px}" +
".card{background:var(--card);border:1px solid var(--bdr);border-radius:12px;padding:16px;margin-bottom:14px}" +
".ctitle{font-size:12px;color:var(--dim);font-weight:600;margin-bottom:8px;display:flex;justify-content:space-between;align-items:center}" +
".metric{font-size:28px;font-weight:700;font-family:Consolas,monospace}.sub{font-size:12px;color:var(--dim);margin-top:6px}" +
".btn{border:none;border-radius:8px;padding:8px 16px;font-size:13px;font-weight:600;cursor:pointer;transition:.15s}" +
".btn-p{background:linear-gradient(135deg,#0284c7,#4f46e5);color:#fff}.btn-s{background:#1e293b;color:#e2e8f0;border:1px solid #334155}.btn-d{background:rgba(239,68,68,.15);color:#f87171;border:1px solid rgba(239,68,68,.3)}" +
".chat-box{height:340px;overflow-y:auto;background:#070b14;border:1px solid var(--bdr);border-radius:10px;padding:14px;margin-bottom:10px;display:flex;flex-direction:column;gap:10px}" +
".msg{max-width:85%;padding:10px 14px;border-radius:12px;font-size:13px;line-height:1.6;white-space:pre-wrap;word-break:break-word}" +
".msg-u{align-self:flex-end;background:linear-gradient(135deg,#0284c7,#4f46e5);color:#fff}" +
".msg-a{align-self:flex-start;background:#172136;border:1px solid var(--bdr);color:var(--txt)}" +
".chips{display:flex;gap:8px;flex-wrap:wrap;margin-bottom:10px}.chip{background:#172136;border:1px solid var(--bdr);color:var(--acc);padding:5px 12px;border-radius:99px;font-size:12px;cursor:pointer}" +
".row{display:flex;gap:8px;align-items:center;flex-wrap:wrap}" +
"input,select,textarea{background:#070b14;border:1px solid var(--bdr);color:var(--txt);border-radius:8px;padding:9px 12px;font-size:13px;outline:none}" +
"input:focus,textarea:focus{border-color:var(--acc)}textarea{width:100%;font-family:Consolas,monospace;resize:vertical}" +
".s-item{display:flex;justify-content:space-between;align-items:center;padding:10px 12px;border-bottom:1px solid rgba(255,255,255,.05);gap:10px}" +
".s-time{font-size:18px;font-weight:700;font-family:Consolas,monospace;color:var(--acc);min-width:60px}" +
".form-grid{display:grid;grid-template-columns:repeat(auto-fit,minmax(240px,1fr));gap:12px;margin-bottom:12px}" +
"label{display:block;font-size:12px;color:var(--dim);margin-bottom:4px}.full{width:100%}" +
"</style></head><body>" +
"<header><div class='logo'><div class='logo-i'>🏠</div><div><h1 id='devName'>L-Butler 智能管家</h1><p id='clockBar'>北京时间同步中...</p></div></div>" +
"<div class='row'><span class='pill' id='aiModePill'>● AI 模式</span><button class='btn btn-d' style='padding:6px 12px;font-size:12px' onclick='doRestart()'>🔄 重启</button></div></header>" +
"<div class='alarm-banner' id='alarmBanner'><div><strong>🔔 日程提醒到点：</strong><span id='alarmText'></span></div><button class='btn btn-p' onclick='dismissAlarm()'>知道了</button></div>" +
"<div class='tabs'>" +
"<button class='tab active' onclick='swTab(\"p-home\",this)'>🏠 管家总览 & 环境</button>" +
"<button class='tab' onclick='swTab(\"p-ai\",this)'>🤖 AI 智能问答</button>" +
"<button class='tab' onclick='swTab(\"p-sched\",this)'>📅 日程提醒</button>" +
"<button class='tab' onclick='swTab(\"p-cfg\",this)'>⚙️ 管家设置 & OTA</button>" +
"</div>" +
"<div id='p-home' class='pane active'>" +
"<div class='grid'>" +
"<div class='card'><div class='ctitle'><span>🌡️ 室内温度</span><span id='envSrc'>-</span></div><div class='metric' id='vTemp' style='color:#38bdf8'>--.- ℃</div><div class='sub' id='vComfort'>体感评估中...</div></div>" +
"<div class='card'><div class='ctitle'><span>💧 相对湿度</span><span>RH</span></div><div class='metric' id='vHumi' style='color:#818cf8'>--.- %</div><div class='sub' id='vAlert'>环境指标正常</div></div>" +
"<div class='card'><div class='ctitle'><span>🧠 芯片与堆内存</span><span id='vChip'>ESP32-S3</span></div><div class='metric' id='vHeap' style='font-size:22px'>-- KB</div><div class='sub' id='vVfs'>/flash 存储: -</div></div>" +
"<div class='card'><div class='ctitle'><span>📅 今日有效日程</span><span>SCHEDULE</span></div><div class='metric' id='vSchedCnt'>0 条</div><div class='sub' id='vIp'>IP: -</div></div>" +
"</div>" +
"<div class='card'><div class='ctitle'><span>📈 近期室内温湿度趋势</span><button class='btn btn-s' style='padding:4px 10px;font-size:12px' onclick='refreshState()'>刷新采样</button></div>" +
"<div id='chartBox' style='width:100%;height:150px'></div></div></div>" +
"<div id='p-ai' class='pane'><div class='card'>" +
"<div class='ctitle'><span>与家里的 ESP32-S3 智能管家对话 (自动感知室温与日程)</span><button class='btn btn-s' style='padding:4px 10px;font-size:12px' onclick='clearChat()'>清空对话</button></div>" +
"<div class='chips'>" +
"<span class='chip' onclick='quickAsk(\"家里现在温湿度怎么样，舒服吗？\")'>🌡️ 家里舒服吗？</span>" +
"<span class='chip' onclick='quickAsk(\"查看一下我的日程安排\")'>📅 查看日程</span>" +
"<span class='chip' onclick='quickAsk(\"提醒我每月28号 计算个人账目\")'>💰 每月28号算账</span>" +
"<span class='chip' onclick='quickAsk(\"每天晚上8点半提醒我吃药\")'>⏰ 每晚8点半吃药</span>" +
"</div>" +
"<div class='chat-box' id='chatBox'><div class='msg msg-a'>您好！我是您的 ESP32-S3 智能桌面管家 L-Butler。我可以实时汇报室内温湿度、回答问题，还可以听懂“提醒我每月28号 计算个人账目”、“每周一10点开会”等指令直接帮您创建日程！</div></div>" +
"<div class='row'><input id='chatIn' class='full' style='flex:1' placeholder='输入问题或指令，如：提醒我每月28号 计算个人账目' onkeydown='if(event.key===\"Enter\")sendChat()'><button class='btn btn-p' id='chatBtn' onclick='sendChat()'>发送</button></div>" +
"</div></div>" +
"<div id='p-sched' class='pane'><div class='card'>" +
"<div class='ctitle'><span>➕ 添加新日程提醒 (持久化保存至 /flash)</span><button class='btn btn-s' style='padding:4px 10px;font-size:12px' onclick='testBeep()'>🔔 测试提示音</button></div>" +
"<div class='row' style='margin-bottom:14px'>" +
"<input type='time' id='sTime' value='09:00'><input id='sTitle' style='flex:1;min-width:160px' placeholder='提醒内容，如：计算个人账目 / 吃药 / 开会'>" +
"<select id='sRep' onchange='onRepChange()'><option value='once'>单次提醒</option><option value='daily'>每天重复</option><option value='workday'>每个工作日</option><option value='weekend'>每周末</option><option value='weekly'>每周重复</option><option value='monthly'>每月重复</option></select>" +
"<input id='sDay' style='width:125px;display:none' placeholder='28 / L / L4 / 1W1'>" +
"<button class='btn btn-p' onclick='addSched()'>添加提醒</button></div>" +
"<div id='schedList'></div></div></div>" +
"<div id='p-cfg' class='pane'><div class='card'>" +
"<div class='ctitle'><span>🤖 大模型 API 与告警设置 (持久化保存，重启生效)</span>" +
"<select onchange='applyPreset(this.value)'><option value=''>⚡ 快捷预设...</option><option value='deepseek'>DeepSeek</option><option value='qwen'>阿里通义千问</option><option value='glm'>智谱 GLM-4-Flash</option><option value='ollama'>局域网 Ollama</option></select></div>" +
"<div class='form-grid'>" +
"<div><label>API Endpoint URL</label><input id='cUrl' class='full'></div>" +
"<div><label>模型名称 (Model)</label><input id='cModel' class='full'></div>" +
"<div><label>API Key (留空启用离线演示)</label><input id='cKey' type='password' class='full' placeholder='sk-...'></div>" +
"<div><label>手机推送 Webhook URL (可选, 支持飞书/钉钉)</label><input id='cHook' class='full' placeholder='https://...'></div>" +
"<div><label>高温告警阈值 (℃)</label><input id='cTh' type='number' step='0.5' class='full'></div>" +
"<div><label>高湿告警阈值 (%)</label><input id='cHh' type='number' step='1' class='full'></div>" +
"</div><div class='row'><button class='btn btn-p' onclick='saveCfg()'>💾 保存设置到 /flash</button><span id='cfgMsg' style='font-size:12px;color:var(--ok)'></span></div></div>" +
"<div class='card'><div class='ctitle'><span>🚀 无线 Web OTA 热更新 (升级板端代码不掉线)</span></div>" +
"<textarea id='otaCode' style='height:150px' placeholder='在此粘贴新的 L 语言脚本代码...'></textarea>" +
"<div class='row' style='margin-top:8px'><button class='btn btn-p' onclick='doOta()'>一键无线 OTA 烧录</button><span id='otaMsg' style='font-size:12px'></span></div></div></div>" +
"<script>" +
"function swTab(id,btn){document.querySelectorAll('.pane').forEach(p=>p.classList.remove('active'));document.querySelectorAll('.tab').forEach(b=>b.classList.remove('active'));document.getElementById(id).classList.add('active');btn.classList.add('active');if(id==='p-sched')loadScheds();if(id==='p-cfg')loadCfg();}" +
"function esc(s){return (s+'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;');}" +
"function renderChart(hist){const box=document.getElementById('chartBox');if(!hist||hist.length<2){box.innerHTML='<p style=\"color:#64748b;font-size:12px;padding:40px 0;text-align:center\">采样累积中，2 个点后自动绘制曲线...</p>';return;}" +
"const w=600,h=130,pad=24;let tpts=[],hpts=[];for(let i=0;i<hist.length;i++){const x=pad+i*(w-2*pad)/(hist.length-1);const yt=h-pad-Math.max(0,Math.min(45,hist[i].temp))/45*(h-2*pad);const yh=h-pad-Math.max(0,Math.min(100,hist[i].humi))/100*(h-2*pad);tpts.push(x.toFixed(1)+','+yt.toFixed(1));hpts.push(x.toFixed(1)+','+yh.toFixed(1));}" +
"box.innerHTML='<svg viewBox=\"0 0 '+w+' '+h+'\" style=\"width:100%;height:140px\"><polyline fill=\"none\" stroke=\"#38bdf8\" stroke-width=\"2.5\" points=\"'+tpts.join(' ')+'\"/><polyline fill=\"none\" stroke=\"#818cf8\" stroke-width=\"2\" stroke-dasharray=\"4,3\" points=\"'+hpts.join(' ')+'\"/><text x=\"24\" y=\"14\" fill=\"#38bdf8\" font-size=\"11\">— 温度(℃)</text><text x=\"105\" y=\"14\" fill=\"#818cf8\" font-size=\"11\">-- 湿度(%)</text></svg>';}" +
"function refreshState(){fetch('/api/state').then(r=>r.json()).then(d=>{" +
"document.getElementById('devName').innerText=d.device_name||'L-Butler 智能管家';" +
"document.getElementById('clockBar').innerText='北京时间 '+d.datetime+' · 运行 '+d.uptime_s+'s';" +
"document.getElementById('aiModePill').innerText=d.ai_online?'● 在线大模型 ('+d.model+')':'● 离线演示模式';" +
"document.getElementById('vTemp').innerText=d.env.temp_c+' ℃';" +
"document.getElementById('vHumi').innerText=d.env.humidity+' %';" +
"document.getElementById('vComfort').innerText=d.env.comfort;" +
"document.getElementById('envSrc').innerText=d.env.source;" +
"document.getElementById('vAlert').innerText=d.env.alert||'环境指标正常';" +
"document.getElementById('vAlert').style.color=d.env.alert?'#f59e0b':'#10b981';" +
"document.getElementById('vChip').innerText=d.chip;" +
"document.getElementById('vHeap').innerText=(d.free_heap/1024).toFixed(1)+' KB';" +
"document.getElementById('vVfs').innerText='/flash 可用 '+(d.vfs_free/1024).toFixed(0)+' KB';" +
"document.getElementById('vSchedCnt').innerText=d.sched_enabled+' / '+d.sched_total+' 条';" +
"document.getElementById('vIp').innerText='IP: '+(d.ip||'127.0.0.1');" +
"const ab=document.getElementById('alarmBanner');if(d.active_alarm){ab.style.display='flex';document.getElementById('alarmText').innerText=d.active_alarm.time+' - '+d.active_alarm.title+(d.active_alarm.more>1?' (+'+(d.active_alarm.more-1)+' 条同时提醒)':'');}else{ab.style.display='none';}" +
"renderChart(d.history);}).catch(()=>{});}" +
"refreshState();setInterval(refreshState,5000);" +
"function dismissAlarm(){fetch('/api/alarm/dismiss',{method:'POST'}).then(()=>refreshState());}" +
"function appendMsg(role,txt){const b=document.getElementById('chatBox');const d=document.createElement('div');d.className='msg '+(role==='u'?'msg-u':'msg-a');d.innerText=txt;b.appendChild(d);b.scrollTop=b.scrollHeight;}" +
"function quickAsk(q){document.getElementById('chatIn').value=q;sendChat();}" +
"function sendChat(){const inp=document.getElementById('chatIn');const q=inp.value.trim();if(!q)return;inp.value='';appendMsg('u',q);const btn=document.getElementById('chatBtn');btn.disabled=true;btn.innerText='思考中...';" +
"fetch('/api/chat',{method:'POST',body:JSON.stringify({question:q})}).then(r=>r.json()).then(d=>{btn.disabled=false;btn.innerText='发送';if(d.ok){let txt=d.reply;if(d.created&&d.created.length>0){txt+='\\n\\n✅ 已自动写入日程表 ('+d.created.length+' 条)';loadScheds();refreshState();}appendMsg('a',txt);}else{appendMsg('a','❌ '+d.error);}}).catch(e=>{btn.disabled=false;btn.innerText='发送';appendMsg('a','❌ 网络异常: '+e);});}" +
"function clearChat(){fetch('/api/chat/clear',{method:'POST'}).then(()=>{document.getElementById('chatBox').innerHTML='<div class=\"msg msg-a\">对话记忆已清空，请问有什么可以帮您？</div>';});}" +
"function fmtRep(s){const w={'1':'周一','2':'周二','3':'周三','4':'周四','5':'周五','6':'周六','7':'周日'};const dr=(s.day_rule||'').toUpperCase();if(s.repeat==='daily')return '每天重复';if(s.repeat==='workday')return '每个工作日';if(s.repeat==='weekend')return '每周末';if(s.repeat==='monthly'){if(dr==='L')return '每月最后一天';if(dr.length===2&&dr[0]==='L')return '每月最后一个'+(w[dr[1]]||'周');if(dr.length===3&&dr[1]==='W')return '每月第'+dr[0]+'个'+(w[dr[2]]||'周');return '每月 '+(dr||'?')+' 号';}if(s.repeat==='weekly')return '每'+(w[dr]||'周');return (dr?dr+' ':'')+'单次提醒';}" +
"function onRepChange(){const r=document.getElementById('sRep').value,d=document.getElementById('sDay');if(r==='monthly'){d.style.display='inline-block';d.placeholder='28/L/L4/1W1';d.value='L4';}else if(r==='weekly'){d.style.display='inline-block';d.placeholder='周几(1-7)';d.value='1';}else{d.style.display='none';d.value='';}}" +
"function loadScheds(){fetch('/api/schedules').then(r=>r.json()).then(list=>{let h='';if(!list.length){h='<p style=\"color:#64748b;padding:12px\">暂无日程</p>';}else{list.forEach(s=>{h+='<div class=\"s-item\"><div class=\"row\"><span class=\"s-time\" style=\"opacity:'+(s.enabled?1:.4)+'\">'+esc(s.time)+'</span><div><div>'+esc(s.title)+'</div><div style=\"font-size:11px;color:#94a3b8\">'+fmtRep(s)+' · '+(s.enabled?'已开启':'已暂停')+'</div></div></div><div class=\"row\"><button class=\"btn btn-s\" style=\"padding:5px 10px;font-size:12px\" onclick=\"togSched('+s.id+')\">'+(s.enabled?'暂停':'开启')+'</button><button class=\"btn btn-d\" style=\"padding:5px 10px;font-size:12px\" onclick=\"delSched('+s.id+')\">删除</button></div></div>';});}document.getElementById('schedList').innerHTML=h;});}" +
"function addSched(){const t=document.getElementById('sTime').value,title=document.getElementById('sTitle').value.trim(),rep=document.getElementById('sRep').value,dr=document.getElementById('sDay').value.trim();if(!title){alert('请输入提醒内容');return;}fetch('/api/schedules/add',{method:'POST',body:JSON.stringify({time:t,title:title,repeat:rep,day_rule:dr})}).then(r=>r.json()).then(d=>{if(d.ok){document.getElementById('sTitle').value='';loadScheds();refreshState();}else alert(d.error);});}" +
"function togSched(id){fetch('/api/schedules/toggle',{method:'POST',body:JSON.stringify({id:id})}).then(()=>{loadScheds();refreshState();});}" +
"function delSched(id){fetch('/api/schedules/delete',{method:'POST',body:JSON.stringify({id:id})}).then(()=>{loadScheds();refreshState();});}" +
"function testBeep(){fetch('/api/beep',{method:'POST'});}" +
"function loadCfg(){fetch('/api/config').then(r=>r.json()).then(c=>{document.getElementById('cUrl').value=c.api_url||'';document.getElementById('cModel').value=c.model||'';document.getElementById('cKey').value=(c.api_key==='******'?'':(c.api_key||''));document.getElementById('cHook').value=c.webhook_url||'';document.getElementById('cTh').value=c.temp_high||30;document.getElementById('cHh').value=c.humi_high||75;});}" +
"function applyPreset(p){const m={deepseek:['https://api.deepseek.com/chat/completions','deepseek-chat'],qwen:['https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions','qwen-plus'],glm:['https://open.bigmodel.cn/api/paas/v4/chat/completions','glm-4-flash'],ollama:['http://192.168.10.100:11434/v1/chat/completions','qwen2.5:7b']};if(m[p]){document.getElementById('cUrl').value=m[p][0];document.getElementById('cModel').value=m[p][1];}}" +
"function saveCfg(){const data={api_url:document.getElementById('cUrl').value,model:document.getElementById('cModel').value,api_key:document.getElementById('cKey').value,webhook_url:document.getElementById('cHook').value,temp_high:parseFloat(document.getElementById('cTh').value)||30,humi_high:parseFloat(document.getElementById('cHh').value)||75};fetch('/api/config',{method:'POST',body:JSON.stringify(data)}).then(r=>r.json()).then(d=>{document.getElementById('cfgMsg').innerText=d.ok?'✅ 配置已持久化保存至 /flash':'❌ 保存失败';refreshState();});}" +
"function doOta(){const code=document.getElementById('otaCode').value;if(!code.trim())return;const m=document.getElementById('otaMsg');m.innerText='正在计算校验和...';" +
"const bytes=new TextEncoder().encode(code);let crc=0xFFFFFFFF;for(let i=0;i<bytes.length;i++){crc^=bytes[i];for(let k=0;k<8;k++)crc=(crc>>>1)^(0xEDB88320&-(crc&1));}crc=(crc^0xFFFFFFFF)>>>0;" +
"m.innerText='正在推送...';fetch('/api/ota?crc='+crc,{method:'POST',body:code}).then(r=>r.json()).then(d=>{m.style.color=d.ok?'#10b981':'#ef4444';m.innerText=d.ok?'✅ 烧录成功 '+d.bytes+'B ('+d.crc32+')':'❌ '+d.error;});}" +
"function doRestart(){if(confirm('确定重启 ESP32 吗？'))fetch('/api/restart',{method:'POST'});}" +
"</script></body></html>";

// ------------------------------------------------------------------------------
// 8. 稳健 HTTP 完整报文读取器 (支持多包 POST Body 与 Content-Length 拼包)
// ------------------------------------------------------------------------------
fn extract_content_length(header_str) {
    let low = lower(header_str);
    let idx = find(low, "content-length:");
    if idx < 0 { return 0; }
    let sub = substr(low, idx + 15);
    let nl = find(sub, "\n");
    if nl >= 0 { sub = substr(sub, 0, nl); }
    let v = num(trim(sub));
    return v != nil ? floor(v) : 0;
}

fn read_full_http_request(client) {
    let raw = client.recv(2048, 800);
    if raw == nil or len(raw) == 0 { return nil; }

    let sep = find(raw, "\r\n\r\n");
    if sep < 0 { return raw; }

    let hdr = substr(raw, 0, sep);
    let content_len = extract_content_length(hdr);
    let need_total = sep + 4 + content_len;
    if need_total > 49152 { need_total = 49152; } // 48KB 单次上限保护

    let tries = 0;
    while len(raw) < need_total and tries < 20 {
        let more = client.recv(2048, 400);
        if more == nil or len(more) == 0 { break; }
        raw = raw + more;
        tries = tries + 1;
    }
    return raw;
}

fn send_http(client, content_type, body_str) {
    let resp = "HTTP/1.1 200 OK\r\nContent-Type: " + content_type + "; charset=utf-8\r\nConnection: close\r\nContent-Length: " +
               str(len(body_str)) + "\r\n\r\n" + body_str;
    client.send(resp);
}

fn send_http_status(client, code, reason, body_str) {
    let resp = "HTTP/1.1 " + str(code) + " " + reason + "\r\nContent-Type: application/json; charset=utf-8\r\nConnection: close\r\nContent-Length: " +
               str(len(body_str)) + "\r\n\r\n" + body_str;
    client.send(resp);
}

// 管理接口鉴权: 令牌非空时严格比对 X-Admin-Token; 令牌为空时仅允许本机访问。
fn is_admin_authorized(req) {
    let token = "";
    if (config.admin_token != nil) { token = trim(str(config.admin_token)); }
    if (len(token) > 0) {
        let marker = "X-Admin-Token:";
        let pos = find(req, marker);
        if (pos < 0) {
            // 大小写不敏感兼容
            marker = "x-admin-token:";
            pos = find(req, marker);
        }
        if (pos < 0) { return false; }
        let tail = substr(req, pos + len(marker));
        let eol = find(tail, "\n");
        if (eol >= 0) { tail = substr(tail, 0, eol); }
        return trim(tail) == token;
    }
    // 未设置令牌时: 仅本机可写
    return contains(req, "Host: 127.0.0.1") or contains(req, "Host: localhost");
}

fn handle_request(client) {
    let req = read_full_http_request(client);
    if req == nil or len(req) == 0 { return nil; }

    let sep = find(req, "\r\n\r\n");
    let first_line = sep >= 0 ? substr(req, 0, sep) : req;
    let nl = find(first_line, "\n");
    if nl >= 0 { first_line = substr(first_line, 0, nl); }
    let body = sep >= 0 ? substr(req, sep + 4) : "";

    // 1. 首页控制中心
    if contains(first_line, "GET / ") or contains(first_line, "GET /index.html") {
        send_http(client, "text/html", BUTLER_HTML);
        return nil;
    }

    // 2. 综合状态与环境趋势 API
    if contains(first_line, "GET /api/state") {
        let inf = ESP32.info();
        let fsi = FS.info();
        let enabled_cnt = 0;
        for let i = 0; i < len(schedules); i = i + 1 {
            if schedules[i].enabled { enabled_cnt = enabled_cnt + 1; }
        }
        let has_key = (config.api_key != nil and len(trim(str(config.api_key))) > 0) or contains(config.api_url, "11434");
        let payload = {
            "device_name": config.device_name,
            "datetime": datetime(),
            "uptime_s": floor(ESP32.ticks_ms() / 1000),
            "chip": inf.chip,
            "free_heap": ESP32.free_heap(),
            "vfs_free": floor(fsi.free_bytes),
            "ip": wifi_ip(),
            "ai_online": has_key,
            "model": config.model,
            "env": env_state,
            "history": env_history,
            "sched_total": len(schedules),
            "sched_enabled": enabled_cnt,
            "active_alarm": active_alarm
        };
        send_http(client, "application/json", JSON.stringify(payload));
        return nil;
    }

    // 3. AI 智能问答接口
    if contains(first_line, "POST /api/chat/clear") {
        chat_history = [];
        send_http(client, "application/json", "{\"ok\":true}");
        return nil;
    }
    if contains(first_line, "POST /api/chat") {
        let q = body;
        try {
            let parsed = JSON.parse(body);
            if type(parsed) == "map" and parsed.question != nil { q = parsed.question; }
        } catch (e) {}
        let ans = ask_butler_ai(q);
        send_http(client, "application/json", JSON.stringify(ans));
        return nil;
    }

    // 4. 日程提醒 CRUD API
    if contains(first_line, "GET /api/schedules") {
        send_http(client, "application/json", JSON.stringify(schedules));
        return nil;
    }
    if contains(first_line, "POST /api/schedules/add") {
        try {
            let d = JSON.parse(body);
            let it = add_schedule(d.time, d.title, d.repeat, d.day_rule);
            send_http(client, "application/json", JSON.stringify({"ok": true, "item": it}));
        } catch (e) {
            send_http(client, "application/json", JSON.stringify({"ok": false, "error": str(e)}));
        }
        return nil;
    }
    if contains(first_line, "POST /api/schedules/toggle") {
        try {
            let d = JSON.parse(body);
            let it = toggle_schedule(d.id);
            send_http(client, "application/json", JSON.stringify({"ok": it != nil}));
        } catch (e) {
            send_http(client, "application/json", JSON.stringify({"ok": false, "error": str(e)}));
        }
        return nil;
    }
    if contains(first_line, "POST /api/schedules/delete") {
        try {
            let d = JSON.parse(body);
            let ok = remove_schedule(d.id);
            send_http(client, "application/json", JSON.stringify({"ok": ok}));
        } catch (e) {
            send_http(client, "application/json", JSON.stringify({"ok": false, "error": str(e)}));
        }
        return nil;
    }
    if contains(first_line, "POST /api/alarm/dismiss") {
        active_alarm = nil;
        send_http(client, "application/json", "{\"ok\":true}");
        return nil;
    }
    if contains(first_line, "POST /api/beep") {
        play_alarm_melody();
        send_http(client, "application/json", "{\"ok\":true}");
        return nil;
    }

    // 5. 管家持久化配置读写 API
    if contains(first_line, "GET /api/config") {
        // 脱敏: 不回传 api_key 与 admin_token 明文, 仅返回是否已配置标志
        let safe = {};
        let ks = keys(config);
        for let i = 0; i < len(ks); i = i + 1 {
            let k = ks[i];
            if k == "api_key" {
                safe[k] = (config.api_key != nil and len(trim(str(config.api_key))) > 0) ? "******" : "";
            } else if k == "admin_token" {
                safe[k] = (config.admin_token != nil and len(trim(str(config.admin_token))) > 0) ? "******" : "";
            } else {
                safe[k] = config[k];
            }
        }
        send_http(client, "application/json", JSON.stringify(safe));
        return nil;
    }
    if contains(first_line, "POST /api/config") {
        if !is_admin_authorized(req) {
            send_http_status(client, 403, "Forbidden", "{\"ok\":false,\"error\":\"未授权: 需要 X-Admin-Token 或本机访问\"}");
            return nil;
        }
        try {
            let d = JSON.parse(body);
            if type(d) == "map" {
                let ks = keys(d);
                for let i = 0; i < len(ks); i = i + 1 {
                    let k = ks[i];
                    if d[k] != nil { config[k] = d[k]; }
                }
                if !save_config() {
                    send_http(client, "application/json", "{\"ok\":false,\"error\":\"配置已更新但写入 /flash 失败\"}");
                    return nil;
                }
            }
            send_http(client, "application/json", "{\"ok\":true}");
        } catch (e) {
            send_http(client, "application/json", JSON.stringify({"ok": false, "error": str(e)}));
        }
        return nil;
    }

    // 6. 无线 OTA 与软重启
    if contains(first_line, "POST /api/ota") {
        if !is_admin_authorized(req) {
            send_http_status(client, 403, "Forbidden", "{\"ok\":false,\"error\":\"未授权: OTA 需要 X-Admin-Token 或本机访问\"}");
            return nil;
        }
        try {
            // 强制 CRC 完整性校验: 期望值由前端在 URL 查询串 ?crc= 中提供
            let expected_crc = 0;
            let cq = find(first_line, "?crc=");
            if cq >= 0 {
                let cs = substr(first_line, cq + 5);
                let cend = find(cs, " ");
                if cend >= 0 { cs = substr(cs, 0, cend); }
                let cn = num(cs);
                if cn != nil { expected_crc = floor(cn); }
            }
            if expected_crc == 0 {
                send_http(client, "application/json", "{\"ok\":false,\"error\":\"缺少 CRC32 校验值, 拒绝烧录\"}");
                return nil;
            }
            let actual_crc = OTA.crc32(body);
            if actual_crc != expected_crc {
                send_http(client, "application/json", "{\"ok\":false,\"error\":\"CRC32 校验失败: 数据在传输中损坏\"}");
                return nil;
            }
            let res = OTA.update_from_string(body, actual_crc, true);
            send_http(client, "application/json", JSON.stringify({"ok": true, "bytes": res.bytes, "crc32": res.crc32}));
        } catch (e) {
            send_http(client, "application/json", JSON.stringify({"ok": false, "error": str(e)}));
        }
        return nil;
    }
    if contains(first_line, "POST /api/restart") {
        if !is_admin_authorized(req) {
            send_http_status(client, 403, "Forbidden", "{\"ok\":false,\"error\":\"未授权: 需要 X-Admin-Token 或本机访问\"}");
            return nil;
        }
        send_http(client, "application/json", "{\"ok\":true}");
        client.close();
        sleep(0.3);
        ESP32.restart();
        return nil;
    }

    client.send("HTTP/1.1 404 Not Found\r\nContent-Length: 9\r\nConnection: close\r\n\r\nNot Found");
}

// ------------------------------------------------------------------------------
// 9. 启动常驻桌面智能管家主循环
// ------------------------------------------------------------------------------
let srv = TcpServer(SERVER_PORT);
let show_ip = wifi_ip() != nil ? wifi_ip() : "127.0.0.1";
print("\n==========================================================");
print("  ✅ L-Butler 智能管家已启动!");
print("  🌐 手机/电脑浏览器访问: http://" + show_ip + ":" + str(SERVER_PORT) + "/");
print("  🌡️ 当前环境: " + str(env_state.temp_c) + "℃ / " + str(env_state.humidity) + "% (" + env_state.comfort + ")");
print("  📅 已加载日程: " + str(len(schedules)) + " 条 (持久化存储: /flash/schedules.json)");
print("==========================================================\n");

let last_sample_ms = ESP32.ticks_ms();
let last_sched_ms = ESP32.ticks_ms();

while true {
    let client = srv.accept(120);
    if client != nil {
        try {
            handle_request(client);
        } catch (e) {
            print("[L-Butler 安全隔离] 请求异常:", e);
        }
        try { client.close(); } catch (e2) {}
    }

    let now_ms = ESP32.ticks_ms();
    // 每 15 秒刷新一次温湿度采样与历史曲线
    if now_ms - last_sample_ms >= 15000 {
        last_sample_ms = now_ms;
        sample_environment();
    }
    // 每 5 秒检查一次日程闹钟是否到点
    if now_ms - last_sched_ms >= 5000 {
        last_sched_ms = now_ms;
        check_schedules();
    }
    sleep(0.01);
}
