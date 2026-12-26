#ifndef L_INTERP_H
#define L_INTERP_H

#include <setjmp.h>

#include "l_config.h"
#include "ast.h"
#include "value.h"

#if defined(__GNUC__)
#define L_NORETURN __attribute__((noreturn))
#else
#define L_NORETURN
#endif

#define MAX_CALL_DEPTH L_MAX_CALL_DEPTH /* 最大调用深度,防止 C 栈溢出 */
#define L_GC_RECENT_ROOTS 8             /* 最近分配对象兜底根槽数 (2 的幂, 只保护一轮 GC) */

/* 环境:变量表(线性查找)+ 父作用域指针 */
struct Env {
    GcObj gc;               /* 由 GC 统一管理 */
    const char **names;     /* 指向 AST 标识符名 */
    Value *vals;
    uint8_t *consts;        /* 1 表示 const 常量, 禁止再次赋值或重定义 */
    int count, cap;
    Env *parent;
};

/* try/catch 异常捕获栈帧(分配在 C 栈上, 平时不占 Interp 内存) */
typedef struct TryFrame {
    jmp_buf jb;
    int depth;
    int frame_count;
    int temp_root_count;
    Env *env;
    const char *current_file;
    const char *current_fn;
    struct TryFrame *prev;
} TryFrame;

/* VM 保护块恢复点: 由 vm.c 的 run_loop 每进入一层就压入链表,
 * 使原生函数(内置库、回调)里的运行时错误能够被 VM 的 try/catch 捕获 */
typedef struct VmRecover {
    jmp_buf jb;
    void *vm;                    /* 所属 VM (vm.c 内部转换为 VM*) */
    int entry_try;               /* 进入本层时 VM 的 try_count */
    struct VmRecover *prev;
} VmRecover;

/* 调用栈回溯记录(用于报错定位与异常对象的 stack 字段) */
#define MAX_TRACE_DEPTH 64
typedef struct {
    const char *fn_name;    /* 调用方所在函数名 */
    const Node *call_site;  /* 调用处 AST 节点(含 file, line, col, line_start) */
} TraceFrame;

struct Interp {
    Env *globals;
    Env *env;               /* 当前作用域 */
    Value ret;              /* return 的返回值 */
    Value last_error;       /* 最近一次异常对象(Map: message/type/file/line/col/fn/stack) */
    TryFrame *try_top;      /* 当前激活的 try 捕获帧(NULL 表示未在 try 中) */
    const char *current_fn; /* 当前执行的函数名(默认 "<main>") */
    TraceFrame trace[MAX_TRACE_DEPTH];
    int depth;              /* 当前调用深度 */
    jmp_buf jb;             /* 顶层未捕获运行时错误的恢复点 */

    /* 调用栈帧环境链 (GC 根遍历) */
    Env *call_frames[MAX_CALL_DEPTH + 10];
    int frame_count;

    /* GC 相关 */
    GcObj *all_objects;     /* 所有托管对象的链表头 */
    Value temp_roots[128];  /* 临时根对象保护栈 */
    int temp_root_count;
    /* 最近分配对象兜底根 (环形缓冲):
     * 保护"gc_alloc 返回后、调用方 push_root 之前"这一窗口内的新对象。
     * 典型场景: map_set(in, m, str_new(in, k, n), v) 中 str_new 触发 GC,
     * 而此时 m 尚未入根, 会被误回收导致后续 UAF/StoreProhibited。
     * sweep 阶段会清除指向已释放对象的槽位, 不会留下悬垂指针。 */
    GcObj *recent_roots[L_GC_RECENT_ROOTS];
    int recent_head;
    size_t bytes_allocated; /* 已分配字节数 */
    size_t next_gc;         /* 触发下一次 GC 的阈值 */
    int gc_disabled;        /* 暂时禁用 GC 的标志 */

    /* VM 值栈自动扫描 (M7 值栈 GC 根扫描):
     * 由 vm_init() 注册, GC 标记阶段整体扫描 [scan_stack, *scan_stack_top)
     * 区间, 字节码执行期间的所有中间值自动成为根, 无需手动 push/pop 保护 */
    Value *scan_stack;      /* VM 值栈基址 (NULL 表示未注册) */
    Value **scan_stack_top; /* 指向 VM 当前栈顶指针变量的地址 */

    /* 模块导入缓存 (Map: 规范化文件路径 -> 模块导出 Map) */
    Map *modules;
    const char *current_file; /* 当前正在执行的文件绝对/规范路径 */

    /* 最内层 VM 保护块恢复点 (NULL 表示未在 VM 中执行) */
    VmRecover *vm_recover;
};

void interp_init(Interp *in);
void interp_destroy(Interp *in);

/* 读取完整文件内容, 返回 malloc 内存, 失败返回 NULL */
char *read_file_text(const char *path);

/* GC 核心接口 */
void gc_push_root(Interp *in, Value v);
void gc_pop_roots(Interp *in, int count);
void gc_collect(Interp *in);
void *gc_alloc(Interp *in, size_t size, ObjType type);
/* 内部缓冲扩容: 失败时触发回收重试; in 为 NULL 时退化为普通 realloc (失败即致命) */
void *gc_realloc(Interp *in, void *p, size_t n);

/* 环境接口 */
Env *env_new(Interp *in, Env *parent);

/* 执行一个 N_PROGRAM。echo=1(REPL)时,非 nil 的表达式语句会打印结果。
 * 返回 0 表示成功,1 表示发生运行时错误(已打印到 stderr)。 */
int interp_run(Interp *in, const Node *program, int echo);
int interp_run_vm(Interp *in, const Node *program, int echo);

/* 在环境中定义变量(已存在则覆盖) */
void env_define(Env *e, const char *name, Value v);

/* 定义变量并指定是否为 const 常量 */
void env_define_const(Env *e, const char *name, Value v, int is_const);

/* 在环境中查找变量指针, 不存在返回 NULL */
Value *env_find(Env *e, const char *name);

/* 同上, 并带出该变量是否为 const 常量 (供 VM 的赋值指令做只读检查) */
Value *env_find_with_const(Env *e, const char *name, int *out_is_const);

/* 报告运行时错误并中止当前执行;内置函数也用它 */
L_NORETURN void rt_error(Interp *in, const Node *at, const char *fmt, ...);

/* 抛出异常值 (字符串/字典/其它): 构造带定位信息的异常对象后再抛。
 * 供 AST 的 throw 语句与 VM 的 OP_THROW 共用 */
L_NORETURN void interp_throw_value(Interp *in, const Node *at, Value v);

/* 供字节码 import 指令调用的隐藏内置函数 (interp.c 实现) */
Value interp_import_builtin(Interp *in, const Node *at, int argc, Value *argv);

/* 在 C 函数中调用语言函数 (用户闭包或内置函数) */
Value interp_call(Interp *in, const Node *at, Value callee, int argc, Value *argv);

/* 在对象上调用指定方法 */
Value interp_invoke_method(Interp *in, const Node *at, Value obj, const char *mname, int argc, Value *argv);

/* 直接解析并执行一段内存/Flash 映射中的源码字符串, 返回最后一个表达式的值 */
Value interp_eval_source(Interp *in, const Node *call_site, const char *src, const char *virtual_file);

/* 注册内置函数到全局环境(builtins.c) */
void builtins_install(Interp *in);

/* 内置函数分组:每个 .c 文件提供一组,help 按分组展示 */
typedef struct {
    const char *name;       /* 分组名,help("分组名") 使用 */
    const char *title;      /* 中文标题 */
    const Native *items;
    size_t count;
} NativeGroup;

extern const NativeGroup group_core;    /* builtins.c    基础 */
extern const NativeGroup group_string;  /* stdlib/str.c  字符串与数组 */
extern const NativeGroup group_math;    /* stdlib/math.c 数学 */
extern const NativeGroup group_time;    /* stdlib/time.c 日期时间 */
extern const NativeGroup group_io;      /* stdlib/io.c   文件与输入输出 */
extern const NativeGroup group_sys;     /* stdlib/sys.c  系统与运行时 */
extern const NativeGroup group_hw;      /* stdlib/hw.c   ESP32 硬件外设(Pin 等) */
extern const NativeGroup group_net;     /* stdlib/net.c  网络通信与 IoT (WiFi/HTTP) */
extern const ObjClass bytes_class;      /* stdlib/hw.c   bytes 方法表 */
void hw_install_globals(Interp *in);    /* 注册 ESP32/esp32 基础功能单例对象 */
Value hw_build_module(Interp *in);      /* 构造内置 esp32/gpio/hw/machine 模块字典 */

/* 事件派发(M7): 派发队列中的 GPIO 中断/定时器事件并检查看门狗,
 * 供 delay_ms/ticks_ms/sleep 等阻塞点调用, 形成协作式事件循环 */
void hw_poll_events(Interp *in);

/* 按名称查找内置函数(builtins.c 实现, 供方法派发与 help 共用) */
const Native * builtins_find_native(const char *name);

/* 命令行中脚本路径及其后的参数 (main.c 设置, sys_args() 读取) */
extern int l_script_argc;
extern char **l_script_argv;

/* 内置函数的参数检查(builtins.c 实现,各标准库文件共用) */
void need_arg(Interp *in, const Node *at, const char *fn, Value *argv, int i,
              ValueType t, const char *tname);
/* 第 i 个参数必须是整数,返回其 int 值 */
int int_arg(Interp *in, const Node *at, const char *fn, Value *argv, int i);
/* 第 i 个参数必须是数字(int 或 float), 返回 double */
double num_arg(Interp *in, const Node *at, const char *fn, Value *argv, int i);

#endif
