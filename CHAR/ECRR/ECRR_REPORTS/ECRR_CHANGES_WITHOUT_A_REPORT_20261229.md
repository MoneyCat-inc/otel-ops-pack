# ECRR — One report for the changes that had none (14 August to 29 December 2026)

**Date:** 2026-12-29
**Actor:** Claude Code (local seat, an AI agent): count, measurements and words. The operator chose one report.
**Verdict:** **AMBER** — all of these changes were merged to `main`. Section 3 has a number for 50 of the 116 changes
by people and seats. Where it has one, the gain is still there today, except that new security notices have come out
since the searches for #1029 and #1042. The tests and the type check were broken in between, from 1 September to 3
November. For the others this report rests on their own descriptions. It was written afterwards, for the oldest
changes 19 weeks late. 11 changes had a red check, and section 3 ends with a list of what is still open.

The words used here: ECRR stands for Examine, Clean, Report and Role, the four parts of a report like this one. SigNoz
is the open-source monitoring system that this repository sets up. The collector takes in traces and logs and passes
them on; a span is one timed step of a trace. A clean-host run installs everything on a fresh Windows machine. The
mirror is a copy of `docs/` under `CHAR/DOCS/docs/`. A seat is a role, held by a person or an AI agent; the operator
is the person who decides. Dependabot is GitHub's program that proposes newer versions.

## 1. Examine

### The gap

`docs/PURPOSE.md` has asked for this since 14 August: "Per change: a lean ECRR — quantified before and after, honest
verdict." On 1 November this seat's addendum to an audit found that it wasn't happening
(`ECRR_READY_FOR_GATE_AUDIT_20261101.md`, finding G4). It named eight such changes; by the count below there were 182
by then. After that, 40 more were merged without a report: 20 written by this seat and 20 by Dependabot.

### The count

The rule came in with commit `4a921100`. A merge counts as a change unless it touches only Markdown, files under
`CHAR`, data files under `docs/status` and `docs/reference`, or text files under `docs/BossCat`. Git repeats it:

```bash
git log --first-parent --format=%h 4a921100..eb61d401f -- . ':(exclude)*.md' ':(exclude)CHAR' \
  ':(exclude)docs/status/*.json' ':(exclude)docs/status/*.csv' ':(exclude)docs/reference/*.json' \
  ':(exclude)docs/BossCat/*.txt' | wc -l
```

It prints 277, out of 521 merges. 55 of these changes have a report about them:

```text
#423, #424, #425, #426, #427, #440, #456, #541, #565, #567, #591, #594, #595, #598, #600, #602, #612, #613,
#615, #646, #651, #652, #653, #657, #658, #660, #663, #665, #666, #668, #694, #696, #700, #743, #767, #799,
#803, #893, #894, #895, #896, #900, #903, #906, #907, #909, #910, #914, #919, #943, #945, #946, #948, #962,
#1015
```

222 have none: 116 by people and seats, and 106 by Dependabot. A change is also among these when a report only names
it in passing, or when only an audit names it. Section 2 lists them all.

### Where the numbers come from

"Before" is the state right before the first merge that a row names, "after" that right after the last one, both read
from git. Some numbers come from GitHub's list of runs, a few only from a change's description; the tables say which.
Section 2 was compared with the changes' descriptions or their lines in the log (`docs/BossCat/BOSSCAT_LOG.md`).

## 2. Clean

| What | Changes | What is different now |
|---|---|---|
| The nightly check (8) | #479, #480, #481, #547, #548, #633, #1031, #1032 | The check tells a span that is only late from a broken API, and a broken API ends the run red. It picks a Python that works and reads both output streams of the collector's log. It counts only the span that the run itself sent. A red night should now open an issue. When SigNoz doesn't answer at all, the night still skips the check, and ends green if nothing else fails. |
| Scripts that pointed at places that no longer exist (7) | #483, #549, #618, #724, #725, #754, #1036 | The health check, the rerun guard, `setup.ps1` and the two scripts that schedule the integration check find their files again. #1036 corrects five more, among them `verify-integration.ps1`, which had broken again; at least 119 others still have the fault (see the end of section 3). The boot check no longer starts a second program that wrote into the working tree. #618 lets the script that writes a guide for AI tools take the collector's version from the file that pins it; the eight old documents that it marked as history are gone since #651. |
| Fewer files (7) | #482, #498, #502, #504, #807, #808, #835 | Saved web pages, files made by accident, four retired workflows, old reminder scripts, Cursor's own settings files and most files of Codex, two AI coding tools, are gone. 52 old scripts moved to `scripts/legacy`. Git takes a new JSON file under `artifacts/` only when its name is on a list. |
| One place for the port numbers (10) | #492, #493, #509, #512, #516, #520, #525, #527, #530, #721 | Most programs use the live ports instead of retired ones and read them from `DELT/CONF/otel-ports.json`. CI compares that file with the template of the collector's settings, not with `config.yaml`, which the service loads. The pinned collector, 0.159.0, refuses that template as a whole (#1037's description). `scripts/windows/phase0-setup.ps1` still writes port 5320 itself. |
| PowerShell files that PowerShell couldn't read (6) | #501, #534, #535, #536, #537, #641 | PowerShell 7 can read all of them now. The causes were small: a colon right after a variable's name, a quote or a backtick inside a text, a `param` line that didn't come first. #537 only renames variables that PowerShell keeps for itself. |
| Tests, types and Node 22 (6) | #500, #578, #579, #584, #590, #626 | `pnpm test` exists and runs, the type check passes, and every workflow that uses `setup-node` takes version 22, which the SQLite package needs. Three Docker files still start from Node 18, and a retired workflow still installs it. |
| The docs check, links and pages (9) | #506, #518, #524, #528, #539, #540, #655, #722, #1027 | The check no longer proofreads filed archives or files that aren't Markdown, skips links that always refuse a robot, and accepts the mirror beside its source. #528 replaces a dead link to a status file. Both MoneyCat links on the hub page work. Two pages no longer show withdrawn performance figures. The check's comment no longer notifies an account outside the organisation. |
| Workflows (13) | #551, #552, #553, #611, #620, #784, #785, #786, #792, #793, #836, #872, #1022 | Files that GitHub rejected are mended, 11 retired ones are gone, and a check turns red when a workflow file isn't valid YAML. One mended file, the OSV scan for known holes in packages, then ended green without scanning anything until #799 on 24 September. Dependabot watches the nested npm folders too, two then and one now; #872 let it work in the one that is gone now. Two workflows that start only by hand run through again. The monthly Trivy scan no longer starts in the same minute as the monthly packing of the evidence. The reminder knows when the evidence token ends. #611 only adds a comment, and #836 only renames a file. |
| Generated lists and the guard on inflated figures (8) | #723, #726, #728, #731, #735, #811, #812, #817 | Both generated lists, `docs/status/scripts.json` and `docs/status/workflows.json`, come out the same on every machine, and CI compares them, also every night. The guard against withdrawn performance figures had checked nothing since it was added in October 2025; now it does, and it fails when it can't. |
| Records and evidence (5) | #496, #497, #585, #586, #1021 | The program that checks the form of reports like this one accepts their shorter form. #585 files the first weekly disk log, and #586 keeps later ones from changing a tracked file. The quarterly cleanup of the evidence archive, a repository of its own, counts a report that only names its month from the last day of that month, not from the first. #496 only refreshes results. |
| Collector, SigNoz and ClickHouse (7) | #570, #738, #741, #794, #795, #1030, #1037 | By its settings, the collector no longer gives up after 30 seconds, its queue is far longer, and it no longer reads its own messages, which were most of what it queued while SigNoz was down. ClickHouse, SigNoz's database, may use more memory. The compose file tells Docker to start the services again after a restart, even if they had been stopped, and a script that can be registered to run at logon does the same. The file names SigNoz 0.157.2 instead of 0.138.0, and another script walks SigNoz's own upgrade path. The merges of #1030 and #1037 alone change no machine that is already set up. #738 corrects a comment only. |
| Security, 27 to 29 August (9) | #630, #631, #632, #634, #636, #637, #638, #639, #654 | Every workflow states its permissions, and actions that aren't GitHub's own are pinned to a commit. #631 lifts or removes packages with open alerts. The others mend faults that CodeQL found, some of them only with its stricter queries, which run since #636: requests, file paths and commands that somebody else's input could steer, an error text shown to callers, text that a page took as HTML, and files that could change between the look and the write. |
| Packages lifted by hand (17) | #701, #703, #740, #778, #871, #877, #879, #881, #974, #986, #987, #1001, #1020, #1024, #1029, #1035, #1042 | Why Dependabot alone wasn't enough, as far as their descriptions say: another package or a pin of our own held the old version, code had to change with it, no alert existed, Dependabot opened nothing for that file, or the package wasn't needed any more. #1035 raises pnpm itself, and an install still runs no build script of a package. |
| The clean-host run (4) | #627, #978, #995, #998 | A weekly check warns when the last run is older than 31 days. Numbered files start the steps on the test machine. The run ends red when the copy of the repository, the collector's installation, its health check, the test message or the last check fails. When one of the other four steps ends with an error code, that is only written down. |

The 106 changes by Dependabot lift versions; I didn't go through them one by one. None had a red check at its last
commit, but no check ran the unit tests before 3 November. I know of three that did damage. #699 broke the tests, the
type check and ESLint on 1 September, until #894 and #906 in November. #702 broke the test job of the sidecars, a
group of small Python services, on the same day, until #785 on 15 September. #876 cut the agent script `otel.ts`,
which no workflow runs, off from its metric reader on 1 November, until #900 on 4 November.

```text
#487, #488, #489, #490, #491, #555, #556, #557, #558, #559, #560, #561, #562, #563, #564, #572, #573, #574,
#575, #576, #577, #581, #582, #583, #588, #589, #603, #604, #605, #606, #607, #608, #609, #610, #621, #622,
#623, #624, #625, #635, #670, #671, #672, #673, #674, #675, #676, #677, #678, #679, #680, #681, #682, #683,
#684, #685, #686, #687, #688, #697, #698, #699, #702, #733, #774, #775, #776, #777, #779, #780, #781, #782,
#783, #796, #797, #798, #857, #860, #861, #865, #868, #869, #874, #875, #876, #880, #889, #891, #933, #934,
#935, #936, #952, #953, #957, #971, #972, #973, #983, #984, #988, #1006, #1013, #1016, #1018, #1019
```

## 3. Report

### Before and after

"Today" is `main` at `eb61d401f`, the merge of #1042 on 29 December.

| What | Before | After | Today | Source |
|---|---|---|---|---|
| The nightly check when SigNoz refuses its key | green (run 31797269573) | red (run 31797874040, #481) | red, by its code | runs |
| Tracked files | 6,783 | 6,454 (#482) | 6,307 | git |
| Files in the root folder | 194 | 141 (#482) | 100 | git |
| PowerShell scripts in the root folder | 75 | 24 (#482, #504) | 16 | git |
| Files that name the retired ports 5317 and 5318, without Markdown, data and records | 77 | 10 (#492, #493) | 9 | git |
| Programs in `BRAV/SCPT` that name one of the live ports, 5320 and 5321, themselves | 41 | 5 (#512, #525, #527, #530) | 6 | git |
| PowerShell files with parse errors | 31 of 783 | 0 of 783 (#501, #534, #535, #536, #641) | 0 of 771 | PowerShell 7's parser, over git |
| PowerShell scripts that look for a file that isn't there, at least | 124 | 119 (#1036) | 119 | git, partly by eye |
| Jest tests that `pnpm test` runs | no such command | 113 (#578); none from 1 September to 3 November | 126 | description; my run |
| Exit code of the type check | 2 | 0 (#500); failing from 1 September to 3 November | 0 | description; my run |
| Places in workflows that ask for Node 20 | 11 | 0 (#590, #626) | 0 | git |
| Workflow files | 76 | 62 (#498, #551) | 60 | git |
| Failed runs after a push to `main` | 13 of 20 | 0 of 7 (#551, #552, #553) | 0 of 7 | runs |
| Entries in `docs/status/scripts.json` with a date, which came out differently from copy to copy | 172 | 0 (#731) | 0 | git |
| Wrong sizes in `docs/status/workflows.json` | 43 of 60 | 0 of 60 (#811) | 0 of 60 | git |
| How long the collector tries to deliver | 30 seconds | without limit (#570) | without limit | git |
| Batches that fit in the collector's queue | 2,048 | 100,000 (#570) | 100,000 | git |
| The collector's own messages among those it reads from the application log, in a trial | 14,051 of 14,148 | 0 of 97 (#1037) | the same settings | description |
| Memory limit of ClickHouse's container | 2 GB | 3 GB (#741) | 3 GB | git |
| Services in the compose file with `restart: always` | 0 | 5 (#794) | 5 | git |
| Workflows that state no permissions at all | 22 of 63 | 0 (#630) | 0 of 60 | git |
| Steps with an outside action that isn't pinned to a commit | 31 | 0 (#637) | 0 | git |
| October's reports that the cleanup of 1 January would take | 303, 261 of them too early | 0 (#1021) | 0 | log of 23 December; trial run 51566308968 |
| npm packages in the root lock file on 14 August and today of which no version of 14 August is left | | | 401 of 909 | git |
| GitHub actions used on 14 August and today that are at another commit | | | 26 of 29 | git, GitHub |

| Packages lifted by hand | Before | After |
|---|---|---|
| #701 `requests`, lowest version allowed | 2.32 | 2.33 |
| #703 `mysql2` | 3.15.3 | 3.24.2 |
| #740 `qs` | 6.15.3 | 6.16.0 |
| #778 `js-yaml` | 4.3.1 | 4.3.2 |
| #871 `p-queue` and `pretty-ms` in the archiver | 9 and 9 | 10 and 10 |
| #877 `certifi` and `brotli` in the sidecars | 2026.7.22 and 1.2.0 | 2026.10.18 and 1.2.1 |
| #879 OpenTelemetry's three packages `sdk-trace-base`, `-node` and `-web` | 2.12.0 | gone; `sdk-trace` 3.0.0 took their place |
| #881 `fast-uri` and `undici` | 4.1.3 and 6.28.0 | 4.2.3 and 6.29.1 |
| #974 `effect` | 3.20.0 | 3.22.1 |
| #986 `cross-spawn` | 7.0.6 | 7.1.2 |
| #987 `sqlite3` and `tar` | 6.0.1 and 7.5.22 | gone |
| #1001 `minimatch` and `glob` 7 | 11.0.9 and 7.2.3 | 11.0.10; `glob` 14.0.7 took its place |
| #1020 `mysql2` | 3.24.6 | 3.27.0 |
| #1024 `wait-on` and `axios` | 9.5.1 and 1.21.0 | gone |
| #1029, 15 packages: maintainers' notices (security notices that a package's maintainers publish in its own repository) for packages in the lock and requirements files, found on 24 December, that were still open (description) | 24 | 1 |
| #1035 pnpm itself, and its maintainers' notices that cover it (description) | 10.18.1, with 29 | 10.34.10, with 1 |
| #1042 `minimatch`, `glob`, `deepmerge-ts`, `systeminformation` and `@isaacs/nonrecursive-glob-match` | 11.0.20, 15.0.9, 8.0.3, 5.33.37 and 1.1.9 | 11.0.27, 15.0.15, 9.0.0, 5.33.41 and 1.1.13 |

The table leaves out #631: in three lock files, 193 packages got a version new to the file, and 19 are gone (git).

### Merged with a red check

11 of the 222. #618's check turned red 28 seconds after the merge, the others were red before it. 86 of the 222 were
merged while some check was still running; except for #618's, none of those ended red. None of the seven checks that
`main` requires today was among the red or the late ones.

| Check | Changes | Why it was red |
|---|---|---|
| `docs_gate` | #528, #654 | #654: it took the mirror for foreign files; #655 mended that. #528: its link check failed, as the check's comment there says. |
| `Gate Verify (stg)` | #618 | The upload of the result broke off (`ECONNRESET`). |
| `Verify Registry Freshness` | #627, #630, #636, #637 | #627 added a workflow but not its line in the list. The check stayed red until #646 on 29 August. |
| `BossCat Compliance Checks` | #871, #872, #877, #879 | The prefix of their commit messages isn't on the allowed list (finding P2-1 of the audit). |

### What isn't proven, or still open

- A night on which SigNoz or the collector doesn't answer checks nothing. That was so in 53 of the 120 nights from 1
  September to 29 December, and 36 of the 53 ended green.
- #978, #995, #998, #1030, #1031 and #1037 haven't been through a real clean-host run; the last one was on 29
  November. No check starts a collector with the settings of #1037 either; they were tried with the installed
  collector, but not in its Windows service. The five scripts of #1036 were tried only with stand-ins for Docker and
  the services. #1030 was rehearsed with made-up data on GitHub's machines, not on a host. It guards neither a
  `docker compose up -d` typed by hand, which a runbook still asks for, nor five old scripts, and the image scan still
  looks at the old versions. No workflow runs the PowerShell tests that came with #995, #998 and #1031.
- At least 119 PowerShell scripts look for a file that isn't there, most of them for one in the folder `scripts`. No
  workflow or git hook reaches one; a retired workflow calls one under its old path. `verify-integration.ps1`, mended
  by #483, broken by #646 and mended by #1036, still can't pass, for other reasons.
- Windows PowerShell 5.1 can't read 374 of the 771 PowerShell files. 371 of them have characters outside ASCII and no
  byte-order mark. One of the 374, `schedule-monitoring.ps1`, asks for 5.1.
- No workflow runs the two agent scripts that #987 moved to another SQLite package, and none has installed the
  sidecars' Python list since 17 November; #953, #973, #1013 and #1029 changed it after that. None installs the two
  other Python lists.
- `send_iona_boot_span.mjs` and `emit-iona-span.ts`, moved by #879, send no span and end without an error.
- Leaving out Markdown, data and records, nine files still name the retired ports: an old compose file, four old
  scripts in `scripts/gate028` and `scripts/gate029`, and four web pages under `docs/dashboards`. Of the six programs
  in `BRAV/SCPT` that still name a live port, only `diagnostic.sh` uses it.
- The log has asked since 24 September for one watched quit and relaunch of Docker Desktop, to see the services come
  back (#794, #795). `main` has no record of one, nor of the logon script's review, due on 20 December.
- #723 changed eight filed reports, in four of them a withdrawn figure, and #497 added lines to two more. None of the
  four says so; the charter (`docs/BossCat/CHARTER.md`) asks for addenda.
- #1021 has had only a trial run; the first real cleanup by the new rule is due on 1 January 2027.
- After #1042, four maintainers' notices are open for packages in the lock and requirements files: one each for `anyio`
  and `minimatch`, two for `systeminformation`; three came out after the search of 24 December. One more covers pnpm
  10.34.10 and is mended only in pnpm 11. #1029 turned off two of Next's own warnings about advisories; OSV-Scanner and
  Dependabot still report those in their databases; the eight for Next that #1016 ended weren't in GitHub's.
- Three nights have run since #1032 and ended green, one of them (28 December) without the check; no issue was due.
- The nightly comparison of the lists (#817) was green on 79 of 96 nights; on 17, GitHub's billing lock stopped it.

## 4. Role

- **Operator:** decided on 27 December 2026 that one report covers all of these changes, and that each later go-ahead
  for merges closes with a short report of its own.
- **Claude Code (local seat):** count, measurements and words. Two agents new to the work read the draft of 27
  December against git, GitHub and the descriptions, and a third the whole text of 29 December, then its corrections.

**Status:** COMPLETE as a record: every change that had no report now stands in this one, 50 of them with a number of
their own. The points under "What isn't proven, or still open" stay open.
