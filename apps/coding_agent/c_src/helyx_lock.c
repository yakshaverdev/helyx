#define _POSIX_C_SOURCE 200809L
#define _DEFAULT_SOURCE
#define _DARWIN_C_SOURCE

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

#define MAX_FIELD_BYTES (1024U * 1024U)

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

static void write_line(const char *a, const char *b, const char *c) {
    size_t la = a ? strlen(a) : 0;
    size_t lb = b ? strlen(b) : 0;
    size_t lc = c ? strlen(c) : 0;
    size_t total = la + lb + lc + 1;
    char stack_buf[512];
    char *buf = (total <= sizeof(stack_buf)) ? stack_buf : malloc(total);
    if (buf == NULL) {
        return;
    }
    size_t off = 0;
    if (la > 0) {
        memcpy(buf + off, a, la);
        off += la;
    }
    if (lb > 0) {
        memcpy(buf + off, b, lb);
        off += lb;
    }
    if (lc > 0) {
        memcpy(buf + off, c, lc);
        off += lc;
    }
    buf[off++] = '\n';
    (void)write_all(STDOUT_FILENO, buf, off);
    if (buf != stack_buf) {
        free(buf);
    }
}

static int read_exact(int fd, void *data, size_t len) {
    uint8_t *p = (uint8_t *)data;
    while (len > 0) {
        ssize_t n = read(fd, p, len);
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

static void wipe_bytes(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len-- > 0) {
        *p++ = 0;
    }
}

static int read_field(char **out_buf, size_t *out_len) {
    uint8_t hdr[4];
    if (read_exact(STDIN_FILENO, hdr, sizeof(hdr)) != 0) {
        return -1;
    }
    uint32_t len = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
                   ((uint32_t)hdr[2] << 8) | (uint32_t)hdr[3];
    if (len > MAX_FIELD_BYTES) {
        return -1;
    }
    char *buf = malloc((size_t)len + 1);
    if (buf == NULL) {
        return -1;
    }
    if (len > 0 && read_exact(STDIN_FILENO, buf, (size_t)len) != 0) {
        wipe_bytes(buf, (size_t)len);
        free(buf);
        return -1;
    }
    buf[len] = '\0';
    *out_buf = buf;
    *out_len = (size_t)len;
    return 0;
}

static int valid_path(const char *path, size_t len) {
    return len > 0 && memchr(path, '\0', len) == NULL;
}

int main(int argc, char **argv) {
    if (argc != 3 || argv[1][0] == '\0' || argv[2][0] == '\0') {
        return 2;
    }

    const char *nonce = argv[1];
    const char *lock_path = argv[2];

    (void)signal(SIGPIPE, SIG_IGN);

    int lock_fd = open(lock_path, O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_NOFOLLOW, 0600);
    if (lock_fd < 0) {
        write_line(nonce, " error ", strerror(errno));
        return 0;
    }

    struct stat st;
    if (fstat(lock_fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        write_line(nonce, " error ", "not a regular file");
        close(lock_fd);
        return 0;
    }

    if (flock(lock_fd, LOCK_EX | LOCK_NB) != 0) {
#if EWOULDBLOCK != EAGAIN
        if (errno == EWOULDBLOCK || errno == EAGAIN) {
#else
        if (errno == EWOULDBLOCK) {
#endif
            write_line(nonce, " locked", NULL);
        } else {
            write_line(nonce, " error ", strerror(errno));
        }
        close(lock_fd);
        return 0;
    }

    write_line(nonce, " ok", NULL);

    for (;;) {
        uint8_t op = 0;
        if (read_exact(STDIN_FILENO, &op, 1) != 0) {
            break;
        }

        if (op == 'r') {
            char *file = NULL;
            size_t file_len = 0;
            if (read_field(&file, &file_len) != 0) {
                break;
            }
            if (!valid_path(file, file_len)) {
                write_line("fail ", "invalid path", NULL);
            } else if (unlink(file) == 0 || errno == ENOENT) {
                write_line("done", NULL, NULL);
            } else {
                write_line("fail ", strerror(errno), NULL);
            }
            free(file);
        } else if (op == 'w') {
            char *file = NULL;
            char *data = NULL;
            size_t file_len = 0;
            size_t data_len = 0;
            if (read_field(&file, &file_len) != 0) {
                break;
            }
            if (read_field(&data, &data_len) != 0) {
                free(file);
                break;
            }
            if (!valid_path(file, file_len)) {
                write_line("fail ", "invalid path", NULL);
                wipe_bytes(data, data_len);
                free(data);
                free(file);
                continue;
            }

            char *tmp = malloc(file_len + 5);
            if (tmp == NULL) {
                write_line("fail ", strerror(ENOMEM), NULL);
                wipe_bytes(data, data_len);
                free(data);
                free(file);
                continue;
            }
            memcpy(tmp, file, file_len);
            memcpy(tmp + file_len, ".tmp", 5);

            (void)unlink(tmp);
            int err = 0;
            int out = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
            if (out < 0) {
                err = errno;
            } else {
                if (fchmod(out, 0600) != 0 || write_all(out, data, data_len) != 0) {
                    err = errno;
                    close(out);
                } else if (close(out) != 0) {
                    err = errno;
                } else if (rename(tmp, file) != 0) {
                    err = errno;
                }
            }

            if (err != 0) {
                (void)unlink(tmp);
                write_line("fail ", strerror(err), NULL);
            } else {
                write_line("done", NULL, NULL);
            }

            wipe_bytes(data, data_len);
            free(tmp);
            free(data);
            free(file);
        } else {
            break;
        }
    }

    close(lock_fd);
    return 0;
}
