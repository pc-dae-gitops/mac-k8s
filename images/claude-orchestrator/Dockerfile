# The Claude agent's orchestration server and session store, see README.md. Python's slim image, the server's two
# pinned dependencies and its package, run as an unprivileged user, the chart mounts its volume at /data
ARG BASE_IMAGE=python:3.13.18-slim-bookworm
FROM ${BASE_IMAGE}

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1

WORKDIR /app
COPY requirements.txt ./
RUN pip install --no-compile -r requirements.txt
COPY claude_orchestrator ./claude_orchestrator
# The server's own version, which it checks against the one a self-merge releases, issue #253, and the
# version the MCP server reports, issue #259
COPY VERSION ./VERSION

RUN useradd --uid 10001 --user-group --no-create-home --home-dir /nonexistent orchestrator \
    && mkdir -p /data && chown 10001:10001 /data
USER 10001:10001
EXPOSE 8080
ENTRYPOINT ["python", "-m", "claude_orchestrator"]
