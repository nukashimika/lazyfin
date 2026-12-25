-- Discord Rich Presence: what you watch or listen to, with progress, poster and links.
-- socket: discord-ipc-0
-- socket: app/com.discordapp.Discord/discord-ipc-0
-- socket: snap.discord/discord-ipc-0
-- site: api.themoviedb.org
--
-- SETUP (a few minutes, free)
--
-- 1. Install: copy this file into ~/.config/lazyfin/plugins/ and start Lazyfin.
--
-- 2. TMDB key (optional, for posters)
--      a. Sign up at https://www.themoviedb.org/signup and confirm the email.
--      b. Open https://www.themoviedb.org/settings/api, ask for a key, choose "Developer" (personal use)
--         and fill in the short form.
--      c. Copy the "API Key". The longer "API Read Access Token" works too.
--    With a key, TMDB sees which films and series you watch. Treat the key like a password.
--
-- 3. In Lazyfin, press S for Settings, choose "discord", then:
--      - "TMDB key" (if you got one): press Enter, paste, press Enter
--
-- Keep the Discord desktop app running (the website cannot show this). If nothing appears, check that
-- activity sharing is on: Discord's User Settings, "Activity Privacy".

local APP_ID = '1585529512928477204' 
local KEY = 'TMDB key'
local PATHS = { 'discord-ipc-0', 'app/com.discordapp.Discord/discord-ipc-0', 'snap.discord/discord-ipc-0' }

local hidden = lazyfin.storage.get('hidden') or false
local conn, playing, shown, sent, later, warned
local nonce = 0
local posters = {}

local function warn(why)
  if why ~= warned then lazyfin.notify('Discord: ' .. why) end
  warned = why
end

local function disconnect()
  if conn then conn.close() end
  conn, shown = nil, nil
end

-- One frame each way: opcode and length, little-endian, then JSON.
local function exchange(op, payload)
  local body = lazyfin.json.encode(payload)
  if not conn.send(string.pack('<i4i4', op, #body) .. body) then return disconnect() end
  local head = conn.receive(8)
  if not head then return disconnect() end
  local answer, length = string.unpack('<i4i4', head)
  local reply = lazyfin.json.decode(conn.receive(length) or '')
  if answer == 2 or not reply then
    warn(reply and reply.message or 'the connection closed')
    return disconnect()
  end
  return reply
end

local function connect()
  if conn then return true end
  for _, path in ipairs(PATHS) do
    conn = lazyfin.socket(path)
    if conn then break end
  end
  return conn ~= nil and exchange(0, { v = 1, client_id = APP_ID }) ~= nil
end

local function set(activity)
  if not connect() then return false end
  nonce = nonce + 1
  local reply = exchange(1, { cmd = 'SET_ACTIVITY', nonce = tostring(nonce), args = { pid = lazyfin.pid, activity = activity } })
  if not reply then return false end
  if reply.evt == 'ERROR' then warn(reply.data and reply.data.message or 'refused') end
  return true
end

local function tmdb(path)
  local key = lazyfin.secret(KEY)
  if not key then return nil end
  local long = #key > 40 -- a read access token; else a v3 key
  local api = lazyfin.rest('https://api.themoviedb.org/3', long and { Authorization = 'Bearer ' .. key } or nil)
  return (api.get(path, not long and { api_key = key } or nil))
end

-- The poster and links for what is playing; looked up once.
local function artwork(e)
  local found = posters[e.id or '']
  if found then return found end
  found = { buttons = {} }
  local path, id
  if e.kind == 'movie' then
    id = e.tmdb
    path = id and 'movie/' .. id
  elseif e.series_id then
    local series = lazyfin.library.item(e.series_id)
    id = series and series.tmdb
    path = id and 'tv/' .. id
  end
  if path then
    local page = e.season and tmdb(path .. '/season/' .. e.season)
    if not (page and page.poster_path) then page = tmdb(path) end
    if page and page.poster_path then found.image = 'https://image.tmdb.org/t/p/w500' .. page.poster_path end
    found.buttons[1] = { label = 'TMDB', url = 'https://www.themoviedb.org/' .. path }
  end
  if e.imdb then found.buttons[#found.buttons + 1] = { label = 'IMDb', url = 'https://www.imdb.com/title/' .. e.imdb } end
  if e.id then posters[e.id] = found end
  return found
end

-- Discord wants 2 to 128 bytes; cut between characters.
local function fit(s)
  if not s then return nil end
  if #s > 128 then
    local cut = 125
    while cut > 0 and (s:byte(cut + 1) & 0xC0) == 0x80 do cut = cut - 1 end
    s = s:sub(1, cut) .. '…'
  end
  return #s < 2 and s .. ' ' or s
end

local function activity(p)
  local e, art = p.item, p.art
  local music = p.audio_only
  local details, state = e.name or e.title, e.year and tostring(e.year)
  if e.series then
    details, state = e.series, e.name
    if e.season and e.episode then state = string.format('S%d E%d · %s', e.season, e.episode, e.name) end
  end
  if p.paused then state = state and 'Paused · ' .. state or 'Paused' end
  local a = {
    type = music and 2 or 3, -- listening, watching
    status_display_type = 2, -- the title, not the application, in the member list
    details = fit(details),
    state = fit(state),
  }
  if not p.paused and p.duration then
    local start = lazyfin.now() - p.position / p.speed
    a.timestamps = { start = math.floor(start * 1000), ['end'] = math.floor((start + p.duration / p.speed) * 1000) }
  end
  if art.image then a.assets = { large_image = art.image, large_text = fit(e.series or e.name) } end
  if #art.buttons > 0 then a.buttons = art.buttons end
  return a
end

-- Discord takes about one update in four seconds: send only what changed, and no faster.
local function update()
  if not playing or hidden then return end
  local a = activity(playing)
  local t = a.timestamps
  local as_shown = shown and shown.details == a.details and shown.state == a.state
    and (t == nil) == (shown.timestamps == nil)
    and (not t or math.abs(t.start - shown.timestamps.start) < 3000 and math.abs(t['end'] - shown.timestamps['end']) < 3000)
  if as_shown then return end
  local wait = sent and 4 - (lazyfin.now() - sent) or 0
  if wait > 0 then
    later = later or lazyfin.after(wait, function() later = nil update() end)
    return
  end
  sent = lazyfin.now()
  if set(a) then shown = a end
end

local function clear()
  if conn then set(nil) end
  shown = nil
end

lazyfin.on('start', function(e)
  playing = { item = e, audio_only = e.audio_only, position = e.position, paused = false, speed = 1 }
  playing.art = hidden and { buttons = {} } or artwork(e)
  update()
end)

local function moved(e)
  if not playing then return end
  playing.position, playing.duration, playing.paused = e.position, e.duration or playing.duration, e.paused
  update()
end
lazyfin.on('progress', moved)
lazyfin.on('pause', moved)
lazyfin.on('resume', moved)

lazyfin.on('speed', function(e)
  if playing then playing.speed = e.speed update() end
end)

lazyfin.on('end', function()
  playing = nil
  clear()
end)

-- Discord may start, or restart, while nothing else changes.
lazyfin.every(15, function()
  shown = nil
  update()
end)

-- Listed in Settings from the start.
lazyfin.on('launch', function()
  lazyfin.secret(KEY)
end)

lazyfin.command('Show or hide Discord presence', function()
  hidden = not hidden
  lazyfin.storage.set('hidden', hidden)
  if hidden then
    clear()
  elseif playing then
    playing.art = artwork(playing.item)
    update()
  end
  lazyfin.notify(hidden and 'Discord presence hidden' or 'Discord presence shown')
end)
