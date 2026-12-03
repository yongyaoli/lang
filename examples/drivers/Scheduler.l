// ============================================================================
// 持久化日程提醒与闹钟调度引擎 (Scheduler.l — 纯 L 语言实现)
// 依赖: VFS (/flash/schedules.json) + JSON + 北京时间 localtime()
// 功能:
//   1. 增删改查日程并自动持久化至 /flash/schedules.json (掉电不丢失)
//   2. 支持 4 种周期规则:
//      - "once"    : 单次提醒 (day_rule 可空或指定 "YYYY-MM-DD")
//      - "daily"   : 每天重复
//      - "weekly"  : 每周重复 (day_rule = "1".."7", 1=周一 .. 7=周日)
//      - "monthly" : 每月重复 (day_rule = "1".."31", 如 "28" 表示每月 28 号)
//   3. 精确到分钟的触发防重入控制 (同一分钟绝不重复响铃)
//   4. 生成供大模型阅读的中文日程摘要文本
// ============================================================================

import "fs";
import "json";

// 补齐 2 位数字字符串 (如 8 -> "08")
fn pad2(n) {
    let v = floor(n);
    return (v < 10 ? "0" : "") + str(v);
}

// 校验并规范化 "HH:MM" 时间格式, 非法返回 nil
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

// 格式化日程重复规则的可读中文描述
fn format_repeat_label(repeat, day_rule) {
    let dr = day_rule != nil ? trim(str(day_rule)) : "";
    if repeat == "daily" { return "每天"; }
    if repeat == "monthly" {
        return len(dr) > 0 ? ("每月" + dr + "号") : "每月";
    }
    if repeat == "weekly" {
        let wnames = {"1": "周一", "2": "周二", "3": "周三", "4": "周四", "5": "周五", "6": "周六", "7": "周日"};
        let wn = wnames[dr];
        return wn != nil ? ("每" + wn) : "每周";
    }
    return len(dr) > 0 ? (dr + " 单次") : "单次";
}

// 判断给定本地时间 lt 是否命中日程的日期规则
fn matches_day_rule(it, lt, cur_date) {
    let rep = it.repeat;
    let dr = it.day_rule != nil ? trim(str(it.day_rule)) : "";

    if rep == "daily" { return true; }
    if rep == "monthly" {
        if len(dr) == 0 { return true; }
        let target_day = num(dr);
        if target_day == nil { return false; }
        return floor(target_day) == lt.day;
    }
    if rep == "weekly" {
        if len(dr) == 0 { return true; }
        let target_wd = num(dr);
        if target_wd == nil { return false; }
        // C/localtime 中 weekday: 0=周日, 1=周一 .. 6=周六; 统一映射为 1..7 (7=周日)
        let cur_wd = lt.weekday == 0 ? 7 : lt.weekday;
        return floor(target_wd) == cur_wd;
    }
    // once 单次提醒: 若指定了 YYYY-MM-DD 则需精确匹配当天
    if len(dr) > 0 {
        return dr == cur_date;
    }
    return true;
}

fn create_scheduler(storage_path) {
    if storage_path == nil or len(trim(storage_path)) == 0 {
        storage_path = "/flash/schedules.json";
    }

    let sched = {
        "path": storage_path,
        "items": [],
        "next_id": 1,
        "last_fired_item": nil,

        // 从持久化文件加载日程
        "load": fn() {
            if FS.exists(self.path) {
                try {
                    let raw = FS.read(self.path);
                    if raw != nil and len(trim(raw)) > 0 {
                        let parsed = JSON.parse(raw);
                        if type(parsed) == "array" {
                            self.items = parsed;
                            let max_id = 0;
                            for let i = 0; i < len(self.items); i = i + 1 {
                                let it = self.items[i];
                                if it.day_rule == nil { it.day_rule = ""; }
                                if it.id != nil and it.id > max_id {
                                    max_id = it.id;
                                }
                            }
                            self.next_id = max_id + 1;
                        }
                    }
                } catch (e) {
                    print("[Scheduler] 读取日程文件失败, 已重置为空列表:", e);
                    self.items = [];
                }
            }
            return self;
        },

        // 持久化保存到 /flash
        "save": fn() {
            try {
                FS.write(self.path, JSON.stringify(self.items));
                return true;
            } catch (e) {
                print("[Scheduler] 保存日程失败:", e);
                return false;
            }
        },

        // 新增一条日程:
        //   repeat: "once" / "daily" / "weekly" / "monthly"
        //   day_rule (可选): monthly 填 "1".."31"; weekly 填 "1".."7"; once 可填 "YYYY-MM-DD"
        "add": fn(time_str, title, repeat, day_rule) {
            let norm_t = normalize_hhmm(time_str);
            if norm_t == nil {
                throw "时间格式错误, 请使用 24 小时制 HH:MM (例如 09:00 或 20:00)";
            }
            let clean_title = trim(str(title));
            if len(clean_title) == 0 {
                throw "日程标题不能为空";
            }
            if repeat != "daily" and repeat != "weekly" and repeat != "monthly" {
                repeat = "once";
            }
            let dr = day_rule != nil ? trim(str(day_rule)) : "";
            if repeat == "monthly" {
                let d_num = num(dr);
                if d_num == nil or floor(d_num) < 1 or floor(d_num) > 31 {
                    throw "每月重复的日期必须在 1~31 之间";
                }
                dr = str(floor(d_num));
            } else if repeat == "weekly" {
                let w_num = num(dr);
                if w_num == nil or floor(w_num) < 1 or floor(w_num) > 7 {
                    throw "每周重复的星期必须在 1~7 之间 (1=周一, 7=周日)";
                }
                dr = str(floor(w_num));
            }

            let item = {
                "id": self.next_id,
                "time": norm_t,
                "title": clean_title,
                "repeat": repeat,
                "day_rule": dr,
                "enabled": true,
                "last_fired": ""
            };
            self.next_id = self.next_id + 1;
            self.items.push(item);
            self.save();
            return item;
        },

        // 按 ID 删除日程
        "remove": fn(target_id) {
            let new_items = [];
            let found = false;
            for let i = 0; i < len(self.items); i = i + 1 {
                if self.items[i].id == target_id {
                    found = true;
                } else {
                    new_items.push(self.items[i]);
                }
            }
            if found {
                self.items = new_items;
                self.save();
            }
            return found;
        },

        // 按 ID 切换启用/暂停状态
        "toggle": fn(target_id) {
            for let i = 0; i < len(self.items); i = i + 1 {
                if self.items[i].id == target_id {
                    self.items[i].enabled = !self.items[i].enabled;
                    self.save();
                    return self.items[i];
                }
            }
            return nil;
        },

        // 返回所有日程数组
        "list": fn() {
            return self.items;
        },

        // 生成供 AI 大模型阅读的中文日程摘要
        "summary_text": fn() {
            if len(self.items) == 0 {
                return "暂无日程提醒";
            }
            let lines = [];
            for let i = 0; i < len(self.items); i = i + 1 {
                let it = self.items[i];
                let st = it.enabled ? "已开启" : "已暂停";
                let rep_lbl = format_repeat_label(it.repeat, it.day_rule);
                lines.push("- " + rep_lbl + " " + it.time + " [" + st + "] " + it.title);
            }
            return join(lines, "\n");
        },

        // 按指定时间戳 (缺省为当前系统时间) 检查到点日程并触发回调
        // 返回本次触发的日程数组
        "tick": fn(on_fire_cb, now_ts) {
            let lt = now_ts != nil ? localtime(now_ts) : localtime();
            let cur_date = str(lt.year) + "-" + pad2(lt.month) + "-" + pad2(lt.day);
            let cur_hhmm = pad2(lt.hour) + ":" + pad2(lt.minute);
            let fire_key = cur_date + " " + cur_hhmm;

            let fired = [];
            let changed = false;

            for let i = 0; i < len(self.items); i = i + 1 {
                let it = self.items[i];
                if it.enabled and it.time == cur_hhmm and it.last_fired != fire_key and matches_day_rule(it, lt, cur_date) {
                    it.last_fired = fire_key;
                    if it.repeat == "once" {
                        it.enabled = false; // 单次提醒触发后自动关闭
                    }
                    changed = true;
                    self.last_fired_item = it;
                    fired.push(it);
                    if on_fire_cb != nil {
                        try {
                            on_fire_cb(it);
                        } catch (e) {
                            print("[Scheduler] 提醒回调执行异常:", e);
                        }
                    }
                }
            }

            if changed {
                self.save();
            }
            return fired;
        }
    };

    sched.load();
    return sched;
}

// 导出模块接口
let format_repeat = format_repeat_label;
let create = create_scheduler;
let new = create_scheduler;
let Scheduler = create_scheduler;
