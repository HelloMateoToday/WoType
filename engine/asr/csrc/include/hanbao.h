#pragma once
// 豆包离线识别（arm64）：在本进程里载入安卓的 libaudioeffect.so（elfload.c、shims.c），见 harness.c 末尾
#include <stddef.h>
int wotype_doubao_init(const char* libdir);
void* wotype_doubao_open(const char* model);
void wotype_doubao_feed(void* s, const unsigned char* pcm, size_t n);
void wotype_doubao_finish(void* s);
char* wotype_doubao_text(void* s);
void wotype_doubao_close(void* s);
