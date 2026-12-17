/*
 * 16 KiB-granule identity MMU setup for Redmi Note 6 Pro (SDM636) Gold cores.
 *
 * Kryo 260 Gold (Cortex-A73 class, MPIDR 0x100-0x103) supports 16 KiB granule
 * (ID_AA64MMFR0_EL1.TGran16 == 1). Used on the lavender-16k-mixed branch so
 * Gold0 boots a 16K TOPAZ_MIXED XNU kernel directly at 1747+ MHz.
 *
 * 36-bit VA (T0SZ=28, TG0=16K): single L2 table of 2048 x 32 MiB blocks
 * covering 0x00000000..0xffffffff (and up to 64 GiB if needed).
 *
 * Physical memory map matches tulip's stock DTB (#29) carveouts:
 *   0x00000000-0x7fffffff  Device / RAM split at 0x40000000
 *   0x85600000-0x94bfffff  Device-nGnRnE (TrustZone/modem/ADSP/WLAN carveouts)
 *   0x9d400000-0x9f7fffff  Normal Non-Cacheable (LK splash framebuffer)
 */
#include <stdint.h>
#include "mmu.h"

#define PG_16K		16384UL
#define BLK_32M		(1UL << 25)
#define NENT_16K	2048

#define ATTR_DEV	0	/* MAIR attr0 = 0x00 Device-nGnRnE */
#define ATTR_WB		1	/* MAIR attr1 = 0xff Normal WB RW-alloc */
#define ATTR_NC		2	/* MAIR attr2 = 0x44 Normal non-cacheable */
#define MAIR_VAL	0x44ff00UL

#define D_BLOCK		1UL
#define D_ATTR(i)	((uint64_t)(i) << 2)
#define D_SH_OUTER	(2UL << 8)
#define D_SH_INNER	(3UL << 8)
#define D_AF		(1UL << 10)
#define D_PXN		(1UL << 53)
#define D_UXN		(1UL << 54)

#define DEV_FLAGS	(D_ATTR(ATTR_DEV) | D_AF | D_PXN | D_UXN)
#define WB_FLAGS	(D_ATTR(ATTR_WB) | D_SH_INNER | D_AF | D_UXN)
#define NC_FLAGS	(D_ATTR(ATTR_NC) | D_SH_OUTER | D_AF | D_PXN | D_UXN)

/* T0SZ=28 (36-bit VA), IRGN0/ORGN0=WBWA, SH0=inner, TG0=16K (2<<14), EPD1=1, IPS=40-bit (2<<32) */
#define TCR_16K_VAL	(28UL | (1UL << 8) | (1UL << 10) | (3UL << 12) | (2UL << 14) | (1UL << 23) | (2UL << 32))

#define SCTLR_M		(1UL << 0)
#define SCTLR_C		(1UL << 2)
#define SCTLR_I		(1UL << 12)

#define rsr(r) ({ uint64_t _v; __asm__ volatile("mrs %0, " r : "=r"(_v)); _v; })
#define wsr(r, v) __asm__ volatile("msr " r ", %0" : : "r"((uint64_t)(v)))

extern char _head[], _end[];

static uint64_t l2_table_16k[NENT_16K] __attribute__((aligned(16384)));

int mmu_enable_16k(struct mmu_info *info)
{
	info->img_lo = (uintptr_t)_head & ~(PG_16K - 1);
	info->img_hi = ((uintptr_t)_end + PG_16K - 1) & ~(PG_16K - 1);
	info->ttbr = (uintptr_t)l2_table_16k;
	info->sctlr_before = rsr("sctlr_el1");

	for (uint64_t i = 0; i < NENT_16K; i++) {
		uint64_t pa = i * BLK_32M;
		uint64_t flags;

		if (pa < 0x40000000UL) {
			flags = DEV_FLAGS;
#ifdef TULIP_RAM4G
		} else if (pa < 0x80000000UL) {
			/* the 4 GB part has no DRAM at 0x40000000..0x7fffffff */
			flags = DEV_FLAGS;
#endif
		} else if (pa >= 0x84000000UL && pa < 0x96000000UL) {
			/* Carveouts (0x85600000..0x94bfffff) rounded safely to 32M blocks */
			flags = DEV_FLAGS;
		} else if (pa >= 0x9c000000UL && pa < 0xa0000000UL) {
			/* Splash framebuffer region (0x9d400000..0x9f7fffff) */
			flags = NC_FLAGS;
		} else if (pa < 0xfe000000UL) {
			flags = WB_FLAGS;
		} else if (pa >= 0x100000000UL && pa < 0x180000000UL) {
			flags = WB_FLAGS;
		} else {
			flags = DEV_FLAGS;
		}
		l2_table_16k[i] = pa | flags | D_BLOCK;
	}

	__asm__ volatile("dsb ish" ::: "memory");
	__asm__ volatile("tlbi vmalle1is" ::: "memory");
	__asm__ volatile("dsb ish" ::: "memory");
	__asm__ volatile("isb" ::: "memory");

	wsr("mair_el1", MAIR_VAL);
	wsr("tcr_el1", TCR_16K_VAL);
	wsr("ttbr0_el1", (uintptr_t)l2_table_16k);
	__asm__ volatile("isb" ::: "memory");

	__asm__ volatile("ic ialluis" ::: "memory");
	__asm__ volatile("dsb ish" ::: "memory");
	__asm__ volatile("isb" ::: "memory");

	uint64_t sctlr = rsr("sctlr_el1");
	sctlr |= SCTLR_M | SCTLR_C | SCTLR_I;
	wsr("sctlr_el1", sctlr);
	__asm__ volatile("isb" ::: "memory");

	info->sctlr_after = rsr("sctlr_el1");
	return 0;
}
