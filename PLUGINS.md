[#](#) Plugin API

Lazyfin supports Lua plugins for playback automation, library management, custom commands, themes, overlays and integrations with external services.

The API is experimental (`lazyfin.api == 0`) and may change without backwards compatibility.

## Getting started

Place a `.lua` file in `~/.config/lazyfin/plugins/`. Plugins can be enabled, disabled and configured in Settings. Select **Reload** (or press `r`) to reload plugins without restarting Lazyfin.

The `lazyfin` global provides the API. No imports are required.

For example, save the following as `sleep.lua` to add a command that pauses playback after 30 minutes:

```lua
lazyfin.command("Sleep timer", function()
  lazyfin.after(30 * 60, function()
    lazyfin.player.pause(true)
  end)
  lazyfin.notify("Playback will pause in 30 minutes")
end)
```

See [example plugins](../examples/plugins/) for complete implementations of a sleep timer, watchlist and playback history.

## Execution model

Each plugin runs in a separate process with its own Lua environment. Callbacks within a plugin run sequentially; a blocking request delays subsequent events for that plugin.

The Lua base, `string`, `table` and `math` libraries are available. Direct process and network access is unavailable, as are `io`, `os`, `require`, `load` and `print`. Use the storage, web and socket APIs instead; files are limited to [those the plugin names](#files).

An unhandled error or an event handler exceeding its execution deadline disables the plugin until it is reloaded or Lazyfin restarts. The normal deadline is two seconds; web requests and large transfers receive additional time. On shutdown, Lazyfin waits up to two seconds for plugins to finish. Notifications are not displayed during shutdown.

Unless otherwise specified, times are expressed in seconds, indices are one-based, and absent optional fields are `nil`. Functions that report operational errors generally return `nil, message`. Playback control commands do not return confirmation that the requested operation has completed.

## Events

`lazyfin.on(event, fn)` registers a callback receiving an event table. Multiple callbacks can be registered for the same event.

```lua
lazyfin.on("end", function(event)
  if event.reason == "finished" then
    lazyfin.notify("Finished " .. event.title)
  end
end)
```

Playback events include `title` and, for recognised library items, the identifying metadata described under [Library items](#library-items). They may also include `user`, the Jellyfin account name.

| Event | Additional fields | Description |
|---|---|---|
| `launch` | — | Plugin loaded, enabled or reloaded |
| `quit` | — | Before shutdown, disabling or reloading |
| `start` | `position`, `audio_only` | Playback started |
| `progress` | `position`, `duration`, `paused` | Position changed by at least one second since the previous progress report |
| `pause`, `resume` | `position`, `duration`, `paused` | Pause state changed |
| `end` | `position`, `reason` | Playback ended; reason is `finished`, `stopped` or `failed` |
| `track` | `audio`, `subtitle` | Track selection changed; values are track IDs or `nil` |
| `speed` | `speed` | Playback speed changed |
| `volume` | `volume` | Volume changed; zero when muted |
| `chapter` | `chapter`, `chapter_name` | Current chapter changed |
| `subtitle` | `text`, `start`, `end` | Displayed subtitle changed; fields are absent when cleared |
| `select` | Item metadata, `title` | Library selection remained unchanged for half a second |
| `open` | Item metadata, `title` | Item or its contents opened |

`duration` may be absent when unknown. Subtitle events are available for text subtitles in the native player only. The playback `end` event precedes `quit` on normal application shutdown.

## Playback

### `lazyfin.player`

| Function | Description |
|---|---|
| `state()` | Returns the current playback state, or `nil` |
| `pause(paused)` | Pauses with `true`, resumes with `false` |
| `seek(seconds)` | Seeks to an absolute position |
| `seek_by(seconds)` | Seeks relative to the current position |
| `stop()` | Stops playback |
| `speed(multiplier)` | Sets playback speed (`1` is normal speed) |
| `volume(percent)` | Sets volume as a percentage |
| `toggle_mute()` | Toggles mute |
| `audio(id)` | Selects an audio track; `nil` disables audio |
| `subtitle(id)` | Selects a subtitle track; `nil` disables subtitles |
| `chapter_by(n)` | Moves by `n` chapters; negative values move backwards |
| `add_subtitle(text, title, language)` | Adds SRT, ASS or WebVTT subtitle contents; native player only |
| `clip(start, stop)` | Base64 MP3 of the selected audio track between two times, at most 60 seconds; `nil, message` on failure |
| `screenshot(at)` | Base64 JPEG, without subtitles, at `at` seconds or the current position; `nil, message` on failure |
| `next()` | Requests the next queue item |
| `previous()` | Requests the previous queue item |

`next()` and `previous()` return `true` when the request is submitted, or `nil, message` on failure. Track IDs are obtained from `state().tracks`, not from array indices. The title and language arguments to `add_subtitle` are optional.

### Playback state

`lazyfin.player.state()` returns the playback metadata and the following fields as they become available:

| Field | Type | Description |
|---|---|---|
| `position` | number | Current position |
| `duration` | number | Total duration, if known |
| `paused` | boolean | Pause state |
| `speed` | number | Playback speed multiplier |
| `volume` | number | Volume percentage |
| `tracks` | table[] | Available audio and subtitle tracks |
| `chapters` | table[] | Chapters reported by the server |
| `subtitle_line` | string | Currently displayed subtitle text, if any |

Each track has `id` (integer), `kind` (`audio` or `subtitle`), `label`, `language` (empty string if unknown) and `selected` (boolean). Each chapter has `name` and `start`.

```lua
local state = lazyfin.player.state()
if state then
  for _, track in ipairs(state.tracks or {}) do
    if track.kind == "subtitle" and track.language == "eng" then
      lazyfin.player.subtitle(track.id)
      break
    end
  end
end
```

## Library and queue

### `lazyfin.library`

These functions require a signed-in Jellyfin session and return `nil, message` on failure.

| Function | Returns |
|---|---|
| `search(text)` | Matching items |
| `resume()` | Items available to resume |
| `next_up()` | Upcoming episodes |
| `latest()` | Recently added items |
| `children(id)` | Children of an item or container |
| `libraries()` | Libraries, each with `id`, `name` and `kind` |
| `item(id)` | A single item |
| `set_watched(id, on)` | `true` on success |
| `set_favorite(id, on)` | `true` on success |

Item collections are Lua arrays. The `on` argument is a boolean.

### Library items

| Field | Description |
|---|---|
| `id` | Jellyfin item ID |
| `kind` | Lowercase item type, e.g. `movie` or `episode` |
| `name` | Item name |
| `original_title` | Title in the original language, if the server knows it |
| `year` | Release year |
| `series`, `series_id` | Series name and ID |
| `season`, `episode` | Season and episode numbers |
| `imdb`, `tmdb` | External IDs for the item itself, not its parent series |
| `position`, `duration` | Playback position and runtime |
| `watched`, `favorite` | Boolean user flags |

Only `id`, `kind` and `name` are guaranteed in identifying metadata. Library and queue entries also include `position`, `watched` and `favorite`; other fields depend on the item and available metadata.

### Queue

| Function | Description |
|---|---|
| `lazyfin.play(id)` | Requests playback from the saved position |
| `lazyfin.queue.add(id)` | Appends an item to the queue |
| `lazyfin.queue.play_next(id)` | Inserts an item to play next |
| `lazyfin.queue.list()` | Returns `{ items, current }`, with a one-based current index |

The first three return `true` when the request is submitted, or `nil, message` on failure.

## Commands and interface

Lazyfin manages navigation, scrolling, filtering, resizing and key help. Plugins provide content and callbacks rather than drawing or handling terminal input directly.

- `lazyfin.notify(text)` displays a one-line notification.
- `lazyfin.command(name, fn, key)` registers a command in Settings. The optional key is used if available and appears in key help.
- `lazyfin.item_command(name, fn, kinds)` adds an action to an item's page (`i`). The callback receives a library item. Omit `kinds` (or supply an empty array) to offer the action for all item types.
- `lazyfin.prompt(label, fn, options)` prompts for text and calls `fn(text)` on submission. Set `options.secret = true` to mask input.
- `lazyfin.confirm(question, fn)` presents a Yes/No choice and calls `fn(boolean)`.

### Lists

`lazyfin.list(title, spec)` opens a searchable list. The specification accepts:

| Field | Description |
|---|---|
| `items` | Array of entries, or a function returning one |
| `show` | Optional `fn(item)` returning a title or `{ title, detail, poster }` |
| `open` | Optional `fn(item)` invoked on Enter |
| `actions` | Optional mapping of keys to `{ label, fn }`; each callback receives the selected item |

`poster` is a Jellyfin item ID. Artwork is displayed alongside the list on terminals supporting graphics. The list refreshes after a custom action if it is still active; use an `items` function to reflect changes in underlying data. Press `/` to filter entries.

```lua
lazyfin.command("Resume watching", function()
  local items, err = lazyfin.library.resume()
  if not items then return lazyfin.notify(err) end
  lazyfin.list("Resume watching", {
    items = items,
    show = function(item)
      return { title = item.name, poster = item.id }
    end,
    open = function(item) lazyfin.play(item.id) end,
  })
end)
```

### Overlays

`lazyfin.overlay(spec)` creates an overlay on library pages and terminal video. It returns a handle with `overlay:update(spec)` and `overlay:remove()` methods. Updates replace the entire specification.

| Field | Description |
|---|---|
| `text` | Text; supports multiple lines and wrapping |
| `poster` | Jellyfin item ID for artwork |
| `height` | Artwork height in terminal rows (default 10) |
| `at` | Anchor position (default `top-right`) |
| `select` | Optional callback `fn(text, first, last)` for text selection |

Valid anchors: `top-left`, `top`, `top-right`, `left`, `center`, `right`, `bottom-left`, `bottom`, `bottom-right`.

Overlays at the same anchor stack. They persist until removed or the plugin is disabled, appear beneath native menus and dialogs, and are not displayed in external mpv windows. Without terminal graphics, only the text is displayed. A specification containing neither text nor artwork hides the overlay.

```lua
local overlay = lazyfin.overlay({ text = "Hello", at = "bottom" })
overlay:update({ text = "Updated", at = "bottom" })
overlay:remove()
```

For selectable overlays, press `O` to enter selection mode, Tab or Shift-Tab to move between words, `v` to begin a range, Enter to submit and Esc to exit. The callback receives the selected text and its one-based first and last word indices. Chinese and Japanese characters are individually selectable. A selection cannot span overlays. Changing the text resets the selection cursor; removing selectable text exits selection mode. Other playback keys remain available.

### Themes

`lazyfin.theme(name, colours)` registers a theme in Settings. Each colour role accepts a `"#rrggbb"` string or a table with `fg`, `bg`, `bold` and `underline` fields.

Supported roles: `text`, `accent`, `dim`, `strong`, `bad`, `alarm`, `rule`, `sel`, `held`, `field`, `fieldOn`, `keycap`, `surface`. The `text` role sets the base style and `sel` styles the selection cursor. Unspecified roles inherit the Mono theme. Themes require at least 256 colours and are unavailable under `NO_COLOR`. The user's symbol settings are unaffected.

## Storage, secrets and utilities

| Function | Description |
|---|---|
| `lazyfin.storage.get(key)` | Retrieves a stored value, or `nil` if absent |
| `lazyfin.storage.set(key, value)` | Stores a JSON-compatible value; `nil` deletes it. Returns `true` on success |
| `lazyfin.storage.all()` | Returns all stored key/value pairs |
| `lazyfin.secret(name)` | Retrieves a plugin-specific secret, or `nil` if unset |
| `lazyfin.json.encode(value)` | Encodes a Lua value as JSON |
| `lazyfin.json.decode(text)` | Decodes JSON into Lua values |
| `lazyfin.now()` | Unix time in seconds |
| `lazyfin.pid` | Plugin process ID |
| `lazyfin.api` | API version (`0`) |

Storage and JSON operations return `nil, message` on failure. Storage is persistent and isolated by plugin, under `~/.local/share/lazyfin/plugins/` by default. Consecutively indexed tables starting at 1 encode as arrays; other tables, including empty tables, encode as objects. JSON `null` decodes to `nil`.

Calling `secret(name)` makes the name available for configuration in Settings. Secrets are stored separately under `~/.local/share/lazyfin/secrets/`, with user-only permissions but without encryption. Lazyfin redacts configured secrets from notifications and errors. Plugins must avoid copying them into ordinary storage or transmitting them to unintended recipients.

### Timers

- `lazyfin.after(seconds, fn)` schedules a one-shot callback and returns a timer ID.
- `lazyfin.every(seconds, fn)` schedules a recurring callback and returns a timer ID.
- `lazyfin.cancel(id)` cancels a timer.

Callbacks take no arguments. Timers run through the plugin's event loop and may be delayed by other callbacks.

## Web requests

Declare permitted destinations in comments at the top of the plugin file:

```lua
-- site: api.example.com
-- home site: nas.local:8443
-- home site: 127.0.0.1:8765
```

Hostnames must match exactly; wildcards are not supported. The default port is 443. Local and reserved addresses require `home site`; a device with a public address is not classified as local.

Requests use HTTPS, except that `http://` is allowed for a `home site` named `127.0.0.1`, `[::1]` or `localhost`. Give its port in the site line as the URL has it: plain HTTP's default is 80, a site's is 443. HTTPS never redirects to plain HTTP.

`lazyfin.web(request)` accepts a table with `url` and optional `method`, `headers`, `body` and `retry` fields. Supported methods are GET, HEAD, POST, PUT, PATCH and DELETE. The response contains `status` (number), `headers` (lowercase names) and `body` (text). HTTP error statuses are returned normally; transport or policy failures return `nil, message`. Invalid UTF-8 in response bodies is replaced.

```lua
-- site: api.example.com
local response, err = lazyfin.web({
  url = "https://api.example.com/status",
  headers = { Accept = "application/json" },
})
if not response then
  lazyfin.notify(err)
elseif response.status == 200 then
  local data, decode_error = lazyfin.json.decode(response.body)
  -- Use data or handle decode_error.
end
```

### REST client

`lazyfin.rest(base, headers)` returns a client with these methods (use dot notation):

| Method | Arguments |
|---|---|
| `get`, `delete` | `path, query` |
| `post`, `put`, `patch` | `path, body, query` |

Query parameters are URL-encoded. Table bodies are JSON-encoded and default to `Content-Type: application/json`. Successful responses return decoded JSON when the response content type contains `json`, otherwise text. Empty responses and JSON `null` return `true`. Invalid JSON returns `nil, message`. Non-2xx responses return `nil, message, status`; transport failures return `nil, message`.

```lua
-- site: api.example.com
local key = lazyfin.secret("api_key")
if not key then return end
local api = lazyfin.rest("https://api.example.com/v1", {
  ["Api-Key"] = key,
})
local result, err, status = api.get("search", { q = "heat" })
if err then lazyfin.notify(err) end
```

### Network policy and limits

TLS certificates are verified against the system trust store. Redirects must target declared sites. On cross-site redirects, request headers are discarded except `Accept`, `Accept-Language`, `Content-Type` and `User-Agent`. Lazyfin does not attach Jellyfin credentials, cookies or proxy settings.

| Limit | Value |
|---|---|
| Request and response body | 256 MiB each (after decompression) |
| Redirects | 5 |
| Time per attempt | 10 minutes |
| Network inactivity | 10 seconds |

Large bodies can consume substantially more memory than their encoded size. Avoid transferring large media files through this API. With `retry = true` (enabled by the REST client), GET and HEAD requests may be retried twice on HTTP 429 or 503 when `Retry-After` is at most 30 seconds. Other callbacks cannot run in the same plugin while a request is pending.

## Local sockets

Declare each permitted Unix socket in a comment at the top of the plugin:

```lua
-- socket: service.sock
```

Relative names are resolved under `$XDG_RUNTIME_DIR`, or `$TMPDIR` where that is unset; absolute paths are accepted. Parent-directory components (`..`) are prohibited.

`lazyfin.socket(name)` returns a connection or `nil, message`. The connection provides `send(bytes)` (returns `true` on success), `receive(count)` (returns exactly `count` bytes) and `close()`. Use dot notation. Send and receive return `nil, message` on failure and close the connection. Each operation has a two-second deadline; receives are limited to 1 MiB. Binary data is preserved. Connections close when the plugin is disabled or Lazyfin exits.

```lua
local socket, err = lazyfin.socket("service.sock")
if not socket then return lazyfin.notify(err) end
-- Exchange protocol messages using socket.send and socket.receive.
socket.close()
```

**Security:** Socket access grants the capabilities of the service listening on that socket. Access to services such as Docker or D-Bus can allow arbitrary code execution under the user's account or beyond it. Only install plugins you trust with their declared destinations. Plugins do not receive the Jellyfin access token.

## Files

Declare each file or folder in a comment at the top of the plugin:

```lua
-- read: ~/Videos
-- write: ~/Documents/words.tsv
```

A path is absolute or starts with `~/`, and a folder covers everything in it. `write` also allows reading. Symlinks and `..` are resolved before the check. Lazyfin's configuration folder (the session token and the plugins), the plugin secrets and `/proc` are always refused.

| Function | Description |
|---|---|
| `lazyfin.files.list(dir)` | Sorted names |
| `lazyfin.files.size(path)` | Size in bytes |
| `lazyfin.files.read(path, offset, length)` | Bytes from a zero-based offset; both optional. At most 64 MiB a call |
| `lazyfin.files.write(path, data)` | Replaces the file's contents and returns `true`; does not create folders |

Failures return `nil, message`.

**Security:** write access to a shell start-up file or autostart folder lets a plugin run programs under your account, which defeats the refusals above.

## Subtitle filters

`lazyfin.filter("subtitle.line", fn)` registers a filter for text subtitles in the native player. The callback receives `{ text, start, end }` and may return a replacement string, a table containing replacement `text`, or `nil` to leave the line unchanged. Return an empty string to suppress the line.

```lua
lazyfin.filter("subtitle.line", function(line)
  return (line.text:gsub("%[.-%]", ""))
end)
```

Filters run in registration order within each plugin and in plugin-name order across plugins. Lines are submitted up to ten seconds before display. Playback does not wait for a filter: late or missing results leave the original text in place. Lines already displayed, including those encountered immediately after starting or seeking, are not modified. Replacement text is limited to 2,000 characters.

Input text contains no markup. Replacements preserve line-level positioning and styling but not inline styling such as individual italic or coloured words. Bitmap subtitles (PGS, DVD, DVB) and mpv playback are not supported by this API.

## Name filters

`lazyfin.filter("item.name", fn)` renames library items as Lazyfin shows them. The callback receives a library item and returns its new name, or `nil` to leave it unchanged. The server is not changed: lists keep the server's sort order, and `lazyfin.library` results keep the server's names.

```lua
lazyfin.filter("item.name", function(item)
  if item.kind == "series" then return item.original_title end
end)
```

## Examples

- [history.lua](../examples/plugins/history.lua) — playback history
- [watchlist.lua](../examples/plugins/watchlist.lua) — persistent lists and item commands
- [sleep.lua](../examples/plugins/sleep.lua) — timers and playback control
