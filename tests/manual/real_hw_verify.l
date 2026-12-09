// ============================================================================
// L 语言 ESP32 真机「现有功能」闭环验证脚本
// ============================================================================
// 用法:
//   l -u COM3 tests/manual/real_hw_verify.l     // 烧录到 l_script 裸分区并立即运行
//   l tests/manual/real_hw_verify.l             // PC 离线仿真语法自检
// 采集输出:
//   烧录后复位板子并监听 COM3 @115200, 解析 [PASS]/[FAIL]/[WARN]/[SUMMARY]
//
// 覆盖: 运行环境与芯片识别 / 引脚安全护栏 / GPIO-PWM-ADC / CST-8 时区与时钟 /
//       /flash VFS 持久化 + JSON / 异常捕获与 GC 压力 / l_script 裸分区与 CRC32 /
//       Timer-irq-watchdog 事件驱动 / HTTP 自定义请求头 / 外设对象初始化
// 刻意不做: ESP32.restart() 与 ESP32.deepsleep() (会重启/深睡, 打断串口输出采集)。
// 2026-12-08 修复后回归: 第 6 组 sys_gc_collect() 与第 9 组 http_get/http_post
//           在真机上均实际执行, 用于验证「sys 核心组两端一致」与「无网络接口时
//           HTTP 返回可捕获 error 而非 lwIP assert 复位」两项固件修复。
// ============================================================================

import "fs";
import "json";

let total_tests = 0;
let passed_tests = 0;
let failed_tests = 0;
let warn_tests = 0;

fn ck(name, condition) {
    total_tests = total_tests + 1;
    if condition {
        passed_tests = passed_tests + 1;
        print("  [PASS] " + name);
    } else {
        failed_tests = failed_tests + 1;
        print("  [FAIL] " + name);
    }
}

fn warn(msg) {
    warn_tests = warn_tests + 1;
    print("  [WARN] " + msg);
}

print("");
print("============================================================");
print("   L 语言 ESP32 真机现有功能闭环验证  (real_hw_verify.l)    ");
print("============================================================");

// ----------------------------------------------------------------------------
// 1. 运行环境与芯片识别 (M2)
// ----------------------------------------------------------------------------
print("\n--- 1. 运行环境与芯片识别 ---");
let info = ESP32.info();
let on_hw = info.is_hardware;
print("芯片:", info.chip, "| 架构:", info.arch, "| 核心:", info.cores,
      "| 主频:", info.freq_mhz, "MHz | 可用堆:", info.free_heap);
print("ESP-IDF:", info.idf, "| 环境:", (on_hw ? "真实 ESP32 硬件" : "PC 离线仿真(语法自检)"));

if on_hw { ck("真机运行环境 is_hardware == true", true); }
ck("芯片型号识别非空", len(info.chip) > 0);
ck("芯片架构识别非空", len(info.arch) > 0);
ck("CPU 主频 >= 80MHz", info.freq_mhz >= 80);
ck("可用堆内存 > 10KB", info.free_heap > 10240);
ck("ESP-IDF 版本串非空", len(str(info.idf)) > 0);

// ----------------------------------------------------------------------------
// 2. 芯片级引脚安全护栏 (M2)
// ----------------------------------------------------------------------------
print("\n--- 2. 引脚安全护栏 ---");
let p6_blocked = false;
try { Pin(6, "out"); } catch (e) { p6_blocked = true; }
ck("GPIO6 (SPI Flash 占用) 禁配输出", p6_blocked);

let p34_blocked = false;
try { Pin(34, "out"); } catch (e) { p34_blocked = true; }
ck("GPIO34 (仅输入引脚) 禁配输出", p34_blocked);

// ----------------------------------------------------------------------------
// 3. GPIO / PWM / ADC 真实外设 (M3)
// ----------------------------------------------------------------------------
print("\n--- 3. GPIO / PWM / ADC ---");
let io_pin = Pin(4, "out");
io_pin.low();
let v_low = io_pin.value();
io_pin.high();
let v_high = io_pin.value();
io_pin.toggle();
let v_toggle = io_pin.value();
ck("GPIO4 低电平写入与读回", v_low == 0);
ck("GPIO4 高电平写入与读回", v_high == 1);
ck("GPIO4 toggle 翻转", v_toggle == 0);
io_pin.low();

let pwm_ok = false;
let pwm_freq_ok = false;
let pwm_duty_ok = false;
try {
    let pwm = PWM(2, 5000, 512);
    pwm_ok = true;
    pwm_freq_ok = (pwm.freq() == 5000);
    pwm.duty(256);
    pwm_duty_ok = (pwm.duty() == 256);
    pwm.deinit();
} catch (e) {
    warn("PWM 初始化异常: " + str(e));
}
if pwm_ok {
    ck("PWM(2,5000,512) 创建成功", true);
    ck("PWM 频率回读 5000Hz", pwm_freq_ok);
    ck("PWM duty 写入/回读 256", pwm_duty_ok);
}

let adc_ok = false;
let adc_range_ok = false;
try {
    let adc = ADC(34);
    let raw = adc.read();
    let mv = adc.read_mv();
    print("  ADC1_CH6(GPIO34) raw:", raw, " mV:", mv);
    adc_ok = true;
    adc_range_ok = (raw >= 0 and raw <= 4095 and mv >= 0);
} catch (e) {
    warn("ADC 读取异常: " + str(e));
}
if adc_ok { ck("ADC 原始值/毫伏值落在合法量程", adc_range_ok); }

// ----------------------------------------------------------------------------
// 4. CST-8 时区与系统时钟 (Phase 1)
// ----------------------------------------------------------------------------
print("\n--- 4. 时区与系统时钟 ---");
let tz_ok = false;
try { tz_ok = (set_timezone("CST-8") == true); } catch (e) { warn("set_timezone: " + str(e)); }
ck("set_timezone(CST-8) 生效", tz_ok);
let dt_fixed = datetime(1700000000);
print("  UTC+8 格式化时间:", dt_fixed);
ck("datetime(时间戳) 返回 19 字符", len(dt_fixed) == 19);
ck("datetime() 实时时钟格式有效", len(datetime()) == 19);
ck("time() 返回正数时间戳", time() > 0);
let ms0 = ESP32.ticks_ms();
ESP32.delay_ms(40);
let ms1 = ESP32.ticks_ms();
ck("ticks_ms 单调递增且 delay_ms 生效", ms1 - ms0 >= 20);

// ----------------------------------------------------------------------------
// 5. /flash VFS 持久化 + JSON (Phase 1 / M13)
// ----------------------------------------------------------------------------
print("\n--- 5. /flash VFS 持久化与 JSON 往返 ---");
let vfspath = "/flash/real_hw_verify.json";
if FS.exists(vfspath) { FS.remove(vfspath); }
let payload = [
    {"id": 1, "title": "真机验证", "ok": true},
    {"id": 2, "title": "VFS persistence", "ok": false}
];
let written = FS.write(vfspath, JSON.stringify(payload));
ck("FS.write 写入 /flash 返回正字节数", written > 0);
ck("FS.exists 写入后为 true", FS.exists(vfspath));
let loaded = JSON.parse(FS.read(vfspath));
ck("JSON 往返条目数 == 2", len(loaded) == 2);
ck("中文字符串完整还原", loaded[0].title == "真机验证");
ck("布尔字段还原", loaded[0].ok == true and loaded[1].ok == false);
let fsi = FS.info();
print("  VFS 容量:", fsi.total_bytes, " 空闲:", fsi.free_bytes);
ck("FS.info 容量/空闲有效", fsi.total_bytes > 0 and fsi.free_bytes > 0);
ck("FS.remove 清理成功", FS.remove(vfspath) == true);
ck("清理后 FS.exists 为 false", FS.exists(vfspath) == false);

// ----------------------------------------------------------------------------
// 6. 语言核心: 异常 / 容器 / 递归 / 字节缓冲 / GC (M1/M7)
// ----------------------------------------------------------------------------
print("\n--- 6. 语言核心与静态堆压力 ---");
let caught = false;
try { throw "real_hw_probe"; } catch (e) { caught = true; }
ck("try/catch/throw 异常捕获", caught);

let arr = [1, 2, 3];
arr[1] = 9;
let m = {"k": [10, 20, 30]};
ck("数组下标写入与读取", arr[1] == 9);
ck("字典嵌套数组访问", m["k"][2] == 30);
ck("字符串函数 contains/find", contains("L-ESP32-realhw", "ESP32") == true);

fn fib(n) {
    if n < 2 { return n; }
    return fib(n - 1) + fib(n - 2);
}
ck("递归与值栈压测 fib(15) == 610", fib(15) == 610);

let buf = bytes([0x48, 0x65, 0x6C, 0x6C, 0x6F]);
ck("bytes 缓冲区与 to_str", buf.to_str() == "Hello");

let heap_before = ESP32.free_heap();
let concat_ok = true;
for let i = 0; i < 200; i = i + 1 {
    let s = "chunk_" + str(i) + "_realhw_pressure";
    if len(s) < 10 { concat_ok = false; }
}
ck("200 次动态字符串拼接", concat_ok);
let big = {};
for let k = 0; k < 50; k = k + 1 {
    big["key_" + str(k)] = [k, k * 2, "val_" + str(k)];
}
ck("50 个嵌套容器分配与定位", len(big["key_49"]) == 3);
// 修复回归: sys 核心组 (GC/版本/平台/参数/脚本路径) 在 PC 与 ESP-IDF 均注册
sys_gc_collect();
ck("sys 核心函数在真机可用 (sys_platform/sys_version/sys_gc_collect)",
   len(sys_version()) > 0 and len(sys_platform()) > 0 and sys_allocated() > 0);
let heap_after = ESP32.free_heap();
print("  压力前可用堆:", heap_before, " 压力后:", heap_after);
ck("密集分配后堆仍健康", heap_after > 0);

// ----------------------------------------------------------------------------
// 7. l_script 裸 Flash 分区与 CRC32 (M4)
// ----------------------------------------------------------------------------
print("\n--- 7. l_script 裸分区与 CRC32 ---");
let fi = ESP32.flash_info();
print("  分区状态:", fi.status, " 脚本长度:", fi.length, " 分区容量:", fi.size);
ck("flash_info 分区容量有效", fi.size > 0);
if on_hw {
    ck("flash_info 已保存本脚本 (上电自启动)", fi.length > 0);
} else {
    print("  [SKIP] PC 仿真未写入 l_script 分区");
}
let crc_hex = ESP32.crc32("Hello ESP32 L language");
ck("CRC32 字符串校验和格式", len(crc_hex) == 10);
ck("CRC32 标准向量 123456789 == 0xCBF43926", ESP32.crc32("123456789") == "0xCBF43926");

// ----------------------------------------------------------------------------
// 8. 事件驱动: Timer / GPIO irq / Watchdog (M7/M8)
// ----------------------------------------------------------------------------
print("\n--- 8. Timer / irq / Watchdog ---");
let ticks = 0;
fn on_tick() { ticks = ticks + 1; }
let tmr = Timer(30, on_tick, true);
ck("周期定时器创建后 running", tmr.running());
ESP32.delay_ms(150);
let ticks_after = ticks;
ck("150ms 内周期定时器触发 >= 3 次 (实际 " + str(ticks_after) + ")", ticks_after >= 3);
tmr.stop();
ck("stop() 后 running 为 false", !tmr.running());
let frozen = ticks;
ESP32.delay_ms(80);
ck("停止后计数不再递增", ticks == frozen);

let irq_ok = true;
try {
    io_pin.mode("in");
    fn on_edge(level) { ticks = ticks + 1; }
    io_pin.irq(on_edge, "rise");
    ESP32.delay_ms(10);
    io_pin.irq(nil);
} catch (e) {
    irq_ok = false;
    warn("GPIO irq 注册/注销: " + str(e));
}
ck("真机 GPIO 上升沿中断注册与注销", irq_ok);

let wdt_ok = true;
try {
    ESP32.watchdog_enable(500);
    ESP32.delay_ms(60);
    ESP32.watchdog_feed();
    ESP32.watchdog_disable();
} catch (e) {
    wdt_ok = false;
    warn("Watchdog: " + str(e));
}
ck("看门狗启用/喂狗/关闭", wdt_ok);

// ----------------------------------------------------------------------------
// 9. HTTP 自定义请求头与短超时 (Phase 1)
// ----------------------------------------------------------------------------
print("\n--- 9. HTTP 客户端接口 (真机无网络时的安全降级回归) ---");
// 修复前: 未初始化 lwIP 时 http_get 触发 IDF assert tcpip_send_msg_wait_sem
//         (Invalid mbox, tcpip.c:449) → abort → 上电自启脚本无限重启循环。
// 修复后: hal.c 的 ensure_net_base_inited() 先启动 TCP/IP 栈, 无网络接口时
//         直接返回可捕获的 error 字典, 不再进入 esp_http_client。
let http_ok = true;
let http_status_ok = false;
let http_err_safe = false;
let r1 = nil;
let r2 = nil;
try {
    r1 = http_get("http://127.0.0.1:1/probe",
                  {"Authorization": "Bearer demo", "X-Device": "ESP32"}, 200);
    r2 = http_post("http://127.0.0.1:1/probe", "{\"probe\":1}",
                   {"Content-Type": "application/json"}, 200);
    http_status_ok = (r1 != nil and r2 != nil and r1.status != nil and r2.status != nil);
    if on_hw {
        http_err_safe = (r1.error != nil and len(str(r1.error)) > 0 and
                         r2.error != nil and len(str(r2.error)) > 0);
        print("  [INFO] 真机无网络接口降级返回:", r1.error);
    } else {
        http_err_safe = true;
    }
} catch (e) {
    http_ok = false;
    warn("http_get/http_post: " + str(e));
}
ck("http_get / http_post 自定义 Headers 与 timeout_ms 兼容 (真机不 abort)", http_ok);
if http_ok { ck("HTTP 响应字典 status 字段存在", http_status_ok); }
if http_ok and on_hw { ck("真机无网络接口时返回 error 字典而非复位", http_err_safe); }

// ----------------------------------------------------------------------------
// 10. 外设总线对象初始化 (未接外设, 失败仅记 WARN)
// ----------------------------------------------------------------------------
print("\n--- 10. I2C / SPI / UART 对象初始化 ---");
try {
    let bus = I2C(0, 21, 22, 100000);
    ck("I2C(0,21,22) 初始化", true);
} catch (e) {
    warn("I2C 初始化: " + str(e));
}
try {
    let sp = SPI(1, 18, 23, 19, 1000000);
    ck("SPI(1,18,23,19) 初始化", true);
} catch (e) {
    warn("SPI 初始化: " + str(e));
}
try {
    let ua = UART(1, 17, 16, 115200);
    ck("UART(1,17,16) 初始化", true);
} catch (e) {
    warn("UART 初始化: " + str(e));
}

// ----------------------------------------------------------------------------
// 汇总
// ----------------------------------------------------------------------------
print("\n============================================================");
print("                     真机验证结果汇总                       ");
print("============================================================");
print("[SUMMARY] total=" + str(total_tests) + " passed=" + str(passed_tests) +
      " failed=" + str(failed_tests) + " warn=" + str(warn_tests));
print("总测试项:", total_tests, "| 通过:", passed_tests,
      "| 失败:", failed_tests, "| 环境告警:", warn_tests);
if failed_tests == 0 {
    print("【结论】现有功能真机验证全部通过");
} else {
    print("【结论】存在未通过项, 请按上方 [FAIL] 排查");
}
print("=== REAL_HW_VERIFY_DONE ===");
