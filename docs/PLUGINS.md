# Plugins (experimental, api 0)

Anything here may change or be redesigned. Put a `.lua` file in
`~/.config/lazyfin/plugins/` to turn it on; remove it to turn it off.

```lua
lazyfin.on("start", function(e)
  lazyfin.player.seek_by(90)            -- skip an opening
  lazyfin.notify("Skipped the first 90 s of " .. e.title)
end)
```

| Event | Fields, besides `title` |
|---|---|
| `start` | `position`, `audio_only` |
| `progress` (at most one a second of playback) | `position`, `duration`, `paused` |
| `pause`, `resume` | as `progress` |
| `end` | `position`, `reason`: `finished`, `stopped` or `failed` |

| Call | Does |
|---|---|
| `lazyfin.notify(text)` | Shows one line |
| `lazyfin.player.pause(true or false)` | Pauses or resumes |
| `lazyfin.player.seek(seconds)`, `seek_by(seconds)` | Jumps |
| `lazyfin.player.stop()` | Stops playback |
| `lazyfin.api` | `0` |

Available: Lua's base, `string`, `table` and `math`. Not available: files,
processes, network, `require`, `load`, `print`. A plugin that raises an error or
takes more than 2 seconds over an event is switched off until Lazyfin restarts.

Each plugin runs in a process of its own, started from the Lazyfin program and
killed if it hangs. It never holds your Jellyfin token, and costs about 16 MB of
memory of its own. The two exchange lines of
JSON over the process's input and output.

## To do

**Foundation**
- [x] Load scripts from the plugins directory, one Lua state each
- [x] No file, process or module access
- [x] A plugin that fails or loops is switched off alone
- [x] Each plugin in its own process, so one cannot delay or crash another
- [x] A hang inside a built-in (a pathological string pattern) is stopped too
- [ ] Memory limit
- [ ] Operating-system sandbox for the process (today only Lua is restricted)
- [ ] A way to list, disable and reload plugins

**Events and control**
- [x] start, progress, pause, resume, end
- [x] pause, seek, stop, notify
- [ ] `end` when Lazyfin is quit during playback
- [ ] What is playing: id, type, series, season, episode, IMDb/TMDB ids
- [ ] Speed, volume, tracks, chapters, next, previous, queue

**For complex plugins** (design these against a watch history and a subtitle search, on paper first)
- [ ] Waiting calls that do not block other plugins (coroutines)
- [ ] Storage per plugin
- [ ] List screens with search, posters and progress; prompts
- [ ] Keys, commands and menu entries, shown in `?`
- [ ] Library: search, browse, next up, play, mark watched
- [ ] Web requests, JSON, declared permissions, secret settings
- [ ] Add a subtitle file to what is playing (needs engine work)
- [ ] The Jellyfin token and password are never handed to a plugin, including through URLs

**Before calling it stable**
- [ ] Two or three real plugins have used it
- [ ] Example plugins run by the tests
