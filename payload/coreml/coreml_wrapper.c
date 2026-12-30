/**
 * coreml_wrapper.c — CoreML whisper C 包装库
 *
 * 暴露 4 个函数给 Python ctypes 调用，避免 Python 端定义复杂 struct：
 *   int  whisper_coreml_init(model_path, n_threads, best_of, initial_prompt)
 *   char * whisper_coreml_transcribe(audio_float32, n_samples)  // 返回 malloc 字符串
 *   void whisper_coreml_free_text(char * text)
 *   void whisper_coreml_cleanup(void)
 *
 * 关键点（踩坑记录）：
 *   1. 必须用 whisper_full()，不能用 whisper_full_parallel() —— ANE 并发会返回 0 segments
 *   2. detect_language 必须为 false —— 设为 true 同样导致 0 segments
 *   3. initial_prompt 必须 strdup 拷贝 —— 否则 Python 侧临时字符串释放后是悬空指针
 *   4. language="" 仍会自动检测语种并正常转录
 */
#ifdef __cplusplus
extern "C" {
#endif

#include "whisper.h"
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <signal.h>

static struct whisper_context * g_ctx = NULL;
static int      g_n_threads = 8;
static int      g_best_of   = 5;
static char *   g_initial_prompt_copy = NULL;
static int      g_initialized = 0;

int whisper_coreml_init(const char * model_path, int n_threads, int best_of, const char * initial_prompt) {
    if (g_ctx) {
        return 0;   // 已加载，复用
    }

    struct whisper_context_params cparams = whisper_context_default_params();
    cparams.use_gpu    = true;
    cparams.flash_attn = true;

    g_ctx = whisper_init_from_file_with_params(model_path, cparams);
    if (!g_ctx) return -1;

    g_n_threads = n_threads > 0 ? n_threads : 8;
    g_best_of   = best_of   > 0 ? best_of   : 5;

    if (g_initial_prompt_copy) {
        free(g_initial_prompt_copy);
        g_initial_prompt_copy = NULL;
    }
    if (initial_prompt && strlen(initial_prompt) > 0) {
        g_initial_prompt_copy = strdup(initial_prompt);
    }

    g_initialized = 1;
    return 0;
}

char * whisper_coreml_transcribe(const float * audio, int n_samples) {
    if (!g_ctx || !audio || n_samples <= 0) return NULL;

    // 每次调用重新构造 params（避免全局 struct 字段漂移）
    struct whisper_full_params wparams = whisper_full_default_params(WHISPER_SAMPLING_GREEDY);
    wparams.n_threads       = g_n_threads;
    wparams.greedy.best_of  = g_best_of;
    wparams.print_progress  = false;
    wparams.print_realtime  = false;
    wparams.print_timestamps = false;
    wparams.print_special   = false;
    wparams.language        = "";      // 空 = 自动检测语种
    wparams.detect_language = false;   // 必须 false，否则 0 segments
    wparams.no_timestamps   = false;
    if (g_initial_prompt_copy) {
        wparams.initial_prompt        = g_initial_prompt_copy;
        wparams.carry_initial_prompt  = true;
    }

    int ret = whisper_full(g_ctx, wparams, audio, n_samples);
    if (ret != 0) return NULL;

    int n_segments = whisper_full_n_segments(g_ctx);

    size_t buf_size = 64 * 1024;
    char * result = (char *)calloc(1, buf_size);
    if (!result) return NULL;

    size_t offset = 0;
    for (int i = 0; i < n_segments && offset < buf_size - 1; i++) {
        const char * text = whisper_full_get_segment_text(g_ctx, i);
        if (!text) continue;
        size_t len = strlen(text);
        if (offset + len >= buf_size - 1) break;
        memcpy(result + offset, text, len);
        offset += len;
    }
    result[offset] = '\0';
    return result;
}

void whisper_coreml_free_text(char * text) {
    if (text) free(text);
}

void whisper_coreml_cleanup(void) {
    if (g_ctx && g_initialized) {
        g_initialized = 0;
        // 抑制 ggml-metal 退出时的 rsets 断言（无害）
        void (*old_handler)(int) = signal(SIGABRT, SIG_IGN);
        whisper_free(g_ctx);
        signal(SIGABRT, old_handler);
        g_ctx = NULL;
    }
    if (g_initial_prompt_copy) {
        free(g_initial_prompt_copy);
        g_initial_prompt_copy = NULL;
    }
}

#ifdef __cplusplus
}
#endif
