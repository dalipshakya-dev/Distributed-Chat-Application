package com.project.Chat_Application.Config;

import org.springframework.data.redis.core.StringRedisTemplate;
import org.springframework.data.redis.core.script.RedisScript;
import org.springframework.stereotype.Component;

import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

@Component
public class RateLimiterService {

    private final StringRedisTemplate stringRedisTemplate;
    private final RedisScript<Long> slidingWindowScript;

    public RateLimiterService(StringRedisTemplate stringRedisTemplate,
                              RedisScript<Long> slidingWindowScript) {
        this.stringRedisTemplate = stringRedisTemplate;
        this.slidingWindowScript = slidingWindowScript;
    }

    public boolean isAllowed(String key, int maxRequests, Duration window) {
        Long allowed = stringRedisTemplate.execute(
                slidingWindowScript,
                List.of(key),
                String.valueOf(Instant.now().toEpochMilli()),
                String.valueOf(window.toMillis()),
                String.valueOf(maxRequests),
                String.valueOf(Math.max(1, window.toSeconds())),
                UUID.randomUUID().toString());

        return allowed != null && allowed == 1L;
    }
}