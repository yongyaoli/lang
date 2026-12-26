/* L 语言全局编译与裁剪配置 (ESP32 / ESP-IDF 与 PC 宿主通用) */
#ifndef L_CONFIG_H
#define L_CONFIG_H

/* ================= 1. 目标平台自动识别 ================= */
#ifdef ESP_PLATFORM
#  define L_PLATFORM_ESP_IDF 1
#  define L_PLATFORM_HOST    0
#else
#  define L_PLATFORM_ESP_IDF 0
#  define L_PLATFORM_HOST    1
#endif

/* ================= 2. 标准库模块按需裁剪开关 =================
 * 可在编译命令行通过 -DL_WITH_STDLIB_IO=0 等参数覆盖默认值。
 * 在无文件系统的 ESP32 固件上, 默认关闭 io 与 sys 模块以节省 Flash/RAM。 */

#ifndef L_WITH_STDLIB_STRING
#  define L_WITH_STDLIB_STRING 1
#endif

#ifndef L_WITH_STDLIB_MATH
#  define L_WITH_STDLIB_MATH   1
#endif

#ifndef L_WITH_STDLIB_TIME
#  define L_WITH_STDLIB_TIME   1
#endif

#ifndef L_WITH_STDLIB_HW
#  define L_WITH_STDLIB_HW     1
#endif

#ifndef L_WITH_STDLIB_NET
#  define L_WITH_STDLIB_NET    1
#endif

#ifndef L_WITH_STDLIB_FS
#  define L_WITH_STDLIB_FS     1
#endif

#ifndef L_WITH_LITTLEFS
#  define L_WITH_LITTLEFS      0
#endif

#ifndef L_WITH_STDLIB_IO
#  if L_PLATFORM_ESP_IDF && !L_WITH_LITTLEFS
#    define L_WITH_STDLIB_IO   0
#  else
#    define L_WITH_STDLIB_IO   1
#  endif
#endif

#ifndef L_WITH_STDLIB_SYS
#  if L_PLATFORM_ESP_IDF
#    define L_WITH_STDLIB_SYS  0
#  else
#    define L_WITH_STDLIB_SYS  1
#  endif
#endif

/* 是否保留内置 help() 文档字符串 (极限裁剪 Flash 时可设为 0) */
#ifndef L_WITH_HELP_DOCS
#  define L_WITH_HELP_DOCS     1
#endif

/* ================= 3. 运行时与内存参数配置 ================= */

/* 初始 GC 触发阈值 (字节): ESP32-S3 默认 64KB, 其它 ESP32 默认 16KB, PC 宿主默认 1MB
 * ESP32 经典款 libc 按需分配模式下堆余量仅数十 KB, 阈值从 32KB 降到 16KB
 * 以更积极回收临时字符串/日志对象, 削平 HTTP 突发请求的堆峰值。 */
#ifndef L_GC_INIT_THRESHOLD
#  if L_PLATFORM_ESP_IDF
#    if defined(CONFIG_IDF_TARGET_ESP32S3)
#      define L_GC_INIT_THRESHOLD (64 * 1024)
#    else
#      define L_GC_INIT_THRESHOLD (16 * 1024)
#    endif
#  else
#    define L_GC_INIT_THRESHOLD (1024 * 1024)
#  endif
#endif

/* 最大函数调用栈深度 (防止递归耗尽 FreeRTOS 任务栈) */
#ifndef L_MAX_CALL_DEPTH
#  if L_PLATFORM_ESP_IDF
#    define L_MAX_CALL_DEPTH 64
#  else
#    define L_MAX_CALL_DEPTH 256
#  endif
#endif

/* ================= 3.1 固定静态堆分配器 (M7) =================
 * 解释器全部托管内存 (GC 对象 + 内部缓冲) 收敛到一块编译期定长的
 * 静态池, 消除运行期 malloc 碎片化。0 表示直接透传 libc (PC 宿主默认)。
 * ESP32-S3 拥有 512KB 内部 SRAM, 默认放宽至 160KB 以从容支撑 Web 看板与大模型 JSON 解析。 */
#ifndef L_STATIC_HEAP_SIZE
#  if L_PLATFORM_ESP_IDF
#    if defined(CONFIG_IDF_TARGET_ESP32S3)
#      define L_STATIC_HEAP_SIZE (160 * 1024)
#    else
#      /* ESP32 经典款仅 320KB 内部 SRAM: 64KB 静态池会把系统可用堆压到
#       * 10KB 以下, 且高频 HTTP 下碎片化导致大页面分配失败。改为按需分配
#       * (libc / ESP-IDF heap_caps) + gc.c 阈值回收, 释放 64KB 给系统堆。 */
#      define L_STATIC_HEAP_SIZE 0
#    endif
#  else
#    define L_STATIC_HEAP_SIZE 0
#  endif
#endif

/* ================= 4. 裸 Flash 脚本分区 (l_script) 参数 ================= */

#ifndef L_FLASH_PART_NAME
#  define L_FLASH_PART_NAME    "l_script"
#endif

#ifndef L_FLASH_PART_SUBTYPE
#  define L_FLASH_PART_SUBTYPE 0x99
#endif

#ifndef L_FLASH_PART_SIZE
#  define L_FLASH_PART_SIZE    (128 * 1024)
#endif

/* "LSCR" (源码脚本) 与 "LBC1" (预编译字节码) 魔数 (小端序) */
#define L_SCRIPT_MAGIC_SRC 0x5243534Cu
#define L_SCRIPT_MAGIC_BC  0x3143424Cu

#endif /* L_CONFIG_H */
