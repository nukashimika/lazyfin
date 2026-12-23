[#](#) Sprint board

## Organization

```
Stakeholder (human)
└── main — Scrum Master, commits
    ├── owner     — Product Owner
    ├── architect — Principal Architect
    ├── graphics  — Video Pipeline
    ├── audio     — Audio Pipeline
    ├── jellyfin  — Jellyfin Integration
    ├── tui       — TUI
    ├── qa        — QA
    └── devops    — DevOps
```

Nine agents, one per role. All deployed in every sprint.

## Deployment schedule

| Sprint | Goal | Lead | Reviewer of the lead |
|---|---|---|---|
| 0 | Mobilization | `architect` | `audio` |
| 1 | Local video | `graphics` | `qa` |
| 2 | Audio and sync | `audio` | `qa` |
| 3 | Controls and TUI | `tui` | `owner` |
| 4 | Jellyfin | `jellyfin` | `qa` |
| 5 | Subtitles, hardware, speed | `graphics` | `architect` |
| 6 | Readiness, mpv removal | `qa` | `devops` |

## Board

Story detail is in `PRODUCT_BACKLOG.md`.

| Todo | In progress | Review | Done |
|---|---|---|---|
| N36 leftovers, N40, N42-N46, N55, N35 | N65 SDL3 (`audio`, `graphics`, `devops`), N02 (`audio`), N10 (`devops`) | N25, N26 (`qa`), N00 (`owner`), N11-N14, N34 (opt-in, not accepted) | N01, N41, N64 |

Sprint totals wait for re-estimates from the new role owners.
