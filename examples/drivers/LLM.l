// ============================================================================
// 通用大模型智能问答驱动 (LLM.l — 纯 L 语言实现, OpenAI 兼容协议)
// 支持: DeepSeek / 阿里通义千问 / 智谱 GLM / 字节豆包 / Kimi / OpenAI / Ollama
// 特性:
//   1. 支持实时家居上下文注入 (室温/湿度/北京时间/日程摘要)
//   2. 支持对话滑窗记忆 (自动裁剪历史, 严格控制 ESP32 SRAM 占用)
//   3. 支持自然语言解析动作指令 (如 [ACTION:ADD_SCHEDULE|20:00|吃药])
//   4. 未配置 API Key 时自动降级为本地离线智能管家应答引擎, 零门槛开箱体验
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

// 从回复文本中提取嵌入式管家动作指令: [ACTION:ADD_SCHEDULE|HH:MM|事件内容]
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
                    "repeat": len(parts) >= 4 ? trim(parts[3]) : "once"
                });
            }
        }
        cursor = cursor + start_idx + 8 + end_idx + 1;
    }
    return actions;
}

// 从用户输入中简易提取 "HH:MM" 格式时间 (用于无 Key 本地离线仿真引擎)
fn extract_hhmm(text) {
    if text == nil { return nil; }
    let t = replace(text, "：", ":");
    let colon = find(t, ":");
    if colon < 1 or colon + 2 >= len(t) { return nil; }
    let h_start = colon - 2;
    if h_start < 0 { h_start = 0; }
    let h_str = trim(substr(t, h_start, colon - h_start));
    if len(h_str) == 2 {
        let c0 = substr(h_str, 0, 1);
        if c0 < "0" or c0 > "9" { h_str = substr(h_str, 1, 1); }
    }
    let m_str = substr(t, colon + 1, 2);
    let h = num(h_str);
    let m = num(m_str);
    if h == nil or m == nil { return nil; }
    if h < 0 or h > 23 or m < 0 or m > 59 { return nil; }
    let hs = (h < 10 ? "0" : "") + str(floor(h));
    let ms = (m < 10 ? "0" : "") + str(floor(m));
    return hs + ":" + ms;
}

// 本地离线智能管家兜底引擎 (无 API Key 时自动接管, 演示自然语言感知与日程联动)
fn offline_smart_reply(question, live_context) {
    let q = trim(question);
    let actions = [];

    // 1. 识别“提醒我 HH:MM 做某事”
    if contains(q, "提醒") or contains(q, "日程") or contains(q, "闹钟") {
        let tm = extract_hhmm(q);
        if tm != nil {
            let title = replace(q, "：", ":");
            let p = find(title, tm);
            if p >= 0 {
                title = trim(substr(title, p + len(tm)));
            }
            title = replace(title, "提醒我", "");
            title = replace(title, "帮我", "");
            title = trim(title);
            if len(title) == 0 { title = "语音/文字待办提醒"; }
            let rep = contains(q, "每天") ? "daily" : "once";
            actions.push({"type": "ADD_SCHEDULE", "time": tm, "title": title, "repeat": rep});
            return {
                "ok": true,
                "mode": "offline",
                "reply": "好的，已为您创建" + (rep == "daily" ? "每日" : "单次") + "提醒：" + tm + "「" + title + "」。到点我会通过蜂鸣器和看板提醒您！",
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
            "reply": "当前设备北京时间：" + datetime() + "。您可以对我说「提醒我 20:30 吃药」直接创建提醒。",
            "actions": actions
        };
    }

    return {
        "ok": true,
        "mode": "offline",
        "reply": "您好！我是 ESP32-S3 智能桌面管家（当前处于离线演示模式）。\n我可以帮您：① 播报室内温湿度（问“家里温度怎么样”）；② 创建日程提醒（说“提醒我 20:00 喝水”）。\n如需全功能智能问答，请在「管家设置」中填入大模型 API Key。",
        "actions": actions
    };
}

// 创建大模型客户端对象
fn create_llm(cfg) {
    if cfg == nil { cfg = {}; }

    let default_sys = "你是驻留在用户家中的 ESP32-S3 智能家居桌面管家（L-Butler），回答简洁温暖、贴近生活，控制在 180 字以内。" +
                      "如果用户要求创建日程/闹钟/提醒，请先自然回复，并在回复末尾附加标准动作标签：" +
                      "[ACTION:ADD_SCHEDULE|HH:MM|提醒事项|once或daily]，时间必须是 24 小时制 HH:MM。";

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
                // 丢弃最早的一轮对话 (2 条)
                let trimmed = [];
                for let k = 2; k < len(self.history); k = k + 1 {
                    trimmed.push(self.history[k]);
                }
                self.history = trimmed;
            }

            // 解析动作指令并清理回复中的原始标签
            let actions = parse_butler_actions(reply_text);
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
let create = create_llm;
let new = create_llm;
let LLM = create_llm;
