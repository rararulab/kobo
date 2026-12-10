# Kobo worker image: the kobo binary plus everything an implementer needs inside a ticket
# (zig, bun, git, gh, agent CLIs). The container is the isolation boundary, so sandboxes run with
# backend "none" inside it. One image serves every role (see deploy/entrypoint.sh).
FROM node:22-bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl git xz-utils unzip sqlite3 gh \
    && rm -rf /var/lib/apt/lists/*
# zig, bun and kubectl at the versions in mise.toml. Plain links, so nothing needs mise at run time
# and ventures' own mise.toml files have no effect.
COPY mise.toml /opt/kobo-tools/
RUN cd /opt/kobo-tools && export MISE_DATA_DIR=/opt/mise MISE_TRUSTED_CONFIG_PATHS=/opt/kobo-tools \
    && curl -fsSL https://mise.run | MISE_VERSION=v2026.12.5 MISE_INSTALL_PATH=/tmp/mise sh \
    && /tmp/mise install \
    && for t in zig bun kubectl; do ln -s "$(/tmp/mise which $t)" /usr/local/bin/$t || exit 1; done \
    && ln -s bun /usr/local/bin/bunx \
    && rm -rf /tmp/mise /root/.cache/mise /opt/mise/downloads
# agy (Antigravity) is not on npm: Google ships it as a native binary, so it is not in the image.
RUN npm install -g @anthropic-ai/claude-code @openai/codex @google/gemini-cli && npm cache clean --force

WORKDIR /src
COPY build.zig build.zig.zon ./
COPY src ./src
# Zig 0.16 cannot fetch over TLS on some networks (rara-linux): curl and git fetch the deps first.
COPY tools/fetch_deps.sh ./tools/
RUN tools/fetch_deps.sh >/dev/null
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
