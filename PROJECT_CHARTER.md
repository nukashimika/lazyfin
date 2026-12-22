# Operation We Have MPV at Home

**Goal:** Lazyfin plays Jellyfin media with its own FFmpeg-based engine. No mpv, VLC or external player, and no
shelling out to ffmpeg/ffplay for playback (test fixtures may be generated with the ffmpeg CLI).

**Done when:** the client plays through the native engine and the mpv dependency is removed.

**Must not regress:** video inside the terminal, controls, tracks, subtitles, chapters, speed, queue, resume,
reporting, remote control, and the token never reaching argv, logs or errors.

## Team

Nine agents, one per role (stakeholder directive); this table supersedes the roles in `docs/AGILE.md`.

| Agent | Role | Writes |
|---|---|---|
| `main` | Scrum Master | management documents; commits |
| `owner` | Product Owner | `PRODUCT_BACKLOG.md` |
| `architect` | Principal Architect | `ARCHITECTURE.md`, `cbits/*.h` |
| `graphics` | Video Pipeline | demux, video and subtitle C, `Terminal/Graphics.hs` |
| `audio` | Audio Pipeline | audio and clock C |
| `jellyfin` | Jellyfin Integration | `src/Jellyfin/`, network C |
| `tui` | TUI | `Playback/Native.hs`, `src/UI/`, `app/` |
| `qa` | QA | `test/` |
| `devops` | DevOps | `lazyfin.cabal`, `scripts/`, packaging, `README.md` |

Team channel: `TEAM_COMMS.txt`, any topic (casual talk voluntary), written and read only through `scripts/comms.sh`.

Artifacts: `PRODUCT_BACKLOG.md`, `SPRINT_BOARD.md`, `ARCHITECTURE.md`, `SCRUM_LOG.md`, `RISK_REGISTER.md`,
`DEFINITION_OF_DONE.md`. Earlier process history stays in `docs/AGILE.md`.
