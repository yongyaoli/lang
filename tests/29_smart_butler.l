// =========================================================================
// 测试 29: Phase 2 智能桌面管家核心组件回归 (Buzzer / Scheduler / LLM / PIR)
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
let it4 = sc.add("09:00", "整理月度总结", "monthly", "L4");
let it5 = sc.add("10:00", "部门例会", "monthly", "1W1");
let it6 = sc.add("08:30", "工作日打卡", "workday", "");
assert(it1.id == 1 and it1.time == "08:30", "日程 1 应规范化时间与 ID");
assert(it2.id == 2 and it2.repeat == "once", "日程 2 应为单次模式");
assert(it3.repeat == "monthly" and it3.day_rule == "28", "日程 3 应为每月 28 号重复");
assert(it4.repeat == "monthly" and it4.day_rule == "L4", "日程 4 应为每月最后一个周四");
assert(it5.repeat == "monthly" and it5.day_rule == "1W1", "日程 5 应为每月第一个周一");
assert(it6.repeat == "workday", "日程 6 应为每个工作日");

// 重新实例化以验证从 /flash 持久化恢复
let sc2 = Scheduler.create(test_path);
assert(len(sc2.list()) == 6, "重新加载后应恢复 6 条持久化日程");
assert(contains(sc2.summary_text(), "每月28号 09:00"), "摘要应包含每月28号规则");
assert(contains(sc2.summary_text(), "每月最后一个周四 09:00"), "摘要应包含每月最后一个周四规则");
assert(contains(sc2.summary_text(), "每月第1个周一 10:00"), "摘要应包含每月第1个周一规则");

// 模拟每月28号: 27号不触发, 28号触发
assert(len(sc2.tick(nil, make_time(2026, 12, 27, 9, 0, 0))) == 0, "27号不应触发每月28号日程");
let fired_m = sc2.tick(nil, make_time(2026, 12, 28, 9, 0, 0));
assert(len(fired_m) == 1 and fired_m[0].title == "计算个人账目", "28号09:00应准确触发每月日程");
assert(sc2.list()[2].enabled == true, "每月重复日程触发后应保持开启");

// 精确日历验证 "每月最后一个周四 (L4)":
// 2026年12月24日是周四, 但31日也是周四 -> 24日绝不能触发, 31日必须触发!
assert(len(sc2.tick(nil, make_time(2026, 12, 24, 9, 0, 0))) == 0, "2026-12-24 不是最后一个周四, 不应触发");
let fired_l4 = sc2.tick(nil, make_time(2026, 12, 31, 9, 0, 0));
assert(len(fired_l4) == 1 and fired_l4[0].title == "整理月度总结", "2026-12-31 是12月最后一个周四, 必须触发");
// 2026年11月共30天, 11月26日是最后一个周四 -> 必须触发!
let fired_l4_nov = sc2.tick(nil, make_time(2026, 11, 26, 9, 0, 0));
assert(len(fired_l4_nov) == 1 and fired_l4_nov[0].title == "整理月度总结", "2026-11-26 是11月最后一个周四, 必须触发");

// 验证 "每月第一个周一 (1W1)": 2026-12-07 是12月第1个周一 -> 必须触发; 2026-12-14 是第2个周一 -> 不触发
let fired_1w1 = sc2.tick(nil, make_time(2026, 12, 7, 10, 0, 0));
assert(len(fired_1w1) == 1 and fired_1w1[0].title == "部门例会", "2026-12-07 应触发每月第1个周一");
assert(len(sc2.tick(nil, make_time(2026, 12, 14, 10, 0, 0))) == 0, "2026-12-14 是第2个周一, 不应触发");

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

// 模拟每日 + 工作日提醒到点触发: 2026-12-04 (周五) 08:30 -> 两条均触发; 2026-12-05 (周六) 08:30 -> 仅每日触发
let fired_fri = sc2.tick(nil, make_time(2026, 12, 4, 8, 30, 0));
assert(len(fired_fri) == 2, "周五08:30应同时触发每日+工作日共2条提醒");
let fired_sat = sc2.tick(nil, make_time(2026, 12, 5, 8, 30, 0));
assert(len(fired_sat) == 1 and fired_sat[0].title == "晨间温湿度播报", "周六08:30仅应触发每日提醒, 不触发工作日提醒");

// 测试 toggle 与 remove
sc2.toggle(it1.id);
assert(sc2.list()[0].enabled == false, "toggle 后应切换为暂停");
assert(sc2.remove(it2.id) == true, "删除日程 2 应成功");
assert(len(sc2.list()) == 5, "删除后剩余 5 条日程");
FS.remove(test_path);
print("Scheduler 日程持久化、复杂周期(每月最后周四/第N周几/工作日)与防重入校验通过");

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

// 核心用例: "提醒我每个月最后一个周四 整理月度总结"
let r_l4 = ai.ask("提醒我每个月最后一个周四 整理月度总结");
assert(r_l4.ok == true and len(r_l4.actions) == 1, "每个月最后一个周四应解析出待办");
assert(r_l4.actions[0].repeat == "monthly" and r_l4.actions[0].day_rule == "L4", "应解析为 monthly + L4");
assert(r_l4.actions[0].time == "09:00" and r_l4.actions[0].title == "整理月度总结", "默认 09:00 且标题准确");

// 用例: "每月最后一天 18点 备份数据"
let r_end = ai.ask("每月最后一天 18点 备份数据");
assert(r_end.ok == true and len(r_end.actions) == 1, "每月最后一天应解析出待办");
assert(r_end.actions[0].repeat == "monthly" and r_end.actions[0].day_rule == "L" and r_end.actions[0].time == "18:00", "应解析为 monthly + L + 18:00");

// 用例: "每个月第一个周一 10点 部门例会"
let r_nth = ai.ask("每个月第一个周一 10点 部门例会");
assert(r_nth.ok == true and len(r_nth.actions) == 1, "每月第一个周一应解析出待办");
assert(r_nth.actions[0].repeat == "monthly" and r_nth.actions[0].day_rule == "1W1" and r_nth.actions[0].time == "10:00", "应解析为 1W1 + 10:00");

// 用例: "每个工作日 早上8点半 打卡"
let r_wd = ai.ask("每个工作日 早上8点半 打卡");
assert(r_wd.ok == true and len(r_wd.actions) == 1, "每个工作日应解析出待办");
assert(r_wd.actions[0].repeat == "workday" and r_wd.actions[0].time == "08:30", "应解析为 workday + 08:30");

// 用例: "每天晚上8点半提醒我吃药"
let r_daily = ai.ask("每天晚上8点半提醒我吃药");
assert(r_daily.ok == true and len(r_daily.actions) == 1, "晚上8点半应解析出待办");
assert(r_daily.actions[0].repeat == "daily" and r_daily.actions[0].time == "20:30", "晚上8点半应解析为 20:30");
print("LLM 离线应答、上下文注入与复杂周期自然语言日程解析通过");

print("--- 4. PIR 人体红外移动检测驱动验证 ---");
import "../examples/drivers/PIR.l" as PIR;
let pir_motions = [];
let pir = PIR.create(4, {"debounce_ms": 100});
pir.on_motion(fn(total, ts) { pir_motions.push(total); });
assert(pir.motion_events() == 0, "PIR 初始移动计数应为 0");
pir.signal.write_sim(1);
ESP32.delay_ms(2);
assert(pir.motion_events() == 1 and pir.detected() == true, "PIR 上升沿应计一次移动并锁存");
assert(pir.detected() == false, "锁存事件消费后应自动清除");
pir.signal.write_sim(0);
ESP32.delay_ms(2);
assert(pir.motion_events() == 1, "有效电平恢复不应重复计数");
pir.signal.write_sim(1);
ESP32.delay_ms(2);
assert(pir.motion_events() == 1, "去抖窗口内再次触发应被忽略");
ESP32.delay_ms(120);
pir.signal.write_sim(0);
ESP32.delay_ms(2);
pir.signal.write_sim(1);
ESP32.delay_ms(2);
assert(pir.motion_events() == 2 and len(pir_motions) == 2, "去抖窗口外应再次触发并回调");
pir.disable();
pir.signal.write_sim(0);
ESP32.delay_ms(2);
pir.signal.write_sim(1);
ESP32.delay_ms(2);
assert(pir.motion_events() == 2, "禁用后不应继续计数");
pir.enable();
pir.reset();
assert(pir.motion_events() == 0 and pir.last_detected_at() == nil, "reset 应清空计数与时间");
pir.close();
print("PIR 人体红外上升沿、去抖、回调与锁存轮询验证通过");

print("=== Phase 2 智能桌面管家组件测试全部通过 ===");
