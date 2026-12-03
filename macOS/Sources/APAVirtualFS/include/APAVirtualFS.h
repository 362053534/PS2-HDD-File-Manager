#pragma once
#include <stdint.h>
#include <stddef.h>
#include <CoreFoundation/CoreFoundation.h>
typedef struct apa_bridge apa_bridge;
typedef int (*apa_read_callback)(void *, uint64_t, uint64_t, uint32_t, uint8_t *);
apa_bridge *apa_bridge_start(const char *username, const char *password, apa_read_callback read, void *opaque);
uint16_t apa_bridge_port(apa_bridge *);
int apa_bridge_add(apa_bridge *, const char *path, uint64_t size, int directory, uint64_t source_id);
void apa_bridge_revoke(apa_bridge *);
void apa_bridge_stop(apa_bridge *);
int apa_mount_readonly(uint16_t port, const char *username, const char *password, const char *path);
int apa_unmount_readonly(const char *path);
// Main thread only. Publishes genuine native CF file references through AppKit.
int apa_publish_files(CFArrayRef paths);
void apa_release_clipboard(void);

int apa_owns_clipboard(void);

int apa_bridge_capacity(apa_bridge *, unsigned nodes, size_t bytes);

int apa_cleanup_stale_mount(const char *path);
