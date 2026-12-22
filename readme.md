# Distributed Chat Application

A horizontally-scaled, real-time chat backend built with Spring Boot. Two stateless application instances share MySQL, Redis, and Kafka, and the system is designed around a simple premise: every dependency can fail, and the system has to say exactly what happens when it does.

## Table of Contents

- [Architecture](#architecture)
- [Core Features](#core-features)
- [Tech Stack](#tech-stack)
- [Data Model](#data-model)
- [Request Flow: Sending a Message](#request-flow-sending-a-message)
- [Engineering Decisions](#engineering-decisions)
- [Resilience and Failure Testing](#resilience-and-failure-testing)
- [Security](#security)
- [Observability](#observability)
- [Testing](#testing)
- [Running Locally](#running-locally)
- [Known Limitations and Future Work](#known-limitations-and-future-work)

## Architecture

```
                              Client (REST / WebSocket)
                                       │
                     ┌─────────────────┴─────────────────┐
                     │                                   │
              ┌──────▼──────┐                     ┌──────▼──────┐
              │  backend1   │                     │  backend2   │
              │  (:8080)    │                     │  (:8081)    │
              └──────┬──────┘                     └──────┬──────┘
                     │                                   │
     ┌───────────────┼───────────────┬───────────────────┤
     │               │               │                   │
┌────▼─────┐   ┌─────▼─────┐   ┌─────▼─────┐      ┌───────▼───────┐
│  MySQL   │   │   Redis   │   │   Kafka   │      │  Grafana +    │
│ users,   │   │ streams,  │   │ message-  │      │  Prometheus + │
│ messages,│   │ rate      │   │ sent      │      │  Loki +       │
│ convos,  │   │ limits,   │   │ events    │      │  Alloy        │
│ read     │   │ unread    │   └───────────┘      └───────────────┘
│ status   │   │ counts,   │
└──────────┘   │ refresh   │
               │ tokens    │
               └───────────┘
```

Both backend instances are completely interchangeable. Neither holds session state in memory: authentication is JWT-based, live-message delivery is coordinated through a shared Redis Stream, rate limits and refresh tokens live in Redis, and durable data lives in MySQL. A request can land on either instance: storage, authorization, and history behave the same on both, and live delivery reaches the clients connected to each instance.

## Core Features

- **Authentication and session management** — registration and login with BCrypt-hashed passwords, 15-minute JWT access tokens, and Redis-backed opaque refresh tokens with real server-side revocation on logout.
- **Real-time messaging** — WebSocket/STOMP for bidirectional communication, authenticated on the CONNECT frame, with per-conversation topic subscriptions enforced by participation checks. Clients send and receive live messages over STOMP.
- **Cross-instance message delivery** — messages sent over WebSocket through either instance reach clients connected to the other, coordinated through a Redis Stream rather than Pub/Sub, so delivery survives a brief disconnect and a consumer can resume from where it left off. Live delivery is WebSocket-only: a message sent over REST is stored and shown when a client loads history, but is not pushed to live subscribers.
- **Event-driven side effects** — message creation publishes to Kafka, consumed independently by a notification service and an unread-count service, each with its own consumer group, retry policy, and dead-letter topic.
- **Read receipts** — per-message `SENT`/`READ` status with a single bulk `UPDATE` on read, scoped correctly to exclude the reader's own messages.
- **Atomic sliding-window rate limiting** — a Lua script running inside Redis enforces per-user limits on login attempts and message sends. The check, count, and record steps execute as one operation, so concurrent requests cannot exceed the limit. The state is shared across both instances, so the limit cannot be bypassed by load-balancing around it.
- **Circuit breaker on live delivery** — a Resilience4j breaker protects the Redis write path; when Redis is down, messages still persist to MySQL and still reach Kafka, and the breaker stops hammering a dependency that's already failing.
- **Input validation** — Bean Validation on REST request bodies and on STOMP message payloads, enforced before any business logic runs. Validation errors on the STOMP path are sent to the sender's `/user/queue/errors` destination.
- **Authorization-before-existence** — several endpoints check permission before checking whether a resource exists, so an unauthorized caller can't distinguish "forbidden" from "not found" and can't enumerate valid IDs.
- **Full observability stack** — correlation IDs propagated across HTTP, WebSocket, and Kafka consumer threads; Prometheus metrics tagged per instance; Grafana dashboards; centralized logs in Loki queryable by correlation ID.

## Tech Stack

| Layer | Technology | Why |
|---|---|---|
| Language / Runtime | Java 21 | Current LTS, virtual-thread-ready |
| Framework | Spring Boot 4 | Web, Security, Data JPA, Data Redis, Kafka, WebSocket |
| Database | MySQL 8.3 | Durable storage for users, conversations, messages |
| Cache / Coordination | Redis 7.4 | Streams for live delivery, Sorted Sets with Lua scripts for rate limiting, key-value for refresh tokens and caching |
| Messaging | Apache Kafka 3.8 (KRaft) | Decoupled, retryable event processing — no ZooKeeper dependency |
| Resilience | Resilience4j | Circuit breaker around the Redis write path |
| Auth | JWT (jjwt) + BCrypt | Stateless access tokens, one-way password hashing |
| Observability | Micrometer, Prometheus, Grafana, Loki, Grafana Alloy | Metrics, dashboards, and centralized structured logs; Alloy collects container logs and ships them to Loki |
| Testing | JUnit 5, Mockito | Unit coverage on the service layer |
| CI | GitHub Actions | `mvn test` on every push and pull request |
| Containerization | Docker, Docker Compose | Two-instance local topology matching the horizontal-scaling story |

## Data Model

Four core entities: `User`, `Conversation`, `ConversationParticipant`, and `Message`.

A conversation does not store its member list. Membership is expressed entirely through `ConversationParticipant`, a join table carrying `userId`, `conversationId`, `joinedAt`, and `lastReadAt`. Every authorization check that asks "can this user act on this conversation?" reduces to a lookup in that one table, which keeps the many-to-many relationship between users and conversations explicit and queryable rather than implicit in some other structure.

`Message` carries a `status` column (`SENT` / `READ`), a foreign key to its sender, and a foreign key to its conversation. The read-receipt feature is deliberately scoped to 1-on-1 semantics: marking a conversation read flips every message *not* sent by the reader to `READ` in one query. Extending this to per-participant receipts for group conversations would require a separate join table and is called out explicitly as future work rather than something the current schema quietly fails to support.

## Request Flow: Sending a Message

This is the path that exercises every layer of the system, and the one most worth being able to describe end to end.

**Over WebSocket (the primary path, used for live delivery):**

1. Client sends a `SEND` frame to `/app/chat.sendMessage`, already authenticated from the CONNECT handshake.
2. The payload is validated with `@Valid`. Invalid content, such as a blank message or one over 5000 characters, is rejected here and never reaches the database.
3. `ChatWebSocketController` resolves the sender and checks participation in the target conversation.
4. `MessageService.createMessage` runs. This is the same method the REST send endpoint calls, so the steps below apply to both entry points:
   - An atomic sliding-window rate-limit check against Redis (20 messages / 10 seconds per user), executed as a single Lua script. A rejected request stops here, before any other work.
   - The message is saved to MySQL. This is the durability boundary; once this succeeds, the message exists regardless of what happens next.
   - A `MessageSentEvent` is published to Kafka, wrapped in try/catch so a Kafka outage never rolls back the save.
5. On the WebSocket path only, the saved message is serialized and handed to `ChatStreamPublisher`, which writes it to the `chat-messages` Redis Stream behind a circuit breaker.
6. Each backend instance runs its own `RedisStreamConsumer`, polling the stream every 500ms from its own saved checkpoint. On receiving the new entry, it deserializes the payload and pushes it to `/topic/conversation/{id}` via STOMP — delivering it to whichever clients are connected to *that* instance.
7. Independently, Kafka's `NotificationConsumer` and `UnreadCountConsumer` process the same event from their own partitions, updating push notifications and Redis-backed unread counters.

The REST send endpoint (`POST /api/messages`) is kept for tooling and tests. It runs the same persistence, rate-limiting, and Kafka steps, but does not publish to the Redis Stream. A message sent over REST is stored, and clients see it when they load history; it is not pushed to live subscribers.

Notice what's decoupled from what: the database write never waits on Redis or Kafka. Live delivery never waits on notification or unread-count processing. A failure in any one of these doesn't cascade into the others — it's the direct consequence of choosing an event-driven design over a single synchronous call chain.

## Engineering Decisions

Each of these was a deliberate choice between real alternatives, not the only way to build the feature.

**Redis Streams over Redis Pub/Sub for live delivery.** Pub/Sub delivers only to subscribers connected at publish time — a disconnected client loses the message permanently. Streams persist entries and let each consumer track its own read position, so a client or instance that briefly drops can resume from its last processed ID instead of losing data.

**STOMP for live sending and delivery; REST sending kept for tooling.** A chat client holds a WebSocket open, so it sends and receives live messages over STOMP. The REST send endpoint is kept because a single HTTP request is easy to script and returns its status directly, which is what the rate-limit and outage tests used. Because REST sends skip the stream, live delivery is a property of the WebSocket path only, and this is documented rather than hidden.

**Horizontal scaling over a microservices split.** The system already behaves in the way that matters here — multiple stateless instances coordinating through shared infrastructure and surviving the loss of any one dependency. Splitting into separate services would introduce a service registry, distributed transactions, and an API gateway without strengthening the actual resilience story; it would be complexity added for its own sake rather than for a real requirement this system has.

**Resilience4j configured programmatically rather than via the Spring Boot 3 starter.** The starter is incompatible with Spring Boot 4 at the time of writing. The breaker is built once in `ChatStreamPublisher`'s constructor and wraps only the one call that needs it — the Redis stream write — rather than being applied broadly and unnecessarily to everything that touches Redis.

**Authorization checked before resource existence.** In several service methods, a caller who both lacks permission *and* is asking about a resource that doesn't exist receives a 403, not a 404. This closes a minor information-disclosure path: without it, an attacker could distinguish "this ID doesn't exist" from "this ID exists but isn't yours," and use that to enumerate valid conversation or message IDs.

**Rate limiting lives in Redis, not in application memory.** An in-memory counter on one instance is invisible to the other, so with two instances a naive implementation would let a client double its effective rate limit just by round-robining requests across them. A shared Redis Sorted Set makes the limit a property of the user, not of which instance happened to answer.

**The rate-limit check runs as a Lua script, not as separate commands.** The first version issued four Redis commands in sequence: remove old entries, count, decide, and record. Those commands were not atomic. Two concurrent requests could both count 19 entries, both pass the check, and both record, letting a user exceed the limit under concurrency. The current version sends one script to Redis, and Redis executes a script without interleaving any other command. Each request therefore sees the result of every request before it. The script returns `1` for allowed and `0` for rejected; a rejected request is never recorded, so it does not consume a slot. Each recorded request uses a UUID as its sorted-set member, because two requests in the same millisecond would otherwise collapse into one entry and undercount. The window time is read from Redis's own clock with `TIME` inside the script, so every instance evaluates the window against the same clock.

**Refresh tokens are random, server-tracked strings, not JWTs.** A JWT verifies itself from its signature alone — that's exactly what makes it fast and stateless, and exactly what makes it impossible to revoke early. A refresh token needs the opposite property: the server has to be able to delete it on demand at logout, which requires the server to hold a record of it in the first place. Using JWTs for access (short-lived, self-verifying) and opaque tokens for refresh (long-lived, revocable) takes each mechanism where its properties actually fit.

**Per-record error isolation in the stream consumer, with a dead-letter stream for failures.** An early version of `RedisStreamConsumer` wrapped the entire poll loop in a single try/catch. One malformed record would throw, the position would never advance past it, and the same bad record would be re-read and re-fail on every 500ms poll — permanently blocking every message behind it on that instance. The fix isolates error handling per record: a record that fails to parse or deliver is written to a `chat-messages.DLT` stream with its original ID and error message, and the consumer's position moves past it regardless. This was confirmed under a real injected malformed record during testing (see below).

**Startup checkpoint reads fail safe rather than resetting to zero.** The original startup logic treated *any* failure to read the saved stream position — including a transient "Redis isn't up yet" — the same as "no checkpoint exists," and fell back to replaying the entire stream from the beginning. This caused real, observed replay of old messages to connected clients when a container restarted before Redis was reachable. The fix distinguishes the two cases explicitly: a confirmed absence of a checkpoint starts from zero, but a failed read leaves the position unset and the consumer retries on the next poll cycle, delivering nothing until it can confirm where it actually left off.

**Grafana Alloy for log collection, replacing Promtail.** Promtail reached end of life on March 2, 2026: commercial support has ended, it receives no further updates, and all new log-collection development happens in Grafana Alloy. Rather than build on an agent with no future, the stack was migrated to Alloy, which is also a single collector that can handle logs, metrics, and traces if the pipeline grows. Details are in [Log collection](#log-collection-grafana-alloy).

## Resilience and Failure Testing

Every claim below was reproduced against the running two-instance Docker stack, not inferred from reading the code.

**Redis outage during live traffic.** Redis was stopped mid-session. Messages continued to save to MySQL and publish to Kafka without interruption; the circuit breaker opened after the configured failure threshold and began failing fast instead of continuing to attempt a dead connection, confirmed by its CLOSED → OPEN → HALF_OPEN → OPEN cycling in the logs as it periodically re-tested the connection. Live WebSocket delivery was correctly suspended for the duration.

**Rate limiter dependency on Redis.** A message send attempted during the same outage returned a `500` — the rate-limit check runs first in `MessageService.createMessage` and requires Redis, so a Redis outage blocks message creation entirely rather than silently skipping the limit. This is a real, acknowledged trade-off rather than an oversight: a fail-open limiter would keep accepting sends during an outage but stop enforcing the limit while doing so. The same request, replayed once Redis was back, succeeded normally.

**Concurrent burst against the rate limit.** Fifty message requests were sent concurrently against a limit of 20 per 10 seconds. In one run the result was exactly 20 accepted (`201`), 30 rejected (`429`), and no server errors. The earlier four-command version was not burst-tested; its race was identified by analyzing the code.

**Malformed stream record ("poison message").** A record with an invalid JSON payload was injected directly into the Redis stream. Both consumer instances logged the parse failure, wrote the record to the dead-letter stream with its original ID and the exception message attached, and continued processing every subsequent message without interruption or delay — confirming the per-record isolation fix holds under a real malformed entry, not just a hypothetical one.

**Invalid STOMP payload.** A message with blank content sent over WebSocket was rejected by `@Valid` before reaching the database or the stream. The server logged `STOMP validation failed: content must not be blank`, and the stream length did not change for the rejected message. The subsequent valid message was created, published, and delivered by both instances. Receipt of the error frame by the test client has not yet been confirmed.

**Instance restart with Redis unreachable at startup.** A backend instance was restarted while Redis was still down. It logged that its saved checkpoint was unreadable and correctly declined to replay from the beginning, instead retrying the checkpoint read on each subsequent poll — delivering nothing until Redis came back, rather than flooding reconnected clients with the entire message history.

**Redis restart mid-session.** Redis was stopped and restarted while both backend instances were running. Both reconnected automatically (visible via Lettuce's connection watchdog logs), resumed their stream consumers from their last-saved checkpoint rather than from zero, and a message sent immediately afterward was delivered correctly on both instances — confirmed by both instances' checkpoints advancing to the identical new stream ID, proving no drift and no duplicate processing occurred across the restart boundary.

**Cache fallback.** With Redis unavailable, cached lookups (`isParticipant`, user-by-username) correctly fell through to direct MySQL queries rather than failing the request, logged explicitly by `CacheErrorConfig` for each fallback.

## Security

- Passwords are hashed with BCrypt (random per-password salt, deliberately slow) — never stored or logged in plaintext, and excluded from JSON serialization via `@JsonIgnore` as a second line of defense beyond simply not including the field in response DTOs.
- Access tokens are JWTs signed with HMAC-SHA256, valid for 15 minutes. The payload is readable by design — a JWT is tamper-evident via its signature, not confidential — so no sensitive data is placed in the claims.
- Every protected endpoint resolves the authenticated user from the validated JWT via `@AuthenticationPrincipal`; a client-supplied user ID in a request body is never trusted for identity.
- Refresh tokens are opaque, randomly generated, stored in Redis with a 7-day TTL, and deleted on logout — giving the system actual revocation, which a bare JWT scheme cannot provide.
- Authorization is checked identically on the REST and WebSocket paths because both call into the same service layer, so there is exactly one place where "is this user allowed to do this" is decided for each operation.
- Login attempts are rate-limited per username (5 per minute) before the password is checked, so repeated guesses against one account are stopped before the expensive BCrypt comparison runs.

## Observability

A correlation ID is generated per request and propagated through `MDC`, carried across HTTP filters, STOMP message handling, and Kafka consumer threads. A message's journey — the send, the MySQL write, the Kafka publish, consumer processing, and, for WebSocket sends, Redis delivery — can be traced with one query against Loki. Prometheus scrapes both instances independently with an `instance` label, and a provisioned Grafana dashboard tracks HTTP throughput, Redis stream poll rate, Kafka consumer lag, and HikariCP pool metrics. Health, liveness, and readiness probes check MySQL and Redis connectivity independently so an orchestrator can distinguish "starting up" from "degraded" from "healthy."

### Log collection: Grafana Alloy

Container logs reach Loki through Grafana Alloy, running as a container in the same Compose stack with read-only access to the Docker socket. The pipeline has four stages, defined in `alloy/config.alloy`:

1. `discovery.docker` finds every running container through the Docker API.
2. `discovery.relabel` promotes discovery metadata into queryable labels: the container name becomes `container`, and the Compose service name becomes `service`. Discovery metadata labels (prefixed `__meta_`) are dropped unless a relabel rule copies them, so without this stage the only label on the logs is the static `job`.
3. `loki.source.docker` tails each container's log stream and attaches the relabelled labels.
4. `loki.write` pushes the entries to Loki.

This makes each instance independently queryable, and a single request traceable across both:

```
{service="backend1"}
{container="chat-application-backend2"}
{service=~"backend.*"} |= "cid=fea230ce"
```

**Why Alloy replaced Promtail.** Promtail was the original log shipper in this stack. Grafana deprecated it in favor of Alloy, and Promtail reached end of life on March 2, 2026, with commercial support ended and no further fixes or features. Staying on it would mean running an unmaintained component in the logging path, with no security patches. Alloy is Grafana's supported successor: it is actively developed, uses a component-based configuration where each stage is explicit and independently inspectable, and ships a debugging UI (served on port `12345` here) that shows the live state of every pipeline component. It also collects metrics and traces, so the same agent can take on more of the observability pipeline later without introducing another tool. The migration changed only the collection layer; Loki, Grafana, and the log format emitted by the application were untouched, and the correlation-ID queries work exactly as before.

## Testing

Unit tests cover the service layer — authorization branches, cache interactions, Redis command sequencing, and edge cases — using JUnit 5 and Mockito, with the HTTP and WebSocket layers excluded so the business logic can be verified without a running server or database. One branch in the read-receipt authorization flow was identified as structurally unreachable (the participation check and the subsequent lookup share the same underlying query, so the "not found after being confirmed a participant" branch can never execute) and is documented inline rather than forced into an artificial test that could never meaningfully fail. GitHub Actions runs the full suite on every push and pull request against `main`.

Beyond unit tests, the running stack was exercised with scripted scenarios: a concurrent burst against the rate limiter, a malformed stream record, Redis outages and restarts, and an invalid STOMP payload. These are described in [Resilience and Failure Testing](#resilience-and-failure-testing).

## Running Locally

```bash
git clone https://github.com/dalipshakya-dev/Distributed-Chat-Application.git
cd Distributed-Chat-Application
cp docker-compose.env.example docker-compose.env   # set DB and Redis credentials, JWT secret
docker compose up -d --build
```

This starts two backend instances (`:8080`, `:8081`), MySQL, Redis, Kafka, and the full observability stack (Prometheus on `:9090`, Grafana on `:3000`, Loki on `:3100`, Alloy UI on `:12345`).

```bash
mvn clean test
```

## Known Limitations and Future Work

- **Live delivery is WebSocket-only.** Messages sent over REST are stored and published to Kafka, but not to the Redis Stream, so subscribed clients receive them only when they reload history.
- **Read receipts are a single status per message.** In a group conversation, the first participant to read a message marks it `READ` for everyone. Correct group semantics need a per-participant read-tracking table.
- **Live delivery is not replayed after a circuit-breaker-open period.** Messages saved while Redis is unavailable are persisted to MySQL and published to Kafka, but never written to the Redis Stream, so connected clients receive them only when they reload history.
- **The stream is capped at 1000 entries (`MAXLEN`).** A consumer that falls further behind than that loses those entries from live delivery. MySQL remains the source of truth.
- **Login rate limiting is keyed by username.** It limits repeated attempts against one account, but a client trying many different usernames is not limited by it. An IP-based limit would close that gap, with the cost that clients behind shared NAT addresses can be affected together.
- **Duplicate delivery is reduced, not eliminated.** The consumer delivers to WebSocket clients before saving its checkpoint. A crash between the two redelivers that message. If the checkpoint write fails during a Redis outage, a restart can replay several messages. Clients deduplicate by `MessageResponseDto.id`.
- **Dead-lettering is best effort.** If the write to `chat-messages.DLT` fails, the record is skipped and not stored. The dead-letter stream has no size limit and no consumer yet.
- **The rate limiter fails closed on a Redis outage.** Message sending stops entirely rather than continuing without a limit. This favors limit correctness over availability and was confirmed by testing.
- **No frontend client yet.** Verification was done through Postman, WebSocket test clients, and direct Redis and MySQL inspection. A React client is planned.
- **Refresh tokens are not rotated on use.** A leaked refresh token stays valid until logout or its 7-day expiry.