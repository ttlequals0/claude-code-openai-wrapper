# syntax=docker/dockerfile:1.6

# -----------------------------------------------------------------------------
# Base: install Poetry and app dependencies. Shared by dev and prod stages.
# -----------------------------------------------------------------------------
FROM ubuntu:26.04 AS base

# Ubuntu 26.04 ships Python 3.14 only, so 3.12 comes from the deadsnakes PPA.
# The PPA tooling is purged in the same layer; the PPA source list stays.
# The upgrade picks up packages Ubuntu has already patched but the published
# tag predates. pebble ships in the base rootfs, is not dpkg-owned, is unused
# here and embeds Go dependencies with unfixed HIGH CVEs, so it is deleted.
RUN apt-get update && apt-get install -y --no-install-recommends \
        software-properties-common \
    && add-apt-repository -y ppa:deadsnakes/ppa \
    && apt-get update && apt-get install -y --no-install-recommends \
        python3.12 \
        python3.12-venv \
        curl \
        ca-certificates \
    && apt-get upgrade -y \
    && apt-get purge -y software-properties-common \
    && apt-get autoremove -y \
    && update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.12 1 \
    && update-alternatives --install /usr/bin/python python /usr/bin/python3.12 1 \
    && rm -rf /usr/bin/pebble /var/lib/pebble /var/lib/apt/lists/* /tmp/* /var/tmp/*

# Install Poetry globally.
RUN curl -sSL https://install.python-poetry.org | python3 -
ENV PATH="/root/.local/bin:${PATH}"

# Note: Claude Code CLI is bundled with claude-agent-sdk >= 0.1.8.
# No separate Node.js/npm installation required.

WORKDIR /app

# Copy manifests first so dependency install is cached when source changes.
COPY pyproject.toml poetry.lock* /app/
# --only main excludes the dev group (black, bandit, pytest, mypy, etc.),
# which are only needed in CI and would otherwise ship inside the image and
# expand the vulnerability surface (e.g. CVE-2026-32274 black < 26.3.1).
RUN poetry install --no-root --only main --no-interaction --no-ansi

# Copy the application source.
COPY . /app

# Build-info stamp: record the installed SDK and bundled Claude CLI versions
# so the running container advertises what it actually ships. This turns
# "which SDK shipped in the image?" from guesswork into a one-shot `cat`.
# Must run via `poetry run` because dependencies are installed into the
# Poetry-managed virtualenv, not the system site-packages.
RUN poetry run python - <<'PYCODE'
import importlib.metadata
import pathlib
import re
import subprocess

import claude_agent_sdk

sdk = importlib.metadata.version("claude-agent-sdk")
cli = pathlib.Path(claude_agent_sdk.__file__).parent / "_bundled" / "claude"
version = subprocess.run(
    [str(cli), "--version"], check=True, capture_output=True, text=True, timeout=30
).stdout.strip()
match = re.match(r"(\d+)\.(\d+)\.(\d+)", version)
if match is None or tuple(map(int, match.groups())) < (2, 1, 280):
    raise RuntimeError("Bundled Claude CLI 2.1.280 or newer is required")
pathlib.Path("/app/BUILD_INFO").write_text(
    f"claude-agent-sdk={sdk}\nbundled_cli_version={version}\n"
    f"bundled_cli_present=True\nbundled_cli_path={cli}\n"
)
PYCODE

# pip vendors its own msgpack and setuptools, which trip the trivy
# HIGH/CRITICAL gate on every build even though nothing imports them. The
# container never installs packages at runtime, so drop pip from both the app
# virtualenv and system site-packages. Runs last: poetry needs pip to install.
RUN VENV="$(poetry env info --path 2>/dev/null || true)"; \
    for SITE in "$VENV"/lib/python*/site-packages \
                /usr/local/lib/python*/site-packages \
                /root/.local/share/pypoetry/venv/lib/python*/site-packages; do \
        [ -d "$SITE" ] || continue; \
        rm -rf "$SITE"/pip "$SITE"/pip-*.dist-info \
               "$SITE"/setuptools "$SITE"/setuptools-*.dist-info \
               "$SITE"/pkg_resources "$SITE"/_distutils_hack "$SITE"/distutils-precedence.pth; \
    done; \
    rm -rf "$VENV"/bin/pip* /usr/local/bin/pip* \
           /root/.local/share/pypoetry/venv/bin/pip* \
           /root/.cache/pip /root/.cache/virtualenv; \
    poetry run python -c "import claude_agent_sdk, fastapi, uvicorn" || exit 1

EXPOSE 8000

# -----------------------------------------------------------------------------
# Dev stage: --reload watches the filesystem for changes. Not suitable for prod
# because it interferes with long-lived streaming connections and adds startup
# cost; keep it strictly for local iteration.
# -----------------------------------------------------------------------------
FROM base AS dev
CMD ["poetry", "run", "uvicorn", "src.main:app", \
     "--host", "0.0.0.0", "--port", "8000", "--reload"]

# -----------------------------------------------------------------------------
# Prod stage: no reload. Default target for deployment images.
# Single worker by default: the quota tracker and circuit breaker are
# in-process state, so >1 worker splits that state and /v1/usage answers from
# whichever worker served the request. Request handling is async around the
# SDK subprocess, so one worker still serves concurrent requests; override via
# the UVICORN_WORKERS env var at runtime if a deployment needs more.
# -----------------------------------------------------------------------------
FROM base AS prod
ENV UVICORN_WORKERS=1
CMD ["sh", "-c", "poetry run uvicorn src.main:app \
    --host 0.0.0.0 --port 8000 --workers ${UVICORN_WORKERS} --no-access-log"]
