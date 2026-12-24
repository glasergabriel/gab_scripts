# InfraPortal versions

Newest first. The version is the date and time of the InfraPortal commit it
was built from. Each version has a tag (infraportal-v<version>) and a
release with the script attached.

## 2026.12.24.1441 (commit 21c0a6f)

- Security: validate PDQu SSH fields, admin-only settings writes

## 2026.12.23.2247 (commit 7e37ff1)

- Deploy: keep the server's alerts.json and mailalerts-rules.json
- Add Script Reports: collect what gab_scripts scripts report

## 2026.12.22.1654 (commit e81065b)

- Windows Update: setup guide for the worker, the gMSA and the script server

## 2026.12.20.1337 (commit 52f5df4)

- Windows Update: engine Get-SccmClientStatus.ps1 1.2.0 (content check of the -Kb update)

## 2026.12.20.1317 (commit 370c206)

- Windows Update: Update-ExpectedBuilds 1.11.1 (default output next to the script)

## 2026.12.20.1245 (commit b342314)

- Windows Update: engine Get-SccmClientStatus.ps1 1.1.0 (readable update status)

## 2026.12.20.1224 (commit e01e4db)

- Windows Update: engine Get-SccmClientStatus.ps1 1.0.0 (read-only SCCM client check)

## 2026.12.20.0928 (commit e72603b)

- Windows Update: Update-ExpectedBuilds 1.11.0 (Windows 11 lines from SCCM)

## 2026.12.20.0911 (commit 41eb4ef)

- Windows Update: engine 2.30.0 (workstations never rebooted with a user logged on)

## 2026.12.20.0853 (commit 071b514)

- Docs: Windows Update workstation logged-on design (approved, not built)
- Docs: Windows Update process flowcharts (Mermaid, Hebrew)
- Docs: Windows Update status lines and CLAUDE.md for engine 2.29.1

## 2026.12.18.0034 (commit 420ce49)

- Windows Update: fix parallel status reads (engine 2.29.1)

## 2026.12.18.0025 (commit 2467cd8)

- Windows Update: reboot only for Windows Update (engine 2.29.0)

## 2026.12.18.0001 (commit 36d5889)

- Windows Update: ignore backup copies of IsAlive folders (engine 2.28.0)

## 2026.12.17.2328 (commit effcdab)

- Windows Update: vCenter credential file, command line in the run mail (engine 2.27.1)

## 2026.12.17.2242 (commit 367111b)

- Windows Update: engine 2.26.1 (run folders in the logs folder next to the script)

## 2026.12.17.2214 (commit 659c104)

- Windows Update: hardware check, longer reboot wait for physical servers (engine 2.26.0)

## 2026.12.17.2101 (commit 0f5a2dd)

- Windows Update: power cycle then one more restart, BitLocker status (engine 2.25.0)
- Windows Update: F5 drain over IsAlive folders with warm-up checks (engine 2.24.0)

## 2026.12.16.2048 (commit 9c8de87)

- Windows Update: engine 2.23.0 - reboot wait with time limits and stable-boot confirmation

## 2026.12.16.1553 (commit bf70043)

- Windows Update: power cycle VMware VMs instead of rebooting them (engine 2.22.0)

## 2026.12.14.1715 (commit e1acdaa)

- Windows Update: engine 2.21.0 (pending reboot is not the update while SCCM still lists it)

## 2026.12.14.1453 (commit 8d4d244)

- Windows Update: Update-ExpectedBuilds 1.10.0 (build read from the update file)

## 2026.12.14.1306 (commit 10ba3d7)

- Windows Update: Update-ExpectedBuilds 1.9.0 (keep the old line until the new build is confirmed)

## 2026.12.13.1859 (commit 6890b4a)

- Windows Update: engine 2.20.0, AGs always failed back at the end

## 2026.12.13.1724 (commit afd1030)

- Windows Update: engine 2.19.0 (cluster drain time limit, Failed roles, console freeze)

## 2026.12.13.0825 (commit 362178d)

- Windows Update: an AD domain suffix per environment

## 2026.12.13.0032 (commit f16a823)

- Windows Update: sync the engine with windows-update-reboot

## 2026.12.11.1957 (commit 8d490fc)

- Windows Update: cap History's size, and tidy the by-hand run

## 2026.12.11.1915 (commit 11c747e)

- Windows Update: run a queued run by hand, and a History tab

## 2026.12.11.1515 (commit eeefe82)

- Simplify the build, publish and sidebar-version code

## 2026.12.11.1459 (commit de824bd)

- Build: -NoSeed, versioning, and publishing the Deploy script to gab_scripts

## 2026.12.11.1451 (commit 02d727f)

- First versioned build: the Deploy script shows the version it installs and the one already installed, warns before a downgrade, and records it in data\version.json
- The portal sidebar shows the deployed version (commit and deploy time on hover)
- Windows Update: environments (dev, preprod1, preprod2, production1, production_system), each with its own SQL credential file
- Windows Update: download the sanitized debug bundle of a run
