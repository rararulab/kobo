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
RUN arch=$([ "$TARGETARCH" = "arm64" ] && echo arm64 || echo amd64) \
    && curl -fsSL -o /usr/local/bin/kubectl "https://dl.k8s.io/release/v1.33.5/bin/linux/${arch}/kubectl" \
    && chmod +x /usr/local/bin/kubectl
# agy (Antigravity) is not on npm: Google ships it as a native binary, so it is not in the image.
RUN npm install -g @anthropic-ai/claude-code @openai/codex @google/gemini-cli && npm cache clean --force

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
COPY vendor ./vendor
ARG GIT_SHA=dev
# Baseline CPU: the build runner (e.g. Graviton) has features the node (Apple M-series) lacks.
RUN zig build -Doptimize=ReleaseSafe -Dcpu=baseline -Dgit-sha=${GIT_SHA} && install -m 0755 zig-out/bin/kobo /usr/local/bin/kobo \
    && mv /root/.cache/zig/p /opt/zig-packages && rm -rf /src/.zig-cache /src/zig-pkg /root/.cache/zig

COPY deploy/entrypoint.sh /usr/local/bin/kobo-entrypoint
# The release hook adopted ventures run (venture_io.image_release_script): their repos lack it.
COPY --chmod=0755 tools/pr_release.sh /usr/local/share/kobo/pr_release.sh
ENV KOBO_IMAGE_SHA=${GIT_SHA}
# Keep Zig's package downloads, so ticket workspaces build without fetching them again.
RUN useradd -m -u 10001 kobo && mkdir -p /work /home/kobo/.cache/zig && mv /opt/zig-packages /home/kobo/.cache/zig/p \
    && chown -R kobo /work /home/kobo/.cache
USER kobo
ENV KOBO_WORK=/work HOME=/home/kobo
ENTRYPOINT ["kobo-entrypoint"]
CMD ["worker"]
