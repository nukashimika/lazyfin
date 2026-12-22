# Agile log

Scrum with XP and Kanban. Feature status is in [FEATURES.md](FEATURES.md), design in [DESIGN.md](DESIGN.md).

## Team

| Name | Role |
|---|---|
| `main` | Scrum Master, technical lead, playback engine |
| `graphics` | Graphics and rendering |
| `audio` | Audio and synchronization |
| `owner` | Acting Product Owner, UX, Jellyfin integration |

The human user is the primary stakeholder.

## Starting point (2026-12-22)

In-terminal video, controls, subtitles, seeking and Jellyfin reporting were built before this process was adopted
(baseline commit `b0398ef`). That work carries **no points and counts towards no velocity**. The sprints below
close what it left unverified or broken.

## Definition of Ready
Requirement, acceptance criteria, dependencies, owned files and estimate are all written down.

## Definition of Done
Implemented; a test that failed first now passes (or, where no automated test is possible, the check used is
written down); another agent reviewed it; `scripts/ci.sh` passes; integration verified; docs updated;
acceptance criteria met; no known critical regression.

## Working agreements
- WIP limit: one implementation task per agent. Reviews don't count.
- One writer per file at a time; anyone may read and review anything.
- Only `main` commits, one story or fix per commit, after review. Nothing is pushed.
- Only one end-to-end run at a time (it uses one display and port).
- Never stop, signal or delete anything you did not start. The stakeholder runs Lazyfin while we work:
  no `pkill`/`killall`, and leave `/dev/shm` objects you did not create.

## Product backlog (priority order)

| Id | Story or task | Acceptance criteria | Needs |
|---|---|---|---|
| T1 | End-to-end regression check kept in the repository: Ghostty on a virtual display, fake server, memory guard | One command plays a video, reports displayed fps and blank frames, kills only its own processes | — |
| D1 | Defect: machine rebooted near full memory during testing, cause unknown | A 15-minute playback run with per-process memory shows no steady growth, or the leak is found and fixed | T1 |
| S1 | As a Lazyfin user, I want the picture to stay sharp after I enlarge the window, so that fullscreen looks right | After enlarging, frames are rendered at the new size (capped as now) without losing position | — |
| T2 | Crashes leave no shared memory behind | After SIGKILL, the next start removes Lazyfin's stale objects and no one else's | — |
| S2 | As a Lazyfin user, I want sound and picture in step, so that dialogue matches lips | Offset between flash and beep, captured from the actual screen and audio output, is under 80 ms at start and after pause and seek | T1 |
| S3 | As a Lazyfin user, I want to switch audio tracks while watching, so that I can choose the language | With two tracks, the choice audibly changes without restarting direct play | T1 |
| S4 | As a Lazyfin user, I want next/previous and the queue from the cinema view, so that I can binge a season | `n`/`p` change episode and stay in cinema; queue opens and returns to the video | T1 |
| S5 | As a Lazyfin user, I want my position saved even if I close the terminal, so that I can resume elsewhere | SIGTERM and SIGHUP send Jellyfin a final stopped report with the position | — |
| S6 | As a Lazyfin user, I want a failed playback to leave me where I was, so that I can try something else | After a failure the previous page is shown with the reason | — |
| S7 | As a Lazyfin user, I want to jump between chapters, so that I can find a scene | Chapter keys and list work on a file with chapters | T1 |
| S8 | As a Lazyfin user, I want resuming in `--demo` to show a picture quickly, so that the demo is convincing | Picture within 2 s of resuming | — |
| S9 | As the stakeholder, I want one command that builds and tests, so that integration failures show early | `scripts/ci.sh` fails on any warning or test failure | — |

**Blocked**
- Verification in kitty: not installed, and we don't install software unasked.
- Verification against a real Jellyfin server: only the stakeholder can sign in. Their feedback is the test.

## Sprints

| Sprint | Goal | Backlog |
|---|---|---|
| 0 | A repeatable, safe way to prove things work | T1, S9 |
| 1 | Video playback holds up | D1, S1, T2 |
| 2 | Audio is proven | S2, S3 |
| 3 | Controls and Jellyfin are dependable | S4, S5, S6 |
| 4 | Advanced playback | S7, S8 |
| 5 | Release | performance, release retrospective |

Sprints end when their increment has been demonstrated, not on a date.

## Board

| Backlog | Ready | In Progress | Code Review | Integration Testing | Done |
|---|---|---|---|---|---|
| all | | | | | |
