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
| D1 | Defect: machine rebooted near full memory during testing, cause unknown | In a 20-minute playback run, Lazyfin, mpv, Ghostty and `/dev/shm` each grow less than 50 MB over the last 10 minutes, or the leak is fixed | T1 |
| S1 | As a Lazyfin user, I want the picture to stay sharp after I enlarge the window, so that fullscreen looks right | After enlarging or shrinking, frames are rendered at the new size (capped as now); position within 2 s, pause state kept | — |
| D2 | Defect (security): a user's mpv.conf could expose the token through a control socket, script or log | Real mpv with a hostile config opens no socket, runs no script | — |
| S2 | As a Lazyfin user, I want sound and picture in step, so that dialogue matches lips | Offset between flash and beep, captured from the actual screen and audio output, is under 80 ms (median of several) at start and after pause, seek and speed change | T1 |
| S3 | As a Lazyfin user, I want to switch audio tracks while watching, so that I can choose the language | With two tracks, the choice audibly changes without restarting direct play | T1 |
| T2 | Crashes leave no shared memory behind | After SIGKILL, the next start removes Lazyfin's stale objects and no one else's | — |
| S4 | As a Lazyfin user, I want next/previous and the queue from the cinema view, so that I can binge a season | `n`/`p` change episode and stay in cinema; `Q` opens the queue and `v` returns to the video | T1 |
| S5 | As a Lazyfin user, I want my position saved even if I close the terminal, so that I can resume elsewhere | SIGTERM and SIGHUP send a final stopped report within 5 s, also while paused | — |
| S6 | As a Lazyfin user, I want a failed playback to leave me where I was, so that I can try something else | After a failure the previous page is shown with the reason | — |
| S7 | As a Lazyfin user, I want to jump between chapters, so that I can find a scene | Chapter keys and list work on a file with chapters | T1 |
| S8 | As a Lazyfin user, I want resuming in `--demo` to show a picture quickly, so that the demo is convincing | Picture within 2 s of resuming | — |
| S9 | As the stakeholder, I want one command that builds and tests, so that integration failures show early | `scripts/ci.sh` fails on any warning or test failure | — |

**Defects found in review** (not estimated; they come before new stories)

| Id | Defect | Owner |
|---|---|---|
| D2 | Security: the user's `mpv.conf` could expose the token through a control socket, script or log | `main` |
| D3 | Shared memory and posters left behind on exit; a full `/dev/shm` stops the video | `graphics` |
| D4 | A dead frame pump freezes playback; two IPC writes can merge; cleanup skipped on exceptions | `audio` |
| D5 | Cinema keys can control another device; cinema state survives sign-out and music; stop ignored while starting; notices hidden with controls | `owner` |
| D6 | Terminal behind by more than 8 frames can blank; tall windows render oversized frames; slow links can stall the UI | logged |
| D7 | Two mpvs using shared memory share one object name, so frames can mix or a player crash (inferred from the shared name, not reproduced) | logged |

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

## Estimates (Planning Poker)

Each agent estimated without seeing the others'. The median was adopted and announced for objection.

| Item | main | graphics | audio | owner | Agreed | Why they differed |
|---|---|---|---|---|---|---|
| T1 | 5 | 5 | 8 | 5 | 5 | virtual-display risk |
| D1 | 3 | 5 | 5 | 8 | 5 | unknown cause |
| S1 | 3 | 3 | 3 | 5 | 3 | live resize of mpv unproven |
| T2 | 2 | 2 | 2 | 2 | 2 | |
| S2 | 5 | 8 | 8 | 8 | 8 | capturing picture and sound on one clock |
| S3 | 2 | 3 | 3 | 3 | 3 | |
| S4 | 3 | 3 | 3 | 2 | 3 | |
| S5 | 3 | 3 | 3 | 3 | 3 | |
| S6 | 3 | 2 | 2 | 2 | 2 | |
| S7 | 2 | 3 | 2 | 2 | 2 | |
| S8 | 2 | 3 | 3 | 3 | 3 | |
| S9 | 1 | 1 | 1 | 1 | 1 | |

Total 40 points. Sprint 0 commits T1 and S9: 6.

## Daily Scrum, iteration 1

| Agent | Previous | This iteration | Impediments |
|---|---|---|---|
| `main` | Video playback (before Scrum) | T1, S9, D2 | D2's first fix was rejected in review |
| `graphics` | Code review of the renderer | Review T1 and S9; D3 | kitty not installed |
| `audio` | Review of the mpv code; found D2 | Review D2; D4 once D2 is committed | T1 before S2 can be measured |
| `owner` | Product review; found D5 | D5 | No real server |

## Board

| Backlog | Ready | In Progress | Code Review | Integration Testing | Done |
|---|---|---|---|---|---|
| D7 | | | | D10 | T1 T2 S9 S1 S2 S3 S4 S7 S8 D8 S5 S6 D1 D2 D3 D4 D5 D6 |

D9: mpv's own shared-memory object stays behind when Lazyfin and mpv are both killed; a known limitation, not fixed.
D10: the server's default audio track is now honoured on direct play; tested on mocks only, so it stays in Integration
Testing until seen on a real server.

## Sprint 0 review

Goal: a repeatable, safe way to prove things work. **Met.**

| Item | Demonstrated |
|---|---|
| S9 | `scripts/ci.sh`: warnings are errors, 96 tests pass |
| T1 | `test/e2e/e2e.sh check`: 30 fps on screen, 0 of 17 blank samples; fails (0 fps, 17 of 17 blank, exit 1) with video disabled |
| D2 | Real mpv with a hostile configuration opens no socket and runs no script |
| D3–D5 | Tests that failed first now pass. Not tried by hand in a real terminal |

Not demonstrated: anything against a real Jellyfin server, on real graphics hardware, or in kitty.

## Sprint 0 retrospective

| Agent | Start | Stop | Continue |
|---|---|---|---|
| `main` | Reviewing a fix's escape routes, not just its diff | Writing checks without seeing them fail | Committing one reviewed item at a time |
| `graphics` | Writing the failing test first, with a fake for the awkward part | Spawning subagents; building on `/home` | Reviews with a concrete failure and `file:line` |
| `audio` | Checking free disk; a `/tmp` build directory each | Judging the shared tree while others are mid test-first | Testing a fix adversarially |
| `owner` | Checking free disk before building | Full shared-tree runs to judge one change | Stubs that reproduce current behaviour, so tests fail first |

**Actions for Sprint 1** (also in `CLAUDE.md`): build under `/tmp`; check `df /home` before building; judge a change on
committed code plus its own files; see each new check fail before trusting it.

## Measurements

**S2, audio/picture offset** (2026-12-22, `test/e2e/av.py lazyfin`; positive means sound is late; limit 80 ms):
at start -11 ms (-29..+5), after pause -6 ms (-32..+21), after a 30 s seek -8 ms (-59..+12). With 300 ms of delay added
on purpose it fails (+273..+310). Virtual display, software GL and a silent sink: this shows the pipeline is in step,
not the latency of a real monitor or sound card. Speed change was not measured.

**S2, with speed change** (quiet-start run, medians; 1-minute load 4.7 before, 13.7 after): start -32 ms, after pause -1,
after seek +20, at 1.5x -3, back at 1x -1. Passes. Single late-picture outliers remain (worst -157 ms; 4 of 34 pairs over
80 ms). An earlier run under two compiles failed at 1.5x (-105 ms); it has not repeated, and load alone does not explain
it, as the rig itself loads the machine.

**S3, audio track change** (`test/e2e/tracks.py`): heard English, Japanese, English; playback started once, never
stopped. With the menu closed instead of chosen, the check fails as it should.

**T2 and D9** (real kill and restart): 8 shared-memory copies left by a killed Lazyfin were all removed at the next start.
mpv removes its own object within 5 s when only Lazyfin is killed. It stays only when mpv is killed too: accepted as a
known limitation (D9, not fixed). D7: names differed between runs in this check, so a collision looks less likely than
first reported; cause of the difference unknown.

**D1, memory** (2026-12-22): a 20-minute soak passed the threshold, but Lazyfin grew about 8 MB a minute. A heap
profile showed list cells piling up: an unevaluated field kept every frame's shared-memory name. After the fix a
5-minute profile is flat (about 1.9 MB live). The earlier near-full memory and reboot are **not explained**.

## Daily scrum and retrospective, Sprints 1-3

| Who | Start | Stop | Continue |
|---|---|---|---|
| main | a daily scrum and retrospective at each sprint boundary (skipped since Sprint 0) | stating a cause before reproducing it (D1) | seeing each new check fail first |
| graphics | building and testing from HEAD plus only one's own files | running mpv while someone else is measuring | probing real mpv before designing around it |
| audio | recording machine load with every timing figure | letting tools pick shared resources (it took the `:0` display socket) | control runs that must fail |
| owner | a real-binary check for every UI story | leaving the shared tree red between a failing test and its fix | a failing test first, against today's behaviour |

Priority (Product Owner): S3 with D10, D8, S7, D6, D7.

Actions: timing runs get a quiet slot, arranged by the Scrum Master, and record the load; test tools use fixed,
checked resources only.

## Sprint 1-4 reviews

The sprints overlapped, so they are reviewed together.

| Sprint | Goal | Shown working | Met |
|---|---|---|---|
| 1 | Video playback holds up | resize re-renders at the new size; leak fixed; killed Lazyfin's leftovers swept | yes |
| 2 | Audio is proven | sync under 80 ms (median) incl. speed change; audio track switch | yes |
| 3 | Controls and Jellyfin are dependable | next/previous and queue from the video; position sent on SIGTERM/SIGHUP; failed video returns to the page | yes (S5, S6 by tests, not by hand) |
| 4 | Advanced playback | chapter keys and list; demo resumes with a picture and seeks | yes |

All on a virtual display with software rendering and a fake server.

## Sprint 5: release

On the final code: `scripts/ci.sh` 116 tests, no failures; `test/e2e/e2e.sh check 120` 30 fps, 0 of 17 blank samples,
Lazyfin 60 MB, mpv 482 MB, Ghostty 492 MB, no shared memory left behind.

## Release retrospective

**Value delivered:** video plays inside Lazyfin with working controls, tracks, chapters, queue and resume, and the
faults found on the way are fixed, one of them a way for the access token to be exposed through a user's mpv settings.

**Not proven:** the stakeholder's real server, GPU and speakers; kitty; SSH. Until the stakeholder watches something on
their own set-up, the value is demonstrated only in the rig.

**What went badly:** test tooling disturbed the stakeholder's desktop (the `:0` display socket); agents' test runs
collided twice; a memory leak passed the 20-minute threshold and was caught only by reading the trend; an earlier machine
reboot is still unexplained.

**Keep:** tests seen failing first; review by another agent; real-terminal checks for what unit tests cannot see.
**Change next time:** book the rig before using it; scope each run's processes to that run.

## Metrics

| Sprint | 0 | 1 | 2 | 3 | 4 |
|---|---|---|---|---|---|
| Points committed / completed | 6 / 6 | 10 / 10 | 11 / 11 | 8 / 8 | 5 / 5 |
| Points left of 40 | 34 | 24 | 13 | 5 | 0 |

Sprints overlapped, so per-sprint figures show what was finished, not a rate.

| Measure | Value |
|---|---|
| Cycle time | Sprint 0: 4-13 min. Later: start times were not recorded |
| Blocked | 2 verifications (kitty, real server); timing runs waited for a quiet machine |
| Defects | D1-D10: 8 fixed, D7 open (not reproduced), D9 accepted |
| Defects escaping a Done item | 1 (T1's rig did not check its port) |
| Integration failures after commit | 0 known |
| Technical debt | a redraw can wait one frame on a slow link; chapter list ignores the file's own chapters |
