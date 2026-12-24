# PAD-team1

# Topic - In Kahoots with the Undead - Communication Contract

This document outlines the communication contracts for the microservices within the **"In Kahoots with the Undead"** platform a zombie-apocalypse survival game set during the FAF university exam season. All services that require user authentication or player-specific information will validate requests using a **JWT (JSON Web Token)** provided in the `Authorization` header.

## Overview

The platform is a distributed set of microservices simulating a persistent, multiplayer survival experience. Players wake up in FAF Cab, scavenge resources, fight zombies, attend PBL presentations, and (hopefully) survive the exam season. Each microservice encapsulates a specific game domain to ensure modularity, independence, and maintainability.

Microservices are implemented using multiple technologies to optimize performance and leverage language-specific strengths:

- **Elixir/Phoenix:** Player Service (Dima), Game Service (Dima), Exam Service (Alexandra), World Service (Alexandra)
- **Ruby/Sinatra** Zombie Service (Ivan), Resource Service (Ivan), Base Service (Sasha), Crafting Service (Sasha)

## Technologies & Communication Patterns

| Owner                    | Services                         | Language & Framework | Database   | Communication Patterns                                                | Motivation & Trade-offs                                                                                                                                                                                                                                                                                                                                                      |
| ------------------------ | -------------------------------- | -------------------- | ---------- | --------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Dmitrii Belih            | Player Service, Game Service     | Elixir, Phoenix      | PostgreSQL | REST with JWT auth, WebSockets (Phoenix Channels), async timers, CQRS | Phoenix's secure auth plugs and channels are ideal for player identity and real-time gameplay. Elixir's lightweight processes and OTP supervision handle high-concurrency lobbies, day/night cycles and live action progress over WebSockets.                                                                                                                                |
| Alexandra Mihalevschi    | Exam Service, World Service      | Elixir, Phoenix      | PostgreSQL | REST, Async event-driven updates (PubSub), notifications, CQRS        | Elixir's OTP supervision gives us fault-tolerant exam grading workflows and reliable world-state mutations. Phoenix PubSub makes fanning out `ExamPassed` events to the World Service and achievements effortless.                                                                                                                                                           |
| Ivan Rudenco             | Zombie Service, Resource Service | Ruby, Sinatra        | PostgreSQL | REST, Idempotent operations, Async notification queues, CQRS          | Sinatra on Rack keeps zombie-config endpoints lightweight and read-friendly. `dry-schema` validates inbound payloads at the controller boundary. Idempotent resource operations (gain / consume / transfer) are protected by a unique `event_id` index and executed inside `Sequel.transaction { ... }` blocks against PostgreSQL.                                           |
| Bujor - Cobili Alexandra | Base Service, Crafting Service   | Ruby, Sinatra        | PostgreSQL | REST, Atomic transactions, Async event-driven updates, CQRS           | Sinatra modular apps (`Sinatra::Base` subclasses) keep base upgrades, Kiki rewards and atomic recipe resolution isolated and unit-testable. `Sequel.transaction` makes consume-then-credit flows atomic against PostgreSQL, while `dry-events` (or `wisper`) publishers emit `inventory.changed` events that the Player Service consumes via Sidekiq (or `good_job`) queues. |

## Architectural Diagram

Since Lab 4, the API Gateway is still the single entry point for clients, and the **Message Broker** carries every other hop. Clients call the Gateway, which checks the caller's JWT and hands each `/api/...` request to the broker. Services call each other only through the broker, over **gRPC**, and never name one another for events: they publish to a **topic**, and the broker delivers to every service that subscribed to it. Load balancing, retries and circuit breakers live in the broker, which learns each service's instances, gRPC addresses and topics from **Service Discovery**. Each of the eight services owns its domain and its own PostgreSQL database, and no service reads another's database.

### Main diagram

The whole platform, drawn by the team on a whiteboard: the Gateway with its Redis cache, the Message Broker, Service Discovery, the eight services with their replicated databases, the data warehouse with the ETL, and the monitoring.

![Main architecture diagram, v3, drawn on a whiteboard](./docs/architecture-v3-whiteboard.jpg)

The same architecture as a clean drawing:

![Architecture diagram, v3](./docs/architecture-v3.png)

> **Where the code lives.** The diagrams show the whole stack. This repository has the saga coordinator (the `MessageBroker-team1` submodule, 5.0.0, with its saga log in `broker-db`), the services that serve the saga steps (player-service and game-service 5.0.0, see [player-service and game-service 5.0.0](#player-service-and-game-service-500); exam-service and world-service 5.0.0), the replicated databases (`db-replication/`), and `etl-service` 5.0.0 (the `ETL-team1` submodule) with `warehouse-db` (see [etl-service 5.0.0](#etl-service-500)). The Gateway 5.1.0 (the `Gateway-team1` submodule) runs with its Redis cache, `cache-1..3` (see [Cache and sessions](#cache-and-sessions-gateway-510)). The monitoring stack runs with it too, configured in `monitoring/` (see [Monitoring](#monitoring)). On the diagrams, `Message-Broker/` is the `MessageBroker-team1` submodule.

### Database replication and failover

Every service's database (`base-db`, `crafting-db`, `world-db`, `exam-db`, `zombie-db`, `resource-db`, `player-db`, `game-db`) is a Patroni cluster: a leader and 2 streaming replicas, one of them synchronous. etcd elects the leader, and HAProxy always sends `:5432` to the leader and `:5433` to the replicas, so every service connects to its database exactly as before, with no change to its code. A failover takes about 20–30 s and loses no acknowledged write. Setup, runbook and tests: [db-replication/README.md](db-replication/README.md).

![Database replication and failover](./docs/diagrams/04-database-replication.svg)

### Long-running sagas

Every operation that changes more than one service's database runs as a long-running saga, with the Message Broker as the coordinator. Each step is a gRPC call delivered through the broker, with a compensation that undoes it.

| Saga | Started by | Databases | Steps |
| --- | --- | --- | --- |
| `zombie-steal` | game-service | player, game | player `StealXp` (undo: give it back), game `ApplySteal` |
| `session-end` | game-service | game, player | game `BeginSessionEnd` (ENDING, a semantic lock), player `AdjustXp` per survivor, game `FinishSession` (forward recovery) |
| `exam-passed` | exam-service | exam, player, world | exam `BeginRewards`, player `AdjustXp` (undo: take it back), world `UnlockSection` (**pivot**: the wing is shared, never locked again), exam `CompleteRewards`, which publishes `exam.passed` |
| `resource-node` | world-service | world, resource | world `BeginNode` (undo: remove the node), resource `CreatePoint` (**pivot**; `ALREADY_EXISTS` is looked up), world `ActivateNode` |

- **Long-running:** a step that can't be delivered is retried with backoff until its deadline (`BROKER_SAGA_STEP_DEADLINE_MS`, 10 min); a refusal or a passed deadline compensates the done steps in reverse order.
- **Pivots:** a pivot is never compensated on a timeout: it is asked again until the participant answers definitely.
- **Saga log:** the broker keeps it in `broker-db`, so a restarted broker resumes every unfinished saga, and every step carries an operation id the participant dedupes on.
- **Details:** the API, the states and the settings are in the [MessageBroker-team1 README](MessageBroker-team1/README.md); the steps on each service are in [exam-service §12](exam-service/README.md) and [world-service §15](world-service/README.md); the gRPC contracts are in [`proto/`](proto/).
- **In this compose,** `exam-passed` and `resource-node` are on by default: exam-service and world-service send their calls through the broker (`BROKER_URL`, `BROKER_GRPC_URL`) with `SAGAS` on, and player-service and resource-service serve their steps over gRPC (`GRPC_PORT`). To keep the old notifications instead, set `EXAM_SAGAS=off` / `WORLD_SAGAS=off` in `.env`, or leave broker mode altogether with `BROKER_URL=` and `BROKER_GRPC_URL=` (empty).

![Long-running sagas](./docs/diagrams/05-sagas.svg)

### Data warehouse and ETL

`etl-service` reads the eight service databases (read-only, incremental) and loads them into a star schema in `warehouse-db`, which Grafana reads. Its code is the [`ETL-team1`](./ETL-team1) submodule, at 5.0.0; see [etl-service 5.0.0](#etl-service-500).

![Data warehouse and ETL](./docs/diagrams/06-data-warehouse-etl.svg)

### Observability

Prometheus scrapes metrics, Alloy ships every container's logs to Loki, and Grafana shows both (see [Monitoring](#monitoring)). Every component except the Message Broker also writes to the shared log volume the Gateway merges (see [Logs](#logs)).

![Observability](./docs/diagrams/07-observability.svg)

Each diagram is also in [`docs/diagrams/`](./docs/diagrams/) as `.png` (for slides) and `.excalidraw` (editable at [excalidraw.com](https://excalidraw.com)). Edit `docs/diagrams/diagrams_content.py`, not the exported files, and run `python3 docs/diagrams/build.py` to regenerate all three formats.

### Who calls whom

Every solid arrow is a gRPC call that goes **through the broker**: the caller sends it to the broker with `x-broker-service: <target>`, and the broker picks an instance of the target. Dashed arrows are topics: the publisher names only the topic, and the broker delivers it to whoever subscribed.

```mermaid
flowchart LR
    game["Game"]
    base["Base"]
    crafting["Crafting"]
    zombie["Zombie"]
    exam["Exam"]
    world["World"]
    player["Player"]
    resource["Resource"]

    game --> exam & world & player & resource & zombie
    base --> world & player & resource
    crafting --> exam & world & player & resource
    zombie --> player & resource
    exam --> player
    world --> resource

    exam -. "exam.passed" .-> world
    exam -. "exam.passed" .-> crafting
    world -. "world.wing_unlocked" .-> crafting
```

| Caller | Target | gRPC methods |
| --- | --- | --- |
| Game | Exam | `ListCourses`, `StartAttempt`, `CancelAttempt` |
| Game | World | `GetMap`, `ListRooms` |
| Game | Player | `GetXp`, `AdjustXp`, `GetInventory`, `ChangeItemQuantity` |
| Game | Resource | `ListPoints`, `Gather`, `UpdateEntity` |
| Game | Zombie | `ListTypes` |
| Base | World | `GetRoom`, `SetBarricadeLevel` |
| Base | Player | `GetXp`, `AdjustXp`, `AddItem`, `ChangeItemQuantity` |
| Base | Resource | `GetEntity`, `UpdateEntity` |
| Crafting | Exam | `ListPlayerExams` |
| Crafting | World | `GetZone` |
| Crafting | Player | `GetXp`, `AdjustXp`, `AddItem`, `ChangeItemQuantity` |
| Crafting | Resource | `GetEntity`, `UpdateEntity` |
| Zombie | Player | `AddItem`, `ChangeItemQuantity` |
| Zombie | Resource | `UpdateMap` |
| Exam | Player | `AdjustXp` |
| World | Resource | `CreatePoint` |

| Connection | Protocol |
| --- | --- |
| Client → Gateway → broker → service (every `/api/...` route) | REST over HTTP. The Gateway answers `404 ROUTE_NOT_FOUND` to a player on the routes kept for services (`internal` in its `config/routes.json`). |
| Service → broker → service (every call above) | gRPC (`proto/*/v1/*.proto`) on the broker's port 9090, with a service-to-service JWT. Without `BROKER_GRPC_URL`, a service falls back to REST through the broker. |
| Service → broker → subscribers (topics) | gRPC `events.v1.Events/Publish`, delivered with `events.v1.Events/Deliver`. `exam.passed` goes to World and Crafting, `world.wing_unlocked` to Crafting. `world.resource_node_created` and `zombie.killed` are published, but no service subscribes to them yet. |
| Service → Service Discovery | REST: registration with its gRPC address and topics, then heartbeats. The broker reads it every 5 s. |
| Client ↔ Player / Game Service | WebSocket. The client asks the Gateway for a ticket (`POST /api/players/{player_id}/connect`, `POST /api/game/lobbies/{lobby_id}/connect`), then connects to the service with it. |
| Every service → shared log volume → Gateway | Each instance writes JSON lines to its own file; `GET /api/logs` on the Gateway merges them (see [Logs](#logs)). The Message Broker writes no file. |

The WebSocket carries live events: presence, friends and trades from Player Service, and action progress, zombie attacks and day/night changes from Game Service (see [WebSocket Connection](#websocket-connection)).

<details>
<summary>Lab 4 diagram, before the cache, replication and sagas</summary>

![Architectural Diagram v2, Lab 4](./docs/architecture-v2.jpg)

</details>

<details>
<summary>Lab 3 diagram, before the Message Broker</summary>

In Lab 3, the Gateway also routed service-to-service calls over REST and balanced them between instances itself.

![Architectural Diagram v1, Lab 3](./docs/architecture-v1.jpg)

</details>

***

## Running the platform

Everything runs from images published on Docker Hub. You do not need Ruby, Elixir or a
local Postgres, only Docker and Docker Compose.

**What you need access to.** Only this repository: the images are public, and everything the compose
mounts is in here. The 12 submodules (the services, `Gateway-team1`, `Service-Discovery-team1`,
`MessageBroker-team1` and `ETL-team1`) are the source code, in private repositories that only the team can
read. Nothing below needs them, except [building from source](#building-exam-service--world-service-from-source).

- Clone without `--recurse-submodules`: without access it stops with `Repository not found`. The submodule
  folders stay empty, which is fine.
- Links into those folders or repositories (the services' own READMEs, the Gateway's `config/routes.json`)
  open only for the team. This README and [`proto/`](proto/) have the API contracts.

```bash
cp .env.example .env     # then fill in every secret
docker compose up -d
```

Compose refuses to start while a secret is missing, so you cannot boot with empty
credentials by accident. Generate each one with `openssl rand -hex 32`. `.env` is
git-ignored and must never be committed.

Each service brings up its own Postgres on its own named volume and migrates itself on
first boot. The Ruby services also seed their catalog on boot; exam-service and
world-service start empty, and their demo data is loaded separately (see
[Database scripts](#database-scripts)). Nothing else to run.

### Published images

| Service | Image | Owner |
| --- | --- | --- |
| base-service | [`cobili/base-service:5.0.0`](https://hub.docker.com/r/cobili/base-service) | Bujor-Cobili Alexandra |
| crafting-service | [`cobili/crafting-service:5.0.0`](https://hub.docker.com/r/cobili/crafting-service) | Bujor-Cobili Alexandra |
| player-service | [`dimon1/player-service:5.0.0`](https://hub.docker.com/r/dimon1/player-service) | Dmitrii Belih |
| game-service | [`dimon1/game-service:5.0.0`](https://hub.docker.com/r/dimon1/game-service) | Dmitrii Belih |
| exam-service | [`alexandramihalevschi/exam-service:5.0.0`](https://hub.docker.com/r/alexandramihalevschi/exam-service) | Alexandra Mihalevschi |
| world-service | [`alexandramihalevschi/world-service:5.0.0`](https://hub.docker.com/r/alexandramihalevschi/world-service) | Alexandra Mihalevschi |
| zombie-service | [`tukaram40k/zombie-service:5.0.0`](https://hub.docker.com/r/tukaram40k/zombie-service) | Ivan Rudenco |
| resource-service | [`tukaram40k/resource-service:5.0.0`](https://hub.docker.com/r/tukaram40k/resource-service) | Ivan Rudenco |
| gateway | [`dimon1/gateway:5.1.0`](https://hub.docker.com/r/dimon1/gateway) | Dmitrii Belih |
| service-discovery | [`dimon1/service-discovery:4.0.0`](https://hub.docker.com/r/dimon1/service-discovery) | Dmitrii Belih |
| message-broker | [`dimon1/message-broker:5.0.0`](https://hub.docker.com/r/dimon1/message-broker) | Dmitrii Belih |
| etl-service | [`dimon1/etl-service:5.0.0`](https://hub.docker.com/r/dimon1/etl-service) | Dmitrii Belih |
| the database nodes (`<service>-db-1..3`) | [`tukaram40k/patroni:4.0.11`](https://hub.docker.com/r/tukaram40k/patroni) | Ivan Rudenco |

The tag is the service version, so `cobili/base-service:3.0.0` is version 3.0.0. The database nodes' tag is
the Patroni version; the image is built from [`db-replication/patroni`](db-replication/patroni/Dockerfile)
(see [db-replication/README.md](db-replication/README.md)).

**message-broker:** 5.0.0 is the latest published image (`latest` too, linux/amd64 and linux/arm64), from the `main` branch of [DimonBel/MessageBroker-team1](https://github.com/DimonBel/MessageBroker-team1), release PR DimonBel/MessageBroker-team1#34. It adds the saga coordinator: the long-running sagas run by the broker, with the saga log in PostgreSQL. The previous release is 4.2.0. `docker-compose.yaml` runs this published image (`BROKER_IMAGE` pins another tag). The `MessageBroker-team1` submodule is pinned at the same 5.0.0 release on `main` (`dd80892`), for reading the code.
`docker-compose.yaml` pins the version rather than `latest`, so a run is reproducible.

Every service in the contract is now in `docker-compose.yaml`; there is nothing left to
uncomment.

#### What each image needs

| Service | Required env (from `.env`) | Notes |
| --- | --- | --- |
| base-service, crafting-service | `*_DB_PASSWORD`, `JWT_SECRET`, `SERVICE_JWT_SECRET`, `GATEWAY_SECRET` | They no longer read `Authorization`: the gateway validates the token and they authorize from `X-Gateway-Secret` plus `X-Player-Id` / `X-Roles` / `X-Service-Name`. Reach them through the gateway, they publish no host port. Two replicas each (`BASE_REPLICAS`, `CRAFTING_REPLICAS`). `BASE_MOCK_MODE` / `CRAFTING_MOCK_MODE` default to `false` here, since mock state is per replica; `GATEWAY_URL` defaults to `http://gateway:8080`; `SERVICE_DISCOVERY_URL` and `DISCOVERY_SECRET` for registration |
| zombie-service | `ZOMBIE_DB_PASSWORD`, `JWT_SECRET`, `SERVICE_JWT_SECRET` | `MOCK_MODE` optional, defaults to `true`: built-in stand-ins answer for the Player, Resource and World Services. `false` calls the real ones |
| resource-service | `RESOURCE_DB_PASSWORD`, `JWT_SECRET`, `SERVICE_JWT_SECRET` | Service-to-service JWT authentication |
| exam-service, world-service | `EXAM_DB_PASSWORD` / `WORLD_DB_PASSWORD`, `EXAM_SECRET_KEY_BASE` / `WORLD_SECRET_KEY_BASE`, `SERVICE_JWT_SECRET`, `GATEWAY_SECRET` | They don't verify JWTs: the API Gateway does, and forwards the caller as headers with `X-Gateway-Secret`, so a request without the right `GATEWAY_SECRET` gets `401`. Reach them through the gateway, they publish no host port. Two replicas each (`EXAM_REPLICAS`, `WORLD_REPLICAS`), restarted if they crash. Outbound calls go through the Gateway at `GATEWAY_URL` (default `http://gateway:8080`). The image migrates on start, safely when the replicas start together; no `command:` override is needed |
| player-service | `PLAYER_DB_PASSWORD`, `PLAYER_SECRET_KEY_BASE`, `JWT_SECRET`, `SERVICE_JWT_SECRET` | It calls the shared service secret `INTERNAL_JWT_SECRET`, so `docker-compose.yaml` maps `SERVICE_JWT_SECRET` onto it — every service still signs the same tokens. Its entrypoint waits on Postgres and migrates before starting, so it also needs `POSTGRES_HOST` and the credentials as separate variables |
| game-service | `GAME_DB_PASSWORD`, `GAME_SECRET_KEY_BASE`, `JWT_SECRET` | Has no service secret of its own: it checks for a `service` role in a token signed with `JWT_SECRET`. `docker-compose.yaml` fixes `BYPASS_AUTH` to `false` — the service's own default is `true`, which accepts unsigned requests. Its release start script ships without the executable bit, so `docker-compose.yaml` runs it as `sh /app/bin/server` |

#### player-service and game-service 3.2.2

Version 3.2.2 of both services adds the same three things.

- **Circuit breaker that removes a failing service.** Three failures on one endpoint within
  the task timeout times 3.5 (35 s by default) remove the whole service: its calls fail fast
  and the service is deregistered and banned in Service Discovery for `BAN_SECONDS` (60 by
  default). It comes back when Service Discovery lists it up again, or, with no Service
  Discovery, after one trial call. game-service wraps every call to the world, zombie, resource,
  exam and player services in it and answers `503` or `502` instead of crashing while a service
  is removed. player-service carries the same module, but makes no outbound calls yet, so
  nothing uses it.
- **Registration with Service Discovery.** On start each service registers, refreshes every
  30 seconds, deregisters on shutdown, waits out a ban, and registers only while its database
  answers.
- **Structured logging.** One line per request, and a line for every game, account, XP,
  inventory, friend and trade event, with the request id and the instance id.

| Variable | Used by | Meaning |
| --- | --- | --- |
| `SERVICE_DISCOVERY_URL` | player-service, game-service | Address of Service Discovery. Unset: no registration, and a removal stays local. |
| `DISCOVERY_SECRET` | player-service, game-service | Sent as `X-Discovery-Key` on registration and removal. |
| `SERVICE_ADVERTISED_URL` | player-service, game-service | Address other containers reach the instance on. Unset or blank: `http://<hostname>:<port>`. |
| `REQUEST_TIMEOUT_MS` | player-service, game-service | Task timeout, 10000 by default. The breaker window is this times 3.5. |
| `LOG_LEVEL` | player-service, game-service | `debug`, `info`, `warning` or `error`. |

`docker-compose.yaml` sets `SERVICE_DISCOVERY_URL` (`http://service-discovery:8500`) and
`DISCOVERY_SECRET` for both, so both register with Service Discovery like every other service;
the other three keep their defaults. player-service now accepts XP as `delta` with `source_service` and items as
`code` and `quantity`, and lets a service token read and change a player's inventory.
game-service still runs as one replica: every instance ticks every session, and its
PubSub is local to each instance.

#### player-service and game-service 4.0.1

Version 4.0.1 of both services adds three things, each off until configured. The compose turns on
all three.

- **A gRPC server** (`player.v1.Players`, `game.v1.Games`) on `GRPC_PORT` (`50051`, never
  published), reached through the Message Broker at the `grpc_url` the service registers.
  game-service also sends its calls to the player, world, zombie, resource and exam services over
  gRPC through the broker when `BROKER_GRPC_URL` is set (`message-broker:9090`); unset keeps REST.
- **WebSocket tickets**, signed with `WS_TICKET_SECRET`, which the compose already requires.
- **File logging.** With `LOG_DIR` set, every log line also goes to
  `<LOG_DIR>/<service>/<instance>.log` as JSON, for the Gateway's `GET /api/logs`.

`docker-compose.yaml` sets `GRPC_PORT` for both and `BROKER_GRPC_URL` (`message-broker:9090`) for
game-service, so game-service's calls go over gRPC through the broker; `BROKER_GRPC_URL=` (empty)
in `.env` keeps them on REST. It sets `LOG_DIR` for both (see [Logs](#logs)). The Gateway
(5.1.0) sends its own traffic through the broker too, by default (`GATEWAY_BROKER_URL`).

#### player-service and game-service 5.0.0

Version 5.0.0 of both services adds their side of the long-running sagas. The sagas themselves are run by the Message Broker; see the [sagas diagram](./docs/diagrams/05-sagas.svg).

- **player-service** serves the XP steps over gRPC. `StealXp` takes `min(max, xp)` under a row lock. `AdjustXp` locks the player row and answers a repeated `operation_id` from the XP ledger, so a saga can retry any step safely.
- **game-service** serves `ApplySteal`, `BeginSessionEnd`, `RevertSessionEnd` and `FinishSession`, each idempotent through a new `saga_operations` table (migrated on start). While a session-end saga runs, the session is `ENDING`: no new actions, steals or cycles.
- With sagas on, a zombie's XP steal answers `200` with the amount taken, `202` with a `saga_id` while a service is down, or `409 STEAL_FAILED` once the saga has given the XP back.

game-service starts sagas only when `BROKER_URL` is set and `SAGAS` is not `off`. `docker-compose.yaml` sets `BROKER_URL` (`http://message-broker:8090`) and leaves `SAGAS` at its default, and the broker it runs (`dimon1/message-broker:5.0.0`) has the saga coordinator, so the steal and session-end sagas are on. `BROKER_URL=` (empty) in `.env` goes back to the direct calls of 4.0.1.

#### etl-service 5.0.0

The data warehouse ETL lives in its own repository, [DimonBel/ETL-team1](https://github.com/DimonBel/ETL-team1), linked here as the `ETL-team1` submodule (`branch = main`) at its 5.0.0 release `c564488`. Its CI publishes `dimon1/etl-service:<version>` and `latest` (linux/amd64 and linux/arm64) on every merge to `main`.

- It copies the eight service databases into a star schema in `warehouse-db` (12 dimensions, 23 facts, 4 analytics views), incrementally, every 60 s and on `POST /v1/runs`. It reads the databases read-only, from the replicas on `:5433`.
- A source that is down fails only its own tables; the next run catches up. Deleted rows are marked `is_deleted`, not removed.
- `GET /health`, `GET /metrics` for Prometheus, `GET /v1/runs`, `GET /v1/warehouse`.
- Configuration, the compose snippet for `warehouse-db` and `etl-service`, and the tests are in [ETL-team1's README](https://github.com/DimonBel/ETL-team1#readme).

In `docker-compose.yaml`:

| Container | Host port | What |
| --- | --- | --- |
| `warehouse-db` | `127.0.0.1:5440` | PostgreSQL 16 holding the star schema (`dw.dim_*`, `dw.fact_*`, views `dw.v_*`), on the `warehouse-pgdata` volume. On its first start it runs [`deploy/warehouse/01-reader.sh`](deploy/warehouse/01-reader.sh), which creates `dw_reader`, a read-only role, when `WAREHOUSE_READER_PASSWORD` is set |
| `etl-service` | `127.0.0.1:8100` | `dimon1/etl-service:5.0.0` (`ETL_IMAGE` to pin another tag). Reads every service database from its replicas on `:5433`, every `ETL_INTERVAL_S` seconds (60) |

Set `WAREHOUSE_DB_PASSWORD` in `.env` (the compose refuses to start without it). `WAREHOUSE_READER_PASSWORD` and `ETL_ADMIN_KEY` are optional; see `.env.example`. The submodule is not needed: `deploy/warehouse/` has a copy of its `initdb` script.

```bash
docker compose up -d warehouse-db etl-service
curl http://localhost:8100/health
curl -X POST -H "X-Admin-Key: $ETL_ADMIN_KEY" http://localhost:8100/v1/runs   # a run now
docker compose exec warehouse-db psql -U warehouse -d warehouse -c "SELECT * FROM dw.v_player_progress LIMIT 10"
```

To update the submodule to a newer release (team only), and the script's copy with it:

```bash
git submodule update --init --remote ETL-team1
cp ETL-team1/initdb/01-reader.sh deploy/warehouse/
```

#### Building exam-service / world-service from source

Each lives in its own private repository, linked here as a git submodule. Their CI publishes
`<version>` and `latest` (linux/amd64 and linux/arm64) on every merge to `main`, so nobody
pushes by hand. To build one locally, with access to it:

```bash
cd exam-service                       # or world-service
docker build -t alexandramihalevschi/exam-service:<version> .
```

After a release, bump the tag in `docker-compose.yaml` and in the table above. Each repository also
has its own `docker-compose.yml` (app + Postgres), which builds from source for running
that service alone. See its README.

### Ports

The ones without a remark are published on the host.

| Service | Port |
| --- | --- |
| player-service | 4001 |
| game-service | 4002 |
| zombie-service | 4003, inside the network only (2 replicas) |
| world-service | 4004, inside the network only (2 replicas) |
| exam-service | 4005, inside the network only (2 replicas) |
| resource-service | 4006, inside the network only (2 replicas) |
| base-service | 4007, inside the network only (2 replicas) |
| crafting-service | 4008, inside the network only (2 replicas) |
| gateway | 8080 |
| service-discovery | 8500 |
| message-broker | 8090, on `127.0.0.1` only (`BROKER_HOST_PORT`); gRPC on 9090, inside the network only |
| etl-service | 8100, on `127.0.0.1` only (`ETL_HOST_PORT`) |
| warehouse-db | 5440, on `127.0.0.1` only (`WAREHOUSE_DB_HOST_PORT`) |
| pgAdmin | 5050, on `127.0.0.1` only (`PGADMIN_HOST_PORT`), started with `--profile dbadmin` |

base-service, crafting-service, zombie-service, resource-service and game-service answer
`GET /health`; player-service answers `GET /api/health`.

base-service and crafting-service run as two replicas each and publish no host port, so ask a
replica from inside its container (`--index 2` for the second one):

```bash
docker compose exec base-service curl -s localhost:4007/health
```

```json
{"status":"ok","service":"base-service","instance":"dca470cc53a1","version":"4.2.0","database":"up","mock_mode":true,"uptime_s":4,"in_flight":0,"max_concurrent":8,"memory_mb":61.0}
```

From `3.0.0`, base-service and crafting-service also answer `GET /status` with the same body.
`in_flight`, `max_concurrent` and `memory_mb` are the load figures Service Discovery reads,
and `instance` says which replica answered.

Each replica registers itself with Service Discovery (`SERVICE_DISCOVERY_URL`, default
`http://service-discovery:8500`, with `DISCOVERY_SECRET`) and deregisters on `docker compose stop`.
The gateway reads the live instances from Service Discovery every 5 s and round-robins over them;
with none listed it falls back to the service name. See what is registered:

```bash
curl http://localhost:8500/health                     # counts of services, instances and bans
curl http://localhost:8500/services/base-service      # every replica, with its status
curl http://localhost:8500/topics                     # which services listen to which topic (4.0.0)
```

The compose runs Service Discovery 4.0.0, [`dimon1/service-discovery:4.0.0`](https://hub.docker.com/r/dimon1/service-discovery)
(the `Service-Discovery-team1` submodule; `SERVICE_DISCOVERY_IMAGE` pins another tag). Besides the
registry and the health checks it keeps the topics each service registers, which the Message Broker
reads, and with `DISCORD_WEBHOOK_URL` set it also says when an instance is back up.

zombie-service and resource-service run as two replicas each too and publish no host port. Their
images have no `curl`, so ask with Ruby (`--index 2` for the second replica):

```bash
docker compose exec zombie-service ruby -rnet/http -e 'puts Net::HTTP.get(URI("http://localhost:4003/health"))'
docker compose exec resource-service ruby -rnet/http -e 'puts Net::HTTP.get(URI("http://localhost:4006/health"))'
```

game-service and player-service run as one instance each, on their host ports:

```bash
curl http://localhost:4002/health  # game-service
curl http://localhost:4001/api/health  # player-service, note the /api prefix
```

game-service reports whether auth enforcement is on, which is worth checking after a boot:

```json
{"status":"ok","version":"0.1.0","service":"game-service","database":"up","auth_bypass":false,"running_sessions":0}
```

exam-service and world-service answer `GET /health` too, with their database status. They run as
two replicas each and publish no host port, so ask from the gateway's container, which has
`wget`; the service name answers from one of the replicas:

```bash
docker compose exec gateway wget -qO- http://exam-service:4005/health   # exam-service
docker compose exec gateway wget -qO- http://world-service:4004/health  # world-service
```

```json
{"status":"ok","version":"4.0.0","service":"exam-service","database":"up","instance_id":"606dbe47aa60","memory_mb":108.8,"in_flight":0,"max_concurrent":50,"uptime_s":42}
```

`instance_id` is the replica's container id, and `in_flight`, `max_concurrent` and `memory_mb`
are its load figures, the same as base-service's and crafting-service's.

Their API routes answer `401` when called directly, because they only accept requests that
came through the API Gateway (see [What each image needs](#what-each-image-needs)).

### Logs

There are three ways to read the logs:

| Where | What it has | Needs |
| --- | --- | --- |
| `GET /api/logs` on the Gateway | one download with the lines of every service, filtered | `LOGS_ADMIN_KEY` in `.env` |
| Grafana, http://localhost:3000 | the output of every container, live (see [Monitoring](#monitoring)) | nothing |
| `docker compose logs <service>` | the output of one service's containers | nothing |

**Downloading them.** Set `LOGS_ADMIN_KEY` in `.env` (`openssl rand -hex 32`) and run
`docker compose up -d` again. While it is empty the Gateway answers `404` on both routes; with it set, a
request without the right `X-Admin-Key` gets `401`.

```bash
# which files there are: one per instance
curl -H "X-Admin-Key: $LOGS_ADMIN_KEY" http://localhost:8080/api/logs/files
# warnings and errors of the last hour, saved as logs-<time>.ndjson
curl -OJ -H "X-Admin-Key: $LOGS_ADMIN_KEY" "http://localhost:8080/api/logs?level=warn&since=1h"
# one request, across the Gateway and every service it reached
curl -H "X-Admin-Key: $LOGS_ADMIN_KEY" "http://localhost:8080/api/logs?request_id=<X-Request-Id>"
```

In PowerShell, use `curl.exe` and `$env:LOGS_ADMIN_KEY`, or paste the key.

The answer is NDJSON, one line per log line in time order, with the service and the instance that wrote it:

```json
{"service":"zombie-service","instance":"46fb05f7d900","ts":"2026-12-24T12:17:02.144Z","level":"info","msg":"registered with service discovery","id":"zombie-service-09b540ce2125","url":"http://46fb05f7d900:4003","discovery":"http://service-discovery:8500"}
```

Filters, all optional: `service`, `instance`, `level` (this level and above), `since` / `until` (`15m`, `2h`,
`1d` or an ISO time), `request_id`, `q` (text) and `limit` (the newest N lines, 10000 by default). They are
described in the [Gateway's README](https://github.com/DimonBel/Gateway-team1#log-download).

The compose sets `LOG_DIR=/var/log/pad` for the services, on the shared `logs` volume, and each
instance writes `<service>/<instance>.log` there. Past `LOG_FILE_MAX_MB` (10) a file is renamed to
`<instance>.log.1`. The files outlive their containers, so the logs of a removed replica can still be
downloaded. message-broker 5.0.0 has no file logging, so its lines are not in the download: read them in Grafana
or with `docker compose logs message-broker`.

### Monitoring

`docker compose up -d` also starts the monitoring stack, configured in `monitoring/`:

| Tool | Address | What it does |
| --- | --- | --- |
| Grafana | http://localhost:3000 (`GRAFANA_HOST_PORT`) | dashboards and log search. No login needed to look; to edit, log in with `GRAFANA_ADMIN_USER` / `GRAFANA_ADMIN_PASSWORD` |
| Prometheus | http://localhost:9095 (`PROMETHEUS_HOST_PORT`) | scrapes the Message Broker, etl-service and the 24 Patroni nodes every 5 s |
| Loki | inside the network only | keeps the logs of every container |
| Alloy | inside the network only | reads the output of this compose project's containers through the Docker socket and sends it to Loki |

Both ports are published on `127.0.0.1` only. Grafana has two dashboards:

- **PAD platform**, the home page: requests, failed answers and latency per service, load per instance, the log
  lines, the database clusters and the sagas. **Service** and **Log text** at the top filter the log lines; paste an
  `X-Request-Id` into **Log text** to follow one request across services.
- **PAD data warehouse**: the ETL runs, and figures from `warehouse-db`. Those are read as `dw_reader`, so they need
  `WAREHOUSE_READER_PASSWORD` set before the warehouse's first start.

### Running before the whole team is up

player-service ships with mock clients of its own, under `lib/player_service/mocks/`, and
records every call it would have made in a `mock_invocations` table, so its own endpoints work
before the services it talks to are reachable.

game-service has no `MOCK_MODE`. It has `BYPASS_AUTH`, which is a different thing: it disables
token checks rather than stubbing outbound calls, and `docker-compose.yaml` turns it off. Its
outbound calls live in `lib/game_service/clients/` and are real HTTP calls to the other
services in this compose file.

base-service, crafting-service and zombie-service ship with `MOCK_MODE`. While it is `true` they use
built-in stand-ins for the services they depend on, so they run and can be tested on
their own.

zombie-service still runs with it on here, so its calls don't reach the real player, resource and
world services, although they are in this compose file. Set `MOCK_MODE=false` in `.env` to call them.

base-service and crafting-service already run with it off here (`BASE_MOCK_MODE`,
`CRAFTING_MOCK_MODE`): they run as replicas, and the stand-ins keep their stock and inventory in
each process, so two replicas would disagree.

exam-service and world-service have no toggle. Every outbound call they make is a real
request through the API Gateway (`GATEWAY_URL`), signed with a service token. Until the
Gateway is in this compose file the calls fail; the failure is logged and never undoes the
change that triggered it (a graded exam stays graded):

| From | To | Call |
| --- | --- | --- |
| exam-service | Player Service | `PATCH /api/players/{player_id}/xp` |
| exam-service | World Service | `POST /api/world/unlocks` |
| exam-service | Crafting Service | `POST /api/crafting/players/{player_id}/unlocks` |
| world-service | Resource Service | `POST /api/resources/points` |
| world-service | Crafting Service | `POST /api/crafting/players/{player_id}/unlocks` |

Watch them with `docker compose logs -f exam-service world-service`.

### Testing

`postman/` holds a collection per service. Import them, or run them headless:

```bash
newman run postman/base-service.postman_collection.json \
  --env-var playerToken="$PLAYER_TOKEN" --env-var serviceToken="$SERVICE_TOKEN"
newman run postman/zombie-service.postman_collection.json \
  --env-var playerToken="$PLAYER_TOKEN" --env-var serviceToken="$SERVICE_TOKEN"
newman run postman/resource-service.postman_collection.json \
  --env-var serviceToken="$SERVICE_TOKEN"
```

base-service and crafting-service publish no host port, so their `00 Health` request can't reach
`localhost:4007` / `4008`. Run Newman inside the compose network instead (the network is
`<folder>_default`, here `pad-team1_default`):

```bash
docker run --rm --network pad-team1_default -v "$PWD/postman:/etc/newman" postman/newman:6-alpine \
  run base-service.postman_collection.json \
  --env-var baseUrl=http://gateway:8080 --env-var serviceUrl=http://base-service:4007 \
  --env-var playerToken="$PLAYER_TOKEN" --env-var serviceToken="$SERVICE_TOKEN"
```

Tokens come from the service itself:

```bash
docker compose exec base-service bundle exec rake token:player
docker compose exec base-service bundle exec rake token:service
docker compose exec zombie-service bundle exec rake token:player
docker compose exec zombie-service bundle exec rake token:service
docker compose exec resource-service bundle exec rake token:service
```

The exam-service and world-service collections sign their own tokens in a pre-request
script. They only need the same secrets as your `.env`:

```bash
newman run postman/exam-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" --env-var service_jwt_secret="$SERVICE_JWT_SECRET"
newman run postman/world-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" --env-var service_jwt_secret="$SERVICE_JWT_SECRET"
```

game-service's collection runs through the Gateway, with a player JWT and that player's id from
a login through the Gateway, and a service JWT from `rake token:service`:

```bash
newman run postman/game-service.postman_collection.json \
  --env-var baseUrl=http://localhost:8080 \
  --env-var token="$PLAYER_TOKEN" --env-var serviceToken="$SERVICE_TOKEN" --env-var playerId="$PLAYER_ID"
```

player-service's collection doesn't work on the shared stack yet: it calls the service directly,
which player-service 5.0.0 refuses, and relies on dev-only routes the published image doesn't have.

See `postman/README.md` for details and last-run results.

### Database scripts

`deploy/db/` holds the schema and the seed data for all eight services as plain SQL, for
anyone who wants to inspect the tables or load them into their own Postgres. The Ruby
containers migrate and seed themselves, so their files are for reference.

exam-service and world-service migrate on boot but don't seed. Since Lab 5, `exam-db` and
`world-db` are HAProxy routers with no `psql` in them, and the Postgres nodes are
`exam-db-1..3` / `world-db-1..3`. To load the demo data, copy the seed into any running node
and run `psql` there against the router, which always sends it to the current leader. The
node already has the database user, password and name in its environment, so nothing has to be
typed in and it doesn't matter which node leads. The same commands work in bash and PowerShell:

```bash
docker compose cp deploy/db/exam-service-seed.sql exam-db-1:/tmp/seed.sql
docker compose exec exam-db-1 sh -c 'PGPASSWORD=$APP_DB_PASSWORD psql -1 -v ON_ERROR_STOP=1 -h exam-db -U $APP_DB_USER -d $APP_DB_NAME -f /tmp/seed.sql'

docker compose cp deploy/db/world-service-seed.sql world-db-1:/tmp/seed.sql
docker compose exec world-db-1 sh -c 'PGPASSWORD=$APP_DB_PASSWORD psql -1 -v ON_ERROR_STOP=1 -h world-db -U $APP_DB_USER -d $APP_DB_NAME -f /tmp/seed.sql'
```

If `exam-db-1` is stopped, use `exam-db-2` or `exam-db-3` instead. `-1` loads the file in one
transaction, so a failed load leaves nothing behind. The seeds don't check for existing rows,
so load them once into an empty database; a second run fails with a duplicate key and changes
nothing.

player-service's seed dump is deliberately partial: its own seed script aborts partway, so
only players and their inventory are in there. `deploy/db/README.md` explains why and what to
fix. game-service migrates and seeds itself on boot like the Ruby services.

Only the seed file is needed here, because the migrations already created the tables.

## New endpoints and answers

### Cache and sessions (Gateway 5.1.0)

The Gateway keeps common GET answers and players' sessions in Redis, so repeated reads and token
checks don't reach the services.

| Part | What it does |
| --- | --- |
| GET cache | the routes under `"cache"` in `Gateway-team1/config/routes.json`, each with its own TTL (15 s to 300 s); only `200` answers are kept |
| `X-Cache` header | `HIT`, `MISS` or `BYPASS` on every cacheable GET |
| invalidation | a write through the Gateway clears that service's cached answers |
| `POST /api/players/logout` | ends the caller's session: `204`, and the same token then gets `401 SESSION_REVOKED` |
| `GET /cache/stats` | hits, misses, the nodes and their share of the ring; needs `X-Admin-Key: $CACHE_ADMIN_KEY`, and `?key=` shows which node owns a key |

The cache is sharded over the Redis nodes in `CACHE_NODES` by consistent hashing, 160 virtual points
per node (`CACHE_VNODES`). When a node goes down only its keys move to the next node, about a third
of them with three nodes, where `hash mod N` would move about two thirds. The algorithm, the
measurements and the comparison with Redis Cluster's hash slots are in
[Gateway-team1/docs/CONSISTENT_HASHING.md](https://github.com/DimonBel/Gateway-team1/blob/main/docs/CONSISTENT_HASHING.md).

In `docker-compose.yaml` the gateway runs `dimon1/gateway:5.1.0` with three Redis nodes, `cache-1..3`
(`CACHE_NODES`). Sessions, logout and `/cache/stats` work as it is. GET answers are cached in
broker mode, when every request goes through the Message Broker, and that is the compose's default
(`GATEWAY_BROKER_URL`, `http://message-broker:8090` when unset). Setting `GATEWAY_BROKER_URL=`
(empty) in `.env` sends requests straight to the services, and GET answers are then not cached.

```bash
curl -i localhost:8080/api/crafting/recipes -H "Authorization: Bearer $JWT"   # broker mode: X-Cache: MISS, then HIT
curl -H "X-Admin-Key: $CACHE_ADMIN_KEY" localhost:8080/cache/stats             # the nodes and their share of the ring
```

### Database replication

Every database is a three node Patroni cluster behind the name the service already used (see
[Database replication and failover](#database-replication-and-failover) and
[db-replication/README.md](db-replication/README.md)). `:5432` on that name is always the leader,
`:5433` the replicas.

```bash
docker compose exec base-db-1 patronictl -c /etc/patroni/patroni.yml list   # who leads, lag, timeline
docker kill <the leader's container>                                         # a replica leads in about 25 s
```

### Sagas (Message Broker 5.0.0)

Work that changes more than one database is a long running saga, coordinated by the Message Broker
instead of two phase commit. Each step commits on its own; the broker keeps a durable log of every
saga in Postgres, retries a step while its service is down, and after a refusal or a passed deadline
undoes the finished steps in reverse. A step after the pivot is only retried forward.

| Saga | Steps (undo in brackets) |
| --- | --- |
| `zombie-steal` | player takes the XP (gives it back), game applies the steal |
| `session-end` | game marks the session ending (reverts it), player credits each survivor, game finishes the session |
| `exam-passed` | exam locks the rewards (cancels them), player credits the XP (takes it back), world opens the course's wing (pivot), exam grants the rewards and publishes `exam.passed` |
| `resource-node` | world marks the node pending (removes it), resource creates the point (pivot), world activates the node and publishes `world.resource_node_created` |

| Broker endpoint | What it does |
| --- | --- |
| `POST /v1/sagas/:type` | starts a saga (service token), `?wait_ms=` waits for the end: `200` when finished, `202` while running |
| `GET /v1/sagas/:id` | the saga's state and steps |
| `GET /v1/admin/sagas` | sagas by state and type; needs `x-broker-admin-secret` |
| `POST /v1/admin/sagas/:id/retry` | tries the undo steps of a stuck saga again |

A zombie STEAL answers `200` with the XP taken, `202` with the `saga_id` while a service is down, or
`409 STEAL_FAILED` when the steal was undone.

### When a write fails halfway (base-service, crafting-service 5.0.0)

Some writes spend resources in resource-service or take an item from player-service before saving
their own row: barricades, rooms, facilities, storage, Kiki, decorations and crafting jobs. If the
other service definitely refuses, or the service's own save is refused (not a lost connection), the
first step is undone and the answer is final for that `event_id`:

```json
409 {"error": "world-service answered NOT_FOUND", "compensated": true}
```

A retry with the same `event_id` gets the same answer and costs nothing; a new `event_id` does the
work, paid once. When the outcome is open (the service's own database is down, or the other service
timed out and may have run), nothing is undone: the answer is a retryable `5xx`, and a retry with the
same `event_id` finishes the work, paid once. A caller that only got a `504` from the Gateway retries
with the same id and gets whatever the service settled on.

## Authentication

All endpoints marked with **Headers: `Authorization: Bearer <jwt>`** require a valid JWT issued by the **Player Service**. The token contains:

- `sub` the player UUID
- `roles` e.g. `["player"]`, `["player", "moderator"]`

Cross-service calls (e.g. Game Service → Resource Service) use a dedicated **service-to-service JWT** signed with a shared internal secret.

---

## 1. Player Service

Handles the **global identity and progression** of players: registration, authentication, profiles, friends, online presence, XP, levels and progression. Also owns each player's **persistent inventory** of consumables, cosmetics and other player-owned objects.

### Responsibilities

- Register and authenticate players.
- Issue JWTs upon successful login.
- Manage profiles, XP, levels and progression.
- Manage friends, friend requests and online presence.
- Own the persistent player inventory (consumables, cosmetics, equipment).

### Endpoints

#### Register a Player

`POST /api/players/register`
Description: Creates a new player account.
Payload:

```json
{
  "username": "undead_survivor",
  "email": "player@faf.university",
  "password": "<hashed_password>"
}
```

Success Response (201 Created):

```json
{
  "player_id": "player-uuid-123",
  "username": "undead_survivor",
  "level": 1,
  "xp": 0
}
```

#### Login

`POST /api/players/login`
Description: Authenticates a player and returns a JWT.
Payload:

```json
{
  "email": "player@faf.university",
  "password": "<plain_password>"
}
```

Success Response (200 OK):

```json
{
  "jwt": "<jwt_token>",
  "player_id": "player-uuid-123",
  "roles": ["player"]
}
```

#### Get Player Profile

`GET /api/players/{player_id}`
Description: Retrieves public profile information for a player.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{
  "player_id": "player-uuid-123",
  "username": "undead_survivor",
  "level": 7,
  "xp": 1340,
  "university": "FAF",
  "title": "Survivor of the Pumpkin"
}
```

#### Update Player Profile

`PATCH /api/players/{player_id}`
Description: Updates the player's public profile.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{
  "title": "Pumpkin Slayer",
  "avatar": "axe_wielding"
}
```

#### Delete Player Profile

`DELETE /api/players/{player_id}`
Description: Deletes the account. Inventory and active trades are released first.

Success Response (204 No Content)

#### Level XP

`GET /api/players/{player_id}/xp`
Description: Reads the progression counters.
Payload: —

Success Response (200 OK):

```json
{
  "player_id": "player-uuid-123",
  "xp": 3420,
  "level": 7,
  "xp_to_next_level": 580
}
```

#### Update XP

`PATCH /api/players/{player_id}/xp`
Description: Adds or removes XP. Called by Game Service (kills, finished actions), Exam Service (passed exams) and Tourist Zombies (stealing XP). Idempotent through `operation_id`.
Payload:

```json
{
  "operation_id": "xp-op-uuid-555",
  "delta": 250,
  "reason": "EXAM_PASSED",
  "source_service": "exam-service"
}
```

Success Response (200 OK):

```json
{
  "player_id": "player-uuid-123",
  "xp": 3670,
  "level": 8,
  "leveled_up": true
}
```

#### Get Player Inventory

`GET /api/players/{player_id}/inventory`
Description: Returns the player's full inventory.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "item_id": "coffee-01", "name": "Coffee", "count": 3 },
  { "item_id": "energy-01", "name": "Energy Drink", "count": 1 },
  { "item_id": "sandwich-01", "name": "Davidan Sandwich", "count": 2 },
  { "item_id": "axe-01", "name": "Improvised Axe", "count": 1 }
]
```

#### Add Item to Inventory **[internal]**

`POST /api/players/{player_id}/inventory`
Description: Puts an item in the inventory. Called by Crafting Service (crafted object), World Service (Kiki reward) and Game Service (loot). Idempotent through `operation_id`.
Payload:

```json
{
  "operation_id": "grant-uuid-901",
  "code": "ZOMBIE_DETECTOR",
  "type": "equipment",
  "quantity": 1,
  "source": "crafting-service"
}
```

Success Response (201 Created):

```json
{
  "item_id": "item-uuid-12",
  "code": "ZOMBIE_DETECTOR",
  "quantity": 1
}
```

#### Update / Consume Item

`PATCH /api/players/{player_id}/inventory/{item_id}`
Description: Changes the quantity of an item. Consuming a Coffee is `delta: -1`; the record stays at quantity 0 instead of being deleted (CRU only).
Payload:

```json
{
  "operation_id": "consume-uuid-33",
  "delta": -1,
  "reason": "CONSUMED"
}
```

Success Response (200 OK):

```json
{
  "item_id": "item-uuid-1",
  "code": "COFFEE",
  "quantity": 2
}
```

### Add Friend

`POST /api/players/{player_id}/friends`
Description: Sends a friend request.
Payload:

```json
{
  "target_player_id": "player-uuid-456"
}
```

Success Response (201 Created):

```json
{
  "friendship_id": "friend-uuid-10",
  "target_player_id": "player-uuid-456",
  "status": "PENDING"
}
```

#### Get Friends List

`GET /api/players/{player_id}/friends`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "player_id": "player-uuid-456", "username": "kiki", "status": "online" }]
```

#### Remove Friend

`DELETE /api/players/{player_id}/friends/{friendship_id}`
Description: Removes the friendship or cancels the request.
Payload: —

Success Response (204 No Content)

#### Create a Trade

`POST /api/trades`
Description: Opens a trade offer towards another player. Works across lobbies/universities. Ownership of every offered item is verified here and the items are locked until the trade resolves.
Payload:

```json
{
  "from_player_id": "player-uuid-123",
  "to_player_id": "player-uuid-456",
  "offered_items": [{ "item_id": "item-uuid-9", "quantity": 1 }],
  "requested_items": [{ "code": "ENERGY_DRINK", "quantity": 2 }]
}
```

Success Response (201 Created):

```json
{
  "trade_id": "trade-uuid-77",
  "status": "PENDING",
  "expires_at": "2026-09-10T14:15:00Z"
}
```

Errors: `403 ITEM_NOT_OWNED`, `409 ITEM_ALREADY_LOCKED`

#### Accept a Trade

`POST /api/trades/{trade_id}/accept`
Description: Executes the transfer atomically — both sides move or neither does. On failure everything is rolled back and the items unlocked.
Payload:

```json
{
  "player_id": "player-uuid-456"
}
```

Success Response (200 OK):

```json
{
  "trade_id": "trade-uuid-77",
  "status": "COMPLETED",
  "completed_at": "2026-09-10T14:06:40Z"
}
```

Errors: `409 TRADE_EXPIRED`, `409 REQUESTED_ITEMS_MISSING`

#### Reject / Cancel a Trade

`POST /api/trades/{trade_id}/reject`
Description: Cancels the offer and unlocks the items. Callable by either side.
Payload: —

Success Response (200 OK):

```json
{
  "trade_id": "trade-uuid-77",
  "status": "REJECTED"
}
```

#### List Trades

`GET /api/trades?player_id={player_id}&status=PENDING`
Description: Returns the trades a player is involved in.
Payload: —

Success Response (200 OK):

```json
{
  "trades": [
    {
      "trade_id": "trade-uuid-77",
      "from_player_id": "player-uuid-123",
      "to_player_id": "player-uuid-456",
      "status": "PENDING"
    }
  ]
}
```

---

## 2. Game Service

The **central real-time gameplay service**. Owns game sessions/lobbies, the day/night cycle, session timers and timed player actions. Also coordinates player trading, zombie behavior and short-lived game events. **Does not permanently own the university map or player inventory.**

### Responsibilities

- Create, join and leave game lobbies.
- Run the day/night cycle and tick timers.
- Start asynchronous actions (chop benches, scavenge canteen, clear room, barricade, repair/upgrade base).
- Push live progress over WebSockets.
- Coordinate trading between players (possibly across universities).
- Verify ownership and perform atomic inventory transfers.
- Manage short-lived zombie behavior during a cycle.
- Notify players and services when actions, attacks or cycles finish.

### REST Endpoints

#### Create a Lobby

`POST /api/game/lobbies`
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{
  "host_id": "player-uuid-123",
  "university": "FAF",
  "max_players": 8,
  "name": "Cab Survivors"
}
```

Success Response (201 Created):

```json
{
  "lobby_id": "lobby-uuid-789",
  "host_id": "player-uuid-123",
  "university": "FAF",
  "day_cycle": 1,
  "phase": "day",
  "players": ["player-uuid-123"]
}
```

#### List Lobbies

`GET /api/game/lobbies`
Description: Every lobby, newest first, whatever its status (`open`, `in_game` or `closed`).
Headers: `Authorization: Bearer <jwt>`
Payload: —

Success Response (200 OK):

```json
{
  "lobbies": [
    {
      "lobby_id": "lobby-uuid-789",
      "name": "Cab Survivors",
      "host_id": "player-uuid-123",
      "university": "FAF",
      "max_players": 8,
      "status": "open",
      "day_cycle": 1,
      "phase": "day",
      "players": ["player-uuid-123"]
    }
  ]
}
```

#### Get a Lobby

`GET /api/game/lobbies/{lobby_id}`
Description: One lobby, with its players in the order they joined.
Headers: `Authorization: Bearer <jwt>`
Payload: —

Success Response (200 OK): one lobby object, same shape as in "List Lobbies".

Errors: `404 NOT_FOUND`

#### Join a Lobby

`POST /api/game/lobbies/{lobby_id}/join`
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "player_id": "player-uuid-456" }
```

#### Leave a Lobby

`POST /api/game/lobbies/{lobby_id}/leave`
Description: When the host leaves, the player who joined first after them becomes the host; when the last player leaves, the lobby is closed.
Headers: `Authorization: Bearer <jwt>`
Payload (without `player_id`, the caller leaves):

```json
{ "player_id": "player-uuid-456" }
```

Success Response (200 OK): the lobby without that player, same shape as in "List Lobbies".

Errors: `404 NOT_FOUND`, `409 NOT_A_MEMBER`

#### Start a Session

`POST /api/lobbies/{lobby_id}/start`
Description: Host starts the game. Game Service pulls the map from World Service and the zombie configurations from Zombie Service, then begins the first day.
Payload:

```json
{
  "cycle_duration_seconds": 300,
  "semester_length_cycles": 14
}
```

Success Response (201 Created):

```json
{
  "session_id": "session-uuid-900",
  "lobby_id": "lobby-uuid-77",
  "cycle": "DAY",
  "cycle_number": 1,
  "map_id": "map-uuid-5",
  "started_at": "2026-09-10T14:00:00Z"
}
```

Errors: `403 NOT_LOBBY_HOST`, `409 NOT_ENOUGH_PLAYERS`

#### Get Session State

`GET /api/sessions/{session_id}`
Description: Snapshot of the running game — used on reconnect before the WebSocket takes over.
Payload: —

Success Response (200 OK):

```json
{
  "session_id": "session-uuid-900",
  "status": "RUNNING",
  "cycle": "NIGHT",
  "cycle_number": 4,
  "cycle_ends_at": "2026-09-10T14:25:00Z",
  "alive_zombies": 12,
  "players": [
    {
      "player_id": "player-uuid-123",
      "health": 80,
      "current_room_id": "room-uuid-3"
    }
  ]
}
```

#### End a Session

`POST /api/sessions/{session_id}/end`
Description: Ends the semester. Final XP is pushed to Player Service, results to Exam Service.
Payload: —

Success Response (200 OK):

```json
{
  "session_id": "session-uuid-900",
  "status": "FINISHED",
  "survivors": ["player-uuid-123"],
  "cycles_survived": 14
}
```

#### Start a Timed Action

`POST /api/game/lobbies/{lobby_id}/actions`
Description: Starts an async action like "chop bench for 10 minutes". Returns immediately; progress is pushed over WebSockets.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{
  "player_id": "player-uuid-123",
  "action_type": "chop_bench",
  "target": "bench-room-A1",
  "duration_seconds": 600
}
```

Success Response (202 Accepted):

```json
{
  "action_id": "action-uuid-001",
  "status": "in_progress",
  "started_at": "2026-09-05T10:00:00Z",
  "completes_at": "2026-09-05T10:10:00Z"
}
```

Error Response (409 Conflict):

```json
{ "error": "Player already has an active action." }
```

#### Get Action Status

`GET /api/sessions/{session_id}/actions/{action_id}`
Description: Polling fallback for when the WebSocket dropped. On completion the reward comes from Resource Service, this service only reports it.
Payload: —

Success Response (200 OK):

#### Cancel an Action

`DELETE /api/game/actions/{action_id}`
Headers: `Authorization: Bearer <jwt>`

#### Trade in a Lobby

`POST /api/game/lobbies/{lobby_id}/trades`
Description: Swaps items between two players of the lobby at once, with no offer to accept (for that, see ["Create a Trade"](#create-a-trade) in Player Service). Game Service checks both are in the lobby, then has Resource Service take the items from both sides and give them to the other; if a step fails, the ones before it are undone and no trade is recorded. The lobby gets a `trade_offer` WebSocket event.
Headers: `Authorization: Bearer <jwt>`
Payload (`from_player_id` defaults to the caller, `cross_university` to `false`):

```json
{
  "from_player_id": "player-uuid-123",
  "to_player_id": "player-uuid-456",
  "offer": [{ "item_id": "coffee-01", "count": 2 }],
  "request": [{ "item_id": "metal-01", "count": 5 }],
  "cross_university": true
}
```

Success Response (200 OK):

```json
{
  "trade_id": "trade-uuid-78",
  "status": "completed"
}
```

Error Response (409 Conflict), when either side doesn't have the items:

```json
{ "error": "Insufficient items to complete trade." }
```

Errors: `404 NOT_FOUND`, `409 NOT_A_MEMBER`, `422 VALIDATION_FAILED` (e.g. a trade with yourself), `503 SERVICE_UNAVAILABLE` (Resource Service can't be reached)

#### Start an Encounter **[internal]**

`POST /api/game/lobbies/{lobby_id}/encounters`
Description: Records that a zombie met a player; called by Zombie Service. A professor zombie also requests an exam for the player from Exam Service; if that fails, no encounter is recorded. The lobby gets an `encounter_started` WebSocket event.
Headers: `Authorization: Bearer <service_jwt>`
Payload (only `player_id` is required; `zombie_type` defaults to `student_zombie`):

```json
{
  "player_id": "player-uuid-123",
  "zombie_type": "professor_zombie",
  "zombie_id": "zombie-uuid-31",
  "room_id": "exam-hall-3"
}
```

Success Response (200 OK); for any other zombie `exam_requested` is `false` and `exam_id` is `null`:

```json
{
  "encounter_id": "encounter-uuid-12",
  "exam_requested": true,
  "exam_id": "exam-uuid-14"
}
```

Errors: `403 FORBIDDEN` (a player token), `409 EXAM_ALREADY_ACTIVE`, `422 VALIDATION_FAILED`, `503 NO_EXAM_AVAILABLE`, `503 SERVICE_UNAVAILABLE`

#### Zombie Action **[internal]**

`POST /api/sessions/{session_id}/zombie-actions`
Description: An action issued by a zombie instance instead of a player, as part of the behavior Game Service drives during the current cycle. A `PROFESSOR` zombie triggers an exam request towards Exam Service; a `TOURIST` zombie steals resources or XP. Same async contract as player actions — `202` plus a WebSocket event — different actor. The `zombie_id` is only valid within the cycle that spawned it.
Payload:

```json
{
  "zombie_id": "zombie-uuid-31",
  "zombie_type": "PROFESSOR",
  "action": "ADMINISTER_EXAM",
  "target_player_id": "player-uuid-123",
  "room_id": "room-uuid-3"
}
```

Success Response (202 Accepted):

```json
{
  "action_id": "zaction-uuid-77",
  "status": "IN_PROGRESS",
  "exam_id": "exam-uuid-14",
  "deadline_seconds": 120
}
```

Tourist variant:

```json
{
  "zombie_id": "zombie-uuid-52",
  "zombie_type": "TOURIST",
  "action": "STEAL",
  "target_player_id": "player-uuid-123",
  "steal_target": "XP"
}
```

```json
{
  "action_id": "zaction-uuid-78",
  "status": "COMPLETED",
  "stolen": { "type": "XP", "amount": 40 }
}
```

#### Advance Day/Night Cycle

`POST /api/game/lobbies/{lobby_id}/cycle`
Headers: `Authorization: Bearer <service_jwt>`

### WebSocket Connection

`wss://api.undead/ws/game/lobbies/{lobby_id}?token=<JWT>`

#### Client Server Events

```json
{ "type": "join_lobby",  "lobby_id": "lobby-uuid-789" }
{ "type": "leave_lobby", "lobby_id": "lobby-uuid-789" }
{ "type": "action_progress_request", "action_id": "action-uuid-001" }
```

#### Server Client Events

```json
{ "type": "action_started",   "action_id": "...", "player_id": "...", "duration_seconds": 600 }
{ "type": "action_progress",  "action_id": "...", "elapsed_seconds": 120, "percent": 20 }
{ "type": "action_completed", "action_id": "...", "reward": [{ "item_id": "wood-01", "count": 4 }] }
{ "type": "zombie_attack",    "zombie_id": "...", "target_player_id": "...", "damage": 15 }
{ "type": "trade_offer",      "trade_id": "...", "from_player_id": "...", "offer": [...] }
{ "type": "cycle_changed",    "phase": "night", "day": 2 }
{ "type": "encounter_started","encounter_id": "...", "zombie_type": "professor_zombie" }
```

---

## 3. Zombie Service

Manages **zombie type definitions, behaviour configurations and per-instance state** within a game session (lobby). The service owns zombie instances, their current state/stats and their inventories, so that when a zombie steals resources from the world or from players those items are held by the zombie instance until it is killed. On death, the zombie's full inventory is transferred atomically to the player who killed it.

### Responsibilities

- Maintain a registry of zombie types with full CRUD: create, read, update and delete their stats, loot and behaviour configurations.
- CRUD zombie instances within a session: spawn, list, get, update and despawn.
- Track each zombie instance's current state (status, room, active behaviours).
- Track each zombie instance's stats (type, health, damage, ...).
- Own each zombie instance's inventory of stolen resources (read/update).
- Transfer a zombie's full inventory to the killing player on death.
- Provide zombie type data to Game Service for encounter resolution.

### Endpoints

#### Zombie Type CRUD

##### Create a Zombie Type

`POST /api/zombies/types`
Description: Creates a new zombie type definition with its stats and behaviour configuration. Used at season bootstrap and by moderators to add new enemy types.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "type_id": "tourist_zombie",
  "name": "Tourist Zombie",
  "health": 80,
  "damage": 12,
  "speed": 1.5,
  "loot_table_id": "loot-tourist-01",
  "behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 5 }
  ]
}
```

Success Response (201 Created):

```json
{
  "type_id": "tourist_zombie",
  "name": "Tourist Zombie",
  "health": 80,
  "damage": 12,
  "speed": 1.5,
  "loot_table_id": "loot-tourist-01",
  "behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 5 }
  ]
}
```

##### List Zombie Types

`GET /api/zombies/types`
Description: Returns all configured zombie types with their stats and behaviours.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[
  {
    "type_id": "professor_zombie",
    "name": "Professor Zombie",
    "health": 100,
    "damage": 15,
    "speed": 1.2,
    "loot_table_id": "loot-professor-01"
  },
  {
    "type_id": "fast_zombie",
    "name": "Caffeinated Sprinter",
    "health": 60,
    "damage": 10,
    "speed": 3.0,
    "loot_table_id": "loot-sprinter-01"
  }
]
```

##### Get Zombie Type Details

`GET /api/zombies/types/{type_id}`
Description: Returns full details for a single zombie type, including its behaviour rules.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "type_id": "professor_zombie",
  "name": "Professor Zombie",
  "health": 100,
  "damage": 15,
  "speed": 1.2,
  "loot_table_id": "loot-professor-01",
  "behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 5 },
    { "trigger": "player_in_room", "action": "steal", "max_items": 2 },
    { "trigger": "day_phase", "action": "hide", "location": "exam_hall" }
  ]
}
```

Error Response (404 Not Found):

```json
{ "error": "Zombie type not found." }
```

##### Update a Zombie Type

`PATCH /api/zombies/types/{type_id}`
Description: Edits a zombie type's stats or behaviour rules without recreating it, so existing instances keep referencing a valid `type_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "health": 95,
  "speed": 1.4,
  "behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 6 }
  ]
}
```

Success Response (200 OK):

```json
{
  "type_id": "professor_zombie",
  "name": "Professor Zombie",
  "health": 95,
  "damage": 15,
  "speed": 1.4,
  "loot_table_id": "loot-professor-01",
  "behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 6 },
    { "trigger": "player_in_room", "action": "steal", "max_items": 2 },
    { "trigger": "day_phase", "action": "hide", "location": "exam_hall" }
  ]
}
```

##### Delete a Zombie Type

`DELETE /api/zombies/types/{type_id}`
Description: Removes a zombie type from the registry. Refused while active instances still reference it.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "type_id": "tourist_zombie", "deleted": true }
```

Error Response (409 Conflict):

```json
{ "error": "Cannot delete a zombie type that still has active instances." }
```

#### Zombie Instance CRUD (in a Session)

##### List Zombie Instances in a Session

`GET /api/zombies/lobbies/{lobby_id}/instances`
Description: Returns all active zombie instances in a session (lobby), including their current state, stats and inventories.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[
  {
    "zombie_id": "zombie-uuid-001",
    "type_id": "professor_zombie",
    "lobby_id": "lobby-uuid-789",
    "health": 100,
    "room_id": "exam-hall-3",
    "state": { "status": "idle", "phase": "day" },
    "inventory": [
      { "item_id": "coffee-01", "count": 1 },
      { "item_id": "metal-01", "count": 3 }
    ]
  }
]
```

##### Spawn a Zombie Instance (Create)

`POST /api/zombies/lobbies/{lobby_id}/instances`
Description: Spawns a new zombie instance in a session. Called by Game Service at cycle transitions or encounter triggers.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "type_id": "professor_zombie",
  "room_id": "exam-hall-3"
}
```

Success Response (201 Created):

```json
{
  "zombie_id": "zombie-uuid-002",
  "type_id": "professor_zombie",
  "lobby_id": "lobby-uuid-789",
  "health": 100,
  "room_id": "exam-hall-3",
  "state": { "status": "idle", "phase": "day" },
  "inventory": []
}
```

##### Get a Zombie Instance (Read)

`GET /api/zombies/lobbies/{lobby_id}/instances/{zombie_id}`
Description: Returns a single zombie instance's full record — state, stats and inventory.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "type_id": "professor_zombie",
  "lobby_id": "lobby-uuid-789",
  "health": 60,
  "room_id": "canteen",
  "state": { "status": "stealing", "target_player_id": "player-uuid-123", "phase": "day" },
  "inventory": [
    { "item_id": "coffee-01", "count": 1 },
    { "item_id": "metal-01", "count": 3 }
  ]
}
```

Error Response (404 Not Found):

```json
{ "error": "Zombie instance not found." }
```

##### Update a Zombie Instance (Update)

`PATCH /api/zombies/lobbies/{lobby_id}/instances/{zombie_id}`
Description: Updates structural instance fields such as the room the zombie currently occupies. For state, stats or inventory changes, use the dedicated `/state`, `/stats` and `/inventory` endpoints below.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "room_id": "library-2" }
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "type_id": "professor_zombie",
  "lobby_id": "lobby-uuid-789",
  "health": 60,
  "room_id": "library-2",
  "state": { "status": "stealing", "target_player_id": "player-uuid-123", "phase": "day" },
  "inventory": [
    { "item_id": "coffee-01", "count": 1 },
    { "item_id": "metal-01", "count": 3 }
  ]
}
```

##### Despawn a Zombie Instance (Delete)

`DELETE /api/zombies/lobbies/{lobby_id}/instances/{zombie_id}`
Description: Removes a zombie instance from the session without transferring its loot (event despawn, server cleanup, zombie fled). To hand the inventory to a killing player, use the "Zombie Killed" flow below instead.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "zombie_id": "zombie-uuid-001", "lobby_id": "lobby-uuid-789", "despawned": true }
```

Error Response (409 Conflict):

```json
{ "error": "Zombie instance not found or already despawned." }
```

#### Zombie State (Read / Update)

##### Get Zombie State

`GET /api/zombies/instances/{zombie_id}/state`
Description: Returns the zombie's current behavioural state.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "status": "chasing",
  "room_id": "exam-hall-3",
  "target_player_id": "player-uuid-123",
  "active_behaviours": [
    { "trigger": "player_nearby", "action": "chase", "range_tiles": 5 }
  ],
  "phase": "day"
}
```

##### Update Zombie State

`PATCH /api/zombies/instances/{zombie_id}/state`
Description: Updates the zombie's behavioural state (idle → chasing → stealing → hiding/dead). Called by Game Service during encounters and by the zombie tick loop.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "status": "stealing",
  "room_id": "canteen",
  "target_player_id": "player-uuid-456"
}
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "status": "stealing",
  "room_id": "canteen",
  "target_player_id": "player-uuid-456",
  "active_behaviours": [
    { "trigger": "player_in_room", "action": "steal", "max_items": 2 }
  ],
  "phase": "day"
}
```

#### Zombie Stats (Read / Update)

##### Get Zombie Stats

`GET /api/zombies/instances/{zombie_id}/stats`
Description: Returns the zombie's combat-relevant stats (type, health, damage, ...).
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "type_id": "professor_zombie",
  "health": 60,
  "max_health": 100,
  "damage": 15,
  "speed": 1.2
}
```

##### Update Zombie Stats

`PATCH /api/zombies/instances/{zombie_id}/stats`
Description: Updates the zombie's current stats (e.g. damage taken during a fight). Idempotent under a per-event `event_id` where needed.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "health": 40 }
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "type_id": "professor_zombie",
  "health": 40,
  "max_health": 100,
  "damage": 15,
  "speed": 1.2
}
```

#### Zombie Inventory (Read / Update)

##### Get Zombie Inventory

`GET /api/zombies/instances/{zombie_id}/inventory`
Description: Returns the zombie's full inventory of stolen resources. Called by Game Service when a zombie is killed to know what to transfer.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[
  { "item_id": "coffee-01", "count": 1 },
  { "item_id": "metal-01", "count": 6 },
  { "item_id": "wood-01", "count": 2 }
]
```

##### Update Zombie Inventory

`PATCH /api/zombies/instances/{zombie_id}/inventory`
Description: Adds or removes stolen items from the zombie's inventory. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "operation": "add",
  "items": [
    { "item_id": "sandwich-01", "count": 1 }
  ],
  "event_id": "evt-uuid-steal-002"
}
```

Success Response (200 OK):

```json
[
  { "item_id": "coffee-01", "count": 1 },
  { "item_id": "metal-01", "count": 6 },
  { "item_id": "wood-01", "count": 2 },
  { "item_id": "sandwich-01", "count": 1 }
]
```

Error Response (409 Conflict):

```json
{ "error": "Insufficient items to remove from zombie inventory." }
```

#### Zombie Event Flows

The following endpoints reuse the primitives above for in-game event flows.

##### Zombie Steals from World

`POST /api/zombies/instances/{zombie_id}/steal-world`
Description: Records resources stolen by a zombie from a world tile. Convenience wrapper over "Update Zombie Inventory" (`operation: add`); also reserves the grabbed amount on the Resource Service map. Called by World Service when a zombie occupies a resource node. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-steal-001",
  "room_id": "lab-204",
  "items": [
    { "item_id": "metal-01", "count": 3 },
    { "item_id": "wood-01", "count": 2 }
  ]
}
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "inventory": [
    { "item_id": "coffee-01", "count": 1 },
    { "item_id": "metal-01", "count": 6 },
    { "item_id": "wood-01", "count": 2 }
  ]
}
```

##### Zombie Steals from Player

`POST /api/zombies/instances/{zombie_id}/steal-player`
Description: Records resources stolen by a zombie from a player's inventory. Convenience wrapper over "Update Zombie Inventory"; also deducts the items from the Player Service inventory. Called by Game Service during encounter resolution. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-steal-002",
  "player_id": "player-uuid-123",
  "items": [{ "item_id": "sandwich-01", "count": 1 }]
}
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "inventory": [
    { "item_id": "coffee-01", "count": 1 },
    { "item_id": "metal-01", "count": 6 },
    { "item_id": "wood-01", "count": 2 },
    { "item_id": "sandwich-01", "count": 1 }
  ]
}
```

##### Zombie Killed

`POST /api/zombies/instances/{zombie_id}/killed`
Description: Transfers the zombie's full inventory to the player who killed it, clears its state/stats and despawns it. Internally: reads the inventory, credits the killer via Player Service, then removes the instance. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-kill-001",
  "killer_player_id": "player-uuid-123",
  "lobby_id": "lobby-uuid-789"
}
```

Success Response (200 OK):

```json
{
  "zombie_id": "zombie-uuid-001",
  "type_id": "professor_zombie",
  "transferred_items": [
    { "item_id": "coffee-01", "count": 1 },
    { "item_id": "metal-01", "count": 6 },
    { "item_id": "wood-01", "count": 2 },
    { "item_id": "sandwich-01", "count": 1 }
  ],
  "despawned": true
}
```

Error Response (409 Conflict):

```json
{ "error": "Zombie instance not found or already despawned." }
```

---

## 4. Resource Service

Acts as the **single source of truth for resource quantities in a game session**: how much of every resource exists on the map (resource points), how much of every resource is held by any individual entity (player, zombie, base, crafting job) and an immutable audit trail of every movement as a transaction. Game Service, World Service, Base Service and Crafting Service all request resources through this service. All mutating operations are idempotent via `event_id` — resources are never duplicated and never silently disappear.

### Responsibilities

- CRUD resource points on the map (location + resource type + current amount / capacity).
- Serve the current amount of any resource on the map and update it (restock / deplete / set).
- Track and update the resource count held by any individual entity.
- Execute gathering actions: atomically deduct from a map location and credit the gathering entity, returning the appropriate amount actually gathered.
- Record every gather / transfer / allocation as a transaction and expose its details for verification.

### Endpoints

#### Resource Point CRUD

##### List Resource Points on the Map

`GET /api/resources/points`
Description: Returns all resource points on the map, optionally filtered by `room_id` or `resource`.
Headers: `Authorization: Bearer <service_jwt>`
Query Parameters: `room_id` (optional), `resource` (optional)
Success Response (200 OK):

```json
[
  {
    "point_id": "point-uuid-001",
    "room_id": "lab-204",
    "resource": "metal-01",
    "amount": 12,
    "max_amount": 30
  },
  {
    "point_id": "point-uuid-002",
    "room_id": "canteen",
    "resource": "food-01",
    "amount": 30,
    "max_amount": 50
  }
]
```

##### Create a Resource Point

`POST /api/resources/points`
Description: Creates a new resource point on the map. Called by World Service when a room / resource node is unlocked, or by moderators pre-seeding a season.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "room_id": "lab-204",
  "resource": "metal-01",
  "amount": 15,
  "max_amount": 40
}
```

Success Response (201 Created):

```json
{
  "point_id": "point-uuid-003",
  "room_id": "lab-204",
  "resource": "metal-01",
  "amount": 15,
  "max_amount": 40
}
```

##### Get a Resource Point

`GET /api/resources/points/{point_id}`
Description: Returns full details for a single resource point.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "point_id": "point-uuid-001",
  "room_id": "lab-204",
  "resource": "metal-01",
  "amount": 9,
  "max_amount": 30
}
```

Error Response (404 Not Found):

```json
{ "error": "Resource point not found." }
```

##### Update a Resource Point

`PATCH /api/resources/points/{point_id}`
Description: Edits a resource point's type or capacity. Use "Update Resource Amount on the Map" below for routine restock / consume deltas.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "resource": "scrap-01", "max_amount": 60 }
```

Success Response (200 OK):

```json
{
  "point_id": "point-uuid-001",
  "room_id": "lab-204",
  "resource": "scrap-01",
  "amount": 9,
  "max_amount": 60
}
```

##### Delete a Resource Point

`DELETE /api/resources/points/{point_id}`
Description: Removes a resource point from the map (e.g. a room converted to another type). Refused while a gather transaction is in flight.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "point_id": "point-uuid-001", "deleted": true }
```

#### Resource Amount on the Map (Read / Update)

##### Get Resource Amount on the Map

`GET /api/resources/map`
Description: Returns the amount of any resource on the map. Filter by `room_id`, `resource`, or both; with no filters it returns the full map's amounts.
Headers: `Authorization: Bearer <service_jwt>`
Query Parameters: `room_id` (optional), `resource` (optional)
Success Response (200 OK):

```json
[
  { "room_id": "lab-204", "resource": "metal-01", "amount": 9 },
  { "room_id": "lab-204", "resource": "wood-01", "amount": 6 },
  { "room_id": "canteen", "resource": "food-01", "amount": 22 }
]
```

Error Response (404 Not Found):

```json
{ "error": "No such resource." }
```

##### Update Resource Amount on the Map

`PATCH /api/resources/map`
Description: Adjusts the amount of a resource at a map location: `set` (restock to a value), `add` or `remove` (delta). Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-restock-001",
  "room_id": "lab-204",
  "resource": "metal-01",
  "operation": "set",
  "amount": 20
}
```

Success Response (200 OK):

```json
{ "room_id": "lab-204", "resource": "metal-01", "amount": 20 }
```

Error Response (409 Conflict):

```json
{ "error": "Insufficient amount of metal-01 in lab-204." }
```

#### Entity Resource Count (Read / Update)

Every individual resource holder — a player, a zombie, the base or a crafting job — is addressed as an entity.

##### Get Entity Resource Count

`GET /api/resources/entities/{entity_type}/{entity_id}`
Description: Returns the current resource counts of a single entity. `entity_type` ∈ `player` | `zombie` | `base` | `crafting_job`.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[
  { "item_id": "metal-01", "count": 3 },
  { "item_id": "wood-01", "count": 2 }
]
```

Error Response (404 Not Found):

```json
{ "error": "Entity not found." }
```

##### Update Entity Resource Count

`PATCH /api/resources/entities/{entity_type}/{entity_id}`
Description: Updates the resource counts of a single entity (`add`, `remove` or `set`). Idempotent via `event_id`; the entity stock and the transaction audit record update atomically inside `Sequel.transaction { ... }`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-credit-001",
  "operation": "add",
  "items": [
    { "item_id": "metal-01", "count": 3 }
  ]
}
```

Success Response (200 OK):

```json
[
  { "item_id": "metal-01", "count": 6 },
  { "item_id": "wood-01", "count": 2 }
]
```

Error Response (409 Conflict):

```json
{ "error": "Insufficient stock for item metal-01." }
```

#### Gather

##### Initiate a Gathering Action

`POST /api/resources/gather`
Description: When a gathering action is initiated, the service validates the resource point, deducts the gathered amount from the map and credits the gathering entity atomically. Returns the **appropriate amount actually gathered** — clamped to the amount available at the point and the entity's capacity. Idempotent via `event_id`: repeat calls with the same `event_id` return the original result without re-crediting.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-gather-001",
  "point_id": "point-uuid-001",
  "resource": "metal-01",
  "entity_type": "player",
  "entity_id": "player-uuid-123",
  "requested_amount": 10
}
```

Success Response (200 OK):

```json
{
  "gather_id": "gather-uuid-001",
  "event_id": "evt-uuid-gather-001",
  "point_id": "point-uuid-001",
  "resource": "metal-01",
  "amount_gathered": 9,
  "requested_amount": 10,
  "remaining_at_point": 0,
  "credited_to": { "entity_type": "player", "entity_id": "player-uuid-123" },
  "status": "completed"
}
```

Error Response (404 Not Found):

```json
{ "error": "Resource point not found or exhausted." }
```

#### Transactions

##### Get Transaction Details

`GET /api/resources/transactions/{transaction_id}`
Description: Returns the details of a prior gather / transfer / allocation so callers can confirm a movement completed successfully before trusting the result (transfer verification).
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{
  "transaction_id": "transaction-uuid-001",
  "event_id": "evt-uuid-gather-001",
  "type": "gather",
  "source": { "type": "point", "point_id": "point-uuid-001", "room_id": "lab-204" },
  "target": { "entity_type": "player", "entity_id": "player-uuid-123" },
  "items_transferred": [
    { "item_id": "metal-01", "count": 9 }
  ],
  "status": "completed",
  "created_at": "2026-09-05T10:05:00Z"
}
```

Error Response (404 Not Found):

```json
{ "error": "Transaction not found." }
```

---

## 5. Exam Service

Responsible for the **actual academic progression of players**: the exam catalog, the courses
that group exams together, the static question bank, live exam attempts and each player's
academic record (grades, achievements, diploma milestones).

When a player encounters a Professor Zombie, the Game Service opens an exam attempt against
this service. Questions are authored statically through the catalog endpoints below — no
dynamic generation. Passing specific exams can trigger events such as unlocking new university
areas or awarding player rewards; completing all Math exams, for example, could unlock a
"Survived the Pumpkin" achievement and notify the World Service to unlock a new wing.

### Responsibilities

- Own the exam and course catalog for the current semester.
- Own the static question bank per exam (read-only via the API — authored at exam-creation time).
- Open, track and grade exam attempts, including idempotent, replay-safe grading.
- Own each player's academic record: per-course grades, unlocked achievements, diploma progress.
- Notify the World Service (`ExamPassed`) and Player Service when a milestone is reached.

### Endpoints

#### Create an Exam

`POST /api/exams`
Description: Creates a new exam for a course. Exists so moderators can grow the exam catalog
without a redeploy, since questions are authored statically rather than generated.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{
  "course_id": "math-101",
  "title": "Calculus Final",
  "difficulty": "hard",
  "questions": [
    { "text": "2 + 2 = ?", "options": ["3", "4", "5"], "correct_answer": "4" }
  ]
}
```

Success Response (201 Created):

```json
{ "exam_id": "exam-uuid-556", "course_id": "math-101", "title": "Calculus Final", "difficulty": "hard" }
```

#### List Exams

`GET /api/exams`
Description: Lists exams for the current semester, optionally filtered by `course_id`. Exists
so the Game Service and players can browse what's available before/without an encounter.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "exam_id": "exam-uuid-555", "course_id": "math-101", "title": "Calculus Midterm", "difficulty": "medium" }]
```

#### Get Exam Details

`GET /api/exams/{exam_id}`
Description: Returns a single exam's metadata (never the question bank — see
"List Exam Questions" below for that, which is answer-key-restricted).
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "exam_id": "exam-uuid-555", "course_id": "math-101", "title": "Calculus Midterm", "difficulty": "medium" }
```

Error Response (404 Not Found):

```json
{ "error": "Exam not found." }
```

#### Update an Exam

`PATCH /api/exams/{exam_id}`
Description: Edits an exam's title/difficulty/course without recreating it, so existing
`exam-attempts` keep a valid `exam_id` to reference.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "difficulty": "medium" }
```

Success Response (200 OK):

```json
{ "exam_id": "exam-uuid-555", "course_id": "math-101", "title": "Calculus Midterm", "difficulty": "medium" }
```

#### Create a Course

`POST /api/courses`
Description: Registers a new course and the exams required to complete it. Exists because
"passed all Math exams" achievement rules need to know what "all" means for that course.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "course_id": "math-101", "name": "Calculus I", "required_exam_ids": ["exam-uuid-555", "exam-uuid-556"] }
```

Success Response (201 Created):

```json
{ "course_id": "math-101", "name": "Calculus I", "required_exam_ids": ["exam-uuid-555", "exam-uuid-556"] }
```

#### List Courses

`GET /api/courses`
Description: Lists all courses. Exists so exam-selection UIs and other services can browse the
curriculum without knowing course ids in advance.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "course_id": "math-101", "name": "Calculus I", "required_exam_count": 2 }]
```

#### Get Course Details

`GET /api/courses/{course_id}`
Description: Returns a course's full required-exam list. Exists so the Crafting Service can
check exactly which exams gate a wing/recipe unlock, not just whether the course exists.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "course_id": "math-101", "name": "Calculus I", "required_exam_ids": ["exam-uuid-555", "exam-uuid-556"] }
```

#### Update a Course

`PATCH /api/courses/{course_id}`
Description: Adds/removes required exams as the semester's curriculum changes.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "required_exam_ids": ["exam-uuid-555", "exam-uuid-556", "exam-uuid-560"] }
```

Success Response (200 OK):

```json
{ "course_id": "math-101", "name": "Calculus I", "required_exam_ids": ["exam-uuid-555", "exam-uuid-556", "exam-uuid-560"] }
```

#### List Exam Questions

`GET /api/exams/{exam_id}/questions`
Description: Returns an exam's full question bank **including the correct answer key**. Exists
for moderator/QA tooling to audit grading correctness — players never see this; they only ever
see the answer-free question list returned inline by "Start an Exam Attempt" below.
Headers: `Authorization: Bearer <service_jwt>` (internal/moderator tooling only)
Success Response (200 OK):

```json
[{ "question_id": "q-1", "text": "2 + 2 = ?", "options": ["3", "4", "5"], "correct_answer": "4" }]
```

#### Start an Exam Attempt

`POST /api/exam-attempts`
Description: Called by the Game Service when a player encounters a Professor Zombie. Exists to
turn a static exam definition into a live, timed attempt tied to one player, with the
question set stripped of correct answers.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "player_id": "player-uuid-123", "course_id": "math-101", "encounter_id": "encounter-uuid-001" }
```

Success Response (201 Created):

```json
{
  "attempt_id": "attempt-uuid-777",
  "exam_id": "exam-uuid-555",
  "questions": [{ "question_id": "q-1", "text": "2 + 2 = ?", "options": ["3", "4", "5"] }],
  "expires_at": "2026-09-08T10:10:00Z"
}
```

Error Response (409 Conflict):

```json
{ "error": "Player already has an active exam attempt." }
```

#### Submit an Answer

`POST /api/exam-attempts/{attempt_id}/answers`
Description: Records (or overwrites) the player's answer to one question as they progress
through the attempt, instead of requiring the whole exam to be submitted at once. Exists to
support autosave-as-you-go exam UIs; grading itself still happens via the final `PATCH` below.
Upserts by `question_id` — resubmitting a question overwrites the previous selection.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "question_id": "q-1", "selected": "4" }
```

Success Response (200 OK):

```json
{ "question_id": "q-1", "selected": "4" }
```

Error Response (409 Conflict):

```json
{ "error": "Cannot submit an answer after the attempt has already been graded." }
```

#### Finalize and Grade an Exam Attempt

`PATCH /api/exam-attempts/{attempt_id}`
Description: Finalizes the attempt and grades it using whichever answers were recorded via
"Submit an Answer" above. An `answers` array is optional here — pass one to submit/override
any remaining answers in the same call for clients that batch instead of autosaving.
**Idempotent** — resubmitting an already-graded `attempt_id` returns the stored result rather
than re-grading.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "answers": [{ "question_id": "q-1", "selected": "4" }] }
```

Success Response (200 OK):

```json
{ "attempt_id": "attempt-uuid-777", "score": 90, "passed": true, "achievements_unlocked": ["survived_the_pumpkin"] }
```

Error Response (410 Gone):

```json
{ "error": "Attempt expired before it was graded." }
```

#### Get Exam Attempt Answers

`GET /api/exam-attempts/{attempt_id}/answers`
Description: Returns the answers recorded for an attempt so far. Mid-attempt, this shows the
player's currently saved (ungraded) selections, e.g. to resume after a reconnect; after
grading, each answer is additionally annotated with whether it was correct, so a player can
review their mistakes or a moderator can audit a disputed grade — without re-exposing the full
answer key the way "List Exam Questions" does.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "question_id": "q-1", "selected": "4", "correct": true }]
```

Error Response (404 Not Found):

```json
{ "error": "No answers submitted yet for this attempt." }
```

#### Get Exam Attempt Status

`GET /api/exam-attempts/{attempt_id}`
Description: Returns an attempt's current state. Exists so a player's client can resume/poll
("how much time is left, has this already been graded?") after a reconnect.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "attempt_id": "attempt-uuid-777", "exam_id": "exam-uuid-555", "status": "in_progress", "expires_at": "2026-09-08T10:10:00Z" }
```

#### Submit an Answer

`POST /api/exam-attempts/{attempt_id}/answers`
Description: Records (or overwrites) the player's answer to one question as they progress
through the attempt, instead of requiring the whole exam to be submitted at once. Exists to
support autosave-as-you-go exam UIs; grading itself still happens via the final `PATCH` below.
Upserts by `question_id` — resubmitting a question overwrites the previous selection.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "question_id": "q-1", "selected": "4" }
```

Success Response (200 OK):

```json
{ "question_id": "q-1", "selected": "4" }
```

Error Response (409 Conflict):

```json
{ "error": "Cannot submit an answer after the attempt has already been graded." }
```

#### Finalize and Grade an Exam Attempt

`PATCH /api/exam-attempts/{attempt_id}`
Description: Finalizes the attempt and grades it using whichever answers were recorded via
"Submit an Answer" above. An `answers` array is optional here — pass one to submit/override
any remaining answers in the same call for clients that batch instead of autosaving.
**Idempotent** — resubmitting an already-graded `attempt_id` returns the stored result rather
than re-grading.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "answers": [{ "question_id": "q-1", "selected": "4" }] }
```

Success Response (200 OK):

```json
{ "attempt_id": "attempt-uuid-777", "score": 90, "passed": true, "achievements_unlocked": ["survived_the_pumpkin"] }
```

Error Response (410 Gone):

```json
{ "error": "Attempt expired before it was graded." }
```

#### Get Exam Attempt Answers

`GET /api/exam-attempts/{attempt_id}/answers`
Description: Returns the answers recorded for an attempt so far. Mid-attempt, this shows the
player's currently saved (ungraded) selections, e.g. to resume after a reconnect; after
grading, each answer is additionally annotated with whether it was correct, so a player can
review their mistakes or a moderator can audit a disputed grade — without re-exposing the full
answer key the way "List Exam Questions" does.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "question_id": "q-1", "selected": "4", "correct": true }]
```

Error Response (404 Not Found):

```json
{ "error": "No answers submitted yet for this attempt." }
```

#### Cancel an Exam Attempt

`DELETE /api/exam-attempts/{attempt_id}`
Description: Called by the Game Service if a player flees the encounter before finishing.
Exists to free the player up to start a new attempt instead of waiting out the `409 Conflict`
from "Start an Exam Attempt" until natural expiry.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "attempt_id": "attempt-uuid-777", "status": "cancelled" }
```

Error Response (409 Conflict):

```json
{ "error": "Cannot cancel an attempt that has already been graded." }
```

#### Get Player Exam History

`GET /api/players/{player_id}/exams`
Description: Lightweight per-course grade list. Exists as the narrow read the Crafting Service
already depends on to gate exam-locked recipes, without pulling the full academic record below.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "exam_id": "exam-uuid-555", "course_id": "math-101", "status": "passed", "grade": 90 }]
```

#### Get Player Achievements

`GET /api/players/{player_id}/achievements`
Description: Lightweight unlocked-achievements list, for the same "narrow read" reason as above.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "achievement_id": "survived_the_pumpkin", "unlocked_at": "2026-09-08T10:09:00Z" }]
```

#### Create a Player Academic Record

`POST /api/players/{player_id}/academic-record`
Description: Bootstraps a player's academic record (grades + achievements + diploma progress
counters). Exists so Player Service (or an admin tool) can pre-provision it at season start;
in normal play it's auto-created the first time an attempt is graded.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{}
```

Success Response (201 Created):

```json
{ "player_id": "player-uuid-123", "grades": [], "achievements": [], "diploma_progress": { "courses_completed": 0, "courses_required": 5 } }
```

#### Get Player Academic Record

`GET /api/players/{player_id}/academic-record`
Description: Returns grades, achievements and diploma progress together. Exists for a
player's diploma/profile screen, which needs all three at once instead of three round-trips.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{
  "player_id": "player-uuid-123",
  "grades": [{ "course_id": "math-101", "grade": 90 }],
  "achievements": [{ "achievement_id": "survived_the_pumpkin", "unlocked_at": "2026-09-08T10:09:00Z" }],
  "diploma_progress": { "courses_completed": 1, "courses_required": 5 }
}
```
---

## 6. World Service

Creates and owns the **persistent physical state of the university**: the overall campus map,
its zones, rooms and their coordinates, resource node placement, barricade levels and zombie
spawn point configuration.

Different room types provide different resources — Laboratory → metal scraps, Library → paper,
Canteen → food, Classrooms → textbooks. The map expands when the Exam Service reports an
`ExamPassed` event, procedurally unlocking a new section.

### Responsibilities

- Own the campus `map` and its `zones`, including locked/unlocked state.
- Own `rooms`, their `coordinates` on the map, type and current barricade level.
- Own `resource-nodes` placement per room (not their gathered quantities — Resource Service owns that).
- Own `zombie-spawns` configuration per room.
- Procedurally generate/unlock a new section when notified of an `ExamPassed` event.
- Reflect barricade-level changes reported by the Base Service.

### Endpoints

#### Create the Campus Map

`POST /api/world/map`
Description: Bootstraps the campus map for a new game world, seeding its first zone. Exists so
a fresh lobby/season starts from a known, minimal campus rather than an empty database.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "name": "FAF Campus", "initial_zone": { "zone_id": "zone-cab", "name": "FAF Cab" } }
```

Success Response (201 Created):

```json
{ "map_id": "map-uuid-001", "name": "FAF Campus", "version": 1, "zones": ["zone-cab"] }
```

#### Get the Campus Map

`GET /api/world/map`
Description: Returns the full current map graph in one call. Exists for map-rendering clients
and debugging tools that would otherwise need to stitch zones/rooms together themselves.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "map_id": "map-uuid-001", "name": "FAF Campus", "version": 3, "zones": ["zone-cab", "zone-math-wing"] }
```

#### Update the Campus Map

`PATCH /api/world/map`
Description: Edits global map metadata (name/version label) without touching individual
zones/rooms.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "name": "FAF Campus — Autumn 2026" }
```

Success Response (200 OK):

```json
{ "map_id": "map-uuid-001", "name": "FAF Campus — Autumn 2026", "version": 4, "zones": ["zone-cab", "zone-math-wing"] }
```

#### Set Room Coordinates

`POST /api/world/rooms/{room_id}/coordinates`
Description: Places a room on the map grid. Exists so a room has a renderable position the
moment it's created, separately from its game-state fields (type, barricade level).
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "x": 4, "y": 2 }
```

Success Response (201 Created):

```json
{ "room_id": "lab-a1", "x": 4, "y": 2 }
```

#### Get Room Coordinates

`GET /api/world/rooms/{room_id}/coordinates`
Description: Returns a room's grid position. Exists for the Game Service's map client to
render rooms in the right place.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "room_id": "lab-a1", "x": 4, "y": 2 }
```

#### Update Room Coordinates

`PATCH /api/world/rooms/{room_id}/coordinates`
Description: Repositions a room after a procedural layout adjustment.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "x": 5, "y": 2 }
```

Success Response (200 OK):

```json
{ "room_id": "lab-a1", "x": 5, "y": 2 }
```

#### Remove Room Coordinates *(proposed — confirm before implementing)*

`DELETE /api/world/rooms/{room_id}/coordinates`
Description: Unplaces a room from the visible map grid without deleting the room record
itself (e.g. temporarily hiding a room during an event). Marked uncertain because it's not
clear yet whether a room should ever exist without a position — confirm during design review.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Success Response (200 OK):

```json
{ "room_id": "lab-a1", "removed": true }
```

#### Create a Zombie Spawn Point

`POST /api/world/zombie-spawns`
Description: Registers a new spawn point in a room, e.g. when a zone is procedurally unlocked.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "room_id": "exam-hall-3", "zombie_type": "professor_zombie" }
```

Success Response (201 Created):

```json
{ "spawn_id": "spawn-1", "room_id": "exam-hall-3", "zombie_type": "professor_zombie" }
```

#### List Zombie Spawn Points

`GET /api/world/zombie-spawns`
Description: Used by the Game Service to determine which entities can appear during a cycle,
optionally filtered by `?zone_id=`.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[{ "spawn_id": "spawn-1", "room_id": "exam-hall-3", "zombie_type": "professor_zombie" }]
```

#### Update a Zombie Spawn Point

`PATCH /api/world/zombie-spawns/{spawn_id}`
Description: Rebalances which zombie type spawns at a point without deleting and recreating it.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "zombie_type": "tourist_zombie" }
```

Success Response (200 OK):

```json
{ "spawn_id": "spawn-1", "room_id": "exam-hall-3", "zombie_type": "tourist_zombie" }
```

#### Create a Resource Node

`POST /api/world/rooms/{room_id}/resource-nodes`
Description: Places a new resource node in a room, e.g. seeding a Laboratory's metal-scrap
node when the room is created. World Service owns *that a node exists here*; Resource Service
owns the economy-wide quantities it produces.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "resource": "metal_scraps", "initial_yield": 50 }
```

Success Response (201 Created):

```json
{ "node_id": "node-2", "room_id": "lab-a1", "resource": "metal_scraps", "remaining": 50 }
```

#### List Resource Nodes in a Room

`GET /api/world/rooms/{room_id}/resource-nodes`
Description: Used by Resource Service to see what nodes exist in a room before validating a
gathering action against them.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
[{ "node_id": "node-1", "room_id": "lab-a1", "resource": "metal_scraps", "remaining": 40 }]
```

#### Update a Resource Node

`PATCH /api/world/rooms/{room_id}/resource-nodes/{node_id}`
Description: Called by Resource Service after it applies a gathering action, to reflect the
node's new remaining yield (or by a moderator to restock it).
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "remaining": 35 }
```

Success Response (200 OK):

```json
{ "node_id": "node-1", "room_id": "lab-a1", "resource": "metal_scraps", "remaining": 35 }
```

#### Remove a Resource Node *(proposed, analyse further before implementing)*

`DELETE /api/world/rooms/{room_id}/resource-nodes/{node_id}`
Description: Removes a node entirely if a room's layout changes (e.g. Laboratory converted to
Classroom). Marked uncertain — confirm with the team whether nodes should ever be deleted
versus just left at `remaining: 0`.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Success Response (200 OK):

```json
{ "node_id": "node-1", "removed": true }
```

#### Create a Room

`POST /api/world/rooms`
Description: Adds a new room to a zone. Used internally during `ExamPassed` procedural
generation and available for manual admin use.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "zone_id": "zone-math-wing", "type": "classroom" }
```

Success Response (201 Created):

```json
{ "room_id": "classroom-b2", "zone_id": "zone-math-wing", "type": "classroom", "resource": "textbooks", "barricade_level": 0 }
```

#### List Rooms

`GET /api/world/rooms`
Description: Used by the Game Service to fetch available rooms and their state, optionally
filtered by `?zone_id=`.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "room_id": "lab-a1", "zone_id": "zone-cab", "type": "laboratory", "resource": "metal_scraps", "barricade_level": 1 }]
```

#### Get Room Details

`GET /api/world/rooms/{room_id}`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{
  "room_id": "lab-a1",
  "zone_id": "zone-cab",
  "type": "laboratory",
  "resource_nodes": [{ "node_id": "node-1", "resource": "metal_scraps", "remaining": 40 }],
  "barricade_level": 1
}
```

#### Update a Room

`PATCH /api/world/rooms/{room_id}`
Description: Edits a room's type/resource. For barricade-level changes specifically, use
"Update Room Barricade Level" below instead — it's the idempotent, service-to-service path.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "type": "library", "resource": "paper" }
```

Success Response (200 OK):

```json
{ "room_id": "lab-a1", "zone_id": "zone-cab", "type": "library", "resource": "paper", "barricade_level": 1 }
```

#### Update Room Barricade Level

`POST /api/world/rooms/{room_id}/barricades`
Description: Called by the Base Service after players spend resources reinforcing a room.
**Idempotent** via `event_id` — kept as a dedicated action endpoint (not folded into the
generic `PATCH` above) because it's driven by an external event, not an admin edit.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "event_id": "evt-uuid-321", "barricade_level": 2 }
```

Success Response (200 OK):

```json
{ "room_id": "lab-a1", "barricade_level": 2 }
```

#### Create a Zone

`POST /api/world/zones`
Description: Registers a new zone/wing. Used internally by "Unlock New Section" below and
available for admins pre-seeding the initial campus.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "name": "Math Wing", "unlocked": false }
```

Success Response (201 Created):

```json
{ "zone_id": "zone-math-wing", "name": "Math Wing", "unlocked": false }
```

#### List Zones

`GET /api/world/zones`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "zone_id": "zone-cab", "name": "FAF Cab", "unlocked": true }, { "zone_id": "zone-math-wing", "name": "Math Wing", "unlocked": false }]
```

#### Get Zone Details

`GET /api/world/zones/{zone_id}`
Description: Exists so the Crafting Service can check one specific zone's unlock state by id,
instead of filtering the full zone list, when gating a wing-locked recipe.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "zone_id": "zone-math-wing", "name": "Math Wing", "unlocked": false }
```

#### Update a Zone

`PATCH /api/world/zones/{zone_id}`
Description: Manual edits (e.g. renaming a wing). The actual lock→unlock *transition* keeps
its own dedicated action endpoint below since it's event-sourced from the Exam Service.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "name": "Renovated Math Wing" }
```

Success Response (200 OK):

```json
{ "zone_id": "zone-math-wing", "name": "Renovated Math Wing", "unlocked": false }
```

#### Unlock New Section (Exam Passed)

`POST /api/world/unlocks`
Description: Called by the Exam Service when a player passes a milestone exam (`ExamPassed`).
Procedurally generates/unlocks a new zone (and its rooms, coordinates and resource nodes).
**Idempotent** via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "event_id": "evt-uuid-555", "player_id": "player-uuid-123", "course_id": "math-101", "achievement_id": "survived_the_pumpkin" }
```

Success Response (200 OK):

```json
{ "zone_id": "zone-math-wing", "unlocked": true, "rooms_added": ["classroom-b2", "lib-b1"] }
```

---
## 7. Base Service

Responsible for the **player's survival base**, initially the FAF Cab room. Owns what the players have **built or changed** inside the campus geography: annexed rooms, barricades, facilities, storage capacity, decorations and Kiki. World Service owns the geography itself; Resource Service owns the stock that gets spent. Every mutating call is idempotent via `event_id` and runs inside a single `Sequel.transaction { ... }` together with the Resource Service consume call.

### Responsibilities

- CRUD the base of a lobby (one base per session, seeded with the FAF Cab room).
- Annex rooms into the base and track their reinforcement state.
- Build, repair, reinforce and destroy barricades; report the new level to World Service.
- Build and upgrade facilities (workbench, coffee machine, infirmary, watchtower, ...).
- Unlock storage capacity and track decorations of the homeroom.
- Own the upgrade catalog with resource costs and unlock requirements.
- Handle Kiki interactions: consume food via Resource Service, grant a random booster via Player Service.
- Spend resources only through Resource Service (`PATCH /api/resources/entities/base/{base_id}` with `operation: remove`).

### Dependencies

| Calls | Endpoint | Why |
| --- | --- | --- |
| Resource Service | `PATCH /api/resources/entities/base/{base_id}` (`remove`) | spend wood / metal / food for any build, upgrade or feeding |
| Resource Service | `GET /api/resources/entities/base/{base_id}` | pre-check stock before starting a build |
| World Service | `POST /api/world/rooms/{room_id}/barricades` | reflect the new barricade level on the map |
| World Service | `GET /api/world/rooms/{room_id}` | verify a room exists and is cleared before annexing it |
| Player Service | `POST /api/players/{player_id}/inventory` | put Kiki's booster into the player's inventory |
| Player Service | `GET /api/players/{player_id}/xp` | level-gated upgrades |

Called by: Game Service (result of `barricade` / `repair` / `upgrade` timed actions, zombie damage on barricades), clients (base screen, Kiki).

### Endpoints

#### Base CRUD

##### Create a Base

`POST /api/bases`
Description: Creates the base for a session. Called by Game Service when a lobby starts. The homeroom (FAF Cab) is annexed automatically. Idempotent via `event_id` — a second call for the same lobby returns the existing base.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-base-001",
  "lobby_id": "lobby-uuid-789",
  "map_id": "map-uuid-001",
  "home_room_id": "faf-cab"
}
```

Success Response (201 Created):

```json
{
  "base_id": "base-uuid-001",
  "lobby_id": "lobby-uuid-789",
  "name": "FAF Cab",
  "level": 1,
  "rooms": [{ "room_id": "faf-cab", "reinforced": false, "barricade_level": 0 }],
  "facilities": [],
  "storage": { "capacity": 50, "used": 0 }
}
```

Error Response (409 Conflict):

```json
{ "error": "Lobby already has a base." }
```

##### Get a Base

`GET /api/bases/{base_id}`
Description: Full snapshot of the base — rooms, barricades, facilities, storage, decorations. Used by the base screen and by Game Service on reconnect.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{
  "base_id": "base-uuid-001",
  "lobby_id": "lobby-uuid-789",
  "name": "FAF Cab",
  "level": 2,
  "rooms": [
    { "room_id": "faf-cab", "reinforced": true, "barricade_level": 2 },
    { "room_id": "lab-a1", "reinforced": false, "barricade_level": 1 }
  ],
  "facilities": [{ "facility_id": "fac-uuid-1", "type": "workbench", "level": 1 }],
  "storage": { "capacity": 80, "used": 31 },
  "decorations": [{ "decoration_id": "dec-uuid-1", "item_id": "poster-01", "slot": "wall_left" }]
}
```

Error Response (404 Not Found):

```json
{ "error": "Base not found." }
```

##### Get Base by Lobby

`GET /api/bases?lobby_id={lobby_id}`
Description: Resolves the base of a session. Game Service uses it because it only knows the `lobby_id`.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK): same shape as "Get a Base".

##### Update a Base

`PATCH /api/bases/{base_id}`
Description: Renames the base or bumps its level after an upgrade. Structural changes (rooms, barricades, facilities) use the dedicated endpoints below.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "name": "Fortress Cab" }
```

Success Response (200 OK):

```json
{ "base_id": "base-uuid-001", "name": "Fortress Cab", "level": 2 }
```

##### Delete a Base

`DELETE /api/bases/{base_id}`
Description: Removes the base when the session ends. Called by Game Service.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "base_id": "base-uuid-001", "deleted": true }
```

#### Rooms

##### List Base Rooms

`GET /api/bases/{base_id}/rooms`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "room_id": "faf-cab", "reinforced": true, "barricade_level": 2, "annexed_at": "2026-09-10T14:00:00Z" },
  { "room_id": "lab-a1", "reinforced": false, "barricade_level": 1, "annexed_at": "2026-09-10T14:20:00Z" }
]
```

##### Annex a Room

`POST /api/bases/{base_id}/rooms`
Description: Expands the base into a cleared room. Verifies the room via World Service, charges the expansion cost via Resource Service, then adds the room — all atomically. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-annex-001",
  "room_id": "lab-a1",
  "player_id": "player-uuid-123"
}
```

Success Response (201 Created):

```json
{
  "room_id": "lab-a1",
  "reinforced": false,
  "barricade_level": 0,
  "cost_paid": [{ "item_id": "wood-01", "count": 10 }]
}
```

Error Response (409 Conflict):

```json
{ "error": "Room is not cleared or is already part of the base." }
```

Error Response (402 Payment Required):

```json
{ "error": "Insufficient resources.", "missing": [{ "item_id": "wood-01", "count": 4 }] }
```

##### Remove a Room from the Base

`DELETE /api/bases/{base_id}/rooms/{room_id}`
Description: Room lost to zombies or abandoned. The homeroom cannot be removed.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "room_id": "lab-a1", "removed": true }
```

#### Barricades

##### Get Barricade

`GET /api/bases/{base_id}/rooms/{room_id}/barricade`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "room_id": "lab-a1", "barricade_level": 1, "hp": 60, "max_hp": 100 }
```

##### Build / Reinforce a Barricade

`POST /api/bases/{base_id}/rooms/{room_id}/barricade`
Description: Builds a new barricade or raises its level. Result of the Game Service `barricade` timed action. Consumes wood + metal via Resource Service (or a `BARRICADE_KIT` item via Player Service when `kit_item_id` is given), then reports the new level to World Service. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-barricade-001",
  "player_id": "player-uuid-123",
  "kit_item_id": null
}
```

Success Response (200 OK):

```json
{
  "room_id": "lab-a1",
  "barricade_level": 2,
  "hp": 150,
  "max_hp": 150,
  "cost_paid": [{ "item_id": "wood-01", "count": 5 }, { "item_id": "metal-01", "count": 2 }]
}
```

Error Response (402 Payment Required):

```json
{ "error": "Insufficient resources.", "missing": [{ "item_id": "metal-01", "count": 2 }] }
```

##### Repair / Damage a Barricade

`PATCH /api/bases/{base_id}/rooms/{room_id}/barricade`
Description: `repair` restores HP and costs wood (Game Service `repair` action); `damage` lowers HP after a zombie attack (Game Service, no cost). Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-attack-042",
  "operation": "damage",
  "amount": 30
}
```

Success Response (200 OK):

```json
{ "room_id": "lab-a1", "barricade_level": 2, "hp": 120, "max_hp": 150, "destroyed": false }
```

##### Destroy a Barricade

`DELETE /api/bases/{base_id}/rooms/{room_id}/barricade`
Description: Barricade broken through. Level resets to 0 and World Service is notified.
Headers: `Authorization: Bearer <service_jwt>`
Success Response (200 OK):

```json
{ "room_id": "lab-a1", "barricade_level": 0, "destroyed": true }
```

#### Facilities

##### List Facilities

`GET /api/bases/{base_id}/facilities`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "facility_id": "fac-uuid-1", "type": "workbench", "level": 1, "room_id": "faf-cab" },
  { "facility_id": "fac-uuid-2", "type": "coffee_machine", "level": 2, "room_id": "faf-cab" }
]
```

##### Build a Facility

`POST /api/bases/{base_id}/facilities`
Description: Builds a facility from the upgrade catalog. Checks requirements (base level, player level, unlocked exam), consumes the cost via Resource Service. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-facility-001",
  "player_id": "player-uuid-123",
  "upgrade_id": "workbench",
  "room_id": "faf-cab"
}
```

Success Response (201 Created):

```json
{
  "facility_id": "fac-uuid-1",
  "type": "workbench",
  "level": 1,
  "room_id": "faf-cab",
  "cost_paid": [{ "item_id": "wood-01", "count": 8 }, { "item_id": "metal-01", "count": 4 }]
}
```

Error Response (409 Conflict):

```json
{ "error": "Requirement not met: base level 2 required." }
```

##### Get a Facility

`GET /api/bases/{base_id}/facilities/{facility_id}`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "facility_id": "fac-uuid-1", "type": "workbench", "level": 1, "room_id": "faf-cab", "next_upgrade_cost": [{ "item_id": "metal-01", "count": 6 }] }
```

##### Upgrade a Facility

`PATCH /api/bases/{base_id}/facilities/{facility_id}`
Description: Raises the facility one level. Consumes the next-level cost. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "event_id": "evt-uuid-facility-upg-001", "player_id": "player-uuid-123" }
```

Success Response (200 OK):

```json
{ "facility_id": "fac-uuid-1", "type": "workbench", "level": 2, "cost_paid": [{ "item_id": "metal-01", "count": 6 }] }
```

##### Demolish a Facility

`DELETE /api/bases/{base_id}/facilities/{facility_id}`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "facility_id": "fac-uuid-1", "deleted": true }
```

#### Storage

##### Get Storage

`GET /api/bases/{base_id}/storage`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "capacity": 80, "used": 31, "next_upgrade_cost": [{ "item_id": "wood-01", "count": 12 }] }
```

##### Unlock Storage Capacity

`PATCH /api/bases/{base_id}/storage`
Description: Raises capacity by one tier. Consumes the cost. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "event_id": "evt-uuid-storage-001", "player_id": "player-uuid-123" }
```

Success Response (200 OK):

```json
{ "capacity": 120, "used": 31 }
```

#### Decorations

##### List Decorations

`GET /api/bases/{base_id}/decorations`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[{ "decoration_id": "dec-uuid-1", "item_id": "poster-01", "slot": "wall_left", "placed_by": "player-uuid-123" }]
```

##### Place a Decoration

`POST /api/bases/{base_id}/decorations`
Description: Places a cosmetic item from the player's inventory into a homeroom slot. The item is consumed via Player Service (`delta: -1`).
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "operation_id": "dec-op-uuid-1", "player_id": "player-uuid-123", "item_id": "poster-01", "slot": "wall_left" }
```

Success Response (201 Created):

```json
{ "decoration_id": "dec-uuid-1", "item_id": "poster-01", "slot": "wall_left" }
```

Error Response (409 Conflict):

```json
{ "error": "Slot already occupied." }
```

##### Remove a Decoration

`DELETE /api/bases/{base_id}/decorations/{decoration_id}`
Description: Removes the decoration and returns the item to the player's inventory.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "decoration_id": "dec-uuid-1", "removed": true }
```

#### Kiki

##### Feed Kiki

`POST /api/bases/{base_id}/kiki/feed`
Description: The player feeds Kiki food from the base stock. Food is consumed via Resource Service, then a random reward is rolled (booster item, XP, nothing). Items are granted through Player Service, XP through `PATCH /api/players/{player_id}/xp`. Idempotent via `event_id` — the same roll is returned on retry.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{ "event_id": "evt-uuid-kiki-001", "player_id": "player-uuid-123", "food": [{ "item_id": "food-01", "count": 2 }] }
```

Success Response (200 OK):

```json
{
  "reward": { "type": "item", "code": "ENERGY_BOOSTER", "quantity": 1 },
  "kiki_mood": "happy",
  "cooldown_until": "2026-09-10T15:00:00Z"
}
```

Error Response (429 Too Many Requests):

```json
{ "error": "Kiki is full. Try again later." }
```

##### Get Kiki Status

`GET /api/bases/{base_id}/kiki`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "kiki_mood": "hungry", "times_fed_today": 1, "cooldown_until": null }
```

#### Upgrade Catalog

##### List Upgrades

`GET /api/bases/upgrades`
Description: All facilities, storage tiers and expansion costs, with their requirements. `?base_id=` annotates each entry with `available: true|false` for that base.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  {
    "upgrade_id": "workbench",
    "category": "facility",
    "name": "Workbench",
    "cost": [{ "item_id": "wood-01", "count": 8 }, { "item_id": "metal-01", "count": 4 }],
    "requires": { "base_level": 1 },
    "effect": "unlocks crafting at the base"
  },
  {
    "upgrade_id": "storage_t2",
    "category": "storage",
    "name": "Storage tier 2",
    "cost": [{ "item_id": "wood-01", "count": 12 }],
    "requires": { "base_level": 2 },
    "effect": "+40 capacity"
  }
]
```

##### Create an Upgrade

`POST /api/bases/upgrades`
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "upgrade_id": "watchtower", "category": "facility", "name": "Watchtower", "cost": [{ "item_id": "wood-01", "count": 20 }], "requires": { "base_level": 3 }, "effect": "reveals zombies one room away" }
```

Success Response (201 Created): the created upgrade.

##### Update / Delete an Upgrade

`PATCH /api/bases/upgrades/{upgrade_id}` · `DELETE /api/bases/upgrades/{upgrade_id}`
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Description: Rebalance costs / requirements, or retire an upgrade (refused while a base still has it built).

## 8. Crafting Service

Allows players to **combine resources into survival equipment**. Owns the recipe catalog, its unlock rules and every crafting job. Materials are validated and consumed through Resource Service, the crafted object is transferred to the player's inventory through Player Service; both happen inside one `Sequel.transaction { ... }` with a compensating refund if the credit fails. All mutating calls are idempotent via `event_id`.

Example recipes: Wood + Metal → Barricade Kit · Paper + Metal → Improvised Weapon · Food + Chemicals → Energy Booster · Metal + Electronics → Zombie Detector · Paper + Wood → Exam Cheat Sheet.

### Responsibilities

- CRUD recipes: inputs, output item, crafting time, unlock requirements.
- Resolve which recipes a player can currently craft (exam passed, level reached, wing unlocked, special resource discovered).
- Execute crafting jobs atomically: validate materials → consume via Resource Service → credit item via Player Service.
- Track job history so duplicated completion events cannot craft twice.
- Receive unlock notifications from Exam Service (`ExamPassed`) and World Service (wing unlocked).

### Dependencies

| Calls | Endpoint | Why |
| --- | --- | --- |
| Resource Service | `GET /api/resources/entities/player/{player_id}` | validate the player has the materials |
| Resource Service | `PATCH /api/resources/entities/player/{player_id}` (`remove`) | consume the materials |
| Player Service | `POST /api/players/{player_id}/inventory` | credit the crafted object |
| Player Service | `GET /api/players/{player_id}/xp` | level-gated recipes |
| Exam Service | `GET /api/players/{player_id}/exams` | exam-gated recipes |
| World Service | `GET /api/world/zones/{zone_id}` | wing-gated recipes |

Called by: clients (crafting screen), Game Service (craft as a timed action), Exam Service / World Service (unlock notifications).

### Endpoints

#### Recipe CRUD

##### Create a Recipe

`POST /api/crafting/recipes`
Description: Defines a recipe. `requires` is optional; an absent field means no gate.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{
  "recipe_id": "barricade_kit",
  "name": "Barricade Kit",
  "inputs": [{ "item_id": "wood-01", "count": 3 }, { "item_id": "metal-01", "count": 1 }],
  "output": { "code": "BARRICADE_KIT", "type": "equipment", "quantity": 1 },
  "craft_time_seconds": 60,
  "requires": { "exam_id": null, "player_level": 1, "zone_id": null, "facility": "workbench" }
}
```

Success Response (201 Created):

```json
{
  "recipe_id": "barricade_kit",
  "name": "Barricade Kit",
  "inputs": [{ "item_id": "wood-01", "count": 3 }, { "item_id": "metal-01", "count": 1 }],
  "output": { "code": "BARRICADE_KIT", "type": "equipment", "quantity": 1 },
  "craft_time_seconds": 60,
  "requires": { "player_level": 1, "facility": "workbench" }
}
```

Error Response (409 Conflict):

```json
{ "error": "Recipe id already exists." }
```

##### List Recipes

`GET /api/crafting/recipes`
Description: Full catalog. `?player_id=` annotates each recipe with `available` and `locked_by`.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "recipe_id": "barricade_kit", "name": "Barricade Kit", "available": true, "locked_by": [] },
  { "recipe_id": "exam_cheat_sheet", "name": "Exam Cheat Sheet", "available": false, "locked_by": ["exam:math-101"] }
]
```

##### Get a Recipe

`GET /api/crafting/recipes/{recipe_id}`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{
  "recipe_id": "zombie_detector",
  "name": "Zombie Detector",
  "inputs": [{ "item_id": "metal-01", "count": 4 }, { "item_id": "electronics-01", "count": 2 }],
  "output": { "code": "ZOMBIE_DETECTOR", "type": "equipment", "quantity": 1 },
  "craft_time_seconds": 180,
  "requires": { "zone_id": "zone-lab-wing", "player_level": 5 }
}
```

Error Response (404 Not Found):

```json
{ "error": "Recipe not found." }
```

##### Update a Recipe

`PATCH /api/crafting/recipes/{recipe_id}`
Description: Rebalances inputs, time or requirements without changing the id, so existing jobs keep a valid reference.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Payload:

```json
{ "inputs": [{ "item_id": "wood-01", "count": 2 }, { "item_id": "metal-01", "count": 1 }], "craft_time_seconds": 45 }
```

Success Response (200 OK): the updated recipe.

##### Delete a Recipe

`DELETE /api/crafting/recipes/{recipe_id}`
Description: Retires a recipe. Refused while jobs for it are in progress.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Success Response (200 OK):

```json
{ "recipe_id": "exam_cheat_sheet", "deleted": true }
```

Error Response (409 Conflict):

```json
{ "error": "Recipe has jobs in progress." }
```

#### Player Recipes & Unlocks

##### List Available Recipes for a Player

`GET /api/crafting/players/{player_id}/recipes`
Description: Only recipes the player can craft right now, with the materials still missing.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "recipe_id": "barricade_kit", "name": "Barricade Kit", "can_craft_now": true, "missing": [] },
  { "recipe_id": "improvised_weapon", "name": "Improvised Weapon", "can_craft_now": false, "missing": [{ "item_id": "paper-01", "count": 2 }] }
]
```

##### Get Player Unlocks

`GET /api/crafting/players/{player_id}/unlocks`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
[
  { "recipe_id": "exam_cheat_sheet", "unlocked_by": "exam:math-101", "unlocked_at": "2026-09-08T10:09:00Z" }
]
```

##### Unlock Recipes **[internal]**

`POST /api/crafting/players/{player_id}/unlocks`
Description: Called by Exam Service on `ExamPassed` and by World Service when a wing is unlocked. Resolves every recipe whose `requires` is satisfied by the event and marks it unlocked. Idempotent via `event_id`.
Headers: `Authorization: Bearer <service_jwt>`
Payload:

```json
{ "event_id": "evt-uuid-555", "source": "exam-service", "exam_id": "exam-uuid-555", "course_id": "math-101" }
```

Success Response (200 OK):

```json
{ "unlocked": ["exam_cheat_sheet"] }
```

##### Revoke an Unlock

`DELETE /api/crafting/players/{player_id}/unlocks/{recipe_id}`
Description: Moderator correction.
Headers: `Authorization: Bearer <jwt>` (`moderator` role required)
Success Response (200 OK):

```json
{ "recipe_id": "exam_cheat_sheet", "revoked": true }
```

#### Crafting Jobs

##### Craft an Item (Create Job)

`POST /api/crafting/jobs`
Description: Executes a recipe for a player. Steps, all inside one transaction: check unlock → check materials (Resource Service) → consume materials (`remove`) → credit the output (Player Service `POST /inventory`) → store the job. If the credit fails, materials are refunded (`add`) and the job is stored as `failed`. Idempotent via `event_id`: a retry returns the stored job without crafting again. When called by Game Service as a timed action, the job stays `in_progress` until `completes_at` and the credit happens on completion.
Headers: `Authorization: Bearer <jwt>`
Payload:

```json
{
  "event_id": "evt-uuid-craft-001",
  "player_id": "player-uuid-123",
  "recipe_id": "barricade_kit",
  "quantity": 1,
  "base_id": "base-uuid-001"
}
```

Success Response (201 Created):

```json
{
  "job_id": "job-uuid-001",
  "player_id": "player-uuid-123",
  "recipe_id": "barricade_kit",
  "quantity": 1,
  "status": "completed",
  "consumed": [{ "item_id": "wood-01", "count": 3 }, { "item_id": "metal-01", "count": 1 }],
  "produced": { "item_id": "item-uuid-12", "code": "BARRICADE_KIT", "quantity": 1 },
  "completes_at": "2026-09-10T14:01:00Z"
}
```

Error Response (403 Forbidden):

```json
{ "error": "Recipe locked.", "locked_by": ["exam:math-101"] }
```

Error Response (402 Payment Required):

```json
{ "error": "Insufficient materials.", "missing": [{ "item_id": "metal-01", "count": 1 }] }
```

Error Response (409 Conflict):

```json
{ "error": "Facility 'workbench' not built in base." }
```

##### Get a Job

`GET /api/crafting/jobs/{job_id}`
Description: Polling fallback and audit of a past craft.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK): same shape as "Craft an Item".

Error Response (404 Not Found):

```json
{ "error": "Job not found." }
```

##### List Jobs

`GET /api/crafting/jobs?player_id={player_id}&status=completed`
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "jobs": [{ "job_id": "job-uuid-001", "recipe_id": "barricade_kit", "status": "completed", "created_at": "2026-09-10T14:00:00Z" }] }
```

##### Cancel a Job

`DELETE /api/crafting/jobs/{job_id}`
Description: Cancels an `in_progress` timed craft and refunds the materials. Completed jobs cannot be cancelled.
Headers: `Authorization: Bearer <jwt>`
Success Response (200 OK):

```json
{ "job_id": "job-uuid-001", "status": "cancelled", "refunded": [{ "item_id": "wood-01", "count": 3 }, { "item_id": "metal-01", "count": 1 }] }
```

Error Response (409 Conflict):

```json
{ "error": "Job already completed." }
```

---

## Branch Structure

### Main Branches

- `main`  Production-ready code, always deployable
- `dev` Integration branch for features, staging environment

### Branch Protection Rules

- Approvals Required: 1 reviewer minimum ( not him self )  
- Dismiss Stale Reviews: Enabled (reviews are dismissed when new commits are pushed)
- Branch must be up to date: Required before merging

### Branch Naming Convention

We follow a standardized naming pattern for all branches:

`type/service-name/FeatureName`

The three segments are:

1. **type** the kind of change (see table below).
2. **service-name** the microservice the branch targets (e.g. `player-service`, `game-service`, `exam-service`, `world-service`, `zombie-service`, `resource-service`, `base-service`, `crafting-service`).
3. **FeatureName**  a short PascalCase or kebab-case description of the change. Use present tense for actions.

### Branch Types

| Prefix      | Purpose                   | Example                                            |
| ----------- | ------------------------- | -------------------------------------------------- |
| `feat/`     | New functionality         | `feat/offer-service/CreateOfferEndpoint`           |
| `fix/`      | Bug fixes                 | `fix/zombie-service/ProfessorSpawnLoop`            |
| `hotfix/`   | Critical production fixes | `hotfix/exam-service/GradingCrashOnTimeout`        |
| `refactor/` | Code restructuring        | `refactor/resource-service/IdempotentTransactions` |
| `docs/`     | Documentation updates     | `docs/contracts/RefreshApiEndpoints`               |
| `chore/`    | Maintenance tasks         | `chore/player-service/BumpDependencies`            |
| `test/`     | Adding or fixing tests    | `test/crafting-service/AtomicRecipeCases`          |

### Naming Guidelines

- Use lowercase letters in the **type** and **service-name** segments.
- Use kebab-case or PascalCase in the **FeatureName** segment; keep it concise but descriptive.
- Always include the **service-name** so it is clear which microservice the branch belongs to.
- If the change spans multiple services, use the most relevant primary service or `shared/` (e.g. `feat/shared/CrossServiceEventSchema`).
- Always reference the related issue number in the PR description (not necessarily in the branch name).

## Merging Strategy

**Strategy:** Squash and Merge

### Benefits

- Clean, linear commit history
- Combines all commits from a feature branch into a single commit
- Easier to track features and revert if necessary

### Process

1. Create feature branch from `dev`
2. Make commits with clear, descriptive messages
3. Open Pull Request to `dev`
4. After approval, squash and merge
5. Delete feature branch after merge

### Future Automation

- GitHub Actions will be configured for automatic testing
- All PRs must pass automated tests before merging
- Code coverage reports will be generated

## Code Review Guidelines

### For Reviewers

- Verify functionality matches game-design requirements.
- Test the changes locally when possible.
- Provide constructive feedback tied to the grading rubric above.

### For Authors

- Respond to human feedback promptly and professionally.
- Make requested changes in separate commits so the diff stays reviewable.
- Re-request review after addressing feedback.
- Keep PRs focused and reasonably sized to keep the grading signal meaningful.

## Workflow Summary

1. **Create Issue:** In each lab appear, meeting with team to document the feature/bug with clear requirements
2. **Create Branch:** Use proper naming convention from `dev`
3. **Develop:** Make commits with clear, descriptive messages
4. **Test:** Verify functionality
5. **Create PR:** Follow template and provide complete information
6. **Review:** Address feedback and get required approvals
7. **Merge:** Squash and merge to `dev`
8. **Deploy:** Regular releases from `dev` to `main`

## Tools & Resources

- GitHub Desktop: For GUI-based Git operations
- VS Code: Recommended IDE with Git integration
- GitHub CLI: For command-line operations
- Conventional Commits: For consistent commit messages
- Postman: For designing, sharing and running the REST API requests defined in this contract.
- DBeaver: For browsing and querying the PostgreSQL databases of each service/

## Team Responsibilities

- **All Team Members:** Follow branching strategy and PR requirements
- **Reviewers:** Provide timely, constructive feedback
- **Project Lead:** Manage releases and resolve conflicts
- **QA:** Test major features (trading, crafting, exam grading) before production deployment
