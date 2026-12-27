/* The app's small bridge to macOS: networking, the Jira web view, menus and app lifetime.
 * Every string crosses as UTF-8 bytes and a length. Every function may be called from any thread
 * unless it says otherwise. Results that vary in size are held here under a token: read the
 * length, copy it out with branchline_result_copy, then free it. */
#pragma once
#include <stddef.h>
#include <stdint.h>

size_t branchline_result_copy(uint64_t token, uint8_t *out, size_t cap);
void branchline_result_free(uint64_t token);
/* For the other files here: takes a copy of the bytes and returns their token. */
uint64_t branchline_result_keep(const void *bytes, size_t len);
