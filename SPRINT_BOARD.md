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

Story detail is in `PRODUCT_BACKLOG.md`. Teammates are started when there is work for them.

| Status | Stories |
|---|---|
| Todo | N50, N70 |
| Doing | N55, N63, N28 |
| Review | |
| Done | N00, N01, N02, N10, N11, N12, N13, N14, N20, N21, N22, N23, N24, N25, N26, N27, N29, N30, N31, N32, N33, N35, N36, N40, N41, N44, N46, N51, N52, N56, N64, N65, N66, N67, N68, N34, N53, N42, N43, N61, N45, N47, N62, N54, N60, N69 |

Review means built, with an acceptance criterion not yet shown. N64 is superseded by N65.
