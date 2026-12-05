/* miniaudio's implementation and the narrow C ABI temui uses (src/audio/ma.zig).
 * Zig declares these functions with `extern fn`, so the ~97k-line header is
 * never translated. See vendor/miniaudio/README.md for the options below. */

#define MA_NO_DECODING
#define MA_NO_ENCODING
#define MA_NO_GENERATION
#define MA_NO_RESOURCE_MANAGER
#define MA_NO_NODE_GRAPH
#define MA_NO_ENGINE
#define MINIAUDIO_IMPLEMENTATION
#include "miniaudio.h"

/* miniaudio's version, "0.11.26". */
const char *temui_ma_version(void)
{
   return ma_version_string();
}
