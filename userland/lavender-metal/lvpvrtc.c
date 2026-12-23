/*
 * PVRTC (Imagination's, 4 and 2 bits a pixel) -> RGBA8: Adreno has not got it, and iOS games made before 2015 or so keep their
 * pictures in nothing else. #included by lvmtl.c.
 *
 * A block of 8 bytes: 32 bits of modulation, then two colours, A and B. Each pixel mixes the colours A and B of the
 * four blocks around it (bilinear, wrapping round the picture) by its modulation, 0 to 8 eighths of B. Blocks are in
 * Morton order, y in the lower bit; a level has room for at least two by two of them, and a side of one wraps to itself.
 */

struct pvr_colors {
   uint8_t c[2][4];                    /* A and B: r, g, b of 5 bits, a of 4 */
};

static void
pvr_unpack(uint32_t w, struct pvr_colors *o)
{
   uint8_t *a = o->c[0], *b = o->c[1];
   if (w & 0x8000) {
      a[0] = w >> 10 & 31;
      a[1] = w >> 5 & 31;
      a[2] = (w >> 1 & 15) << 1 | (w >> 4 & 1);
      a[3] = 15;
   } else {
      a[0] = (w >> 8 & 15) << 1 | (w >> 11 & 1);
      a[1] = (w >> 4 & 15) << 1 | (w >> 7 & 1);
      a[2] = (w >> 1 & 7) << 2 | (w >> 2 & 3);
      a[3] = (w >> 12 & 7) << 1;
   }
   if (w & 0x80000000u) {
      b[0] = w >> 26 & 31;
      b[1] = w >> 21 & 31;
      b[2] = w >> 16 & 31;
      b[3] = 15;
   } else {
      b[0] = (w >> 24 & 15) << 1 | (w >> 27 & 1);
      b[1] = (w >> 20 & 15) << 1 | (w >> 23 & 1);
      b[2] = (w >> 16 & 15) << 1 | (w >> 19 & 1);
      b[3] = (w >> 28 & 7) << 1;
   }
}

#define PVR_CLEAR 0x80                  /* (with a modulation: alpha 0) */

/* the modulation of a block's pixels, `row` bytes a line; what the neighbours are needed for: 0x10 all four, 0x20 left and right,
 * 0x30 up and down */
static void
pvr_modulation(uint32_t bits, bool mode, bool two, uint8_t *m, size_t row)
{
   static const uint8_t plain[4] = { 0, 3, 5, 8 }, punch[4] = { 0, 4, 4 | PVR_CLEAR, 8 };
   if (!two) {
      for (unsigned y = 0; y < 4; y++) {
         for (unsigned x = 0; x < 4; x++, bits >>= 2)
            m[y * row + x] = (mode ? punch : plain)[bits & 3];
      }
      return;
   }
   if (!mode) {
      for (unsigned y = 0; y < 4; y++) {
         for (unsigned x = 0; x < 8; x++, bits >>= 1)
            m[y * row + x] = bits & 1 ? 8 : 0;
      }
      return;
   }
   /* a chequerboard of two bits each; the lowest bits of its first and its middle pixel say how the others are made */
   uint8_t from = 0x10;
   if (bits & 1) {
      from = bits & 1u << 20 ? 0x30 : 0x20;
      bits = (bits & ~(1u << 20)) | (bits >> 21 & 1) << 20;
   }
   bits = (bits & ~1u) | (bits >> 1 & 1);
   for (unsigned y = 0; y < 4; y++) {
      for (unsigned x = 0; x < 8; x++) {
         if ((x ^ y) & 1) {
            m[y * row + x] = from;
         } else {
            m[y * row + x] = plain[bits & 3];
            bits >>= 2;
         }
      }
   }
}

/* malloc'd RGBA8, w * 4 bytes a row; data: a whole level, `size` bytes (fewer than it takes: NULL) */
static uint32_t *
pvr_decode(const uint8_t *data, size_t size, unsigned w, unsigned h, bool two)
{
   const unsigned bw = two ? 8 : 4, nx = DIV_ROUND_UP(w, bw), ny = DIV_ROUND_UP(h, 4), sx = MAX2(nx, 2), sy = MAX2(ny, 2);
   const unsigned pw = nx * bw, ph = ny * 4;
   if (!util_is_power_of_two_nonzero(nx) || !util_is_power_of_two_nonzero(ny) || size < (size_t)sx * sy * 8)
      return NULL;
   uint32_t *out = malloc((size_t)w * h * 4);
   uint8_t *mod = malloc((size_t)pw * ph);
   struct pvr_colors *col = malloc(sizeof(*col) * nx * ny);
   if (!out || !mod || !col) {
      free(out);
      free(mod);
      free(col);
      return NULL;
   }
   const unsigned both = util_logbase2(MIN2(sx, sy));
   for (unsigned by = 0; by < ny; by++) {
      for (unsigned bx = 0; bx < nx; bx++) {
         size_t at = 0;
         for (unsigned i = 0; i < both; i++)
            at |= (size_t)(by >> i & 1) << (2 * i) | (size_t)(bx >> i & 1) << (2 * i + 1);
         at |= (size_t)((sx > sy ? bx : by) >> both) << (2 * both);
         uint32_t v[2];
         memcpy(v, data + at * 8, 8);
         pvr_unpack(v[1], &col[by * nx + bx]);
         pvr_modulation(v[0], v[1] & 1, two, mod + (size_t)by * 4 * pw + bx * bw, pw);
      }
   }
   for (unsigned y = 0; y < h; y++) {
      const unsigned y0 = (y + ph - 2) % ph / 4, y1 = (y0 + 1) % ny, v = (y + 2) & 3;
      const uint8_t *const m = mod + (size_t)y * pw;
      const uint8_t *const up = mod + (size_t)((y + ph - 1) % ph) * pw, *const down = mod + (size_t)((y + 1) % ph) * pw;
      for (unsigned x = 0; x < w; x++) {
         const unsigned x0 = (x + pw - bw / 2) % pw / bw, x1 = (x0 + 1) % nx, u = (x + bw / 2) & (bw - 1);
         const struct pvr_colors *const q[4] = { &col[y0 * nx + x0], &col[y0 * nx + x1], &col[y1 * nx + x0], &col[y1 * nx + x1] };
         const unsigned k[4] = { (bw - u) * (4 - v), u * (4 - v), (bw - u) * v, u * v };
         unsigned t = m[x];
         if (t >= 0x10 && t < PVR_CLEAR) {
            const unsigned side = m[(x + pw - 1) % pw] + m[(x + 1) % pw], ends = up[x] + down[x];
            t = t == 0x10 ? (side + ends + 2) / 4 : ((t == 0x20 ? side : ends) + 1) / 2;
         }
         const unsigned b = t & 15;
         uint32_t px = 0;
         for (unsigned c = 0; c < 4; c++) {
            unsigned s[2];
            for (unsigned i = 0; i < 2; i++) {
               s[i] = q[0]->c[i][c] * k[0] + q[1]->c[i][c] * k[1] + q[2]->c[i][c] * k[2] + q[3]->c[i][c] * k[3];
               s[i] = c < 3 ? (two ? (s[i] >> 2) + (s[i] >> 7) : (s[i] >> 1) + (s[i] >> 6)) :
                              (two ? (s[i] >> 1) + (s[i] >> 5) : s[i] + (s[i] >> 4));
            }
            px |= (c == 3 && (t & PVR_CLEAR) ? 0 : (s[0] * (8 - b) + s[1] * b) >> 3) << (8 * c);
         }
         out[(size_t)y * w + x] = px;
      }
   }
   free(col);
   free(mod);
   return out;
}
