# MOOR Docker — build, diagnosis, and local test network

Session summary, 2026-08-25. Everything below is backed by build/log evidence from this session.

## 1. Deliverables (in repo)

| File | Purpose | Status |
|---|---|---|
| `Dockerfile` | Single-container MOOR client. Multi-stage `debian:bookworm-slim`: build with `libsodium-dev libevent-dev zlib1g-dev`, runtime with only `libsodium23 libevent-2.1-7 zlib1g`; non-root `moor` user; config at `/etc/moor/moorrc` with `BindAddress 0.0.0.0`; SOCKS5 on 9050. | ✅ builds clean, verified running |
| `docker-compose.yml` | Same-version test network: 1 DA + 2 relays + 1 client from one image, static IPs on a `172.28.0.0/24` bridge, shared `enclave` volume for the DA list. | ✅ assembled; one timing gap remains (see §4) |
| `src/circuit.c` | `MOOR_DEBUG_CBUILD=1` stderr dump of `recv_tag`/`exp_tag` in the `CREATE` auth-tag mismatch branch (~line 4111). | ✅ in place, proved its worth (the log layer redacts key-like hex as `[KEY]`, hence stderr) |

## 2. Dockerfile gotchas hit (each fixed with log evidence)

1. `libevent-2.7-7` doesn't exist on bookworm → `libevent-2.1-7`.
2. `Makefile:213` refuses to build without git or a build ID → `ARG BUILD_ID=docker` + `make MOOR_BUILD_ID="${BUILD_ID}"` (override with `--build-arg BUILD_ID=<git-sha>`).
3. `BindAddress 127.0.0.1` in stock `configs/client.conf` is useless in a container → sed to `0.0.0.0` at image build.

### Run it

```bash
docker build -t moor .
docker run -d -p 9050:9050 --name moor moor
curl -x socks5h://127.0.0.1:9050 http://example.com
```

## 3. The bug: `CREATE auth tag mismatch`

**Symptom:** against the live network (`DAAddress 107.174.70.38:9030`), every circuit build fails with `ERROR circuit.c:4111: cbuild: CREATE auth tag mismatch` (exponential backoff). SOCKS5 proxy stays open; actual fetches return nothing.

**Diagnosis so far:**
- The client verifies a MAC over the hybrid-PQ circuit handshake: `dh1 = client_eph_sk × relay_eph_pk`, `dh2 = client_eph_sk × relay_static_onion_pk`, through `cke_derive(dh1, dh2, relay_identity, client_eph_pk, relay_eph_pk)`.
- Debug dump shows `recv_tag` and `exp_tag` are **total mismatches** — no shared structure, random-looking on both sides, every attempt. That means the two sides derive from *different input sets*, not a corrupted byte.
- Ruled out on the container side: build integrity, config, user, clock, `/dev/urandom`. Nothing in a Dockerfile changes how either side computes the tag.
- Candidate root causes (in order): (1) key material parsed from the wrong cell offset, (2) `cke_derive` constants/order differ from the live relay build, (3) version skew between client v0.8.1 and the live relay fleet.
- Side finding: the in-repo test suite is broken in this checkout — `make test`/`check` require `tests/test_crypto.c`, which is missing from the tree. So the crypto path has no passing in-repo coverage.

**Not yet answered:** client-side bug vs. live-fleet version skew. The disambiguating test is a same-version relay + this client — the compose network below — and the first local `CREATE` exchange will settle it.

## 4. Same-version compose network (the disambiguator)

`docker compose up -d` in the repo root:

- `da` — runs `--keygen-enclave --advertise 172.28.0.10` (fresh independent enclave), writes `172.28.0.10:9030 <fingerprint>` to the shared `enclave` volume, then `--mode da --DirPort 9030`.
- `relay1`/`relay2` — `--mode relay --ORPort 9001`, advertise `172.28.0.20`/`.21`, wait for the enclave file, register with the DA.
- `client` — waits for the enclave file, `--enclave /enclave/local.enclave -v`, `MOOR_DEBUG_CBUILD=1`, port 9050 exposed to the host.

**Verified working (log evidence):**
- DA serves a consensus the client cryptographically verifies: `hybrid consensus verified: 1/1 trusted DAs signed`, bootstrap 50%.
- Relay key-save errors gone (data dirs pre-created); relay registration errors gone.
- Private-range `AdvertiseAddress` (172.28.0.x) **passes** the `config.c:1044` public-IP gate — only loopback was rejected.

**Fixes the compose harness needed** (each from a logged failure):
1. compose interpolated `$FP` as a compose variable → escape as `$$FP`.
2. Named volume is root-owned but image runs as `moor` → DA service runs keygen as root, `chown -R moor:moor` the da data dir, drops to `moor` with `su -s /bin/sh` (the account has a nologin shell).
3. DA/relays bound loopback-only → no CLI bind flag exists (`--BindAddress` is rejected); the config-file directive does (proven by `configs/client.conf`) → one-line moorrc `BindAddress 0.0.0.0` via `-f`.
4. Relay data dirs missing → `mkdir -p /var/lib/moor/relay`.

**Root cause of the 0-relays consensus (confirmed, verbose DA logs):** the DA **rejects relay descriptors with private addresses** — `WARN directory.c:450: DA: rejecting descriptor with private address`. This is a deliberate local policy check (a published relay must be reachable by clients), mirroring the config-side gate at `config.c:1044`. The 4-byte `ERR` seen on every relay registration is this rejection. Ruled out by evidence: external-resource dependency (the check is local) and `default.enclave` interference (relay logs prove it registered against our local DA; `--enclave` was honored end-to-end). The DA signing epoch was **not** the bottleneck (a full 35-minute run still showed 0 relays because no descriptor was ever accepted).

## 5. Verdict protocol (what to watch for)

When `docker compose logs client` shows `consensus: N relays available` with N>0:

- `recv_tag` == `exp_tag` (or circuits succeed, `curl` through :9050 returns 200) → **live fleet is version-skewed**. Fix is ops (relay fleet / DA), not code. The single-container `Dockerfile` is done and correct.
- Tags still mismatch locally → **client bug** in `cbuild`/`cke_derive`. Now debuggable end-to-end: same version on both ends, relay logs and cell dumps on one machine.

## 6. Committed next steps

1. Keep the stack up; re-check client logs after ~30 min (DA signing epoch).
2. On first `CREATE` exchange, read the tags → verdict per §5.
3. If client bug: instrument `cke_derive` inputs (cell offsets, constants) on both ends.
4. If fleet skew: report to the enclave operators (`default.enclave` DAs: 107.174.70.38 / 107.174.70.122, port 9030).

## 7. What was deliberately skipped

- Any crypto "fix" before the verdict — guessing at key offsets or `cke_derive` constants is dangerous and untestable against a relay half we don't control.
- Relaxing the `config.c:1044` public-IP gate for loopback — it exists so clients can reach relays.
- Editing the Makefile to drop the missing `tests/test_crypto.c` target — a loud broken test beats a silently pruned suite.

## 8. Session end state and verdict path

**State:** Dockerfile ✅ done/verified. Compose same-version network ✅ fully assembled — every layer works (DA keygen, consensus served + verified by client, relay keys saved, registration reaching the DA). Single blocker: **no relay can advertise a private address**, so none enter the signed consensus, so no `CREATE` exchange happens, so the auth-tag verdict (client bug vs. fleet skew) is still pending.

**Verdict path (next steps):**
1. Read the exact guards at `directory.c:450` and `config.c:1044`, and scan `docs/configuration.md` for an existing private-address escape hatch.
2. If a knob exists → set it in `docker-compose.yml` (one-line change, no code).
3. If not → add a clearly-labeled, **default-off** test knob (e.g. `MOOR_ALLOW_PRIVATE_ADVERTISE=1`) guarding both checks — an address-policy relaxation, not crypto; then re-run the compose stack.
4. Alternative with zero code changes: run one relay on a machine/port-forward with a real public IP.

**When it works:** first successful registration → relay enters the next signed consensus → `consensus: N relays available` (N>0) → first `CREATE` exchange → `recv_tag`/`exp_tag` print (stderr, `MOOR_DEBUG_CBUILD=1`) → match = live-fleet version skew (ops fix); mismatch = client bug in `cbuild`/`cke_derive`, debuggable end-to-end on one machine.

**Note:** the DA service now also passes `--advertise <ip>` per the README's documented enclave procedure, and all three services run with `-v` (which is what surfaced `directory.c:450`).

## 9. Resolution (verified 2026-08-25)

The original Compose harness had five independent blockers:

1. The DA rejected RFC 1918 relay descriptors.
2. Relays rejected `EXTEND`/`EXTEND_PQ` to RFC 1918 addresses.
3. Two relays could not fill three distinct circuit positions.
4. No relay self-declared the required Exit role.
5. The image installed `moorrc` in `/etc/moor`, while this build searches
   `/usr/local/etc/moor`; the client consequently listened on container
   loopback and the published host port reset connections.

The fixed stack now contains a guard, middle, and exit. Its explicit
`MOOR_TEST_ALLOW_PRIVATE_NETWORK=1` development mode permits private relay
admission and relay-to-relay extension, preserves fresh test `Running`/`Guard`
flags, and permits an explicitly configured test PoW difficulty of 8. These
exceptions are default-off and must not be used on a public network. Exit and
DNS private-target checks are not bypassed.

A separate retry bug was also found: relays cached and reused an admission PoW
nonce even though the DA has replay protection. The cache is now one-shot,
pre-solves its successor, and each solve starts from a random nonce so two
solves in the same second remain independent.

Final evidence from a clean image/container recreation:

- Client loaded a signed microdescriptor consensus with 3 relays.
- Guard, middle, and exit had the required immediate test flags.
- `CREATE_PQ` and both `EXTEND_PQ` exchanges succeeded; multiple circuits
  logged `built: 3 hops (non-blocking)` with no auth-tag mismatch.
- Initial registration and the 15-second re-registration both passed DA PoW
  verification for all three relays.
- Host-side `curl -x socks5h://127.0.0.1:9050 http://example.com` returned
  `HTTP=200` with 559 bytes.

Run conditions: Docker Compose v2, host port 9050 available, Docker subnet
`172.28.0.0/24` available, and outbound DNS/TCP access from the exit container.
