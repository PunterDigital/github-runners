# full-latest (Ubuntu 26.04) of 22 December 2026. Fixed, so a rebuild gives the same image.
# To raise it: README.md, "Versions".
FROM catthehacker/ubuntu@sha256:50662463510b33eb4c603f7662f17485aceffb80f3d339ebc11d4b062399b430

ARG RUNNER_VERSION=2.339.1
ARG RUNNER_SHA256=54f810059f43463d2caf9d57fec2fc04fab8f57fd207c6d77be57ff7f07ba11f

USER root

# Runner deps (most already present in full-latest, belt and braces)
RUN apt-get update && apt-get install -y --no-install-recommends \
        curl jq sudo ca-certificates git \
    && rm -rf /var/lib/apt/lists/*

# Ensure runner user exists (catthehacker base already ships one) with sudo.
# Sudo reaches no further than the container: it gets no rights on the machine.
RUN id -u runner >/dev/null 2>&1 || useradd -m -s /bin/bash runner \
    && echo "runner ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/runner

# Download and extract the GitHub Actions runner
WORKDIR /actions-runner
RUN curl -fsSL -o runner.tar.gz \
        "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
    && echo "${RUNNER_SHA256}  runner.tar.gz" | sha256sum -c - \
    && tar xzf runner.tar.gz \
    && rm runner.tar.gz \
    && ./bin/installdependencies.sh \
    && chown -R runner:runner /actions-runner

# --- Android / Tauri toolchain -------------------------------------------------
# Required by the voca-desktop CI's `pnpm tauri android build` job. Mirrors
# scripts/install-android-runner.sh on voca-desktop's feature/android branch.

ENV ANDROID_HOME=/opt/android-sdk
ENV NDK_HOME=/opt/android-sdk/ndk/30.0.14904198
ENV JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
ENV PATH=$ANDROID_HOME/platform-tools:$ANDROID_HOME/cmdline-tools/latest/bin:$JAVA_HOME/bin:$PATH

# JDK 21 plus system libs the Rust deps link against (alsa is for cpal even
# though we don't capture audio in CI).
RUN apt-get update && apt-get install -y --no-install-recommends \
        openjdk-21-jdk-headless \
        unzip \
        build-essential \
        pkg-config \
        libssl-dev \
        libasound2-dev \
    && rm -rf /var/lib/apt/lists/*

# Android SDK: command-line tools + the exact package set Tauri 2 needs.
# NDK version is pinned to match NDK_HOME above and the workflow's env.
RUN mkdir -p "${ANDROID_HOME}/cmdline-tools" \
    && curl -fsSL -o /tmp/cmdline-tools.zip \
        https://dl.google.com/android/repository/commandlinetools-linux-13114758_latest.zip \
    && unzip -q /tmp/cmdline-tools.zip -d "${ANDROID_HOME}/cmdline-tools" \
    && mv "${ANDROID_HOME}/cmdline-tools/cmdline-tools" "${ANDROID_HOME}/cmdline-tools/latest" \
    && rm /tmp/cmdline-tools.zip \
    && yes | sdkmanager --licenses >/dev/null \
    && sdkmanager \
        "platform-tools" \
        "platforms;android-34" \
        "build-tools;34.0.0" \
        "ndk;30.0.14904198" \
        "cmake;3.22.1" \
    && chown -R runner:runner "${ANDROID_HOME}"

# Rust + Android targets, installed for the runner user that executes jobs.
# The catthehacker base already ships rustup with a stable toolchain; re-running
# the installer would try to upgrade in-place and fails with a cross-device
# rename because ~/.rustup/tmp lives on a different mount than ~/.rustup. Only
# bootstrap rustup if it isn't already there.
USER runner
ENV PATH=/home/runner/.cargo/bin:$PATH
RUN if [ ! -x /home/runner/.cargo/bin/rustup ]; then \
        curl --proto '=https' --tlsv1.2 -fsSL https://sh.rustup.rs \
            | sh -s -- -y --default-toolchain stable --profile minimal; \
    fi \
    && rustup target add \
        aarch64-linux-android \
        armv7-linux-androideabi \
        i686-linux-android \
        x86_64-linux-android

# Verify the toolchain is wired up end-to-end. Any non-empty failure here means
# the image isn't ready for the android workflow.
RUN set -e \
    && ls -la "$NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android34-clang" \
    && rustc --version \
    && rustup target list --installed | grep android \
    && sdkmanager --list_installed | grep -E 'platform-tools|platforms;android-34|build-tools;34.0.0|ndk;30.0.14904198|cmake;3.22.1'

USER root
# ------------------------------------------------------------------------------

# --- Playwright browser --------------------------------------------------------
# Chromium and the system packages it needs, for the versions the apps use, so a
# job doesn't download them. The apps keep their own "playwright install" step: it
# finds the browser here and is done in seconds, and an app with a version that is
# not in this list still downloads its own. Add a version when an app moves on.
ARG PLAYWRIGHT_VERSIONS="1.66.1"
RUN set -e; \
    node_bin="$(dirname "$(command -v node || ls -d /opt/*toolcache/node/*/x64/bin/node | sort -V | tail -1)")"; \
    export PATH="$node_bin:$PATH"; \
    for v in $PLAYWRIGHT_VERSIONS; do \
        npx -y "playwright@$v" install-deps chromium; \
        sudo -u runner -H env "PATH=$PATH" npx -y "playwright@$v" install chromium; \
    done; \
    rm -rf /var/lib/apt/lists/* /root/.npm /home/runner/.npm; \
    ls /home/runner/.cache/ms-playwright
# ------------------------------------------------------------------------------

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

USER runner
ENTRYPOINT ["/entrypoint.sh"]
