/* SPDX-License-Identifier: GPL-2.0 */
/*
 * uv-hwctl — Undervolty USB Native AM5 Ring-0 Hardware Control,
 * Platform Tuning (amd-pstate-epp / amd_3d_vcache / soft-clamp),
 * Deterministic Micro-Benchmark, and Resonant Pulse/Cliff Engine.
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <glob.h>
#include <inttypes.h>
#include <limits.h>
#include <math.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/prctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "../kmod/undervolty_smu_uapi.h"

/* --------------------------------------------------------------------------
 * Small utilities
 * -------------------------------------------------------------------------- */

static uint64_t now_mono_ns(void)
{
	struct timespec ts;

	clock_gettime(CLOCK_MONOTONIC_RAW, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

static void sleep_ms(uint64_t ms)
{
	struct timespec req, rem;

	req.tv_sec = (time_t)(ms / 1000ULL);
	req.tv_nsec = (long)((ms % 1000ULL) * 1000000ULL);
	while (nanosleep(&req, &rem) == -1 && errno == EINTR)
		req = rem;
}

static void json_print_escaped(const char *s)
{
	const unsigned char *p = (const unsigned char *)(s ? s : "");

	putchar('"');
	for (; *p; p++) {
		switch (*p) {
		case '"':  fputs("\\\"", stdout); break;
		case '\\': fputs("\\\\", stdout); break;
		case '\b': fputs("\\b", stdout);  break;
		case '\f': fputs("\\f", stdout);  break;
		case '\n': fputs("\\n", stdout);  break;
		case '\r': fputs("\\r", stdout);  break;
		case '\t': fputs("\\t", stdout);  break;
		default:
			if (*p < 0x20)
				printf("\\u%04x", *p);
			else
				putchar(*p);
			break;
		}
	}
	putchar('"');
}

static bool read_sysfs_str(const char *path, char *buf, size_t len)
{
	int fd;
	ssize_t n;

	if (!buf || len == 0)
		return false;
	buf[0] = '\0';

	fd = open(path, O_RDONLY);
	if (fd < 0)
		return false;
	n = read(fd, buf, len - 1);
	close(fd);
	if (n <= 0) {
		buf[0] = '\0';
		return false;
	}
	buf[n] = '\0';
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r' ||
			 buf[n - 1] == ' ' || buf[n - 1] == '\t'))
		buf[--n] = '\0';
	return true;
}

static bool write_sysfs_str(const char *path, const char *val)
{
	int fd;
	ssize_t n;
	size_t len = strlen(val);

	fd = open(path, O_WRONLY);
	if (fd < 0)
		return false;
	n = write(fd, val, len);
	close(fd);
	return n == (ssize_t)len;
}

static long read_sysfs_long(const char *path, long fallback)
{
	char buf[64];
	char *end = NULL;
	long v;

	if (!read_sysfs_str(path, buf, sizeof(buf)))
		return fallback;
	v = strtol(buf, &end, 10);
	if (end == buf)
		return fallback;
	return v;
}

static int open_smu_dev(void)
{
	int fd = open(UV_SMU_DEVICE_PATH, O_RDWR);

	if (fd < 0) {
		fprintf(stdout,
			"{\"ok\":false,\"error\":\"DEVICE_OPEN_FAILED\",\"errno\":%d,\"message\":\"Cannot open %s (%s). Is undervolty_smu.ko loaded?\"}\n",
			errno, UV_SMU_DEVICE_PATH, strerror(errno));
	}
	return fd;
}

static bool find_vcache_sysfs(char *out, size_t out_len)
{
	static const char *const patterns[] = {
		"/sys/bus/platform/drivers/amd_x3d_vcache/*/amd_x3d_mode",
		"/sys/bus/platform/drivers/amd_3d_vcache/*/amd_x3d_mode",
		"/sys/devices/platform/AMDI0101:*/amd_x3d_mode",
		"/sys/bus/platform/devices/AMDI0101:*/amd_x3d_mode",
		"/sys/bus/platform/drivers/amd_x3d_vcache/*/amd_3d_vcache_mode",
		"/sys/devices/platform/AMDI0101:*/amd_3d_vcache_mode",
		"/sys/bus/platform/devices/AMDI0101:*/amd_3d_vcache_mode",
	};
	size_t i;

	out[0] = '\0';
	for (i = 0; i < sizeof(patterns) / sizeof(patterns[0]); i++) {
		glob_t g;

		memset(&g, 0, sizeof(g));
		if (glob(patterns[i], 0, NULL, &g) == 0 && g.gl_pathc > 0) {
			snprintf(out, out_len, "%s", g.gl_pathv[0]);
			globfree(&g);
			return true;
		}
		globfree(&g);
	}
	return false;
}

static int32_t resolve_tctl_mc_with_hwmon_fallback(int32_t smn_tctl_mc)
{
	glob_t g;
	size_t i;

	if (smn_tctl_mc > 0 && smn_tctl_mc <= 135000)
		return smn_tctl_mc;

	memset(&g, 0, sizeof(g));
	if (glob("/sys/class/hwmon/hwmon*/name", 0, NULL, &g) == 0) {
		for (i = 0; i < g.gl_pathc; i++) {
			char name[64] = "";

			if (!read_sysfs_str(g.gl_pathv[i], name, sizeof(name)))
				continue;
			if (!strcmp(name, "k10temp") || !strcmp(name, "zenpower")) {
				char tpath[320];
				const char *slash = strrchr(g.gl_pathv[i], '/');

				if (slash) {
					size_t dir_len = (size_t)(slash - g.gl_pathv[i]);
					long val;

					if (dir_len + 16 < sizeof(tpath)) {
						snprintf(tpath, sizeof(tpath), "%.*s/temp1_input",
							 (int)dir_len, g.gl_pathv[i]);
						val = read_sysfs_long(tpath, -1);
						if (val > 0 && val <= 135000) {
							globfree(&g);
							return (int32_t)val;
						}
					}
				}
			}
		}
	}
	globfree(&g);
	return 0;
}

static bool pin_thread_to_cpu(uint32_t os_cpu)
{
	cpu_set_t set;

	CPU_ZERO(&set);
	CPU_SET(os_cpu, &set);
	return sched_setaffinity(0, sizeof(set), &set) == 0;
}

/* --------------------------------------------------------------------------
 * AMD CPPC +200 MHz Boost Unlock (MSR_AMD_CPPC_REQ.Max_Perf = 0xFF) &
 * Per-core Soft-Landing Frequency Clamping across SMU CO transitions
 * -------------------------------------------------------------------------- */

static long get_peak_amd_pstate_max_khz(const struct uv_topology_req *topo)
{
	long peak_khz = 0;

	if (topo && topo->count > 0) {
		for (uint32_t i = 0; i < topo->count && i < UV_MAX_CORES; i++) {
			char fpath[160];
			long f_pstate, f_info, f_best;

			snprintf(fpath, sizeof(fpath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/amd_pstate_max_freq",
				 topo->cores[i].os_cpu_primary);
			f_pstate = read_sysfs_long(fpath, 0);
			snprintf(fpath, sizeof(fpath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_max_freq",
				 topo->cores[i].os_cpu_primary);
			f_info = read_sysfs_long(fpath, 0);
			f_best = f_pstate > f_info ? f_pstate : f_info;
			if (f_best > peak_khz)
				peak_khz = f_best;
		}
	}
	if (peak_khz == 0) {
		long ncpu = sysconf(_SC_NPROCESSORS_CONF);
		if (ncpu <= 0)
			ncpu = 1;
		for (long c = 0; c < ncpu && c < 256; c++) {
			char fpath[160];
			long f_pstate, f_info, f_best;

			snprintf(fpath, sizeof(fpath),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/amd_pstate_max_freq", c);
			f_pstate = read_sysfs_long(fpath, 0);
			snprintf(fpath, sizeof(fpath),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/cpuinfo_max_freq", c);
			f_info = read_sysfs_long(fpath, 0);
			f_best = f_pstate > f_info ? f_pstate : f_info;
			if (f_best > peak_khz)
				peak_khz = f_best;
		}
	}
	return peak_khz;
}

static bool is_cpu_soft_clamped(uint32_t os_cpu)
{
	char path[160];
	long cur_max, info_max;

	snprintf(path, sizeof(path),
		 "/sys/devices/system/cpu/cpu%u/cpufreq/scaling_max_freq", os_cpu);
	cur_max = read_sysfs_long(path, -1);
	if (cur_max <= 0)
		return false;

	snprintf(path, sizeof(path),
		 "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_max_freq", os_cpu);
	info_max = read_sysfs_long(path, -1);
	if (info_max <= 0)
		return false;

	/* Allow 5 MHz sysfs rounding slack while catching any genuine soft-clamp (e.g. 3800 MHz < 5756 MHz) */
	return (cur_max + 5000L) < info_max;
}

static bool should_unlock_cppc_boost(int fd, const struct uv_topology_req *topo,
				     long *pstate_max_khz_out, uint32_t *fmax_mhz_out,
				     bool *sim_mode_out)
{
	struct uv_hw_info info;
	long pstate_max_khz;

	if (pstate_max_khz_out) *pstate_max_khz_out = 0;
	if (fmax_mhz_out) *fmax_mhz_out = 0;
	if (sim_mode_out) *sim_mode_out = false;
	if (fd < 0)
		return false;

	memset(&info, 0, sizeof(info));
	if (ioctl(fd, UV_IOC_GET_INFO, &info) < 0)
		return false;

	pstate_max_khz = get_peak_amd_pstate_max_khz(topo);
	if (pstate_max_khz_out) *pstate_max_khz_out = pstate_max_khz;
	if (fmax_mhz_out) *fmax_mhz_out = info.fmax_mhz;
	if (sim_mode_out) *sim_mode_out = (info.sim_mode != 0U);

	if (info.sim_mode || info.fmax_mhz == 0U || pstate_max_khz <= 0L)
		return false;

	/* Require > 15 MHz gap so 0.2-5 MHz ACPI/sysfs rounding at stock FMax never falsely triggers,
	 * while the smallest AM5 BIOS PBO Boost Override step (+25 MHz) always unlocks cleanly. */
	return ((long)info.fmax_mhz * 1000L) > (pstate_max_khz + 15000L);
}

static bool is_amd_pstate_epp_cpu(long cpu)
{
	char path[160], buf[64];

	snprintf(path, sizeof(path),
		 "/sys/devices/system/cpu/cpu%ld/cpufreq/scaling_driver", cpu);
	if (read_sysfs_str(path, buf, sizeof(buf)) && !strcmp(buf, "amd-pstate-epp"))
		return true;
	snprintf(path, sizeof(path),
		 "/sys/devices/system/cpu/cpu%ld/cpufreq/energy_performance_preference", cpu);
	return read_sysfs_str(path, buf, sizeof(buf));
}

static bool unlock_cppc_boost_for_cpu(int fd, uint32_t os_cpu,
				      uint32_t *readback_out, bool *enabled_out)
{
	struct uv_cppc_boost_req req;

	if (fd < 0 || is_cpu_soft_clamped(os_cpu))
		return false;

	memset(&req, 0, sizeof(req));
	req.cpu = os_cpu;
	req.max_perf = 0xFFU;
	req.flags = UV_CPPC_FLAG_RELAX_MIN_PERF;
	if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &req) < 0)
		return false;

	if (readback_out) *readback_out = req.readback_max_perf;
	if (enabled_out) *enabled_out = (req.cppc_enabled != 0U);
	return (req.cppc_enabled != 0U && req.readback_max_perf == 0xFFU);
}

static uint32_t relax_cppc_min_perf_all(int fd, uint32_t *min_rb_out)
{
	struct uv_cppc_boost_req req;

	if (min_rb_out) *min_rb_out = 0;
	if (fd < 0)
		return 0;

	memset(&req, 0, sizeof(req));
	req.max_perf = 0;
	req.flags = UV_CPPC_FLAG_ALL_CPUS | UV_CPPC_FLAG_RELAX_MIN_PERF;
	if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &req) < 0)
		return 0;
	if (min_rb_out) *min_rb_out = req.readback_min_perf;
	return req.updated_count;
}

static void unlock_cppc_boost_for_core(int fd, const struct uv_core_desc *cd)
{
	if (fd < 0 || !cd)
		return;
	(void)unlock_cppc_boost_for_cpu(fd, cd->os_cpu_primary, NULL, NULL);
	if (cd->os_cpu_sibling != 0xFFFFFFFFU && cd->os_cpu_sibling != cd->os_cpu_primary)
		(void)unlock_cppc_boost_for_cpu(fd, cd->os_cpu_sibling, NULL, NULL);
}

static int parse_cpu_csv_list(const char *spec, uint32_t *out, uint32_t max_out);

static int resolve_logical_core_for_os_cpu(const struct uv_topology_req *topo, uint32_t os_cpu)
{
	if (!topo)
		return -1;
	for (uint32_t i = 0; i < topo->count && i < UV_MAX_CORES; i++) {
		if (topo->cores[i].os_cpu_primary == os_cpu ||
		    (topo->cores[i].os_cpu_sibling != 0xFFFFFFFFU &&
		     topo->cores[i].os_cpu_sibling == os_cpu))
			return (int)topo->cores[i].logical_core;
	}
	return -1;
}

static uint32_t unlock_cppc_boost_all_unclamped(int fd, uint32_t *readback_out, bool *enabled_out)
{
	long ncpu = sysconf(_SC_NPROCESSORS_CONF);
	uint32_t unlocked_cnt = 0;
	uint32_t last_rb = 0;
	bool any_en = false;

	if (fd < 0)
		return 0;
	if (ncpu <= 0)
		ncpu = sysconf(_SC_NPROCESSORS_ONLN);
	if (ncpu <= 0)
		ncpu = 1;

	for (long c = 0; c < ncpu && c < 512; c++) {
		uint32_t rb = 0;
		bool en = false;

		if (unlock_cppc_boost_for_cpu(fd, (uint32_t)c, &rb, &en)) {
			unlocked_cnt++;
			last_rb = rb;
		}
		if (en) {
			any_en = true;
			if (last_rb == 0U)
				last_rb = rb;
		}
	}
	if (readback_out) *readback_out = last_rb;
	if (enabled_out) *enabled_out = any_en;
	return unlocked_cnt;
}

struct soft_clamp_saved {
	uint32_t cpus[2];
	long saved_max_khz[2];
	int count;
};

static void soft_clamp_begin(const struct uv_core_desc *cd, long clamp_khz,
			     struct soft_clamp_saved *sv)
{
	char path[160], val[32];
	uint32_t list[2];
	int n = 0, i;

	memset(sv, 0, sizeof(*sv));
	if (clamp_khz <= 0 || !cd)
		return;

	list[n++] = cd->os_cpu_primary;
	if (cd->os_cpu_sibling != 0xFFFFFFFFU && cd->os_cpu_sibling != cd->os_cpu_primary)
		list[n++] = cd->os_cpu_sibling;

	for (i = 0; i < n; i++) {
		long cur_max, min_f, max_f, target;

		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/scaling_max_freq", list[i]);
		cur_max = read_sysfs_long(path, -1);
		if (cur_max <= 0)
			continue;

		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_min_freq", list[i]);
		min_f = read_sysfs_long(path, 400000);
		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_max_freq", list[i]);
		max_f = read_sysfs_long(path, cur_max);

		target = clamp_khz;
		if (target < min_f) target = min_f;
		if (target > max_f) target = max_f;

		if (target < cur_max) {
			sv->cpus[sv->count] = list[i];
			sv->saved_max_khz[sv->count] = cur_max;
			sv->count++;
			snprintf(path, sizeof(path),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/scaling_max_freq", list[i]);
			snprintf(val, sizeof(val), "%ld", target);
			write_sysfs_str(path, val);
		}
	}

	if (sv->count > 0)
		usleep(10000); /* 10 ms boost ramp-down */
}

static void soft_clamp_end(int fd, const struct soft_clamp_saved *sv, bool unlock_cppc)
{
	char path[160], val[32];
	int i;

	if (!sv || sv->count <= 0)
		return;

	usleep(15000); /* 15 ms voltage rail settle before releasing boost ceiling */
	for (i = 0; i < sv->count; i++) {
		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/scaling_max_freq", sv->cpus[i]);
		snprintf(val, sizeof(val), "%ld", sv->saved_max_khz[i]);
		write_sysfs_str(path, val);
		/*
		 * Writing scaling_max_freq causes amd-pstate-epp to rewrite MSR_AMD_CPPC_REQ.Max_Perf
		 * back to stock CPPC_CAP1.HighestPerf (e.g. 236). Re-assert 0xFF immediately when
		 * PBO fmaxMhz > amdPstateMaxMhz and this CPU is no longer soft-clamped!
		 */
		if (unlock_cppc && fd >= 0)
			(void)unlock_cppc_boost_for_cpu(fd, sv->cpus[i], NULL, NULL);
	}
}

/* --------------------------------------------------------------------------
 * Subcommands
 * -------------------------------------------------------------------------- */

static int cmd_info(int fd)
{
	struct uv_hw_info info;
	struct uv_topology_req topo;
	struct uv_cs_req cs;
	char mb_vendor[128] = "", mb_name[128] = "", bios_ver[128] = "";
	char scaling_drv[64] = "", gov[64] = "", epp[64] = "";
	char isol[128] = "", nohz[128] = "", vcache_path[256] = "", vcache_mode[64] = "";
	long pstate_max_khz = 0;
	uint32_t i;
	bool has_nonzero_co = false;
	bool has_nonzero_cs = false;
	static const char *const tier_names[UV_CS_TIERS] = { "Min", "Low", "Med", "High", "Max" };

	memset(&info, 0, sizeof(info));
	memset(&topo, 0, sizeof(topo));
	memset(&cs, 0, sizeof(cs));

	if (ioctl(fd, UV_IOC_GET_INFO, &info) < 0) {
		printf("{\"ok\":false,\"error\":\"IOCTL_GET_INFO\",\"errno\":%d}\n", errno);
		return 1;
	}
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) < 0) {
		printf("{\"ok\":false,\"error\":\"IOCTL_GET_TOPOLOGY\",\"errno\":%d}\n", errno);
		return 1;
	}
	if (info.cs_supported) {
		if (ioctl(fd, UV_IOC_GET_CS, &cs) == 0) {
			for (i = 0; i < UV_CS_TIERS; i++) {
				if (cs.tiers[i].low != 0 || cs.tiers[i].med != 0 || cs.tiers[i].high != 0)
					has_nonzero_cs = true;
			}
		}
	}

	read_sysfs_str("/sys/class/dmi/id/board_vendor", mb_vendor, sizeof(mb_vendor));
	read_sysfs_str("/sys/class/dmi/id/board_name", mb_name, sizeof(mb_name));
	read_sysfs_str("/sys/class/dmi/id/bios_version", bios_ver, sizeof(bios_ver));
	read_sysfs_str("/sys/devices/system/cpu/cpu0/cpufreq/scaling_driver", scaling_drv, sizeof(scaling_drv));
	read_sysfs_str("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", gov, sizeof(gov));
	read_sysfs_str("/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference", epp, sizeof(epp));
	/* Scan all cores for peak amd_pstate_max_freq so Dual-CCD X3D reports CCD1's true +200 MHz boost */
	pstate_max_khz = get_peak_amd_pstate_max_khz(&topo);
	read_sysfs_str("/sys/devices/system/cpu/isolated", isol, sizeof(isol));
	read_sysfs_str("/sys/devices/system/cpu/nohz_full", nohz, sizeof(nohz));
	if (!strcmp(isol, "(null)") || !strcmp(isol, "none"))
		isol[0] = '\0';
	if (!strcmp(nohz, "(null)") || !strcmp(nohz, "none"))
		nohz[0] = '\0';
	if (find_vcache_sysfs(vcache_path, sizeof(vcache_path)))
		read_sysfs_str(vcache_path, vcache_mode, sizeof(vcache_mode));

	struct uv_cppc_boost_req cppc_q;
	uint32_t probe_cpu = 0;
	uint32_t best_rank = 0;

	memset(&cppc_q, 0, sizeof(cppc_q));
	for (i = 0; i < topo.count && i < UV_MAX_CORES; i++) {
		if (topo.cores[i].cppc_highest_perf >= best_rank) {
			best_rank = topo.cores[i].cppc_highest_perf;
			probe_cpu = topo.cores[i].os_cpu_primary;
		}
	}
	cppc_q.cpu = probe_cpu;
	cppc_q.max_perf = 0;
	(void)ioctl(fd, UV_IOC_SET_CPPC_BOOST, &cppc_q);
	bool cppc_unlocked = (cppc_q.cppc_enabled != 0U && cppc_q.readback_max_perf == 0xFFU);

	for (i = 0; i < topo.count; i++) {
		if (topo.cores[i].co_valid && topo.cores[i].co_offset != 0)
			has_nonzero_co = true;
	}

	/* Zen 4 7000X3D hardware TjMax = 89C; Zen 5 9000X3D (2nd-Gen inverted V-Cache) & non-X3D = 95C */
	double rec_temp = (info.is_x3d && info.arch_gen < 5) ? 89.0 : 95.0;
	int32_t eff_tctl_mc = resolve_tctl_mc_with_hwmon_fallback(info.tctl_mc);

	printf("{\"ok\":true,\"abiVersion\":%u,\"simMode\":%s,\"cpu\":{",
	       info.abi_version, info.sim_mode ? "true" : "false");
	printf("\"name\":"); json_print_escaped(info.cpu_name);
	printf(",\"codeName\":"); json_print_escaped(info.codename);
	printf(",\"cpuid\":\"0x%08X\",\"family\":\"FAMILY_%02XH\",\"model\":\"0x%02X\",\"stepping\":%u",
	       info.cpuid_eax, info.family, info.model, info.stepping);
	printf(",\"smuVersion\":\"%u.%u.%u\",\"smuVersionRaw\":\"0x%08X\",\"smuType\":%u",
	       (info.smu_version >> 16) & 0xFFU, (info.smu_version >> 8) & 0xFFU,
	       info.smu_version & 0xFFU, info.smu_version, info.smu_type);
	printf(",\"archGeneration\":\"%s\",\"isX3d\":%s,\"isApuSmu\":%s",
	       info.arch_gen == 5 ? "Zen5" : (info.arch_gen == 4 ? "Zen4" : "Unknown"),
	       info.is_x3d ? "true" : "false", info.is_apu ? "true" : "false");
	printf(",\"recommendedMaxTempC\":%.1f,\"mwaitxSupported\":%s",
	       rec_temp, info.mwaitx_supported ? "true" : "false");
	printf(",\"mbVendor\":"); json_print_escaped(mb_vendor);
	printf(",\"mbName\":"); json_print_escaped(mb_name);
	printf(",\"biosVersion\":"); json_print_escaped(bios_ver);
	printf("},\"topology\":{\"physicalCores\":%u,\"logicalThreads\":%u,\"threadsPerCore\":%u,\"ccds\":%u},",
	       info.physical_cores, info.logical_threads, info.threads_per_core, info.ccds);
	printf("\"platform\":{\"scalingDriver\":"); json_print_escaped(scaling_drv);
	printf(",\"governor\":"); json_print_escaped(gov);
	printf(",\"epp\":"); json_print_escaped(epp);
	printf(",\"amdPstateMaxMhz\":%.1f,\"isolatedCpus\":", pstate_max_khz / 1000.0);
	json_print_escaped(isol);
	printf(",\"nohzFullCpus\":"); json_print_escaped(nohz);
	printf(",\"amd3dVcachePath\":"); json_print_escaped(vcache_path);
	printf(",\"amd3dVcacheMode\":"); json_print_escaped(vcache_mode);
	printf(",\"cppcEnabled\":%s,\"cppcMaxPerf\":%u,\"cppcMinPerf\":%u,\"cppcBoostUnlocked\":%s",
	       cppc_q.cppc_enabled ? "true" : "false", cppc_q.readback_max_perf,
	       cppc_q.readback_min_perf, cppc_unlocked ? "true" : "false");
	printf("},\"pbo\":{\"coMin\":%d,\"coMax\":%d,\"hasNonZeroCo\":%s,\"fmaxMhz\":%u,\"pboScalar\":%.2f,\"isExpoActive\":%s},",
	       info.co_min, info.co_max, has_nonzero_co ? "true" : "false",
	       info.fmax_mhz, info.pbo_scalar_x100 / 100.0,
	       info.expo_active ? "true" : "false");
	printf("\"curveShaper\":{\"supported\":%s,\"hasNonZero\":%s,\"tiers\":[",
	       info.cs_supported ? "true" : "false", has_nonzero_cs ? "true" : "false");
	for (i = 0; i < UV_CS_TIERS && info.cs_supported; i++) {
		printf("%s{\"tier\":\"%s\",\"low\":%d,\"med\":%d,\"high\":%d}",
		       i ? "," : "", tier_names[i],
		       (int)cs.tiers[i].low, (int)cs.tiers[i].med, (int)cs.tiers[i].high);
	}
	printf("]},\"thermal\":{\"tctlC\":%.2f,\"ccd0C\":", eff_tctl_mc / 1000.0);
	if (info.ccd0_valid) printf("%.2f", info.ccd0_mc / 1000.0); else printf("null");
	printf(",\"ccd1C\":");
	if (info.ccd1_valid) printf("%.2f", info.ccd1_mc / 1000.0); else printf("null");
	printf(",\"prochot\":%s},\"cores\":[", info.prochot ? "true" : "false");

	long resolved_cppc[UV_MAX_CORES];
	long sys_cppc[UV_MAX_CORES];
	uint32_t min_k_cppc = UINT32_MAX;
	uint32_t max_k_cppc = 0;

	if (topo.count > UV_MAX_CORES)
		topo.count = UV_MAX_CORES;

	for (i = 0; i < topo.count; i++) {
		uint32_t v = topo.cores[i].cppc_highest_perf;

		resolved_cppc[i] = (long)v;
		sys_cppc[i] = 0;
		if (v < min_k_cppc)
			min_k_cppc = v;
		if (v > max_k_cppc)
			max_k_cppc = v;
	}
	if (topo.count > 0 && (max_k_cppc == 0 || (topo.count > 1 && max_k_cppc <= min_k_cppc))) {
		long min_sys = LONG_MAX;
		long max_sys = 0;
		bool all_sys_valid = true;

		for (i = 0; i < topo.count; i++) {
			char spath[160];
			long sv;

			snprintf(spath, sizeof(spath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/amd_pstate_highest_perf",
				 topo.cores[i].os_cpu_primary);
			sv = read_sysfs_long(spath, 0);
			if (sv <= 0) {
				snprintf(spath, sizeof(spath),
					 "/sys/devices/system/cpu/cpu%u/acpi_cppc/highest_perf",
					 topo.cores[i].os_cpu_primary);
				sv = read_sysfs_long(spath, 0);
			}
			sys_cppc[i] = sv;
			if (sv <= 0) {
				all_sys_valid = false;
			} else {
				if (sv < min_sys)
					min_sys = sv;
				if (sv > max_sys)
					max_sys = sv;
			}
		}
		if (all_sys_valid &&
		    ((topo.count > 1 && max_sys > min_sys) || max_sys > (long)max_k_cppc)) {
			for (i = 0; i < topo.count; i++)
				resolved_cppc[i] = sys_cppc[i];
		} else {
			for (i = 0; i < topo.count; i++) {
				if (resolved_cppc[i] <= 0 && sys_cppc[i] > 0)
					resolved_cppc[i] = sys_cppc[i];
			}
		}
	}

	for (i = 0; i < topo.count; i++) {
		const struct uv_core_desc *cd = &topo.cores[i];
		char ppath[160];
		long highest_perf = resolved_cppc[i];
		long core_max_khz = 0;

		snprintf(ppath, sizeof(ppath),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/amd_pstate_max_freq",
			 cd->os_cpu_primary);
		core_max_khz = read_sysfs_long(ppath, 0);
		if (core_max_khz <= 0) {
			snprintf(ppath, sizeof(ppath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/cpuinfo_max_freq",
				 cd->os_cpu_primary);
			core_max_khz = read_sysfs_long(ppath, 0);
		}
		printf("%s{\"logicalCore\":%u,\"physicalSlot\":%u,\"ccd\":%u,\"ccx\":%u,"
		       "\"osThreads\":[%u",
		       i ? "," : "", cd->logical_core, cd->physical_slot, cd->ccd, cd->ccx,
		       cd->os_cpu_primary);
		if (cd->os_cpu_sibling != 0xFFFFFFFFU)
			printf(",%u", cd->os_cpu_sibling);
		printf("],\"apicIds\":[%u", cd->apic_id_primary);
		if (cd->os_cpu_sibling != 0xFFFFFFFFU)
			printf(",%u", cd->apic_id_sibling);
		printf("],\"cppcPerfRank\":%ld,\"maxFreqMhz\":%.1f,\"coOffset\":",
		       highest_perf, core_max_khz / 1000.0);
		if (cd->co_valid) printf("%d", cd->co_offset); else printf("null");
		printf("}");
	}
	printf("]}\n");
	return 0;
}

static int cmd_get_co(int fd)
{
	struct uv_topology_req topo;
	uint32_t i;

	memset(&topo, 0, sizeof(topo));
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) < 0) {
		printf("{\"ok\":false,\"error\":\"IOCTL_GET_TOPOLOGY\",\"errno\":%d}\n", errno);
		return 1;
	}
	printf("{\"ok\":true,\"cores\":[");
	for (i = 0; i < topo.count; i++) {
		printf("%s{\"logicalCore\":%u,\"ccd\":%u,\"physicalSlot\":%u,\"coOffset\":%d}",
		       i ? "," : "", topo.cores[i].logical_core, topo.cores[i].ccd,
		       topo.cores[i].physical_slot, topo.cores[i].co_offset);
	}
	printf("]}\n");
	return 0;
}

static int apply_single_core_co(int fd, const struct uv_topology_req *topo,
				uint32_t core_idx, int offset, bool verify,
				long soft_clamp_khz, bool unlock_cppc,
				int *readback_out, uint32_t *status_out)
{
	struct uv_co_req req;
	struct soft_clamp_saved sv;
	int rc;

	if (core_idx >= topo->count)
		return -EINVAL;

	memset(&req, 0, sizeof(req));
	req.logical_core = core_idx;
	req.offset = offset;
	req.flags = UV_CO_FLAG_USE_LOGICAL | (verify ? UV_CO_FLAG_VERIFY : 0U);

	/* Soft-landing frequency clamp when stepping voltage downward (negative offset) */
	memset(&sv, 0, sizeof(sv));
	if (offset < 0 && soft_clamp_khz > 0)
		soft_clamp_begin(&topo->cores[core_idx], soft_clamp_khz, &sv);

	rc = ioctl(fd, UV_IOC_SET_CO, &req);

	if (sv.count > 0)
		soft_clamp_end(fd, &sv, unlock_cppc);
	else if (unlock_cppc && fd >= 0)
		unlock_cppc_boost_for_core(fd, &topo->cores[core_idx]);

	if (readback_out) *readback_out = req.readback;
	if (status_out) *status_out = req.smu_status;
	return rc;
}

static int cmd_set_co(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	int core = -1, offset = 0, all_val = 0;
	bool has_core = false, has_offset = false, has_all = false;
	bool verify = true;
	long soft_clamp_khz = 3800000;
	const char *map_str = NULL;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--core") && i + 1 < argc) { core = atoi(argv[++i]); has_core = true; }
		else if (!strcmp(argv[i], "--offset") && i + 1 < argc) { offset = atoi(argv[++i]); has_offset = true; }
		else if (!strcmp(argv[i], "--all") && i + 1 < argc) { all_val = atoi(argv[++i]); has_all = true; }
		else if (!strcmp(argv[i], "--map") && i + 1 < argc) { map_str = argv[++i]; }
		else if (!strcmp(argv[i], "--no-verify")) { verify = false; }
		else if (!strcmp(argv[i], "--no-soft-clamp")) { soft_clamp_khz = 0; }
		else if (!strcmp(argv[i], "--soft-clamp-khz") && i + 1 < argc) { soft_clamp_khz = atol(argv[++i]); }
	}

	memset(&topo, 0, sizeof(topo));
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) < 0) {
		printf("{\"ok\":false,\"error\":\"IOCTL_GET_TOPOLOGY\",\"errno\":%d}\n", errno);
		return 1;
	}
	bool unlock_cppc = should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL);

	if (has_all) {
		struct uv_co_req req;
		struct soft_clamp_saved clamps[UV_MAX_CORES];
		uint32_t clamped_cnt = 0;

		memset(clamps, 0, sizeof(clamps));
		if (all_val < 0 && soft_clamp_khz > 0) {
			for (uint32_t c = 0; c < topo.count && c < UV_MAX_CORES; c++) {
				soft_clamp_begin(&topo.cores[c], soft_clamp_khz, &clamps[c]);
				if (clamps[c].count > 0)
					clamped_cnt++;
			}
		}

		memset(&req, 0, sizeof(req));
		req.offset = all_val;
		req.flags = UV_CO_FLAG_ALL_CORES | (verify ? UV_CO_FLAG_VERIFY : 0U);
		int rc_all = ioctl(fd, UV_IOC_SET_CO, &req);
		int saved_errno = errno;

		if (clamped_cnt > 0) {
			for (uint32_t c = 0; c < topo.count && c < UV_MAX_CORES; c++)
				soft_clamp_end(fd, &clamps[c], unlock_cppc);
		} else if (unlock_cppc) {
			(void)unlock_cppc_boost_all_unclamped(fd, NULL, NULL);
		}

		if (rc_all < 0) {
			printf("{\"ok\":false,\"error\":\"SET_CO_ALL_FAILED\",\"errno\":%d,\"smuStatus\":%u}\n",
			       saved_errno, req.smu_status);
			return 2;
		}
		printf("{\"ok\":true,\"mode\":\"all\",\"offset\":%d,\"readback\":%d,\"softClampKhz\":%ld,\"smuStatus\":%u}\n",
		       all_val, req.readback, soft_clamp_khz, req.smu_status);
		return 0;
	}

	if (map_str) {
		struct {
			int core;
			int offset;
			int readback;
			uint32_t status;
		} applied[UV_MAX_CORES];
		uint32_t applied_cnt = 0;
		char *dup = strdup(map_str);
		char *saveptr = NULL, *tok;
		bool map_ok = true;
		int fail_core = -1;
		uint32_t fail_status = 0;

		if (!dup) return 2;
		for (tok = strtok_r(dup, ",", &saveptr); tok; tok = strtok_r(NULL, ",", &saveptr)) {
			int c_idx = -1, c_off = 0, rb = 0;
			uint32_t st = 0;

			if (sscanf(tok, "%d:%d", &c_idx, &c_off) != 2 || c_idx < 0 || (uint32_t)c_idx >= topo.count) {
				map_ok = false;
				fail_core = c_idx;
				break;
			}
			if (apply_single_core_co(fd, &topo, (uint32_t)c_idx, c_off, verify,
						 soft_clamp_khz, unlock_cppc, &rb, &st) < 0) {
				map_ok = false;
				fail_core = c_idx;
				fail_status = st;
				break;
			}
			if (applied_cnt < UV_MAX_CORES) {
				applied[applied_cnt].core = c_idx;
				applied[applied_cnt].offset = c_off;
				applied[applied_cnt].readback = rb;
				applied[applied_cnt].status = st;
				applied_cnt++;
			}
		}
		free(dup);

		if (applied_cnt == 0 && map_ok) {
			printf("{\"ok\":false,\"mode\":\"map\",\"error\":\"EMPTY_MAP\"}\n");
			return 2;
		}
		printf("{\"ok\":%s,\"mode\":\"map\",\"softClampKhz\":%ld,\"applied\":[",
		       map_ok ? "true" : "false", soft_clamp_khz);
		for (uint32_t a = 0; a < applied_cnt; a++) {
			printf("%s{\"core\":%d,\"offset\":%d,\"readback\":%d,\"smuStatus\":%u}",
			       a ? "," : "", applied[a].core, applied[a].offset,
			       applied[a].readback, applied[a].status);
		}
		if (!map_ok)
			printf("],\"error\":\"CORE_%d_FAILED\",\"smuStatus\":%u}\n", fail_core, fail_status);
		else
			printf("]}\n");
		return map_ok ? 0 : 2;
	}

	if (has_core && has_offset) {
		int rb = 0;
		uint32_t st = 0;

		if (core < 0 || (uint32_t)core >= topo.count) {
			printf("{\"ok\":false,\"error\":\"INVALID_CORE\",\"core\":%d}\n", core);
			return 2;
		}
		if (apply_single_core_co(fd, &topo, (uint32_t)core, offset, verify,
					 soft_clamp_khz, unlock_cppc, &rb, &st) < 0) {
			printf("{\"ok\":false,\"error\":\"SET_CO_FAILED\",\"core\":%d,\"offset\":%d,\"readback\":%d,\"smuStatus\":%u}\n",
			       core, offset, rb, st);
			return 2;
		}
		printf("{\"ok\":true,\"mode\":\"single\",\"core\":%d,\"offset\":%d,\"readback\":%d,\"softClampKhz\":%ld,\"smuStatus\":%u}\n",
		       core, offset, rb, soft_clamp_khz, st);
		return 0;
	}

	printf("{\"ok\":false,\"error\":\"BAD_ARGS\",\"message\":\"Specify --core/--offset, --map, or --all\"}\n");
	return 2;
}

static int cmd_isolate_co(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	int core = -1, offset = 0, rb = 0;
	long soft_clamp_khz = 3800000;
	uint32_t st = 0;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--core") && i + 1 < argc) core = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--offset") && i + 1 < argc) offset = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--no-soft-clamp")) soft_clamp_khz = 0;
		else if (!strcmp(argv[i], "--soft-clamp-khz") && i + 1 < argc) soft_clamp_khz = atol(argv[++i]);
	}

	if (ioctl(fd, UV_IOC_RESET_CO, &st) < 0) {
		printf("{\"ok\":false,\"error\":\"RESET_CO_FAILED\",\"errno\":%d}\n", errno);
		return 2;
	}
	memset(&topo, 0, sizeof(topo));
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) < 0 || core < 0 || (uint32_t)core >= topo.count) {
		printf("{\"ok\":false,\"error\":\"INVALID_CORE\",\"core\":%d}\n", core);
		return 2;
	}
	bool unlock_cppc = should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL);
	if (apply_single_core_co(fd, &topo, (uint32_t)core, offset, true, soft_clamp_khz, unlock_cppc, &rb, &st) < 0) {
		printf("{\"ok\":false,\"error\":\"ISOLATE_CO_FAILED\",\"core\":%d,\"offset\":%d,\"smuStatus\":%u}\n",
		       core, offset, st);
		return 2;
	}
	printf("{\"ok\":true,\"isolatedCore\":%d,\"offset\":%d,\"readback\":%d,\"softClampKhz\":%ld}\n",
	       core, offset, rb, soft_clamp_khz);
	return 0;
}

static int cmd_reset_co(int fd)
{
	uint32_t st = 0;

	if (ioctl(fd, UV_IOC_RESET_CO, &st) < 0) {
		printf("{\"ok\":false,\"error\":\"RESET_CO_FAILED\",\"errno\":%d,\"smuStatus\":%u}\n", errno, st);
		return 2;
	}
	printf("{\"ok\":true,\"resetAllCo\":0,\"smuStatus\":%u}\n", st);
	return 0;
}

static int parse_cs_tier_idx(const char *name)
{
	if (!strcasecmp(name, "min") || !strcmp(name, "0")) return 0;
	if (!strcasecmp(name, "low") || !strcmp(name, "1")) return 1;
	if (!strcasecmp(name, "med") || !strcmp(name, "2")) return 2;
	if (!strcasecmp(name, "high") || !strcmp(name, "3")) return 3;
	if (!strcasecmp(name, "max") || !strcmp(name, "4")) return 4;
	return -1;
}

static int cmd_get_cs(int fd)
{
	struct uv_cs_req cs;
	static const char *const names[UV_CS_TIERS] = { "Min", "Low", "Med", "High", "Max" };
	uint32_t i;

	memset(&cs, 0, sizeof(cs));
	if (ioctl(fd, UV_IOC_GET_CS, &cs) < 0) {
		if (errno == EOPNOTSUPP) {
			printf("{\"ok\":true,\"supported\":false,\"hasNonZero\":false,\"tiers\":[]}\n");
			return 0;
		}
		printf("{\"ok\":false,\"error\":\"GET_CS_FAILED\",\"errno\":%d}\n", errno);
		return 2;
	}
	bool nz = false;
	for (i = 0; i < UV_CS_TIERS; i++)
		if (cs.tiers[i].low || cs.tiers[i].med || cs.tiers[i].high) nz = true;
	printf("{\"ok\":true,\"supported\":true,\"hasNonZero\":%s,\"tiers\":[", nz ? "true" : "false");
	for (i = 0; i < UV_CS_TIERS; i++)
		printf("%s{\"tier\":\"%s\",\"low\":%d,\"med\":%d,\"high\":%d}",
		       i ? "," : "", names[i], (int)cs.tiers[i].low, (int)cs.tiers[i].med, (int)cs.tiers[i].high);
	printf("]}\n");
	return 0;
}

static int cmd_set_cs(int fd, int argc, char **argv, bool reset_all)
{
	struct uv_cs_req cs;
	const char *spec = NULL;
	static const char *const names[UV_CS_TIERS] = { "Min", "Low", "Med", "High", "Max" };
	int i;

	memset(&cs, 0, sizeof(cs));
	cs.flags = UV_CS_FLAG_VERIFY | (reset_all ? UV_CS_FLAG_RESET_ALL : 0U);

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--spec") && i + 1 < argc)
			spec = argv[++i];
	}

	if (!reset_all) {
		if (!spec) {
			printf("{\"ok\":false,\"error\":\"BAD_ARGS\",\"message\":\"Pass --spec high:0,-6,-6;max:0,-3,-3\"}\n");
			return 2;
		}
		char *dup = strdup(spec);
		char *sp = NULL, *seg;

		for (seg = strtok_r(dup, ";", &sp); seg; seg = strtok_r(NULL, ";", &sp)) {
			char tname[16];
			int lo = 0, md = 0, hi = 0;
			int idx;

			if (sscanf(seg, "%15[^:]:%d,%d,%d", tname, &lo, &md, &hi) != 4)
				continue;
			idx = parse_cs_tier_idx(tname);
			if (idx < 0 || idx >= (int)UV_CS_TIERS)
				continue;
			cs.tier_mask |= (1U << idx);
			cs.tiers[idx].low = (int8_t)lo;
			cs.tiers[idx].med = (int8_t)md;
			cs.tiers[idx].high = (int8_t)hi;
		}
		free(dup);
		if (cs.tier_mask == 0) {
			printf("{\"ok\":false,\"error\":\"INVALID_CS_SPEC\",\"message\":\"No valid tiers parsed from --spec\"}\n");
			return 2;
		}
	}

	if (ioctl(fd, UV_IOC_SET_CS, &cs) < 0) {
		if (errno == EOPNOTSUPP) {
			printf("{\"ok\":%s,\"supported\":false,\"error\":\"CURVE_SHAPER_UNSUPPORTED\"}\n",
			       reset_all ? "true" : "false");
			return reset_all ? 0 : 22;
		}
		printf("{\"ok\":false,\"error\":\"SET_CS_FAILED\",\"errno\":%d,\"smuStatus\":%u}\n",
		       errno, cs.smu_status);
		return 2;
	}

	printf("{\"ok\":true,\"supported\":true,\"smuStatus\":%u,\"readback\":[", cs.smu_status);
	for (uint32_t t = 0; t < UV_CS_TIERS; t++)
		printf("%s{\"tier\":\"%s\",\"low\":%d,\"med\":%d,\"high\":%d}",
		       t ? "," : "", names[t], (int)cs.readback[t].low,
		       (int)cs.readback[t].med, (int)cs.readback[t].high);
	printf("]}\n");
	return 0;
}

static int cmd_set_pbo(int fd, int argc, char **argv)
{
	struct uv_pbo_req pbo;
	int i;

	memset(&pbo, 0, sizeof(pbo));
	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--ppt") && i + 1 < argc) { pbo.ppt_w = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_PPT; }
		else if (!strcmp(argv[i], "--slow") && i + 1 < argc) { pbo.slow_w = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_SLOW; }
		else if (!strcmp(argv[i], "--tdc") && i + 1 < argc) { pbo.tdc_a = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_TDC; }
		else if (!strcmp(argv[i], "--edc") && i + 1 < argc) { pbo.edc_a = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_EDC; }
		else if (!strcmp(argv[i], "--tctl") && i + 1 < argc) { pbo.tctl_c = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_TCTL; }
		else if (!strcmp(argv[i], "--fmax") && i + 1 < argc) { pbo.fmax_mhz = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_FMAX; }
		else if (!strcmp(argv[i], "--scalar") && i + 1 < argc) { pbo.scalar = (uint32_t)atoi(argv[++i]); pbo.flags |= UV_PBO_SET_SCALAR; }
	}
	if (ioctl(fd, UV_IOC_SET_PBO, &pbo) < 0) {
		printf("{\"ok\":false,\"error\":\"SET_PBO_FAILED\",\"errno\":%d,\"smuStatus\":%u}\n",
		       errno, pbo.smu_status);
		return 2;
	}
	printf("{\"ok\":true,\"flags\":%u,\"smuStatus\":%u}\n", pbo.flags, pbo.smu_status);
	return 0;
}

static uint64_t deterministic_work_block(uint64_t seed, uint32_t iters, double *fp_sink);

static int cmd_stretch(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	struct uv_stretch_req req;
	int core = 0;
	uint32_t win_us = 250;
	bool with_load = true;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--core") && i + 1 < argc) core = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--window-us") && i + 1 < argc) win_us = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--no-load")) with_load = false;
	}

	memset(&topo, 0, sizeof(topo));
	memset(&req, 0, sizeof(req));
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) == 0 && core >= 0 && (uint32_t)core < topo.count)
		req.cpu = topo.cores[core].os_cpu_primary;
	else
		req.cpu = (uint32_t)(core > 0 ? core : 0);

	req.window_us = win_us;
	req.flags = UV_STRETCH_FLAG_IRQ_DISABLED | (with_load ? UV_STRETCH_FLAG_WITH_LOAD : 0U);

	/* Ensure PBO +200 MHz CPPC Max_Perf=0xFF is active on this unclamped core before warming/sampling */
	bool unlock_cppc = (with_load && should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL));
	if (unlock_cppc) {
		if (core >= 0 && (uint32_t)core < topo.count)
			unlock_cppc_boost_for_core(fd, &topo.cores[core]);
		else
			(void)unlock_cppc_boost_for_cpu(fd, req.cpu, NULL, NULL);
	}

	/* Temporarily shift housekeeping CPU 0 (+ sibling) EPP to power when sampling core != 0
	 * so idle CCD0 drops into C6 and never clamps CCD1 to the 2-CCD 5,700 MHz ceiling! */
	uint32_t saved_hk_cpus[2];
	char saved_hk_epp[2][64];
	int saved_hk_cnt = 0;
	if (with_load && req.cpu != 0U) {
		uint32_t hk_list[2] = { 0U, 0xFFFFFFFFU };
		int hk_n = 1;

		if (topo.count > 0 && topo.cores[0].os_cpu_primary == 0U &&
		    topo.cores[0].os_cpu_sibling != 0xFFFFFFFFU &&
		    topo.cores[0].os_cpu_sibling != req.cpu)
			hk_list[hk_n++] = topo.cores[0].os_cpu_sibling;

		for (int h = 0; h < hk_n; h++) {
			char epath[160], cur_epp[64];

			snprintf(epath, sizeof(epath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/energy_performance_preference",
				 hk_list[h]);
			if (read_sysfs_str(epath, cur_epp, sizeof(cur_epp)) &&
			    strcmp(cur_epp, "power") != 0 && strcmp(cur_epp, "balance_power") != 0) {
				if (write_sysfs_str(epath, "power") || write_sysfs_str(epath, "balance_power")) {
					saved_hk_cpus[saved_hk_cnt] = hk_list[h];
					snprintf(saved_hk_epp[saved_hk_cnt], sizeof(saved_hk_epp[saved_hk_cnt]),
						 "%s", cur_epp);
					saved_hk_cnt++;
				}
			}
		}
	}

	/*
	 * Warm the target core in userspace (IRQs enabled) for ~6 ms so amd-pstate-epp,
	 * AMD SMU, and the physical DPLL settle at steady-state peak PBO boost before the
	 * 250 us IRQ-disabled Ring-0 sample (avoids ~4.4 GHz C6 wakeup ramp false-stretches).
	 */
	if (with_load) {
		double warm_sink = 0.0;
		uint64_t t_warm = now_mono_ns();

		pin_thread_to_cpu(req.cpu);
		while ((now_mono_ns() - t_warm) < 6000000ULL)
			(void)deterministic_work_block(0x55AA7733ULL, 1024, &warm_sink);
	}

	int ioctl_rc = ioctl(fd, UV_IOC_SAMPLE_STRETCH, &req);
	int ioctl_err = errno;

	/* If a transient mid-FID step / SMI caused stretch_ppm < 996500, spin 4 ms more and re-sample once */
	if (ioctl_rc == 0 && with_load && req.status == 0 && req.stretch_ppm < 996500U) {
		struct uv_stretch_req retry_req;
		double warm_sink = 0.0;
		uint64_t t_warm = now_mono_ns();

		while ((now_mono_ns() - t_warm) < 4000000ULL)
			(void)deterministic_work_block(0x55AA7733ULL, 1024, &warm_sink);
		memset(&retry_req, 0, sizeof(retry_req));
		retry_req.cpu = req.cpu;
		retry_req.window_us = req.window_us;
		retry_req.flags = req.flags;
		if (ioctl(fd, UV_IOC_SAMPLE_STRETCH, &retry_req) == 0 &&
		    retry_req.status == 0 &&
		    retry_req.stretch_ppm > req.stretch_ppm)
			req = retry_req;
	}

	for (int h = 0; h < saved_hk_cnt; h++) {
		char epath[160];

		snprintf(epath, sizeof(epath),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/energy_performance_preference",
			 saved_hk_cpus[h]);
		write_sysfs_str(epath, saved_hk_epp[h]);
		if (unlock_cppc)
			(void)unlock_cppc_boost_for_cpu(fd, saved_hk_cpus[h], NULL, NULL);
	}

	if (ioctl_rc < 0) {
		printf("{\"ok\":false,\"error\":\"STRETCH_IOCTL_FAILED\",\"errno\":%d}\n", ioctl_err);
		return 2;
	}

	double stretch_ratio = req.stretch_ppm / 1000000.0;
	double stretch_pct = (1.0 - stretch_ratio) * 100.0;
	double ipc_milli = (req.aperf_delta > 0 && req.irperf_delta > 0)
		? ((double)req.irperf_delta * 1000.0 / (double)req.aperf_delta)
		: 0.0;

	printf("{\"ok\":true,\"core\":%d,\"cpu\":%u,\"windowUs\":%u,\"irqDisabled\":true,"
	       "\"baseMhz\":%.2f,\"reportedMhz\":%.2f,\"effectiveMhz\":%.2f,"
	       "\"aperfDelta\":%" PRIu64 ",\"mperfDelta\":%" PRIu64 ",\"tscDelta\":%" PRIu64 ",\"irperfDelta\":%" PRIu64 ","
	       "\"aperfMperfRatio\":%.6f,\"stretchRatio\":%.6f,\"stretchPpm\":%u,\"stretchLossPct\":%.4f,\"ipcMilli\":%.2f}\n",
	       core, req.cpu, req.window_us,
	       req.base_khz / 1000.0, req.reported_khz / 1000.0, req.effective_khz / 1000.0,
	       (uint64_t)req.aperf_delta, (uint64_t)req.mperf_delta,
	       (uint64_t)req.tsc_delta, (uint64_t)req.irperf_delta,
	       req.aperf_mperf_ppm / 1000000.0, stretch_ratio, req.stretch_ppm, stretch_pct, ipc_milli);
	return 0;
}

static int cmd_mwaitx_sweep(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	struct uv_mwaitx_req req;
	int core = 0, i;

	memset(&req, 0, sizeof(req));
	req.min_us = 20;
	req.max_us = 200;
	req.step_us = 10;
	req.iterations = 8;
	req.load_iters = 160;
	req.cstate_hint = 0x00;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--core") && i + 1 < argc) core = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--min-us") && i + 1 < argc) req.min_us = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--max-us") && i + 1 < argc) req.max_us = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--step-us") && i + 1 < argc) req.step_us = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--iterations") && i + 1 < argc) req.iterations = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--load-iters") && i + 1 < argc) req.load_iters = (uint32_t)atoi(argv[++i]);
		else if (!strcmp(argv[i], "--hint") && i + 1 < argc) req.cstate_hint = (uint32_t)strtoul(argv[++i], NULL, 0);
	}

	memset(&topo, 0, sizeof(topo));
	if (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) == 0 && core >= 0 && (uint32_t)core < topo.count)
		req.cpu = topo.cores[core].os_cpu_primary;
	else
		req.cpu = (uint32_t)(core > 0 ? core : 0);

	if (should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL)) {
		if (core >= 0 && (uint32_t)core < topo.count)
			unlock_cppc_boost_for_core(fd, &topo.cores[core]);
		else
			(void)unlock_cppc_boost_for_cpu(fd, req.cpu, NULL, NULL);
	}

	if (ioctl(fd, UV_IOC_MWAITX_SWEEP, &req) < 0) {
		printf("{\"ok\":false,\"error\":\"MWAITX_IOCTL_FAILED\",\"errno\":%d}\n", errno);
		return 2;
	}

	bool passed = (req.checksum_ok == 1U && req.smca_errors_during == 0U);
	printf("{\"ok\":%s,\"passed\":%s,\"core\":%d,\"cpu\":%u,\"minUs\":%u,\"maxUs\":%u,\"stepUs\":%u,"
	       "\"burstsCompleted\":%" PRIu64 ",\"usedMwaitx\":%s,\"checksumOk\":%s,"
	       "\"smcaErrors\":%u,\"elapsedMs\":%.2f}\n",
	       passed ? "true" : "false", passed ? "true" : "false",
	       core, req.cpu, req.min_us, req.max_us, req.step_us,
	       (uint64_t)req.bursts_completed, req.used_mwaitx ? "true" : "false",
	       req.checksum_ok ? "true" : "false", req.smca_errors_during,
	       req.elapsed_ns / 1e6);
	return passed ? 0 : 4;
}

static int cmd_smca(int fd, int argc, char **argv)
{
	struct uv_smca_req req;
	uint32_t i;
	int a;

	memset(&req, 0, sizeof(req));
	for (a = 0; a < argc; a++) {
		if (!strcmp(argv[a], "--clear")) req.clear_after_read = 1;
		else if (!strcmp(argv[a], "--buffered-only")) req.flags |= UV_SMCA_FLAG_BUFFERED_ONLY;
		else if (!strcmp(argv[a], "--inject-bank") && a + 1 < argc)
			req.inject_test_bank = (uint32_t)atoi(argv[++a]);
	}

	if (ioctl(fd, UV_IOC_POLL_SMCA, &req) < 0) {
		printf("{\"ok\":false,\"error\":\"SMCA_IOCTL_FAILED\",\"errno\":%d}\n", errno);
		return 2;
	}

	printf("{\"ok\":true,\"banksScanned\":%u,\"eventCount\":%u,\"uncorrectedCount\":%u,"
	       "\"correctedCount\":%u,\"deferredCount\":%u,\"events\":[",
	       req.total_banks_scanned, req.event_count, req.uncorrected_count,
	       req.corrected_count, req.deferred_count);
	for (i = 0; i < req.event_count; i++) {
		const struct uv_smca_event *ev = &req.events[i];

		printf("%s{\"cpu\":%u,\"bank\":%u,\"bankName\":", i ? "," : "", ev->cpu, ev->bank);
		json_print_escaped(ev->bank_name);
		printf(",\"hwid\":\"0x%03X\",\"mcatype\":\"0x%04X\",\"status\":\"0x%016" PRIX64 "\","
		       "\"addr\":\"0x%016" PRIX64 "\",\"ipid\":\"0x%016" PRIX64 "\",\"synd\":\"0x%016" PRIX64 "\","
		       "\"errorCode\":\"0x%04X\",\"errorCodeExt\":%u,"
		       "\"uncorrected\":%s,\"deferred\":%s,\"cecc\":%s,\"uecc\":%s}",
		       ev->hwid, ev->mcatype, (uint64_t)ev->status,
		       (uint64_t)ev->addr, (uint64_t)ev->ipid, (uint64_t)ev->synd,
		       ev->error_code, ev->error_code_ext,
		       (ev->flags & UV_SMCA_FLAG_UC) ? "true" : "false",
		       (ev->flags & UV_SMCA_FLAG_DEFERRED) ? "true" : "false",
		       (ev->flags & UV_SMCA_FLAG_CECC) ? "true" : "false",
		       (ev->flags & UV_SMCA_FLAG_UECC) ? "true" : "false");
	}
	printf("]}\n");
	return 0;
}

static int cmd_telemetry(int fd)
{
	struct uv_thermal_sample thm;
	struct uv_smca_req smca;

	memset(&thm, 0, sizeof(thm));
	memset(&smca, 0, sizeof(smca));

	if (ioctl(fd, UV_IOC_READ_THERMAL, &thm) < 0) {
		printf("{\"ok\":false,\"error\":\"THERMAL_FAILED\",\"errno\":%d}\n", errno);
		return 2;
	}
	/* Read only buffered MCE decode-chain events (zero cross-CPU IPIs on idle C6 cores!) */
	smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;
	ioctl(fd, UV_IOC_POLL_SMCA, &smca);

	int32_t eff_tctl_mc = resolve_tctl_mc_with_hwmon_fallback(thm.tctl_mc);

	printf("{\"ok\":true,\"tctlC\":%.2f,\"ccd0C\":", eff_tctl_mc / 1000.0);
	if (thm.ccd0_valid) printf("%.2f", thm.ccd0_mc / 1000.0); else printf("null");
	printf(",\"ccd1C\":");
	if (thm.ccd1_valid) printf("%.2f", thm.ccd1_mc / 1000.0); else printf("null");
	printf(",\"prochot\":%s,\"hwVidRaw\":%u,\"smcaEvents\":%u,\"smcaUncorrected\":%u}\n",
	       thm.prochot ? "true" : "false", thm.hw_vid_raw,
	       smca.event_count, smca.uncorrected_count);
	return 0;
}

static int cmd_platform_tune(int argc, char **argv)
{
	const char *vcache_req = NULL;
	char vcache_path[256] = "", vcache_before[64] = "", vcache_after[64] = "";
	char gov_after[64] = "", epp_after[64] = "";
	long ncpu = sysconf(_SC_NPROCESSORS_CONF);
	long online_cpus = sysconf(_SC_NPROCESSORS_ONLN);
	int tuned_cpus = 0;
	bool any_epp = false;
	long i;
	int a;

	if (ncpu <= 0) ncpu = online_cpus;

	for (a = 0; a < argc; a++) {
		if (!strcmp(argv[a], "--vcache-mode") && a + 1 < argc)
			vcache_req = argv[++a];
	}

	/* Ensure global CPU frequency boost is enabled before configuring per-CPU ceilings */
	write_sysfs_str("/sys/devices/system/cpu/cpufreq/boost", "1");

	for (i = 0; i < ncpu; i++) {
		char path[160], maxbuf[32];
		long pstate_max, info_max, target_max;
		bool is_epp = is_amd_pstate_epp_cpu(i);

		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%ld/cpufreq/boost", i);
		write_sysfs_str(path, "1");

		if (is_epp) {
			/*
			 * On Linux amd-pstate-epp, scaling_governor=performance pins
			 * MSR_AMD_CPPC_REQ.Min_Perf = highest_perf across ALL 32 CPUs,
			 * preventing idle CCD0/CCD1 cores from entering C6 and capping
			 * Dual-CCD X3D single-core boost at the 2-CCD ceiling (~5,700 MHz).
			 * Setting scaling_governor=powersave FIRST and EPP=performance SECOND
			 * unlocks instant autonomous 1T FMax boost while letting idle cores sleep!
			 */
			any_epp = true;
			snprintf(path, sizeof(path),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/scaling_governor", i);
			if (write_sysfs_str(path, "powersave"))
				tuned_cpus++;

			snprintf(path, sizeof(path),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/energy_performance_preference", i);
			write_sysfs_str(path, "performance");
		} else {
			snprintf(path, sizeof(path),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/scaling_governor", i);
			if (write_sysfs_str(path, "performance"))
				tuned_cpus++;
		}

		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%ld/cpufreq/amd_pstate_max_freq", i);
		pstate_max = read_sysfs_long(path, 0);
		snprintf(path, sizeof(path),
			 "/sys/devices/system/cpu/cpu%ld/cpufreq/cpuinfo_max_freq", i);
		info_max = read_sysfs_long(path, 0);
		target_max = pstate_max > info_max ? pstate_max : info_max;
		if (target_max > 0) {
			snprintf(path, sizeof(path),
				 "/sys/devices/system/cpu/cpu%ld/cpufreq/scaling_max_freq", i);
			snprintf(maxbuf, sizeof(maxbuf), "%ld", target_max);
			if (!write_sysfs_str(path, maxbuf) && info_max > 0 && info_max != target_max) {
				snprintf(maxbuf, sizeof(maxbuf), "%ld", info_max);
				write_sysfs_str(path, maxbuf);
			}
		}
	}

	read_sysfs_str("/sys/devices/system/cpu/cpu0/cpufreq/scaling_governor", gov_after, sizeof(gov_after));
	read_sysfs_str("/sys/devices/system/cpu/cpu0/cpufreq/energy_performance_preference", epp_after, sizeof(epp_after));

	if (find_vcache_sysfs(vcache_path, sizeof(vcache_path))) {
		read_sysfs_str(vcache_path, vcache_before, sizeof(vcache_before));
		if (vcache_req && (!strcmp(vcache_req, "frequency") || !strcmp(vcache_req, "cache")))
			write_sysfs_str(vcache_path, vcache_req);
		read_sysfs_str(vcache_path, vcache_after, sizeof(vcache_after));
	}

	/* Unlock true +200 MHz PBO single-core boost on Linux amd-pstate-epp when fmaxMhz > amdPstateMaxMhz
	 * and relax any leftover Min_Perf to lowest_nonlinear_perf so idle cores/CCDs drop to C6 cleanly! */
	bool cppc_unlocked = false;
	uint32_t cppc_unlocked_cpus = 0;
	uint32_t cppc_max_perf = 0;
	uint32_t cppc_min_perf = 0;
	uint32_t fmax_mhz = 0;
	long pstate_max_khz = 0;
	int smu_fd = open(UV_SMU_DEVICE_PATH, O_RDWR);
	if (smu_fd >= 0) {
		struct uv_topology_req topo;
		struct uv_cppc_boost_req q;

		memset(&topo, 0, sizeof(topo));
		(void)ioctl(smu_fd, UV_IOC_GET_TOPOLOGY, &topo);
		if (should_unlock_cppc_boost(smu_fd, &topo, &pstate_max_khz, &fmax_mhz, NULL)) {
			bool cppc_en = false;

			cppc_unlocked_cpus = unlock_cppc_boost_all_unclamped(smu_fd, &cppc_max_perf, &cppc_en);
			cppc_unlocked = (cppc_en && cppc_unlocked_cpus > 0U && cppc_max_perf == 0xFFU);
		} else if (any_epp) {
			(void)relax_cppc_min_perf_all(smu_fd, &cppc_min_perf);
		}
		memset(&q, 0, sizeof(q));
		q.cpu = 0;
		q.max_perf = 0;
		if (ioctl(smu_fd, UV_IOC_SET_CPPC_BOOST, &q) == 0 && q.cppc_enabled) {
			if (cppc_max_perf == 0U) cppc_max_perf = q.readback_max_perf;
			cppc_min_perf = q.readback_min_perf;
		}
		close(smu_fd);
	}

	printf("{\"ok\":true,\"onlineCpus\":%ld,\"tunedCpus\":%d,\"governor\":", online_cpus, tuned_cpus);
	json_print_escaped(gov_after);
	printf(",\"epp\":");
	json_print_escaped(epp_after);
	printf(",\"vcacheFound\":%s,\"vcacheBefore\":", vcache_path[0] ? "true" : "false");
	json_print_escaped(vcache_before);
	printf(",\"vcacheAfter\":");
	json_print_escaped(vcache_after);
	printf(",\"fmaxMhz\":%u,\"amdPstateMaxMhz\":%.1f,"
	       "\"cppcBoostUnlocked\":%s,\"cppcBoostCpus\":%u,\"cppcMaxPerf\":%u,\"cppcMinPerf\":%u}\n",
	       fmax_mhz, pstate_max_khz / 1000.0,
	       cppc_unlocked ? "true" : "false", cppc_unlocked_cpus, cppc_max_perf, cppc_min_perf);
	return 0;
}

static int cmd_boost_unlock(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	int target_cpu = -1;
	bool query_only = false;
	bool force = false;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--cpu") && i + 1 < argc) target_cpu = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--query")) query_only = true;
		else if (!strcmp(argv[i], "--force")) force = true;
	}

	memset(&topo, 0, sizeof(topo));
	(void)ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo);

	long pstate_max_khz = 0;
	uint32_t fmax_mhz = 0;
	bool sim_mode = false;
	bool needed = should_unlock_cppc_boost(fd, &topo, &pstate_max_khz, &fmax_mhz, &sim_mode);

	if (query_only) {
		struct uv_cppc_boost_req q;

		memset(&q, 0, sizeof(q));
		if (target_cpu >= 0)
			q.cpu = (uint32_t)target_cpu;
		else
			q.flags = UV_CPPC_FLAG_ALL_CPUS;
		q.max_perf = 0;
		if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &q) < 0) {
			printf("{\"ok\":false,\"error\":\"CPPC_QUERY_FAILED\",\"errno\":%d}\n", errno);
			return 2;
		}
		printf("{\"ok\":true,\"mode\":\"query\",\"simMode\":%s,\"needed\":%s,"
		       "\"fmaxMhz\":%u,\"amdPstateMaxMhz\":%.1f,"
		       "\"cppcEnabled\":%s,\"maxPerf\":%u,\"minPerf\":%u,\"boostUnlocked\":%s}\n",
		       sim_mode ? "true" : "false", needed ? "true" : "false",
		       fmax_mhz, pstate_max_khz / 1000.0,
		       q.cppc_enabled ? "true" : "false", q.readback_max_perf, q.readback_min_perf,
		       (q.cppc_enabled && q.readback_max_perf == 0xFFU) ? "true" : "false");
		return 0;
	}

	if (!needed && !force && !sim_mode) {
		printf("{\"ok\":true,\"unlocked\":false,\"reason\":\"NOT_NEEDED_AT_STOCK_FMAX\","
		       "\"fmaxMhz\":%u,\"amdPstateMaxMhz\":%.1f,\"updatedCpus\":0,\"maxPerf\":0,\"minPerf\":0}\n",
		       fmax_mhz, pstate_max_khz / 1000.0);
		return 0;
	}

	uint32_t updated = 0, rb = 0, min_rb = 0;
	bool en = false;
	if (target_cpu >= 0) {
		if (is_cpu_soft_clamped((uint32_t)target_cpu)) {
			printf("{\"ok\":true,\"unlocked\":false,\"reason\":\"CPU_SOFT_CLAMPED\","
			       "\"cpu\":%d,\"updatedCpus\":0,\"maxPerf\":0,\"minPerf\":0}\n", target_cpu);
			return 0;
		}
		struct uv_cppc_boost_req creq;

		memset(&creq, 0, sizeof(creq));
		creq.cpu = (uint32_t)target_cpu;
		creq.max_perf = 0xFFU;
		creq.flags = UV_CPPC_FLAG_RELAX_MIN_PERF;
		if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &creq) < 0) {
			printf("{\"ok\":false,\"error\":\"CPPC_UNLOCK_FAILED\",\"cpu\":%d,\"errno\":%d}\n",
			       target_cpu, errno);
			return 2;
		}
		rb = creq.readback_max_perf;
		min_rb = creq.readback_min_perf;
		en = (creq.cppc_enabled != 0U);
		if (en && rb == 0xFFU)
			updated = 1U;
	} else if (sim_mode) {
		struct uv_cppc_boost_req req;

		memset(&req, 0, sizeof(req));
		req.flags = UV_CPPC_FLAG_ALL_CPUS | UV_CPPC_FLAG_RELAX_MIN_PERF;
		req.max_perf = 0xFFU;
		if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &req) == 0) {
			updated = req.updated_count;
			rb = req.readback_max_perf;
			min_rb = req.readback_min_perf;
			en = (req.cppc_enabled != 0U);
		}
	} else {
		struct uv_cppc_boost_req qmin;

		updated = unlock_cppc_boost_all_unclamped(fd, &rb, &en);
		memset(&qmin, 0, sizeof(qmin));
		qmin.cpu = 0;
		qmin.max_perf = 0;
		if (ioctl(fd, UV_IOC_SET_CPPC_BOOST, &qmin) == 0 && qmin.cppc_enabled)
			min_rb = qmin.readback_min_perf;
	}

	bool unlocked = (en && updated > 0U && rb == 0xFFU);
	printf("{\"ok\":true,\"unlocked\":%s,\"simMode\":%s,\"fmaxMhz\":%u,\"amdPstateMaxMhz\":%.1f,"
	       "\"cppcEnabled\":%s,\"updatedCpus\":%u,\"maxPerf\":%u,\"minPerf\":%u}\n",
	       unlocked ? "true" : "false", sim_mode ? "true" : "false",
	       fmax_mhz, pstate_max_khz / 1000.0,
	       en ? "true" : "false", updated, rb, min_rb);
	return 0;
}

/* --------------------------------------------------------------------------
 * Native Deterministic Checksummed Micro-Benchmark & Pulse / Cliff Engine
 * -------------------------------------------------------------------------- */

static uint64_t deterministic_work_block(uint64_t seed, uint32_t iters, double *fp_sink)
{
	double f0 = 1.0000001192092896 + (double)(seed & 0xFFU) * 1e-6;
	double f1 = 0.9999998807907104;
	double f2 = 1.4142135623730951;
	double f3 = 0.7071067811865476;
	uint64_t x = seed ^ 0x9E3779B97F4A7C15ULL;
	uint64_t y = seed * 0xBF58476D1CE4E5B9ULL + 1ULL;
	uint32_t i;

	for (i = 0; i < iters; i++) {
		f0 = fma(f0, f1, f2 * 1e-7);
		f1 = fma(f1, f3, 0.2928932188134525);
		f2 = fma(f2, 0.9999999, f0 * 1e-8);
		f3 = fma(f3, 1.0000001, -f1 * 1e-8);
		x = (x ^ (x >> 30)) * 0xBF58476D1CE4E5B9ULL;
		y = (y ^ (y >> 27)) * 0x94D049BB133111EBULL + (uint64_t)i;
		x ^= y;
	}
	uint64_t fbits = 0;
	double comb = f0 + f1 + f2 + f3;
	memcpy(&fbits, &comb, sizeof(fbits));
	if (fp_sink) *fp_sink = comb;
	return x ^ (y >> 11) ^ fbits;
}

static uint64_t scalar_alu_warmup_burst(uint64_t seed, uint32_t iters)
{
	uint64_t a = seed ^ 0x9E3779B97F4A7C15ULL;
	uint64_t b = seed * 0xBF58476D1CE4E5B9ULL + 1ULL;
	uint32_t i;

	for (i = 0; i < iters; i++) {
		a = (a ^ (b >> 13)) * 0x2545F4914F6CDD1DULL + (uint64_t)i;
		b = (b + a) ^ (a << 7);
	}
	return a ^ b;
}

struct bench_worker_arg {
	uint32_t os_cpu;
	uint64_t duration_ns;
	uint64_t ops;
	bool checksum_ok;
	bool measure_local;
	int smu_fd;
	double elapsed_sec;
	bool got_stretch;
	double eff_mhz;
	double rep_mhz;
	uint32_t stretch_ppm;
	bool got_peak;
	double peak_eff_mhz;
	double peak_rep_mhz;
	int32_t max_tctl_mc;
	int32_t max_ccd0_mc;
	int32_t max_ccd1_mc;
	bool ccd0_valid;
	bool ccd1_valid;
	uint32_t load_vid_raw;
};

static void *bench_worker_fn(void *arg)
{
	struct bench_worker_arg *w = arg;
	uint64_t t0, ops = 0;
	double sink = 0.0;
	uint64_t ref_hash;
	bool do_local = (w->measure_local && w->smu_fd >= 0);

	pin_thread_to_cpu(w->os_cpu);

	if (do_local) {
		/*
		 * Phase A: Cool light-scalar peak boost probe directly on w->os_cpu while
		 * housekeeping CPU 0 sleeps in pthread_join() -> enters C6 on the idle CCD!
		 */
		bool long_run = (w->duration_ns >= 1000000000ULL);
		uint64_t warm_alu_ns = long_run ? 10000000ULL : 3000000ULL;
		uint64_t gap_alu_ns = long_run ? 12000000ULL : 2000000ULL;
		int n_probes = long_run ? 3 : 1;
		volatile uint64_t alu_sink = 0;
		uint32_t best_peak_eff_khz = 0;
		uint32_t best_peak_rep_khz = 0;
		bool best_peak_clean = false;

		sleep_ms(long_run ? 45ULL : 3ULL);
		uint64_t tw = now_mono_ns();
		while ((now_mono_ns() - tw) < warm_alu_ns)
			alu_sink ^= scalar_alu_warmup_burst(0x55AA3311ULL ^ alu_sink, 2048);

		for (int p = 0; p < n_probes; p++) {
			struct uv_stretch_req pk;

			if (p > 0) {
				uint64_t tp = now_mono_ns();
				while ((now_mono_ns() - tp) < gap_alu_ns)
					alu_sink ^= scalar_alu_warmup_burst(0x11223344ULL ^ alu_sink, 1024);
			}
			memset(&pk, 0, sizeof(pk));
			pk.cpu = w->os_cpu;
			pk.window_us = 250;
			pk.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
			if (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &pk) == 0 && pk.status == 0) {
				if (n_probes == 1 && pk.stretch_ppm < 996500U) {
					struct uv_stretch_req pk2;
					uint64_t tp2 = now_mono_ns();

					while ((now_mono_ns() - tp2) < 3000000ULL)
						alu_sink ^= scalar_alu_warmup_burst(0x778899AAULL ^ alu_sink, 1024);
					memset(&pk2, 0, sizeof(pk2));
					pk2.cpu = w->os_cpu;
					pk2.window_us = 250;
					pk2.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
					if (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &pk2) == 0 &&
					    pk2.status == 0 &&
					    pk2.stretch_ppm > pk.stretch_ppm)
						pk = pk2;
				}
				bool is_clean = (pk.stretch_ppm >= 996500U);
				if ((!best_peak_clean && is_clean) ||
				    (is_clean == best_peak_clean && pk.effective_khz > best_peak_eff_khz)) {
					best_peak_clean = is_clean;
					best_peak_eff_khz = pk.effective_khz;
					best_peak_rep_khz = pk.reported_khz;
				}
			}
		}
		(void)alu_sink;
		if (best_peak_eff_khz > 0U) {
			w->got_peak = true;
			w->peak_eff_mhz = best_peak_eff_khz / 1000.0;
			w->peak_rep_mhz = best_peak_rep_khz / 1000.0;
		}
	}

	ref_hash = deterministic_work_block(0x1337C0DEULL, 2048, &sink);
	w->checksum_ok = true;
	t0 = now_mono_ns();

	struct uv_stretch_req snap0, snap1;
	bool snap0_ok = false, snap1_ok = false;
	uint64_t warm_ns = w->duration_ns / 4ULL;
	if (warm_ns > 250000000ULL) warm_ns = 250000000ULL;
	/* For <= 10s single-core local benches, skip 300ms mid-loop SMN thermal reads so PCI 00:00.0
	 * reads never perturb sustained 1T FMA clocks or touch idle CCD0 sensors; sample right at exit! */
	uint64_t next_thm_ns = (do_local && w->duration_ns <= 10000000000ULL)
		? (w->duration_ns + 1000000000ULL)
		: warm_ns;
	int32_t max_tctl_mc = 0;
	int32_t max_ccd0_mc = 0;
	int32_t max_ccd1_mc = 0;
	bool ccd0_valid = false;
	bool ccd1_valid = false;
	uint32_t load_vid_raw = 0;

	memset(&snap0, 0, sizeof(snap0));
	memset(&snap1, 0, sizeof(snap1));

	for (;;) {
		uint64_t el_ns = now_mono_ns() - t0;
		if (el_ns >= w->duration_ns)
			break;

		if (do_local && !snap0_ok && el_ns >= warm_ns) {
			snap0.cpu = w->os_cpu;
			snap0.flags = UV_STRETCH_FLAG_SNAPSHOT_ONLY;
			if (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &snap0) == 0 && snap0.status == 0)
				snap0_ok = true;
		}

		if (do_local && el_ns >= next_thm_ns) {
			struct uv_thermal_sample thm;

			memset(&thm, 0, sizeof(thm));
			if (ioctl(w->smu_fd, UV_IOC_READ_THERMAL, &thm) == 0) {
				if (thm.tctl_mc > 0 && thm.tctl_mc <= 135000 && thm.tctl_mc > max_tctl_mc)
					max_tctl_mc = thm.tctl_mc;
				if (thm.ccd0_valid && thm.ccd0_mc > -20000 && thm.ccd0_mc <= 135000 && (!ccd0_valid || thm.ccd0_mc > max_ccd0_mc)) {
					max_ccd0_mc = thm.ccd0_mc;
					ccd0_valid = true;
				}
				if (thm.ccd1_valid && thm.ccd1_mc > -20000 && thm.ccd1_mc <= 135000 && (!ccd1_valid || thm.ccd1_mc > max_ccd1_mc)) {
					max_ccd1_mc = thm.ccd1_mc;
					ccd1_valid = true;
				}
				if (thm.hw_vid_raw >= 51U && thm.hw_vid_raw <= 281U)
					load_vid_raw = thm.hw_vid_raw;
			}
			next_thm_ns = el_ns + 300000000ULL;
		}

		uint64_t h = deterministic_work_block(0x1337C0DEULL, 2048, &sink);
		if (h != ref_hash) {
			w->checksum_ok = false;
			break;
		}
		ops += 2048ULL;
	}

	uint64_t t_end = now_mono_ns();
	w->ops = ops;
	w->elapsed_sec = (t_end > t0) ? ((double)(t_end - t0) / 1e9) : 0.001;

	if (do_local) {
		struct uv_thermal_sample thm;
		struct uv_stretch_req st_req;
		bool st_req_ok = false;

		if (snap0_ok) {
			snap1.cpu = w->os_cpu;
			snap1.flags = UV_STRETCH_FLAG_SNAPSHOT_ONLY;
			if (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &snap1) == 0 && snap1.status == 0)
				snap1_ok = true;
		}

		memset(&thm, 0, sizeof(thm));
		if (ioctl(w->smu_fd, UV_IOC_READ_THERMAL, &thm) == 0) {
			if (thm.tctl_mc > 0 && thm.tctl_mc <= 135000 && thm.tctl_mc > max_tctl_mc)
				max_tctl_mc = thm.tctl_mc;
			if (thm.ccd0_valid && thm.ccd0_mc > -20000 && thm.ccd0_mc <= 135000 && (!ccd0_valid || thm.ccd0_mc > max_ccd0_mc)) {
				max_ccd0_mc = thm.ccd0_mc;
				ccd0_valid = true;
			}
			if (thm.ccd1_valid && thm.ccd1_mc > -20000 && thm.ccd1_mc <= 135000 && (!ccd1_valid || thm.ccd1_mc > max_ccd1_mc)) {
				max_ccd1_mc = thm.ccd1_mc;
				ccd1_valid = true;
			}
			if (thm.hw_vid_raw >= 51U && thm.hw_vid_raw <= 281U)
				load_vid_raw = thm.hw_vid_raw;
		}
		w->max_tctl_mc = max_tctl_mc;
		w->max_ccd0_mc = max_ccd0_mc;
		w->max_ccd1_mc = max_ccd1_mc;
		w->ccd0_valid = ccd0_valid;
		w->ccd1_valid = ccd1_valid;
		w->load_vid_raw = load_vid_raw;

		/* Immediate local 250us IRQ-disabled stretch sample right after FMA loop (zero PLL-step skew, zero IPI!) */
		memset(&st_req, 0, sizeof(st_req));
		st_req.cpu = w->os_cpu;
		st_req.window_us = 250;
		st_req.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
		st_req_ok = (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &st_req) == 0 && st_req.status == 0);
		if (st_req_ok && st_req.stretch_ppm < 996500U) {
			struct uv_stretch_req st_retry;
			double warm_sink = 0.0;
			uint64_t tr = now_mono_ns();

			while ((now_mono_ns() - tr) < 3000000ULL)
				(void)deterministic_work_block(0x1337C0DEULL, 512, &warm_sink);
			memset(&st_retry, 0, sizeof(st_retry));
			st_retry.cpu = w->os_cpu;
			st_retry.window_us = 250;
			st_retry.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
			if (ioctl(w->smu_fd, UV_IOC_SAMPLE_STRETCH, &st_retry) == 0 &&
			    st_retry.status == 0 &&
			    st_retry.stretch_ppm > st_req.stretch_ppm)
				st_req = st_retry;
		}

		double snap_eff_mhz = 0.0;
		double snap_rep_mhz = 0.0;
		if (snap0_ok && snap1_ok &&
		    snap1.mperf_delta > snap0.mperf_delta &&
		    snap1.aperf_delta >= snap0.aperf_delta &&
		    snap1.base_khz > 0U) {
			uint64_t da = snap1.aperf_delta - snap0.aperf_delta;
			uint64_t dm = snap1.mperf_delta - snap0.mperf_delta;
			snap_eff_mhz = ((double)snap1.base_khz * ((double)da / (double)dm)) / 1000.0;
			if (snap0.reported_khz > 0U && snap1.reported_khz > 0U)
				snap_rep_mhz = (((double)snap0.reported_khz + (double)snap1.reported_khz) * 0.5) / 1000.0;
			else if (snap1.reported_khz > 0U)
				snap_rep_mhz = snap1.reported_khz / 1000.0;
			else if (snap0.reported_khz > 0U)
				snap_rep_mhz = snap0.reported_khz / 1000.0;
		}

		if (snap_eff_mhz > 0.0 || st_req_ok) {
			w->got_stretch = true;
			if (snap_eff_mhz > 0.0) {
				w->eff_mhz = snap_eff_mhz;
				w->rep_mhz = (snap_rep_mhz > 0.0)
					? snap_rep_mhz
					: ((st_req_ok && st_req.reported_khz > 0U) ? (st_req.reported_khz / 1000.0) : snap_eff_mhz);
			} else {
				w->eff_mhz = st_req.effective_khz / 1000.0;
				w->rep_mhz = (st_req.reported_khz > 0U) ? (st_req.reported_khz / 1000.0) : w->eff_mhz;
			}
			if (st_req_ok) {
				w->stretch_ppm = st_req.stretch_ppm;
			} else if (w->rep_mhz > 0.0) {
				double sp = (w->eff_mhz / w->rep_mhz) * 1000000.0;
				w->stretch_ppm = (sp >= 1000000.0) ? 1000000U : (sp > 0.0 ? (uint32_t)sp : 1000000U);
			} else {
				w->stretch_ppm = 1000000U;
			}
			if (st_req_ok && st_req.stretch_ppm >= 996500U && st_req.effective_khz > 0U) {
				double st_eff = st_req.effective_khz / 1000.0;
				if (!w->got_peak || st_eff > w->peak_eff_mhz) {
					w->got_peak = true;
					w->peak_eff_mhz = st_eff;
					w->peak_rep_mhz = (st_req.reported_khz > 0U) ? (st_req.reported_khz / 1000.0) : st_eff;
				}
			}
			if (!w->got_peak || w->eff_mhz > w->peak_eff_mhz) {
				w->got_peak = true;
				w->peak_eff_mhz = w->eff_mhz;
				w->peak_rep_mhz = w->rep_mhz;
			}
		}
	}

	return NULL;
}

static int cmd_bench(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	bool all_cores = false;
	const char *cpus_spec = NULL;
	int core = 0;
	double dur_sec = 2.0;
	int tpc = 1, i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--all-cores")) all_cores = true;
		else if (!strcmp(argv[i], "--core") && i + 1 < argc) core = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--cpus") && i + 1 < argc) cpus_spec = argv[++i];
		else if (!strcmp(argv[i], "--duration-sec") && i + 1 < argc) dur_sec = atof(argv[++i]);
		else if (!strcmp(argv[i], "--threads-per-core") && i + 1 < argc) tpc = atoi(argv[++i]);
	}
	if (dur_sec < 0.2) dur_sec = 0.2;
	if (dur_sec > 3600.0) dur_sec = 3600.0;
	if (tpc < 1) tpc = 1;
	if (tpc > 2) tpc = 2;

	memset(&topo, 0, sizeof(topo));
	if (fd >= 0)
		ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo);

	bool subset_mode = (cpus_spec != NULL && cpus_spec[0] != '\0');
	bool is_single_core = (!all_cores && !subset_mode);

	uint32_t smca_before = 0, smca_after = 0;
	struct uv_smca_req smca;
	if (fd >= 0) {
		memset(&smca, 0, sizeof(smca));
		/* Single-core bench uses zero-IPI buffered SMCA so idle CCD0/CCD1 cores remain in C6! */
		if (is_single_core)
			smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;
		if (ioctl(fd, UV_IOC_POLL_SMCA, &smca) == 0)
			smca_before = smca.event_count;
	}

	uint32_t nthreads = 0;
	uint32_t cpus[128];
	int core_for_thread[128];
	if (subset_mode) {
		int parsed = parse_cpu_csv_list(cpus_spec, cpus, 128);

		if (parsed <= 0) {
			printf("{\"ok\":false,\"error\":\"INVALID_CPUS\",\"cpus\":");
			json_print_escaped(cpus_spec);
			printf("}\n");
			return 2;
		}
		nthreads = (uint32_t)parsed;
		for (uint32_t t = 0; t < nthreads; t++)
			core_for_thread[t] = resolve_logical_core_for_os_cpu(&topo, cpus[t]);
	} else if (all_cores) {
		uint32_t n = topo.count > 0 ? topo.count : (uint32_t)sysconf(_SC_NPROCESSORS_ONLN);
		for (uint32_t c = 0; c < n && nthreads < 128; c++) {
			cpus[nthreads] = topo.count ? topo.cores[c].os_cpu_primary : c;
			core_for_thread[nthreads++] = (int)c;
			if (tpc == 2 && topo.count && topo.cores[c].os_cpu_sibling != 0xFFFFFFFFU && nthreads < 128) {
				cpus[nthreads] = topo.cores[c].os_cpu_sibling;
				core_for_thread[nthreads++] = (int)c;
			}
		}
	} else {
		if (topo.count > 0 && core >= 0 && (uint32_t)core < topo.count) {
			cpus[nthreads] = topo.cores[core].os_cpu_primary;
			core_for_thread[nthreads++] = core;
			if (tpc == 2 && topo.cores[core].os_cpu_sibling != 0xFFFFFFFFU) {
				cpus[nthreads] = topo.cores[core].os_cpu_sibling;
				core_for_thread[nthreads++] = core;
			}
		} else {
			cpus[nthreads] = (uint32_t)(core > 0 ? core : 0);
			core_for_thread[nthreads++] = core >= 0 ? core : 0;
		}
	}

	pthread_t tids[128];
	struct bench_worker_arg wargs[128];
	bool unlock_cppc = (fd >= 0 && should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL));
	if (unlock_cppc) {
		for (uint32_t t = 0; t < nthreads; t++)
			(void)unlock_cppc_boost_for_cpu(fd, cpus[t], NULL, NULL);
	}

	/*
	 * When benchmarking a single core != Core 0, temporarily shift housekeeping CPU 0
	 * (and its SMT sibling) EPP to power/balance_power so CCD0 drops cleanly into deep C6
	 * while main thread sleeps inside pthread_join()!
	 */
	uint32_t saved_hk_cpus[2];
	char saved_hk_epp[2][64];
	int saved_hk_cnt = 0;
	bool single_core_local = (is_single_core && fd >= 0 && nthreads == 1U);

	if (is_single_core && cpus[0] != 0U) {
		uint32_t hk_list[2] = { 0U, 0xFFFFFFFFU };
		int hk_n = 1;

		if (topo.count > 0 && topo.cores[0].os_cpu_primary == 0U &&
		    topo.cores[0].os_cpu_sibling != 0xFFFFFFFFU &&
		    topo.cores[0].os_cpu_sibling != cpus[0])
			hk_list[hk_n++] = topo.cores[0].os_cpu_sibling;

		for (int h = 0; h < hk_n; h++) {
			char epath[160], cur_epp[64];

			snprintf(epath, sizeof(epath),
				 "/sys/devices/system/cpu/cpu%u/cpufreq/energy_performance_preference",
				 hk_list[h]);
			if (read_sysfs_str(epath, cur_epp, sizeof(cur_epp)) &&
			    strcmp(cur_epp, "power") != 0 && strcmp(cur_epp, "balance_power") != 0) {
				if (write_sysfs_str(epath, "power") || write_sysfs_str(epath, "balance_power")) {
					saved_hk_cpus[saved_hk_cnt] = hk_list[h];
					snprintf(saved_hk_epp[saved_hk_cnt], sizeof(saved_hk_epp[saved_hk_cnt]),
						 "%s", cur_epp);
					saved_hk_cnt++;
				}
			}
		}
	}

	uint64_t t_start = now_mono_ns();

	for (uint32_t t = 0; t < nthreads; t++) {
		memset(&wargs[t], 0, sizeof(wargs[t]));
		wargs[t].os_cpu = cpus[t];
		wargs[t].duration_ns = (uint64_t)(dur_sec * 1e9);
		wargs[t].checksum_ok = true;
		wargs[t].measure_local = (single_core_local && t == 0U);
		wargs[t].smu_fd = fd;
		pthread_create(&tids[t], NULL, bench_worker_fn, &wargs[t]);
	}

	bool got_stretch = false;
	double eff_mhz_out = 0.0;
	double rep_mhz_out = 0.0;
	double peak_eff_mhz_out = 0.0;
	double peak_rep_mhz_out = 0.0;
	uint32_t sppm_out = 1000000U;
	int32_t max_tctl_mc = 0;
	int32_t max_ccd0_mc = 0;
	int32_t max_ccd1_mc = 0;
	bool ccd0_valid_out = false;
	bool ccd1_valid_out = false;
	uint32_t load_vid_raw_out = 0;

	if (!single_core_local) {
		/* Multi-core / all-core / subset (or no /dev/undervolty_smu): mid-run stretch + thermal poll */
		uint64_t warm_ms = (uint64_t)(dur_sec * 350.0);
		if (warm_ms > 500ULL) warm_ms = 500ULL;
		sleep_ms(warm_ms);

		if (fd >= 0) {
			/* Average effective clock across unique benchmarked cores (both CCD0 & CCD1!) */
			uint32_t sample_cpus[64];
			int seen_cores[64];
			uint32_t sample_cnt = 0;

			for (uint32_t t = 0; t < nthreads && sample_cnt < 64U; t++) {
				int cid = core_for_thread[t];
				bool dup = false;

				for (uint32_t j = 0; j < sample_cnt; j++) {
					if ((cid >= 0 && seen_cores[j] == cid) || (cid < 0 && sample_cpus[j] == cpus[t])) {
						dup = true;
						break;
					}
				}
				if (!dup) {
					sample_cpus[sample_cnt] = cpus[t];
					seen_cores[sample_cnt] = cid;
					sample_cnt++;
				}
			}

			uint64_t sum_eff_khz = 0, sum_rep_khz = 0, sum_sppm = 0;
			uint32_t valid_cnt = 0;
			uint32_t win_us = (sample_cnt > 1U) ? 120U : 250U;

			for (uint32_t s = 0; s < sample_cnt; s++) {
				struct uv_stretch_req cur;

				memset(&cur, 0, sizeof(cur));
				cur.cpu = sample_cpus[s];
				cur.window_us = win_us;
				cur.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
				if (ioctl(fd, UV_IOC_SAMPLE_STRETCH, &cur) == 0 && cur.status == 0) {
					if (sample_cnt <= 4U && cur.stretch_ppm < 996500U) {
						struct uv_stretch_req cur_retry;

						sleep_ms(20);
						memset(&cur_retry, 0, sizeof(cur_retry));
						cur_retry.cpu = sample_cpus[s];
						cur_retry.window_us = win_us;
						cur_retry.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
						if (ioctl(fd, UV_IOC_SAMPLE_STRETCH, &cur_retry) == 0 &&
						    cur_retry.status == 0 &&
						    cur_retry.stretch_ppm > cur.stretch_ppm)
							cur = cur_retry;
					}
					sum_eff_khz += (uint64_t)cur.effective_khz;
					sum_rep_khz += (uint64_t)cur.reported_khz;
					sum_sppm += (uint64_t)cur.stretch_ppm;
					valid_cnt++;
				}
			}
			if (valid_cnt > 0U) {
				got_stretch = true;
				eff_mhz_out = ((double)sum_eff_khz / (double)valid_cnt) / 1000.0;
				rep_mhz_out = ((double)sum_rep_khz / (double)valid_cnt) / 1000.0;
				peak_eff_mhz_out = eff_mhz_out;
				peak_rep_mhz_out = rep_mhz_out;
				sppm_out = (uint32_t)(sum_sppm / (uint64_t)valid_cnt);
			}
		}

		/* Poll thermal across the active load window (up to ~88% of dur_sec) to capture true peakTempC */
		uint64_t poll_end_ns = (uint64_t)(dur_sec * 0.88 * 1e9);
		for (;;) {
			int32_t raw_mc = 0;
			if (fd >= 0) {
				struct uv_thermal_sample thm;

				memset(&thm, 0, sizeof(thm));
				if (ioctl(fd, UV_IOC_READ_THERMAL, &thm) == 0) {
					raw_mc = thm.tctl_mc;
					if (thm.ccd0_valid && thm.ccd0_mc > -20000 && thm.ccd0_mc <= 135000 && (!ccd0_valid_out || thm.ccd0_mc > max_ccd0_mc)) {
						max_ccd0_mc = thm.ccd0_mc;
						ccd0_valid_out = true;
					}
					if (thm.ccd1_valid && thm.ccd1_mc > -20000 && thm.ccd1_mc <= 135000 && (!ccd1_valid_out || thm.ccd1_mc > max_ccd1_mc)) {
						max_ccd1_mc = thm.ccd1_mc;
						ccd1_valid_out = true;
					}
					if (thm.hw_vid_raw >= 51U && thm.hw_vid_raw <= 281U)
						load_vid_raw_out = thm.hw_vid_raw;
				}
			}
			int32_t cur_mc = resolve_tctl_mc_with_hwmon_fallback(raw_mc);
			if (cur_mc > 0 && cur_mc <= 135000 && cur_mc > max_tctl_mc)
				max_tctl_mc = cur_mc;

			uint64_t el_ns = now_mono_ns() - t_start;
			if (el_ns + 15000000ULL >= poll_end_ns)
				break;
			uint64_t rem_ms = (poll_end_ns - el_ns) / 1000000ULL;
			uint64_t nap_ms = rem_ms > 120ULL ? 120ULL : (rem_ms > 10ULL ? rem_ms - 10ULL : 10ULL);
			sleep_ms(nap_ms);
		}
	}

	uint64_t total_ops = 0;
	bool all_ok = true;
	int failed_cores[UV_MAX_CORES];
	uint32_t failed_core_cnt = 0;
	for (uint32_t t = 0; t < nthreads; t++) {
		pthread_join(tids[t], NULL);
		total_ops += wargs[t].ops;
		if (!wargs[t].checksum_ok) {
			all_ok = false;
			int fc = core_for_thread[t];
			if (fc >= 0 && failed_core_cnt < UV_MAX_CORES) {
				bool dup = false;
				for (uint32_t j = 0; j < failed_core_cnt; j++) {
					if (failed_cores[j] == fc) {
						dup = true;
						break;
					}
				}
				if (!dup)
					failed_cores[failed_core_cnt++] = fc;
			}
		}
	}

	/* Restore housekeeping CPU 0 EPP & re-assert CPPC boost if we lowered it during single-core bench */
	for (int h = 0; h < saved_hk_cnt; h++) {
		char epath[160];

		snprintf(epath, sizeof(epath),
			 "/sys/devices/system/cpu/cpu%u/cpufreq/energy_performance_preference",
			 saved_hk_cpus[h]);
		write_sysfs_str(epath, saved_hk_epp[h]);
		if (unlock_cppc)
			(void)unlock_cppc_boost_for_cpu(fd, saved_hk_cpus[h], NULL, NULL);
	}

	double elapsed_sec = (now_mono_ns() - t_start) / 1e9;
	if (single_core_local) {
		if (wargs[0].elapsed_sec > 0.001)
			elapsed_sec = wargs[0].elapsed_sec;
		got_stretch = wargs[0].got_stretch;
		eff_mhz_out = wargs[0].eff_mhz;
		rep_mhz_out = wargs[0].rep_mhz;
		sppm_out = got_stretch ? wargs[0].stretch_ppm : 1000000U;
		peak_eff_mhz_out = wargs[0].got_peak ? wargs[0].peak_eff_mhz : eff_mhz_out;
		peak_rep_mhz_out = wargs[0].got_peak ? wargs[0].peak_rep_mhz : rep_mhz_out;
		max_tctl_mc = resolve_tctl_mc_with_hwmon_fallback(wargs[0].max_tctl_mc);
		max_ccd0_mc = wargs[0].max_ccd0_mc;
		max_ccd1_mc = wargs[0].max_ccd1_mc;
		ccd0_valid_out = wargs[0].ccd0_valid;
		ccd1_valid_out = wargs[0].ccd1_valid;
		load_vid_raw_out = wargs[0].load_vid_raw;
	}
	if (elapsed_sec <= 0.001) elapsed_sec = 0.001;

	if (fd >= 0) {
		memset(&smca, 0, sizeof(smca));
		if (is_single_core)
			smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;
		if (ioctl(fd, UV_IOC_POLL_SMCA, &smca) == 0)
			smca_after = smca.event_count;
	}
	uint32_t new_smca = (smca_after > smca_before) ? (smca_after - smca_before) : 0U;
	bool passed = all_ok && (new_smca == 0U);
	bool vid_valid = (load_vid_raw_out >= 51U && load_vid_raw_out <= 281U);
	double load_vid_v = vid_valid ? (0.245 + ((double)load_vid_raw_out * 0.005)) : 0.0;

	printf("{\"ok\":%s,\"passed\":%s,\"mode\":\"%s\",\"core\":%d,\"threads\":%u,"
	       "\"elapsedSec\":%.3f,\"totalScoreOpsPerSec\":%.1f,\"scoreOpsPerSec\":%.1f,"
	       "\"stretchValid\":%s,\"effectiveMhz\":%.1f,\"reportedMhz\":%.1f,"
	       "\"peakEffectiveMhz\":%.1f,\"peakReportedMhz\":%.1f,\"stretchRatio\":%.6f,\"stretchPpm\":%u,"
	       "\"peakTempC\":%.2f,\"ccd0TempC\":",
	       passed ? "true" : "false", passed ? "true" : "false",
	       subset_mode ? "subset" : (all_cores ? "all-cores" : "single-core"),
	       (all_cores || subset_mode) ? -1 : core, nthreads,
	       elapsed_sec, total_ops / elapsed_sec, (total_ops / elapsed_sec) / (double)nthreads,
	       got_stretch ? "true" : "false",
	       eff_mhz_out,
	       rep_mhz_out,
	       peak_eff_mhz_out,
	       peak_rep_mhz_out,
	       got_stretch ? (sppm_out / 1000000.0) : 1.0,
	       got_stretch ? sppm_out : 1000000U,
	       max_tctl_mc / 1000.0);
	if (ccd0_valid_out) printf("%.2f", max_ccd0_mc / 1000.0); else printf("null");
	printf(",\"ccd1TempC\":");
	if (ccd1_valid_out) printf("%.2f", max_ccd1_mc / 1000.0); else printf("null");
	printf(",\"hwVidRaw\":%u,\"loadVidV\":", load_vid_raw_out);
	if (vid_valid) printf("%.3f", load_vid_v); else printf("null");
	printf(",\"checksumOk\":%s,\"smcaNewErrors\":%u", all_ok ? "true" : "false", new_smca);
	if (failed_core_cnt == 1U)
		printf(",\"failingCoreHint\":%d", failed_cores[0]);
	if (failed_core_cnt > 0U) {
		printf(",\"attributedCores\":[");
		for (uint32_t j = 0; j < failed_core_cnt; j++)
			printf("%s%d", j ? "," : "", failed_cores[j]);
		printf("]");
	}
	printf("}\n");
	return passed ? 0 : 4;
}

struct cliff_worker_arg {
	uint32_t os_cpu;
	pthread_barrier_t *barrier;
	atomic_bool *any_failed;
	int rounds;
	bool ok;
};

static void *cliff_worker_fn(void *arg)
{
	struct cliff_worker_arg *w = arg;
	double sink = 0.0;
	uint64_t ref = deterministic_work_block(0xCAFEBABEULL + w->os_cpu, 4096, &sink);
	int r;

	pin_thread_to_cpu(w->os_cpu);
	w->ok = true;
	for (r = 0; r < w->rounds; r++) {
		pthread_barrier_wait(w->barrier);
		/* Synchronized heavy burst */
		if (deterministic_work_block(0xCAFEBABEULL + w->os_cpu, 4096, &sink) != ref) {
			w->ok = false;
			atomic_store(w->any_failed, true);
		}
		/* Synchronized instant cliff load drop -> all threads ALWAYS arrive at barrier (zero deadlock!) */
		pthread_barrier_wait(w->barrier);
		if (atomic_load(w->any_failed))
			break;
		usleep((useconds_t)(300 + (r % 10) * 250));
	}
	return NULL;
}

static int cmd_pulse(int fd, int argc, char **argv)
{
	struct uv_topology_req topo;
	int core = 0;
	double dur_sec = 4.0;
	const char *mode = "mixed";
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--core") && i + 1 < argc) core = atoi(argv[++i]);
		else if (!strcmp(argv[i], "--duration-sec") && i + 1 < argc) dur_sec = atof(argv[++i]);
		else if (!strcmp(argv[i], "--mode") && i + 1 < argc) mode = argv[++i];
	}
	if (dur_sec < 0.5) dur_sec = 0.5;
	if (dur_sec > 3600.0) dur_sec = 3600.0;

	memset(&topo, 0, sizeof(topo));
	if (fd >= 0) ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo);

	bool cliff_mode = (!strcmp(mode, "cliff") || core < 0);
	struct uv_smca_req smca;
	uint32_t smca_before = 0, smca_after = 0;
	if (fd >= 0) {
		memset(&smca, 0, sizeof(smca));
		/* Single-core pulse must not wake idle CO=0 C6 cores with an all-CPU SMCA IPI sweep */
		if (!cliff_mode)
			smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;
		if (ioctl(fd, UV_IOC_POLL_SMCA, &smca) == 0) smca_before = smca.event_count;
	}

	uint64_t t0 = now_mono_ns();
	uint64_t dur_ns = (uint64_t)(dur_sec * 1e9);
	bool checksum_ok = true;
	uint64_t bursts = 0;
	bool used_mwaitx = false;
	uint32_t sweep_smca_errors = 0;
	int failed_cores[UV_MAX_CORES];
	uint32_t failed_core_cnt = 0;
	bool unlock_cppc = (fd >= 0 && should_unlock_cppc_boost(fd, &topo, NULL, NULL, NULL));

	if (cliff_mode) {
		uint32_t n = topo.count > 0 ? topo.count : (uint32_t)sysconf(_SC_NPROCESSORS_ONLN);
		if (n > 64) n = 64;
		if (unlock_cppc)
			(void)unlock_cppc_boost_all_unclamped(fd, NULL, NULL);
		pthread_barrier_t bar;
		atomic_bool any_failed = false;
		pthread_t tids[64];
		struct cliff_worker_arg wargs[64];
		int rounds = (int)(dur_sec * 40.0);
		if (rounds < 10) rounds = 10;
		if (rounds > 1000) rounds = 1000;

		pthread_barrier_init(&bar, NULL, n);
		for (uint32_t c = 0; c < n; c++) {
			wargs[c].os_cpu = topo.count ? topo.cores[c].os_cpu_primary : c;
			wargs[c].barrier = &bar;
			wargs[c].any_failed = &any_failed;
			wargs[c].rounds = rounds;
			wargs[c].ok = true;
			pthread_create(&tids[c], NULL, cliff_worker_fn, &wargs[c]);
		}
		for (uint32_t c = 0; c < n; c++) {
			pthread_join(tids[c], NULL);
			if (!wargs[c].ok) {
				checksum_ok = false;
				if (failed_core_cnt < UV_MAX_CORES)
					failed_cores[failed_core_cnt++] = (int)(topo.count ? topo.cores[c].logical_core : c);
			}
		}
		pthread_barrier_destroy(&bar);
		bursts = (uint64_t)rounds * n;
	} else {
		uint32_t target_cpu = (topo.count > 0 && (uint32_t)core < topo.count)
			? topo.cores[core].os_cpu_primary
			: (uint32_t)core;
		double sink = 0.0;
		uint64_t ref = deterministic_work_block(0x55AA1234ULL, 1024, &sink);

		if (unlock_cppc) {
			if (core >= 0 && (uint32_t)core < topo.count)
				unlock_cppc_boost_for_core(fd, &topo.cores[core]);
			else
				(void)unlock_cppc_boost_for_cpu(fd, target_cpu, NULL, NULL);
		}

		pin_thread_to_cpu(target_cpu);
		while ((now_mono_ns() - t0) < dur_ns) {
			if (fd >= 0) {
				struct uv_mwaitx_req mw;

				memset(&mw, 0, sizeof(mw));
				mw.cpu = target_cpu;
				mw.min_us = 20;
				mw.max_us = 200;
				mw.step_us = 20;
				mw.iterations = 4;
				mw.load_iters = 128;
				if (ioctl(fd, UV_IOC_MWAITX_SWEEP, &mw) == 0) {
					bursts += mw.bursts_completed;
					if (mw.used_mwaitx) used_mwaitx = true;
					if (mw.smca_errors_during > 0U) {
						sweep_smca_errors += mw.smca_errors_during;
						break;
					}
					if (!mw.checksum_ok) {
						checksum_ok = false;
						break;
					}
				}
			}
			if (deterministic_work_block(0x55AA1234ULL, 1024, &sink) != ref) {
				checksum_ok = false;
				break;
			}
			bursts++;
			usleep(500);
		}
		if ((!checksum_ok || sweep_smca_errors > 0U) && core >= 0)
			failed_cores[failed_core_cnt++] = core;
	}

	if (fd >= 0) {
		memset(&smca, 0, sizeof(smca));
		if (!cliff_mode)
			smca.flags = UV_SMCA_FLAG_BUFFERED_ONLY;
		if (ioctl(fd, UV_IOC_POLL_SMCA, &smca) == 0) smca_after = smca.event_count;
	}
	uint32_t new_smca = (smca_after > smca_before) ? (smca_after - smca_before) : 0U;
	if (sweep_smca_errors > new_smca)
		new_smca = sweep_smca_errors;
	bool passed = checksum_ok && (new_smca == 0U);

	printf("{\"ok\":%s,\"passed\":%s,\"mode\":\"%s\",\"core\":%d,\"bursts\":%" PRIu64 ","
	       "\"usedMwaitx\":%s,\"checksumOk\":%s,\"smcaNewErrors\":%u,\"elapsedSec\":%.3f",
	       passed ? "true" : "false", passed ? "true" : "false", mode, core,
	       bursts, used_mwaitx ? "true" : "false",
	       checksum_ok ? "true" : "false", new_smca,
	       (now_mono_ns() - t0) / 1e9);
	if (failed_core_cnt == 1U)
		printf(",\"failingCoreHint\":%d", failed_cores[0]);
	if (failed_core_cnt > 0U) {
		printf(",\"attributedCores\":[");
		for (uint32_t j = 0; j < failed_core_cnt; j++)
			printf("%s%d", j ? "," : "", failed_cores[j]);
		printf("]");
	}
	printf("}\n");
	return passed ? 0 : 4;
}

static int cmd_selftest(int fd, int argc, char **argv)
{
	bool safe_write = false;
	struct uv_hw_info info;
	struct uv_topology_req topo;
	struct uv_stretch_req st;
	struct uv_mwaitx_req mw;
	struct uv_smca_req smca;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--safe-write")) safe_write = true;
	}

	memset(&info, 0, sizeof(info));
	memset(&topo, 0, sizeof(topo));
	memset(&st, 0, sizeof(st));
	memset(&mw, 0, sizeof(mw));
	memset(&smca, 0, sizeof(smca));

	bool ok_info = (ioctl(fd, UV_IOC_GET_INFO, &info) == 0);
	bool ok_topo = (ioctl(fd, UV_IOC_GET_TOPOLOGY, &topo) == 0 && topo.count > 0);
	st.cpu = ok_topo ? topo.cores[0].os_cpu_primary : 0;
	st.window_us = 200;
	st.flags = UV_STRETCH_FLAG_IRQ_DISABLED | UV_STRETCH_FLAG_WITH_LOAD;
	bool ok_stretch = (ioctl(fd, UV_IOC_SAMPLE_STRETCH, &st) == 0 && st.status == 0);
	mw.cpu = st.cpu;
	mw.min_us = 20;
	mw.max_us = 100;
	mw.step_us = 20;
	mw.iterations = 3;
	mw.load_iters = 64;
	bool ok_mwaitx = (ioctl(fd, UV_IOC_MWAITX_SWEEP, &mw) == 0 && mw.checksum_ok == 1U);
	bool ok_smca = (ioctl(fd, UV_IOC_POLL_SMCA, &smca) == 0);

	bool ok_write = true;
	if (safe_write && ok_topo) {
		int orig = topo.cores[0].co_offset;
		int rb = 0;
		uint32_t smu_st = 0;

		ok_write = (apply_single_core_co(fd, &topo, 0, orig, true, 0, false, &rb, &smu_st) == 0 && rb == orig);
	}

	bool all_ok = ok_info && ok_topo && ok_stretch && ok_mwaitx && ok_smca && ok_write;
	printf("{\"ok\":%s,\"simMode\":%s,\"checks\":{\"info\":%s,\"topology\":%s,\"cores\":%u,"
	       "\"stretch\":%s,\"stretchPpm\":%u,\"mwaitx\":%s,\"usedMwaitx\":%s,"
	       "\"smca\":%s,\"smcaBanks\":%u,\"safeWrite\":%s}}\n",
	       all_ok ? "true" : "false", info.sim_mode ? "true" : "false",
	       ok_info ? "true" : "false", ok_topo ? "true" : "false", topo.count,
	       ok_stretch ? "true" : "false", st.stretch_ppm,
	       ok_mwaitx ? "true" : "false", mw.used_mwaitx ? "true" : "false",
	       ok_smca ? "true" : "false", smca.total_banks_scanned,
	       ok_write ? "true" : "false");
	return all_ok ? 0 : 1;
}

/* --------------------------------------------------------------------------
 * Pinned C0 Warm-Handoff Bridge (prevents accidental C6 VRM cliffs between
 * SMU CO transitions and stress process spawns; pauses cleanly on SIGUSR1)
 * -------------------------------------------------------------------------- */

static atomic_int g_hold_stop = 0;
static atomic_int g_hold_paused = 0;
static int g_hold_wake_pipe[2] = { -1, -1 };
static pthread_mutex_t g_hold_mtx = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_hold_cond = PTHREAD_COND_INITIALIZER;

static void hold_c0_wake_main(void)
{
	if (g_hold_wake_pipe[1] >= 0) {
		char b = 1;
		ssize_t r = write(g_hold_wake_pipe[1], &b, 1);
		(void)r;
	}
}

static void hold_c0_sig_stop(int sig)
{
	(void)sig;
	atomic_store_explicit(&g_hold_stop, 1, memory_order_release);
	hold_c0_wake_main();
}

static void hold_c0_sig_pause(int sig)
{
	(void)sig;
	atomic_store_explicit(&g_hold_paused, 1, memory_order_release);
	hold_c0_wake_main();
}

static void hold_c0_sig_resume(int sig)
{
	(void)sig;
	atomic_store_explicit(&g_hold_paused, 0, memory_order_release);
	hold_c0_wake_main();
}

struct hold_c0_worker_arg {
	uint32_t os_cpu;
	atomic_int *ready_count;
	uint64_t sink;
};

static void *hold_c0_worker_fn(void *arg)
{
	struct hold_c0_worker_arg *w = arg;
	uint64_t x = 0x9E3779B97F4A7C15ULL ^ (uint64_t)w->os_cpu;

	pin_thread_to_cpu(w->os_cpu);
	atomic_fetch_add_explicit(w->ready_count, 1, memory_order_release);

	while (!atomic_load_explicit(&g_hold_stop, memory_order_acquire)) {
		if (atomic_load_explicit(&g_hold_paused, memory_order_acquire)) {
			pthread_mutex_lock(&g_hold_mtx);
			while (atomic_load_explicit(&g_hold_paused, memory_order_acquire) &&
			       !atomic_load_explicit(&g_hold_stop, memory_order_acquire)) {
				pthread_cond_wait(&g_hold_cond, &g_hold_mtx);
			}
			pthread_mutex_unlock(&g_hold_mtx);
			continue;
		}
		for (uint32_t k = 0; k < 4096U; k++)
			x = (x ^ (x >> 13)) * 0xBF58476D1CE4E5B9ULL + (uint64_t)k;
		sched_yield();
	}
	w->sink = x;
	return NULL;
}

static int parse_cpu_csv_list(const char *spec, uint32_t *out, uint32_t max_out)
{
	uint32_t count = 0;
	long ncpu = sysconf(_SC_NPROCESSORS_ONLN);

	if (ncpu <= 0)
		ncpu = 1;
	if (!spec || !*spec || !strcasecmp(spec, "all")) {
		for (long c = 0; c < ncpu && count < max_out; c++)
			out[count++] = (uint32_t)c;
		return (int)count;
	}

	char *dup = strdup(spec);
	char *saveptr = NULL, *tok;

	if (!dup)
		return 0;
	for (tok = strtok_r(dup, ",", &saveptr); tok && count < max_out; tok = strtok_r(NULL, ",", &saveptr)) {
		int lo = -1, hi = -1;

		if (sscanf(tok, "%d-%d", &lo, &hi) == 2 && lo >= 0 && hi >= lo) {
			for (int c = lo; c <= hi && count < max_out; c++) {
				if (c < 1024)
					out[count++] = (uint32_t)c;
			}
		} else if (sscanf(tok, "%d", &lo) == 1 && lo >= 0 && lo < 1024) {
			out[count++] = (uint32_t)lo;
		}
	}
	free(dup);
	return (int)count;
}

static int cmd_hold_c0(int argc, char **argv)
{
	const char *cpus_spec = "0";
	/* 0 = no premature SIGALRM kill during long Overnight/FullWeek Phase 4 runs;
	 * PR_SET_PDEATHSIG + getppid()==1 guarantees zero orphan spinners if parent dies. */
	int max_sec = 0;
	int i;

	for (i = 0; i < argc; i++) {
		if (!strcmp(argv[i], "--cpus") && i + 1 < argc)
			cpus_spec = argv[++i];
		else if (!strcmp(argv[i], "--max-sec") && i + 1 < argc)
			max_sec = atoi(argv[++i]);
	}
	if (max_sec < 0) max_sec = 0;
	if (max_sec > 86400) max_sec = 86400;

	/* Guarantee zero orphan spinners if parent orchestrator dies unexpectedly */
	prctl(PR_SET_PDEATHSIG, SIGKILL);
	if (getppid() == 1)
		return 0;

	atomic_store_explicit(&g_hold_stop, 0, memory_order_release);
	atomic_store_explicit(&g_hold_paused, 0, memory_order_release);
	g_hold_wake_pipe[0] = -1;
	g_hold_wake_pipe[1] = -1;
	if (pipe2(g_hold_wake_pipe, O_NONBLOCK | O_CLOEXEC) != 0) {
		g_hold_wake_pipe[0] = -1;
		g_hold_wake_pipe[1] = -1;
	}

	/* Block control signals before spawning workers so signals are delivered
	 * exclusively to the main thread, giving paused workers 0 Hz wakeups on nohz_full CPUs. */
	sigset_t hold_mask, orig_mask;
	sigemptyset(&hold_mask);
	sigaddset(&hold_mask, SIGTERM);
	sigaddset(&hold_mask, SIGINT);
	sigaddset(&hold_mask, SIGALRM);
	sigaddset(&hold_mask, SIGUSR1);
	sigaddset(&hold_mask, SIGUSR2);
	pthread_sigmask(SIG_BLOCK, &hold_mask, &orig_mask);

	struct sigaction sa_stop, sa_pause, sa_resume;
	memset(&sa_stop, 0, sizeof(sa_stop));
	memset(&sa_pause, 0, sizeof(sa_pause));
	memset(&sa_resume, 0, sizeof(sa_resume));
	sa_stop.sa_handler = hold_c0_sig_stop;
	sa_pause.sa_handler = hold_c0_sig_pause;
	sa_resume.sa_handler = hold_c0_sig_resume;
	sigaction(SIGTERM, &sa_stop, NULL);
	sigaction(SIGINT, &sa_stop, NULL);
	sigaction(SIGALRM, &sa_stop, NULL);
	sigaction(SIGUSR1, &sa_pause, NULL);
	sigaction(SIGUSR2, &sa_resume, NULL);

	if (max_sec > 0)
		alarm((unsigned int)max_sec);

	uint32_t cpus[128];
	int ncpus = parse_cpu_csv_list(cpus_spec, cpus, 128);
	if (ncpus <= 0) {
		cpus[0] = 0;
		ncpus = 1;
	}

	pthread_t tids[128];
	struct hold_c0_worker_arg wargs[128];
	atomic_int ready_count = 0;
	int spawned = 0;

	for (i = 0; i < ncpus; i++) {
		wargs[i].os_cpu = cpus[i];
		wargs[i].ready_count = &ready_count;
		wargs[i].sink = 0;
		if (pthread_create(&tids[i], NULL, hold_c0_worker_fn, &wargs[i]) == 0)
			spawned++;
	}

	/* Unblock control signals ONLY in the main thread */
	pthread_sigmask(SIG_SETMASK, &orig_mask, NULL);

	/* Wait briefly until all worker threads have pinned themselves to target CPUs */
	for (i = 0; i < 200 && atomic_load_explicit(&ready_count, memory_order_acquire) < spawned &&
	     !atomic_load_explicit(&g_hold_stop, memory_order_acquire); i++)
		sleep_ms(1);

	fputs("READY\n", stdout);
	fflush(stdout);

	while (!atomic_load_explicit(&g_hold_stop, memory_order_acquire)) {
		if (getppid() == 1) {
			atomic_store_explicit(&g_hold_stop, 1, memory_order_release);
			break;
		}
		if (g_hold_wake_pipe[0] >= 0) {
			struct pollfd pfd = { .fd = g_hold_wake_pipe[0], .events = POLLIN, .revents = 0 };
			int pr = poll(&pfd, 1, 100);
			if (pr > 0 || (pr < 0 && errno == EINTR)) {
				char drain[64];
				while (read(g_hold_wake_pipe[0], drain, sizeof(drain)) > 0) {}
				pthread_mutex_lock(&g_hold_mtx);
				pthread_cond_broadcast(&g_hold_cond);
				pthread_mutex_unlock(&g_hold_mtx);
			}
		} else {
			sleep_ms(5);
			pthread_mutex_lock(&g_hold_mtx);
			pthread_cond_broadcast(&g_hold_cond);
			pthread_mutex_unlock(&g_hold_mtx);
		}
	}

	pthread_mutex_lock(&g_hold_mtx);
	pthread_cond_broadcast(&g_hold_cond);
	pthread_mutex_unlock(&g_hold_mtx);

	for (i = 0; i < spawned; i++)
		pthread_join(tids[i], NULL);
	if (g_hold_wake_pipe[0] >= 0) {
		close(g_hold_wake_pipe[0]);
		g_hold_wake_pipe[0] = -1;
	}
	if (g_hold_wake_pipe[1] >= 0) {
		close(g_hold_wake_pipe[1]);
		g_hold_wake_pipe[1] = -1;
	}
	return 0;
}

static void print_usage(void)
{
	puts("uv-hwctl — Undervolty USB Native AM5 Ring-0 Control & Benchmark CLI\n"
	     "Commands:\n"
	     "  info | get-co | set-co | isolate-co | reset-co\n"
	     "  get-cs | set-cs | reset-cs | set-pbo\n"
	     "  stretch | mwaitx-sweep | smca | telemetry | boost-unlock\n"
	     "  platform-tune [--vcache-mode frequency|cache]\n"
	     "  hold-c0 --cpus <csv|all> [--max-sec 0]\n"
	     "  bench (--core L | --all-cores | --cpus <csv>) [--duration-sec S] [--threads-per-core 1|2]\n"
	     "  pulse (--core L|-1) [--duration-sec S] [--mode mixed|cliff]\n"
	     "  selftest [--safe-write]");
}

int main(int argc, char **argv)
{
	int fd, rc;

	if (argc < 2 || !strcmp(argv[1], "-h") || !strcmp(argv[1], "--help")) {
		print_usage();
		return 0;
	}

	if (!strcmp(argv[1], "platform-tune"))
		return cmd_platform_tune(argc - 2, argv + 2);
	if (!strcmp(argv[1], "hold-c0"))
		return cmd_hold_c0(argc - 2, argv + 2);

	/* bench & pulse can also run without /dev/undervolty_smu in unit tests if needed */
	if (!strcmp(argv[1], "bench")) {
		fd = open(UV_SMU_DEVICE_PATH, O_RDWR);
		rc = cmd_bench(fd, argc - 2, argv + 2);
		if (fd >= 0) close(fd);
		return rc;
	}
	if (!strcmp(argv[1], "pulse")) {
		fd = open(UV_SMU_DEVICE_PATH, O_RDWR);
		rc = cmd_pulse(fd, argc - 2, argv + 2);
		if (fd >= 0) close(fd);
		return rc;
	}

	fd = open_smu_dev();
	if (fd < 0)
		return 10;

	if (!strcmp(argv[1], "info"))            rc = cmd_info(fd);
	else if (!strcmp(argv[1], "get-co"))     rc = cmd_get_co(fd);
	else if (!strcmp(argv[1], "set-co"))     rc = cmd_set_co(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "isolate-co")) rc = cmd_isolate_co(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "reset-co"))   rc = cmd_reset_co(fd);
	else if (!strcmp(argv[1], "get-cs"))     rc = cmd_get_cs(fd);
	else if (!strcmp(argv[1], "set-cs"))     rc = cmd_set_cs(fd, argc - 2, argv + 2, false);
	else if (!strcmp(argv[1], "reset-cs"))   rc = cmd_set_cs(fd, argc - 2, argv + 2, true);
	else if (!strcmp(argv[1], "set-pbo"))    rc = cmd_set_pbo(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "stretch"))    rc = cmd_stretch(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "mwaitx-sweep")) rc = cmd_mwaitx_sweep(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "smca"))       rc = cmd_smca(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "telemetry"))  rc = cmd_telemetry(fd);
	else if (!strcmp(argv[1], "boost-unlock")) rc = cmd_boost_unlock(fd, argc - 2, argv + 2);
	else if (!strcmp(argv[1], "selftest"))   rc = cmd_selftest(fd, argc - 2, argv + 2);
	else {
		printf("{\"ok\":false,\"error\":\"UNKNOWN_COMMAND\",\"command\":");
		json_print_escaped(argv[1]);
		printf("}\n");
		rc = 2;
	}

	close(fd);
	return rc;
}
