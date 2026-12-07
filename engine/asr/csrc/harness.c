/* 来自 VoiceKey（https://github.com/J3n5en/voicekey，Apache-2.0）Sources/CHanbao/harness.c@65bb5cf。
   WoType 的改动：去掉命令行入口、pipe 模式和调试钩子，末尾换成 wotype_doubao_* 接口给 wotype-asr 调用 */
#if defined(__aarch64__)
/* hanbao：脱离 Docker，在 macOS 进程内直跑安卓 libaudioeffect.so 离线 ASR */
#include "elfload.h"
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

typedef int (*create_fn)(void*, int, void*);
typedef int (*process_fn)(void*, void*);
typedef int (*destroy_fn)(void*);
static create_fn f_create;
static process_fn f_process;
static destroy_fn f_destroy;
static char g_model_path[512];

#define IDENT_ASR_V2 670
#define DT_AUDIOBIN 0x1f8
#define DT_SERVER_EVENT 600

typedef struct {
    volatile int final;
    char text[4096];
    pthread_mutex_t mu;
} req_state;

typedef struct {
    void* fn[5];
    void* pad1, *pad2;
    void* ctx;
} listener_t;

static long now_ms(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return t.tv_sec * 1000 + t.tv_nsec / 1000000;
}

static void set_text(req_state* st, const char* s, size_t n) {
    pthread_mutex_lock(&st->mu);
    if (n >= sizeof(st->text)) n = sizeof(st->text) - 1;
    memcpy(st->text, s, n);
    st->text[n] = 0;
    pthread_mutex_unlock(&st->mu);
}

static void parse_event(req_state* st, const char* js) {
    static int evlog = -1;
    if (evlog < 0) evlog = getenv("HB_EVLOG") != NULL;
    if (evlog) fprintf(stderr, "[ev] %s\n", js);
    /*
     * 流式事件 results 有两项：[0] 整段累计（每 20s 窗口结束时已二遍校正），[1] 当前窗口；
     * 收尾的二遍结果只有一项，以此判定最终结果（end_time 跟着喂入进度走，不能用来判定）
     */
    const char* p = strstr(js, "\"text\":\"");
    if (!p) return;
    const char* v = p + 8;
    char buf[4096];
    size_t i = 0;
    while (*v && i < sizeof(buf) - 1) {
        if (*v == '\\' && v[1]) { buf[i++] = v[1]; v += 2; }
        else if (*v == '"') break;
        else buf[i++] = *v++;
    }
    set_text(st, buf, i);
    if (!strstr(p + 8, "\"text\":\"")) st->final = 1;
}

static void on_cb(void* block, void* ctx) {
    req_state* st = (req_state*)ctx;
    if (!st || !block) return;
    int dtype = *(int*)((char*)block + 0);
    if (dtype != DT_SERVER_EVENT) return;
    int n = *(int*)((char*)block + 4);
    if (n <= 0 || n > 64) return;
    char* ev = *(char**)((char*)block + 8);
    if (!ev) return;
    for (int i = 0; i < n; i++) {
        char* js = *(char**)(ev + i * 0x40 + 0x30);
        if (js && *js) parse_event(st, js);
    }
}

/* param 布局（0xf8） */
typedef struct { unsigned char raw[0xf8]; } asr_param_t;
/* 喂音 block */
typedef struct { int dtype; int len; const void* pcm; void* uc; const char* extra; } feed_blk_t;

static void msleep(long ms) {
    struct timespec t = {ms / 1000, (ms % 1000) * 1000000};
    nanosleep(&t, NULL);
}

/* ---------------- 识别会话：open → feed* → finish → close ---------------- */
typedef struct {
    void* handle;
    listener_t lis;
    req_state st;
    unsigned char pend[3200];
    size_t pend_n;
    long t0;
} asr_sess;

static int sess_open(asr_sess* s) {
    memset(s, 0, sizeof(*s));
    pthread_mutex_init(&s->st.mu, NULL);
    for (int i = 0; i < 5; i++) s->lis.fn[i] = (void*)on_cb;
    s->lis.ctx = &s->st;

    static const char* empty = "";
    asr_param_t p;
    memset(&p, 0, sizeof(p));
    *(char**)(p.raw + 0x08) = (char*)empty;        /* url 非空 */
    *(char**)(p.raw + 0x28) = NULL;                /* appKey 可空 */
    *(char**)(p.raw + 0x40) = (char*)empty;        /* token 空串 */
    *(int*)(p.raw + 0x50) = 16000;
    *(int*)(p.raw + 0x54) = 1;
    *(char**)(p.raw + 0x60) = (char*)"zh-CN";
    *(void**)(p.raw + 0xa8) = &s->lis;             /* 监听器必非空 */
    *(int*)(p.raw + 0xe0) = 10;                    /* frame_time_ms */
    *(int*)(p.raw + 0xe8) = 2;                     /* work_mode=2 离线（跳过 TTNet） */
    *(char**)(p.raw + 0xf0) = (char*)g_model_path;

    s->t0 = now_ms();
    int ret = f_create(&s->handle, IDENT_ASR_V2, &p);
    if (ret != 0 || !s->handle) {
        fprintf(stderr, "[hanbao] create ret=%d\n", ret);
        pthread_mutex_destroy(&s->st.mu);
        s->handle = NULL;
        return -1;
    }
    fprintf(stderr, "[hanbao] create ret=0 (%ldms)\n", now_ms() - s->t0);
    return 0;
}

/* 喂音：3200B/100ms 帧（HB_PACE_MS 调速，默认 25ms）；不足一帧的尾块留到下次 */
static void sess_feed(asr_sess* s, const unsigned char* src, size_t left) {
    feed_blk_t blk;
    static long pm = -1;
    if (pm < 0) { const char* e = getenv("HB_PACE_MS"); pm = e ? atol(e) : 25; }
    while (left) {
        size_t take = 3200 - s->pend_n < left ? 3200 - s->pend_n : left;
        memcpy(s->pend + s->pend_n, src, take);
        s->pend_n += take; src += take; left -= take;
        if (s->pend_n == 3200) {
            blk.dtype = DT_AUDIOBIN; blk.len = 3200; blk.pcm = s->pend; blk.uc = NULL; blk.extra = NULL;
            f_process(s->handle, &blk);
            s->pend_n = 0;
            if (pm) msleep(pm);
        }
    }
}

/*
 * 补 0.5s 静音 → finish_audio 挂在最后一块真实音频上（len=0 的空块引擎会忽略，二遍不跑）
 * → 等非流式二遍结果（见 parse_event）。
 * 全程没识别出字时引擎不发二遍事件，0.8s 即返回空；有字但二遍迟迟不来则 3s 后用流式结果兜底。
 */
static void sess_finish(asr_sess* s) {
    static const unsigned char pad[16000];
    req_state* st = &s->st;
    feed_blk_t blk;
    sess_feed(s, pad, sizeof(pad));
    memset(s->pend + s->pend_n, 0, 3200 - s->pend_n);
    blk.dtype = DT_AUDIOBIN; blk.len = 3200; blk.pcm = s->pend; blk.uc = NULL;
    blk.extra = "{\"finish_audio\":true}";
    st->final = 0;
    f_process(s->handle, &blk);
    s->pend_n = 0;

    long t_fin = now_ms();
    static long qm = -1;
    if (qm < 0) { const char* e = getenv("HB_QUIET_MS"); qm = e ? atol(e) : 20; }
    while (!st->final) {
        int has_text;
        pthread_mutex_lock(&st->mu);
        has_text = st->text[0] != 0;
        pthread_mutex_unlock(&st->mu);
        if (now_ms() - t_fin > (has_text ? 3000 : 800)) break;
        if (qm) msleep(qm);
    }
}

static char* sess_text(asr_sess* s) {
    pthread_mutex_lock(&s->st.mu);
    char* txt = strdup(s->st.text);
    pthread_mutex_unlock(&s->st.mu);
    return txt;
}

static void sess_close(asr_sess* s) {
    if (!s->handle) return;
    f_destroy(s->handle);
    s->handle = NULL;
    pthread_mutex_destroy(&s->st.mu);
}

/* ---------------- 给 wotype-asr 的 C 接口（WoType 改写：替换原来的 pipe 模式和命令行入口） ---------------- */

/* 载入 libdir 下的三个 .so，找到引擎入口；进程里只载一次。成功返回 0 */
int wotype_doubao_init(const char* libdir) {
    static int done = 0;
    if (done) return done == 1 ? 0 : -1;
    extern int hb_pipe_stdout_err;
    hb_pipe_stdout_err = 1; /* 引擎的 printf 改到 stderr：stdout 只给 wotype-asr 的协议 */
    char path[1024];
    hb_module* mods[3];
    const char* names[3] = {"libc++_shared.so", "libiesapplogger.so", "libaudioeffect.so"};
    for (int i = 0; i < 3; i++) {
        snprintf(path, sizeof(path), "%s/%s", libdir, names[i]);
        mods[i] = hb_load(path, hb_resolve, NULL);
        if (!mods[i]) { done = -1; return -1; }
        hb_register_search_modules(mods, i + 1);
    }
    f_create = (create_fn)hb_sym(mods[2], "SAMICoreCreateHandleByIdentify");
    f_process = (process_fn)hb_sym(mods[2], "SAMICoreProcess");
    f_destroy = (destroy_fn)hb_sym(mods[2], "SAMICoreDestroyHandle");
    done = (f_create && f_process && f_destroy) ? 1 : -1;
    return done == 1 ? 0 : -1;
}

/* 开一次识别。失败返回 NULL */
void* wotype_doubao_open(const char* model) {
    snprintf(g_model_path, sizeof(g_model_path), "%s", model);
    asr_sess* s = malloc(sizeof(asr_sess));
    if (!s) return NULL;
    if (sess_open(s)) { free(s); return NULL; }
    return s;
}

/* 喂 16 kHz 单声道 16 位小端 PCM */
void wotype_doubao_feed(void* s, const unsigned char* pcm, size_t n) { sess_feed((asr_sess*)s, pcm, n); }

/* 收尾：等二遍结果（最多 3 秒） */
void wotype_doubao_finish(void* s) { sess_finish((asr_sess*)s); }

/* 现在的文字（malloc，调用方 free） */
char* wotype_doubao_text(void* s) { return sess_text((asr_sess*)s); }

void wotype_doubao_close(void* s) {
    if (!s) return;
    sess_close((asr_sess*)s);
    free(s);
}
#endif
