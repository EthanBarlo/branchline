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

/* ==== App shell, Jira page and updates: mac/shell.m and mac/web.m (shell, jira_page, updates) ==== */

/* What happened, oldest first: menu picks, opened folders, appearance, page changes. Returns the
 * kind, or 0 when there is nothing. Text, when there is any, is a result to copy and free. The
 * numbers are matched in shell.blood. */
enum {
    BL_OPEN = 1, BL_SETTINGS, BL_UPDATES, BL_ADD_PROJECT, BL_NEW_REVIEW, BL_RELOAD, BL_BACK, BL_FORWARD,
    BL_REVIEW, BL_GIT, BL_HELP, BL_REOPEN, BL_RETURNED, BL_WINDOW, BL_MOVED, BL_APPEARANCE, BL_QUIT,
    BL_LINK, BL_PAGE, BL_CLEARED, BL_KEPT
};
uint32_t branchline_shell_next(uint64_t *token, uint64_t *len);
/* For the other files here: queues one of the above and wakes the window. */
void branchline_shell_post(uint32_t kind, const char *utf8);

/* Takes the data folder for this copy. 1: it is ours. 0: another copy has it, has been handed
 * `path` and is coming forward. -1: another copy has it but didn't answer. -2: couldn't try. */
int32_t branchline_shell_claim(const uint8_t *dir, size_t dir_len, const uint8_t *path, size_t path_len);
void branchline_shell_release(void);

/* Window thread only, from here to the end of this group. `prepare` runs before the window opens,
 * `attach` once it has; both may be repeated. */
void branchline_shell_prepare(void);
uint32_t branchline_shell_attach(uint64_t host);
/* Bits: 1 can go back, 2 can go forward, 4 can reload, 8 Git is showing, 16 updating (all off). */
void branchline_shell_menu(uint32_t bits);
/* Bits: 1 visible, 2 focused, 4 dark system appearance, 8 full screen, 16 closed. */
uint32_t branchline_shell_look(uint64_t host);
/* Left, bottom, content width, content height. 0 when there is no window or it is full screen. */
uint32_t branchline_shell_frame(uint64_t host, double *out, size_t n);
void branchline_shell_forward(uint64_t host);

/* This copy as JSON: path, id, version, team. Empty strings where unbundled or unsigned. */
uint64_t branchline_update_self(uint64_t *len);
/* 0 when the bundle at `path` is intact and from the same team, app and version; else why not. */
uint64_t branchline_update_verify(const uint8_t *path, size_t path_len, const uint8_t *id, size_t id_len,
                                  const uint8_t *team, size_t team_len, const uint8_t *version, size_t version_len, uint64_t *len);
/* A new empty folder on the same disk as `path`, or 0. */
uint64_t branchline_update_folder(const uint8_t *path, size_t path_len, uint64_t *len);
/* Exchanges two bundles in one step. Returns 0 or errno. */
int32_t branchline_update_swap(const uint8_t *a, size_t a_len, const uint8_t *b, size_t b_len);
/* Starts a helper that waits for this process to end, opens `app`, and puts `old` back if `mark`
 * is still there after a minute with nothing running. `opener` is /usr/bin/open outside tests. */
int32_t branchline_update_relaunch(const uint8_t *app, size_t app_len, const uint8_t *old, size_t old_len,
                                   const uint8_t *mark, size_t mark_len, const uint8_t *opener, size_t opener_len);

/* Whether the Jira page may go to this address. Any thread. */
uint32_t branchline_web_allowed(const uint8_t *url, size_t len);
/* Window thread only. One page at a time; `open` replaces nothing and returns 0 if one is open.
 * Places are points from the window's top left. */
uint64_t branchline_web_open(uint64_t host, const uint8_t *store, size_t store_len, const uint8_t *url, size_t url_len);
void branchline_web_place(uint64_t page, double x, double y, double w, double h, uint32_t shown);
/* 1 back, 2 forward, 3 reload, 4 focus the page, 5 focus the app, 6 close (asks first), 7 close now,
 * 8 reset the sign-in (asks first). */
void branchline_web_act(uint64_t page, uint32_t what);
uint64_t branchline_web_state(uint64_t page, uint64_t *len);
/* Forgets a connection's website sign-in. Answers with BL_CLEARED or BL_KEPT and the store. */
void branchline_web_clear(const uint8_t *store, size_t store_len);
/* ==== end of app shell, Jira page and updates ==== */

/* ---- net.m: HTTPS requests and the Keychain. Used by net.blood and accounts.blood only. ---- */

/* Starts one request on the shared session and returns its id, or 0 when the address isn't
 * allowed: https only, or http to 127.0.0.1 when `loopback` is set (tests). `headers` holds
 * "Name: value" lines. Redirects are not followed. `limit` caps the body while it arrives. */
uint64_t branchline_net_start(const uint8_t *method, size_t method_len, const uint8_t *url, size_t url_len,
                              const uint8_t *headers, size_t headers_len, const uint8_t *body, size_t body_len,
                              uint64_t limit, uint64_t timeout_ms, uint8_t loopback);
/* A descriptor that becomes readable when the request ends, valid until it is finished, or -1. */
int32_t branchline_net_signal(uint64_t id);
/* Waits up to `ms` and returns 1 once the request has ended or run out of time, else 0. */
int32_t branchline_net_wait(uint64_t id, uint64_t ms);
/* Ends a request from any thread. Its waiter returns at once. Unknown ids are ignored. */
void branchline_net_cancel(uint64_t id);
/* Forgets the request and answers how it ended in out[0..6]: outcome, HTTP status, then the token
 * and length of the header lines, then of the body. Free both tokens. Outcomes: 1 complete,
 * 2 body over the limit, 3 body cut off, 4 timed out, 5 cancelled, 6 no answer. */
void branchline_net_finish(uint64_t id, uint64_t *out, size_t out_len);

/* The Keychain calls of Blood's `ui.desktop`, reachable from worker threads. They answer its codes. */
int32_t branchline_key_get(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len,
                           uint8_t *out, size_t out_cap, uint64_t *out_len);
int32_t branchline_key_set(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len,
                           const uint8_t *secret, size_t secret_len);
int32_t branchline_key_delete(const uint8_t *service, size_t service_len, const uint8_t *account, size_t account_len);
