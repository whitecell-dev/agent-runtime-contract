# ======================================================================
# Agent Runtime Contract
#
# Two images, because the two phases are different trust domains and
# Docker's unit of isolation is the image:
#
#   target agent      the toolchain and the self-check. It contains no
#                     probe suite, no manifest, and no expected
#                     output, so nothing in it can be read by the agent
#                     to fit a fix to the tests.
#
#   target verifier   the above plus contracts/ and the probe runner.
#                     It never runs the agent's code as the agent; it
#                     reads a read-only snapshot of the workspace.
#
# Baking the contract into a single image shared by both phases was the
# obvious design and it does not work: the agent phase could read the
# manifest, and the self-check correctly refused to run. That is the
# self-check earning its place.
#
# The runtime flags live in run.sh and nowhere else. There is no compose
# file, because two definitions of one contract is how a contract stops
# being one.
# ======================================================================

ARG BASE_IMAGE=debian:bookworm-slim
ARG TOOL_COMMIT=unknown
ARG DEBIAN_FRONTEND=noninteractive

# ======================================================================
# toolchain -- shared by both images
# ======================================================================
FROM ${BASE_IMAGE} AS toolchain

# ARGs are stage-scoped: re-declare them to use them below.
ARG BASE_IMAGE
ARG TOOL_COMMIT
LABEL org.opencontainers.image.revision="${TOOL_COMMIT}"
LABEL org.opencontainers.image.base.name="${BASE_IMAGE}"
LABEL org.opencontainers.image.title="agent-runtime-contract"

# ----------------------------------------------------------------------
# Toolchain
#
# Package versions are not pinned. What makes a run attributable is the
# image digest recorded in every verdict, not a claim about apt state.
# For reproducible images, pin the base by digest:
#   docker build --build-arg BASE_IMAGE=debian:bookworm-slim@sha256:...
# ----------------------------------------------------------------------
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        git \
        jq \
        make \
        python3 \
        ripgrep \
        mawk \
        coreutils \
        bash \
    && rm -rf /var/lib/apt/lists/*

# ----------------------------------------------------------------------
# Shims: deterministic replacements for classic tools. /opt/shims comes
# first on PATH; real binaries remain at /usr/bin.
# ----------------------------------------------------------------------
COPY shims/ /opt/shims/
RUN chmod +x /opt/shims/* 2>/dev/null || true

ENV PATH="/opt/shims:/usr/local/bin:/usr/bin:/bin"

# ----------------------------------------------------------------------
# Mountpoints.
#
# A read-only root filesystem cannot have a mountpoint created for it at
# container start, so every path run.sh binds or tmpfs-mounts has to
# exist in the image already. Adding a mount to run.sh means adding a
# mkdir here.
# ----------------------------------------------------------------------
RUN mkdir -p /contract /workspace /tmp /home/agent

COPY entrypoint.sh bin/contract-selfcheck /usr/local/bin/
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/contract-selfcheck

ENV RIPGREP_CONFIG_PATH=/dev/null
ENV PYTHONUNBUFFERED=1
ENV PYTHONDONTWRITEBYTECODE=1
ENV AGENT_RUN_ID=unknown
ENV AGENT_SCOPE=/contract/scope.json
ENV AGENT_VERDICT_DIR=/out

WORKDIR /workspace
USER 1000:1000

# AGENT_PHASE is deliberately not set: the entrypoint refuses to run
# without it rather than falling back to the single-phase layout.

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["bash"]

# ======================================================================
# agent image (default target)
#
# Note what is absent: contracts/, probe-runner, verdict-writer, the
# manifest. The agent phase gets scope.json from a single read-only file
# mount and nothing else.
# ======================================================================
FROM toolchain AS agent

# ======================================================================
# verifier image
# ======================================================================
FROM toolchain AS verifier

# The toolchain stage ends as uid 1000; this stage needs root to create
# mountpoints and install the verifier, and drops back before it ends.
USER root

ARG TOOL_COMMIT=unknown

RUN mkdir -p /probes /out /probe-scratch /run/baseline /run/workspace

# contracts/ is baked in so the image is self-describing, and shadowed by
# a read-only bind mount at run time. The build record pins what the baked
# copy contained: if the mounted contract no longer hashes to that, the
# image and the contract have drifted apart and the run is an ERROR.
COPY contracts/ /contract/

# bin/make-manifest is a host tool and is deliberately not in the image.
COPY bin/probe-runner bin/verdict-writer bin/make-build-record /usr/local/bin/
RUN chmod +x /usr/local/bin/probe-runner /usr/local/bin/verdict-writer \
             /usr/local/bin/make-build-record \
    && /usr/local/bin/make-build-record --tool-commit "$TOOL_COMMIT" \
             --out /usr/local/share/contract/build.json

USER 1000:1000