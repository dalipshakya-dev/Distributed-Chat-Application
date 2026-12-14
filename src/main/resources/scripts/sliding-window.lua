-- KEYS[1] = rate-limit key             e.g. message:2
-- ARGV[1] = now (milliseconds)
-- ARGV[2] = window (milliseconds)
-- ARGV[3] = max requests allowed
-- ARGV[4] = key TTL (seconds)
-- ARGV[5] = unique member id           one per request

local key    = KEYS[1]
local now    = tonumber(ARGV[1])
local window = tonumber(ARGV[2])
local limit  = tonumber(ARGV[3])
local ttl    = tonumber(ARGV[4])
local member = ARGV[5]

redis.call('ZREMRANGEBYSCORE', key, 0, now - window)

local count = redis.call('ZCARD', key)
if count >= limit then
    return 0
end

redis.call('ZADD', key, now, member)
redis.call('EXPIRE', key, ttl)
return 1