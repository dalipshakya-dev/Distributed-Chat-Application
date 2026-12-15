-- KEYS[1] = rate-limit key             e.g. message:2
-- ARGV[1] = window (milliseconds)
-- ARGV[2] = max requests allowed
-- ARGV[3] = key TTL (seconds)
-- ARGV[4] = unique member id           one per request

local key    = KEYS[1]
local window = tonumber(ARGV[1])
local limit  = tonumber(ARGV[2])
local ttl    = tonumber(ARGV[3])
local member = ARGV[4]

-- Redis clock: TIME returns {seconds, microseconds}
local t   = redis.call('TIME')
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)

redis.call('ZREMRANGEBYSCORE', key, 0, now - window)

local count = redis.call('ZCARD', key)
if count >= limit then
    return 0
end

redis.call('ZADD', key, now, member)
redis.call('EXPIRE', key, ttl)
return 1