/* TCP Socket POSIX 实现 (Linux/macOS 宿主 + ESP-IDF lwip): 独立翻译单元 */
#include "l_tcp.h"
#include "l_config.h"
#if L_PLATFORM_ESP_IDF
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#endif

#ifndef _WIN32

#include <sys/types.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <stdio.h>
#include <string.h>

static void tcp_set_err(char *errbuf, size_t cap, const char *why, int code) {
    if (errbuf && cap) snprintf(errbuf, cap, "%s (errno %d)", why, code);
}

#if L_PLATFORM_ESP_IDF
/* 轮询式等待: lwIP/VFS 的 select 与 SO_RCVTIMEO 对监听套接字不唤醒,
 * 这里用 10ms 让出 CPU 的显式轮询, 保证 accept/recv 的超时语义依旧可用。 */
static void tcp_poll_delay_10ms(void) {
    vTaskDelay(pdMS_TO_TICKS(10));
}
#endif

l_tcp_sock_t l_tcp_connect(const char *host, int port, int timeout_ms,
                           char *errbuf, size_t cap) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%d", port);

    struct addrinfo hints, *res = NULL;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    int gai = getaddrinfo(host, port_str, &hints, &res);
    if (gai != 0 || !res) {
        tcp_set_err(errbuf, cap, "DNS 解析失败: 无法解析主机名", gai);
        return -1;
    }

    int sock = -1;
    int last_err = 0;
    const char *last_why = "";
    for (struct addrinfo *ai = res; ai; ai = ai->ai_next) {
        sock = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (sock < 0) { last_err = errno; last_why = "创建套接字失败"; continue; }

        int flags = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, flags | O_NONBLOCK);

        int cr = connect(sock, ai->ai_addr, ai->ai_addrlen);
        if (cr != 0) {
            if (errno == EINPROGRESS) {
                fd_set wset, eset;
                FD_ZERO(&wset); FD_SET(sock, &wset);
                FD_ZERO(&eset); FD_SET(sock, &eset);
                struct timeval tv = { timeout_ms / 1000, (timeout_ms % 1000) * 1000 };
                int sr = select(sock + 1, NULL, &wset, &eset, &tv);
                if (sr == 0) { last_err = ETIMEDOUT; last_why = "连接超时"; close(sock); sock = -1; continue; }
                if (sr < 0)  { last_err = errno; last_why = "select 失败"; close(sock); sock = -1; continue; }
                int so_err = 0; socklen_t elen = sizeof(so_err);
                getsockopt(sock, SOL_SOCKET, SO_ERROR, &so_err, &elen);
                if (so_err != 0) { last_err = so_err; last_why = "连接被目标拒绝或不可达"; close(sock); sock = -1; continue; }
            } else {
                last_err = errno; last_why = "连接立即失败";
                close(sock); sock = -1; continue;
            }
        }
        int fl2 = fcntl(sock, F_GETFL, 0);
        fcntl(sock, F_SETFL, fl2 & ~O_NONBLOCK);   /* 恢复阻塞, 收发用 select 控超时 */
        break;
    }
    freeaddrinfo(res);

    if (sock < 0) {
        tcp_set_err(errbuf, cap, last_why, last_err);
        return -1;
    }
    return (l_tcp_sock_t)sock;
}

int l_tcp_send_all(l_tcp_sock_t sock, const void *data, size_t len,
                   char *errbuf, size_t cap) {
    const char *p = (const char *)data;
    size_t sent = 0;
    int waited_ms = 0;
    while (sent < len) {
        /* 与 recv 一致: 显式 MSG_DONTWAIT, 不依赖 VFS fcntl 是否生效,
         * 防止对端超时断开时 send 无限阻塞主循环导致连接堆积/OOM。 */
        ssize_t n = send((int)sock, p + sent, len - sent, MSG_DONTWAIT);
        if (n > 0) {
            sent += (size_t)n;
            waited_ms = 0;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
#if L_PLATFORM_ESP_IDF
        /* accept() 返回的客户端 socket 继承监听 socket 的 O_NONBLOCK 标志;
         * 发送大响应(如网页 HTML)时内核发送缓冲满会返回 EAGAIN, 轮询重试。
         * 但对端已断开且 lwIP 持续返回 EAGAIN 时必须设总超时, 否则主循环
         * 永久卡死, 后续连接堆积直至系统堆耗尽 (实测 6KB HTML 可触发)。 */
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            if (waited_ms >= 5000) {
                tcp_set_err(errbuf, cap, "发送超时: 对端可能已关闭连接", ETIMEDOUT);
                return -1;
            }
            tcp_poll_delay_10ms();
            waited_ms += 10;
            continue;
        }
#endif
        tcp_set_err(errbuf, cap, "发送中断: 连接可能已被对方关闭", errno);
        return -1;
    }
    return 0;
}

int l_tcp_recv(l_tcp_sock_t sock, void *buf, size_t cap, int timeout_ms,
               char *errbuf, size_t cap_err) {
#if L_PLATFORM_ESP_IDF
    /* 非阻塞 recv + 10ms 轮询, 不依赖不唤醒的 VFS select。 */
    int fl = fcntl((int)sock, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) fcntl((int)sock, F_SETFL, fl | O_NONBLOCK);
    int waited = 0;
    for (;;) {
        /* 显式 MSG_DONTWAIT: 不依赖 VFS fcntl(O_NONBLOCK) 是否生效,
         * 否则连接建立但客户端未及时发数据时 recv() 会无限阻塞主循环。 */
        ssize_t n = recv((int)sock, buf, cap, MSG_DONTWAIT);
        if (n > 0) return (int)n;
        if (n == 0) return -1;
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (timeout_ms >= 0 && waited >= timeout_ms) return 0;
            tcp_poll_delay_10ms();
            waited += 10;
            continue;
        }
        tcp_set_err(errbuf, cap_err, "接收失败", errno);
        return -2;
    }
#else
    fd_set rset;
    FD_ZERO(&rset);
    FD_SET((int)sock, &rset);
    struct timeval tv = { timeout_ms / 1000, (timeout_ms % 1000) * 1000 };
    int sr = select((int)sock + 1, &rset, NULL, NULL, &tv);
    if (sr == 0) return 0;
    if (sr < 0)  { tcp_set_err(errbuf, cap_err, "select 失败", errno); return -2; }
    ssize_t n = recv((int)sock, buf, cap, 0);
    if (n == 0) return -1;
    if (n < 0)  {
        if (errno == EINTR) return 0;
        tcp_set_err(errbuf, cap_err, "接收失败", errno);
        return -2;
    }
    return (int)n;
#endif
}

void l_tcp_close(l_tcp_sock_t sock) {
    close((int)sock);
}

l_tcp_sock_t l_tcp_listen(const char *host, int port, int backlog,
                          char *errbuf, size_t cap) {
    int s = socket(AF_INET, SOCK_STREAM, 0);
    if (s < 0) {
        tcp_set_err(errbuf, cap, "创建监听套接字失败", errno);
        return -1;
    }

    int reuse = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);

    if (!host || strcmp(host, "0.0.0.0") == 0 || host[0] == '\0') {
        addr.sin_addr.s_addr = htonl(INADDR_ANY);
    } else {
        if (inet_pton(AF_INET, host, &addr.sin_addr) <= 0) {
            tcp_set_err(errbuf, cap, "无效的绑定地址", 0);
            close(s);
            return -1;
        }
    }

    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        tcp_set_err(errbuf, cap, "绑定端口失败", errno);
        close(s);
        return -1;
    }

    if (listen(s, backlog > 0 ? backlog : 5) != 0) {
        tcp_set_err(errbuf, cap, "监听端口失败", errno);
        close(s);
        return -1;
    }

    return (l_tcp_sock_t)s;
}

l_tcp_sock_t l_tcp_accept(l_tcp_sock_t server_sock, int timeout_ms,
                          char *client_ip, size_t ip_cap, int *client_port,
                          char *errbuf, size_t cap_err) {
    int s = (int)server_sock;
    if (s < 0) {
        tcp_set_err(errbuf, cap_err, "监听套接字无效", 0);
        return -1;
    }

#if L_PLATFORM_ESP_IDF
    /* lwIP/VFS 的 select() 与 SO_RCVTIMEO 均不唤醒已进入 backlog 的连接,
     * 改为「非阻塞 accept + 10ms 轮询」, 保持原超时契约且不饿死其它任务。 */
    int fl = fcntl(s, F_GETFL, 0);
    if (fl >= 0 && !(fl & O_NONBLOCK)) fcntl(s, F_SETFL, fl | O_NONBLOCK);
    int waited = 0;
    for (;;) {
        struct sockaddr_in ca;
        socklen_t al = sizeof(ca);
        memset(&ca, 0, sizeof(ca));
        int cs = accept(s, (struct sockaddr *)&ca, &al);
        if (cs >= 0) {
            /* 显式给客户端 socket 设非阻塞, 不依赖监听 socket 的标志继承 */
            int cfl = fcntl(cs, F_GETFL, 0);
            if (cfl >= 0) fcntl(cs, F_SETFL, cfl | O_NONBLOCK);
            if (client_ip && ip_cap > 0) {
                const char *ip_str = inet_ntop(AF_INET, &ca.sin_addr, client_ip, (socklen_t)ip_cap);
                if (!ip_str) snprintf(client_ip, ip_cap, "unknown");
            }
            if (client_port) *client_port = ntohs(ca.sin_port);
            return (l_tcp_sock_t)cs;
        }
        if (errno == EINTR) continue;
        if (errno == EAGAIN || errno == EWOULDBLOCK) {
            if (timeout_ms >= 0 && waited >= timeout_ms) return 0;
            tcp_poll_delay_10ms();
            waited += 10;
            continue;
        }
        tcp_set_err(errbuf, cap_err, "accept 接受客户端连接失败", errno);
        return -1;
    }
#else
    if (timeout_ms >= 0) {
        fd_set rset;
        FD_ZERO(&rset);
        FD_SET(s, &rset);
        struct timeval tv = { timeout_ms / 1000, (timeout_ms % 1000) * 1000 };
        int sr = select(s + 1, &rset, NULL, NULL, &tv);
        if (sr == 0) return 0; /* 超时，无新连接 */
        if (sr < 0) {
            if (errno == EINTR) return 0;
            tcp_set_err(errbuf, cap_err, "select 监听等待失败", errno);
            return -1;
        }
    }
#endif

    struct sockaddr_in client_addr;
    socklen_t addr_len = sizeof(client_addr);
    memset(&client_addr, 0, sizeof(client_addr));

    int client_s = accept(s, (struct sockaddr *)&client_addr, &addr_len);
    if (client_s < 0) {
        if (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) {
            return 0;
        }
        tcp_set_err(errbuf, cap_err, "accept 接受客户端连接失败", errno);
        return -1;
    }

    if (client_ip && ip_cap > 0) {
        const char *ip_str = inet_ntop(AF_INET, &client_addr.sin_addr, client_ip, (socklen_t)ip_cap);
        if (!ip_str) {
            snprintf(client_ip, ip_cap, "unknown");
        }
    }
    if (client_port) {
        *client_port = ntohs(client_addr.sin_port);
    }

    return (l_tcp_sock_t)client_s;
}

#endif /* !_WIN32 */
