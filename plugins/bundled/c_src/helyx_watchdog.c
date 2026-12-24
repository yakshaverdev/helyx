#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

static volatile sig_atomic_t g_sigchld_wfd = -1;

static void on_sigchld(int sig) {
    (void)sig;
    int saved = errno;
    int fd = (int)g_sigchld_wfd;
    if (fd >= 0) {
        char c = 'c';
        ssize_t r = write(fd, &c, 1);
        (void)r;
    }
    errno = saved;
}

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static int write_all(int fd, const void *data, size_t len) {
    const uint8_t *p = (const uint8_t *)data;
    while (len > 0) {
        ssize_t n = write(fd, p, len);
        if (n > 0) {
            p += (size_t)n;
            len -= (size_t)n;
        } else if (n < 0 && errno == EINTR) {
            continue;
        } else {
            return -1;
        }
    }
    return 0;
}

static int write_marker_line(const char *nonce, const char *suffix, size_t suffix_len) {
    size_t nlen = strlen(nonce);
    if (nlen > SIZE_MAX - suffix_len) {
        return -1;
    }
    size_t total = nlen + suffix_len;
    char stack_buf[256];
    char *buf = stack_buf;
    if (total > sizeof(stack_buf)) {
        buf = malloc(total);
        if (buf == NULL) {
            return -1;
        }
    }
    memcpy(buf, nonce, nlen);
    memcpy(buf + nlen, suffix, suffix_len);
    int rc = write_all(STDOUT_FILENO, buf, total);
    if (buf != stack_buf) {
        free(buf);
    }
    return rc;
}

static void fail_start(const char *nonce, const char *prefix, const char *detail, int err) {
    (void)write_marker_line(nonce, " 0\n", 3);
    (void)write_all(STDOUT_FILENO, prefix, strlen(prefix));
    if (detail != NULL) {
        (void)write_all(STDOUT_FILENO, detail, strlen(detail));
    }
    if (err != 0) {
        const char *msg = strerror(err);
        (void)write_all(STDOUT_FILENO, ": ", 2);
        (void)write_all(STDOUT_FILENO, msg, strlen(msg));
    }
    _exit(0);
}

static int set_cloexec(int fd) {
    int flags = fcntl(fd, F_GETFD);
    if (flags < 0) {
        return -1;
    }
    return fcntl(fd, F_SETFD, flags | FD_CLOEXEC);
}

static int set_nonblock(int fd) {
    int flags = fcntl(fd, F_GETFL);
    if (flags < 0) {
        return -1;
    }
    return fcntl(fd, F_SETFL, flags | O_NONBLOCK);
}

static int make_pipe(int fds[2], int nonblock_r, int nonblock_w) {
    if (pipe(fds) != 0) {
        return -1;
    }
    if (set_cloexec(fds[0]) != 0 || set_cloexec(fds[1]) != 0 ||
        (nonblock_r && set_nonblock(fds[0]) != 0) ||
        (nonblock_w && set_nonblock(fds[1]) != 0)) {
        int saved = errno;
        close(fds[0]);
        close(fds[1]);
        errno = saved;
        return -1;
    }
    return 0;
}

static int set_signal(int sig, void (*handler)(int), int flags) {
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = handler;
    sigemptyset(&sa.sa_mask);
    sa.sa_flags = flags;
    return sigaction(sig, &sa, NULL);
}

static void drain_fd(int fd) {
    char tmp[64];
    for (;;) {
        ssize_t n = read(fd, tmp, sizeof(tmp));
        if (n > 0) {
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        break;
    }
}

static int parse_i64(const char *s, int64_t *out) {
    if (s == NULL || s[0] == '\0') {
        return -1;
    }
    errno = 0;
    char *end = NULL;
    long long v = strtoll(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0') {
        return -1;
    }
    *out = (int64_t)v;
    return 0;
}

static int parse_size(const char *s, size_t *out) {
    if (s == NULL || s[0] == '\0' || s[0] == '-') {
        return -1;
    }
    errno = 0;
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 10);
    if (errno != 0 || end == s || *end != '\0' || v > (unsigned long long)SIZE_MAX) {
        return -1;
    }
    *out = (size_t)v;
    return 0;
}

/* Circular ring buffer for unread streaming stdin bytes. */
typedef struct {
    uint8_t *data;
    size_t cap;
    size_t head;
    size_t len;
} StdinBuf;

static void buf_free(StdinBuf *sb) {
    free(sb->data);
    sb->data = NULL;
    sb->cap = 0;
    sb->head = 0;
    sb->len = 0;
}

static void flush_buf(StdinBuf *sb, int *in_fd, int *feed_open) {
    while (*in_fd >= 0 && sb->len > 0) {
        size_t contig = sb->cap - sb->head;
        if (contig > sb->len) {
            contig = sb->len;
        }
        ssize_t w = write(*in_fd, sb->data + sb->head, contig);
        if (w > 0) {
            sb->head = (sb->head + (size_t)w) % sb->cap;
            sb->len -= (size_t)w;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            close(*in_fd);
            *in_fd = -1;
            *feed_open = 0;
            buf_free(sb);
            return;
        }
    }
    if (sb->len == 0) {
        sb->head = 0;
    }
}

static int append_buf(StdinBuf *sb, const uint8_t *src, size_t n, size_t max_bytes) {
    if (n == 0) {
        return 0;
    }
    if (n > max_bytes || sb->len > max_bytes - n) {
        return -1;
    }
    if (sb->len + n > sb->cap) {
        size_t new_cap = sb->cap ? sb->cap : 65536;
        while (new_cap < sb->len + n) {
            if (new_cap >= max_bytes || new_cap > SIZE_MAX / 2) {
                new_cap = max_bytes;
                break;
            }
            new_cap *= 2;
        }
        if (new_cap > max_bytes) {
            new_cap = max_bytes;
        }
        uint8_t *next = malloc(new_cap);
        if (next == NULL) {
            return -1;
        }
        if (sb->len > 0) {
            size_t first = sb->cap - sb->head;
            if (first > sb->len) {
                first = sb->len;
            }
            memcpy(next, sb->data + sb->head, first);
            if (sb->len > first) {
                memcpy(next + first, sb->data, sb->len - first);
            }
        }
        free(sb->data);
        sb->data = next;
        sb->cap = new_cap;
        sb->head = 0;
    }
    size_t tail = (sb->head + sb->len) % sb->cap;
    size_t first = sb->cap - tail;
    if (first > n) {
        first = n;
    }
    memcpy(sb->data + tail, src, first);
    if (n > first) {
        memcpy(sb->data, src + first, n - first);
    }
    sb->len += n;
    return 0;
}

static void flush_stdout(uint8_t *out_buf, size_t *out_head, size_t *out_len,
                         int *out_fd, int *stdout_open) {
    while (*stdout_open && *out_len > 0) {
        ssize_t w = write(STDOUT_FILENO, out_buf + *out_head, *out_len);
        if (w > 0) {
            *out_head += (size_t)w;
            *out_len -= (size_t)w;
        } else if (w < 0 && errno == EINTR) {
            continue;
        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            break;
        } else {
            *stdout_open = 0;
            *out_head = 0;
            *out_len = 0;
            if (*out_fd >= 0) {
                close(*out_fd);
                *out_fd = -1;
            }
            return;
        }
    }
    if (*out_len == 0) {
        *out_head = 0;
    }
}

static int kill_group_and_reap(pid_t child) {
    /* Child is alive or an unreaped zombie, so PGID `child` cannot be recycled yet. */
    (void)kill(-child, SIGKILL);

    int status = 0;
    for (;;) {
        pid_t r = waitpid(child, &status, 0);
        if (r == child) {
            return status;
        }
        if (r < 0 && errno == EINTR) {
            continue;
        }
        return 0;
    }
}

static int stop_child(pid_t child, int64_t grace_ms, int sigchld_rfd) {
    (void)kill(-child, SIGTERM);

    int64_t now = now_ms();
    int64_t deadline = (grace_ms > INT64_MAX - now) ? INT64_MAX : now + grace_ms;

    for (;;) {
        drain_fd(sigchld_rfd);

        siginfo_t si;
        memset(&si, 0, sizeof(si));
        int wr = waitid(P_PID, (id_t)child, &si, WEXITED | WNOHANG | WNOWAIT);
        if (wr == 0 && si.si_pid == child) {
            break;
        }
        if (wr < 0) {
            if (errno == EINTR) {
                continue;
            }
            break;
        }

        int64_t rem = deadline - now_ms();
        if (rem <= 0) {
            break;
        }
        int wait_ms = (rem > 60000) ? 60000 : (int)rem;
        struct pollfd pfd = { .fd = sigchld_rfd, .events = POLLIN, .revents = 0 };
        (void)poll(&pfd, 1, wait_ms);
    }

    return kill_group_and_reap(child);
}

static void finish(int status) {
    if (WIFEXITED(status)) {
        _exit(WEXITSTATUS(status));
    }
    if (WIFSIGNALED(status)) {
        _exit(128 + WTERMSIG(status));
    }
    _exit(1);
}

int main(int argc, char **argv) {
    if (argc < 7) {
        if (argc >= 2 && argv[1][0] != '\0') {
            fail_start(argv[1], "invalid arguments", NULL, 0);
        }
        return 2;
    }

    const char *nonce = argv[1];
    int64_t feed = 0;
    const char *dir = argv[3];
    int64_t grace_ms = 0;
    size_t stdin_max_bytes = 0;

    if (parse_i64(argv[2], &feed) != 0 || (feed != -1 && feed != -2)) {
        fail_start(nonce, "invalid feed mode", NULL, 0);
    }
    if (parse_i64(argv[4], &grace_ms) != 0 || grace_ms < 0) {
        fail_start(nonce, "invalid grace_ms", NULL, 0);
    }
    if (parse_size(argv[5], &stdin_max_bytes) != 0) {
        fail_start(nonce, "invalid stdin_max_bytes", NULL, 0);
    }

    if (chdir(dir) != 0) {
        fail_start(nonce, "cannot enter the working directory ", dir, errno);
    }

    int go_pipe[2] = { -1, -1 };
    if (make_pipe(go_pipe, 0, 0) != 0) {
        fail_start(nonce, "pipe failed", NULL, errno);
    }

    int sigchld_pipe[2] = { -1, -1 };
    if (make_pipe(sigchld_pipe, 1, 1) != 0) {
        fail_start(nonce, "sigchld pipe failed", NULL, errno);
    }

    int in_pipe[2] = { -1, -1 };
    if (feed == -2 && make_pipe(in_pipe, 0, 1) != 0) {
        fail_start(nonce, "input pipe failed", NULL, errno);
    }

    /* Proxy stdout/stderr for non-streaming commands (feed == -1) so the watchdog stays alive
     * watching STDIN_FILENO for BEAM death while stdout-holding background children drain. */
    int out_pipe[2] = { -1, -1 };
    if (feed == -1 && make_pipe(out_pipe, 1, 0) != 0) {
        fail_start(nonce, "output pipe failed", NULL, errno);
    }

    /* Block SIGTERM across fork so the child never inherits SIG_IGN and the parent
     * cannot miss ignoring it; unblock SIGCHLD in both so poll(-1) always wakes. */
    sigset_t old_mask, block_mask, unblocked_mask;
    sigemptyset(&block_mask);
    sigaddset(&block_mask, SIGTERM);
    if (sigprocmask(SIG_BLOCK, &block_mask, &old_mask) != 0) {
        fail_start(nonce, "sigprocmask failed", NULL, errno);
    }
    unblocked_mask = old_mask;
    sigdelset(&unblocked_mask, SIGTERM);
    sigdelset(&unblocked_mask, SIGCHLD);

    g_sigchld_wfd = sigchld_pipe[1];
    (void)set_signal(SIGPIPE, SIG_IGN, 0);
    (void)set_signal(SIGCHLD, on_sigchld, SA_NOCLDSTOP | SA_RESTART);

    pid_t child = fork();
    if (child < 0) {
        fail_start(nonce, "fork failed", NULL, errno);
    }

    if (child == 0) {
        close(go_pipe[1]);
        close(sigchld_pipe[0]);
        close(sigchld_pipe[1]);
        if (feed == -2) {
            close(in_pipe[1]);
        }
        if (out_pipe[0] >= 0) {
            close(out_pipe[0]);
        }

        (void)setpgid(0, 0);
        (void)set_signal(SIGTERM, SIG_DFL, 0);
        (void)set_signal(SIGHUP, SIG_DFL, 0);
        (void)set_signal(SIGPIPE, SIG_DFL, 0);
        (void)set_signal(SIGCHLD, SIG_DFL, 0);
        (void)sigprocmask(SIG_SETMASK, &unblocked_mask, NULL);

        char go = 0;
        ssize_t n;
        do {
            n = read(go_pipe[0], &go, 1);
        } while (n < 0 && errno == EINTR);
        if (n <= 0) {
            _exit(0);
        }
        close(go_pipe[0]);

        if (out_pipe[1] >= 0) {
            if (dup2(out_pipe[1], STDOUT_FILENO) < 0 || dup2(out_pipe[1], STDERR_FILENO) < 0) {
                int err = errno;
                const char *msg = strerror(err);
                (void)write_all(STDOUT_FILENO, "cannot bind stdout: ", 20);
                (void)write_all(STDOUT_FILENO, msg, strlen(msg));
                (void)write_all(STDOUT_FILENO, "\n", 1);
                _exit(127);
            }
            if (out_pipe[1] != STDOUT_FILENO && out_pipe[1] != STDERR_FILENO) {
                close(out_pipe[1]);
            }
        }

        if (feed == -2) {
            if (dup2(in_pipe[0], STDIN_FILENO) < 0) {
                int err = errno;
                const char *msg = strerror(err);
                (void)write_all(STDOUT_FILENO, "cannot bind stdin: ", 19);
                (void)write_all(STDOUT_FILENO, msg, strlen(msg));
                (void)write_all(STDOUT_FILENO, "\n", 1);
                _exit(127);
            }
            if (in_pipe[0] != STDIN_FILENO) {
                close(in_pipe[0]);
            }
        } else {
            int devnull = open("/dev/null", O_RDONLY);
            if (devnull < 0 || dup2(devnull, STDIN_FILENO) < 0) {
                int err = errno;
                const char *msg = strerror(err);
                (void)write_all(STDOUT_FILENO, "cannot open /dev/null: ", 23);
                (void)write_all(STDOUT_FILENO, msg, strlen(msg));
                (void)write_all(STDOUT_FILENO, "\n", 1);
                _exit(127);
            }
            if (devnull != STDIN_FILENO) {
                close(devnull);
            }
        }

        execvp(argv[6], &argv[6]);
        int err = errno;
        const char *msg = strerror(err);
        (void)write_all(STDOUT_FILENO, "cannot run ", 11);
        (void)write_all(STDOUT_FILENO, argv[6], strlen(argv[6]));
        (void)write_all(STDOUT_FILENO, ": ", 2);
        (void)write_all(STDOUT_FILENO, msg, strlen(msg));
        (void)write_all(STDOUT_FILENO, "\n", 1);
        _exit(127);
    }

    (void)set_signal(SIGTERM, SIG_IGN, 0);
    (void)sigprocmask(SIG_SETMASK, &unblocked_mask, NULL);

    close(go_pipe[0]);
    if (feed == -2) {
        close(in_pipe[0]);
    }
    if (out_pipe[1] >= 0) {
        close(out_pipe[1]);
    }
    (void)setpgid(child, child);

    char pid_str[32];
    int pid_len = snprintf(pid_str, sizeof(pid_str), " %ld\n", (long)child);
    if (pid_len <= 0 || (size_t)pid_len >= sizeof(pid_str) ||
        write_marker_line(nonce, pid_str, (size_t)pid_len) != 0) {
        close(go_pipe[1]);
        if (feed == -2) {
            close(in_pipe[1]);
        }
        if (out_pipe[0] >= 0) {
            close(out_pipe[0]);
        }
        (void)kill_group_and_reap(child);
        _exit(0);
    }

    char go = 0;
    ssize_t go_read;
    do {
        go_read = read(STDIN_FILENO, &go, 1);
    } while (go_read < 0 && errno == EINTR);

    if (go_read == 1) {
        (void)write_all(go_pipe[1], "g", 1);
        close(go_pipe[1]);
    } else {
        close(go_pipe[1]);
        if (feed == -2) {
            close(in_pipe[1]);
        }
        if (out_pipe[0] >= 0) {
            close(out_pipe[0]);
        }
        (void)kill_group_and_reap(child);
        _exit(0);
    }

    int in_fd = (feed == -2) ? in_pipe[1] : -1;
    int feed_open = (feed == -2) ? 1 : 0;
    int out_fd = out_pipe[0];
    int stdout_open = (out_fd >= 0) ? 1 : 0;
    if (out_fd >= 0 && set_nonblock(STDOUT_FILENO) != 0) {
        (void)kill_group_and_reap(child);
        _exit(0);
    }

    int child_exited = 0;
    StdinBuf sb = { NULL, 0, 0, 0 };
    uint8_t chunk[65536];
    uint8_t out_buf[65536];
    size_t out_head = 0;
    size_t out_len = 0;

    for (;;) {
        if (in_fd >= 0 && !feed_open && sb.len == 0) {
            close(in_fd);
            in_fd = -1;
            buf_free(&sb);
        }

        if (!child_exited) {
            drain_fd(sigchld_pipe[0]);
            siginfo_t si;
            memset(&si, 0, sizeof(si));
            int wr = waitid(P_PID, (id_t)child, &si, WEXITED | WNOHANG | WNOWAIT);
            if (wr == 0 && si.si_pid == child) {
                child_exited = 1;
            }
        }

        if (child_exited && out_fd < 0 && (out_len == 0 || !stdout_open)) {
            /* Kill surviving group members if the port already closed (BEAM death);
             * otherwise reap only the leader so detached-hook release handles cleanup. */
            struct pollfd in_check = { .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
            int status = 0;
            if (poll(&in_check, 1, 0) > 0 &&
                (in_check.revents & (POLLHUP | POLLERR | POLLNVAL))) {
                status = kill_group_and_reap(child);
            } else {
                while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
            }
            if (in_fd >= 0) {
                close(in_fd);
            }
            buf_free(&sb);
            finish(status);
        }

        struct pollfd fds[5];
        nfds_t nfds = 0;
        fds[nfds++] = (struct pollfd){ .fd = STDIN_FILENO, .events = POLLIN, .revents = 0 };
        int sig_idx = -1;
        if (!child_exited) {
            sig_idx = (int)nfds;
            fds[nfds++] = (struct pollfd){ .fd = sigchld_pipe[0], .events = POLLIN, .revents = 0 };
        }
        int in_idx = -1;
        if (in_fd >= 0 && sb.len > 0) {
            in_idx = (int)nfds;
            fds[nfds++] = (struct pollfd){ .fd = in_fd, .events = POLLOUT, .revents = 0 };
        }
        int out_r_idx = -1;
        if (out_fd >= 0 && out_len == 0) {
            out_r_idx = (int)nfds;
            fds[nfds++] = (struct pollfd){ .fd = out_fd, .events = POLLIN, .revents = 0 };
        }
        int out_w_idx = -1;
        if (stdout_open && out_len > 0) {
            out_w_idx = (int)nfds;
            fds[nfds++] = (struct pollfd){ .fd = STDOUT_FILENO, .events = POLLOUT, .revents = 0 };
        }

        (void)sig_idx;
        int ready = poll(fds, nfds, -1);
        if (ready < 0) {
            if (errno == EINTR) {
                continue;
            }
            int s = stop_child(child, grace_ms, sigchld_pipe[0]);
            buf_free(&sb);
            finish(s);
        }

        if (out_w_idx >= 0 && (fds[out_w_idx].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            flush_stdout(out_buf, &out_head, &out_len, &out_fd, &stdout_open);
        }

        if (out_r_idx >= 0 && out_fd >= 0 &&
            (fds[out_r_idx].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL))) {
            ssize_t n = read(out_fd, out_buf, sizeof(out_buf));
            if (n > 0) {
                out_head = 0;
                out_len = (size_t)n;
                flush_stdout(out_buf, &out_head, &out_len, &out_fd, &stdout_open);
            } else if (n == 0 || (n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK)) {
                close(out_fd);
                out_fd = -1;
            }
        }

        if (in_idx >= 0 && (fds[in_idx].revents & (POLLOUT | POLLERR | POLLHUP | POLLNVAL))) {
            flush_buf(&sb, &in_fd, &feed_open);
        }

        if (fds[0].revents & (POLLIN | POLLHUP | POLLERR | POLLNVAL)) {
            ssize_t got = read(STDIN_FILENO, chunk, sizeof(chunk));
            if (got < 0) {
                if (errno == EINTR) {
                    continue;
                }
                (void)stop_child(child, grace_ms, sigchld_pipe[0]);
                buf_free(&sb);
                _exit(0);
            }
            if (got == 0) {
                (void)stop_child(child, grace_ms, sigchld_pipe[0]);
                buf_free(&sb);
                _exit(0);
            }
            if (in_fd >= 0 && feed_open) {
                size_t take = (size_t)got;
                uint8_t *nul = memchr(chunk, '\0', take);
                if (nul != NULL) {
                    take = (size_t)(nul - chunk);
                    feed_open = 0;
                }
                size_t offset = 0;
                if (sb.len == 0 && take > 0) {
                    while (offset < take) {
                        ssize_t w = write(in_fd, chunk + offset, take - offset);
                        if (w > 0) {
                            offset += (size_t)w;
                        } else if (w < 0 && errno == EINTR) {
                            continue;
                        } else if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
                            break;
                        } else {
                            close(in_fd);
                            in_fd = -1;
                            feed_open = 0;
                            buf_free(&sb);
                            offset = take;
                            break;
                        }
                    }
                }
                if (in_fd >= 0 && offset < take) {
                    flush_buf(&sb, &in_fd, &feed_open);
                    if (in_fd >= 0 &&
                        append_buf(&sb, chunk + offset, take - offset, stdin_max_bytes) != 0) {
                        int s = stop_child(child, grace_ms, sigchld_pipe[0]);
                        buf_free(&sb);
                        finish(s);
                    }
                }
            }
        }
    }
}
