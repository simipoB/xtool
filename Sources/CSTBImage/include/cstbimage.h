#pragma once
#include <stddef.h>

// stb_image v2.34 (nothings/stb 6b5799bae8a1fe3792691ef4b72ae26434c3e799, public domain / MIT),
// built for JPEG only. Decodes to 8-bit RGBA; free the result with xtl_image_free.
unsigned char *xtl_jpeg_decode_rgba(const unsigned char *data, size_t length, int *width, int *height);
void xtl_image_free(void *pixels);
const char *xtl_image_failure_reason(void);
