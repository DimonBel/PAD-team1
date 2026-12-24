# Postman collections

One collection per service. Import the `.json` files into Postman, or run them
headless with [Newman](https://github.com/postmanlabs/newman).

| Collection | Service | Default `baseUrl` |
| --- | --- | --- |
| `base-service.postman_collection.json` | base-service | `http://localhost:8080`, the API Gateway; `serviceUrl` for `00 Health` |
| `crafting-service.postman_collection.json` | crafting-service | `http://localhost:8080`, the API Gateway; `serviceUrl` for `00 Health` |
| `zombie-service.postman_collection.json` | zombie-service | `http://localhost:8080`, the API Gateway |
| `resource-service.postman_collection.json` | resource-service | `http://localhost:8080`, the API Gateway |
| `exam-service.postman_collection.json` | exam-service | `http://localhost:8080`, the API Gateway (collection variable is `base_url`) |
| `player-service.postman_collection.json` | player-service | `http://localhost:4001` (collection variable is `base_url`); doesn't work on the shared stack yet, see below |
| `game-service.postman_collection.json` | game-service | `http://localhost:4002` (collection variable is `baseUrl`); set it to `http://localhost:8080`, see below |
| `world-service.postman_collection.json` | world-service | `http://localhost:8080`, the API Gateway (collection variable is `base_url`) |
| `new-endpoints.postman_collection.json` | the Gateway cache and sessions, the broker's sagas, the ETL | `gateway_url` `:8080`, `broker_url` `:8090`, `etl_url` `:8100` |

## Cache, sessions, sagas and ETL

`new-endpoints.postman_collection.json` runs against the whole `docker compose` stack: register and
log in, the same GET twice (`X-Cache: MISS`, then `HIT`), `GET /cache/stats`, logout and the revoked
token (`401 SESSION_REVOKED`), a saga started on its own, the broker's saga list, and an ETL run.
Set `cache_admin_key`, `broker_admin_secret`, `etl_admin_key` and `jwt_secret` from `.env`
(`CACHE_ADMIN_KEY`, `BROKER_ADMIN_SECRET`, `ETL_ADMIN_KEY`, `JWT_SECRET`); the cache answers need the
Gateway in broker mode.

The saga: as a moderator (a token the collection signs with `jwt_secret`) it creates a zone and a
room and places a resource node there. world-service answers `201` and starts a `resource-node`
saga, which the Message Broker runs: world `BeginNode`, resource `CreatePoint`, world
`ActivateNode`. The next request asks the broker for that saga and checks it `completed` with the
three steps done; it then shows in the broker's saga list and on Grafana's Sagas row.

```bash
npx newman run postman/new-endpoints.postman_collection.json \
  --env-var "cache_admin_key=<CACHE_ADMIN_KEY>" \
  --env-var "broker_admin_secret=<BROKER_ADMIN_SECRET>" \
  --env-var "etl_admin_key=<ETL_ADMIN_KEY>" \
  --env-var "jwt_secret=<JWT_SECRET>"
```

## Before you run anything

**base-service / crafting-service** — start the service, then mint the two tokens it expects:

```bash
docker compose exec base-service bundle exec rake token:player
docker compose exec base-service bundle exec rake token:service
```

For crafting-service, run the same two commands in `crafting-service`. Paste them into the
collection variables `playerToken` and `serviceToken`.

Both run as replicas with no host port in the shared compose, so `00 Health` needs
`serviceUrl` set to `http://base-service:4007` / `http://crafting-service:4008` and Newman
running inside the compose network (see Testing in the root README).
Public endpoints take the player token; the ones the contract marks `[internal]`
take the service token, and a player token on those correctly returns 401.

**zombie-service / resource-service** — nothing to mint by hand, but the Gateway must be running:
both run as replicas with no host port, so the collections go through it. Set `jwt_secret` and
`service_jwt_secret` to `JWT_SECRET` and `SERVICE_JWT_SECRET` from the root `.env` (they default to
`change_me`, the `.env.example` placeholders); a pre-request script signs a service token and a
player token with them.

Every route of the two services is service-only, so `01 Authentication` checks the Gateway's own
answers: `401 UNAUTHORIZED` without a token, `404 ROUTE_NOT_FOUND` with a player's. `00 Health` asks
Service Discovery (`discovery_url`, default `http://localhost:8500`) whether the service is up, since
its own `/health` isn't routed by the Gateway. The zombie-service collection uses made-up player ids,
so it expects `MOCK_MODE=true`, the default.

**player-service** — **does not work against the shared stack yet.** The collection is the
service's standalone one: it calls `http://localhost:4001` directly and mints `service_token`
through the dev-only routes `/api/_dev/*`. On the shared stack player-service 5.0.0 refuses
direct calls (`403 gateway_required`), and the published image is not built with
`MIX_ENV=dev`, so the `/api/_dev` routes don't exist. Pointed at the Gateway it still fails most
requests. Moving it behind the Gateway is still to do.

**game-service** — run it through the Gateway (`baseUrl` `http://localhost:8080`). game-service
5.0.0 refuses direct calls on `:4002` with `403 "requests must come through the API Gateway"`,
whatever the token, and takes the caller from the headers the Gateway adds. It needs three
values:

1. `token`, a player JWT, and `playerId`, that player's id. Register a player and log in
   through the Gateway; the login answer carries both (`jwt` and `player_id`):
   ```powershell
   Invoke-RestMethod -Method Post http://localhost:8080/api/players/register -ContentType 'application/json' -Body '{"username":"postman_game","email":"postman_game@faf.university","password":"postmanpass123"}'
   $login = Invoke-RestMethod -Method Post http://localhost:8080/api/players/login -ContentType 'application/json' -Body '{"email":"postman_game@faf.university","password":"postmanpass123"}'
   $login.jwt; $login.player_id
   ```
   `playerId` must be the logged-in player: the collection creates the lobby with it as host,
   and only the host may start the session (`403 NOT_LOBBY_HOST` otherwise).
2. `serviceToken`, a service JWT for the internal routes (encounters, zombie actions, the
   cycle). The Ruby services mint one the Gateway accepts:
   `docker compose exec base-service bundle exec rake token:service`. A player JWT there gets
   `403 "a service token is required"`.

The exam-service and world-service demo data must be loaded first (root README, "Database
scripts"): starting a session needs the world map, and the professor encounter needs an exam.
Five assertions still fail, because the collection predates game-service 5.0.0: `00 Health`
reads the Gateway's own `/health` (game-service's isn't routed), the "completed" trade needs
items the new player doesn't have, the professor's deadline is now 599 s, not 120 s, and
ending a session answers `ENDING` while its saga runs, not `finished`.

**exam-service / world-service** — nothing to mint by hand, but the Gateway must be running.
Since 2.0.0 both services only accept requests the API Gateway forwarded (a direct call gets
`401`), so `base_url` defaults to the Gateway, `http://localhost:8080`. The collection-level
pre-request script signs its own JWTs the way the Gateway checks them (bundled `CryptoJS`,
HS256 with `exp`; player tokens with `jwt_secret`, service tokens with `service_jwt_secret`
and `sub: "service:<name>"`), stored in `player_token` / `moderator_token` / `service_token`.

- `jwt_secret` / `service_jwt_secret` must equal the `JWT_SECRET` / `SERVICE_JWT_SECRET` the
  Gateway runs with, i.e. the root `.env`. They default to `change_me`, the `.env.example`
  placeholders. A wrong value gives `401 {"error":"UNAUTHORIZED"}` from the Gateway.
- Leave `gateway_secret` empty. It is only for a service started on its own with a published
  port (the services' own compose files), where the pre-request script adds the headers the
  Gateway would send; the shared compose publishes no port for exam-service or world-service.

Both collections start with **folder 0, Health**, and end with **folder 5, Lab 4**:

- Folder 0 checks the service is listed as up in Service Discovery, with its version and gRPC
  address (world-service also with its `exam.passed` topic). It then checks the Message Broker
  found the service's instances there, each with a gRPC address and no open circuit. The
  service's own `/health` has no host port and isn't routed by the Gateway, and Service
  Discovery calls it every 10 s.
- Folder 5 checks that a player gets `404 ROUTE_NOT_FOUND` on every route the Gateway keeps
  for services, plus the parts of Lab 4 that cross services:
  - exam-service: the exam passed in folder 2 unlocks its wing in World Service.
  - world-service: an `exam.passed` event published to the broker unlocks a wing, and
    publishing the same event again changes nothing.
  - Both: the Gateway's log download (`GET /api/logs`) has the service's lines, with their
    `request_id`.
- Variables:
  - `discovery_url`: default `http://localhost:8500`.
  - `broker_url`: default `http://localhost:8090`. Leave it empty on a stack without the broker,
    and its requests are skipped.
  - `logs_admin_key`: the Gateway's `LOGS_ADMIN_KEY`. While it's empty, the log requests are
    skipped.

## Running in Postman

Open the Collection Runner and run the folders top to bottom. They are numbered
because later requests depend on earlier ones: creating a base stores `baseId`
into a collection variable, building a facility stores `facilityId`, and so on.

**exam-service / world-service** can be run again and again, in the app too: the first request
of a run (`Create Course` / `Create Map`) picks a fresh `run_id` and clears the ids the previous
run left in the collection variables, so a second run never hits a 422 on re-created data or
a stale `diploma_progress`. exam-service's folder 4 (the 410 expired-attempt case) is manual:
its request is skipped unless you set `expired_attempt_id` (see the folder description), so a
normal run reports 0 failures.

`event_id` uses Postman's `{{$guid}}`, so every run sends a fresh value. These
services are idempotent by `event_id`, so a fixed one would replay the first
response forever instead of exercising the endpoint.

## Running headless

```bash
newman run postman/base-service.postman_collection.json \
  --env-var playerToken="$PLAYER_TOKEN" \
  --env-var serviceToken="$SERVICE_TOKEN"

# zombie-service / resource-service sign their own tokens with the secrets from the root .env:
newman run postman/zombie-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" \
  --env-var service_jwt_secret="$SERVICE_JWT_SECRET"
newman run postman/resource-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" \
  --env-var service_jwt_secret="$SERVICE_JWT_SECRET"

# exam-service / world-service don't need --env-var tokens (see above). Through the Gateway
# (default base_url http://localhost:8080), pass the JWT secrets from the root .env:
newman run postman/exam-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" \
  --env-var service_jwt_secret="$SERVICE_JWT_SECRET"
newman run postman/world-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" \
  --env-var service_jwt_secret="$SERVICE_JWT_SECRET"
# Folder 5's log checks need the Gateway's key; other host ports go in the same way:
newman run postman/world-service.postman_collection.json \
  --env-var jwt_secret="$JWT_SECRET" --env-var service_jwt_secret="$SERVICE_JWT_SECRET" \
  --env-var logs_admin_key="$LOGS_ADMIN_KEY" --env-var broker_url=http://localhost:8090

# game-service through the Gateway, with the three values from "game-service" above:
newman run postman/game-service.postman_collection.json \
  --env-var baseUrl=http://localhost:8080 \
  --env-var token="$PLAYER_TOKEN" \
  --env-var serviceToken="$SERVICE_TOKEN" \
  --env-var playerId="$PLAYER_ID"
```

The player-service collection has no working command on the shared stack yet (see
"player-service" above).

Each request asserts its status code, including the failure paths the contract
promises: 401 without a token, 403 on a locked recipe, 404 on an unknown id,
409 on a duplicate, 422 on a bad payload, 429 while Kiki is on cooldown.

Last run against a freshly migrated and seeded database:

| Collection | Requests | Assertions | Failures |
| --- | --- | --- | --- |
| base-service | 35 | 36 | 0 |
| crafting-service | 24 | 25 | 0 |
| exam-service | 35 | 62 | 0 (Lab 4 stack: through the Gateway and the broker, log key set, two runs in a row; folder 4 skipped) |
| world-service | 36 | 67 | 0 (Lab 4 stack: through the Gateway and the broker, log key set, two runs in a row) |
| player-service | 31 | 27 | 22 (shared stack, `base_url` `:4001`: direct calls refused, no `/api/_dev` routes; see above) |
| game-service | 19 | 43 | 5 (shared stack through the Gateway, real tokens, exam/world seeds loaded; the five are listed above; before the three `leave` / join-again requests were added) |

The player-service and game-service collections are the ones each service already ships in
its own repository (`postman.json` on `main`), copied here with the base URL changed
(4001 and 4002 instead of each service's standalone default of 4000) and, for game-service, the
`leave` requests added. Both services now accept
only requests that came through the Gateway: game-service's collection runs through it with
`baseUrl` set (see above), player-service's doesn't work on the shared stack yet.

## A note on ordering

The error-case folders run near the end on purpose. "Duplicate lobby -> 409"
only conflicts once a base exists, and "Cancel a finished job -> 409" only
applies after the job has been cancelled. Running a single request out of order
can fail for that reason rather than because the service is broken.
