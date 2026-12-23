-- Decides about one request, for all its rules at once.
--
-- Why a script: "read the counter, compare, write it" from many processes lets
-- too many through, because all of them read before any of them writes. Redis runs
-- one script at a time.
--
-- Two passes: first look at every rule, then count, and only when all of them say
-- yes. A request that the second rule refuses mustn't use up the first one.
--
-- The time is Redis's own. The clocks of the API machines are never quite equal.
--
-- KEYS[i]  one for each rule
-- ARGV     id of the request, then for each rule:
--          algorithm, limit, window in ms, capacity, cost, want, shadow (1 or 0)
-- Returns  allowed, then for each rule: ok, taken, remaining, retry after ms, full again after ms
local time = redis.call('TIME')
local now = time[1] * 1000 + time[2] / 1000
local id = ARGV[1]

local function numbers(key, ...)
  local values = redis.call('HMGET', key, ...)
  for i = 1, #values do values[i] = tonumber(values[i]) end
  return unpack(values)
end

local function text(number) return string.format('%.6f', number) end

local look = {}

-- One counter for each window of the clock. Cheap, but somebody can use up the
-- end of one window and the start of the next: twice the limit in a moment.
function look.fixed_window(key, r)
  local window, count = numbers(key, 'window', 'count')
  local this = math.floor(now / r.window)
  if window ~= this then count = 0 end
  local left = (this + 1) * r.window - now
  r.free, r.retry, r.reset = r.limit - count, left, count > 0 and left or 0
  r.save = function()
    redis.call('HSET', key, 'window', this, 'count', count + r.take)
    redis.call('PEXPIRE', key, math.ceil(left))
    r.reset = left
  end
end

-- Every request with its time. Exact, but a limit of a million is a million entries.
function look.sliding_log(key, r)
  redis.call('ZREMRANGEBYSCORE', key, '-inf', text(now - r.window))
  local count = redis.call('ZCARD', key)
  r.free = r.limit - count
  local last = redis.call('ZRANGE', key, -1, -1, 'WITHSCORES')[2]
  r.reset = last and last + r.window - now or 0
  if r.free < r.cost then -- until enough of the oldest have left
    local oldest = redis.call('ZRANGE', key, r.cost - r.free - 1, r.cost - r.free - 1, 'WITHSCORES')[2]
    r.retry = oldest + r.window - now
  end
  r.save = function()
    for i = 1, r.take do redis.call('ZADD', key, text(now), id .. ':' .. i) end
    redis.call('PEXPIRE', key, math.ceil(r.window))
    r.reset = r.window
  end
end

-- Two counters. The window before counts for the part of it that is still in
-- sight, as if its requests had been spread evenly. Nearly exact, always small.
function look.sliding_window(key, r)
  local window, count, before = numbers(key, 'window', 'count', 'before')
  local this = math.floor(now / r.window)
  if window == this - 1 then before, count = count, 0 elseif window ~= this then before, count = 0, 0 end
  local passed = now - this * r.window
  r.free = r.limit - count - before * (1 - passed / r.window)
  local allowed = r.limit - r.cost
  if count > allowed then -- not in this window; in the next one, this one fades
    r.retry = r.window - passed + (1 - allowed / count) * r.window
  elseif before > 0 then
    r.retry = (1 - (allowed - count) / before) * r.window - passed
  end
  r.reset = count > 0 and 2 * r.window - passed or before > 0 and r.window - passed or 0
  r.save = function()
    redis.call('HSET', key, 'window', this, 'count', count + r.take, 'before', before)
    redis.call('PEXPIRE', key, math.ceil(2 * r.window - passed))
    r.reset = 2 * r.window - passed
  end
end

-- Tokens drip in at a steady rate, up to the capacity. A request takes some. So
-- there are two numbers: how many on average, and how many at once.
function look.token_bucket(key, r)
  local tokens, at = numbers(key, 'tokens', 'at')
  local rate = r.limit / r.window
  tokens = math.min(r.capacity, (tokens or r.capacity) + math.max(0, now - (at or now)) * rate)
  r.free = tokens
  r.retry, r.reset = (r.cost - tokens) / rate, (r.capacity - tokens) / rate
  r.save = function()
    r.reset = (r.capacity - tokens + r.take) / rate
    redis.call('HSET', key, 'tokens', text(tokens - r.take), 'at', text(now))
    redis.call('PEXPIRE', key, math.ceil(r.reset) + 1000) -- full is the same as not there
  end
end

-- How many are running. Each gives its place back when it is done; "window" is
-- for those that can't, because their process died.
function look.concurrency(key, r)
  redis.call('ZREMRANGEBYSCORE', key, '-inf', text(now))
  r.free, r.retry, r.reset = r.limit - redis.call('ZCARD', key), 1000, 0
  r.save = function()
    redis.call('ZADD', key, text(now + r.window), id)
    redis.call('PEXPIRE', key, math.ceil(redis.call('ZRANGE', key, -1, -1, 'WITHSCORES')[2] - now) + 1)
  end
end

local rules, allowed = {}, true
for i, key in ipairs(KEYS) do
  local a = 2 + (i - 1) * 7
  local r = { limit = tonumber(ARGV[a + 1]), window = tonumber(ARGV[a + 2]), capacity = tonumber(ARGV[a + 3]), cost = tonumber(ARGV[a + 4]) }
  look[ARGV[a]](key, r)
  -- 0.1 + 0.2 isn't 0.3: without this, somebody who comes exactly when we said is refused.
  r.free = r.free + 0.000001
  r.ok = r.free >= r.cost
  -- A lease: more than this request needs, but no more than there is.
  r.take = math.max(r.cost, math.min(tonumber(ARGV[a + 5]), math.floor(r.free)))
  if not r.ok and ARGV[a + 6] == '0' then allowed = false end
  rules[i] = r
end

local answer = { allowed and 1 or 0 }
for _, r in ipairs(rules) do
  if allowed and r.ok then
    r.save()
    r.free = r.free - r.take
  else
    r.take = 0
  end
  local retry = r.ok and 0 or math.max(1, math.ceil(r.retry))
  for _, value in ipairs({ r.ok and 1 or 0, r.take, math.max(0, math.floor(r.free)), retry, math.ceil(r.reset) }) do
    answer[#answer + 1] = value
  end
end
return answer
