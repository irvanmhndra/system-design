-- A driver is somewhere. One script, because leaving the old cell and entering
-- the new one mustn't be seen half done: the driver would be in both, or in none.
--
-- KEYS[1]  the driver
-- ARGV     prefix of cells, id, new cell, lat, lng, number, free (1 or 0), seconds until forgotten
-- Returns  1, or 0 when a later one was here before
local cells, id, cell, lat, lng, number, free, ttl = unpack(ARGV)
local old = redis.call('HMGET', KEYS[1], 'cell', 'number', 'free')

-- Mobile networks deliver out of order. The number comes from the phone and is only
-- compared with the phone's own; for "how old is this", no phone's clock is trusted.
if old[2] and tonumber(number) <= tonumber(old[2]) then return 0 end

if old[3] == '1' and (old[1] ~= cell or free == '0') then redis.call('HDEL', cells .. old[1], id) end

local now = redis.call('TIME')[1]
if free == '1' then
  redis.call('HSET', cells .. cell, id, lat .. ',' .. lng .. ',' .. now)
  redis.call('EXPIRE', cells .. cell, ttl)
end
redis.call('HSET', KEYS[1], 'cell', cell, 'number', number, 'free', free, 'lat', lat, 'lng', lng, 'at', now)
redis.call('EXPIRE', KEYS[1], ttl)
return 1
