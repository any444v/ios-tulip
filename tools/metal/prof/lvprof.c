/*
 * lvprof NAME|PID SECONDS [HZ [THREAD|=ID]]: a sampling profiler for the phone (it has no sample(1), no perf). HZ times a second
 * every running thread of the process is looked at: its stack (frame pointers) goes to stdout, and the load addresses of the
 * process' images at the end. prof.py makes a table of it on the PC. Root, and the entitlements of lvprof.ent.
 * THREAD: only the threads with this in their name, also when they wait (lines with W in place of S); "?": the names.
 * N lines: when the round began, ms (timeline.py).
 */
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <mach-o/dyld_images.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

extern int proc_listallpids(void *buffer, int size);
extern int proc_name(int pid, void *buffer, uint32_t size);
extern int proc_pidpath(int pid, void *buffer, uint32_t size);
extern kern_return_t mach_vm_read_overwrite(vm_map_t, uint64_t, uint64_t, uint64_t, uint64_t *);

#define DEPTH 90
#define MASK 0x0000007fffffffffull          /* (no pointer signatures) */

static int
rd(task_t t, uint64_t at, void *to, size_t n)
{
	uint64_t got = 0;
	return mach_vm_read_overwrite(t, at, n, (uint64_t)to, &got) == KERN_SUCCESS && got == n;
}

int
main(int argc, char **argv)
{
	if (argc < 3)
		return fprintf(stderr, "lvprof NAME|PID SECONDS [HZ [THREAD]]\n"), 2;
	int pid = atoi(argv[1]), hz = argc > 3 ? atoi(argv[3]) : 500;
	if (pid <= 0) {
		static int all[4096];
		int n = proc_listallpids(all, sizeof(all));
		for (int i = 0; i < n && pid <= 0; i++) {
			char nm[64] = "";
			proc_name(all[i], nm, sizeof(nm));
			if (strcmp(nm, argv[1]) == 0)
				pid = all[i];
		}
	}
	task_t t;
	kern_return_t kr = task_for_pid(mach_task_self(), pid, &t);
	if (kr != KERN_SUCCESS)
		return fprintf(stderr, "task_for_pid %d: %s\n", pid, mach_error_string(kr)), 1;
	mach_timebase_info_data_t tb;
	mach_timebase_info(&tb);
	const uint64_t step = 1000000000ull / hz * tb.denom / tb.numer;
	const uint64_t t0 = mach_absolute_time(), end = t0 + (uint64_t)(atof(argv[2]) * 1e9 * tb.denom / tb.numer);
	const char *const only = argc > 4 ? argv[4] : NULL;
	uint64_t next = t0;
	unsigned rounds = 0, late = 0;
	static char buf[1 << 20];
	setvbuf(stdout, buf, _IOFBF, sizeof(buf));
	while (mach_absolute_time() < end) {
		thread_act_array_t th;
		mach_msg_type_number_t n;
		rounds++;
		printf("N %.2f\n", (double)(mach_absolute_time() - t0) * tb.numer / tb.denom / 1e6);
		if (task_threads(t, &th, &n) != KERN_SUCCESS)
			break;
		for (unsigned i = 0; i < n; i++) {
			thread_basic_info_data_t bi;
			mach_msg_type_number_t c = THREAD_BASIC_INFO_COUNT;
			arm_thread_state64_t s;
			mach_msg_type_number_t sc = ARM_THREAD_STATE64_COUNT;
			thread_identifier_info_data_t id = { 0 };
			mach_msg_type_number_t ic = THREAD_IDENTIFIER_INFO_COUNT;
			thread_info(th[i], THREAD_IDENTIFIER_INFO, (thread_info_t)&id, &ic);
			if (only != NULL) {
				thread_extended_info_data_t x = { 0 };
				mach_msg_type_number_t xc = THREAD_EXTENDED_INFO_COUNT;
				thread_info(th[i], THREAD_EXTENDED_INFO, (thread_info_t)&x, &xc);
				if (*only == '?')
					printf("T %llx %s, priority %d\n", id.thread_id, x.pth_name, x.pth_curpri);
				if (*only == '?' || (*only == '=' ? strtoull(only + 1, NULL, 16) != id.thread_id : strstr(x.pth_name, only) == NULL)) {
					mach_port_deallocate(mach_task_self(), th[i]);
					continue;
				}
			}
			/* one thread by its number: it stands still while its stack is copied (else the walk loses its way in a busy one) */
			static char stack[24576];
			const int known = thread_info(th[i], THREAD_BASIC_INFO, (thread_info_t)&bi, &c) == KERN_SUCCESS;
			const int stop = only != NULL && *only == '=' && thread_suspend(th[i]) == KERN_SUCCESS;
			uint64_t low = 0, high = 0;
			if (known && (only != NULL || bi.run_state == TH_STATE_RUNNING) &&
			    thread_get_state(th[i], ARM_THREAD_STATE64, (thread_state_t)&s, &sc) == KERN_SUCCESS) {
				uint64_t fp = (uint64_t)arm_thread_state64_get_fp(s), f[2];
				if (stop) {
					low = (uint64_t)arm_thread_state64_get_sp(s);
					for (size_t z = sizeof(stack); z >= 1024 && high == 0; z /= 2)
						high = rd(t, low, stack, z) ? low + z : 0;
					thread_resume(th[i]);
				}
				printf("%c %llx %llx %llx", bi.run_state == TH_STATE_RUNNING ? 'S' : 'W', id.thread_id, (uint64_t)arm_thread_state64_get_pc(s) & MASK, (uint64_t)arm_thread_state64_get_lr(s) & MASK);
				for (int d = 0; d < DEPTH && fp && !(fp & 7) && (fp >= low && fp + 16 <= high ? memcpy(f, stack + (fp - low), 16) != NULL : rd(t, fp, f, 16)); d++) {
					printf(" %llx", f[1] & MASK);
					if (f[0] <= fp)
						break;
					fp = f[0];
				}
				putchar('\n');
			} else if (stop) {
				thread_resume(th[i]);
			}
			mach_port_deallocate(mach_task_self(), th[i]);
		}
		vm_deallocate(mach_task_self(), (vm_address_t)th, n * sizeof(*th));
		if (only != NULL && *only == '?')
			break;
		next += step;
		if (mach_absolute_time() < next)
			mach_wait_until(next);
		else
			late++, next = mach_absolute_time();
	}
	printf("R %u %u %d %.3f\n", rounds, late, hz, (double)(mach_absolute_time() - t0) * tb.numer / tb.denom / 1e9);
	struct task_dyld_info di;
	mach_msg_type_number_t c = TASK_DYLD_INFO_COUNT;
	struct dyld_all_image_infos ai;
	if (task_info(t, TASK_DYLD_INFO, (task_info_t)&di, &c) == KERN_SUCCESS && rd(t, di.all_image_info_addr, &ai, sizeof(ai))) {
		printf("C %llx\n", (uint64_t)ai.sharedCacheSlide);
		for (unsigned i = 0; i < ai.infoArrayCount; i++) {
			struct dyld_image_info in;
			char path[256];
			if (!rd(t, (uint64_t)(ai.infoArray + i), &in, sizeof(in)))
				continue;
			memset(path, 0, sizeof(path));
			for (unsigned k = 0; k < sizeof(path) - 16 && (k == 0 || memchr(path, 0, k) == NULL); k += 16)
				if (!rd(t, (uint64_t)in.imageFilePath + k, path + k, 16))
					break;
			printf("I %llx %s\n", (uint64_t)in.imageLoadAddress, path);
		}
	}
	return 0;
}
