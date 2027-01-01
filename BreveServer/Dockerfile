# The server as a Linux image: build with Swift on Ubuntu 26.04, run on plain Ubuntu 26.04.
# The build context is the repo root, because BreveServer depends on ../BreveSyncAPI:
#
#   docker build -f BreveServer/Dockerfile -t breve-server .
#
# (or `docker compose --profile server up` in BreveServer/). BreveServer/Dockerfile.dockerignore
# keeps the rest of the repo out of the build context.

# MARK: Build
FROM swift:6.4.4-resolute AS build
WORKDIR /src

# Resolve dependencies first, in their own layer, so changing the code doesn't refetch them.
COPY BreveSyncAPI/Package.swift BreveSyncAPI/
COPY BreveServer/Package.swift BreveServer/Package.resolved BreveServer/
RUN mkdir -p BreveSyncAPI/Sources/BreveSyncAPI \
  && cd BreveServer && swift package resolve --force-resolved-versions

COPY BreveSyncAPI BreveSyncAPI
COPY BreveServer BreveServer

# --static-swift-stdlib: the binary carries the Swift runtime and Foundation, so the run image
# doesn't need Swift installed.
RUN --mount=type=cache,target=/src/BreveServer/.build \
  cd BreveServer \
  && swift build -c release --product breve-server --static-swift-stdlib \
  && mkdir /staging \
  && cp "$(swift build -c release --show-bin-path)/breve-server" /staging/ \
  && cp /usr/libexec/swift/linux/swift-backtrace-static /staging/

# MARK: Run
FROM ubuntu:26.04
RUN export DEBIAN_FRONTEND=noninteractive \
  && apt-get -q update \
  && apt-get -q install -y --no-install-recommends ca-certificates tzdata \
  && rm -rf /var/lib/apt/lists/*

# Run as an unprivileged user; blobs live in /data/blobs (mount a volume there). The fixed
# UID/GID 10001 lets a host folder be bind-mounted there: `install -d -o 10001 -g 10001 …`.
RUN groupadd --system --gid 10001 breve \
  && useradd --system --uid 10001 --gid breve --create-home --home-dir /app breve \
  && mkdir -p /data/blobs && chown -R breve:breve /data
WORKDIR /app
COPY --from=build --chown=breve:breve /staging /app

# Readable crash backtraces.
ENV SWIFT_BACKTRACE=enable=yes,sanitize=yes,threads=all,images=all,interactive=no,swift-backtrace=./swift-backtrace-static
ENV BLOB_DIRECTORY=/data/blobs

USER breve:breve
EXPOSE 8080
ENTRYPOINT ["./breve-server"]
CMD ["serve", "--env", "production", "--hostname", "0.0.0.0", "--port", "8080"]
