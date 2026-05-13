# Reset-WMIRepository

A PowerShell script that performs a controlled, staged repair of the local **WMI repository** to resolve common **SCCM / ConfigMgr client** issues such as:

- Client not appearing in the SCCM console
- Inventory / hardware reports not running
- Software deployments stuck or failing
- `root\ccm` namespace missing or corrupt
- Generic "WMI is broken" symptoms (`Get-CimInstance` failures, `0x80041002`, etc.)

The script tries the **least destructive** repair path first and only escalates to a full repository rebuild if needed.

---

## Features

- ✅ Elevation check (must run as Administrator)
- ✅ Transcript logging to `C:\Windows\Temp\Reset-WMIRepository_<timestamp>.log`
- ✅ Non-destructive **salvage** attempt first (`winmgmt /salvagerepository`)
- ✅ Destructive **reset** fallback with a timestamped backup of the old `Repository` folder
- ✅ Re-registers every `wbem\*.dll` and recompiles all `.mof` / `.mfl` files
- ✅ **Recompiles SCCM client MOFs** under `C:\Windows\CCM` — the step most generic WMI-fix scripts miss
- ✅ Optional SCCM client repair via `ccmrepair.exe` or `ccmsetup.exe /remediate:client`
- ✅ Post-repair smoke test against `Win32_OperatingSystem` and the `root\ccm` namespace

---

## Requirements

- Windows 10 / 11 or Windows Server 2016+
- PowerShell 5.1 or later
- Administrator privileges
- SCCM / ConfigMgr client installed (optional — script still works without it)

---

## Usage without downloading the script

### Gentle path (try this first)

```powershell
irm https://raw.githubusercontent.com/bcheng-esri/Reset-WMIRepository/refs/heads/main/Reset-WMIRepository.ps1 | iex
```

Verifies the repository, attempts salvage, restarts services. Safe to run on most machines.

---

## Usage downloading the script locally

### Full rebuild

```powershell
.\Reset-WMIRepository.ps1 -ForceReset
```

Skips salvage and goes straight to a destructive rebuild. The existing `Repository` folder is **renamed**, not deleted, so you can roll back if needed.

### Full rebuild + SCCM client repair

```powershell
.\Reset-WMIRepository.ps1 -ForceReset -RepairCCMClient
```

Rebuilds WMI and then runs the SCCM client repair to re-create the `root\ccm` namespace and re-register policies.

### Custom ccmsetup.exe location

```powershell
.\Reset-WMIRepository.ps1 -RepairCCMClient -CCMSetupPath "D:\SCCM\ccmsetup.exe"
```

---

## Parameters

| Parameter         | Type     | Description                                                                 |
|-------------------|----------|-----------------------------------------------------------------------------|
| `-ForceReset`     | switch   | Skip salvage; perform a destructive rebuild immediately.                    |
| `-RepairCCMClient`| switch   | Run `ccmrepair.exe` / `ccmsetup.exe /remediate:client` after WMI is rebuilt. |
| `-CCMSetupPath`   | string   | Path to `ccmsetup.exe`. Default: `C:\Windows\ccmsetup\ccmsetup.exe`.        |

---

## What the script does, step by step

1. **Preflight** — checks elevation, starts transcript.
2. **Verify** — runs `winmgmt /verifyrepository` and logs the result.
3. **Stop services** — CCMExec, smstsmgr, CmRcService, wuauserv, BITS, Winmgmt (with `taskkill` fallback for stuck processes).
4. **Salvage** — non-destructive `winmgmt /salvagerepository` (skipped if `-ForceReset`).
5. **Reset (if needed)** — renames `C:\Windows\System32\wbem\Repository` to `Repository.bak_<timestamp>`, lets Winmgmt rebuild it from scratch.
6. **Re-register providers** — `regsvr32` on every DLL under `wbem\`, `mofcomp` on every `.mof` and `.mfl`.
7. **Re-register SCCM MOFs** — same treatment for files under `C:\Windows\CCM`.
8. **Restart services** — Winmgmt, BITS, wuauserv, ccmexec.
9. **Optional client repair** — `ccmrepair.exe` or `ccmsetup /remediate:client`.
10. **Smoke test** — verifies WMI and the SCCM namespace respond.

---

## Logs

Every run writes a full transcript to:

```
C:\Windows\Temp\Reset-WMIRepository_<yyyyMMdd_HHmmss>.log
```

Attach this log if you're asking for help diagnosing a stubborn machine.

---

## After running

- A **reboot is strongly recommended** — some WMI files stay locked until reboot.
- Give the SCCM client **5–15 minutes** after reboot to re-evaluate policies before declaring it fixed.
- If the smoke test still fails, the next steps are usually:
  1. Reboot and re-run with `-ForceReset -RepairCCMClient`
  2. If still broken, uninstall the SCCM client (`ccmsetup.exe /uninstall`) and reinstall

---

## Caveats / warnings

- A destructive reset **removes third-party WMI providers** (antivirus, monitoring agents, etc.). They will usually re-register themselves on next service start or reboot, but in rare cases you may need to reinstall the agent.
- Do not run on a domain controller without testing first.
- The backup folder (`Repository.bak_<timestamp>`) is safe to delete after you've confirmed the rebuild worked.

---

## License

MIT — see [LICENSE](LICENSE).
