# Clean-host E2E — the drill

**What it proves:** the pack installs and produces a first span from **nothing** on a clean
Windows host. `docs/PURPOSE.md` calls this the one thing that must keep working.

**Why it is operator-driven:** GitHub-hosted runners cannot host it — Windows runners cannot
run the Linux SigNoz containers, Linux runners cannot exercise the winget/MSI path, and neither
is "clean" in the sense the gate proves. The substrate is a Hyper-V VM on the operator's host,
restored to a clean snapshot. Decision 2026-08-25 (option B): the runs stay manual, and
`.github/workflows/clean-host-freshness.yml` makes *skipping* visible — amber issue past
**31 days** (monthly for now; flip `CADENCE_DAYS` to 92 once this drill is boring), red if the
last verdict was not GREEN. A pin change (collector, SigNoz, ClickHouse) mandates a re-run
regardless of calendar.

## The drill

1. **Restore the clean snapshot** (host, elevated — nested virt needs host elevation for
   VM Connect/Hyper-V). Use the pre-Phase-0 checkpoint, not `docker-ready-*` (that one is for
   retrying after a failed Phase 0 without reinstalling Docker).
2. **Push the drill files** (host, from a checkout of `main`, VM running):
   `scripts/windows/clean-host/push-clean-host-drill.ps1`. It copies the Phase 0 script, the
   pin, the gate wrapper and four numbered launchers to `C:\drill` in the guest with
   `Copy-VMFile` (no guest password) and writes `drill-config.json` (run id, pin, fallback
   address). Nothing is typed in the guest after this: each launcher asks for elevation itself
   and stops with one plain line when its precondition is missing (2026-11-29 lesson: typed by
   hand, the August copy of the Phase 0 script in the checkpoint's `C:\Phase0` was run twice).
3. **Guest, in order** (double-click in `C:\drill`, accept the prompt):
   - `1-NETWORK.cmd` — changes nothing if `github.com` answers; else sets the fallback fixed
     address (the Default Switch changes range at host boot and may hand out no lease).
   - `2-PHASE0.cmd` — enables the Virtual Machine Platform feature if absent (Docker needs it;
     one restart), runs `phase0-setup.ps1`, and refuses unless `C:\Phase0\DONE.json` is from
     this run and shows the pinned collector. Excluded from the gate clock.
   - `3-GATE.cmd` — refuses if `C:\otel` exists or Phase 0 is not on the pin, waits for the
     Docker engine, then runs `invoke-clean-host-e2e.ps1` with the run id — first clone byte to
     `verify-pipeline` exit 0. Do not Ctrl+C or the clock is lost (2026-08-23 lesson).
     `canary-test.ps1` hung on first Event Log source registration in August and ran in
     0.18 min on 2026-11-29; the wrapper has no switch to skip it.
   - `4-RESULT.cmd` — one screen with the clock, every step's exit code, the cloned commit,
     the collector version and the timing JSON's SHA-256. Screenshot it for the record.
4. **Record the run** — update `CHAR/EVID/clean-host/latest.json` (PR, non-docs lane):
   `run_id`, `date`, `verdict` (GREEN only if verify exited 0 **and** the clock was actually
   measured — a functional-but-unclocked run records its caveats in `verdict_detail`),
   `collector`, `head`. Close the freshness issue if one is open.
5. **After a failed Phase 0**: `docker rm -f` leftovers or restore `docker-ready-*` before
   retrying.

## Reference numbers

- **6.86 min** clone-to-first-span, 2026-08-13, collector 0.158.0 — last *measured* clock.
- 2026-08-23, collector 0.159.0 — functional GREEN, clock estimated ~5–7 min (unmeasured).

## Future: automating the restore

Hyper-V restore + PowerShell Direct automation (option A) is deliberately not built. It
graduates from this runbook only after the manual drill is stable enough to be boring, and it
arrives as a tested script with an owner, a review date, and a kill switch — not before. If two
consecutive freshness ambers go unanswered, that is the signal to build it.
