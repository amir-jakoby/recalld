// Passive proc_pid_rusage v6 energy sampler for one explicitly supplied PID (macOS 27).
// Compile: xcrun clang -std=c17 -O2 -Wall -Wextra -Werror scripts/energy-meter.c -o /tmp/energy-meter
// Usage:   /tmp/energy-meter <PID|self> <whole-seconds> <period-ms: 100 or 1000>
#include <errno.h>
#include <inttypes.h>
#include <libproc.h>
#include <mach/mach_time.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>

static long parse_number(const char *s, long lo, long hi) {
    char *end = NULL;
    errno = 0;
    long n = strtol(s, &end, 10);
    if (errno || *end || n < lo || n > hi) {
        fputs("Invalid positive integer or out of range\n", stderr);
        exit(2);
    }
    return n;
}

static uint64_t ticks_to_ns(uint64_t ticks, mach_timebase_info_data_t tb) {
    return (uint64_t)((__uint128_t)ticks * tb.numer / tb.denom);
}

int main(int argc, char **argv) {
    if (argc != 4) {
        fputs("Usage: energy-meter <PID|self> <whole-seconds> <period-ms: 100 or 1000>\n", stderr);
        return 2;
    }
    bool self = strcmp(argv[1], "self") == 0;
    int pid = self ? getpid() : (int)parse_number(argv[1], 1, 2147483647);
    uint64_t seconds = (uint64_t)parse_number(argv[2], 1, 86400);
    uint64_t ms = (uint64_t)parse_number(argv[3], 100, 1000);
    if (ms != 100 && ms != 1000) {
        fputs("period-ms must be 100 or 1000\n", stderr);
        return 2;
    }
    mach_timebase_info_data_t tb;
    if (mach_timebase_info(&tb) != 0 || !tb.denom || !tb.numer) return 3;
    uint64_t n = seconds * 1000 / ms;
    puts("i,pid,start,uuid,abs_ns,cont_ns,read_ns,cpu_ns,p_cpu_ns,own_nj,billed_nj,"
         "serviced_nj,p_own_nj,rss_B,foot_B,peak_B,neural_B,diskwrite_B,logical_B,intr,pkgidle");
    uint64_t start = mach_absolute_time();
    for (uint64_t i = 0; i <= n; i++) {
        uint64_t deadline = start + (uint64_t)((__uint128_t)i * ms * 1000000 * tb.denom / tb.numer);
        while (mach_absolute_time() < deadline) {
            kern_return_t kr = mach_wait_until(deadline);
            if (kr != 0 && kr != KERN_ABORTED) return 4;
        }
        struct rusage_info_v6 r = {0};
        uint64_t lo = mach_absolute_time();
        uint64_t continuous = mach_continuous_time();
        if (proc_pid_rusage(pid, RUSAGE_INFO_V6, (rusage_info_t *)&r) != 0) {
            perror("proc_pid_rusage(v6) failed");
            return 5;
        }
        uint64_t hi = mach_absolute_time();
        if (r.ri_proc_exit_abstime != 0) return 6;
        printf("%" PRIu64 ",%d,%" PRIu64 ",", i, pid, r.ri_proc_start_abstime);
        for (unsigned j = 0; j < sizeof r.ri_uuid; j++) printf("%02x", (unsigned)r.ri_uuid[j]);
        uint64_t fields[] = {
            ticks_to_ns(lo + (hi - lo) / 2, tb),
            ticks_to_ns(continuous + (hi - lo) / 2, tb),
            ticks_to_ns(hi - lo, tb),
            ticks_to_ns(r.ri_user_time + r.ri_system_time, tb),
            ticks_to_ns(r.ri_user_ptime + r.ri_system_ptime, tb),
            r.ri_energy_nj,
            r.ri_billed_energy,
            r.ri_serviced_energy,
            r.ri_penergy_nj,
            r.ri_resident_size,
            r.ri_phys_footprint,
            r.ri_lifetime_max_phys_footprint,
            r.ri_neural_footprint,
            r.ri_diskio_byteswritten,
            r.ri_logical_writes,
            r.ri_interrupt_wkups,
            r.ri_pkg_idle_wkups,
        };
        for (size_t j = 0; j < sizeof fields / sizeof *fields; j++) printf(",%" PRIu64, fields[j]);
        putchar('\n');
        if (ferror(stdout)) return 7;
        if (self && i < n) {
            volatile uint64_t k = i;
            for (unsigned j = 0; j < 3000000; j++) k = k * 3 + 1;
        }
    }
    return fflush(stdout) ? 7 : 0;
}
