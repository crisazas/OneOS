/* linux-x400: minimal Android cutils/properties.h stub for building virglrenderer with the NDK (MIT). */
#pragma once
#include <string.h>
#include <sys/system_properties.h>
#ifndef PROPERTY_KEY_MAX
#define PROPERTY_KEY_MAX 32
#endif
#ifndef PROPERTY_VALUE_MAX
#define PROPERTY_VALUE_MAX 92
#endif
static inline int property_get(const char *key, char *value, const char *default_value)
{
   int n = __system_property_get(key, value);
   if (n <= 0 && default_value) {
      size_t len = strlen(default_value);
      if (len >= PROPERTY_VALUE_MAX) len = PROPERTY_VALUE_MAX - 1;
      memcpy(value, default_value, len);
      value[len] = '\0';
      return (int)len;
   }
   return n;
}
