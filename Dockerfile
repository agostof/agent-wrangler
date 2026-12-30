FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
ENV LANG=C.UTF-8
ENV PS1="[agentsandbox] \\u@\\h:\\w\\$ "

RUN apt-get update && apt-get install -y --no-install-recommends \
    bash \
    ca-certificates \
    curl \
    git \
    jq \
    gnupg \
    passwd \
    sudo \
    gosu \
    python3 \
    python3-pip \
    python3-pytest \
    python3-venv \
    bubblewrap \
    ssh \
    gh \
    ripgrep \
    bzip2 \
 && rm -rf /var/lib/apt/lists/*

# Install uv (uv and uvx) globally
ENV UV_INSTALL_DIR=/usr/local/bin
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
 && uv --version

# Install micromamba globally for project-specific Conda environments
RUN set -eu; \
    release=2.9.0-0; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) \
            asset=micromamba-linux-64; \
            sha256=366cd9cd8be14df1ab8ed50352a82111082a36686b2d389fdb79a92c3fafb3e3 ;; \
        arm64) \
            asset=micromamba-linux-aarch64; \
            sha256=9f93b974adcb4d166996af969b6cd371287d1a3e52733704727884d9b74cb7a7 ;; \
        ppc64el) \
            asset=micromamba-linux-ppc64le; \
            sha256=af28181e62239dcc94ae23eefac3dce24b3d7b17a769810cbee99b183333f9a3 ;; \
        *) printf 'Unsupported micromamba architecture: %s\n' "$arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL --retry 3 \
        "https://github.com/mamba-org/micromamba-releases/releases/download/${release}/${asset}" \
        -o /tmp/micromamba; \
    printf '%s  %s\n' "$sha256" /tmp/micromamba | sha256sum -c -; \
    install -m 0755 /tmp/micromamba /usr/local/bin/micromamba; \
    rm /tmp/micromamba; \
    micromamba --version

# Install nvm globally, outside mounted home
ENV NVM_DIR=/usr/local/nvm
RUN mkdir -p "$NVM_DIR" \
 && export PROFILE=/dev/null \
 && curl -fsSL https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.3/install.sh | bash \
 && . "$NVM_DIR/nvm.sh" \
 && nvm install 22 \
 && nvm alias default 22 \
 && nvm use 22 \
 && NODE_BIN="$(find "$NVM_DIR/versions/node" -mindepth 2 -maxdepth 2 -type d -name bin | sort | tail -n1)" \
 && ln -sf "$NODE_BIN/node" /usr/local/bin/node \
 && ln -sf "$NODE_BIN/npm" /usr/local/bin/npm \
 && ln -sf "$NODE_BIN/npx" /usr/local/bin/npx \
 && node -v \
 && npm -v \
 && npx -v

# uncomment if an upgrade to NPM is needed
# RUN . "$NVM_DIR/nvm.sh" && npm install -g npm@11 promise-retry

# Load nvm for interactive shells
RUN printf '%s\n' \
  'export NVM_DIR=/usr/local/nvm' \
  '[ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"' \
  > /etc/profile.d/nvm.sh \
 && chmod 644 /etc/profile.d/nvm.sh

RUN usermod -l agent ubuntu \
 && groupmod -n agent ubuntu \
 && usermod -d /home/agent -m agent

RUN mkdir -p /work /projects /opt/agent
COPY docker-entrypoint.sh /opt/agent/docker-entrypoint.sh

COPY scripts/ /tmp/build-scripts/
RUN chmod +x /opt/agent/docker-entrypoint.sh \
 && find -L /tmp/build-scripts -maxdepth 1 -type f -name '*.sh' -exec chmod +x {} \; \
 && . "$NVM_DIR/nvm.sh" \
 && for f in /tmp/build-scripts/*.sh; do \
      [ -e "$f" ] || continue; \
      echo "Running $f"; \
      bash "$f"; \
    done \
 && rm -rf /tmp/build-scripts && rm -rfv /tmp/*

RUN . "$NVM_DIR/nvm.sh" \
 && PREFIX="$(npm config get prefix)" \
 && echo "export PATH=$PREFIX/bin:/home/agent/.local/bin:\$PATH" > /etc/profile.d/npm-global.sh \
 && chmod 644 /etc/profile.d/npm-global.sh \
 && echo "export PATH=$PREFIX/bin:/home/agent/.local/bin:\$PATH" >> /etc/bash.bashrc

# Optional nested rootless Podman; enabled only by docker-compose.podman.yml.
ARG AW_INSTALL_PODMAN=false
COPY podman/ /opt/agent/podman/
RUN set -eu; \
    case "$AW_INSTALL_PODMAN" in \
      true) \
        apt-get update; \
        apt-get install -y --no-install-recommends \
          podman crun uidmap libcap2-bin fuse-overlayfs passt slirp4netns; \
        chmod 0755 /usr/bin/newuidmap /usr/bin/newgidmap; \
        setcap cap_setuid=ep /usr/bin/newuidmap; \
        setcap cap_setgid=ep /usr/bin/newgidmap; \
        install -m 0755 /opt/agent/podman/aw-podman /usr/local/bin/aw-podman; \
        rm -rf /var/lib/apt/lists/* ;; \
      false) ;; \
      *) echo "AW_INSTALL_PODMAN must be true or false" >&2; exit 1 ;; \
    esac

WORKDIR /work

ENTRYPOINT ["/opt/agent/docker-entrypoint.sh"]
CMD ["bash"]
