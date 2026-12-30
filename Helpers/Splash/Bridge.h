#pragma once
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif
bool splash_supports(const char *path);
int splash_serve(const char *path, int input, int output);
#ifdef __cplusplus
}
#endif
