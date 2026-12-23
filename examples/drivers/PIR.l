// ============================================================================
// PIR 人体红外移动传感器驱动 (纯 L 语言实现)
// 适用硬件: HC-SR501 / AM312 等数字输出 PIR 模块 (OUT 接 GPIO)
// 适用平台: ESP32 真实 GPIO 中断 / PC 宿主 write_sim() 离线仿真
// 特性:
//   1. 上升沿/下降沿统一分发, 支持高电平有效与低电平有效模块
//   2. 可配置去抖窗口, 避免同一人连续触发导致重复告警
//   3. 同时提供「边沿回调」与「轮询锁存 detected()」两种消费方式
//   4. wait_for_motion() 便于主循环中阻塞等待一次有效移动
// ============================================================================

fn create_pir(signal_pin, opts) {
    if signal_pin == nil { signal_pin = 4; }
    if opts == nil { opts = {}; }

    let is_hw = ESP32.info().is_hardware;
    let signal = Pin(signal_pin, "in");

    let dev = {
        "signal": signal,
        "pin": signal_pin,
        "is_hardware": is_hw,
        "active_high": opts.active_high == nil ? true : (opts.active_high == true),
        "debounce_ms": opts.debounce_ms == nil ? 1500 : opts.debounce_ms,
        "enabled": true,
        "callback": nil,
        "motion_count": 0,
        "latched": false,
        "last_motion_ms": -1,

        // 内部边沿处理: 只在有效电平且去抖窗口外记为一次移动
        "_handle_edge": fn(level) {
            if !self.enabled { return; }
            let active = self.active_high ? (level == 1) : (level == 0);
            if !active { return; }

            let now = ESP32.ticks_ms();
            if self.last_motion_ms >= 0 and (now - self.last_motion_ms) < self.debounce_ms {
                return;
            }
            self.last_motion_ms = now;
            self.motion_count = self.motion_count + 1;
            self.latched = true;

            if self.callback != nil {
                try { self.callback(self.motion_count, now); } catch (e) {
                    print("[PIR] 移动回调执行异常:", e);
                }
            }
        },

        // 读取当前电平并按有效极性归一化为布尔值
        "read": fn() {
            let v = self.signal.read();
            return self.active_high ? (v == 1) : (v == 0);
        },

        // 轮询消费一次锁存的移动事件 (读取后自动清除)
        "detected": fn() {
            let hit = self.latched;
            self.latched = false;
            return hit;
        },

        // 当前是否锁存了未消费的移动事件, 不清除
        "has_event": fn() { return self.latched; },

        "motion_events": fn() { return self.motion_count; },

        "last_detected_at": fn() {
            if self.last_motion_ms < 0 { return nil; }
            return self.last_motion_ms;
        },

        // 注册移动回调: fn(total_count, ticks_ms)
        "on_motion": fn(cb) {
            self.callback = cb;
            return self;
        },

        "clear_callback": fn() {
            self.callback = nil;
            return self;
        },

        "set_debounce": fn(ms) {
            if ms != nil and ms >= 0 { self.debounce_ms = ms; }
            return self;
        },

        "enable": fn() {
            self.enabled = true;
            return self;
        },

        "disable": fn() {
            self.enabled = false;
            return self;
        },

        "reset": fn() {
            self.motion_count = 0;
            self.latched = false;
            self.last_motion_ms = -1;
            return self;
        },

        // 阻塞等待一次移动, 返回 true/false (每 10ms 轮询一次)
        "wait_for_motion": fn(timeout_ms) {
            if timeout_ms == nil { timeout_ms = 5000; }
            let waited = 0;
            while waited < timeout_ms {
                if self.detected() { return true; }
                ESP32.delay_ms(10);
                waited = waited + 10;
            }
            return false;
        },

        // 注销 GPIO 中断, 释放引脚监听
        "close": fn() {
            try { self.signal.irq(nil); } catch (e) {}
            self.enabled = false;
            return self;
        }
    };

    // 统一监听电平变化, 由 active_high 决定是否计入移动
    signal.irq(fn(level) { dev._handle_edge(level); }, "change");
    return dev;
}

// 导出标准模块接口
let create = create_pir;
let new = create_pir;
let PIR = create_pir;
let MotionSensor = create_pir;
