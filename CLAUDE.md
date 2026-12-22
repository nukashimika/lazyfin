# Lazyfin — shared rules

Keyboard-first Jellyfin TUI in Haskell (Brick/Vty), playback via mpv.
Process, roles, board and Definition of Done: `docs/AGILE.md` (read it first).
Four agents: `main` (Scrum Master, playback), `graphics` (rendering), `audio` (sync), `owner` (product, UX, Jellyfin).

## Working together
- Talk peer-to-peer with SendMessage. Short messages: context, issue, proposal, action needed. No status chatter.
- Anyone may challenge anything. Argue with evidence. Never invent results, messages or API behaviour.
- Shared types live in `src/Core/`. Announce breaking changes before making them.
- One writer per file at a time; agree the hand-over with whoever is editing it.
- Only `main` commits (small, one story each); never push. Do not spawn further agents.

## Build
All Cabal state stays in the project, but build directories go under `/tmp` (`/home` is nearly full: check `df` first):

    CABAL_DIR="$PWD/.cabal-home" cabal build --builddir=/tmp/<you>-build all
    CABAL_DIR="$PWD/.cabal-home" cabal test  --builddir=/tmp/<you>-build

Judge your change on committed code plus your own files. See each new check fail before trusting it.

Temporary files go in the session scratchpad or /tmp. Never write elsewhere outside the project.

## Code
- Simplest thing that works: no speculative abstraction, few small modules, minimal deps.
- ADTs, pure logic, explicit errors. No blocking I/O in the Brick event handler.
- Tokens and passwords never appear in logs, errors, `Show` output, fixtures or process argv.
- Say which it is: compiles / tested on mocks / tested on a real server.
