-- Undervolty Anonymous Community Telemetry Schema (Cloudflare D1 / SQLite)
-- Privacy commitment: ZERO usernames, hostnames, serials, file paths, or client IPs are stored.
-- chip_hash is a non-reversible salted SHA-256 digest computed locally on the user's PC.

CREATE TABLE IF NOT EXISTS submissions (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  chip_hash TEXT NOT NULL,
  profile_name TEXT NOT NULL,
  upgraded_from TEXT,
  app_version TEXT NOT NULL DEFAULT '2.1.0',
  submitted_utc TEXT NOT NULL,
  status TEXT NOT NULL,
  cpu_name TEXT NOT NULL,
  arch_gen TEXT,
  code_name TEXT,
  cpuid TEXT,
  smu_version TEXT,
  is_x3d INTEGER NOT NULL DEFAULT 0,
  physical_cores INTEGER NOT NULL,
  logical_threads INTEGER,
  ccds INTEGER NOT NULL DEFAULT 1,
  mb_vendor TEXT,
  mb_name TEXT,
  bios_version TEXT,
  agesa_version TEXT,
  ram_gb INTEGER,
  ram_dimms INTEGER,
  ram_mts INTEGER,
  phase0_ram_gate_passed INTEGER NOT NULL DEFAULT 1,
  pbo_selected_name TEXT,
  pbo_ppt INTEGER,
  pbo_tdc INTEGER,
  pbo_edc INTEGER,
  pbo_fmax_mhz INTEGER,
  safety_buffer_co INTEGER,
  avg_final_co REAL NOT NULL,
  min_final_co INTEGER,
  max_final_co INTEGER,
  co_spread INTEGER,
  ccd0_avg_co REAL,
  ccd1_avg_co REAL,
  best_cppc_core_co INTEGER,
  worst_cppc_core_co INTEGER,
  stretch_knees_capped INTEGER NOT NULL DEFAULT 0,
  max_stretch_gap INTEGER NOT NULL DEFAULT 0,
  hard_crashes INTEGER NOT NULL DEFAULT 0,
  soft_errors INTEGER NOT NULL DEFAULT 0,
  soak_hours REAL NOT NULL DEFAULT 0,
  run_duration_min REAL,
  base_allcore_ops REAL,
  final_allcore_ops REAL,
  allcore_gain_pct REAL,
  base_yc_multi_sec REAL,
  final_yc_multi_sec REAL,
  yc_gain_pct REAL,
  base_cb_multi REAL,
  final_cb_multi REAL,
  cb_gain_pct REAL,
  base_yc_single_sec REAL,
  final_yc_single_sec REAL,
  yc_single_gain_pct REAL,
  base_cb_single REAL,
  final_cb_single REAL,
  cb_single_gain_pct REAL,
  base_peak_temp_c REAL,
  final_peak_temp_c REAL,
  temp_delta_c REAL,
  phase_temps_json TEXT,
  cores_json TEXT,
  failure_breakdown_json TEXT,
  bclk_mode TEXT NOT NULL DEFAULT 'STOCK_100',
  bclk_mhz REAL NOT NULL DEFAULT 100.0,
  fused_fmax_mhz INTEGER,
  true_peak_fmax_mhz INTEGER,
  UNIQUE(chip_hash, profile_name, bclk_mode)
);

CREATE INDEX IF NOT EXISTS idx_submissions_cpu_status ON submissions(cpu_name, status);
CREATE INDEX IF NOT EXISTS idx_submissions_arch_status ON submissions(arch_gen, is_x3d, status);
CREATE INDEX IF NOT EXISTS idx_submissions_bclk_status ON submissions(bclk_mode, status);
CREATE INDEX IF NOT EXISTS idx_submissions_utc ON submissions(submitted_utc DESC);

-- Opt-in Cloud Profile Vault (zero PII, zero client IP logging)
-- vault_hash is a non-reversible local SHA-256 of Motherboard + CPU identity so profiles survive Windows reinstalls.

CREATE TABLE IF NOT EXISTS profile_vault (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  vault_hash TEXT NOT NULL,
  profile_slug TEXT NOT NULL,
  profile_label TEXT NOT NULL,
  notes TEXT,
  bclk_mhz REAL,
  tuning_profile TEXT NOT NULL,
  cpu_name TEXT NOT NULL,
  cpuid TEXT,
  physical_cores INTEGER NOT NULL,
  ccds INTEGER NOT NULL DEFAULT 1,
  is_x3d INTEGER NOT NULL DEFAULT 0,
  silicon_vector TEXT,
  avg_final_co REAL NOT NULL,
  co_summary TEXT NOT NULL,
  pbo_mode TEXT,
  pbo_ppt INTEGER,
  pbo_tdc INTEGER,
  pbo_edc INTEGER,
  pbo_fmax_mhz INTEGER,
  allcore_ops REAL,
  peak_temp_c REAL,
  lottery_tier TEXT,
  lottery_percentile INTEGER,
  profile_payload_json TEXT NOT NULL,
  updated_utc TEXT NOT NULL,
  UNIQUE(vault_hash, profile_slug)
);

CREATE INDEX IF NOT EXISTS idx_profile_vault_hash ON profile_vault(vault_hash, updated_utc DESC);

-- Cross-PC / Cross-Motherboard 8-Char Cloud Transfer Codes (zero PII, 90-day expiry)
-- Allows transferring a saved tuning profile to another PC or motherboard via XXXX-XXXX code.

CREATE TABLE IF NOT EXISTS profile_shares (
  share_code TEXT PRIMARY KEY,
  created_utc TEXT NOT NULL,
  expires_utc TEXT NOT NULL,
  profile_slug TEXT,
  profile_label TEXT,
  notes TEXT,
  bclk_mhz REAL,
  tuning_profile TEXT,
  cpu_name TEXT,
  cpuid TEXT,
  physical_cores INTEGER,
  avg_co REAL,
  pbo_ppt INTEGER,
  pbo_tdc INTEGER,
  pbo_edc INTEGER,
  pbo_fmax_mhz INTEGER,
  pbo_scalar REAL,
  safety_buffer_co INTEGER,
  cores_json TEXT,
  payload_json TEXT
);

CREATE INDEX IF NOT EXISTS idx_profile_shares_expires ON profile_shares(expires_utc);
