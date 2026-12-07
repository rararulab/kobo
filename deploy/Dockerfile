# Kobo worker image: the kobo binary plus everything an implementer needs inside a ticket
# (zig, bun, git, gh, agent CLIs). The container is the isolation boundary, so sandboxes run with
# backend "none" inside it. One image serves every role (see deploy/entrypoint.sh).
FROM node:22-bookworm-slim

ARG ZIG_VERSION=0.16.0
ARG TARGETARCH
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git xz-utils unzip sqlite3 gh \
    && rm -rf /var/lib/apt/lists/*
RUN arch=$([ "$TARGETARCH" = "arm64" ] && echo aarch64 || echo x86_64) \
    && curl -fsSL "https://ziglang.org/download/${ZIG_VERSION}/zig-${arch}-linux-${ZIG_VERSION}.tar.xz" \
      | tar -xJ -C /opt \
    && ln -s /opt/zig-${arch}-linux-${ZIG_VERSION}/zig /usr/local/bin/zig
RUN curl -fsSL https://bun.sh/install | BUN_INSTALL=/usr/local bash
RUN npm install -g @anthropic-ai/claude-code @openai/codex && npm cache clean --force

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
COPY vendor ./vendor
RUN zig build -Doptimize=ReleaseSafe && install -m 0755 zig-out/bin/kobo /usr/local/bin/kobo \
    && rm -rf /src/.zig-cache /root/.cache/zig

COPY deploy/entrypoint.sh /usr/local/bin/kobo-entrypoint
RUN useradd -m -u 10001 kobo && mkdir -p /work && chown kobo /work
USER kobo
ENV KOBO_WORK=/work HOME=/home/kobo
ENTRYPOINT ["kobo-entrypoint"]
CMD ["worker"]
