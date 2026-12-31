#ifndef MAC_CORE_H
#define MAC_CORE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/*
 * Mac engine C ABI.
 *
 * The engine is a static library written in Zig. It owns the agent loop,
 * providers, prompt, tool catalog and safety gate. It never touches the
 * screen, microphone, keyboard or UI. The app owns those and executes tool
 * calls on the engine's request.
 *
 * All messages are single UTF-8 JSON objects (see docs/protocol.md).
 */

typedef struct mac_core mac_core;

/* Create an engine instance, starting its worker thread. Returns NULL on
 * allocation failure. Safe to call from any thread. */
mac_core *mac_core_create(void);

/* Stop the worker thread and release all memory. The caller must not use
 * the pointer afterwards. */
void mac_core_destroy(mac_core *core);

/* Send one JSON message (UTF-8, no trailing newline required) from the app
 * to the engine. Never blocks on network or model work: the message is
 * copied into the engine's inbox and the worker wakes. Returns 0 on success
 * and -1 if the engine is closed or memory is unavailable. */
int32_t mac_core_send(mac_core *core, const char *bytes, size_t len);

/* Pop the next JSON event from the outbox without blocking. The returned
 * buffer is NUL-terminated and owned by the caller; free it with
 * mac_core_free. Returns NULL when no event is waiting. */
char *mac_core_poll(mac_core *core, size_t *out_len);

/* Wait up to timeout_ms for the next JSON event. A negative timeout waits
 * without limit. Returns NULL on timeout. The returned buffer is owned by
 * the caller; free it with mac_core_free. */
char *mac_core_wait(mac_core *core, int32_t timeout_ms, size_t *out_len);

/* Free a buffer returned by mac_core_poll or mac_core_wait. Passing NULL is
 * allowed. */
void mac_core_free(char *ptr);

/* Engine version string, for example "0.1.0". Static storage. */
const char *mac_core_version(void);

#ifdef __cplusplus
}
#endif

#endif /* MAC_CORE_H */
