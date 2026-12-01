#ifndef ALMENG_CORE_H
#define ALMENG_CORE_H
#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>
// A returned allocation must be released exactly once by am_buffer_free.
// Input memory is borrowed only for the duration of the call. No callback/thread owns it.
typedef struct { uint8_t *ptr; size_t len; } AmBuffer;
typedef struct { AmBuffer pixels; AmBuffer error; uint32_t width; uint32_t height; uint32_t linear; } AmRaster;
// Query inputs are borrowed during the call. Strings are UTF-8 spans into a
// single arena; offset SIZE_MAX with length zero denotes an absent string.
typedef struct { size_t offset; size_t len; } AmQueryString;
typedef struct {
  AmQueryString path, name, camera_make, camera_model, color_space;
  int64_t size, pixel_width, pixel_height;
  double modified, created, latitude, longitude, captured, exposure_time, aperture;
  uint32_t present;
} AmQueryRecord;
// Present bits: size=1, modified=2, created=4, latitude=8, longitude=16,
// width=32, height=64, captured=128, exposure=256, aperture=512.
typedef struct { size_t *ptr; size_t len; AmBuffer error; } AmQueryIndices;
AmQueryIndices am_query_records(const AmQueryRecord *records, size_t count,
  const uint8_t *strings, size_t strings_len, const uint8_t *options, size_t options_len);
void am_query_indices_free(AmQueryIndices result);
AmBuffer am_engine_json(const uint8_t *input, size_t len);
AmRaster am_decode(const uint8_t *input, size_t len, uint32_t format);
void am_buffer_free(AmBuffer buffer);
// Allocation-free resource policy ABI. All arguments/results are passed by value.
// Tags: mode 0 slow / 1 normal / 2 comfortable / 3 priority;
// storage 0 unknown / 1 internal SSD / 2 external / 3 removable / 4 network.
// Unknown tags use slow/unknown. Nonfinite CPU fraction means unavailable.
typedef struct {
  uint64_t physical_memory;
  int64_t active_processor_count;
  double cpu_busy_fraction;
  uint32_t mode, storage, apple_silicon, is_app_active, low_power_mode;
  int32_t thermal, memory_pressure;
} AmResourcePolicyInput;
typedef struct {
  int64_t total_concurrent_loads;
  uint64_t render_cache_bytes, thumbnail_cache_bytes;
  int64_t prefetch_count, prefetch_delay_milliseconds, inter_load_delay_milliseconds;
  uint32_t visible_task_priority; // 0 background / 1 utility / 2 userInitiated
  uint32_t permits_speculation;
} AmResourceLimits;
AmResourceLimits am_resource_limits(AmResourcePolicyInput input);
/* Cache profile: 0 standard, 1 light, 2 RAW. Unknown values use standard. */
AmResourceLimits am_resource_limits_with_cache_profile(AmResourcePolicyInput input, uint32_t profile);
int64_t am_decode_concurrency(uint64_t memory, int64_t cores, bool apple);
uint64_t am_render_cache_bytes(uint64_t memory);
int64_t am_pixel_bucket(int64_t value);
int64_t am_maximum_tile_pixels(int64_t count, uint64_t memory);
int64_t am_requested_pixels(double width, double height, double scale, double zoom, bool actual, int64_t count, uint64_t memory);
int64_t am_preview_pixels(int64_t value);
#endif
