-- A watchlist of your own: "Add to watchlist" on the page of a film or episode, W shows the list.
-- To use it, copy this file into ~/.config/lazyfin/plugins/.

local function saved() return lazyfin.storage.get('watchlist') or {} end

local function find(list, id)
  for i, entry in ipairs(list) do
    if entry.id == id then return i end
  end
end

lazyfin.item_command('Add to watchlist', function(item)
  local list = saved()
  if not find(list, item.id) then
    list[#list + 1] = { id = item.id, name = item.name, year = item.year }
    lazyfin.storage.set('watchlist', list)
  end
  lazyfin.notify(item.name .. ' is on the watchlist')
end, { 'movie', 'episode' })

lazyfin.command('Watchlist', function()
  lazyfin.list('Watchlist', {
    items = saved,
    show = function(entry) return { title = entry.name, detail = entry.year, poster = entry.id } end,
    open = function(entry) lazyfin.play(entry.id) end,
    actions = {
      d = { 'Remove', function(entry)
        local list = saved()
        local at = find(list, entry.id)
        if at then table.remove(list, at) end
        lazyfin.storage.set('watchlist', list)
      end },
    },
  })
end, 'W')
