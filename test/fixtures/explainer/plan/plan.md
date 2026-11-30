# lantern-cache: a read-through cache for the demo catalog

A synthetic plan used by the cf:explain tests. Nothing here is a real project.

## Decisions (settled, do not re-litigate)

- D1 Store. Answer: one Redis container per environment. Consequence: no shared cluster.
- D2 Expiry. Answer: a 300 second TTL on every catalog entry.
- D3 Misses. Answer: a miss reads the catalog database and fills the cache.

## Context

- The catalog service answers about 40 reads for every write.
- Reads hit the database directly today.

## Phases

### Phase 1: Cache container

Add a Redis container to the compose file with a pinned digest.

### Phase 2: Read-through client

Wrap catalog reads in a client that checks the cache first and fills it on a miss.

### Phase 3: Expiry and metrics

Set the 300 second TTL and count hits and misses.

## Failure modes

- Cache down: reads fall through to the database and log a warning.

## Visuals

- diagrams/flow.svg, flow, a read checks the cache, then the database on a miss (phases: all)
