/* tulip: can a process write and run code? MAP_JIT (dynamic-codesigning) and RW->RX mprotect.
 * Build on Linux without an SDK (libSystem.tbd lists the symbols used), sign with ldid:
 *   clang -target arm64-apple-ios16.0 -O2 -c jittest.c && ld64.lld -arch arm64 -platform_version ios 16.0 16.0 \
 *     -o jittest jittest.o libSystem.tbd -e _main && ldid -Sjittest-ent.plist jittest
 * On tulip (2026-12-19): both work, with or without the entitlement, also in an app installed by TrollStore. */
#include <stddef.h>
#include <stdint.h>
#define PROT_READ 1
#define PROT_WRITE 2
#define PROT_EXEC 4
#define MAP_PRIVATE 0x2
#define MAP_ANON 0x1000
#define MAP_JIT 0x800
typedef struct __sFILE FILE;
extern FILE *__stdoutp;
void *mmap(void *, size_t, int, int, int, long long);
int mprotect(void *, size_t, int);
int printf(const char *, ...);
int fflush(FILE *);
void *memcpy(void *, const void *, size_t);
void sys_icache_invalidate(void *, size_t);
int *__error(void);
char *strerror(int);
int getpid(void);
int csops(int, unsigned, void *, size_t);

static const uint32_t code[] = { 0x52800540 /* mov w0, #42 */, 0xd65f03c0 /* ret */ };

int main(int argc, char **argv)
{
	uint32_t flags = 0;
	csops(getpid(), 0, &flags, sizeof flags);
	printf("jittest: pid %d, cs flags %#x\n", getpid(), flags);
	if (argc < 2 || argv[1][0] == 'j') {
		void *p = mmap(NULL, 16384, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | MAP_JIT, -1, 0);
		if (p == (void *)-1) {
			printf("MAP_JIT: mmap failed: %s\n", strerror(*__error()));
		} else {
			memcpy(p, code, sizeof code);
			sys_icache_invalidate(p, sizeof code);
			fflush(__stdoutp);
			printf("MAP_JIT: %p returned %d\n", p, ((int (*)(void))p)());
		}
	}
	if (argc < 2 || argv[1][0] == 'm') {
		void *p = mmap(NULL, 16384, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
		memcpy(p, code, sizeof code);
		if (mprotect(p, 16384, PROT_READ | PROT_EXEC) != 0) {
			printf("RW->RX: mprotect failed: %s\n", strerror(*__error()));
		} else {
			sys_icache_invalidate(p, sizeof code);
			fflush(__stdoutp);
			printf("RW->RX: %p returned %d\n", p, ((int (*)(void))p)());
		}
	}
	fflush(__stdoutp);
	return 0;
}
