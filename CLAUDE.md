# Lazyfin — shared rules

Keyboard-first Jellyfin TUI in Haskell (Brick/Vty), playback via mpv.
Four equal comrades: lambda (architecture, integration, playback), designer (graphic design; owns the overall design plan), canvas (UI implementation), sputnik (Jellyfin API).

## Working together
- Talk peer-to-peer with SendMessage (names: `main` = lambda, `canvas`, `designer`, `sputnik`). Short messages: context, issue, proposal, action needed. No status chatter.
- Anyone may challenge anything. Argue with evidence. Never invent results, messages or API behaviour.
- Shared types live in `src/Core/`. Announce breaking changes before making them.
- One owner per file at a time: canvas `src/UI/`, sputnik `src/Jellyfin/` + `fixtures/`, designer `docs/DESIGN.md`, lambda `src/Core/`, `src/Playback/`, `app/`, `lazyfin.cabal`. Ask the owner for changes (new modules/deps: tell lambda).
- Do not commit; do not spawn further agents.

## Build
All Cabal state stays in the project. Use your own builddir to avoid clashing:

    CABAL_DIR="$PWD/.cabal-home" cabal build --builddir=dist-newstyle/<name> all
    CABAL_DIR="$PWD/.cabal-home" cabal test  --builddir=dist-newstyle/<name>

Temporary files go in the session scratchpad or /tmp. Never write elsewhere outside the project.

## Code
- Simplest thing that works: no speculative abstraction, few small modules, minimal deps.
- ADTs, pure logic, explicit errors. No blocking I/O in the Brick event handler.
- Tokens and passwords never appear in logs, errors, `Show` output, fixtures or process argv.
- Say which it is: compiles / tested on mocks / tested on a real server.
