# Lazyfin design

Owner: designer. `src/UI/` implements this; change it here first.

## 0. Why the first UI was rejected

- No navigation: libraries were rows inside Home, below the content, and gone once you left it.
- One undifferentiated column; two thirds of a wide terminal empty; no regions, no focus.
- Only a lone `?` hinted at what the keys do.
- Sort, filter and list position were invisible.
- Detail was a long flat list of actions, streams, chapters and cast.
- No artwork.

## 1. Model

Three regions: **sidebar** (where), **content** (what), **panel** (about the selected thing).

- One region has focus. One focus bar is on screen (§7), except in text input, which shows the terminal cursor.
- Each region scrolls on its own and keeps its own cursor.
- **In / out.** `l` `→` `enter` go in, `h` `←` `esc` go out: popup closes; panel → content; content → previous view; a destination's root → sidebar.
- The sidebar switches destination on `enter`/`l`, not on cursor movement. Unfocused, its cursor rests on the active destination.
- Each destination keeps its own view stack and cursor. `enter` on the active destination returns to its root.
- A popup holds all keys until closed.

## 2. Keys

One table (`UI.Keys`) drives dispatch, key bar and help.

| Keys | Action |
|---|---|
| `j` `↓` / `k` `↑` | next / previous |
| `g` `home` / `G` `end` | first / last |
| `^d` `^u` / `pgdn` `pgup` | half page / page |
| `tab` / `shift-tab` | next / previous region (skips hidden ones and a panel with nothing to scroll) |
| `1`-`9` | jump to the nth sidebar entry |
| `l` `→` | in: open a container; a playable item opens its detail view |
| `h` `←` `esc` `backspace` | out |
| `enter` | open a container, play or resume a playable item, run an action |
| `i` | detail view (containers too) |
| `p` / `P` | play (resume) / play from start; a container plays all |
| `*` / `w` | favorite / watched |
| `e` / `E` | add to queue / play next |
| `A` | add to playlist |
| `R` | record (Live TV); repeat (Now playing) |
| `t` | play on a device |
| `o` / `f` | sort / filter |
| `v` | posters or list |
| `r` | reload |
| `/` `H` `Q` `D` `S` | Search, Home, Now playing, Devices, Settings |
| `space` `[` `]` `{` `}` | pause, seek -10 s, +30 s, -1 min, +1 min |
| `n` `N` `s` | next, previous, stop |
| `f` (video view) | hide or show the controls |
| `c` | subtitles on/off |
| `a` `C` `b` `z` | audio, subtitle, chapter, speed popups |
| `<` `>` `,` `.` | slower, faster, previous chapter, next chapter |
| `-` `+` `m` | volume down, up, mute (on a device row `m` sends a message) |
| `d` `x` | remove from queue, shuffle |
| `O` | select words in a plugin's overlay, when one offers it |
| `T` `X` | cycle theme, sign out (confirm popup) |
| `?` / `q` `^c` | help / quit |

A key Lazyfin has no use for may run a plugin's command ([PLUGINS.md](PLUGINS.md)); help lists those under Plugins.

In a poster grid `h` `j` `k` `l` and arrows move between tiles; `h` on the first column goes out; `enter` opens or plays, `i` shows details.

Playback keys work everywhere while something plays and are inert otherwise. With a device as target they act on it, except in the video view, where they always act on the video shown.

In the video view `enter` pauses, `j` `k` `↑` `↓` set volume, `h` `l` `←` `→` seek and `esc` `q` leave. `f` hides the controls; a notice still takes one row. Music starting closes the view. `s` also stops a player that is still starting.

In the video view `n` and `p` (or `N`) change episode and stay there; `Q` opens the queue with the cursor on the playing entry, `v` returns to the video. Skip and queue appear among the video keys only when there is a queue.

A new player starts once the previous one has quit.

Video that fails to play returns from Now playing to the page it was chosen from, cursor where it was, with the reason as an error notice.

## 3. Shell

Width W, height H. Regions are separated by a one-cell rule `│` in *faint*. No outer border, no boxes around regions. Every column has 1 cell of left and right padding.

| W | Sidebar | Panel | Below content |
|---|---|---|---|
| >= 120 | 18 | clamp(W*3/10, 24, 56) | |
| 80–119 | 16 | same; none while a grid is shown below 104 | |
| 56–79 | 16 | none | preview strip if body >= 22 |
| < 56 | drawer: 18, only while focused | none | preview strip if body >= 22 |

Top to bottom: body; player line (only while something plays and Now playing is not shown); key bar. A notice replaces the key bar until the next key or 4 s; errors stay until the next key.

**Warning:** with no working audio device, a banner in *alarm* takes the top row.

**Preview strip:** faint `─` rule, small poster, title, meta, progress, first overview line. No focus. Not under a grid.

### Sidebar

```
 Home
 Search

 Movies
 Shows
 ...                libraries in server order

 Favorites
 History

 Now playing        only while playing
 Devices            only if canControlOthers
 Settings
```

One marker column, then the name; no icons, no headings; groups separated by a blank row. Names truncate with `…`.

### Content header

Left: title or crumb `Shows › Northern Line › Season 1`, bold; drop leading parts (`… › Season 1`) when too long. Right, *muted*, only what applies: filters and genre, sort as `Rating ↓` (omitted when default), position `37 / 2,413`. Filters, then sort, drop before the title is truncated.

### Key bar

`enter Play  i Details  * Favorite  w Watched  o Sort  f Filter            ? Keys`

Key *accent bold*, label *muted* and capitalised. Only keys that do something for the selection, at most 6, dropped from the right until they fit; `? Keys` stays at the far right. While an overlay has words to pick, `O Select text` comes first. No arrows or `tab`.

| Context | Pairs, in priority order |
|---|---|
| sidebar | `/` Search |
| playable item | `enter` Play/Resume, `P` From start, `i` Details, `e` Queue, `*` Favorite, `w` Watched |
| container | `p` Play all, `*` Favorite, `w` Watched, `o` Sort, `f` Filter |
| channel | `enter` Watch, `l` Guide, `*` Favorite |
| Now playing | `enter` Change, `space` Pause, `[ ]` Seek, `s` Stop, `n` Next; `v` Watch first while a video plays |
| queue row | `enter` Play, `d` Remove, `x` Shuffle, `R` Repeat |
| guide row | `R` Record / Cancel |
| device row | `enter` Control, `m` Message |
| plugin entry on an item's page | `enter` Choose, `esc` Back |
| popup | `enter` Choose, `/` Search where there is one, its own keys, `esc` Close |

## 4. Rows and tiles

```
▌◔ The Long Voyage Home                       2019  2h 14m
```

- Column 1 marker (§7), column 2 state: `✓` watched, `◔` `◑` `◕` partly watched (below a third, below two thirds, above; `◑` if the runtime is unknown), `▶`/`‖` playing/paused, `●` recording scheduled. Favorite is `★`, the first meta field. Watched rows are not greyed.
- Title takes all remaining width. Meta is right-aligned *muted*; fields drop, lowest priority first, until the title fits; only then `…`. At least 2 spaces between.
- Meta by kind, highest priority first: film: year, duration. Series/season/box set: `12 new`, year. Episode in its season: title `3. Name`, meta duration; elsewhere title `Series · Name`, meta `S1 E3`. Song: duration, artist. Album: artist, year. Programme: title `20:00–21:00  Name`.
- Continue watching: meta is an 8-cell progress bar and time left in a fixed 11-cell field, so bars line up.
- Section headings *bold*, one blank row above, never selectable. Keep 2 rows of context around the cursor.

**Poster grid** (films, shows, seasons, box sets, albums; where posters are drawn (§10), at least 3 columns): art 14x10, 12x9 or 10x7 cells by available height; 2 cells between; under it title on up to 2 lines, then state glyph and year *muted*. A blank row separates tile rows when it does not cost a visible row. The focus bar covers the title lines and a `▌` runs down the left of the art; unfocused, `›`.

## 5. Panel (preview)

Blank row, poster centred, blank, title (*bold*, up to 3 lines), meta `2019 · 2h 4m · PG-13 · ★ 7.2`, progress and time left if partly watched, genres *muted*, blank, overview. If the meta line does not fit, the certificate is dropped rather than wrapping the rating. Unknown parts are omitted. No action list: the key bar has the keys.

- Episode: series name above the title, `S1 E3` leads the meta. Song/album: artist under the title.
- A library or destination row previews nothing.
- Focused by `tab`: the title row carries the focus bar; `j` `k` scroll.

## 6. Screens

### Home

Continue watching (4), Next up (4), Recently added (8). Each fuller section ends with `All in progress ›`, `All next up ›`, `All recently added ›`, opening the whole list. Empty sections are omitted; Next up omits what Continue shows. Libraries are not on Home. All empty: `Nothing to continue yet`.

### Browsing

Grid or list per §4, header per §3. Music root: `Artists ›`, `Albums ›`, `Songs ›`. Live TV root: `Recordings ›`, blank, channels; `l` opens a channel's guide, `enter` watches.

### Detail view

Spans content and panel; sidebar stays. Art in a fixed left column, everything else in one scrolling column beside it (no gap between facts and actions). Without art, one column.

```
 Movies › Paper Lanterns

  [art 24x18]   Paper Lanterns
                2019 · 2h 4m · PG-13 · ★ 7.2
                ━━━━━━──────────  1h 19m left
                Drama

                A quiet story told over one long summer.

               ▌▶ Resume at 41:02
                  Play from start
                  Play transcoded

                  Audio       English - AAC 5.1
                  Subtitles   Off
                  Chapters    12

                Extras
                  …
                Cast
                  Ann Lee                       Mara
```

Text at most 72 cells wide, overview at most 6 lines. Only actions that apply. `Audio`, `Subtitles`, `Chapters` show the current value and open a popup. Plugins' entries for the item's kind follow them, after a blank row, before Trailers.

### Search

Field on row 1; results update shortly after typing stops, grouped by kind, empty groups omitted. Choosing Search or `/` focuses the field. `enter`/`↓` moves to results; `/` or `↑` on the first returns. `esc` clears, then goes out. No match: `No results for “…”`.

### Now playing

Destination; opens by itself when the user starts video (not for music, not on autoplay). Spans content and panel, art column as in Detail.

```
 Now playing

  [art]   Paper Lanterns
          2019

          41:02  ━━━━━━━━━━━━●──────────────  2:00:14

          ▶ Playing   Volume 80%

         ▌Audio       English                        a
          Subtitles   Off                            c
          Chapter     The harbour                    b

 Queue 2 / 8                                Repeat all
   ✓ Paper Lanterns                              2h 4m
   ▶ Northern Line · Stop 2                      S1 E2
```

The play method is not shown. Speed shows only when not 1, volume only when not 100 % (`Muted` at 0); the state line wraps if it must. Key letters *muted*. The queue scrolls; `enter` jumps; omitted for a single item. Live or unknown duration: `Live` instead of the bar. Nothing playing: `Nothing playing`.

### Player line

`▶ Paper Lanterns   ━━━━━━──────────────   41:02 / 2:00:14`
Glyph *accent*; speed only when not 1; no bar under 70 columns. Device target: `▶ Living room TV: Title`.

### Video view

The video takes the screen, with the player line and one row of keys or a notice under it. A list (audio, subtitles, speed, chapters) opens under the video, a third of the height at most.

### Plugin overlays

A box of text, a poster or both, placed at a corner, an edge or the centre of the video, or of the page above the bars. Boxes with the same place stack, a line apart; what does not fit is cut off. Text wraps. A poster needs real images and is left out elsewhere. Menus, prompts and help are drawn over overlays. They take no keys, and are not shown in the `--window` window.

Where a plugin offers it, `O` puts the cursor on a word: `tab` `shift-tab` next and previous, `v` begins or drops a range, `enter` hands the words to the plugin, `esc` ends. Other keys act as usual. In Chinese and Japanese each character counts as a word. A range stays in one overlay.

Rewritten subtitle lines look like any other line.

### Popups (sort, filter, audio, subtitles, speed, chapters, playlist, device, settings choices, plugins, confirm, message, help)

Centred, rounded border in *muted*, title in the top edge, width min(48, W-4), height to content up to H-4, then scrolls. Single choice: `●` current, `enter` applies and closes. Toggle lists (filters, genres): `enter`/`space` toggles, applies live, stays open. Choosing the current sort reverses it. Sign out confirms, cursor on Cancel. Help: width min(76, W-2), two columns (one under W 70), permission-filtered, `j` `k` scroll.

A text prompt is a field with `enter` Send and `esc` Cancel; a secret is masked and `enter` saves it.

A plugin's list narrows as you type after `/`, matching title or detail; `esc` clears before it closes. It may bind its own keys, and in a terminal with real images, at 70x16 or more, it shows the selected row's poster beside the rows.

### Settings, Devices

Settings: `Label   value` rows under *bold* headings Playback (autoplay, speed, audio delay, max bitrate if it can transcode), Language, Display (theme, ASCII only), Plugins (each with On, Off or Failed, then Reload; only with plugins installed), Account (user, server, version, Sign out); `enter` toggles or opens a popup. No panel.

Devices: device, `client · user`, now playing *muted*; `enter` takes or releases control; uncontrollable ones *faint* with `view only`.

### Sign in

```
            ╭─ Sign in ──────────────────────────────────╮
            │                                            │
            │  Server     http://media.local:8096        │
            │ ›Username   █                              │
            │  Password   ••••••••                       │
            │                                            │
            │      [ Sign in ]    [ Quick Connect ]      │
            ╰────────────────────────────────────────────╯
             On this network
               Attic        http://192.168.1.20:8096
 tab Next   enter Sign in   esc Quit
```

Width min(56, W-2), centred. Value areas are *surface* fields (underlined in mono/ASCII). The focused field has `›` and the cursor; the focused button the focus bar. Order: server, user, password, Sign in, Quick Connect, found servers. Choosing a found server fills Server and focuses Username. Busy: `Signing in…` replaces the buttons. Errors in *danger* above them. Before this screen, `Connecting…` centred.

### Quick Connect

Popup replacing the form: the code in half-block digits (the 3x3 shapes below, each column doubled), *accent*, 2 cells apart; plain if too wide; `In a signed-in Jellyfin app, open Settings › Quick Connect and enter this code.`; `Waiting for approval…`; `Cancel`.
`0 "█▀█","█ █","▀▀▀"` `1 "▀█ "," █ ","▀▀▀"` `2 "▀▀█","█▀▀","▀▀▀"` `3 "▀▀█"," ▀█","▀▀▀"` `4 "█ █","▀▀█","  ▀"` `5 "█▀▀","▀▀█","▀▀▀"` `6 "█▀▀","█▀█","▀▀▀"` `7 "▀▀█","  █","  ▀"` `8 "█▀█","█▀█","▀▀▀"` `9 "█▀█","▀▀█","▀▀▀"`
ASCII mode or a non-digit code: bold, spaced.

### Loading, empty, error

Centred in the region; sidebar and header stay. `Loading…` *muted* (a reload keeps old rows). Empty: what is missing, plus one *muted* line only if there is an action (`No favorites yet` / `* marks one`; `Nothing matches` / `f changes filters`). Error: the reason in *danger bold*, `r Retry` below.

## 7. Focus and selection

| State | Marker | Style |
|---|---|---|
| cursor, region focused (**focus bar**) | `▌` | *selection* |
| cursor, region unfocused | `›` | bold |
| active destination (sidebar unfocused) | `›` | *accent bold* |
| disabled | | *faint* plus words |

The focus bar is reverse video where there is no colour.

## 8. Themes

`prefTheme`: 0 **Dusk**, 1 **Terminal**, 2 **High contrast**, 3 **Mono**, then any a plugin offers (what it leaves out looks as in Mono; without 256 colours the built-in choice applies). `NO_COLOR` forces Mono. Dusk paints every cell, padding and unused space included, with *bg*.

| Role | Use | Dusk | Terminal (ANSI) | High contrast | Mono |
|---|---|---|---|---|---|
| bg | background | `#16161e` | default | black | default |
| text | body | `#d8d8e2` | default | bright white | default |
| muted | meta, labels | `#9090a6` | bright black | white | dim |
| faint | rules, disabled, empty bar | `#45455a` | bright black | white | dim |
| accent | keys, progress, active destination | `#e5b567` | yellow | bright yellow | bold |
| danger | errors | `#f7768e` | red | bright red | bold |
| selection | focus bar | `#16161e` on `#e5b567`, bold | black on yellow, bold | black on bright yellow, bold | reverse, bold |
| alarm | warning banner | white on `#c01c28`, bold | bright white on red | bright white on red | reverse, bold |
| card | plugin overlays | `#d8d8e2` on `#232330` | bright white on bright black | black on white | reverse |
| marked | words selected in an overlay | as selection | black on yellow, bold | black on bright yellow, bold | reverse, underlined |
| surface | fields, popups, placeholders | bg `#232330` | default | black | default |

Depth: `COLORTERM` `truecolor`/`24bit` → exact values; else `TERM` with `256color` → nearest; else Dusk behaves as Terminal. Bold and dim never carry state alone.

## 9. Glyphs

All one column wide.

| Meaning | Unicode | ASCII |
|---|---|---|
| focus / unfocused cursor | `▌` `›` | `>` `-` |
| watched / partial | `✓` `◔` `◑` `◕` | `v` `~` |
| playing / paused / recording | `▶` `‖` `●` | `>` `=` `R` |
| favorite | `★` | `*` |
| on / off | `●` `○` | `x` `.` |
| progress filled / empty / head | `━` `─` `●` | `=` `-` `o` |
| rules | `│` `─` | `\|` `-` |
| popup border | `╭╮╰╯─│` | `+ - \|` |
| crumb, more, ellipsis, separator | `›` `›` `…` `·` | `>` `>` `~` `-` |
| sort | `↑` `↓` | `^` `v` |
| speed | `×` | `x` |
| video progress head, big digits | `●` `█` | `o` `#` |
| password mask | `•` | `*` |

ASCII mode replaces every non-ASCII character in server text too.

## 10. Posters

Real images where the terminal has Kitty placeholders (Ghostty, kitty), asked for at the cells' own resolution. Elsewhere half blocks: `▀` with fg the upper pixel, bg the lower; request `poster id w (2*h)` and centre the result. Panel: up to min(18, 40 % of body) rows, width 4/3 of that; omitted under 8 rows. Detail/Now playing: up to 24x18. Visible items are requested first, then those likely to be shown next, a few at a time, and cached. Loading or none: a *surface* box of the same size with the first letter centred.

**Text-only** (fewer than 256 colours, Mono, ASCII, NO_COLOR): no boxes; grids become lists; detail and panel start with the title.

## 11. Code map

`UI.App` (start-up, key dispatch), `UI.State`, `UI.Model` (places, rows, pure transitions), `UI.Browse` (loading), `UI.Play`, `UI.Menus`, `UI.Layout` (geometry shared by drawing, scrolling and poster loading), `UI.Widgets` (row, bar, poster, placeholder, dialog, key hints, centred message), `UI.Content` (content, detail), `UI.Draw` (shell, popups), `UI.Overlay` (plugin overlays, word picking), `UI.SignIn`, `UI.SignInView`, `UI.Keys`, `UI.Theme`, `UI.Base`.
