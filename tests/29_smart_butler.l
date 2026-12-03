// =========================================================================
// 测试 29: Phase 2 智能桌面管家核心组件回归 (Buzzer / Scheduler / LLM)
// =========================================================================

import "../examples/drivers/Buzzer.l" as Buzzer;
import "../examples/drivers/Scheduler.l" as Scheduler;
import "../examples/drivers/LLM.l" as LLM;
import "fs";

fn assert(cond, msg) {
    if not cond {
        print("[断言失败]", msg);
        exit(1);
    }
}

print("--- 1. Buzzer 无源蜂鸣器驱动验证 ---");
let bz = Buzzer.create(15);
bz.beep(1);
bz.play_success();
bz.play_alarm();
bz.play_alert();
bz.set_mute(true);
assert(bz.muted == true, "静音标志应为 true");
bz.set_mute(false);
print("Buzzer 蜂鸣器旋律与静音控制正常");

print("--- 2. Scheduler 持久化日程引擎验证 ---");
let test_path = "/flash/test_butler_sched.json";
if FS.exists(test_path) { FS.remove(test_path); }

let sc = Scheduler.create(test_path);
assert(len(sc.list()) == 0, "初始空文件日程数量应为 0");

let it1 = sc.add("08:30", "晨间温湿度播报", "daily", "");
let it2 = sc.add("20:15", "提醒吃药与喝水", "once", "");
let it3 = sc.add("09:00", "计算个人账目", "monthly", "28");
assert(it1.id == 1 and it1.time == "08:30", "日程 1 应规范化时间与 ID");
assert(it2.id == 2 and it2.repeat == "once", "日程 2 应为单次模式");
assert(it3.repeat == "monthly" and it3.day_rule == "28", "日程 3 应为每月 28 号重复");

// 重新实例化以验证从 /flash 持久化恢复
let sc2 = Scheduler.create(test_path);
assert(len(sc2.list()) == 3, "重新加载后应恢复 3 条持久化日程");
assert(contains(sc2.summary_text(), "每月28号 09:00"), "摘要应包含每月28号规则");

// 模拟每月日程: 27号 09:00 不应触发, 28号 09:00 必须准确触发且保持开启
let ts_27 = make_time(2026, 12, 27, 9, 0, 0);
assert(len(sc2.tick(nil, ts_27)) == 0, "27号不应触发每月28号日程");
let ts_28 = make_time(2026, 12, 28, 9, 0, 0);
let fired_m = sc2.tick(nil, ts_28);
assert(len(fired_m) == 1 and fired_m[0].title == "计算个人账目", "28号09:00应准确触发每月日程");
assert(sc2.list()[2].enabled == true, "每月重复日程触发后应保持开启");

// 模拟到点触发: 2026-12-03 20:15:00
let ts_fire = make_time(2026, 12, 3, 20, 15, 0);
let fired_titles = [];
let fired1 = sc2.tick(fn(item) {
    fired_titles.push(item.title);
}, ts_fire);
assert(len(fired1) == 1 and fired_titles[0] == "提醒吃药与喝水", "20:15 应准确触发单次提醒");

// 同一分钟再次 tick 不应重复触发, 且单次提醒应已自动关闭
let fired2 = sc2.tick(fn(item) {
    fired_titles.push("DUP");
}, ts_fire + 20);
assert(len(fired2) == 0, "同一分钟不应重复触发");
assert(sc2.list()[1].enabled == false, "单次提醒触发后应自动置为关闭");

// 模拟每日提醒到点触发: 08:30 触发后应保持 enabled=true
let ts_daily = make_time(2026, 12, 4, 8, 30, 0);
let fired_d = sc2.tick(nil, ts_daily);
assert(len(fired_d) == 1 and sc2.list()[0].enabled == true, "每日提醒触发后应保持开启");

// 测试 toggle 与 remove
sc2.toggle(it1.id);
assert(sc2.list()[0].enabled == false, "toggle 后应切换为暂停");
assert(sc2.remove(it2.id) == true, "删除日程 2 应成功");
assert(len(sc2.list()) == 2, "删除后剩余 2 条日程");
FS.remove(test_path);
print("Scheduler 日程持久化、每月/每日/单次触发与防重入校验通过");

print("--- 3. LLM 智能问答驱动与自然语言日程动作解析验证 ---");
assert(LLM.presets.deepseek.model == "deepseek-chat", "应内置 DeepSeek 预设");
assert(LLM.presets.qwen.model == "qwen-plus", "应内置通义千问预设");

// 测试标准动作标签解析 (含 5 字段 monthly/weekly 规则)
let parsed_acts = LLM.parse_actions("好的，我已为您记下！\n[ACTION:ADD_SCHEDULE|09:00|计算个人账目|monthly|28]");
assert(len(parsed_acts) == 1, "应准确解析出 1 个动作指令");
assert(parsed_acts[0].type == "ADD_SCHEDULE", "动作类型应为 ADD_SCHEDULE");
assert(parsed_acts[0].time == "09:00", "动作时间应为 09:00");
assert(parsed_acts[0].title == "计算个人账目", "动作事项应匹配");
assert(parsed_acts[0].repeat == "monthly" and parsed_acts[0].day_rule == "28", "应准确解析每月28号规则");

// 测试离线演示模式 + 实时环境上下文注入 + 多种中文自然语言建待办
let ai = LLM.create({"api_key": ""});
ai.set_context("室内温度: 24.6℃, 湿度: 55.2% (舒适宜人)");

let r_env = ai.ask("现在家里温度舒服吗？");
assert(r_env.ok == true and r_env.mode == "offline", "无 Key 应自动进入离线演示模式");
assert(contains(r_env.reply, "24.6"), "回复应包含注入的实时室温上下文");

// 核心用例: "提醒我每月28号 计算个人账目"
let r_monthly = ai.ask("提醒我每月28号 计算个人账目");
assert(r_monthly.ok == true and len(r_monthly.actions) == 1, "每月28号应准确解析出待办动作");
assert(r_monthly.actions[0].repeat == "monthly", "repeat 应为 monthly");
assert(r_monthly.actions[0].day_rule == "28", "day_rule 应为 28");
assert(r_monthly.actions[0].time == "09:00", "未提具体几点应默认 09:00");
assert(r_monthly.actions[0].title == "计算个人账目", "标题应为 计算个人账目");

// 用例: "提醒我每周一 10点 开例会"
let r_weekly = ai.ask("提醒我每周一 10点 开例会");
assert(r_weekly.ok == true and len(r_weekly.actions) == 1, "每周一10点应解析出待办");
assert(r_weekly.actions[0].repeat == "weekly" and r_weekly.actions[0].day_rule == "1", "应为每周一");
assert(r_weekly.actions[0].time == "10:00", "10点应解析为 10:00");

// 用例: "每天晚上8点半提醒我吃药"
let r_daily = ai.ask("每天晚上8点半提醒我吃药");
assert(r_daily.ok == true and len(r_daily.actions) == 1, "晚上8点半应解析出待办");
assert(r_daily.actions[0].repeat == "daily" and r_daily.actions[0].time == "20:30", "晚上8点半应解析为 20:30");
print("LLM 离线应答、上下文注入与每月/每周/中文时刻自然语言日程解析通过");

print("=== Phase 2 智能桌面管家组件测试全部通过 ===");
