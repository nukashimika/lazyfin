# Plugins (experimental, api 0)

Anything here may change or be redesigned. Put a `.lua` file in
`~/.config/lazyfin/plugins/` to install it (Lazyfin makes the folder). Settings lists the plugins found: Enter turns one off or on
(remembered) and sets its secrets; "Reload", or `r`, reads the folder again without restarting.

```lua
lazyfin.on("start", function(e)
  lazyfin.player.seek_by(90)            -- skip an opening
  lazyfin.notify("Skipped the first 90 s of " .. e.title)
end)
```

Every playback event has `title` and, for anything from your library, `id`, `kind`, `name`, `user`, and where they apply
`year`, `series`, `series_id`, `season`, `episode`, `imdb` and `tmdb` (the server's ids for that item itself; an
episode's are not its series').

| Event | Other fields |
|---|---|
| `start` | `position`, `audio_only` |
| `progress` (at most one a second of playback) | `position`, `duration`, `paused` |
| `pause`, `resume` | as `progress` |
| `end` | `position`, `reason`: `finished`, `stopped` or `failed` |
| `track` | `audio`, `subtitle`: the selected ids, `nil` when off |
| `speed` | `speed` |
| `subtitle` (the text on screen changed) | `text`, `start`, `end`; none of them when the text goes. Text subtitles in Lazyfin's own player only |
| `volume` | `volume` (0 when muted) |
| `chapter` (the server's chapters) | `chapter` (from 1), `chapter_name` |
| `select` (the selection has rested for half a second) | the item fields above; `title` is its name |
| `open` (its page or contents) | as `select` |
| `launch` | none; also after being turned on or reloaded |
| `quit` | none; playback's `end` comes first. Also before being turned off or reloaded |

Lazyfin waits at most 2 seconds for plugins when it quits, and shows nothing they say by then.

| Call | Does |
|---|---|
| `lazyfin.notify(text)` | Shows one line |
| `lazyfin.player.pause(true or false)` | Pauses or resumes |
| `lazyfin.player.seek(seconds)`, `seek_by(seconds)` | Jumps |
| `lazyfin.player.stop()` | Stops playback |
| `lazyfin.player.speed(x)`, `volume(percent)`, `toggle_mute()` | Sets speed or volume; mutes or unmutes |
| `lazyfin.player.audio(id)`, `subtitle(id)` | Selects a track by its `id` in `state().tracks`; `nil` turns it off |
| `lazyfin.player.chapter_by(n)` | Steps `n` chapters, back if negative |
| `lazyfin.player.add_subtitle(text, title, language)` | Shows the contents of an SRT, ASS or WebVTT file over what is playing; not with mpv |
| `lazyfin.storage.set(key, value)`, `get(key)`, `all()` | Kept between runs, one file per plugin in `~/.local/share/lazyfin/plugins/`; `nil` forgets a key |
| `lazyfin.secret(name)` | A value the user sets in Settings, such as an API key; `nil` until then. Asking lists the name there |
| `lazyfin.after(seconds, fn)`, `every(seconds, fn)`, `cancel(id)` | Timers, in seconds |
| `lazyfin.json.encode(value)`, `decode(text)` | To and from JSON; `nil` and a message on failure. A table counting from 1 is an array, any other (an empty one too) an object; JSON `null` decodes to `nil` |
| `lazyfin.player.state()` | What is playing now: the above with `position`, `duration`, `paused`, `speed`, `volume`, `tracks`, and `subtitle_line` while subtitle text is on screen; `nil` if nothing |
| `lazyfin.library.search(text)`, `resume()`, `next_up()`, `latest()`, `children(id)` | Items: the event fields plus `position`, `duration`, `watched`, `favorite` |
| `lazyfin.library.libraries()`, `item(id)` | The libraries (`id`, `name`, `kind`); one item |
| `lazyfin.library.set_watched(id, on)`, `set_favorite(id, on)` | Changes them on the server |
| `lazyfin.play(id)` | Plays an item, from where it was left |
| `lazyfin.player.next()`, `previous()` | Steps through the queue |
| `lazyfin.queue.add(id)`, `play_next(id)`, `list()` | Queues an item; `list()` gives `items` and `current` (counted from 1) |
| `lazyfin.overlay(spec)` | Puts a box over pages and video (see below) |
| `lazyfin.command(name, fn, key)` | Something you start: listed under the plugin in Settings, and, with a key Lazyfin does not use, on that key and in `?` |
| `lazyfin.list(title, {items, show, open, actions})` | A list, narrowed with `/`; `actions = { d = {"Remove", fn} }` adds a key. A row from `show` may have `detail` and `poster` (an item id), shown beside the list on terminals with graphics |
| `lazyfin.prompt(label, fn, {secret = true})`, `confirm(question, fn)` | A line of text; yes or no |
| `lazyfin.theme(name, colours)` | Offers a theme in Settings (see below) |
| `lazyfin.web{url, method, headers, body, retry}` | A request to one of the plugin's [sites](#web-requests): `status`, `headers`, `body` |
| `lazyfin.rest(base, headers)` | A client for an API at `base`: see [Web requests](#web-requests) |
| `lazyfin.filter("subtitle.line", fn)` | Rewrites [subtitle lines](#rewriting-subtitle-lines) before they show |
| `lazyfin.item_command(name, fn, kinds)` | An entry on the page of an item (`i`), of those `kinds` or of every kind; `fn` gets the item, as `library.item` gives it |
| `lazyfin.socket(name)` | Connects to a [local socket](#local-sockets) |
| `lazyfin.now()` | Seconds since 1970 |
| `lazyfin.pid` | The plugin's process id |
| `lazyfin.api` | `0` |

An overlay is what to show and where; Lazyfin draws it, and draws it again when the window changes size.

```lua
local o = lazyfin.overlay({ text = "Ends at 22:40", at = "top-right" })
o:update({ text = "Ends at 22:45" })   -- the whole spec again, not only what changed
o:remove()
```

`text` may have several lines; long ones wrap. `poster` is a library item's id and `height` its size in lines
(10 unless given); it needs a terminal that shows real images, elsewhere the text shows alone. `at` is `top-left`, `top`,
`top-right` (unless given), `left`, `center`, `right`, `bottom-left`, `bottom` or `bottom-right`; overlays in the same
place stack. A spec with neither `text` nor `poster` hides the overlay until an `update` gives it one. Overlays stay
until removed, or the plugin is turned off; they take no keys (but see below), sit under Lazyfin's own menus and dialogs, and are not
shown over video in mpv's own window.

With `select`, the words of an overlay can be picked:

```lua
lazyfin.overlay({ text = line, at = "bottom", select = function(text, first, last) look_up(text) end })
```

`O` begins, Tab and Shift-Tab move from word to word, `v` marks the start of a range, Enter calls the function with
the words picked and their numbers (from 1), and Esc ends it. Other keys keep working, so space still pauses. A range
stays within one overlay. In Chinese and Japanese text each character is picked like a word. When an update changes
the text, the cursor goes back to its start; when no such text is left, picking ends.

To pick from the subtitles, show each line as it comes and keep the last one up between lines:

```lua
local line
lazyfin.on("subtitle", function(e)
  if not e.text then return end
  local spec = { text = e.text, at = "bottom", select = function(text) lazyfin.notify(text) end }
  if line then line:update(spec) else line = lazyfin.overlay(spec) end
end)
lazyfin.on("end", function() if line then line:remove() line = nil end end)
```

A theme's `colours` name what they are for: `text` (the ground, usually with `bg`), `accent`, `dim`, `strong`,
`bad`, `alarm`, `rule`, `sel` (the cursor), `held`, `field`, `fieldOn`, `keycap`, `surface`. Each is `"#rrggbb"`
or `{ fg = , bg = , bold = , underline = }`; what is left out looks as in Mono. Themes show on 256-colour
terminals and up (others get Terminal) and never under `NO_COLOR`; symbols stay your setting.

Available: Lua's base, `string`, `table` and `math`. Not available: files,
processes, network (but [web requests](#web-requests) and [local sockets](#local-sockets)), `require`, `load`, `print`. A plugin that raises an error or
takes more than 2 seconds over an event is switched off until it is reloaded or Lazyfin restarts.

Secrets are kept in `~/.local/share/lazyfin/secrets/`, one file per plugin, readable by you only and not
encrypted. A plugin gets only its own. Lazyfin blanks them out of notices and errors; what a plugin does with
one otherwise, such as storing it, is up to the plugin.

Each plugin runs in a process of its own, started from the Lazyfin program and
killed if it hangs. It never holds your Jellyfin token, and costs about 16 MB of
memory of its own. The two exchange lines of
JSON over the process's input and output.

## Web requests

A plugin names the sites it talks to in the comments at the top of its file:

```lua
-- site: api.example.com
-- home site: nas.local:8443
```

Names are exact (no wildcards) and the port is 443 unless given. A listed site
receives whatever the plugin sends it.

Only HTTPS is used, with certificates checked against the system's. A redirect may go only to a listed
site, and on another one the plugin's headers are dropped (but `Accept`, `Accept-Language`, `Content-Type`
and `User-Agent`). Local and reserved addresses are refused except for a `home site`; a home device with a
public address is not recognised as local. No token, cookie or proxy is added.

`lazyfin.web` takes `url` and optionally `method` (`GET`, `HEAD`, `POST`, `PUT`, `PATCH`, `DELETE`),
`headers`, `body` and `retry`. Any HTTP status is an answer; `nil` and a message mean there was none.
Response header names are lower case. Bodies are text: bytes that are not UTF-8 are replaced.

```lua
local api = lazyfin.rest("https://api.example.com/v1", { ["Api-Key"] = lazyfin.secret("key") })
local found, why, status = api.get("search", { q = "heat" })
api.post("seen", { id = 12 })
```

The client has `get(path, query)`, `delete(path, query)`, `post(path, body, query)`, `put` and `patch`. A
table body is sent as JSON. A 2xx answer gives the decoded JSON, the text if it is not JSON, or `true` if
empty; anything else gives `nil`, a message and the status.

Limits: 256 MiB each way (after decompression), 5 redirects, and 10 minutes a try, in which the site may not
say nothing for more than 10 seconds. A plugin gets extra time for handling a body over 1 MiB. The size
limit keeps memory from being filled, but it is far from free: a body that size takes a few gigabytes while
it is passed on. A `GET` or `HEAD` with `retry` (as `rest` sets) is tried twice more on 429 or 503 when
`Retry-After` is at most 30 seconds. The plugin gets no other events while it waits.

## Local sockets

A plugin names the Unix sockets it talks to in the comments at the top of its file, one to a line:

```lua
-- socket: discord-ipc-0
```

A name that does not start with `/` is in `$XDG_RUNTIME_DIR`; `..` is not allowed. **A socket can give far more than it seems**: Docker's or D-Bus's lets a plugin run
programs as you. Install only plugins you would trust with that.

```lua
local s, why = lazyfin.socket("discord-ipc-0")
s.send(bytes)                  -- true, or nil and why
local head = s.receive(8)      -- exactly 8 bytes, or nil and why
s.close()
```

Bytes pass unchanged (see `string.pack`). `send` and `receive` wait at most 2 seconds, `receive` takes up to 1 MiB,
and a failure closes the connection. Connections close when the plugin is turned off or Lazyfin quits.

## Rewriting subtitle lines

```lua
lazyfin.filter("subtitle.line", function(line)
  return (line.text:gsub("%[.-%]", ""))   -- no sound descriptions
end)
```

`fn` gets `text`, `start` and `end` (seconds) and returns the new text, the table with its `text` changed, or
nothing to leave the line alone. An empty string hides it. Several filters run in the plugins' name order.

Lines are asked for up to 10 seconds before they show. Playback never waits: a line that comes back too late,
or not at all, shows as it was, and a line on screen never changes. That includes the line already up when
playback starts or after a seek. `text` has no markup; a changed line keeps what places and styles the whole
of it, and loses italics or colour within it. Text subtitles only, in Lazyfin's own player: not mpv, not
picture subtitles (PGS, DVD, DVB).

## Design rule for screens

A plugin says what a screen shows and what can be done on it. Lazyfin keeps the cursor, scrolling, search,
resizing, redraws and key help.

```lua
lazyfin.list("History", {
  items   = function() return history:all() end,
  show    = function(entry) return { title = entry.title, progress = entry.done, poster = entry.id } end,
  open    = function(entry) lazyfin.play(entry.id) end,
  actions = { d = { "Remove", function(entry) history:remove(entry.id) end } },
})
```

The same style for `prompt`, `confirm` and `overlay`. A lower layer of state and events only if a real plugin
cannot be written this way.

`examples/plugins/` has working examples: `history.lua`, `watchlist.lua`, `sleep.lua` and
[`discord.lua`](../examples/plugins/discord.lua) (Discord Rich Presence; setup is at the top of the file).

## To do

**Foundation**
- [x] Load scripts from the plugins directory, one Lua state each
- [x] No file, process or module access
- [x] A plugin that fails or loops is switched off alone
- [x] Each plugin in its own process, so one cannot delay or crash another
- [x] A hang inside a built-in (a pathological string pattern) is stopped too
- [x] A way to list, disable and reload plugins

**Events and control**
- [x] start, progress, pause, resume, end
- [x] pause, seek, stop, notify
- [x] `end` when Lazyfin is quit during playback
- [x] IMDb/TMDB ids
- [x] Timers (sleep timer, reminders, periodic sync)
- [x] Events for Lazyfin starting and quitting
- [x] Browsing events: an item selected or opened
- [x] Playback exposed in full:
  - [x] events for track, speed, volume and chapter changes
  - [x] read at any time: position, tracks, chapters, speed, volume, queue
  - [x] control speed, volume, mute, audio and subtitle tracks, chapters
  - [x] next, previous, queue and playing a chosen item

**Next: what the rest depends on**
- [x] A plugin can ask and get an answer (a result, or `nil` and an error)
- [x] The 2-second limit does not count time waiting on Lazyfin
- [x] Events carry user, media and series/episode ids

**For complex plugins** (design these against a watch history and a subtitle search, on paper first)
- [ ] Change data before it is used (`filter`):
  - [x] subtitle lines
  - [ ] anything else
- [x] The current time
- [x] Storage per plugin
- [x] Lists with search and posters, and prompts (no progress bars yet)
- [x] Search in plugin lists (`/`)
- [x] Poster of the highlighted row in plugin lists
- [x] Keys and commands, shown in `?`
- [x] Menu entries on items (on the item's page)
- [x] Overlays of text and images over menus and video, drawn by Lazyfin:
  - [x] test that they layer cleanly over video (they do; video must be drawn below text backgrounds)
  - [x] they take no keyboard input unless the plugin marks text selectable
  - [x] selectable text: a key enters, Tab and Shift-Tab move, Enter picks (also a range), Esc leaves; Esc and quit stay Lazyfin's
  - [x] the current subtitle line as text a plugin can show this way
  - [x] without graphics, text only
  - [x] redrawn on resize without asking the plugin
- [x] Library: search, browse, next up, play, mark watched
- [x] JSON
- [x] Secret settings
- [x] Web requests, made by Lazyfin and never by the plugin:
  - [x] the file declares its sites
  - [x] HTTPS only; redirects stay on listed sites
  - [x] home network addresses blocked unless allowed
  - [x] the Jellyfin token is never attached
  - [x] limits on time and response size
- [x] REST helper on top of web requests (`lazyfin.rest`): base address and headers set once, query and JSON
      encoding, failures as `nil` and a message, retry of reads when the server says to wait
- [x] Themes: a plugin can supply colours (symbols stay the user's)
- [x] Add a subtitle file to what is playing
- [x] Local sockets, named by the plugin like sites
- [x] The Jellyfin token and password are never handed to a plugin, including through URLs

**Later, not planned soon**
- [ ] Raw audio and video frames (visualisers, speech to text)

**Before calling it stable**
- [ ] Two or three real plugins have used it
- [x] Example plugins run by the tests
