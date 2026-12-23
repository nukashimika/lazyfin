-- A sleep timer: Z, pick how long, and playback pauses when the time is up.
-- To use it, copy this file into ~/.config/lazyfin/plugins/.

local timer

lazyfin.command('Sleep timer', function()
  local last = lazyfin.storage.get('minutes')
  lazyfin.list('Sleep timer', {
    items = { 15, 30, 45, 60, 90, 'Off' },
    show = function(m)
      if m == 'Off' then return m end
      return { title = m .. ' minutes', detail = m == last and 'last' or '' }
    end,
    open = function(m)
      if timer then lazyfin.cancel(timer) end
      timer = nil
      if m == 'Off' then return lazyfin.notify('Sleep timer off') end
      lazyfin.storage.set('minutes', m)
      timer = lazyfin.after(m * 60, function()
        timer = nil
        lazyfin.player.pause(true)
      end)
      lazyfin.notify('Pausing in ' .. m .. ' minutes')
    end,
  })
end, 'Z')
