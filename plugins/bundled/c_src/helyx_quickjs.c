#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <time.h>
#include <unistd.h>

#include "quickjs/quickjs.h"

#define MAX_FRAME_BYTES (2u * 1024u * 1024u)
#define READ_BUF_BYTES (64u * 1024u)
#define DEFAULT_HEAP_BYTES (64u * 1024u * 1024u)
#define DEFAULT_STACK_BYTES (512u * 1024u)
#define DEFAULT_CPU_MS 2000u

typedef struct {
    uint64_t cpu_budget_ms;
    uint64_t active_used_ms;
    uint64_t active_start_ms;
    bool active;
    bool timed_out;
} ExecBudget;

typedef struct {
    char buf[READ_BUF_BYTES];
    size_t pos;
    size_t len;
} FrameReader;

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0;
    }
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
}

static void budget_resume(ExecBudget *b) {
    b->active_start_ms = monotonic_ms();
    b->active = true;
}

static void budget_pause(ExecBudget *b) {
    if (b->active) {
        uint64_t now = monotonic_ms();
        if (now >= b->active_start_ms) {
            b->active_used_ms += now - b->active_start_ms;
        }
        b->active = false;
    }
}

static int interrupt_handler(JSContext *ctx, void *opaque) {
    (void)ctx;
    ExecBudget *b = (ExecBudget *)opaque;
    if (!b->active) {
        return 0;
    }
    uint64_t now = monotonic_ms();
    uint64_t elapsed = b->active_used_ms + (now >= b->active_start_ms ? (now - b->active_start_ms) : 0);
    if (elapsed >= b->cpu_budget_ms) {
        b->timed_out = true;
        return 1;
    }
    return 0;
}

static int write_exact(int fd, const uint8_t *buf, size_t n) {
    size_t sent = 0;
    while (sent < n) {
        ssize_t w = write(fd, buf + sent, n - sent);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        sent += (size_t)w;
    }
    return 0;
}

static int parse_hex4(const char *p, uint16_t *out) {
    uint16_t v = 0;
    for (int i = 0; i < 4; i++) {
        unsigned char c = (unsigned char)p[i];
        uint16_t d;
        if (c >= '0' && c <= '9') d = (uint16_t)(c - '0');
        else if (c >= 'a' && c <= 'f') d = (uint16_t)(10 + c - 'a');
        else if (c >= 'A' && c <= 'F') d = (uint16_t)(10 + c - 'A');
        else return 0;
        v = (uint16_t)((v << 4) | d);
    }
    *out = v;
    return 1;
}

static bool has_lone_surrogate_escape(const char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        if (s[i] == '\\' && i + 1 < len) {
            if (s[i + 1] == 'u' && i + 6 <= len) {
                uint16_t u1 = 0;
                if (parse_hex4(s + i + 2, &u1)) {
                    if (u1 >= 0xD800u && u1 <= 0xDBFFu) {
                        uint16_t u2 = 0;
                        if (i + 12 <= len && s[i + 6] == '\\' && s[i + 7] == 'u' &&
                            parse_hex4(s + i + 8, &u2) && u2 >= 0xDC00u && u2 <= 0xDFFFu) {
                            i += 12;
                            continue;
                        }
                        return true;
                    }
                    if (u1 >= 0xDC00u && u1 <= 0xDFFFu) {
                        return true;
                    }
                    i += 6;
                    continue;
                }
            }
            i += 2;
        } else {
            i += 1;
        }
    }
    return false;
}

static void sanitize_lone_surrogates_inplace(char *s, size_t len) {
    size_t i = 0;
    while (i < len) {
        if (s[i] == '\\' && i + 1 < len) {
            if (s[i + 1] == 'u' && i + 6 <= len) {
                uint16_t u1 = 0;
                if (parse_hex4(s + i + 2, &u1)) {
                    if (u1 >= 0xD800u && u1 <= 0xDBFFu) {
                        uint16_t u2 = 0;
                        if (i + 12 <= len && s[i + 6] == '\\' && s[i + 7] == 'u' &&
                            parse_hex4(s + i + 8, &u2) && u2 >= 0xDC00u && u2 <= 0xDFFFu) {
                            i += 12;
                            continue;
                        }
                        memcpy(s + i + 2, "fffd", 4);
                        i += 6;
                        continue;
                    }
                    if (u1 >= 0xDC00u && u1 <= 0xDFFFu) {
                        memcpy(s + i + 2, "fffd", 4);
                        i += 6;
                        continue;
                    }
                    i += 6;
                    continue;
                }
            }
            i += 2;
        } else {
            i += 1;
        }
    }
}

static int write_frame(const char *data, size_t len) {
    if (len > MAX_FRAME_BYTES) {
        return -1;
    }
    char *copy = NULL;
    const char *payload = data;
    if (len > 0 && has_lone_surrogate_escape(data, len)) {
        copy = (char *)malloc(len);
        if (!copy) {
            return -1;
        }
        memcpy(copy, data, len);
        sanitize_lone_surrogates_inplace(copy, len);
        payload = copy;
    }
    uint8_t rs = 0x1e;
    uint8_t nl = '\n';
    int rc = 0;
    if (write_exact(STDOUT_FILENO, &rs, 1) != 0 ||
        (len > 0 && write_exact(STDOUT_FILENO, (const uint8_t *)payload, len) != 0) ||
        write_exact(STDOUT_FILENO, &nl, 1) != 0) {
        rc = -1;
    }
    free(copy);
    return rc;
}

/* Buffered newline-delimited UTF-8 JSON reader. Returns 1 on frame, 0 on EOF, -1 on error. */
static int read_frame(FrameReader *rd, char **out_buf, size_t *out_len) {
    size_t cap = 4096;
    size_t len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        return -1;
    }
    for (;;) {
        if (rd->pos == rd->len) {
            ssize_t r = read(STDIN_FILENO, rd->buf, sizeof(rd->buf));
            if (r == 0) {
                free(buf);
                return len == 0 ? 0 : -1;
            }
            if (r < 0) {
                if (errno == EINTR) continue;
                free(buf);
                return -1;
            }
            rd->pos = 0;
            rd->len = (size_t)r;
        }

        const char *start = rd->buf + rd->pos;
        size_t avail = rd->len - rd->pos;
        const char *nl = (const char *)memchr(start, '\n', avail);
        size_t chunk = nl ? (size_t)(nl - start) : avail;

        if (len + chunk > MAX_FRAME_BYTES) {
            free(buf);
            return -1;
        }
        if (len + chunk + 1 > cap) {
            size_t next_cap = cap;
            while (next_cap < len + chunk + 1) {
                next_cap *= 2;
                if (next_cap > MAX_FRAME_BYTES + 1) next_cap = MAX_FRAME_BYTES + 1;
            }
            char *next = (char *)realloc(buf, next_cap);
            if (!next) {
                free(buf);
                return -1;
            }
            buf = next;
            cap = next_cap;
        }
        if (chunk > 0) {
            memcpy(buf + len, start, chunk);
            len += chunk;
        }
        rd->pos += chunk + (nl ? 1u : 0u);

        if (nl) {
            buf[len] = '\0';
            *out_buf = buf;
            *out_len = len;
            return 1;
        }
    }
}

static JSValue js_host_send(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) {
        return JS_ThrowTypeError(ctx, "missing frame");
    }
    size_t len = 0;
    const char *str = JS_ToCStringLen(ctx, &len, argv[0]);
    if (!str) {
        return JS_EXCEPTION;
    }
    if (len > MAX_FRAME_BYTES) {
        JS_FreeCString(ctx, str);
        return JS_ThrowRangeError(ctx, "frame exceeds maximum size");
    }
    int rc = write_frame(str, len);
    JS_FreeCString(ctx, str);
    if (rc != 0) {
        return JS_ThrowInternalError(ctx, "host write failed");
    }
    return JS_UNDEFINED;
}

static void emit_error_done(JSContext *ctx, const char *message) {
    JSValue obj = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, obj, "op", JS_NewString(ctx, "done"));
    JS_SetPropertyStr(ctx, obj, "ok", JS_FALSE);
    JS_SetPropertyStr(ctx, obj, "error", JS_NewString(ctx, message ? message : "script error"));
    JSValue json = JS_JSONStringify(ctx, obj, JS_UNDEFINED, JS_UNDEFINED);
    JS_FreeValue(ctx, obj);
    if (!JS_IsException(json)) {
        size_t len = 0;
        const char *s = JS_ToCStringLen(ctx, &len, json);
        if (s) {
            (void)write_frame(s, len);
            JS_FreeCString(ctx, s);
        }
    }
    JS_FreeValue(ctx, json);
}

static bool drain_jobs(JSRuntime *rt, ExecBudget *budget, char *err_buf, size_t err_cap) {
    JSContext *pctx = NULL;
    while (!budget->timed_out) {
        int err = JS_ExecutePendingJob(rt, &pctx);
        if (err <= 0) {
            if (err < 0) {
                JSValue exc = JS_GetException(pctx);
                if (err_buf && err_cap > 0 && err_buf[0] == '\0') {
                    const char *s = JS_ToCString(pctx, exc);
                    if (s && *s) {
                        snprintf(err_buf, err_cap, "%s", s);
                        JS_FreeCString(pctx, s);
                    } else {
                        if (s) JS_FreeCString(pctx, s);
                        snprintf(err_buf, err_cap, "script execution failed (out of memory or uncaught job error)");
                    }
                }
                JS_FreeValue(pctx, exc);
                return false;
            }
            break;
        }
    }
    return true;
}

static const char *PRELUDE =
    "(() => {\n"
    "  const MAX_OUT_CHARS = 262144;\n"
    "  const MAX_ERR_CHARS = 4096;\n"
    "  const jsonStringify = JSON.stringify;\n"
    "  const jsonParse = JSON.parse;\n"
    "  let nextId = 1;\n"
    "  let closed = false;\n"
    "  const pending = new Map();\n"
    "  const output = [];\n"
    "  let outChars = 0;\n"
    "  let state = 'idle';\n"
    "  let resultValue = undefined;\n"
    "  let resultError = null;\n"
    "  const send = globalThis.__host_send;\n"
    "  delete globalThis.__host_send;\n"
    "  function formatError(e) {\n"
    "    let msg;\n"
    "    try { msg = String(e); } catch { msg = 'script error'; }\n"
    "    let stack = '';\n"
    "    try {\n"
    "      if (e && e.stack) stack = String(e.stack).trim();\n"
    "    } catch {}\n"
    "    const full = stack && !stack.startsWith(msg) ? msg + '\\n' + stack : (stack || msg);\n"
    "    return full.length > MAX_ERR_CHARS ? full.slice(0, MAX_ERR_CHARS) : full;\n"
    "  }\n"
    "  function pushText(val) {\n"
    "    let s;\n"
    "    if (typeof val === 'string') s = val;\n"
    "    else if (val === undefined) s = 'undefined';\n"
    "    else { try { s = jsonStringify(val); } catch { s = String(val); } }\n"
    "    if (outChars + s.length > MAX_OUT_CHARS) {\n"
    "      throw new RangeError('output exceeded ' + MAX_OUT_CHARS + ' characters');\n"
    "    }\n"
    "    output.push(s);\n"
    "    outChars += s.length;\n"
    "  }\n"
    "  function request(payload) {\n"
    "    if (closed) {\n"
    "      return Promise.reject(new Error('codemode bridge is closed'));\n"
    "    }\n"
    "    const id = nextId++;\n"
    "    let encoded;\n"
    "    try {\n"
    "      encoded = jsonStringify({ ...payload, id });\n"
    "    } catch (e) {\n"
    "      return Promise.reject(e);\n"
    "    }\n"
    "    return new Promise((resolve, reject) => {\n"
    "      pending.set(id, { resolve, reject });\n"
    "      try {\n"
    "        send(encoded);\n"
    "      } catch (e) {\n"
    "        pending.delete(id);\n"
    "        reject(e);\n"
    "      }\n"
    "    });\n"
    "  }\n"
    "  function call(name, args) {\n"
    "    if (typeof name !== 'string' || !name) {\n"
    "      return Promise.reject(new TypeError('tool name must be a non-empty string'));\n"
    "    }\n"
    "    return request({ op: 'call', name, args: args === undefined ? {} : args });\n"
    "  }\n"
    "  function search(query, limit) {\n"
    "    return request({ op: 'search', query: String(query ?? ''), limit: limit === undefined ? 10 : limit });\n"
    "  }\n"
    "  function describe(name) {\n"
    "    return request({ op: 'describe', name: String(name ?? '') });\n"
    "  }\n"
    "  const tools = new Proxy(Object.create(null), {\n"
    "    get(_t, prop) {\n"
    "      if (typeof prop !== 'string') return undefined;\n"
    "      return (args) => call(prop, args);\n"
    "    }\n"
    "  });\n"
    "  const fmt = (args) => args.map(a => typeof a === 'string' ? a : (() => { try { return jsonStringify(a); } catch { return String(a); } })()).join(' ');\n"
    "  globalThis.call = call;\n"
    "  globalThis.tools = tools;\n"
    "  globalThis.search = search;\n"
    "  globalThis.describe = describe;\n"
    "  globalThis.text = pushText;\n"
    "  globalThis.console = Object.freeze({\n"
    "    log: (...a) => pushText(fmt(a)),\n"
    "    info: (...a) => pushText(fmt(a)),\n"
    "    warn: (...a) => pushText(fmt(a)),\n"
    "    error: (...a) => pushText(fmt(a)),\n"
    "    debug: (...a) => pushText(fmt(a))\n"
    "  });\n"
    "  const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;\n"
    "  globalThis.__helyx = {\n"
    "    start(code) {\n"
    "      state = 'pending';\n"
    "      let fn;\n"
    "      try {\n"
    "        fn = new AsyncFunction(code);\n"
    "      } catch (e) {\n"
    "        state = 'rejected';\n"
    "        resultError = formatError(e);\n"
    "        return;\n"
    "      }\n"
    "      Promise.resolve().then(() => fn()).then(\n"
    "        (v) => { state = 'resolved'; resultValue = v; },\n"
    "        (e) => { state = 'rejected'; resultError = formatError(e); }\n"
    "      );\n"
    "    },\n"
    "    deliver(msg) {\n"
    "      const entry = pending.get(msg.id);\n"
    "      if (!entry) return;\n"
    "      pending.delete(msg.id);\n"
    "      if (msg.ok) entry.resolve(msg.value);\n"
    "      else entry.reject(new Error(String(msg.error ?? 'tool call failed')));\n"
    "    },\n"
    "    status() { return state; },\n"
    "    pendingCount() { return pending.size; },\n"
    "    finish() {\n"
    "      closed = true;\n"
    "      const frame = {\n"
    "        op: 'done',\n"
    "        ok: state === 'resolved' && pending.size === 0,\n"
    "        output,\n"
    "        pending: pending.size\n"
    "      };\n"
    "      if (state === 'resolved' && pending.size > 0) {\n"
    "        frame.error = 'script resolved with ' + pending.size + ' unfinished tool call(s)';\n"
    "      } else if (state === 'resolved') {\n"
    "        try {\n"
    "          if (resultValue !== undefined) {\n"
    "            const serialized = jsonStringify(resultValue);\n"
    "            if (serialized === undefined) {\n"
    "              frame.has_value = false;\n"
    "            } else {\n"
    "              frame.value = jsonParse(serialized);\n"
    "              frame.has_value = true;\n"
    "            }\n"
    "          } else {\n"
    "            frame.has_value = false;\n"
    "          }\n"
    "        } catch (e) {\n"
    "          frame.ok = false;\n"
    "          frame.error = 'return value is not JSON-serializable: ' + formatError(e);\n"
    "        }\n"
    "      } else {\n"
    "        frame.error = resultError || 'script failed';\n"
    "      }\n"
    "      send(jsonStringify(frame));\n"
    "    }\n"
    "  };\n"
    "})();\n";

static uint64_t parse_u64(const char *s, uint64_t fallback) {
    if (!s || !*s) return fallback;
    char *end = NULL;
    unsigned long long v = strtoull(s, &end, 10);
    if (!end || *end != '\0' || v == 0) return fallback;
    return (uint64_t)v;
}

int main(int argc, char **argv) {
    uint64_t heap_bytes = DEFAULT_HEAP_BYTES;
    uint64_t cpu_ms = DEFAULT_CPU_MS;

    for (int i = 1; i + 1 < argc; i += 2) {
        if (strcmp(argv[i], "--heap-bytes") == 0) {
            heap_bytes = parse_u64(argv[i + 1], DEFAULT_HEAP_BYTES);
        } else if (strcmp(argv[i], "--cpu-ms") == 0) {
            cpu_ms = parse_u64(argv[i + 1], DEFAULT_CPU_MS);
        }
    }

    rlim_t cpu_secs = (rlim_t)((cpu_ms / 1000u) + 5u);
    if (cpu_secs < 5) cpu_secs = 5;
    struct rlimit rl = { cpu_secs, cpu_secs };
    (void)setrlimit(RLIMIT_CPU, &rl);

    ExecBudget budget = {
        .cpu_budget_ms = cpu_ms,
        .active_used_ms = 0,
        .active_start_ms = 0,
        .active = false,
        .timed_out = false
    };

    FrameReader reader = { .pos = 0, .len = 0 };
    char job_error[512] = {0};

    JSRuntime *rt = JS_NewRuntime();
    if (!rt) return 1;
    JS_SetMemoryLimit(rt, (size_t)heap_bytes);
    JS_SetMaxStackSize(rt, DEFAULT_STACK_BYTES);
    JS_SetInterruptHandler(rt, interrupt_handler, &budget);

    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) {
        JS_FreeRuntime(rt);
        return 1;
    }

    JSValue global = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, global, "__host_send", JS_NewCFunction(ctx, js_host_send, "__host_send", 1));
    JS_FreeValue(ctx, global);

    JSValue pre = JS_Eval(ctx, PRELUDE, strlen(PRELUDE), "<prelude>", JS_EVAL_TYPE_GLOBAL);
    if (JS_IsException(pre)) {
        JS_FreeValue(ctx, pre);
        emit_error_done(ctx, "failed to initialize runtime");
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        return 1;
    }
    JS_FreeValue(ctx, pre);

    global = JS_GetGlobalObject(ctx);
    JSValue helyx = JS_GetPropertyStr(ctx, global, "__helyx");
    JSAtom helyx_atom = JS_NewAtom(ctx, "__helyx");
    JS_DeleteProperty(ctx, global, helyx_atom, 0);
    JS_FreeAtom(ctx, helyx_atom);
    JS_FreeValue(ctx, global);

    char *init_buf = NULL;
    size_t init_len = 0;
    if (read_frame(&reader, &init_buf, &init_len) != 1) {
        JS_FreeValue(ctx, helyx);
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        return 0;
    }

    JSValue init_msg = JS_ParseJSON(ctx, init_buf, init_len, "<init>");
    free(init_buf);
    if (JS_IsException(init_msg)) {
        JS_FreeValue(ctx, init_msg);
        emit_error_done(ctx, "invalid init frame");
        JS_FreeValue(ctx, helyx);
        JS_FreeContext(ctx);
        JS_FreeRuntime(rt);
        return 0;
    }

    JSValue code_val = JS_GetPropertyStr(ctx, init_msg, "code");
    JS_FreeValue(ctx, init_msg);

    JSValue start_fn = JS_GetPropertyStr(ctx, helyx, "start");
    JSValue deliver_fn = JS_GetPropertyStr(ctx, helyx, "deliver");
    JSValue status_fn = JS_GetPropertyStr(ctx, helyx, "status");
    JSValue pending_fn = JS_GetPropertyStr(ctx, helyx, "pendingCount");
    JSValue finish_fn = JS_GetPropertyStr(ctx, helyx, "finish");

    budget_resume(&budget);
    JSValue r = JS_Call(ctx, start_fn, helyx, 1, &code_val);
    JS_FreeValue(ctx, code_val);
    JS_FreeValue(ctx, r);
    (void)drain_jobs(rt, &budget, job_error, sizeof(job_error));

    while (!budget.timed_out && job_error[0] == '\0') {
        JSValue st = JS_Call(ctx, status_fn, helyx, 0, NULL);
        const char *st_str = JS_ToCString(ctx, st);
        bool is_pending = st_str && strcmp(st_str, "pending") == 0;
        if (st_str) JS_FreeCString(ctx, st_str);
        JS_FreeValue(ctx, st);

        if (!is_pending) {
            break;
        }

        JSValue pc = JS_Call(ctx, pending_fn, helyx, 0, NULL);
        int32_t pcount = 0;
        (void)JS_ToInt32(ctx, &pcount, pc);
        JS_FreeValue(ctx, pc);

        if (pcount <= 0) {
            budget_pause(&budget);
            emit_error_done(ctx, "script deadlocked on an unsettled promise");
            goto cleanup;
        }

        budget_pause(&budget);
        char *msg_buf = NULL;
        size_t msg_len = 0;
        int rc = read_frame(&reader, &msg_buf, &msg_len);
        if (rc != 1) {
            goto cleanup;
        }
        budget_resume(&budget);

        JSValue msg = JS_ParseJSON(ctx, msg_buf, msg_len, "<reply>");
        free(msg_buf);
        if (JS_IsException(msg)) {
            JS_FreeValue(ctx, msg);
            budget_pause(&budget);
            emit_error_done(ctx, "invalid reply frame");
            goto cleanup;
        }

        JSValue dr = JS_Call(ctx, deliver_fn, helyx, 1, &msg);
        JS_FreeValue(ctx, msg);
        JS_FreeValue(ctx, dr);
        (void)drain_jobs(rt, &budget, job_error, sizeof(job_error));
    }

    if (budget.timed_out) {
        budget_pause(&budget);
        emit_error_done(ctx, "script exceeded active CPU time limit");
    } else if (job_error[0] != '\0') {
        budget_pause(&budget);
        emit_error_done(ctx, job_error);
    } else {
        /* Keep CPU budget active during finish() so user toJSON/getters stay bounded. */
        JSValue fr = JS_Call(ctx, finish_fn, helyx, 0, NULL);
        budget_pause(&budget);
        if (budget.timed_out) {
            emit_error_done(ctx, "script exceeded active CPU time limit");
        } else if (JS_IsException(fr)) {
            JSValue exc = JS_GetException(ctx);
            const char *s = JS_ToCString(ctx, exc);
            emit_error_done(ctx, (s && *s) ? s : "failed to serialize script result");
            if (s) JS_FreeCString(ctx, s);
            JS_FreeValue(ctx, exc);
        }
        JS_FreeValue(ctx, fr);
    }

cleanup:
    JS_FreeValue(ctx, start_fn);
    JS_FreeValue(ctx, deliver_fn);
    JS_FreeValue(ctx, status_fn);
    JS_FreeValue(ctx, pending_fn);
    JS_FreeValue(ctx, finish_fn);
    JS_FreeValue(ctx, helyx);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
    return 0;
}
