# 开源驱动库

L 语言在 [`examples/drivers/`](../examples/drivers/) 提供纯 L 实现的外设与应用驱动。同一份驱动既可以在 ESP32 真机运行，也可以在 PC 宿主上离线仿真。

完整清单与示例见 [`examples/drivers/README.md`](../examples/drivers/README.md)。

## 驱动一览

| 文件 | 外设 / 能力 | 接口 |
| :--- | :--- | :--- |
| `SSD1306.l` | 0.96 寸 OLED | I2C |
| `ILI9341.l` | 彩色 TFT | SPI |
| `AHT20.l` | 温湿度传感器 | I2C |
| `HC_SR04.l` | 超声波测距 | GPIO |
| `Servo.l` | 舵机角度控制 | PWM |
| `WS2812.l` | RGB 灯带 | 单总线 GPIO |
| `Buzzer.l` | 无源蜂鸣器旋律 | PWM |
| `PIR.l` | 人体红外移动检测（HC-SR501 / AM312） | GPIO 中断 |
| `Scheduler.l` | 持久化日程与闹钟 | VFS + SNTP |
| `LLM.l` | 大模型问答客户端 | HTTPS + JSON |
| `font_cn.l` | 16x16 中文字库 | 软件字模 |
| `demo_all.l` | 多传感器联动演示 | I2C + GPIO |

## PIR 人体红外

`PIR.l` 支持高低电平有效、可配置去抖、边沿回调、`detected()` 锁存轮询和 `wait_for_motion()`。

```javascript
import "./drivers/PIR.l" as PIR;

let pir = PIR.create(4, {"debounce_ms": 1500});
pir.on_motion(fn(total, ts) {
    print("motion", total, ts);
});

// PC 仿真可注入电平；真机由 GPIO 中断触发
pir.signal.write_sim(1);
ESP32.delay_ms(2);
print(pir.detected());
```

PC 回归见 `tests/29_smart_butler.l`。真机中断复验需要接入实际 PIR 模块。

## 运行方式

```powershell
l examples/drivers/demo_all.l
l -u COM3 examples/drivers/demo_all.l
```
