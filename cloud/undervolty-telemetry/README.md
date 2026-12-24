# Undervolty Anonymous Telemetry & Silicon Lottery API

This directory contains the 100% open-source **Cloudflare Worker + D1** backend powering Undervolty's strictly **opt-in** anonymous community analytics and **Silicon Lottery Percentile** card.

## Privacy Architecture

- **Strictly Opt-In:** Undervolty never transmits anything unless you explicitly opt in.
- **Zero PII Stored:** No usernames, computer names, file paths, Windows serials, or client IP addresses (`CF-Connecting-IP` is never read or persisted).
- **Non-Reversible `chipHash`:** Computed locally as the first 32 hex characters of `SHA-256("Undervolty-SiliconLottery-v1|" + MachineGuid + "|" + CPUID + "|" + CpuName)` solely so re-running or deepening `Express -> Standard -> Overnight` updates your existing entry instead of double-counting your CPU.
- **100% Inspectable:** Preview your exact JSON payload anytime via `pwsh .\scripts\Submit-Telemetry.ps1 -Preview` or in the Undervolty Web Control Center before opting in.

## Endpoints

| Method | Path | Purpose |
|---|---|---|
| `GET` | `/` and `/stats` | Public interactive **AM5 Silicon Lottery & Community Stats** dashboard (supports `?cpu=<CPU Name>` shareable links) |
| `GET` | `/b` and `/bios` | Stateless anywhere-on-earth mobile UEFI BIOS cheat-sheet for QR codes (interactive vendor switcher, BCLK/Curve Shaper/transfer code params) |
| `GET` | `/health` | Service health check (`version: 3.2.0`) |
| `POST` | `/api/v1/telemetry` | Upserts an anonymous tuning summary (`?dryRun=1` computes preview percentile without writing to D1) and returns your live **Silicon Lottery Percentile** |
| `GET` | `/api/v1/stats` | Public aggregate AM5 community analytics JSON (filterable with `?cpu=<CPU Name>`) |
| `POST` | `/api/v1/vault/save` | Opt-in Cloud Profile Vault upsert (max 15 profiles per `vaultHash`, <= 24 KB, strict allowlist & path redaction) |
| `POST` | `/api/v1/vault/lookup` | Retrieves up to 15 backed-up named CO profiles matching a non-reversible local `vaultHash` (Motherboard + CPU SHA-256) |
| `POST` | `/api/v1/vault/delete` | Deletes a single backed-up profile by `profileSlug` or all profiles (`deleteAll: true`) for a `vaultHash` |
| `POST` | `/api/v1/vault/share` | Publishes a zero-PII profile snapshot under a 90-day 8-char `XXXX-XXXX` cross-PC transfer code (no `vaultHash` required) |
| `GET` | `/api/v1/vault/share?code=...` | Claims a shared profile by 8-char transfer code (`XXXX-XXXX`, case/hyphen/`UV-` normalized) |
| `POST` | `/api/v1/vault/claim` | Claims a shared profile by JSON `{ shareCode }` in the exact `/api/v1/vault/lookup` profile shape |

## Deploying Your Own Instance

```powershell
$env:CLOUDFLARE_ACCOUNT_ID = '<your-account-id>'
cd cloud/undervolty-telemetry
cf d1 create --name undervolty-telemetry
# Put the returned database_id in wrangler.jsonc, then apply schema:
$sql = ((Get-Content .\schema.sql | Where-Object { $_ -notmatch '^\s*--' }) -join ' ') -replace '\s+', ' '
cf d1 query <database-id> --body (@{ sql = $sql } | ConvertTo-Json -Compress)
node scripts/build.mjs
cf deploy --prebuilt
```
