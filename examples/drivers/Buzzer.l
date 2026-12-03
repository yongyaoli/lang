// ============================================================================
// 无源蜂鸣器驱动与提示音/旋律播放器 (纯 L 语言实现, 基于 PWM / LEDC)
// 适用于 ESP32 / ESP32-S3 日程闹钟提醒、环境超限告警与按键交互反馈
// ============================================================================

// 标准十二平均律音阶频率表 (Hz)
let BUZZER_NOTES = {
    "C4": 262, "D4": 294, "E4": 330, "F4": 349, "G4": 392, "A4": 440, "B4": 494,
    "C5": 523, "D5": 587, "E5": 659, "F5": 698, "G5": 784, "A5": 880, "B5": 988,
    "C6": 1047, "D6": 1175, "E6": 1319, "G6": 1568
};

fn create_buzzer(pin_num) {
    if pin_num == nil { pin_num = 15; }

    let pwm_obj = nil;
    let is_hw = ESP32.info().is_hardware;
    try {
        pwm_obj = PWM(pin_num, 2000, 0);
    } catch (e) {
        pwm_obj = nil;
    }

    let dev = {
        "pin": pin_num,
        "muted": false,

        // 静音开关
        "set_mute": fn(m) {
            self.muted = m ? true : false;
            if self.muted { self.stop(); }
            return self;
        },

        // 停止发声
        "stop": fn() {
            if pwm_obj != nil {
                try { pwm_obj.duty(0); } catch (e) {}
            }
            return self;
        },

        // 播放指定频率与持续时长的单音
        "tone": fn(freq, duration_ms) {
            if self.muted { return self; }
            if duration_ms == nil { duration_ms = 120; }
            if freq <= 0 {
                self.stop();
                ESP32.delay_ms(duration_ms);
                return self;
            }
            if pwm_obj != nil {
                try {
                    pwm_obj.freq(freq);
                    pwm_obj.duty_percent(50);
                } catch (e) {}
            }
            if is_hw {
                ESP32.delay_ms(duration_ms);
            } else {
                // PC 模拟环境缩短延时, 加快自动化测试与交互速度
                ESP32.delay_ms(duration_ms > 20 ? 10 : duration_ms);
            }
            self.stop();
            return self;
        },

        // 播放音符序列: notes = [["C5", 120], ["E5", 120], ["G5", 200]]
        "play_melody": fn(melody) {
            if self.muted or melody == nil { return self; }
            for let i = 0; i < len(melody); i = i + 1 {
                let item = melody[i];
                let note_key = item[0];
                let dur = item[1];
                let f = 0;
                if type(note_key) == "string" {
                    let nf = BUZZER_NOTES[note_key];
                    if nf != nil { f = nf; }
                } else {
                    f = note_key;
                }
                self.tone(f, dur);
                if is_hw { ESP32.delay_ms(25); }
            }
            self.stop();
            return self;
        },

        // 短促提示音 (开机/交互反馈)
        "beep": fn(times) {
            if times == nil { times = 1; }
            for let i = 0; i < times; i = i + 1 {
                self.tone(2400, 70);
                if i + 1 < times and is_hw { ESP32.delay_ms(70); }
            }
            return self;
        },

        // 成功提示音 (上升和弦)
        "play_success": fn() {
            return self.play_melody([["C5", 90], ["E5", 90], ["G5", 160]]);
        },

        // 日程到点闹钟旋律 (清脆提醒)
        "play_alarm": fn() {
            return self.play_melody([
                ["C5", 120], ["E5", 120], ["G5", 120], ["C6", 240],
                ["G5", 120], ["C6", 280]
            ]);
        },

        // 环境超阈值告警音 (急促双频)
        "play_alert": fn() {
            return self.play_melody([
                ["A5", 140], ["E5", 140], ["A5", 140], ["E5", 140]
            ]);
        }
    };

    return dev;
}

// 导出标准模块接口
let NOTES = BUZZER_NOTES;
let create = create_buzzer;
let new = create_buzzer;
let Buzzer = create_buzzer;
