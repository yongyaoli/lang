// ============================================================================
// 持久化日程提醒与闹钟调度引擎 (Scheduler.l — 纯 L 语言实现)
// 依赖: VFS (/flash/schedules.json) + JSON + 北京时间 localtime()
// 支持丰富周期规则:
//   - "once"    : 单次提醒 (day_rule 可空或指定 "YYYY-MM-DD")
//   - "daily"   : 每天重复
//   - "workday" : 每个工作日 (周一至周五)
//   - "weekend" : 每周末 (周六、周日)
//   - "weekly"  : 每周重复 (day_rule = "1".."7", 1=周一 .. 7=周日)
//   - "monthly" : 每月复杂规则:
//                 * "1".."31"   -> 每月 N 号 (如 "28" = 每月28号)
//                 * "L"         -> 每月最后一天
//                 * "L1".."L7"  -> 每月最后一个周几 (如 "L4" = 每月最后一个周四)
//                 * "1W1".."5W7"-> 每月第 N 个周几 (如 "1W1" = 每月第一个周一)
// ============================================================================

import "fs";
import "json";

// 补齐 2 位数字字符串 (如 8 -> "08")
fn pad2(n) {
    let v = floor(n);
    return (v < 10 ? "0" : "") + str(v);
}

// 计算某年某月的总天数 (含闰年精确判断)
fn days_in_month(year, month) {
    if month == 2 {
        let is_leap = ((year % 4 == 0) and (year % 100 != 0)) or (year % 400 == 0);
        return is_leap ? 29 : 28;
    }
    if month == 4 or month == 6 or month == 9 or month == 11 {
        return 30;
    }
    return 31;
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

// 校验 monthly 的 day_rule 是否合法 ("1".."31" / "L" / "L1".."L7" / "1W1".."5W7")
fn validate_monthly_rule(raw) {
    let dr = upper(trim(str(raw)));
    if dr == "L" { return "L"; }
    // L1..L7: 每月最后一个周一..周日
    if len(dr) == 2 and substr(dr, 0, 1) == "L" {
        let w = num(substr(dr, 1, 1));
        if w != nil and floor(w) >= 1 and floor(w) <= 7 {
            return "L" + str(floor(w));
        }
        return nil;
    }
    // 1W1..5W7: 每月第 N 个周一..周日
    if len(dr) == 3 and substr(dr, 1, 1) == "W" {
        let nth = num(substr(dr, 0, 1));
        let w = num(substr(dr, 2, 1));
        if nth != nil and w != nil and floor(nth) >= 1 and floor(nth) <= 5 and floor(w) >= 1 and floor(w) <= 7 {
            return str(floor(nth)) + "W" + str(floor(w));
        }
        return nil;
    }
    // 1..31: 每月几号
    let d_num = num(dr);
    if d_num != nil and floor(d_num) >= 1 and floor(d_num) <= 31 {
        return str(floor(d_num));
    }
    return nil;
}

// 格式化日程重复规则的可读中文描述
fn format_repeat_label(repeat, day_rule) {
    let wnames = {"1": "周一", "2": "周二", "3": "周三", "4": "周四", "5": "周五", "6": "周六", "7": "周日"};
    let dr = day_rule != nil ? upper(trim(str(day_rule))) : "";
    if repeat == "daily" { return "每天"; }
    if repeat == "workday" { return "每个工作日"; }
    if repeat == "weekend" { return "每周末"; }
    if repeat == "weekly" {
        let wn = wnames[dr];
        return wn != nil ? ("每" + wn) : "每周";
    }
    if repeat == "monthly" {
        if dr == "L" { return "每月最后一天"; }
        if len(dr) == 2 and substr(dr, 0, 1) == "L" {
            let wn = wnames[substr(dr, 1, 1)];
            return wn != nil ? ("每月最后一个" + wn) : "每月最后一周";
        }
        if len(dr) == 3 and substr(dr, 1, 1) == "W" {
            let nth = substr(dr, 0, 1);
            let wn = wnames[substr(dr, 2, 1)];
            return wn != nil ? ("每月第" + nth + "个" + wn) : "每月";
        }
        return len(dr) > 0 ? ("每月" + dr + "号") : "每月";
    }
    return len(dr) > 0 ? (dr + " 单次") : "单次";
}

// 判断给定本地时间 lt 是否命中日程的日期规则
fn matches_day_rule(it, lt, cur_date) {
    let rep = it.repeat;
    let dr = it.day_rule != nil ? upper(trim(str(it.day_rule))) : "";
    // C/localtime weekday: 0=周日, 1=周一..6=周六 -> 统一映射为 1..7 (7=周日)
    let cur_wd = lt.weekday == 0 ? 7 : lt.weekday;

    if rep == "daily" { return true; }
    if rep == "workday" { return cur_wd >= 1 and cur_wd <= 5; }
    if rep == "weekend" { return cur_wd == 6 or cur_wd == 7; }
    if rep == "weekly" {
        if len(dr) == 0 { return true; }
        let target_wd = num(dr);
        return target_wd != nil and floor(target_wd) == cur_wd;
    }
    if rep == "monthly" {
        if len(dr) == 0 { return true; }
        let dim = days_in_month(lt.year, lt.month);
        if dr == "L" {
            return lt.day == dim;
        }
        if len(dr) == 2 and substr(dr, 0, 1) == "L" {
            let tw = num(substr(dr, 1, 1));
            // 某天是当月最后一个周 X <=> 当天是周 X 且加 7 天超过本月总天数
            return tw != nil and cur_wd == floor(tw) and (lt.day + 7 > dim);
        }
        if len(dr) == 3 and substr(dr, 1, 1) == "W" {
            let nth = num(substr(dr, 0, 1));
            let tw = num(substr(dr, 2, 1));
            let cur_nth = floor((lt.day - 1) / 7) + 1;
            return nth != nil and tw != nil and cur_wd == floor(tw) and cur_nth == floor(nth);
        }
        let target_day = num(dr);
        return target_day != nil and floor(target_day) == lt.day;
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
                                if it.id != nil and it.id > max_id { max_id = it.id; }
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

        "save": fn() {
            try {
                FS.write(self.path, JSON.stringify(self.items));
                return true;
            } catch (e) {
                print("[Scheduler] 保存日程失败:", e);
                return false;
            }
        },

        // 新增一条日程
        "add": fn(time_str, title, repeat, day_rule) {
            let norm_t = normalize_hhmm(time_str);
            if norm_t == nil {
                throw "时间格式错误, 请使用 24 小时制 HH:MM (例如 09:00 或 20:00)";
            }
            let clean_title = trim(str(title));
            if len(clean_title) == 0 {
                throw "日程标题不能为空";
            }
            if repeat != "daily" and repeat != "weekly" and repeat != "monthly" and repeat != "workday" and repeat != "weekend" {
                repeat = "once";
            }
            let dr = day_rule != nil ? trim(str(day_rule)) : "";
            if repeat == "monthly" {
                let valid_mr = validate_monthly_rule(dr);
                if valid_mr == nil {
                    throw "每月规则无效 (支持 1~31 / L / L1~L7 / 1W1~5W7, 如 L4 表示每月最后一个周四)";
                }
                dr = valid_mr;
            } else if repeat == "weekly" {
                let w_num = num(dr);
                if w_num == nil or floor(w_num) < 1 or floor(w_num) > 7 {
                    throw "每周重复的星期必须在 1~7 之间 (1=周一, 7=周日)";
                }
                dr = str(floor(w_num));
            } else if repeat == "workday" or repeat == "weekend" or repeat == "daily" {
                dr = "";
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

        "remove": fn(target_id) {
            let new_items = [];
            let found = false;
            for let i = 0; i < len(self.items); i = i + 1 {
                if self.items[i].id == target_id { found = true; } else { new_items.push(self.items[i]); }
            }
            if found { self.items = new_items; self.save(); }
            return found;
        },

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

        "list": fn() { return self.items; },

        "summary_text": fn() {
            if len(self.items) == 0 { return "暂无日程提醒"; }
            let lines = [];
            for let i = 0; i < len(self.items); i = i + 1 {
                let it = self.items[i];
                let st = it.enabled ? "已开启" : "已暂停";
                let rep_lbl = format_repeat_label(it.repeat, it.day_rule);
                lines.push("- " + rep_lbl + " " + it.time + " [" + st + "] " + it.title);
            }
            return join(lines, "\n");
        },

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
                    if it.repeat == "once" { it.enabled = false; }
                    changed = true;
                    self.last_fired_item = it;
                    fired.push(it);
                    if on_fire_cb != nil {
                        try { on_fire_cb(it); } catch (e) { print("[Scheduler] 提醒回调执行异常:", e); }
                    }
                }
            }
            if changed { self.save(); }
            return fired;
        }
    };

    sched.load();
    return sched;
}

let format_repeat = format_repeat_label;
let create = create_scheduler;
let new = create_scheduler;
let Scheduler = create_scheduler;
