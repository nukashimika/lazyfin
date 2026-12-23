-- Remembers what you watched and says where you left off when Lazyfin starts.
-- To use it, copy this file into ~/.config/lazyfin/plugins/.

lazyfin.on('progress', function(e)
  if not e.id or not e.duration or e.duration < 300 or e.position < 60 then return end -- clips and false starts
  local history = lazyfin.storage.get('history') or {}
  history[e.id] = { title = e.title, position = e.position, duration = e.duration, watched = lazyfin.now() }
  lazyfin.storage.set('history', history)
end)

lazyfin.on('launch', function()
  local last
  for _, entry in pairs(lazyfin.storage.get('history') or {}) do
    if not last or entry.watched > last.watched then last = entry end
  end
  if last and last.position < 0.95 * last.duration then
    lazyfin.notify(string.format('Left off: %s at %d min', last.title, last.position // 60))
  end
end)
