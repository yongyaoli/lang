// ============================================================================
// 通用大模型智能问答驱动 (LLM.l — 纯 L 语言实现, OpenAI 兼容协议)
// 支持: DeepSeek / 阿里通义千问 / 智谱 GLM / 字节豆包 / Kimi / OpenAI / Ollama
// 特性:
//   1. 支持实时家居上下文注入 (室温/湿度/北京时间/日程摘要)
//   2. 支持对话滑窗记忆 (自动裁剪历史, 严格控制 ESP32 SRAM 占用)
//   3. 支持自然语言解析动作指令 (单次/每日/每周/每月):
//      [ACTION:ADD_SCHEDULE|HH:MM|事项|once/daily/weekly/monthly|day_rule]
//   4. 强大的中文自然语言日程解析 (支持“每月28号”、“每周一”、“晚上8点半”、“明天上午9点”等)
// ============================================================================

import "json";

// 主流大模型 API 预设配置表
let LLM_PRESETS = {
    "deepseek": {
        "name": "DeepSeek (深度求索)",
        "api_url": "https://api.deepseek.com/chat/completions",
        "model": "deepseek-chat"
    },
    "qwen": {
        "name": "阿里通义千问 (DashScope)",
        "api_url": "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions",
        "model": "qwen-plus"
    },
    "glm": {
        "name": "智谱 GLM (Flash 免费/高速)",
        "api_url": "https://open.bigmodel.cn/api/paas/v4/chat/completions",
        "model": "glm-4-flash"
    },
    "ollama": {
        "name": "局域网本地 Ollama",
        "api_url": "http://192.168.10.100:11434/v1/chat/completions",
        "model": "qwen2.5:7b"
    }
};

fn _pad2(n) {
    let v = floor(n);
    return (v < 10 ? "0" : "") + str(v);
}

fn _is_digit(ch) {
    return ch != nil and len(ch) == 1 and ch >= "0" and ch <= "9";
}

// 从字符串头部提取连续数字 (返回 {val, len} 或 nil)
fn _read_leading_int(s) {
    let n = 0;
    let i = 0;
    while i < len(s) {
        let ch = substr(s, i, 1);
        if not _is_digit(ch) { break; }
        n = n * 10 + floor(num(ch));
        i = i + 1;
    }
    if i == 0 { return nil; }
    return {"val": n, "len": i};
}

// 从字符串尾部提取连续数字 (返回 {val, start} 或 nil)
fn _read_trailing_int(s) {
    let end = len(s);
    let i = end;
    while i > 0 {
        let ch = substr(s, i - 1, 1);
        if not _is_digit(ch) { break; }
        i = i - 1;
    }
    if i == end { return nil; }
    let v = num(substr(s, i, end - i));
    if v == nil { return nil; }
    return {"val": floor(v), "start": i};
}

// 从回复文本中提取嵌入式管家动作指令:
// 格式: [ACTION:ADD_SCHEDULE|HH:MM|事件内容|once/daily/weekly/monthly|day_rule]
fn parse_butler_actions(reply_text) {
    let actions = [];
    if reply_text == nil or len(reply_text) == 0 { return actions; }

    let cursor = 0;
    let total_len = len(reply_text);
    while cursor < total_len {
        let rest = substr(reply_text, cursor);
        let start_idx = find(rest, "[ACTION:");
        if start_idx < 0 { break; }
        let after_tag = substr(rest, start_idx + 8);
        let end_idx = find(after_tag, "]");
        if end_idx < 0 { break; }

        let body = substr(after_tag, 0, end_idx);
        let parts = split(body, "|");
        if len(parts) >= 1 {
            let cmd = trim(parts[0]);
            if cmd == "ADD_SCHEDULE" and len(parts) >= 3 {
                actions.push({
                    "type": "ADD_SCHEDULE",
                    "time": trim(parts[1]),
                    "title": trim(parts[2]),
                    "repeat": len(parts) >= 4 ? trim(parts[3]) : "once",
                    "day_rule": len(parts) >= 5 ? trim(parts[4]) : ""
                });
            }
        }
        cursor = cursor + start_idx + 8 + end_idx + 1;
    }
    return actions;
}

// 从中文自然语言中提取 HH:MM 时刻 (支持 "20:30"、"8点半"、"晚上8点"、"下午3点15分")
// 返回 {time: "HH:MM", span: "原始匹配文本"} 或 nil
fn extract_cn_time(text) {
    if text == nil { return nil; }
    let t = replace(text, "：", ":");

    // 1. 优先匹配标准 HH:MM
    let colon = find(t, ":");
    if colon >= 1 and colon + 2 < len(t) {
        let left_num = _read_trailing_int(substr(t, 0, colon));
        let right_num = _read_leading_int(substr(t, colon + 1));
        if left_num != nil and right_num != nil {
            let h = left_num.val;
            let m = right_num.val;
            if (contains(t, "下午") or contains(t, "晚上") or contains(t, "傍晚")) and h >= 1 and h <= 11 {
                h = h + 12;
            }
            if h >= 0 and h <= 23 and m >= 0 and m <= 59 {
                let raw_span = substr(t, left_num.start, (colon - left_num.start) + 1 + right_num.len);
                return {"time": _pad2(h) + ":" + _pad2(m), "span": raw_span};
            }
        }
    }

    // 2. 匹配中文 "N点[半 | M分]"
    let dian = find(t, "点");
    if dian >= 1 {
        let left_num = _read_trailing_int(substr(t, 0, dian));
        if left_num != nil {
            let h = left_num.val;
            let m = 0;
            let after_dian = substr(t, dian + len("点"));
            let extra_len = len("点");
            if len(after_dian) >= len("半") and substr(after_dian, 0, len("半")) == "半" {
                m = 30;
                extra_len = extra_len + len("半");
            } else {
                let mn = _read_leading_int(after_dian);
                if mn != nil and mn.val >= 0 and mn.val <= 59 {
                    m = mn.val;
                    extra_len = extra_len + mn.len;
                    let after_m = substr(after_dian, mn.len);
                    if len(after_m) >= len("分") and substr(after_m, 0, len("分")) == "分" {
                        extra_len = extra_len + len("分");
                    }
                }
            }
            if (contains(t, "下午") or contains(t, "晚上") or contains(t, "傍晚")) and h >= 1 and h <= 11 {
                h = h + 12;
            }
            if h >= 0 and h <= 23 {
                let raw_span = substr(t, left_num.start, (dian - left_num.start) + extra_len);
                return {"time": _pad2(h) + ":" + _pad2(m), "span": raw_span};
            }
        }
    }
    return nil;
}

// 综合解析中文自然语言日程指令
// 支持复杂周期示例:
//   - "提醒我每个月最后一个周四 汇总报销" -> monthly, day_rule="L4",  time="09:00", title="汇总报销"
//   - "每月最后一天 18点 备份数据"        -> monthly, day_rule="L",   time="18:00", title="备份数据"
//   - "每月第一个周一 10点 部门例会"      -> monthly, day_rule="1W1", time="10:00", title="部门例会"
//   - "每个工作日 早上8点半 打卡"         -> workday, day_rule="",    time="08:30", title="打卡"
//   - "每周末 10点 大扫除"               -> weekend, day_rule="",    time="10:00", title="大扫除"
//   - "提醒我每月28号 计算个人账目"       -> monthly, day_rule="28",  time="09:00", title="计算个人账目"
//   - "每天晚上8点半提醒我吃药"           -> daily,   day_rule="",    time="20:30", title="吃药"
fn parse_cn_schedule_intent(question) {
    let q = trim(replace(str(question), "：", ":"));
    let repeat = "once";
    let day_rule = "";
    let matched_rule = false;
    let work = q;
    let wmap = [["一", "1"], ["二", "2"], ["三", "3"], ["四", "4"], ["五", "5"], ["六", "6"], ["日", "7"], ["天", "7"]];
    let m_prefixes = ["每个月", "每月"];
    let w_prefixes = ["星期", "礼拜", "周"];

    // 1. 最高优先级: “每个月最后一个周四 / 每月最后一周四 / 每月末周四” -> monthly + L4
    for let mi = 0; mi < len(m_prefixes) and not matched_rule; mi = mi + 1 {
        let mp = m_prefixes[mi];
        if contains(work, mp) {
            let last_keys = ["最后一个", "最后的", "最后", "月末", "月底"];
            for let li = 0; li < len(last_keys) and not matched_rule; li = li + 1 {
                let lk = last_keys[li];
                for let wi = 0; wi < len(w_prefixes) and not matched_rule; wi = wi + 1 {
                    let wp = w_prefixes[wi];
                    for let di = 0; di < len(wmap); di = di + 1 {
                        let pat = mp + lk + wp + wmap[di][0];
                        if contains(work, pat) {
                            repeat = "monthly";
                            day_rule = "L" + wmap[di][1];
                            matched_rule = true;
                            work = replace(work, pat, " ");
                            break;
                        }
                    }
                }
            }
        }
    }

    // 2. “每月最后一天 / 每个月最后一天 / 每月底 / 每月末” -> monthly + L
    if not matched_rule {
        let end_pats = ["每个月最后一天", "每月最后一天", "每个月底", "每月底", "每个月末", "每月末"];
        for let i = 0; i < len(end_pats); i = i + 1 {
            if contains(work, end_pats[i]) {
                repeat = "monthly";
                day_rule = "L";
                matched_rule = true;
                work = replace(work, end_pats[i], " ");
                break;
            }
        }
    }

    // 3. “每月第N个周X / 每个月第N个星期X” (N=1..5 或 一..五) -> monthly + NWX (如 1W1, 3W5)
    if not matched_rule {
        let nth_map = [["一", "1"], ["二", "2"], ["三", "3"], ["四", "4"], ["五", "5"], ["1", "1"], ["2", "2"], ["3", "3"], ["4", "4"], ["5", "5"]];
        for let mi = 0; mi < len(m_prefixes) and not matched_rule; mi = mi + 1 {
            let mp = m_prefixes[mi];
            if contains(work, mp + "第") {
                for let ni = 0; ni < len(nth_map) and not matched_rule; ni = ni + 1 {
                    let nk = nth_map[ni][0];
                    let nv = nth_map[ni][1];
                    for let wi = 0; wi < len(w_prefixes) and not matched_rule; wi = wi + 1 {
                        let wp = w_prefixes[wi];
                        for let di = 0; di < len(wmap); di = di + 1 {
                            let pat1 = mp + "第" + nk + "个" + wp + wmap[di][0];
                            let pat2 = mp + "第" + nk + wp + wmap[di][0];
                            if contains(work, pat1) {
                                repeat = "monthly"; day_rule = nv + "W" + wmap[di][1]; matched_rule = true;
                                work = replace(work, pat1, " "); break;
                            } else if contains(work, pat2) {
                                repeat = "monthly"; day_rule = nv + "W" + wmap[di][1]; matched_rule = true;
                                work = replace(work, pat2, " "); break;
                            }
                        }
                    }
                }
            }
        }
    }

    // 4. 识别“每月N号/日”或“每个月N号/日”
    if not matched_rule {
        let m_key = contains(work, "每个月") ? "每个月" : (contains(work, "每月") ? "每月" : "");
        if len(m_key) > 0 {
            let idx = find(work, m_key);
            let after = trim(substr(work, idx + len(m_key)));
            let d_info = _read_leading_int(after);
            if d_info != nil and d_info.val >= 1 and d_info.val <= 31 {
                repeat = "monthly";
                day_rule = str(d_info.val);
                matched_rule = true;
                let num_str = str(d_info.val);
                work = replace(work, m_key + num_str + "号", " ");
                work = replace(work, m_key + num_str + "日", " ");
                work = replace(work, m_key + " " + num_str + "号", " ");
                work = replace(work, m_key + " " + num_str + "日", " ");
                work = replace(work, m_key + num_str, " ");
            }
        }
    }

    // 5. 识别“每个工作日 / 工作日”与“每周末 / 每个周末”
    if not matched_rule and (contains(work, "每个工作日") or contains(work, "工作日")) {
        repeat = "workday"; matched_rule = true;
        work = replace(replace(work, "每个工作日", " "), "工作日", " ");
    }
    if not matched_rule and (contains(work, "每个周末") or contains(work, "每周末")) {
        repeat = "weekend"; matched_rule = true;
        work = replace(replace(work, "每个周末", " "), "每周末", " ");
    }

    // 6. 识别“每周一..日 / 每星期一..日”
    if not matched_rule {
        let w_key = contains(work, "每星期") ? "每星期" : (contains(work, "每礼拜") ? "每礼拜" : (contains(work, "每周") ? "每周" : ""));
        if len(w_key) > 0 {
            for let i = 0; i < len(wmap); i = i + 1 {
                let pat = w_key + wmap[i][0];
                if contains(work, pat) {
                    repeat = "weekly";
                    day_rule = wmap[i][1];
                    matched_rule = true;
                    work = replace(work, pat, " ");
                    break;
                }
            }
        }
    }

    // 7. 识别“每天 / 每日”
    if not matched_rule and (contains(work, "每天") or contains(work, "每日")) {
        repeat = "daily";
        matched_rule = true;
        work = replace(replace(work, "每天", " "), "每日", " ");
    }

    // 8. 识别“明天”
    if not matched_rule and contains(work, "明天") {
        let tmr = localtime(time() + 86400);
        repeat = "once";
        day_rule = str(tmr.year) + "-" + _pad2(tmr.month) + "-" + _pad2(tmr.day);
        matched_rule = true;
        work = replace(work, "明天", " ");
    }

    // 9. 提取具体时刻 (若已识别日期/周期但未写几点, 自动默认 09:00)
    let tm_info = extract_cn_time(work);
    let time_str = nil;
    if tm_info != nil {
        time_str = tm_info.time;
        work = replace(work, tm_info.span, " ");
    } else if matched_rule {
        time_str = "09:00";
    }

    // 如果既没有时间也没有日期周期规则, 说明不是创建日程意图
    if time_str == nil { return nil; }

    // 10. 清洗前缀与修饰词, 提取干净的待办标题
    let stop_words = [
        "请帮我", "帮我", "提醒我", "记一下", "记录一下", "添加日程", "新建日程", "创建日程",
        "添加待办", "新建待办", "创建待办", "定个闹钟", "设个闹钟", "设置提醒", "提醒",
        "早上", "上午", "中午", "下午", "傍晚", "晚上", "凌晨", "在", "去", "，", ","
    ];
    for let i = 0; i < len(stop_words); i = i + 1 {
        work = replace(work, stop_words[i], " ");
    }
    let clean_title = trim(work);
    if len(clean_title) == 0 { clean_title = "待办提醒"; }

    return {
        "type": "ADD_SCHEDULE",
        "time": time_str,
        "title": clean_title,
        "repeat": repeat,
        "day_rule": day_rule
    };
}

fn _format_rule_cn(repeat, day_rule) {
    let wn = {"1": "周一", "2": "周二", "3": "周三", "4": "周四", "5": "周五", "6": "周六", "7": "周日"};
    let dr = upper(trim(str(day_rule)));
    if repeat == "daily" { return "每天"; }
    if repeat == "workday" { return "每个工作日"; }
    if repeat == "weekend" { return "每周末"; }
    if repeat == "monthly" {
        if dr == "L" { return "每月最后一天"; }
        if len(dr) == 2 and substr(dr, 0, 1) == "L" {
            let w = wn[substr(dr, 1, 1)];
            return w != nil ? ("每月最后一个" + w) : "每月最后一周";
        }
        if len(dr) == 3 and substr(dr, 1, 1) == "W" {
            let w = wn[substr(dr, 2, 1)];
            return w != nil ? ("每月第" + substr(dr, 0, 1) + "个" + w) : "每月";
        }
        return "每月" + dr + "号";
    }
    if repeat == "weekly" {
        return "每" + (wn[dr] != nil ? wn[dr] : "周");
    }
    return len(dr) > 0 ? (dr + " ") : "单次 ";
}

// 本地离线智能管家兜底引擎 (无 API Key 时自动接管, 演示自然语言感知与日程联动)
fn offline_smart_reply(question, live_context) {
    let q = trim(question);
    let actions = [];

    // 1. 识别日程/提醒/待办/闹钟意图 (支持每月最后周四/第N周几/工作日/周末/每月N号等)
    if contains(q, "提醒") or contains(q, "日程") or contains(q, "闹钟") or contains(q, "待办") or contains(q, "每月") or contains(q, "每个月") or contains(q, "每周") or contains(q, "工作日") or contains(q, "每周末") {
        let intent = parse_cn_schedule_intent(q);
        if intent != nil {
            actions.push(intent);
            let rule_cn = _format_rule_cn(intent.repeat, intent.day_rule);
            return {
                "ok": true,
                "mode": "offline",
                "reply": "好的，已为您创建待办提醒：" + rule_cn + " " + intent.time + "「" + intent.title + "」。到点我会通过蜂鸣器和看板提醒您！",
                "actions": actions
            };
        }
    }

    // 2. 查询环境温湿度
    if contains(q, "温度") or contains(q, "湿度") or contains(q, "舒服") or contains(q, "热") or contains(q, "冷") {
        return {
            "ok": true,
            "mode": "offline",
            "reply": "【离线管家播报】根据板端传感器实时数据：\n" + live_context + "\n（提示：在「管家设置」中填入 DeepSeek / 通义千问等 API Key 后即可开启完整 AI 大模型深度对话。）",
            "actions": actions
        };
    }

    // 3. 查询时间
    if contains(q, "几点") or contains(q, "时间") or contains(q, "日期") {
        return {
            "ok": true,
            "mode": "offline",
            "reply": "当前设备北京时间：" + datetime() + "。您可以对我说「提醒我每月28号 计算个人账目」或「每天20:00喝水」直接创建提醒。",
            "actions": actions
        };
    }

    return {
        "ok": true,
        "mode": "offline",
        "reply": "您好！我是 ESP32-S3 智能桌面管家（当前处于离线演示模式）。\n我可以帮您：① 播报室内温湿度（问“家里温度怎么样”）；② 创建各类日程提醒（如“提醒我每月28号 计算个人账目”、“每周一10点开会”、“晚上8点半吃药”）。\n如需全功能智能问答，请在「管家设置」中填入大模型 API Key。",
        "actions": actions
    };
}

// 创建大模型客户端对象
fn create_llm(cfg) {
    if cfg == nil { cfg = {}; }

    let default_sys = "你是驻留在用户家中的 ESP32-S3 智能家居桌面管家（L-Butler），回答简洁温暖、贴近生活，控制在 180 字以内。" +
                      "如果用户要求创建日程/待办/闹钟/提醒，请先友好确认，并在回复末尾附加标准动作标签：" +
                      "[ACTION:ADD_SCHEDULE|HH:MM|提醒事项|repeat|day_rule]。" +
                      "规则：HH:MM 为 24 小时制(未提几点默认 09:00)；repeat 只能是 once/daily/workday/weekend/weekly/monthly；" +
                      "monthly 的 day_rule 支持：几号(如 28)、月末最后一天(L)、每月最后一个周几(L1~L7，如 L4=每月最后一个周四)、每月第N个周几(1W1~5W7，如 1W1=每月第一个周一)；" +
                      "weekly 填 1~7(1=周一,7=周日)；once 可填 YYYY-MM-DD 或留空；daily/workday/weekend 留空。";

    let client = {
        "api_url": cfg.api_url != nil ? cfg.api_url : LLM_PRESETS.deepseek.api_url,
        "api_key": cfg.api_key != nil ? cfg.api_key : "",
        "model": cfg.model != nil ? cfg.model : LLM_PRESETS.deepseek.model,
        "system_prompt": cfg.system_prompt != nil ? cfg.system_prompt : default_sys,
        "max_history": cfg.max_history != nil ? cfg.max_history : 6,
        "timeout_ms": cfg.timeout_ms != nil ? cfg.timeout_ms : 25000,
        "live_context": "",
        "history": [],

        // 更新大模型连接配置
        "configure": fn(new_cfg) {
            if new_cfg == nil { return self; }
            if new_cfg.api_url != nil { self.api_url = trim(str(new_cfg.api_url)); }
            if new_cfg.api_key != nil { self.api_key = trim(str(new_cfg.api_key)); }
            if new_cfg.model != nil { self.model = trim(str(new_cfg.model)); }
            if new_cfg.system_prompt != nil and len(trim(str(new_cfg.system_prompt))) > 0 {
                self.system_prompt = str(new_cfg.system_prompt);
            }
            if new_cfg.timeout_ms != nil { self.timeout_ms = new_cfg.timeout_ms; }
            return self;
        },

        // 注入实时环境与日程上下文 (每次提问自动附带给 AI)
        "set_context": fn(ctx_text) {
            self.live_context = ctx_text != nil ? str(ctx_text) : "";
            return self;
        },

        // 清空对话历史
        "clear_history": fn() {
            self.history = [];
            return self;
        },

        // 发起一次智能问答
        // 返回: {ok, reply, mode, actions, error}
        "ask": fn(question) {
            let q = trim(str(question));
            if len(q) == 0 {
                return {"ok": false, "reply": "", "mode": "none", "actions": [], "error": "问题不能为空"};
            }

            // 若未配置 API Key 且不是本地 Ollama, 自动切换至离线演示模式
            let is_ollama = contains(self.api_url, "11434");
            if (self.api_key == nil or len(trim(self.api_key)) == 0) and not is_ollama {
                return offline_smart_reply(q, self.live_context);
            }

            // 构造完整系统提示词 (基础人设 + 实时居家传感器与日程上下文)
            let full_sys = self.system_prompt;
            if len(self.live_context) > 0 {
                full_sys = full_sys + "\n\n【当前设备实时状态】\n" + self.live_context;
            }

            let messages = [{"role": "system", "content": full_sys}];
            for let i = 0; i < len(self.history); i = i + 1 {
                messages.push(self.history[i]);
            }
            messages.push({"role": "user", "content": q});

            let req_body = JSON.stringify({
                "model": self.model,
                "messages": messages,
                "temperature": 0.7,
                "max_tokens": 360
            });

            let headers = {
                "Content-Type": "application/json"
            };
            if len(trim(self.api_key)) > 0 {
                headers["Authorization"] = "Bearer " + trim(self.api_key);
            }

            let resp = http_post(self.api_url, req_body, headers, self.timeout_ms);
            if not resp.ok {
                let err_detail = resp.error != nil ? str(resp.error) : ("HTTP " + str(resp.status));
                if resp.body != nil and len(resp.body) > 0 {
                    let preview = len(resp.body) > 160 ? substr(resp.body, 0, 160) : resp.body;
                    err_detail = err_detail + " - " + preview;
                }
                return {"ok": false, "reply": "", "mode": "online", "actions": [], "error": err_detail};
            }

            // 解析 OpenAI 兼容响应 JSON
            let parsed = nil;
            try {
                parsed = JSON.parse(resp.body);
            } catch (e) {
                return {"ok": false, "reply": "", "mode": "online", "actions": [], "error": "解析大模型响应 JSON 失败: " + str(e)};
            }

            if parsed == nil or parsed.choices == nil or len(parsed.choices) == 0 {
                return {"ok": false, "reply": "", "mode": "online", "actions": [], "error": "大模型未返回有效 choices 字段"};
            }

            let msg = parsed.choices[0].message;
            let reply_text = (msg != nil and msg.content != nil) ? str(msg.content) : "";

            // 维护对话滑窗历史 (最多保留 max_history 轮 = max_history * 2 条消息)
            self.history.push({"role": "user", "content": q});
            self.history.push({"role": "assistant", "content": reply_text});
            let max_msgs = self.max_history * 2;
            while len(self.history) > max_msgs {
                let trimmed = [];
                for let k = 2; k < len(self.history); k = k + 1 {
                    trimmed.push(self.history[k]);
                }
                self.history = trimmed;
            }

            // 解析动作指令 (若在线大模型漏附标签但用户确实说了提醒语句, 本地意图兜底补全)
            let actions = parse_butler_actions(reply_text);
            if len(actions) == 0 and (contains(q, "提醒") or contains(q, "待办") or contains(q, "闹钟")) {
                let fallback_act = parse_cn_schedule_intent(q);
                if fallback_act != nil { actions.push(fallback_act); }
            }

            let clean_reply = reply_text;
            let tag_pos = find(clean_reply, "[ACTION:");
            if tag_pos >= 0 {
                clean_reply = trim(substr(clean_reply, 0, tag_pos));
            }

            return {
                "ok": true,
                "mode": "online",
                "reply": clean_reply,
                "raw_reply": reply_text,
                "actions": actions,
                "error": nil
            };
        }
    };

    return client;
}

// 导出模块接口
let presets = LLM_PRESETS;
let parse_actions = parse_butler_actions;
let parse_schedule = parse_cn_schedule_intent;
let create = create_llm;
let new = create_llm;
let LLM = create_llm;
