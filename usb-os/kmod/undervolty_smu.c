// SPDX-License-Identifier: GPL-2.0
/*
 * undervolty_smu — Ring-0 AMD AM5 (Zen 4 / Zen 5 / APU) SMU Mailbox,
 * Interrupt-Disabled Micro-Stretch (APERF/MPERF/TSC/IRPERF),
 * Resonant MONITORX/MWAITX Droop Sweep, and AMD SMCA #MC/CMCI Inspector.
 *
 * Designed for Undervolty USB Layer-0 RAM-boot tuning appliance.
 * Includes a safe sim_mode=1 module parameter for automated QEMU / non-AMD CI.
 */

#define pr_fmt(fmt) "undervolty_smu: " fmt

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/init.h>
#include <linux/fs.h>
#include <linux/miscdevice.h>
#include <linux/uaccess.h>
#include <linux/mutex.h>
#include <linux/pci.h>
#include <linux/delay.h>
#include <linux/cpumask.h>
#include <linux/smp.h>
#include <linux/cpufreq.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/slab.h>
#include <linux/string.h>
#include <linux/sched.h>
#include <linux/topology.h>
#include <linux/capability.h>
#include <linux/workqueue.h>
#include <linux/cpu.h>
#include <linux/notifier.h>
#include <linux/spinlock.h>

#include <asm/msr.h>
#include <asm/processor.h>
#include <asm/cpufeature.h>
#include <asm/tsc.h>
#include <asm/apic.h>
#include <asm/irqflags.h>
#include <asm/mwait.h>
#ifdef CONFIG_X86_MCE
#include <asm/mce.h>
#endif
#if defined(__has_include)
#if __has_include(<asm/amd/node.h>)
#include <asm/amd/node.h>
#elif __has_include(<asm/amd_node.h>)
#include <asm/amd_node.h>
#elif __has_include(<asm/amd_nb.h>)
#include <asm/amd_nb.h>
#endif
#else
#include <asm/amd_nb.h>
#endif

#include "undervolty_smu_uapi.h"

/*
 * Kernel-version-portable 64-bit safe MSR helpers:
 * Linux 6.16+/7.0 renamed rdmsrl_safe/wrmsrl_safe to rdmsrq_safe/wrmsrq_safe,
 * while rdmsr_safe()/wrmsr_safe() keep an identical signature across 5.x, 6.x, and 7.0+.
 */
static inline int uv_rdmsr64_safe(u32 msr, u64 *val)
{
	u32 lo = 0, hi = 0;
	int err = rdmsr_safe(msr, &lo, &hi);

	if (err) {
		*val = 0;
		return err;
	}
	*val = ((u64)hi << 32) | lo;
	return 0;
}

static inline int uv_wrmsr64_safe(u32 msr, u64 val)
{
	return wrmsr_safe(msr, (u32)val, (u32)(val >> 32));
}

/* PCI SMN registers on AMD Root Complex (00:00.0) */
#define AMD_PCI_VENDOR_ID        0x1022
#define SMN_ADDR_REG             0x60
#define SMN_DATA_REG             0x64
#define SMU_POLL_LOOPS           16384
#define SMU_TIMEOUT_US           500000

/* Thermal SMN registers (k10temp / ZenStates-Core) */
#define THM_CUR_TEMP_REG         0x00059800U
#define THM_PROCHOT_REG          0x00059804U
#define THM_F19H_GENOA_CCD_BASE  0x00059B00U
#define THM_F19H_CCD_BASE        0x00059B08U
#define THM_TURIN_CCD_BASE       0x000599F0U
#define THM_RANGE_SEL_MASK       BIT(19)
#define THM_TJ_SEL_MASK          (3U << 16)
#define THM_CCD_VALID_MASK       BIT(11)
#define THM_CCD_TEMP_MASK        0x7FFU

/* Hardware die-harvesting SMN fuse registers (ZenStates-Core / SmuCtl parity) */
#define SMN_CCD_FUSE1_ZEN4       0x0005D3BCU
#define SMN_CCD_FUSE2_ZEN4       0x0005D3C0U
#define SMN_CORE_FUSE_RAPHAEL    0x30081CD0U
#define SMN_CORE_FUSE_GRANITE    0x304A03DCU
#define SMN_CORE_FUSE_CCD_STRIDE (1U << 25)
#define SMN_CORE_FUSE_PHOENIX    0x0005D528U
#define SMN_CORE_FUSE_PHX_SHIFT  7U

/* AMD MSRs */
#ifndef MSR_IA32_APERF
#define MSR_IA32_APERF           0x000000E8U
#endif
#ifndef MSR_IA32_MPERF
#define MSR_IA32_MPERF           0x000000E7U
#endif
#ifndef MSR_AMD64_IRPERF
#define MSR_AMD64_IRPERF         0xC00000E9U
#endif
#ifndef MSR_AMD_CPPC_CAP1
#define MSR_AMD_CPPC_CAP1        0xC00102B0U
#endif
#ifndef MSR_AMD_CPPC_ENABLE
#define MSR_AMD_CPPC_ENABLE      0xC00102B1U
#endif
#ifndef MSR_AMD_CPPC_REQ
#define MSR_AMD_CPPC_REQ         0xC00102B3U
#endif
#ifndef MSR_AMD_CPPC_PERF_RANK
#define MSR_AMD_CPPC_PERF_RANK   MSR_AMD_CPPC_REQ
#endif
#ifndef MSR_AMD_HW_PSTATE_STATUS
#define MSR_AMD_HW_PSTATE_STATUS 0xC0010293U
#endif
#ifndef MSR_IA32_MCG_CAP
#define MSR_IA32_MCG_CAP         0x00000179U
#endif
#define UV_MSR_SMCA_BASE         0xC0002000U
#define UV_MSR_MCA_BASE          0x00000400U
#define UV_MAX_MCA_BANKS         64U

/* MCA status bits */
#define UV_MCI_STATUS_VAL        BIT_ULL(63)
#define UV_MCI_STATUS_OVER       BIT_ULL(62)
#define UV_MCI_STATUS_UC         BIT_ULL(61)
#define UV_MCI_STATUS_PCC        BIT_ULL(57)
#define UV_MCI_STATUS_CECC       BIT_ULL(46)
#define UV_MCI_STATUS_UECC       BIT_ULL(45)
#define UV_MCI_STATUS_DEFERRED   BIT_ULL(44)

/* Module parameters */
static bool sim_mode;
module_param(sim_mode, bool, 0444);
MODULE_PARM_DESC(sim_mode, "Enable safe virtual AM5 Zen 5 X3D SMU simulation (for QEMU / non-AMD CI)");

static int sim_cores = 16;
module_param(sim_cores, int, 0444);
MODULE_PARM_DESC(sim_cores, "Number of simulated physical cores when sim_mode=1 (2..64, default 16)");

static bool sim_zen4;
module_param(sim_zen4, bool, 0444);
MODULE_PARM_DESC(sim_zen4, "Simulate Zen 4 instead of Zen 5 when sim_mode=1");

/* SMU mailbox configuration for detected AM5 platform */
struct uv_smu_mbox {
	u32 addr_msg;
	u32 addr_rsp;
	u32 addr_arg;
};

struct uv_smu_ops_cfg {
	u32 smu_type;
	u32 arch_gen;
	bool is_apu;
	bool cs_supported;
	u32 ccd_temp_base;
	u32 vid_smn_addr;
	struct uv_smu_mbox rsmu;
	struct uv_smu_mbox mp1;

	/* RSMU commands */
	u32 msg_get_smu_ver;
	u32 msg_get_co;
	u32 msg_set_co_rsmu;
	u32 msg_set_co_all_rsmu;
	u32 msg_get_cs;
	u32 msg_set_cs;
	u32 msg_set_ppt;
	u32 msg_set_slow;
	u32 msg_set_tdc;
	u32 msg_set_edc;
	u32 msg_set_tctl;
	u32 msg_get_fmax;
	u32 msg_set_fmax;
	u32 msg_get_scalar;
	u32 msg_set_scalar;
	u32 msg_get_expo;
	u32 msg_get_perf_data;

	/* MP1 commands (fallback for PBO limits & primary for CO) */
	u32 msg_set_co_mp1;
	u32 msg_set_co_all_mp1;
	u32 msg_set_ppt_mp1;
	u32 msg_set_slow_mp1;
	u32 msg_set_tdc_mp1;
	u32 msg_set_edc_mp1;
	u32 msg_set_tctl_mp1;
	u32 msg_set_scalar_mp1;
};

/* Driver state */
struct uv_driver_ctx {
	struct mutex lock;
	struct pci_dev *nb_dev;
	struct uv_smu_ops_cfg cfg;
	bool hw_ready;
	bool sim_active;
	bool is_x3d;
	bool mwaitx_supported;
	u32 cpuid_eax;
	u32 smu_version;
	u32 ccds;
	u32 threads_per_core;
	char cpu_name[64];
	char codename[32];

	u32 core_count;
	struct uv_core_desc cores[UV_MAX_CORES];

	/* Simulated hardware registers when sim_active == true */
	s32 sim_co[UV_MAX_CORES];
	struct uv_cs_tier sim_cs[UV_CS_TIERS];
	u32 sim_fmax_mhz;
	u32 sim_ppt_w;
	u32 sim_tdc_a;
	u32 sim_edc_a;
	u32 sim_tctl_c;
	u32 sim_scalar_x100;
	u32 sim_injected_smca_bank;
	u32 sim_cppc_max_perf;
	u32 sim_cppc_min_perf;

	/* IRQ-safe ring buffer of MCE events captured via mce_register_decode_chain() */
	spinlock_t mce_ring_lock;
	struct uv_smca_event mce_ring[UV_MAX_SMCA_EVENTS];
	u32 mce_ring_head;
	u32 mce_ring_count;
	u64 mce_ring_seq;
	bool mce_nb_registered;
};

static struct uv_driver_ctx *g_ctx;

/* --------------------------------------------------------------------------
 * Low-level SMN & SMU mailbox helpers (caller holds g_ctx->lock)
 * -------------------------------------------------------------------------- */

static int smn_read_locked(struct uv_driver_ctx *ctx, u32 addr, u32 *val)
{
	int err;

	/* Prefer kernel-synchronized amd_smn_read() so we never race k10temp/amd_nb on PCI 0x60/0x64 */
	err = amd_smn_read(0, addr, val);
	if (err == 0)
		return 0;
	if (err != -ENODEV)
		return err;

	if (!ctx->nb_dev)
		return -ENODEV;

	err = pci_write_config_dword(ctx->nb_dev, SMN_ADDR_REG, addr);
	if (err)
		return err;

	return pci_read_config_dword(ctx->nb_dev, SMN_DATA_REG, val);
}

static int smn_write_locked(struct uv_driver_ctx *ctx, u32 addr, u32 val)
{
	int err;

	/* Prefer kernel-synchronized amd_smn_write() so we never race k10temp/amd_nb on PCI 0x60/0x64 */
	err = amd_smn_write(0, addr, val);
	if (err == 0)
		return 0;
	if (err != -ENODEV)
		return err;

	if (!ctx->nb_dev)
		return -ENODEV;

	err = pci_write_config_dword(ctx->nb_dev, SMN_ADDR_REG, addr);
	if (err)
		return err;

	return pci_write_config_dword(ctx->nb_dev, SMN_DATA_REG, val);
}

/*
 * Decode IEEE-754 single-precision float returned by SMU GetPBOScalar (RSMU 0x6D)
 * into integer x100 fixed point (e.g., 0x3F800000 -> 100, 0x41200000 -> 1000)
 * without touching FPU registers in kernel space.
 */
static u32 decode_pbo_scalar_x100(u32 raw)
{
	u32 sign = (raw >> 31) & 1U;
	int exp = (int)((raw >> 23) & 0xFFU) - 127;
	u64 mant;

	/* Some firmwares or sim mode may already provide x100 integer (100..1000) */
	if (raw >= 50U && raw <= 2000U)
		return raw;
	if (sign || exp < -7 || exp > 10)
		return 100U;

	mant = (1ULL << 23) | (u64)(raw & 0x7FFFFFU);
	if (exp >= 0) {
		u64 scaled = (mant * 100ULL) << exp;
		return (u32)((scaled + (1ULL << 22)) >> 23);
	} else {
		int shift = 23 - exp;
		u64 scaled = mant * 100ULL;
		return (u32)((scaled + (1ULL << (shift - 1))) >> shift);
	}
}

static int smu_wait_done_locked(struct uv_driver_ctx *ctx,
				const struct uv_smu_mbox *mb, u32 *rsp_out)
{
	ktime_t deadline = ktime_add_us(ktime_get(), SMU_TIMEOUT_US);
	u32 rsp = 0;
	int i, err;

	for (i = 0; i < SMU_POLL_LOOPS; i++) {
		err = smn_read_locked(ctx, mb->addr_rsp, &rsp);
		if (err)
			return -EIO;
		if (rsp != 0) {
			if (rsp_out)
				*rsp_out = rsp;
			return 0;
		}
		if (ktime_after(ktime_get(), deadline))
			break;
		udelay(30);
	}

	return -ETIMEDOUT;
}

static u32 smu_send_cmd_locked(struct uv_driver_ctx *ctx,
			       const struct uv_smu_mbox *mb,
			       u32 msg, u32 args[6])
{
	u32 rsp = 0;
	int i;

	if (!mb || !mb->addr_msg || !mb->addr_rsp || !mb->addr_arg || !msg)
		return UV_SMU_STATUS_UNKNOWN_CMD;

	if (smu_wait_done_locked(ctx, mb, &rsp) != 0)
		return UV_SMU_STATUS_TIMEOUT;

	if (smn_write_locked(ctx, mb->addr_rsp, 0) != 0)
		return UV_SMU_STATUS_PCI_FAILED;

	for (i = 0; i < 6; i++) {
		if (smn_write_locked(ctx, mb->addr_arg + (u32)(i * 4), args[i]) != 0)
			return UV_SMU_STATUS_PCI_FAILED;
	}

	if (smn_write_locked(ctx, mb->addr_msg, msg) != 0)
		return UV_SMU_STATUS_PCI_FAILED;

	if (smu_wait_done_locked(ctx, mb, &rsp) != 0)
		return UV_SMU_STATUS_TIMEOUT;

	if (rsp == UV_SMU_STATUS_OK) {
		for (i = 0; i < 6; i++) {
			if (smn_read_locked(ctx, mb->addr_arg + (u32)(i * 4), &args[i]) != 0)
				return UV_SMU_STATUS_PCI_FAILED;
		}
	} else {
		memset(args, 0, sizeof(u32) * 6);
	}

	return rsp;
}

static inline u32 make_core_mask(u32 slot, u32 ccd, u32 ccx)
{
	/* Zen 3/4/5 (Family >= 19h): [31:28]=ccd, [23:20]=(slot % 8) */
	(void)ccx;
	return ((ccd & 0xFU) << 28) | ((slot % 8U) << 20);
}

static inline u32 make_psm_margin_arg(s32 margin)
{
	if (margin < -50)
		margin = -50;
	if (margin > 50)
		margin = 50;
	return (u32)((margin < 0 ? 0x100000 : 0) + margin) & 0xFFFFU;
}

static inline s32 decode_psm_margin(u32 raw)
{
	s32 v = (s32)raw;

	if (v > 32767 && v <= 65535)
		v -= 65536;
	return v;
}

/* --------------------------------------------------------------------------
 * Platform detection & SMU mailbox tables (Zen 4, Zen 5, Phoenix, Strix)
 * -------------------------------------------------------------------------- */

static void detect_smu_platform(struct uv_driver_ctx *ctx)
{
	struct cpuinfo_x86 *c = &boot_cpu_data;
	struct uv_smu_ops_cfg *cfg = &ctx->cfg;
	u32 eax = 0, ebx = 0, ecx = 0, edx = 0;

	memset(cfg, 0, sizeof(*cfg));
	cpuid(1, &eax, &ebx, &ecx, &edx);
	ctx->cpuid_eax = eax;
	strscpy(ctx->cpu_name, c->x86_model_id, sizeof(ctx->cpu_name));
	ctx->is_x3d = (strstr(ctx->cpu_name, "X3D") != NULL ||
		       strstr(ctx->cpu_name, "x3d") != NULL);

	/* Check MWAITX support: CPUID 0x80000001 ECX[29] */
	cpuid(0x80000000U, &eax, &ebx, &ecx, &edx);
	if (eax >= 0x80000001U) {
		cpuid(0x80000001U, &eax, &ebx, &ecx, &edx);
		ctx->mwaitx_supported = !!(ecx & BIT(29));
	}

	if (sim_mode) {
		ctx->sim_active = true;
		ctx->hw_ready = true;
		ctx->is_x3d = true;
		cfg->smu_type = sim_zen4 ? UV_SMU_TYPE_ZEN4_CPU : UV_SMU_TYPE_ZEN5_CPU;
		cfg->arch_gen = sim_zen4 ? 4U : 5U;
		cfg->is_apu = false;
		cfg->cs_supported = !sim_zen4;
		ctx->cpuid_eax = sim_zen4 ? 0x00A60F12U : 0x00B40F40U;
		ctx->smu_version = sim_zen4 ? 0x004C5000U : 0x00625000U;
		strscpy(ctx->codename, sim_zen4 ? "Raphael" : "GraniteRidge", sizeof(ctx->codename));
		snprintf(ctx->cpu_name, sizeof(ctx->cpu_name),
			 sim_zen4 ? "AMD Ryzen 9 7950X3D %d-Core [SIM]"
				  : "AMD Ryzen 9 9950X3D %d-Core [SIM]",
			 clamp_val(sim_cores, 2, (int)UV_MAX_CORES));
		ctx->sim_fmax_mhz = sim_zen4 ? 5750U : 5950U;
		ctx->sim_ppt_w = 200U;
		ctx->sim_tdc_a = 160U;
		ctx->sim_edc_a = 225U;
		ctx->sim_tctl_c = sim_zen4 ? 89U : 95U;
		ctx->sim_scalar_x100 = 100U;
		ctx->sim_cppc_max_perf = 236U;
		ctx->sim_cppc_min_perf = 236U;
		return;
	}

	if (c->x86_vendor != X86_VENDOR_AMD) {
		strscpy(ctx->codename, "NonAMD", sizeof(ctx->codename));
		return;
	}

	if (c->x86 == 0x19) {
		switch (c->x86_model) {
		case 0x61: /* Raphael / Dragon Range */
		case 0x11: /* Genoa */
		case 0x18: /* Storm Peak */
		case 0xA0: /* Bergamo */
			cfg->smu_type = UV_SMU_TYPE_ZEN4_CPU;
			cfg->arch_gen = 4U;
			cfg->is_apu = false;
			cfg->cs_supported = false;
			cfg->ccd_temp_base = (c->x86_model == 0x61) ? THM_F19H_CCD_BASE : THM_F19H_GENOA_CCD_BASE;
			cfg->vid_smn_addr = 0x73014U;
			strscpy(ctx->codename, (c->x86_model == 0x61) ? "Raphael" : "Genoa", sizeof(ctx->codename));
			break;
		case 0x74: /* Phoenix / Hawk Point */
		case 0x75:
		case 0x78: /* Phoenix2 */
		case 0x7C: /* Hawk Point */
			cfg->smu_type = UV_SMU_TYPE_PHOENIX_APU;
			cfg->arch_gen = 4U;
			cfg->is_apu = true;
			cfg->cs_supported = false;
			cfg->ccd_temp_base = THM_F19H_CCD_BASE;
			cfg->vid_smn_addr = 0x6F05CU;
			strscpy(ctx->codename, "Phoenix", sizeof(ctx->codename));
			break;
		default:
			strscpy(ctx->codename, "UnsupportedF19h", sizeof(ctx->codename));
			return;
		}
	} else if (c->x86 == 0x1A) {
		switch (c->x86_model) {
		case 0x44: /* Granite Ridge / Fire Range (Ryzen 9000 AM5) */
		case 0x02: /* Turin */
		case 0x08: /* Shimada Peak */
		case 0x11: /* TurinD */
			cfg->smu_type = UV_SMU_TYPE_ZEN5_CPU;
			cfg->arch_gen = 5U;
			cfg->is_apu = false;
			cfg->cs_supported = true;
			cfg->ccd_temp_base = (c->x86_model <= 0x1F) ? THM_TURIN_CCD_BASE : THM_F19H_CCD_BASE;
			cfg->vid_smn_addr = 0x73014U;
			strscpy(ctx->codename, (c->x86_model == 0x44) ? "GraniteRidge" : "Turin",
				sizeof(ctx->codename));
			break;
		case 0x20: /* Strix Point */
		case 0x24:
		case 0x60: /* Krackan Point */
		case 0x68:
		case 0x70: /* Strix Halo */
			cfg->smu_type = UV_SMU_TYPE_STRIX_APU;
			cfg->arch_gen = 5U;
			cfg->is_apu = true;
			cfg->cs_supported = false;
			cfg->ccd_temp_base = THM_F19H_CCD_BASE;
			cfg->vid_smn_addr = 0x6F05CU;
			strscpy(ctx->codename, "StrixPoint", sizeof(ctx->codename));
			break;
		default:
			strscpy(ctx->codename, "UnsupportedF1Ah", sizeof(ctx->codename));
			return;
		}
	} else {
		strscpy(ctx->codename, "Unsupported", sizeof(ctx->codename));
		return;
	}

	/* Populate exact AM5 SMU mailbox addresses and command opcodes */
	if (cfg->smu_type == UV_SMU_TYPE_ZEN4_CPU || cfg->smu_type == UV_SMU_TYPE_ZEN5_CPU) {
		cfg->rsmu.addr_msg = 0x03B10524U;
		cfg->rsmu.addr_rsp = 0x03B10570U;
		cfg->rsmu.addr_arg = 0x03B10A40U;

		cfg->mp1.addr_msg  = 0x03B10530U;
		cfg->mp1.addr_rsp  = 0x03B1057CU;
		cfg->mp1.addr_arg  = 0x03B109C4U;

		cfg->msg_get_smu_ver     = 0x02U;
		cfg->msg_set_co_rsmu     = 0x06U;
		cfg->msg_set_co_all_rsmu = 0x07U;
		cfg->msg_get_co          = 0xD5U;
		cfg->msg_set_cs          = 0xA6U;
		cfg->msg_get_cs          = 0x84U;
		cfg->msg_set_ppt         = 0x56U;
		cfg->msg_set_slow        = 0xCBU;
		cfg->msg_set_tdc         = 0x57U;
		cfg->msg_set_edc         = 0x58U;
		cfg->msg_set_tctl        = 0x59U;
		cfg->msg_set_scalar      = 0x5BU;
		cfg->msg_get_scalar      = 0x6DU;
		cfg->msg_get_fmax        = 0x6EU;
		cfg->msg_set_fmax        = 0x70U;
		cfg->msg_get_expo        = 0x35U;
		cfg->msg_get_perf_data   = 0x5CU;

		cfg->msg_set_co_mp1      = 0x35U;
		cfg->msg_set_co_all_mp1  = 0x36U;
		cfg->msg_set_ppt_mp1     = 0x3EU;
		cfg->msg_set_slow_mp1    = 0x5FU;
		cfg->msg_set_tdc_mp1     = 0x3CU;
		cfg->msg_set_edc_mp1     = 0x3DU;
		cfg->msg_set_tctl_mp1    = 0x3FU;
		cfg->msg_set_scalar_mp1  = 0x2FU;
	} else if (cfg->smu_type == UV_SMU_TYPE_PHOENIX_APU || cfg->smu_type == UV_SMU_TYPE_STRIX_APU) {
		cfg->rsmu.addr_msg = 0x03B10A20U;
		cfg->rsmu.addr_rsp = 0x03B10A80U;
		cfg->rsmu.addr_arg = 0x03B10A88U;

		if (cfg->smu_type == UV_SMU_TYPE_STRIX_APU) {
			cfg->mp1.addr_msg = 0x03B10928U;
			cfg->mp1.addr_rsp = 0x03B10978U;
			cfg->mp1.addr_arg = 0x03B10998U;
			cfg->msg_get_co   = 0xAFU;
		} else {
			cfg->mp1.addr_msg = 0x03B10528U;
			cfg->mp1.addr_rsp = 0x03B10578U;
			cfg->mp1.addr_arg = 0x03B10998U;
			cfg->msg_get_co   = 0xE1U;
		}

		cfg->msg_get_smu_ver     = 0x02U;
		cfg->msg_set_co_rsmu     = 0x53U;
		cfg->msg_set_co_all_rsmu = 0x5DU;
		cfg->msg_set_ppt         = 0x32U;
		cfg->msg_set_slow        = 0x33U;
		cfg->msg_set_tdc         = 0x38U;
		cfg->msg_set_edc         = 0x3AU;
		cfg->msg_set_tctl        = 0x37U;
		cfg->msg_set_scalar      = 0x3EU;
		cfg->msg_get_scalar      = 0x0FU;
		cfg->msg_get_fmax        = 0x42U;
		cfg->msg_set_fmax        = 0x47U;
		cfg->msg_get_expo        = 0xDBU;

		cfg->msg_set_co_mp1      = 0x4BU;
		cfg->msg_set_co_all_mp1  = 0x4CU;
		cfg->msg_set_ppt_mp1     = 0x15U;
		cfg->msg_set_slow_mp1    = 0x16U;
		cfg->msg_set_tdc_mp1     = 0x1AU;
		cfg->msg_set_edc_mp1     = 0x1CU;
		cfg->msg_set_tctl_mp1    = 0x19U;
		cfg->msg_set_scalar_mp1  = 0x63U;
	}
}

/* --------------------------------------------------------------------------
 * Per-CPU Ring-0 probes (APIC ID, CPPC perf rank, stretch, MWAITX, SMCA)
 * -------------------------------------------------------------------------- */

struct uv_cpu_probe_out {
	u32 apic_id;
	u32 cppc_b3;
	u32 cppc_cap1_hi;
};

static void probe_cpu_id_fn(void *info)
{
	struct uv_cpu_probe_out *out = info;
	u32 eax = 0, ebx = 0, ecx = 0, edx = 0;
	u64 val_b3 = 0, cppc = 0;

	/* Prefer x2APIC Extended Leaf 0x8000001E on AMD, then leaf 0x0B, then 0x01 */
	cpuid(0x80000000U, &eax, &ebx, &ecx, &edx);
	if (eax >= 0x8000001EU) {
		cpuid(0x8000001EU, &eax, &ebx, &ecx, &edx);
		out->apic_id = eax;
	} else {
		cpuid_count(0x0B, 0, &eax, &ebx, &ecx, &edx);
		if ((ebx & 0xFFFFU) != 0) {
			out->apic_id = edx;
		} else {
			cpuid(1, &eax, &ebx, &ecx, &edx);
			out->apic_id = (ebx >> 24) & 0xFFU;
		}
	}

	/* AMD SMU per-core CPPC performance rank MSR (0xC00102B3[7:0]) */
	if (uv_rdmsr64_safe(MSR_AMD_CPPC_PERF_RANK, &val_b3) == 0)
		out->cppc_b3 = (u32)(val_b3 & 0xFFULL);
	else
		out->cppc_b3 = 0;

	/* AMD CPPC_CAP1 (0xC00102B0): HighestPerformance is bits [31:24] (bits [7:0] is LowestPerformance) */
	if (uv_rdmsr64_safe(MSR_AMD_CPPC_CAP1, &cppc) == 0)
		out->cppc_cap1_hi = (u32)((cppc >> 24) & 0xFFULL);
	else
		out->cppc_cap1_hi = 0;
}

static int smu_read_co_locked(struct uv_driver_ctx *ctx,
			      u32 ccd, u32 ccx, u32 slot,
			      s32 *val_out, u32 *status_out)
{
	u32 args[6] = { 0 };
	u32 st;

	if (ctx->sim_active) {
		u32 idx = 0, i;

		for (i = 0; i < ctx->core_count; i++) {
			if (ctx->cores[i].ccd == ccd && ctx->cores[i].physical_slot == slot) {
				idx = i;
				break;
			}
		}
		if (idx >= UV_MAX_CORES)
			return -EINVAL;
		*val_out = ctx->sim_co[idx];
		if (status_out)
			*status_out = UV_SMU_STATUS_OK;
		return 0;
	}

	args[0] = ctx->cfg.is_apu ? slot : make_core_mask(slot, ccd, ccx);
	st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, ctx->cfg.msg_get_co, args);
	if (status_out)
		*status_out = st;
	if (st != UV_SMU_STATUS_OK)
		return -EIO;

	*val_out = decode_psm_margin(args[0]);
	return 0;
}

static int smu_write_co_locked(struct uv_driver_ctx *ctx,
			       u32 ccd, u32 ccx, u32 slot,
			       s32 offset, u32 *status_out)
{
	u32 args[6] = { 0 };
	u32 st;

	if (offset < -50 || offset > 50)
		return -EINVAL;

	if (ctx->sim_active) {
		u32 i;

		for (i = 0; i < ctx->core_count; i++) {
			if (ctx->cores[i].ccd == ccd && ctx->cores[i].physical_slot == slot) {
				ctx->sim_co[i] = offset;
				ctx->cores[i].co_offset = offset;
				ctx->cores[i].co_valid = 1;
				if (status_out)
					*status_out = UV_SMU_STATUS_OK;
				return 0;
			}
		}
		return -EINVAL;
	}

	args[0] = (make_core_mask(slot, ccd, ccx) & 0xFFF00000U) | make_psm_margin_arg(offset);
	if (ctx->cfg.msg_set_co_mp1) {
		st = smu_send_cmd_locked(ctx, &ctx->cfg.mp1, ctx->cfg.msg_set_co_mp1, args);
		if (st != UV_SMU_STATUS_OK && ctx->cfg.msg_set_co_rsmu) {
			memset(args, 0, sizeof(args));
			args[0] = (make_core_mask(slot, ccd, ccx) & 0xFFF00000U) |
				  make_psm_margin_arg(offset);
			st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						 ctx->cfg.msg_set_co_rsmu, args);
		}
	} else {
		st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, ctx->cfg.msg_set_co_rsmu, args);
	}

	if (status_out)
		*status_out = st;
	if (st == UV_SMU_STATUS_OK) {
		u32 i;

		for (i = 0; i < ctx->core_count; i++) {
			if (ctx->cores[i].ccd == ccd && ctx->cores[i].physical_slot == slot) {
				ctx->cores[i].co_offset = offset;
				ctx->cores[i].co_valid = 1;
				break;
			}
		}
		return 0;
	}
	return -EIO;
}

static int smu_write_co_all_locked(struct uv_driver_ctx *ctx, s32 offset, u32 *status_out)
{
	u32 args[6] = { 0 };
	u32 st;

	if (offset < -50 || offset > 50)
		return -EINVAL;

	if (ctx->sim_active) {
		u32 i;

		for (i = 0; i < ctx->core_count; i++) {
			ctx->sim_co[i] = offset;
			ctx->cores[i].co_offset = offset;
			ctx->cores[i].co_valid = 1;
		}
		if (status_out)
			*status_out = UV_SMU_STATUS_OK;
		return 0;
	}

	args[0] = make_psm_margin_arg(offset);
	if (ctx->cfg.msg_set_co_all_mp1) {
		st = smu_send_cmd_locked(ctx, &ctx->cfg.mp1, ctx->cfg.msg_set_co_all_mp1, args);
		if (st != UV_SMU_STATUS_OK && ctx->cfg.msg_set_co_all_rsmu) {
			memset(args, 0, sizeof(args));
			args[0] = make_psm_margin_arg(offset);
			st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						 ctx->cfg.msg_set_co_all_rsmu, args);
		}
	} else {
		st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, ctx->cfg.msg_set_co_all_rsmu, args);
	}

	if (status_out)
		*status_out = st;
	if (st == UV_SMU_STATUS_OK) {
		u32 i;

		for (i = 0; i < ctx->core_count; i++) {
			ctx->cores[i].co_offset = offset;
			ctx->cores[i].co_valid = 1;
		}
		return 0;
	}
	return -EIO;
}

static void build_topology_locked(struct uv_driver_ctx *ctx)
{
	u32 i;

	memset(ctx->cores, 0, sizeof(ctx->cores));
	ctx->core_count = 0;

	if (ctx->sim_active) {
		u32 n = (u32)clamp_val(sim_cores, 2, (int)UV_MAX_CORES);
		u32 ccds = (n > 8) ? 2U : 1U;
		u32 per_ccd = (ccds > 1) ? DIV_ROUND_UP(n, 2U) : n;
		u32 online_cpus = num_online_cpus();

		ctx->core_count = n;
		ctx->ccds = ccds;
		ctx->threads_per_core = 2U;

		for (i = 0; i < n; i++) {
			struct uv_core_desc *cd = &ctx->cores[i];
			u32 ccd = (ccds > 1 && i >= per_ccd) ? 1U : 0U;
			u32 slot = (ccd == 0) ? i : (i - per_ccd);

			cd->logical_core = i;
			cd->ccd = ccd;
			cd->ccx = ccd;
			cd->physical_slot = slot;
			cd->os_cpu_primary = (online_cpus > 0) ? (i % online_cpus) : 0U;
			cd->os_cpu_sibling = (online_cpus > n) ? ((i + n) % online_cpus) : 0xFFFFFFFFU;
			cd->apic_id_primary = (ccds > 1) ? (ccd * 16U + slot * 2U) : (i * 2U);
			cd->apic_id_sibling = cd->apic_id_primary + 1U;
			/* Realistic Zen 5 Dual-CCD CPPC ranking: CCD1 freq cores rank slightly higher */
			cd->cppc_highest_perf = (ccd == 1) ? (216U - slot * 4U) : (196U - slot * 4U);
			cd->co_offset = ctx->sim_co[i];
			cd->co_valid = 1;
			cd->online = 1;
		}
		return;
	}

	/*
	 * Real AM5 hardware topology discovery:
	 * 1. Enumerate distinct physical cores from online OS CPUs via SMT sibling masks.
	 * 2. Query x2APIC ID and AMD CPPC highest_perf directly on each core via IPI.
	 * 3. Probe active physical SMU slots (ccd 0..7, slot 0..7) via GetDldoPsmMargin
	 *    so factory-fused disabled cores (e.g. 6C/12C AM5 dies) map 1:1 to exact SMU masks.
	 */
	{
		cpumask_var_t visited;
		int cpu;
		u32 probed_ccd[UV_MAX_CORES];
		u32 probed_slot[UV_MAX_CORES];
		u8 raw_b3[UV_MAX_CORES] = { 0 };
		u8 raw_cap1_hi[UV_MAX_CORES] = { 0 };
		u8 smu_perf[UV_MAX_CORES] = { 0 };
		u32 probed_cnt = 0;
		u32 distinct_ccd_mask = 0;

		if (!alloc_cpumask_var(&visited, GFP_KERNEL))
			return;
		cpumask_clear(visited);

		cpus_read_lock();
		for_each_online_cpu(cpu) {
			const struct cpumask *sibs;
			struct uv_core_desc *cd;
			struct uv_cpu_probe_out probe = { 0 };
			int sib;

			if (cpumask_test_cpu(cpu, visited))
				continue;
			if (ctx->core_count >= UV_MAX_CORES)
				break;

			cd = &ctx->cores[ctx->core_count];
			cd->logical_core = ctx->core_count;
			cd->os_cpu_primary = (u32)cpu;
			cd->os_cpu_sibling = 0xFFFFFFFFU;
			cd->online = 1;

			sibs = topology_sibling_cpumask(cpu);
			if (sibs) {
				for_each_cpu(sib, sibs) {
					cpumask_set_cpu(sib, visited);
					if (sib != cpu && cd->os_cpu_sibling == 0xFFFFFFFFU)
						cd->os_cpu_sibling = (u32)sib;
				}
			} else {
				cpumask_set_cpu(cpu, visited);
			}

			if (smp_call_function_single(cpu, probe_cpu_id_fn, &probe, 1) == 0) {
				cd->apic_id_primary = probe.apic_id;
				raw_b3[ctx->core_count] = (u8)probe.cppc_b3;
				raw_cap1_hi[ctx->core_count] = (u8)probe.cppc_cap1_hi;
			}
			if (cd->os_cpu_sibling != 0xFFFFFFFFU) {
				struct uv_cpu_probe_out s_probe = { 0 };

				if (smp_call_function_single((int)cd->os_cpu_sibling,
							     probe_cpu_id_fn, &s_probe, 1) == 0)
					cd->apic_id_sibling = s_probe.apic_id;
			}
			ctx->core_count++;
		}
		cpus_read_unlock();
		free_cpumask_var(visited);

		/*
		 * Resolve per-core CPPC HighestPerformance rank across all AM5 firmware modes:
		 * 1. MSR_AMD_CPPC_CAP1[31:24] (0xC00102B0 — architectural read-only HighestPerformance;
		 *    stays accurate even after MSR_AMD_CPPC_REQ.Max_Perf = 0xFF boost unlock!)
		 * 2. MSR_AMD_CPPC_REQ[7:0] (0xC00102B3 — only if varying and not unlocked to 0xFF)
		 * 3. RSMU 0x5C GetPerformanceData (args[0] = core index)
		 * 4. Fallback to per-core CPPC_CAP1[31:24] (or 0xC00102B3 if CAP1 is zero)
		 */
		if (ctx->core_count > 0U) {
			u32 min_b3 = 0xFFU, max_b3 = 0U;
			u32 min_cap1 = 0xFFU, max_cap1 = 0U;
			bool resolved = false;

			for (i = 0; i < ctx->core_count; i++) {
				if (raw_b3[i] < min_b3)
					min_b3 = raw_b3[i];
				if (raw_b3[i] > max_b3)
					max_b3 = raw_b3[i];
				if (raw_cap1_hi[i] < min_cap1)
					min_cap1 = raw_cap1_hi[i];
				if (raw_cap1_hi[i] > max_cap1)
					max_cap1 = raw_cap1_hi[i];
			}

			if (ctx->core_count > 1U && max_cap1 > min_cap1 && min_cap1 > 0U) {
				for (i = 0; i < ctx->core_count; i++)
					ctx->cores[i].cppc_highest_perf = raw_cap1_hi[i];
				resolved = true;
			} else if (ctx->core_count > 1U && max_b3 > min_b3 && min_b3 > 0U && max_b3 < 0xFFU) {
				for (i = 0; i < ctx->core_count; i++)
					ctx->cores[i].cppc_highest_perf = raw_b3[i];
				resolved = true;
			} else if (ctx->hw_ready && ctx->cfg.msg_get_perf_data) {
				u32 min_smu = 0xFFU, max_smu = 0U;
				bool all_ok = true;

				for (i = 0; i < ctx->core_count; i++) {
					u32 args[6] = { 0 };
					u32 st;

					args[0] = i;
					st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
								 ctx->cfg.msg_get_perf_data, args);
					if (st != UV_SMU_STATUS_OK) {
						all_ok = false;
						break;
					}
					smu_perf[i] = (u8)(args[0] & 0xFFU);
					if (smu_perf[i] < min_smu)
						min_smu = smu_perf[i];
					if (smu_perf[i] > max_smu)
						max_smu = smu_perf[i];
				}
				if (all_ok &&
				    ((ctx->core_count > 1U && max_smu > min_smu && min_smu > 0U) ||
				     max_smu > max_cap1)) {
					for (i = 0; i < ctx->core_count; i++)
						ctx->cores[i].cppc_highest_perf = smu_perf[i];
					resolved = true;
				}
			}

			if (!resolved) {
				for (i = 0; i < ctx->core_count; i++)
					ctx->cores[i].cppc_highest_perf =
						raw_cap1_hi[i] ? raw_cap1_hi[i] : raw_b3[i];
			}
		}

		ctx->threads_per_core = (ctx->core_count > 0 &&
					 ctx->cores[0].os_cpu_sibling != 0xFFFFFFFFU) ? 2U : 1U;

		/*
		 * Step 3a: Read hardware SMN die-harvesting fuses (ccdEnableMap + coreDisableMap)
		 * matching ZenStates-Core / SmuCtl so 6C/12C harvested AM5 SKUs map 1:1 to exact
		 * physical wafer slots even if firmware RSMU GetPsmMargin behaves inconsistently.
		 */
		if (ctx->hw_ready) {
			u32 fuse_ccd_enable_map = 0;
			u32 fuse_cnt = 0;
			u32 fuse_ccd_mask = 0;
			u32 phys_ccd, slot;

			if (!ctx->cfg.is_apu &&
			    (ctx->cfg.arch_gen == 4U || ctx->cfg.arch_gen == 5U)) {
				u32 ccds_present = 0, ccds_down = 0;
				u32 core_fuse_base = (ctx->cfg.arch_gen == 5U)
					? SMN_CORE_FUSE_GRANITE
					: SMN_CORE_FUSE_RAPHAEL;

				if (smn_read_locked(ctx, SMN_CCD_FUSE1_ZEN4, &ccds_present) == 0 &&
				    smn_read_locked(ctx, SMN_CCD_FUSE2_ZEN4, &ccds_down) == 0 &&
				    ccds_present != 0U && ccds_present != 0xFFFFFFFFU) {
					u32 down = ((ccds_present >> 30) & 0x3U) |
						   ((ccds_down & 0x3FU) << 2);
					fuse_ccd_enable_map = ((ccds_present >> 22) & 0x3U) & ~down;
				}

				if (fuse_ccd_enable_map != 0U) {
					bool read_ok = true;

					for (phys_ccd = 0; phys_ccd < 8U && fuse_cnt < UV_MAX_CORES; phys_ccd++) {
						u32 fuse_val = 0, dis_mask;

						if (!(fuse_ccd_enable_map & BIT(phys_ccd)))
							continue;
						if (smn_read_locked(ctx,
								    core_fuse_base + (phys_ccd * SMN_CORE_FUSE_CCD_STRIDE),
								    &fuse_val) != 0 ||
						    fuse_val == 0xFFFFFFFFU) {
							read_ok = false;
							break;
						}
						dis_mask = fuse_val & 0xFFU;
						for (slot = 0; slot < 8U && fuse_cnt < UV_MAX_CORES; slot++) {
							if (((~dis_mask) >> slot) & 1U) {
								probed_ccd[fuse_cnt] = phys_ccd;
								probed_slot[fuse_cnt] = slot;
								fuse_cnt++;
								fuse_ccd_mask |= BIT(phys_ccd);
							}
						}
					}
					if (read_ok && fuse_cnt == ctx->core_count) {
						probed_cnt = fuse_cnt;
						distinct_ccd_mask = fuse_ccd_mask;
					}
				}
			} else if (ctx->cfg.is_apu && ctx->cfg.arch_gen == 4U && ctx->core_count <= 8U) {
				u32 fuse_val = 0;

				if (smn_read_locked(ctx, SMN_CORE_FUSE_PHOENIX, &fuse_val) == 0 &&
				    fuse_val != 0xFFFFFFFFU) {
					u32 dis_mask = (fuse_val >> SMN_CORE_FUSE_PHX_SHIFT) & 0xFFU;

					for (slot = 0; slot < 8U && fuse_cnt < UV_MAX_CORES; slot++) {
						if (((~dis_mask) >> slot) & 1U) {
							probed_ccd[fuse_cnt] = 0U;
							probed_slot[fuse_cnt] = slot;
							fuse_cnt++;
							fuse_ccd_mask |= BIT(0);
						}
					}
					if (fuse_cnt == ctx->core_count) {
						probed_cnt = fuse_cnt;
						distinct_ccd_mask = fuse_ccd_mask;
					}
				}
			}

			/* Step 3b: Fallback hardware SMU slot probe when SMN fuses unavailable or mismatched */
			if (probed_cnt != ctx->core_count && ctx->cfg.msg_get_co) {
				u32 ccd;
				u32 max_ccds = 2U;

				probed_cnt = 0;
				distinct_ccd_mask = 0;
				if (ctx->core_count > 16U)
					max_ccds = 8U;
				else if (ctx->cfg.is_apu && ctx->core_count <= 8U)
					max_ccds = 1U;

				for (ccd = 0; ccd < max_ccds && probed_cnt < UV_MAX_CORES; ccd++) {
					if (fuse_ccd_enable_map != 0U && !(fuse_ccd_enable_map & BIT(ccd)))
						continue;
					for (slot = 0; slot < 8U && probed_cnt < UV_MAX_CORES; slot++) {
						s32 dummy_co = 0;
						u32 st = 0;

						if (smu_read_co_locked(ctx, ccd, 0, slot, &dummy_co, &st) == 0) {
							probed_ccd[probed_cnt] = ccd;
							probed_slot[probed_cnt] = slot;
							probed_cnt++;
							distinct_ccd_mask |= BIT(ccd);
						}
					}
				}
			}
		}

		for (i = 0; i < ctx->core_count; i++) {
			struct uv_core_desc *cd = &ctx->cores[i];
			s32 co_val = 0;
			u32 st = 0;

			if (probed_cnt == ctx->core_count) {
				cd->ccd = probed_ccd[i];
				cd->ccx = probed_ccd[i];
				cd->physical_slot = probed_slot[i];
			} else {
				u32 est_ccds = (ctx->core_count > 8U) ? 2U : 1U;
				u32 per_ccd = DIV_ROUND_UP(ctx->core_count, est_ccds);

				cd->ccd = (est_ccds > 1U && i >= per_ccd) ? 1U : 0U;
				cd->ccx = cd->ccd;
				cd->physical_slot = (cd->ccd == 0U) ? i : (i - per_ccd);
				distinct_ccd_mask |= BIT(cd->ccd);
			}

			if (ctx->hw_ready &&
			    smu_read_co_locked(ctx, cd->ccd, cd->ccx, cd->physical_slot,
					       &co_val, &st) == 0) {
				cd->co_offset = co_val;
				cd->co_valid = 1;
			}
		}

		ctx->ccds = max_t(u32, 1U, hweight32(distinct_ccd_mask));
	}
}

/* --------------------------------------------------------------------------
 * Thermal SMN readout (Tctl + CCD0/CCD1 + PROCHOT)
 * -------------------------------------------------------------------------- */

static int read_thermal_locked(struct uv_driver_ctx *ctx, struct uv_thermal_sample *out)
{
	u32 thm = 0, ccd_raw = 0, prochot_raw = 0, vid_raw = 0;

	memset(out, 0, sizeof(*out));
	out->ktime_ns = ktime_get_ns();

	if (ctx->sim_active) {
		/* Subtle realistic temperature modulation based on CO */
		s32 sum_co = 0;
		u32 i;

		for (i = 0; i < ctx->core_count; i++)
			sum_co += ctx->sim_co[i];
		if (ctx->core_count > 0)
			sum_co /= (s32)ctx->core_count;

		out->tctl_mc = 56000 + (sum_co * 180);
		if (out->tctl_mc < 34000)
			out->tctl_mc = 34000;
		out->ccd0_mc = out->tctl_mc - 1200;
		out->ccd0_valid = 1;
		if (ctx->ccds > 1) {
			out->ccd1_mc = out->tctl_mc - 2400;
			out->ccd1_valid = 1;
		}
		out->prochot = 0;
		/* Realistic SVI3 VID modulation: ~1.200V (191) at CO=0 -> ~1.050V (161) at Avg CO -30 */
		out->hw_vid_raw = (u32)clamp_t(s32, 191 + sum_co, 90, 250);
		return 0;
	}

	if (!ctx->hw_ready)
		return -ENODEV;

	if (smn_read_locked(ctx, THM_CUR_TEMP_REG, &thm) == 0 &&
	    thm != 0xFFFFFFFFU && thm != 0U) {
		s64 mc = ((s64)(thm >> 21)) * 125LL;

		if ((thm & THM_RANGE_SEL_MASK) ||
		    (thm & THM_TJ_SEL_MASK) == THM_TJ_SEL_MASK)
			mc -= 49000LL;
		if (mc >= -20000LL && mc <= 135000LL)
			out->tctl_mc = (s32)mc;
	}

	if (ctx->cfg.ccd_temp_base) {
		if (smn_read_locked(ctx, ctx->cfg.ccd_temp_base, &ccd_raw) == 0 &&
		    ccd_raw != 0xFFFFFFFFU && (ccd_raw & THM_CCD_VALID_MASK)) {
			s64 ccd_mc = ((s64)(ccd_raw & THM_CCD_TEMP_MASK)) * 125LL - 49000LL;

			if (ccd_mc >= -20000LL && ccd_mc <= 135000LL) {
				out->ccd0_mc = (s32)ccd_mc;
				out->ccd0_valid = 1;
			}
		}
		if (ctx->ccds > 1 &&
		    smn_read_locked(ctx, ctx->cfg.ccd_temp_base + 0x4U, &ccd_raw) == 0 &&
		    ccd_raw != 0xFFFFFFFFU && (ccd_raw & THM_CCD_VALID_MASK)) {
			s64 ccd_mc = ((s64)(ccd_raw & THM_CCD_TEMP_MASK)) * 125LL - 49000LL;

			if (ccd_mc >= -20000LL && ccd_mc <= 135000LL) {
				out->ccd1_mc = (s32)ccd_mc;
				out->ccd1_valid = 1;
			}
		}
	}

	if (smn_read_locked(ctx, THM_PROCHOT_REG, &prochot_raw) == 0 &&
	    prochot_raw != 0xFFFFFFFFU)
		out->prochot = (u8)(prochot_raw & 1U);

	if (ctx->cfg.vid_smn_addr &&
	    smn_read_locked(ctx, ctx->cfg.vid_smn_addr, &vid_raw) == 0)
		out->hw_vid_raw = (vid_raw >> 6) & 0x1FFU;

	return 0;
}

/* --------------------------------------------------------------------------
 * Interrupt-Disabled Ring-0 Micro-Stretch Sampler (APERF / MPERF / TSC / IRPERF)
 * -------------------------------------------------------------------------- */

struct uv_stretch_work {
	struct uv_stretch_req *req;
	bool sim;
	s32 sim_core_co;
	u32 fallback_rep_khz;
};

static noinline u64 ring0_micro_alu_burst(u32 loops)
{
	u64 a = 0x9E3779B97F4A7C15ULL;
	u64 b = 0xBF58476D1CE4E5B9ULL;
	u64 c = 0x94D049BB133111EBULL;
	u32 i;

	for (i = 0; i < loops; i++) {
		a = (a ^ (b >> 13)) * 0x2545F4914F6CDD1DULL + c;
		b = (b + a) ^ (c << 7);
		c = (c * 0x5851F42D4C957F2DULL) ^ (a >> 17);
		barrier();
	}
	return a ^ b ^ c;
}

/*
 * Decode hardware PLL / P-State requested clock from AMD MSR_AMD_HW_PSTATE_STATUS (0xC0010293).
 * Unlike amd-pstate scaling_cur_freq (which already computes APERF/MPERF effective freq),
 * HW_PSTATE_STATUS reflects the unstretched PLL target frequency so effective/reported
 * detects genuine silicon clock stretching at < 0.05% resolution!
 */
static u32 read_amd_pll_khz_local(void)
{
	u64 pstat = 0;
	u32 val;

	if (boot_cpu_data.x86_vendor != X86_VENDOR_AMD)
		return 0;
	if (uv_rdmsr64_safe(MSR_AMD_HW_PSTATE_STATUS, &pstat) != 0)
		return 0;

	val = (u32)pstat;
	if (boot_cpu_data.x86 >= 0x1A) {
		/* Zen 5+: CurCpuFid[11:0] * 5 MHz = * 5000 kHz */
		u32 fid = val & 0xFFFU;
		return fid * 5000U;
	}
	if (boot_cpu_data.x86 == 0x19 || boot_cpu_data.x86 == 0x17) {
		/* Zen 1..4: 200 MHz * CurCpuFid[7:0] / CurCpuDfsId[13:8] */
		u32 fid = val & 0xFFU;
		u32 dfsid = (val >> 8) & 0x3FU;
		if (dfsid > 0U)
			return (u32)div_u64((u64)fid * 200000ULL, dfsid);
	}
	return 0;
}

static void sample_stretch_on_cpu(void *info)
{
	struct uv_stretch_work *w = info;
	struct uv_stretch_req *r = w->req;
	unsigned long irq_flags = 0;
	bool snapshot_only = !!(r->flags & UV_STRETCH_FLAG_SNAPSHOT_ONLY);
	bool irq_off = !!(r->flags & UV_STRETCH_FLAG_IRQ_DISABLED);
	bool with_load = !!(r->flags & UV_STRETCH_FLAG_WITH_LOAD);
	u64 a0 = 0, a1 = 0, m0 = 0, m1 = 0, i0 = 0, i1 = 0;
	u64 t0, t1, ns0, ns1;
	u32 win_us = clamp_val(r->window_us, 20U, 1000U);
	u32 base_khz = tsc_khz ? tsc_khz : 3000000U;
	u32 pll_khz0 = 0, pll_khz1 = 0, rep_khz = 0;
	u64 sink = 0;
	int err_a0 = 0, err_m0 = 0, err_a1 = 0, err_m1 = 0;
	int attempt;

	if (snapshot_only) {
		local_irq_save(irq_flags);
		pll_khz0 = read_amd_pll_khz_local();
		ns0 = ktime_get_raw_ns();
		t0 = rdtsc_ordered();
		err_a0 = uv_rdmsr64_safe(MSR_IA32_APERF, &a0);
		err_m0 = uv_rdmsr64_safe(MSR_IA32_MPERF, &m0);
		uv_rdmsr64_safe(MSR_AMD64_IRPERF, &i0);
		local_irq_restore(irq_flags);

		r->tsc_delta = t0;
		r->elapsed_ns = ns0;
		r->base_khz = base_khz;
		r->reported_khz = pll_khz0 ? pll_khz0
					   : (w->fallback_rep_khz ? w->fallback_rep_khz : base_khz);

		if (w->sim) {
			u32 sim_rep_khz = 5950000U;
			u32 stretch_ppm = 1000000U;

			if (w->sim_core_co <= -32) {
				u32 over = (u32)(-31 - w->sim_core_co);

				stretch_ppm = (over * 4500U < 200000U)
					? (1000000U - over * 4500U)
					: 800000U;
			} else if (w->sim_core_co <= -28) {
				stretch_ppm = 999700U;
			}

			r->base_khz = 4300000U;
			r->reported_khz = sim_rep_khz;
			r->effective_khz = (u32)div_u64((u64)sim_rep_khz * stretch_ppm, 1000000U);
			r->aperf_mperf_ppm = (u32)div_u64((u64)r->effective_khz * 1000000U, r->base_khz);
			r->stretch_ppm = stretch_ppm;
			r->mperf_delta = mul_u64_u64_div_u64(ns0, r->base_khz, 1000000ULL);
			r->aperf_delta = mul_u64_u64_div_u64(r->mperf_delta, r->aperf_mperf_ppm, 1000000ULL);
			r->irperf_delta = r->aperf_delta * 2ULL;
			r->status = 0;
			return;
		}

		if (err_a0 == 0 && err_m0 == 0) {
			r->aperf_delta = a0;
			r->mperf_delta = m0;
			r->irperf_delta = i0;
			r->effective_khz = 0;
			r->aperf_mperf_ppm = 0;
			r->stretch_ppm = 0;
			r->status = 0;
		} else {
			r->status = (u32)(-EOPNOTSUPP);
		}
		return;
	}

	if (irq_off)
		local_irq_save(irq_flags);

	/* Brief ~15 us warmup so a sleeping core settles at active boost P-state before t0 */
	if (with_load) {
		u64 warm_start = rdtsc_ordered();
		u64 warm_ticks = div_u64((u64)base_khz * 15U, 1000U);

		while ((rdtsc_ordered() - warm_start) < warm_ticks)
			sink ^= ring0_micro_alu_burst(32);
	}

	/*
	 * Retry up to 2 times if hardware PLL stepped CurCpuFid mid-window (pll_khz0 != pll_khz1),
	 * which otherwise creates .5 MHz PLL averages and false 0.5-1.2% stretch readings.
	 */
	for (attempt = 0; attempt < 3; attempt++) {
		if (attempt > 0 && with_load) {
			u64 settle_start = rdtsc_ordered();
			u64 settle_ticks = div_u64((u64)base_khz * 15U, 1000U);

			while ((rdtsc_ordered() - settle_start) < settle_ticks)
				sink ^= ring0_micro_alu_burst(32);
		}
		pll_khz0 = read_amd_pll_khz_local();
		ns0 = ktime_get_raw_ns();
		t0 = rdtsc_ordered();
		err_a0 = uv_rdmsr64_safe(MSR_IA32_APERF, &a0);
		err_m0 = uv_rdmsr64_safe(MSR_IA32_MPERF, &m0);
		uv_rdmsr64_safe(MSR_AMD64_IRPERF, &i0);

		if (with_load) {
			u64 target_ticks = div_u64((u64)base_khz * win_us, 1000U);

			while ((rdtsc_ordered() - t0) < target_ticks)
				sink ^= ring0_micro_alu_burst(64);
		} else {
			udelay(win_us);
		}

		err_a1 = uv_rdmsr64_safe(MSR_IA32_APERF, &a1);
		err_m1 = uv_rdmsr64_safe(MSR_IA32_MPERF, &m1);
		uv_rdmsr64_safe(MSR_AMD64_IRPERF, &i1);
		t1 = rdtsc_ordered();
		ns1 = ktime_get_raw_ns();
		pll_khz1 = read_amd_pll_khz_local();

		if (w->sim || !pll_khz0 || !pll_khz1 || pll_khz0 == pll_khz1)
			break;
	}

	if (irq_off)
		local_irq_restore(irq_flags);

	if (pll_khz0 && pll_khz1)
		rep_khz = (pll_khz0 + pll_khz1) / 2U;
	else if (pll_khz1)
		rep_khz = pll_khz1;
	else if (pll_khz0)
		rep_khz = pll_khz0;
	else
		rep_khz = w->fallback_rep_khz ? w->fallback_rep_khz : base_khz;

	WRITE_ONCE(r->reserved, (u32)(sink & 0xFFU));
	r->tsc_delta = t1 - t0;
	r->elapsed_ns = ns1 - ns0;
	r->base_khz = base_khz;
	r->reported_khz = rep_khz;

	if (w->sim) {
		/*
		 * Realistic Zen 5 clock-stretch model in sim_mode:
		 * Below CO -32 on simulated cores, mild micro-stretch appears
		 * so automated tests can exercise < 0.05% stretch detection end-to-end.
		 */
		u32 sim_rep_khz = 5950000U;
		u32 stretch_ppm = 1000000U;

		if (w->sim_core_co <= -32) {
			u32 over = (u32)(-31 - w->sim_core_co);

			stretch_ppm = (over * 4500U < 200000U) ? (1000000U - over * 4500U) : 800000U;
		} else if (w->sim_core_co <= -28) {
			stretch_ppm = 999700U; /* 0.03% — cleanly below 0.05% threshold */
		}

		r->base_khz = 4300000U;
		r->reported_khz = sim_rep_khz;
		r->effective_khz = (u32)div_u64((u64)sim_rep_khz * stretch_ppm, 1000000U);
		r->aperf_mperf_ppm = (u32)div_u64((u64)r->effective_khz * 1000000U, r->base_khz);
		r->stretch_ppm = stretch_ppm;
		r->mperf_delta = max_t(u64, r->tsc_delta, 100000ULL);
		r->aperf_delta = div_u64(r->mperf_delta * r->aperf_mperf_ppm, 1000000U);
		r->irperf_delta = r->aperf_delta * 2ULL;
		r->status = 0;
		return;
	}

	if (err_a0 == 0 && err_m0 == 0 && err_a1 == 0 && err_m1 == 0 &&
	    a1 >= a0 && m1 > m0) {
		r->aperf_delta = a1 - a0;
		r->mperf_delta = m1 - m0;
		r->irperf_delta = (i1 >= i0) ? (i1 - i0) : 0ULL;
		r->effective_khz = (u32)mul_u64_u64_div_u64(base_khz,
							    r->aperf_delta,
							    r->mperf_delta);
		r->aperf_mperf_ppm = (u32)mul_u64_u64_div_u64(1000000ULL,
							      r->aperf_delta,
							      r->mperf_delta);
		if (rep_khz > 0) {
			u64 sp = mul_u64_u64_div_u64(1000000ULL, r->effective_khz, rep_khz);

			r->stretch_ppm = (sp > 1000000ULL) ? 1000000U : (u32)sp;
		} else {
			r->stretch_ppm = 1000000U;
		}
		r->status = 0;
	} else {
		r->status = (u32)(-EOPNOTSUPP);
	}
}

/* --------------------------------------------------------------------------
 * Ring-0 MONITORX / MWAITX Resonant VRM-Droop & C-State Burst Sweep (20-200 us)
 * -------------------------------------------------------------------------- */

static DEFINE_PER_CPU_ALIGNED(u8[64], uv_mwaitx_line);

static inline void uv_do_monitorx_mwaitx(void *addr, u32 hint, u32 tsc_timeout)
{
	/*
	 * AMD APM Vol. 3 & Linux <asm/mwait.h>:
	 *   MONITORX: RAX=addr, RCX=0 (extensions), RDX=0 (hints)
	 *   MWAITX:   RAX=hint, RBX=tsc_timeout (P0/TSC cycles), RCX=0x2 (bit 1: timer enable; bits[31:2] MUST be 0 or #GP!)
	 */
	__monitorx(addr, 0U, 0U);
	__mwaitx(hint, tsc_timeout, 0x2U);
}

struct uv_smca_cpu_scan;
static void scan_smca_on_cpu(void *info);

struct uv_mwaitx_work {
	struct uv_mwaitx_req *req;
	struct uv_smca_cpu_scan *pre_scan;
	struct uv_smca_cpu_scan *post_scan;
	bool use_mwaitx;
};

/*
 * Executed via work_on_cpu_safe() in kernel process context on target CPU
 * (IRQs enabled, cond_resched() between steps) so multi-millisecond resonant
 * droop sweeps NEVER starve interrupts, trip NMI hardlockup, or cause RCU stalls.
 */
static long run_mwaitx_sweep_on_cpu(void *info)
{
	struct uv_mwaitx_work *w = info;
	struct uv_mwaitx_req *r = w->req;
	u32 min_us = clamp_val(r->min_us ? r->min_us : 20U, 5U, 200U);
	u32 max_us = clamp_val(r->max_us ? r->max_us : 200U, min_us, 500U);
	u32 step_us = clamp_val(r->step_us ? r->step_us : 10U, 5U, 100U);
	u32 iters = clamp_val(r->iterations ? r->iterations : 8U, 1U, 200U);
	u32 load_iters = clamp_val(r->load_iters ? r->load_iters : 128U, 16U, 4096U);
	u32 khz = tsc_khz ? tsc_khz : 3000000U;
	u64 acc = 0xA5A55A5AF0F00F0FULL;
	u64 exp = 0xA5A55A5AF0F00F0FULL;
	u64 bursts = 0;
	u64 ns0;
	u32 us, k;

	/* Pre-sweep local SMCA snapshot on target CPU ONLY (zero cross-CPU IPIs!) */
	if (w->pre_scan)
		scan_smca_on_cpu(w->pre_scan);

	ns0 = ktime_get_raw_ns();
	for (us = min_us; us <= max_us; us += step_us) {
		u64 ticks64 = div_u64((u64)khz * us, 1000U);
		u32 ticks32 = (ticks64 > 0x7FFFFFFFULL) ? 0x7FFFFFFFU : (u32)max_t(u64, ticks64, 1000ULL);

		for (k = 0; k < iters; k++) {
			u64 v1 = ring0_micro_alu_burst(load_iters);
			u64 v2 = ring0_micro_alu_burst(load_iters);

			acc ^= (v1 + ((u64)us << 16) + k);
			exp ^= (v2 + ((u64)us << 16) + k);

			if (w->use_mwaitx) {
				u8 *mon_line = get_cpu_ptr(uv_mwaitx_line);

				uv_do_monitorx_mwaitx(mon_line, r->cstate_hint, ticks32);
				put_cpu_ptr(uv_mwaitx_line);
			} else {
				udelay(us);
			}

			bursts++;
		}
		cond_resched();
	}

	r->bursts_completed = bursts;
	r->checksum = acc;
	r->expected_checksum = exp;
	r->checksum_ok = (acc == exp) ? 1U : 0U;
	r->used_mwaitx = w->use_mwaitx ? 1U : 0U;
	r->elapsed_ns = ktime_get_raw_ns() - ns0;
	r->status = 0;

	/* Post-sweep local SMCA snapshot on target CPU ONLY (zero cross-CPU IPIs!) */
	if (w->post_scan)
		scan_smca_on_cpu(w->post_scan);
	return 0;
}

/* --------------------------------------------------------------------------
 * Ring-0 AMD SMCA #MC / CMCI Machine Check Bank Inspector
 * -------------------------------------------------------------------------- */

static void decode_smca_bank_name(u32 hwid, u32 mcatype, char out[16])
{
	switch (hwid) {
	case 0x0B0:
		switch (mcatype) {
		case 0x0000: strscpy(out, "LS", 16); return;
		case 0x0010: strscpy(out, "LS", 16); return; /* Zen 4/5 SMCA_LS_V2 */
		case 0x0001: strscpy(out, "IF", 16); return;
		case 0x0002: strscpy(out, "L2", 16); return;
		case 0x0003: strscpy(out, "DE", 16); return;
		case 0x0005: strscpy(out, "EX", 16); return;
		case 0x0006: strscpy(out, "FP", 16); return;
		case 0x0007: strscpy(out, "L3", 16); return;
		default:     strscpy(out, "CORE", 16); return;
		}
	case 0x02E:
		if (mcatype == 0x0001) {
			strscpy(out, "PIE", 16);
			return;
		}
		strscpy(out, "CS", 16);
		return;
	case 0x096: strscpy(out, "UMC", 16); return;
	case 0x001: strscpy(out, "SMU", 16); return;
	case 0x005: strscpy(out, "PB", 16); return;
	case 0x018: strscpy(out, "NBIO", 16); return;
	case 0x046: strscpy(out, "PCIE", 16); return;
	case 0x0FF: strscpy(out, "PSP", 16); return;
	default:    snprintf(out, 16, "HW%03X", hwid & 0xFFFU); return;
	}
}

static void fill_smca_event_flags(struct uv_smca_event *ev, u64 status)
{
	ev->error_code = (u16)(status & 0xFFFFULL);
	ev->error_code_ext = (u8)((status >> 16) & 0x3FULL);
	ev->flags = UV_SMCA_FLAG_VAL;
	if (status & UV_MCI_STATUS_UC)
		ev->flags |= UV_SMCA_FLAG_UC;
	if (status & UV_MCI_STATUS_DEFERRED)
		ev->flags |= UV_SMCA_FLAG_DEFERRED;
	if (status & UV_MCI_STATUS_CECC)
		ev->flags |= UV_SMCA_FLAG_CECC;
	if (status & UV_MCI_STATUS_UECC)
		ev->flags |= UV_SMCA_FLAG_UECC;
	if (status & UV_MCI_STATUS_OVER)
		ev->flags |= UV_SMCA_FLAG_OVERFLOW;
	if (status & UV_MCI_STATUS_PCC)
		ev->flags |= UV_SMCA_FLAG_PCC;
}

static bool smca_event_same(const struct uv_smca_event *a, const struct uv_smca_event *b)
{
	return a->cpu == b->cpu &&
	       a->bank == b->bank &&
	       a->status == b->status &&
	       a->addr == b->addr &&
	       a->synd == b->synd;
}

static void smca_req_append_unique(struct uv_smca_req *req, const struct uv_smca_event *src)
{
	u32 i;

	if (req->event_count >= UV_MAX_SMCA_EVENTS)
		return;
	for (i = 0; i < req->event_count; i++) {
		if (smca_event_same(&req->events[i], src))
			return;
	}
	req->events[req->event_count++] = *src;
	if (src->flags & UV_SMCA_FLAG_UC)
		req->uncorrected_count++;
	else if (src->flags & UV_SMCA_FLAG_DEFERRED)
		req->deferred_count++;
	else
		req->corrected_count++;
}

#ifdef CONFIG_X86_MCE
static int uv_mce_decode_cb(struct notifier_block *nb, unsigned long val, void *data)
{
	struct mce *m = (struct mce *)data;
	struct uv_driver_ctx *ctx = g_ctx;
	struct uv_smca_event ev;
	unsigned long flags;

	(void)nb;
	(void)val;

	if (!ctx || !m || !(m->status & UV_MCI_STATUS_VAL))
		return NOTIFY_OK;

	memset(&ev, 0, sizeof(ev));
	ev.cpu = m->extcpu;
	ev.bank = m->bank;
	ev.status = m->status;
	ev.addr = m->addr;
	ev.ipid = m->ipid;
	ev.synd = m->synd;
	fill_smca_event_flags(&ev, m->status);
	if (m->ipid != 0ULL) {
		ev.hwid = (u32)((m->ipid >> 32) & 0xFFFULL);
		ev.mcatype = (u32)((m->ipid >> 48) & 0xFFFFULL);
		decode_smca_bank_name(ev.hwid, ev.mcatype, ev.bank_name);
	} else {
		snprintf(ev.bank_name, sizeof(ev.bank_name), "MCA%u", ev.bank);
	}

	spin_lock_irqsave(&ctx->mce_ring_lock, flags);
	ctx->mce_ring[ctx->mce_ring_head] = ev;
	ctx->mce_ring_head = (ctx->mce_ring_head + 1U) % UV_MAX_SMCA_EVENTS;
	if (ctx->mce_ring_count < UV_MAX_SMCA_EVENTS)
		ctx->mce_ring_count++;
	ctx->mce_ring_seq++;
	spin_unlock_irqrestore(&ctx->mce_ring_lock, flags);

	/* ALWAYS return NOTIFY_OK so Linux's own MCE/EDAC decoders still run */
	return NOTIFY_OK;
}

static struct notifier_block uv_mce_nb = {
	.notifier_call = uv_mce_decode_cb,
	.priority      = MCE_PRIO_EARLY,
};
#endif

struct uv_smca_cpu_scan {
	u32 cpu;
	u32 clear;
	u32 banks_scanned;
	u32 count;
	struct uv_smca_event events[16];
};

static void scan_smca_on_cpu(void *info)
{
	struct uv_smca_cpu_scan *s = info;
	u64 mcg_cap = 0;
	u32 num_banks, b;
	bool has_smca = false;
	u32 eax = 0, ebx = 0, ecx = 0, edx = 0;

	s->banks_scanned = 0;
	s->count = 0;

	if (!boot_cpu_has(X86_FEATURE_MCA))
		return;

	if (uv_rdmsr64_safe(MSR_IA32_MCG_CAP, &mcg_cap) != 0)
		return;

	num_banks = min_t(u32, (u32)(mcg_cap & 0xFFULL), UV_MAX_MCA_BANKS);
	has_smca = boot_cpu_has(X86_FEATURE_SMCA);
	if (!has_smca && boot_cpu_data.x86_vendor == X86_VENDOR_AMD) {
		cpuid(0x80000000U, &eax, &ebx, &ecx, &edx);
		if (eax >= 0x80000007U) {
			cpuid(0x80000007U, &eax, &ebx, &ecx, &edx);
			has_smca = !!(ebx & BIT(3)); /* CPUID 0x80000007 EBX[3] = ScalableMca */
		}
	}

	for (b = 0; b < num_banks; b++) {
		u32 msr_status = has_smca ? (UV_MSR_SMCA_BASE + b * 0x10U + 1U)
					  : (UV_MSR_MCA_BASE + b * 4U + 1U);
		u64 status = 0;
		u64 ipid = 0;

		if (has_smca) {
			if (uv_rdmsr64_safe(UV_MSR_SMCA_BASE + b * 0x10U + 5U, &ipid) != 0 || ipid == 0ULL)
				continue;
		}

		if (uv_rdmsr64_safe(msr_status, &status) != 0)
			continue;

		s->banks_scanned++;
		if (!(status & UV_MCI_STATUS_VAL))
			continue;

		if (s->count < ARRAY_SIZE(s->events)) {
			struct uv_smca_event *ev = &s->events[s->count++];

			memset(ev, 0, sizeof(*ev));
			ev->cpu = s->cpu;
			ev->bank = b;
			ev->status = status;
			fill_smca_event_flags(ev, status);

			if (has_smca) {
				uv_rdmsr64_safe(UV_MSR_SMCA_BASE + b * 0x10U + 2U, &ev->addr);
				uv_rdmsr64_safe(UV_MSR_SMCA_BASE + b * 0x10U + 5U, &ev->ipid);
				uv_rdmsr64_safe(UV_MSR_SMCA_BASE + b * 0x10U + 6U, &ev->synd);
				ev->hwid = (u32)((ev->ipid >> 32) & 0xFFFULL);
				ev->mcatype = (u32)((ev->ipid >> 48) & 0xFFFFULL);
				decode_smca_bank_name(ev->hwid, ev->mcatype, ev->bank_name);
			} else {
				uv_rdmsr64_safe(UV_MSR_MCA_BASE + b * 4U + 2U, &ev->addr);
				snprintf(ev->bank_name, sizeof(ev->bank_name), "MCA%u", b);
			}
		}

		if (s->clear)
			uv_wrmsr64_safe(msr_status, 0ULL);
	}
}

static int poll_all_smca(struct uv_driver_ctx *ctx, struct uv_smca_req *req)
{
	int cpu;
	u32 i;
	unsigned long irq_flags;
	struct uv_smca_cpu_scan *scan;
	bool buffered_only = !!(req->flags & UV_SMCA_FLAG_BUFFERED_ONLY);

	req->total_banks_scanned = 0;
	req->event_count = 0;
	req->uncorrected_count = 0;
	req->corrected_count = 0;
	req->deferred_count = 0;

	if (ctx->sim_active) {
		mutex_lock(&ctx->lock);
		req->total_banks_scanned = buffered_only ? 0U : (ctx->core_count * 24U);
		if (req->inject_test_bank > 0)
			ctx->sim_injected_smca_bank = req->inject_test_bank;

		if (ctx->sim_injected_smca_bank > 0) {
			struct uv_smca_event *ev = &req->events[0];

			memset(ev, 0, sizeof(*ev));
			ev->cpu = 0;
			ev->bank = ctx->sim_injected_smca_bank;
			ev->hwid = 0x0B0U;
			ev->mcatype = 0x0005U; /* EX execution unit */
			ev->status = UV_MCI_STATUS_VAL | UV_MCI_STATUS_CECC | 0x00050135ULL;
			ev->ipid = (0x0005ULL << 48) | (0x0B0ULL << 32);
			ev->error_code = 0x0135U;
			ev->error_code_ext = 0x05U;
			ev->flags = UV_SMCA_FLAG_VAL | UV_SMCA_FLAG_CECC;
			strscpy(ev->bank_name, "EX", sizeof(ev->bank_name));
			req->event_count = 1;
			req->corrected_count = 1;
			if (req->clear_after_read)
				ctx->sim_injected_smca_bank = 0;
		}
		mutex_unlock(&ctx->lock);
		return 0;
	}

	/* First drain/copy all buffered MCE decode-chain events (zero cross-CPU IPIs!) */
	spin_lock_irqsave(&ctx->mce_ring_lock, irq_flags);
	if (ctx->mce_ring_count > 0U) {
		u32 count = min_t(u32, ctx->mce_ring_count, UV_MAX_SMCA_EVENTS);
		u32 start = (ctx->mce_ring_head + UV_MAX_SMCA_EVENTS - count) % UV_MAX_SMCA_EVENTS;

		for (i = 0; i < count; i++) {
			u32 slot = (start + i) % UV_MAX_SMCA_EVENTS;

			smca_req_append_unique(req, &ctx->mce_ring[slot]);
		}
		if (req->clear_after_read) {
			ctx->mce_ring_head = 0;
			ctx->mce_ring_count = 0;
		}
	}
	spin_unlock_irqrestore(&ctx->mce_ring_lock, irq_flags);

	if (buffered_only)
		return 0;

	scan = kzalloc(sizeof(*scan), GFP_KERNEL);
	if (!scan)
		return -ENOMEM;

	cpus_read_lock();
	for_each_online_cpu(cpu) {
		u32 j;

		memset(scan, 0, sizeof(*scan));
		scan->cpu = (u32)cpu;
		scan->clear = req->clear_after_read ? 1U : 0U;

		if (smp_call_function_single(cpu, scan_smca_on_cpu, scan, 1) != 0)
			continue;

		req->total_banks_scanned += scan->banks_scanned;
		for (j = 0; j < scan->count && req->event_count < UV_MAX_SMCA_EVENTS; j++)
			smca_req_append_unique(req, &scan->events[j]);
	}
	cpus_read_unlock();

	kfree(scan);
	return 0;
}

/* --------------------------------------------------------------------------
 * Ring-0 AMD CPPC Max_Perf Boost Unlock (MSR_AMD_CPPC_REQ[7:0] = 0xFF)
 *
 * Linux amd-pstate-epp clamps MSR_AMD_CPPC_REQ.Max_Perf to stock CPPC_CAP1
 * HighestPerformance (e.g. 236 -> ~5,756 MHz on 9950X3D) instead of 0xFF,
 * blocking BIOS PBO +200 MHz single-core boost (5,950 MHz on Windows).
 * Asserting Max_Perf = 0xFF (preserving Min_Perf, Des_Perf, EPP) when
 * fmaxMhz > amdPstateMaxMhz and CPU is not soft-clamped unlocks true FMax!
 * -------------------------------------------------------------------------- */

struct uv_cppc_boost_work {
	u32 target_max_perf; /* 0 = query only (unless relax_min_perf set); 1..255 = write Max_Perf */
	bool relax_min_perf; /* relax Min_Perf to CAP1.Lowest_Nonlinear_Perf so idle cores/CCDs enter C6 */
	u32 enabled;
	u32 updated;
	u32 readback_max_perf;
	u32 readback_min_perf;
};

static void cppc_boost_on_cpu(void *info)
{
	struct uv_cppc_boost_work *w = info;
	u64 en = 0, req = 0, cap1 = 0;

	w->enabled = 0;
	w->updated = 0;
	w->readback_max_perf = 0;
	w->readback_min_perf = 0;

	if (boot_cpu_data.x86_vendor != X86_VENDOR_AMD)
		return;
	if (uv_rdmsr64_safe(MSR_AMD_CPPC_ENABLE, &en) != 0 || !(en & 1ULL))
		return;
	w->enabled = 1;

	if (uv_rdmsr64_safe(MSR_AMD_CPPC_REQ, &req) != 0)
		return;

	if ((w->target_max_perf >= 1U && w->target_max_perf <= 255U) || w->relax_min_perf) {
		u64 old_max = req & 0xFFULL;
		u64 min_perf = (req >> 8) & 0xFFULL;
		u64 des = (req >> 16) & 0xFFULL;
		u64 next = req;
		u64 target_min = min_perf;

		if (w->target_max_perf >= 1U && w->target_max_perf <= 255U) {
			next = (next & ~0xFFULL) | (u64)(w->target_max_perf & 0xFFU);

			/* Never leave Min_Perf > Max_Perf if caller requests a lower ceiling */
			if (min_perf > (u64)(w->target_max_perf & 0xFFU))
				next = (next & ~(0xFFULL << 8)) | ((u64)(w->target_max_perf & 0xFFU) << 8);

			/* In passive/guided performance mode where Des_Perf tracks Max_Perf, raise Des_Perf too */
			if (des != 0ULL && des == old_max)
				next = (next & ~(0xFFULL << 16)) | ((u64)(w->target_max_perf & 0xFFU) << 16);
		}

		if (w->relax_min_perf && uv_rdmsr64_safe(MSR_AMD_CPPC_CAP1, &cap1) == 0) {
			u64 lowest_nl = (cap1 >> 8) & 0xFFULL;
			u64 lowest = cap1 & 0xFFULL;
			u64 eff_max = next & 0xFFULL;

			target_min = lowest_nl ? lowest_nl : (lowest ? lowest : 1ULL);
			if (eff_max > 0ULL && target_min > eff_max)
				target_min = eff_max;
			if (((next >> 8) & 0xFFULL) > target_min)
				next = (next & ~(0xFFULL << 8)) | (target_min << 8);
		}

		if (next != req)
			(void)uv_wrmsr64_safe(MSR_AMD_CPPC_REQ, next);

		if (uv_rdmsr64_safe(MSR_AMD_CPPC_REQ, &req) == 0) {
			bool max_ok = (w->target_max_perf == 0U) ||
				      ((req & 0xFFULL) == (u64)(w->target_max_perf & 0xFFU));
			bool min_ok = (!w->relax_min_perf) ||
				      (((req >> 8) & 0xFFULL) <= target_min);
			if (max_ok && min_ok)
				w->updated = 1;
		}
	}

	w->readback_max_perf = (u32)(req & 0xFFULL);
	w->readback_min_perf = (u32)((req >> 8) & 0xFFULL);
}

static long uv_handle_set_cppc_boost(struct uv_driver_ctx *ctx, void __user *argp)
{
	struct uv_cppc_boost_req req;
	struct uv_cppc_boost_work work;
	bool first_seen = false;
	bool relax_min;
	int cpu;

	if (copy_from_user(&req, argp, sizeof(req)))
		return -EFAULT;

	if (req.max_perf > 255U)
		return -EINVAL;

	relax_min = !!(req.flags & UV_CPPC_FLAG_RELAX_MIN_PERF);
	req.updated_count = 0;
	req.readback_max_perf = 0;
	req.readback_min_perf = 0;
	req.cppc_enabled = 0;
	req.status = 0;

	if (ctx->sim_active) {
		mutex_lock(&ctx->lock);
		req.cppc_enabled = 1U;
		if (req.max_perf >= 1U)
			ctx->sim_cppc_max_perf = req.max_perf;
		if (relax_min && ctx->sim_cppc_min_perf > 100U)
			ctx->sim_cppc_min_perf = 100U;
		if (req.max_perf >= 1U || relax_min) {
			req.updated_count = (req.flags & UV_CPPC_FLAG_ALL_CPUS)
				? max_t(u32, 1U, ctx->core_count * ctx->threads_per_core)
				: 1U;
		}
		req.readback_max_perf = ctx->sim_cppc_max_perf;
		req.readback_min_perf = ctx->sim_cppc_min_perf;
		mutex_unlock(&ctx->lock);
		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return 0;
	}

	if (boot_cpu_data.x86_vendor != X86_VENDOR_AMD) {
		req.status = (u32)(-EOPNOTSUPP);
		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return -EOPNOTSUPP;
	}

	cpus_read_lock();
	if (req.flags & UV_CPPC_FLAG_ALL_CPUS) {
		for_each_online_cpu(cpu) {
			memset(&work, 0, sizeof(work));
			work.target_max_perf = req.max_perf;
			work.relax_min_perf = relax_min;
			if (smp_call_function_single(cpu, cppc_boost_on_cpu, &work, 1) != 0)
				continue;
			if (work.enabled)
				req.cppc_enabled = 1U;
			if (work.updated)
				req.updated_count++;
			if (!first_seen && work.enabled) {
				req.readback_max_perf = work.readback_max_perf;
				req.readback_min_perf = work.readback_min_perf;
				first_seen = true;
			}
		}
	} else {
		if (req.cpu >= nr_cpu_ids || !cpu_online((int)req.cpu)) {
			cpus_read_unlock();
			return -EINVAL;
		}
		memset(&work, 0, sizeof(work));
		work.target_max_perf = req.max_perf;
		work.relax_min_perf = relax_min;
		if (smp_call_function_single((int)req.cpu, cppc_boost_on_cpu, &work, 1) == 0) {
			req.cppc_enabled = work.enabled;
			req.updated_count = work.updated;
			req.readback_max_perf = work.readback_max_perf;
			req.readback_min_perf = work.readback_min_perf;
		}
	}
	cpus_read_unlock();

	if (copy_to_user(argp, &req, sizeof(req)))
		return -EFAULT;
	return 0;
}

/* --------------------------------------------------------------------------
 * IOCTL dispatch
 * -------------------------------------------------------------------------- */

static long uv_handle_get_info(struct uv_driver_ctx *ctx, void __user *argp)
{
	struct uv_hw_info info;
	struct uv_thermal_sample thm;
	u32 args[6];

	memset(&info, 0, sizeof(info));
	mutex_lock(&ctx->lock);

	info.abi_version = UV_SMU_ABI_VERSION;
	info.sim_mode = ctx->sim_active ? 1U : 0U;
	info.cpuid_eax = ctx->cpuid_eax;
	info.family = ctx->sim_active ? (sim_zen4 ? 0x19U : 0x1AU) : boot_cpu_data.x86;
	info.model = ctx->sim_active ? (sim_zen4 ? 0x61U : 0x44U) : boot_cpu_data.x86_model;
	info.stepping = ctx->sim_active ? 2U : boot_cpu_data.x86_stepping;
	info.smu_version = ctx->smu_version;
	info.smu_type = ctx->cfg.smu_type;
	info.arch_gen = ctx->cfg.arch_gen;
	info.is_x3d = ctx->is_x3d ? 1U : 0U;
	info.is_apu = ctx->cfg.is_apu ? 1U : 0U;
	info.physical_cores = ctx->core_count;
	info.logical_threads = ctx->sim_active ? (ctx->core_count * ctx->threads_per_core)
					       : num_online_cpus();
	info.threads_per_core = ctx->threads_per_core;
	info.ccds = ctx->ccds;
	info.co_min = -50;
	info.co_max = 50;
	info.cs_supported = ctx->cfg.cs_supported ? 1U : 0U;
	info.mwaitx_supported = ctx->mwaitx_supported ? 1U : 0U;
	strscpy(info.cpu_name, ctx->cpu_name, sizeof(info.cpu_name));
	strscpy(info.codename, ctx->codename, sizeof(info.codename));

	if (ctx->sim_active) {
		info.fmax_mhz = ctx->sim_fmax_mhz;
		info.pbo_scalar_x100 = ctx->sim_scalar_x100;
		info.expo_active = 1U;
	} else if (ctx->hw_ready) {
		if (ctx->cfg.msg_get_fmax) {
			memset(args, 0, sizeof(args));
			if (smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						ctx->cfg.msg_get_fmax, args) == UV_SMU_STATUS_OK)
				info.fmax_mhz = args[0];
		}
		if (ctx->cfg.msg_get_scalar) {
			memset(args, 0, sizeof(args));
			if (smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						ctx->cfg.msg_get_scalar, args) == UV_SMU_STATUS_OK)
				info.pbo_scalar_x100 = decode_pbo_scalar_x100(args[0]);
		}
		if (ctx->cfg.msg_get_expo) {
			memset(args, 0, sizeof(args));
			if (smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						ctx->cfg.msg_get_expo, args) == UV_SMU_STATUS_OK)
				info.expo_active = args[0] ? 1U : 0U;
		}
	}

	if (read_thermal_locked(ctx, &thm) == 0) {
		info.tctl_mc = thm.tctl_mc;
		info.ccd0_mc = thm.ccd0_mc;
		info.ccd1_mc = thm.ccd1_mc;
		info.ccd0_valid = thm.ccd0_valid;
		info.ccd1_valid = thm.ccd1_valid;
		info.prochot = thm.prochot;
	}

	mutex_unlock(&ctx->lock);

	if (copy_to_user(argp, &info, sizeof(info)))
		return -EFAULT;
	return 0;
}

static long uv_handle_get_topology(struct uv_driver_ctx *ctx, void __user *argp)
{
	struct uv_topology_req *req;
	u32 i;

	req = kzalloc(sizeof(*req), GFP_KERNEL);
	if (!req)
		return -ENOMEM;

	mutex_lock(&ctx->lock);
	req->count = ctx->core_count;
	for (i = 0; i < ctx->core_count; i++) {
		s32 co_val = 0;
		u32 st = 0;

		req->cores[i] = ctx->cores[i];
		if (smu_read_co_locked(ctx, req->cores[i].ccd, req->cores[i].ccx,
				       req->cores[i].physical_slot, &co_val, &st) == 0) {
			req->cores[i].co_offset = co_val;
			req->cores[i].co_valid = 1;
			ctx->cores[i].co_offset = co_val;
			ctx->cores[i].co_valid = 1;
		}
	}
	mutex_unlock(&ctx->lock);

	if (copy_to_user(argp, req, sizeof(*req))) {
		kfree(req);
		return -EFAULT;
	}
	kfree(req);
	return 0;
}

static long uv_handle_co(struct uv_driver_ctx *ctx, unsigned int cmd, void __user *argp)
{
	struct uv_co_req req;
	u32 ccd, ccx, slot;
	int err = 0;

	if (copy_from_user(&req, argp, sizeof(req)))
		return -EFAULT;

	mutex_lock(&ctx->lock);
	if (!ctx->hw_ready && !ctx->sim_active) {
		mutex_unlock(&ctx->lock);
		return -ENODEV;
	}

	if (cmd == UV_IOC_SET_CO && (req.flags & UV_CO_FLAG_ALL_CORES)) {
		err = smu_write_co_all_locked(ctx, req.offset, &req.smu_status);
		if (!err && (req.flags & UV_CO_FLAG_VERIFY) && ctx->core_count > 0) {
			s32 rb = 0;
			u32 rst = 0;

			if (smu_read_co_locked(ctx, ctx->cores[0].ccd, ctx->cores[0].ccx,
					       ctx->cores[0].physical_slot, &rb, &rst) == 0)
				req.readback = rb;
		}
		mutex_unlock(&ctx->lock);
		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return err;
	}

	if (req.flags & UV_CO_FLAG_USE_LOGICAL) {
		if (req.logical_core >= ctx->core_count) {
			mutex_unlock(&ctx->lock);
			return -EINVAL;
		}
		ccd = ctx->cores[req.logical_core].ccd;
		ccx = ctx->cores[req.logical_core].ccx;
		slot = ctx->cores[req.logical_core].physical_slot;
		req.ccd = ccd;
		req.ccx = ccx;
		req.physical_slot = slot;
	} else {
		ccd = req.ccd;
		ccx = req.ccx;
		slot = req.physical_slot;
	}

	if (cmd == UV_IOC_GET_CO) {
		err = smu_read_co_locked(ctx, ccd, ccx, slot, &req.offset, &req.smu_status);
		req.readback = req.offset;
	} else {
		err = smu_write_co_locked(ctx, ccd, ccx, slot, req.offset, &req.smu_status);
		if (!err && (req.flags & UV_CO_FLAG_VERIFY)) {
			u32 rst = 0;

			if (smu_read_co_locked(ctx, ccd, ccx, slot, &req.readback, &rst) == 0) {
				if (req.readback != req.offset)
					err = -EREMOTEIO;
			}
		}
	}

	mutex_unlock(&ctx->lock);

	if (copy_to_user(argp, &req, sizeof(req)))
		return -EFAULT;
	return err;
}

static long uv_handle_cs(struct uv_driver_ctx *ctx, unsigned int cmd, void __user *argp)
{
	struct uv_cs_req req;
	u32 args[6] = { 0 };
	u32 i, st = UV_SMU_STATUS_OK;
	int err = 0;

	if (cmd == UV_IOC_SET_CS) {
		if (copy_from_user(&req, argp, sizeof(req)))
			return -EFAULT;
	} else {
		memset(&req, 0, sizeof(req));
	}

	mutex_lock(&ctx->lock);
	req.supported = ctx->cfg.cs_supported ? 1U : 0U;
	if (!ctx->cfg.cs_supported) {
		mutex_unlock(&ctx->lock);
		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return -EOPNOTSUPP;
	}

	if (cmd == UV_IOC_SET_CS) {
		for (i = 0; i < UV_CS_TIERS; i++) {
			s8 lo, md, hi;

			if (!(req.flags & UV_CS_FLAG_RESET_ALL) && !(req.tier_mask & BIT(i)))
				continue;

			lo = (req.flags & UV_CS_FLAG_RESET_ALL) ? 0 :
			     clamp_val(req.tiers[i].low, (s8)-50, (s8)30);
			md = (req.flags & UV_CS_FLAG_RESET_ALL) ? 0 :
			     clamp_val(req.tiers[i].med, (s8)-50, (s8)30);
			hi = (req.flags & UV_CS_FLAG_RESET_ALL) ? 0 :
			     clamp_val(req.tiers[i].high, (s8)-50, (s8)30);

			if (ctx->sim_active) {
				ctx->sim_cs[i].low = lo;
				ctx->sim_cs[i].med = md;
				ctx->sim_cs[i].high = hi;
				ctx->sim_cs[i].active = 1;
				st = UV_SMU_STATUS_OK;
			} else {
				memset(args, 0, sizeof(args));
				args[0] = ((u32)(u8)hi << 24) |
					  ((u32)(u8)md << 16) |
					  ((u32)(u8)lo << 8)  |
					  (1U << 7) | (i & 0x7FU);
				st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
							 ctx->cfg.msg_set_cs, args);
				if (st != UV_SMU_STATUS_OK) {
					err = -EIO;
					break;
				}
			}
		}
		req.smu_status = st;
	}

	/* Read current Curve Shaper margins back */
	if (ctx->sim_active) {
		for (i = 0; i < UV_CS_TIERS; i++) {
			req.readback[i] = ctx->sim_cs[i];
			if (cmd == UV_IOC_GET_CS)
				req.tiers[i] = ctx->sim_cs[i];
		}
		req.smu_status = UV_SMU_STATUS_OK;
	} else if (err == 0) {
		memset(args, 0, sizeof(args));
		st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, ctx->cfg.msg_get_cs, args);
		req.smu_status = st;
		if (st == UV_SMU_STATUS_OK) {
			for (i = 0; i < UV_CS_TIERS; i++) {
				u32 word = args[i];

				req.readback[i].low  = (s8)((word >> 8) & 0xFFU);
				req.readback[i].med  = (s8)((word >> 16) & 0xFFU);
				req.readback[i].high = (s8)((word >> 24) & 0xFFU);
				req.readback[i].active = 1;
				if (cmd == UV_IOC_GET_CS)
					req.tiers[i] = req.readback[i];
			}
		} else {
			err = -EIO;
		}
	}

	mutex_unlock(&ctx->lock);

	if (copy_to_user(argp, &req, sizeof(req)))
		return -EFAULT;
	return err;
}

static long uv_handle_set_pbo(struct uv_driver_ctx *ctx, void __user *argp)
{
	struct uv_pbo_req req;
	u32 args[6];
	u32 st = UV_SMU_STATUS_OK;
	int err = 0;

	if (copy_from_user(&req, argp, sizeof(req)))
		return -EFAULT;

	mutex_lock(&ctx->lock);
	if (!ctx->hw_ready && !ctx->sim_active) {
		mutex_unlock(&ctx->lock);
		return -ENODEV;
	}

	if (ctx->sim_active) {
		if (req.flags & UV_PBO_SET_PPT)    ctx->sim_ppt_w = clamp_val(req.ppt_w, 25U, 500U);
		if (req.flags & UV_PBO_SET_TDC)    ctx->sim_tdc_a = clamp_val(req.tdc_a, 25U, 400U);
		if (req.flags & UV_PBO_SET_EDC)    ctx->sim_edc_a = clamp_val(req.edc_a, 25U, 500U);
		if (req.flags & UV_PBO_SET_TCTL)   ctx->sim_tctl_c = clamp_val(req.tctl_c, 60U, 105U);
		if (req.flags & UV_PBO_SET_FMAX)   ctx->sim_fmax_mhz = clamp_val(req.fmax_mhz, 2000U, 7500U);
		if (req.flags & UV_PBO_SET_SCALAR) ctx->sim_scalar_x100 = clamp_val(req.scalar, 1U, 10U) * 100U;
		req.smu_status = UV_SMU_STATUS_OK;
		mutex_unlock(&ctx->lock);
		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return 0;
	}

#define SEND_PBO_VAL(flag_bit, msg_rsmu, msg_mp1, val_expr) do { \
	if (!err && (req.flags & (flag_bit)) && ((msg_rsmu) || (msg_mp1))) { \
		u32 _v = (val_expr); \
		u32 _mr = (msg_rsmu); \
		u32 _mm = (msg_mp1); \
		st = UV_SMU_STATUS_UNKNOWN_CMD; \
		if (_mr) { \
			memset(args, 0, sizeof(args)); \
			args[0] = _v; \
			st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, _mr, args); \
		} \
		if (st != UV_SMU_STATUS_OK && _mm) { \
			memset(args, 0, sizeof(args)); \
			args[0] = _v; \
			st = smu_send_cmd_locked(ctx, &ctx->cfg.mp1, _mm, args); \
		} \
		if (st != UV_SMU_STATUS_OK) \
			err = -EIO; \
	} \
} while (0)

	SEND_PBO_VAL(UV_PBO_SET_PPT,  ctx->cfg.msg_set_ppt,  ctx->cfg.msg_set_ppt_mp1,  clamp_val(req.ppt_w, 25U, 500U) * 1000U);
	SEND_PBO_VAL(UV_PBO_SET_SLOW, ctx->cfg.msg_set_slow, ctx->cfg.msg_set_slow_mp1, clamp_val(req.slow_w, 25U, 500U) * 1000U);
	SEND_PBO_VAL(UV_PBO_SET_TDC,  ctx->cfg.msg_set_tdc,  ctx->cfg.msg_set_tdc_mp1,  clamp_val(req.tdc_a, 25U, 400U) * 1000U);
	SEND_PBO_VAL(UV_PBO_SET_EDC,  ctx->cfg.msg_set_edc,  ctx->cfg.msg_set_edc_mp1,  clamp_val(req.edc_a, 25U, 500U) * 1000U);
	SEND_PBO_VAL(UV_PBO_SET_TCTL, ctx->cfg.msg_set_tctl, ctx->cfg.msg_set_tctl_mp1, clamp_val(req.tctl_c, 60U, 105U));
	SEND_PBO_VAL(UV_PBO_SET_FMAX, ctx->cfg.msg_set_fmax, 0U,                        clamp_val(req.fmax_mhz, 2000U, 7500U) & 0xFFFFFU);

	if (!err && (req.flags & UV_PBO_SET_SCALAR)) {
		u32 sc = clamp_val(req.scalar, 1U, 10U) * 100U;

		memset(args, 0, sizeof(args));
		args[0] = sc;
		st = smu_send_cmd_locked(ctx, &ctx->cfg.rsmu, ctx->cfg.msg_set_scalar, args);
		if (st != UV_SMU_STATUS_OK && ctx->cfg.msg_set_scalar_mp1) {
			memset(args, 0, sizeof(args));
			args[0] = sc;
			st = smu_send_cmd_locked(ctx, &ctx->cfg.mp1, ctx->cfg.msg_set_scalar_mp1, args);
		}
		if (st != UV_SMU_STATUS_OK)
			err = -EIO;
	}
#undef SEND_PBO_VAL

	req.smu_status = st;
	mutex_unlock(&ctx->lock);

	if (copy_to_user(argp, &req, sizeof(req)))
		return -EFAULT;
	return err;
}

static long uv_handle_sample_stretch(struct uv_driver_ctx *ctx, void __user *argp)
{
	struct uv_stretch_req req;
	struct uv_stretch_work work;
	u32 target_cpu;
	int cur_cpu, err;

	if (copy_from_user(&req, argp, sizeof(req)))
		return -EFAULT;

	work.req = &req;
	work.sim = ctx->sim_active;
	work.sim_core_co = 0;
	if (ctx->sim_active) {
		u32 idx = req.cpu < ctx->core_count ? req.cpu : 0U;

		mutex_lock(&ctx->lock);
		work.sim_core_co = ctx->sim_co[idx];
		mutex_unlock(&ctx->lock);
	}

	cpus_read_lock();
	target_cpu = req.cpu;
	if (ctx->sim_active && target_cpu >= num_online_cpus())
		target_cpu = target_cpu % max_t(u32, 1U, num_online_cpus());
	if (target_cpu >= nr_cpu_ids || !cpu_online((int)target_cpu)) {
		cpus_read_unlock();
		return -EINVAL;
	}

	/* Pre-fetch cpufreq in process context (NEVER inside IPI/preempt-off section) as fallback only */
	work.fallback_rep_khz = cpufreq_quick_get((int)target_cpu);

	/* Local get_cpu() fast-path: run directly on target_cpu with ZERO cross-CPU IPIs! */
	cur_cpu = get_cpu();
	if (cur_cpu == (int)target_cpu) {
		sample_stretch_on_cpu(&work);
		put_cpu();
		err = 0;
	} else {
		put_cpu();
		err = smp_call_function_single((int)target_cpu, sample_stretch_on_cpu, &work, 1);
	}
	cpus_read_unlock();
	if (err)
		return err;
	if (copy_to_user(argp, &req, sizeof(req)))
		return -EFAULT;
	return 0;
}

static long uv_ioctl(struct file *filp, unsigned int cmd, unsigned long arg)
{
	struct uv_driver_ctx *ctx = g_ctx;
	void __user *argp = (void __user *)arg;
	int err = 0;

	if (!ctx)
		return -ENODEV;

	if (!capable(CAP_SYS_ADMIN))
		return -EPERM;

	switch (cmd) {
	case UV_IOC_GET_INFO:
		return uv_handle_get_info(ctx, argp);

	case UV_IOC_GET_TOPOLOGY:
		return uv_handle_get_topology(ctx, argp);

	case UV_IOC_GET_CO:
	case UV_IOC_SET_CO:
		return uv_handle_co(ctx, cmd, argp);

	case UV_IOC_RESET_CO: {
		u32 st = 0;

		mutex_lock(&ctx->lock);
		err = smu_write_co_all_locked(ctx, 0, &st);
		mutex_unlock(&ctx->lock);
		if (copy_to_user(argp, &st, sizeof(st)))
			return -EFAULT;
		return err;
	}

	case UV_IOC_GET_CS:
	case UV_IOC_SET_CS:
		return uv_handle_cs(ctx, cmd, argp);

	case UV_IOC_SET_PBO:
		return uv_handle_set_pbo(ctx, argp);

	case UV_IOC_READ_THERMAL: {
		struct uv_thermal_sample thm;

		mutex_lock(&ctx->lock);
		err = read_thermal_locked(ctx, &thm);
		mutex_unlock(&ctx->lock);
		if (err)
			return err;
		if (copy_to_user(argp, &thm, sizeof(thm)))
			return -EFAULT;
		return 0;
	}

	case UV_IOC_SAMPLE_STRETCH:
		return uv_handle_sample_stretch(ctx, argp);

	case UV_IOC_MWAITX_SWEEP: {
		struct uv_mwaitx_req req;
		struct uv_mwaitx_work work;
		struct uv_smca_cpu_scan *scans = NULL;
		unsigned long irq_flags;
		u64 seq_before = 0, seq_after = 0;
		u32 target_cpu, j, k, new_ring = 0, new_local = 0;
		long wrc;

		if (copy_from_user(&req, argp, sizeof(req)))
			return -EFAULT;

		target_cpu = req.cpu;
		if (ctx->sim_active) {
			u32 online = max_t(u32, 1U, num_online_cpus());

			if (target_cpu >= online)
				target_cpu = target_cpu % online;
		}
		if (target_cpu >= nr_cpu_ids)
			return -EINVAL;

		if (!ctx->sim_active) {
			scans = kcalloc(2, sizeof(*scans), GFP_KERNEL);
			if (scans) {
				scans[0].cpu = target_cpu;
				scans[0].clear = 0;
				scans[1].cpu = target_cpu;
				scans[1].clear = 0;
			}
			spin_lock_irqsave(&ctx->mce_ring_lock, irq_flags);
			seq_before = ctx->mce_ring_seq;
			spin_unlock_irqrestore(&ctx->mce_ring_lock, irq_flags);
		}

		work.req = &req;
		work.pre_scan = scans ? &scans[0] : NULL;
		work.post_scan = scans ? &scans[1] : NULL;
		work.use_mwaitx = (!ctx->sim_active && ctx->mwaitx_supported);

		/* Run in process context on exact target CPU under cpus_read_lock() (portable across Linux 6.x & 7.0+) */
		cpus_read_lock();
		if (!cpu_online((int)target_cpu)) {
			cpus_read_unlock();
			kfree(scans);
			return -ENODEV;
		}
		wrc = work_on_cpu((int)target_cpu, run_mwaitx_sweep_on_cpu, &work);
		cpus_read_unlock();
		if (wrc < 0) {
			kfree(scans);
			return (int)wrc;
		}

		/* Report ONLY new MCE/SMCA errors during this sweep (zero cross-CPU IPIs, immune to stale/full ring!) */
		if (ctx->sim_active) {
			mutex_lock(&ctx->lock);
			req.smca_errors_during = ctx->sim_injected_smca_bank ? 1U : 0U;
			mutex_unlock(&ctx->lock);
		} else {
			spin_lock_irqsave(&ctx->mce_ring_lock, irq_flags);
			seq_after = ctx->mce_ring_seq;
			spin_unlock_irqrestore(&ctx->mce_ring_lock, irq_flags);

			if (seq_after > seq_before)
				new_ring = (u32)min_t(u64, seq_after - seq_before, (u64)U32_MAX);

			if (scans) {
				for (j = 0; j < scans[1].count; j++) {
					bool existed = false;

					for (k = 0; k < scans[0].count; k++) {
						if (smca_event_same(&scans[1].events[j], &scans[0].events[k])) {
							existed = true;
							break;
						}
					}
					if (!existed)
						new_local++;
				}
			}
			req.smca_errors_during = max(new_ring, new_local);
		}
		kfree(scans);

		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return 0;
	}

	case UV_IOC_POLL_SMCA: {
		struct uv_smca_req *req;

		req = kzalloc(sizeof(*req), GFP_KERNEL);
		if (!req)
			return -ENOMEM;

		if (copy_from_user(req, argp, sizeof(*req))) {
			kfree(req);
			return -EFAULT;
		}

		err = poll_all_smca(ctx, req);
		if (!err && copy_to_user(argp, req, sizeof(*req)))
			err = -EFAULT;

		kfree(req);
		return err;
	}

	case UV_IOC_RAW_SMU: {
		struct uv_raw_smu_req req;
		const struct uv_smu_mbox *mb;

		if (!capable(CAP_SYS_RAWIO))
			return -EPERM;
		if (copy_from_user(&req, argp, sizeof(req)))
			return -EFAULT;

		mutex_lock(&ctx->lock);
		if (ctx->sim_active) {
			req.smu_status = UV_SMU_STATUS_OK;
			mutex_unlock(&ctx->lock);
			if (copy_to_user(argp, &req, sizeof(req)))
				return -EFAULT;
			return 0;
		}
		if (!ctx->hw_ready) {
			mutex_unlock(&ctx->lock);
			return -ENODEV;
		}

		mb = (req.mailbox == UV_MBOX_MP1) ? &ctx->cfg.mp1 : &ctx->cfg.rsmu;
		req.smu_status = smu_send_cmd_locked(ctx, mb, req.msg, req.args);
		mutex_unlock(&ctx->lock);

		if (copy_to_user(argp, &req, sizeof(req)))
			return -EFAULT;
		return 0;
	}

	case UV_IOC_SET_CPPC_BOOST:
		return uv_handle_set_cppc_boost(ctx, argp);

	default:
		return -ENOTTY;
	}
}

static const struct file_operations uv_fops = {
	.owner          = THIS_MODULE,
	.unlocked_ioctl = uv_ioctl,
	.compat_ioctl   = uv_ioctl,
	.llseek         = noop_llseek,
};

static struct miscdevice uv_misc_dev = {
	.minor = MISC_DYNAMIC_MINOR,
	.name  = "undervolty_smu",
	.fops  = &uv_fops,
	.mode  = 0600,
};

static int __init undervolty_smu_init(void)
{
	struct uv_driver_ctx *ctx;
	u32 args[6] = { 0 };
	int err;

	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	mutex_init(&ctx->lock);
	spin_lock_init(&ctx->mce_ring_lock);
	g_ctx = ctx;

	detect_smu_platform(ctx);

	if (!ctx->sim_active && ctx->cfg.smu_type != UV_SMU_TYPE_UNSUPPORTED) {
		ctx->nb_dev = pci_get_domain_bus_and_slot(0, 0, PCI_DEVFN(0, 0));
		if (ctx->nb_dev && ctx->nb_dev->vendor == AMD_PCI_VENDOR_ID) {
			mutex_lock(&ctx->lock);
			if (smu_send_cmd_locked(ctx, &ctx->cfg.rsmu,
						ctx->cfg.msg_get_smu_ver, args) == UV_SMU_STATUS_OK) {
				ctx->smu_version = args[0];
				ctx->hw_ready = true;
			}
			mutex_unlock(&ctx->lock);
		} else {
			if (ctx->nb_dev) {
				pci_dev_put(ctx->nb_dev);
				ctx->nb_dev = NULL;
			}
			pr_warn("AMD Root Complex 00:00.0 not found; SMU mailbox inactive\n");
		}
	}

	mutex_lock(&ctx->lock);
	build_topology_locked(ctx);
	mutex_unlock(&ctx->lock);

	err = misc_register(&uv_misc_dev);
	if (err) {
		pr_err("failed to register /dev/undervolty_smu (%d)\n", err);
		if (ctx->nb_dev)
			pci_dev_put(ctx->nb_dev);
		kfree(ctx);
		g_ctx = NULL;
		return err;
	}

#ifdef CONFIG_X86_MCE
	mce_register_decode_chain(&uv_mce_nb);
	ctx->mce_nb_registered = true;
#endif

	pr_info("loaded (%s, arch=Zen%u, codename=%s, cores=%u, ccds=%u, mwaitx=%u, sim=%u, smu=0x%08X)\n",
		ctx->cpu_name, ctx->cfg.arch_gen, ctx->codename,
		ctx->core_count, ctx->ccds, ctx->mwaitx_supported ? 1U : 0U,
		ctx->sim_active ? 1U : 0U, ctx->smu_version);
	return 0;
}

static void __exit undervolty_smu_exit(void)
{
#ifdef CONFIG_X86_MCE
	if (g_ctx && g_ctx->mce_nb_registered) {
		mce_unregister_decode_chain(&uv_mce_nb);
		g_ctx->mce_nb_registered = false;
	}
#endif
	misc_deregister(&uv_misc_dev);
	if (g_ctx) {
		if (g_ctx->nb_dev)
			pci_dev_put(g_ctx->nb_dev);
		kfree(g_ctx);
		g_ctx = NULL;
	}
	pr_info("unloaded\n");
}

module_init(undervolty_smu_init);
module_exit(undervolty_smu_exit);

MODULE_AUTHOR("NessDan (Undervolty)");
MODULE_DESCRIPTION("AMD AM5 Ring-0 SMU Mailbox, Micro-Stretch, MWAITX & SMCA Engine");
MODULE_LICENSE("GPL");
MODULE_VERSION("1.0.0");
