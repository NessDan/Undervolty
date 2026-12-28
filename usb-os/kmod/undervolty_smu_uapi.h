/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
/*
 * Undervolty USB — Ring-0 AM5 SMU, Micro-Stretch, MWAITX & SMCA UAPI
 * Shared between undervolty_smu.ko and userspace tools (uv-hwctl).
 */
#ifndef _UNDERVOLTY_SMU_UAPI_H
#define _UNDERVOLTY_SMU_UAPI_H

#ifdef __KERNEL__
#include <linux/types.h>
#include <linux/ioctl.h>
#else
#include <linux/types.h>
#include <sys/ioctl.h>
#endif

#define UV_SMU_DEVICE_PATH   "/dev/undervolty_smu"
#define UV_SMU_ABI_VERSION   1U
#define UV_MAX_CORES         64U
#define UV_CS_TIERS          5U
#define UV_MAX_SMCA_EVENTS   64U

/* SMU types */
#define UV_SMU_TYPE_UNSUPPORTED  0U
#define UV_SMU_TYPE_ZEN4_CPU     1U  /* Raphael / Dragon Range (Family 19h) */
#define UV_SMU_TYPE_ZEN5_CPU     2U  /* Granite Ridge / Fire Range / Turin (Family 1Ah) */
#define UV_SMU_TYPE_PHOENIX_APU  3U  /* Phoenix / Phoenix2 / Hawk Point (Family 19h APU) */
#define UV_SMU_TYPE_STRIX_APU    4U  /* Strix Point / Strix Halo / Krackan (Family 1Ah APU) */

/* SMU firmware status codes */
#define UV_SMU_STATUS_OK                  0x01U
#define UV_SMU_STATUS_FAILED              0xFFU
#define UV_SMU_STATUS_UNKNOWN_CMD         0xFEU
#define UV_SMU_STATUS_CMD_REJECTED_PREREQ 0xFDU
#define UV_SMU_STATUS_CMD_REJECTED_BUSY   0xFCU
#define UV_SMU_STATUS_TIMEOUT             0x31U
#define UV_SMU_STATUS_PCI_FAILED          0x33U

/* CO ioctl flags */
#define UV_CO_FLAG_VERIFY      (1U << 0)
#define UV_CO_FLAG_ALL_CORES   (1U << 1)
#define UV_CO_FLAG_USE_LOGICAL (1U << 2)

/* Curve Shaper ioctl flags */
#define UV_CS_FLAG_VERIFY      (1U << 0)
#define UV_CS_FLAG_RESET_ALL   (1U << 1)

/* PBO ioctl field bitmask */
#define UV_PBO_SET_PPT         (1U << 0)
#define UV_PBO_SET_SLOW        (1U << 1)
#define UV_PBO_SET_TDC         (1U << 2)
#define UV_PBO_SET_EDC         (1U << 3)
#define UV_PBO_SET_TCTL        (1U << 4)
#define UV_PBO_SET_FMAX        (1U << 5)
#define UV_PBO_SET_SCALAR      (1U << 6)

/* Stretch sampling flags */
#define UV_STRETCH_FLAG_IRQ_DISABLED  (1U << 0)
#define UV_STRETCH_FLAG_WITH_LOAD     (1U << 1)
#define UV_STRETCH_FLAG_SNAPSHOT_ONLY (1U << 2)

/* SMCA event flag bits (struct uv_smca_event.flags) */
#define UV_SMCA_FLAG_VAL       (1U << 0)
#define UV_SMCA_FLAG_UC        (1U << 1)
#define UV_SMCA_FLAG_DEFERRED  (1U << 2)
#define UV_SMCA_FLAG_CECC      (1U << 3)
#define UV_SMCA_FLAG_UECC      (1U << 4)
#define UV_SMCA_FLAG_OVERFLOW  (1U << 5)
#define UV_SMCA_FLAG_PCC       (1U << 6)

/* SMCA poll request flag bits (struct uv_smca_req.flags) */
#define UV_SMCA_FLAG_BUFFERED_ONLY (1U << 0)

/* Raw mailbox selector */
#define UV_MBOX_RSMU           1U
#define UV_MBOX_MP1            2U

/* CPPC boost unlock flags */
#define UV_CPPC_FLAG_ALL_CPUS        (1U << 0)
#define UV_CPPC_FLAG_RELAX_MIN_PERF  (1U << 1)

struct uv_hw_info {
	__u32 abi_version;
	__u32 sim_mode;
	__u32 cpuid_eax;
	__u32 family;
	__u32 model;
	__u32 stepping;
	__u32 smu_version;
	__u32 smu_type;
	__u32 arch_gen;          /* 4 = Zen4, 5 = Zen5, 0 = unknown */
	__u32 is_x3d;
	__u32 is_apu;
	__u32 physical_cores;
	__u32 logical_threads;
	__u32 threads_per_core;
	__u32 ccds;
	__s32 co_min;
	__s32 co_max;
	__u32 fmax_mhz;
	__u32 pbo_scalar_x100;
	__u32 expo_active;
	__u32 cs_supported;
	__s32 tctl_mc;           /* millidegrees C */
	__s32 ccd0_mc;
	__s32 ccd1_mc;
	__u8  ccd0_valid;
	__u8  ccd1_valid;
	__u8  prochot;
	__u8  mwaitx_supported;
	char  cpu_name[64];
	char  codename[32];
};

struct uv_core_desc {
	__u32 logical_core;
	__u32 physical_slot;
	__u32 ccd;
	__u32 ccx;
	__u32 os_cpu_primary;
	__u32 os_cpu_sibling;    /* 0xFFFFFFFF if SMT disabled */
	__u32 apic_id_primary;
	__u32 apic_id_sibling;
	__u32 cppc_highest_perf;
	__s32 co_offset;
	__u8  co_valid;
	__u8  online;
	__u16 reserved;
};

struct uv_topology_req {
	__u32 count;
	__u32 reserved;
	struct uv_core_desc cores[UV_MAX_CORES];
};

struct uv_co_req {
	__u32 logical_core;
	__u32 ccd;
	__u32 ccx;
	__u32 physical_slot;
	__s32 offset;
	__s32 readback;
	__u32 smu_status;
	__u32 flags;
};

struct uv_cs_tier {
	__s8  low;
	__s8  med;
	__s8  high;
	__u8  active;
};

struct uv_cs_req {
	__u32 supported;
	__u32 tier_mask;
	__u32 smu_status;
	__u32 flags;
	struct uv_cs_tier tiers[UV_CS_TIERS];
	struct uv_cs_tier readback[UV_CS_TIERS];
};

struct uv_pbo_req {
	__u32 flags;
	__u32 ppt_w;
	__u32 slow_w;
	__u32 tdc_a;
	__u32 edc_a;
	__u32 tctl_c;
	__u32 fmax_mhz;
	__u32 scalar;
	__u32 smu_status;
	__u32 reserved;
};

struct uv_thermal_sample {
	__s32 tctl_mc;
	__s32 ccd0_mc;
	__s32 ccd1_mc;
	__u8  ccd0_valid;
	__u8  ccd1_valid;
	__u8  prochot;
	__u8  reserved;
	__u32 hw_vid_raw;
	__u64 ktime_ns;
};

struct uv_stretch_req {
	__u32 cpu;
	__u32 window_us;
	__u32 flags;
	__u32 status;
	__u64 aperf_delta;
	__u64 mperf_delta;
	__u64 tsc_delta;
	__u64 irperf_delta;
	__u64 elapsed_ns;
	__u32 base_khz;
	__u32 effective_khz;
	__u32 reported_khz;
	__u32 aperf_mperf_ppm;
	__u32 stretch_ppm;
	__u32 reserved;
};

struct uv_mwaitx_req {
	__u32 cpu;
	__u32 min_us;
	__u32 max_us;
	__u32 step_us;
	__u32 iterations;
	__u32 load_iters;
	__u32 cstate_hint;
	__u32 flags;
	__u64 bursts_completed;
	__u64 checksum;
	__u64 expected_checksum;
	__u64 elapsed_ns;
	__u32 used_mwaitx;
	__u32 checksum_ok;
	__u32 smca_errors_during;
	__u32 status;
};

struct uv_smca_event {
	__u32 cpu;
	__u32 bank;
	__u32 hwid;
	__u32 mcatype;
	__u64 status;
	__u64 addr;
	__u64 ipid;
	__u64 synd;
	__u16 error_code;
	__u8  error_code_ext;
	__u8  flags;
	char  bank_name[16];
};

struct uv_smca_req {
	__u32 clear_after_read;
	__u32 inject_test_bank;   /* only active when sim_mode=1 */
	__u32 total_banks_scanned;
	__u32 event_count;
	__u32 uncorrected_count;
	__u32 corrected_count;
	__u32 deferred_count;
	__u32 flags;              /* UV_SMCA_FLAG_BUFFERED_ONLY (zero cross-CPU IPIs) */
	struct uv_smca_event events[UV_MAX_SMCA_EVENTS];
};

struct uv_raw_smu_req {
	__u32 mailbox;
	__u32 msg;
	__u32 args[6];
	__u32 smu_status;
	__u32 reserved;
};

struct uv_cppc_boost_req {
	__u32 cpu;               /* target OS CPU when UV_CPPC_FLAG_ALL_CPUS not set */
	__u32 max_perf;          /* 0 = query only; 1..255 = assert Max_Perf (e.g. 0xFF) */
	__u32 flags;
	__u32 updated_count;     /* number of CPUs whose Max_Perf matched/updated */
	__u32 readback_max_perf; /* readback MSR_AMD_CPPC_REQ[7:0] from first probed CPU */
	__u32 cppc_enabled;      /* 1 if MSR_AMD_CPPC_ENABLE[0] == 1 */
	__u32 status;
	__u32 readback_min_perf; /* readback MSR_AMD_CPPC_REQ[15:8] from first probed CPU */
};

#define UV_IOC_MAGIC          'U'
#define UV_IOC_GET_INFO       _IOR(UV_IOC_MAGIC,  0x01, struct uv_hw_info)
#define UV_IOC_GET_TOPOLOGY   _IOR(UV_IOC_MAGIC,  0x02, struct uv_topology_req)
#define UV_IOC_GET_CO         _IOWR(UV_IOC_MAGIC, 0x03, struct uv_co_req)
#define UV_IOC_SET_CO         _IOWR(UV_IOC_MAGIC, 0x04, struct uv_co_req)
#define UV_IOC_RESET_CO       _IOR(UV_IOC_MAGIC,  0x05, __u32)
#define UV_IOC_GET_CS         _IOR(UV_IOC_MAGIC,  0x06, struct uv_cs_req)
#define UV_IOC_SET_CS         _IOWR(UV_IOC_MAGIC, 0x07, struct uv_cs_req)
#define UV_IOC_SET_PBO        _IOWR(UV_IOC_MAGIC, 0x08, struct uv_pbo_req)
#define UV_IOC_READ_THERMAL   _IOR(UV_IOC_MAGIC,  0x09, struct uv_thermal_sample)
#define UV_IOC_SAMPLE_STRETCH _IOWR(UV_IOC_MAGIC, 0x0A, struct uv_stretch_req)
#define UV_IOC_MWAITX_SWEEP   _IOWR(UV_IOC_MAGIC, 0x0B, struct uv_mwaitx_req)
#define UV_IOC_POLL_SMCA      _IOWR(UV_IOC_MAGIC, 0x0C, struct uv_smca_req)
#define UV_IOC_RAW_SMU        _IOWR(UV_IOC_MAGIC, 0x0D, struct uv_raw_smu_req)
#define UV_IOC_SET_CPPC_BOOST _IOWR(UV_IOC_MAGIC, 0x0E, struct uv_cppc_boost_req)

#endif /* _UNDERVOLTY_SMU_UAPI_H */
