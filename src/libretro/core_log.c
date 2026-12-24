#define STB_SPRINTF_IMPLEMENTATION
#define STB_SPRINTF_STATIC
#define STB_SPRINTF_NOUNALIGNED
#include "stb_sprintf.h"

#define TEMUI_CORE_LOG_MAX 1024

extern void temui_core_log_sink(int level, const char *msg, size_t len);

void temui_core_log(int level, const char *fmt, ...)
{
   static const char ellipsis[] = "\xe2\x80\xa6";
   char buf[TEMUI_CORE_LOG_MAX];
   size_t len;
   int n;
   va_list ap;

   if (!fmt)
      fmt = "(null format)";
   va_start(ap, fmt);
   n = stbsp_vsnprintf(buf, (int)sizeof buf, fmt, ap);
   va_end(ap);

   if (n < 0)
      n = 0;
   if ((size_t)n >= sizeof buf) {
      len = sizeof buf - 1 - 3;
      while (len > 0 && ((unsigned char)buf[len] & 0xC0) == 0x80)
         len--;
      buf[len++] = ellipsis[0];
      buf[len++] = ellipsis[1];
      buf[len++] = ellipsis[2];
   } else {
      len = (size_t)n;
      if (len > 0 && buf[len - 1] == '\n')
         len--;
      if (len > 0 && buf[len - 1] == '\r')
         len--;
   }
   temui_core_log_sink(level, buf, len);
}
