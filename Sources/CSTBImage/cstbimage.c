#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_NO_STDIO
#define STBI_NO_LINEAR
#define STBI_NO_HDR
#include "stb_image.h"
#include "cstbimage.h"

unsigned char *xtl_jpeg_decode_rgba(const unsigned char *data, size_t length, int *width, int *height) {
    if (length > 0x7fffffff) return NULL;
    int channels;
    return stbi_load_from_memory(data, (int)length, width, height, &channels, 4);
}

void xtl_image_free(void *pixels) { stbi_image_free(pixels); }

const char *xtl_image_failure_reason(void) { return stbi_failure_reason(); }
