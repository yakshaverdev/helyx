#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define TERM_TRIES 20
#define TERM_INTERVAL_MS 1000
#define MAX_STOP_SIGNALS 128

static volatile sig_atomic_t g_stop = 0;
static volatile sig_atomic_t g_wake_wfd = -1;

static void wake_parent(char tag) {
    int fd = (int)g_wake_wfd;
    if (fd >= 0) {
        ssize_t r = write(fd, &tag, 1);
        (void)r;
    }
}

static void on_stop_signal(int sig) {
    (void)sig;
    int saved = errno;
    g_stop++;
    wake_parent('s');
    errno = saved;
}

static void on_sigchld(int sig) {
    (void)sig;
    int saved = errno;
    wake_parent('c');
    errno = saved;
}

static int64_t now_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (int64_t)ts.tv_sec * 1000 + (int64_t)(ts.tv_nsec / 1000000);
}

static void write_err(const char *a, const char *b, const char *c) {
    const char *parts[3] = { a, b, c };
    for (int i = 0; i < 3; i++) {
        if (parts[i] == NULL) {
            continue;
        }
        const uint8_t *p = (const uint8_t *)parts[i];
        size_t len = strlen(parts[i]);
        while (len > 0) {
            ssize_t n = write(STDERR_FILENO, p, len);
            if (n > 0) {
                p += (size_t)n;
                len -= (size_t)n;
            } else if (n < 0 && errno == EINTR) {
                continue;
            } else {
                return;
            }
        }
    }
}

static int set_pipe_flags(int fd) {
    int fd_flags = fcntl(fd, F_GETFD);
    int fl_flags = fcntl(fd, F_GETFL);
    if (fd_flags < 0 || fl_flags < 0) {
        return -1;
    }
    if (fcntl(fd, F_SETFD, fd_flags | FD_CLOEXEC) != 0 ||
        fcntl(fd, F_SETFL, fl_flags | O_NONBLOCK) != 0) {
        return -1;
    }
    return 0;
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

static const int k_base_stop_signals[] = {
    SIGHUP,
    SIGINT,
    SIGQUIT,
    SIGALRM,
    SIGTERM,
    SIGUSR1,
    SIGUSR2,
    SIGPIPE,
#if !defined(__APPLE__) && defined(SIGIO)
    SIGIO,
#endif
#ifdef SIGSTKFLT
    SIGSTKFLT,
#endif
#ifdef SIGXCPU
    SIGXCPU,
#endif
#ifdef SIGXFSZ
    SIGXFSZ,
#endif
#ifdef SIGVTALRM
    SIGVTALRM,
#endif
#ifdef SIGPROF
    SIGPROF,
#endif
#ifdef SIGPWR
    SIGPWR,
#endif
};

static size_t collect_stop_signals(int out[MAX_STOP_SIGNALS]) {
    size_t count = 0;
    size_t base_n = sizeof(k_base_stop_signals) / sizeof(k_base_stop_signals[0]);
    for (size_t i = 0; i < base_n && count < MAX_STOP_SIGNALS; i++) {
        out[count++] = k_base_stop_signals[i];
    }
#if defined(SIGRTMIN) && defined(SIGRTMAX)
    int rtmin = SIGRTMIN;
    int rtmax = SIGRTMAX;
    for (int sig = rtmin; sig <= rtmax && count < MAX_STOP_SIGNALS; sig++) {
        out[count++] = sig;
    }
#endif
    return count;
}

int main(int argc, char **argv) {
    if (argc < 2 || argv[1][0] == '\0') {
        write_err("helyx: missing command\n", NULL, NULL);
        return 2;
    }

    int wake_pipe[2] = { -1, -1 };
    if (pipe(wake_pipe) != 0 || set_pipe_flags(wake_pipe[0]) != 0 ||
        set_pipe_flags(wake_pipe[1]) != 0) {
        write_err("helyx: pipe: ", strerror(errno), "\n");
        return 1;
    }

    int stop_signals[MAX_STOP_SIGNALS];
    int caught[MAX_STOP_SIGNALS];
    size_t n_sigs = collect_stop_signals(stop_signals);
    memset(caught, 0, sizeof(caught));

    sigset_t old_mask, block_mask, unblocked_mask;
    sigemptyset(&block_mask);
    sigaddset(&block_mask, SIGCHLD);
    for (size_t i = 0; i < n_sigs; i++) {
        sigaddset(&block_mask, stop_signals[i]);
    }
    if (sigprocmask(SIG_BLOCK, &block_mask, &old_mask) != 0) {
        write_err("helyx: sigprocmask: ", strerror(errno), "\n");
        return 1;
    }
    unblocked_mask = old_mask;
    sigdelset(&unblocked_mask, SIGCHLD);

    g_wake_wfd = wake_pipe[1];

    struct sigaction chld_sa;
    memset(&chld_sa, 0, sizeof(chld_sa));
    chld_sa.sa_handler = on_sigchld;
    sigemptyset(&chld_sa.sa_mask);
    chld_sa.sa_flags = SA_NOCLDSTOP | SA_RESTART;
    (void)sigaction(SIGCHLD, &chld_sa, NULL);

    for (size_t i = 0; i < n_sigs; i++) {
        int sig = stop_signals[i];
        struct sigaction cur;
        if (sigaction(sig, NULL, &cur) == 0 && cur.sa_handler == SIG_IGN) {
            continue;
        }
        struct sigaction sa;
        memset(&sa, 0, sizeof(sa));
        sa.sa_handler = on_stop_signal;
        sigemptyset(&sa.sa_mask);
        sa.sa_flags = SA_RESTART;
        if (sigaction(sig, &sa, NULL) == 0) {
            caught[i] = 1;
            sigdelset(&unblocked_mask, sig);
        }
    }

    pid_t pid = fork();
    if (pid < 0) {
        write_err("helyx: fork: ", strerror(errno), "\n");
        return 1;
    }

    if (pid == 0) {
        close(wake_pipe[0]);
        close(wake_pipe[1]);
        (void)setpgid(0, 0);

        struct sigaction dfl;
        memset(&dfl, 0, sizeof(dfl));
        dfl.sa_handler = SIG_DFL;
        sigemptyset(&dfl.sa_mask);
        (void)sigaction(SIGCHLD, &dfl, NULL);
        for (size_t i = 0; i < n_sigs; i++) {
            if (caught[i]) {
                (void)sigaction(stop_signals[i], &dfl, NULL);
            }
        }
        (void)sigprocmask(SIG_SETMASK, &old_mask, NULL);

        execvp(argv[1], &argv[1]);
        write_err("helyx: ", argv[1], ": ");
        write_err(strerror(errno), "\n", NULL);
        _exit(127);
    }

    (void)setpgid(pid, pid);
    (void)sigprocmask(SIG_SETMASK, &unblocked_mask, NULL);

    sig_atomic_t sent = 0;
    int ticks = 0;
    int64_t next_ms = 0;

    for (;;) {
        drain_fd(wake_pipe[0]);

        int status = 0;
        pid_t r = waitpid(pid, &status, WNOHANG);
        if (r == pid) {
            if (WIFEXITED(status)) {
                _exit(WEXITSTATUS(status));
            }
            if (WIFSIGNALED(status)) {
                _exit(128 + WTERMSIG(status));
            }
            _exit(1);
        }

        int64_t now = now_ms();
        sig_atomic_t stop = g_stop;
        if (stop > sent) {
            sent = stop;
            next_ms = now + TERM_INTERVAL_MS;
            (void)kill(pid, SIGTERM);
        } else if (stop > 0 && ticks < TERM_TRIES && now >= next_ms) {
            ticks++;
            next_ms = now + TERM_INTERVAL_MS;
            (void)kill(pid, SIGTERM);
        }

        int timeout_ms = -1;
        if (stop > 0 && ticks < TERM_TRIES) {
            int64_t rem = next_ms - now_ms();
            timeout_ms = (rem <= 0) ? 0 : (rem > INT_MAX ? INT_MAX : (int)rem);
        }

        struct pollfd pfd = { .fd = wake_pipe[0], .events = POLLIN, .revents = 0 };
        (void)poll(&pfd, 1, timeout_ms);
    }
}
