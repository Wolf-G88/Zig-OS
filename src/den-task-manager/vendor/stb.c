// Thin C wrapper around the vendored stb headers, so Zig only sees a few functions.
#include <stdlib.h>
#include <string.h>
#include <math.h>
#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#include "stb_truetype.h"
#define STB_IMAGE_STATIC
#define STB_IMAGE_IMPLEMENTATION
#define STBI_ONLY_JPEG
#define STBI_ONLY_PNG
#define STBI_MAX_DIMENSIONS 4096
#define STBI_NO_STDIO
#define STBI_NO_HDR
#define STBI_NO_LINEAR
#include "stb_image.h"

void *dt_font(const unsigned char *data) {
    stbtt_fontinfo *f = malloc(sizeof *f);
    int off = stbtt_GetFontOffsetForIndex(data, 0);
    if (!f || off < 0 || !stbtt_InitFont(f, data, off)) { free(f); return 0; }
    return f;
}
int dt_glyph(void *f, int cp) { return stbtt_FindGlyphIndex(f, cp); }
float dt_scale(void *f, float px) { return stbtt_ScaleForMappingEmToPixels(f, px); }
void dt_vmetrics(void *f, int *asc, int *desc) { int g; stbtt_GetFontVMetrics(f, asc, desc, &g); }
int dt_advance(void *f, int g) { int a, l; stbtt_GetGlyphHMetrics(f, g, &a, &l); return a; }
unsigned char *dt_bitmap(void *f, float s, float sub, int g, int *w, int *h, int *x, int *y) {
    return stbtt_GetGlyphBitmapSubpixel(f, s, s, sub, 0, g, w, h, x, y);
}
unsigned char *dt_image(const unsigned char *d, int n, int *w, int *h) { int c; return stbi_load_from_memory(d, n, w, h, &c, 4); }
int dt_image_info(const unsigned char *d, int n, int *w, int *h) { int c; return stbi_info_from_memory(d, n, w, h, &c); }
void dt_free(void *p) { free(p); }
