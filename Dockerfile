# MOOR — post-quantum onion router
FROM debian:bookworm-slim AS build
RUN apt-get update && apt-get install -y --no-install-recommends \
        build-essential pkg-config libsodium-dev libevent-dev zlib1g-dev \
    && rm -rf /var/lib/apt/lists/*
WORKDIR /src
ARG BUILD_ID=docker
COPY . .
RUN make MOOR_BUILD_ID="${BUILD_ID}" -j"$(nproc)"

FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends \
        libsodium23 libevent-2.1-7 zlib1g \
    && rm -rf /var/lib/apt/lists/* \
    && useradd --system --home /var/lib/moor --shell /usr/sbin/nologin moor \
    && mkdir -p /var/lib/moor /usr/local/etc/moor \
    && chown moor:moor /var/lib/moor
COPY --from=build /src/moor /usr/local/bin/moor
COPY configs/client.conf /usr/local/etc/moor/moorrc
RUN sed -i 's/^BindAddress .*/BindAddress 0.0.0.0/' /usr/local/etc/moor/moorrc
EXPOSE 9050
USER moor
ENTRYPOINT ["moor"]
