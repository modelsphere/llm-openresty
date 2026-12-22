# OpenResty session router image.
#
# BASE defaults to the upstream OpenResty image (docker-openresty, Ubuntu jammy,
# amd64 + arm64), pinned by digest, so a plain checkout builds anywhere:
#
#   docker build -t llm-openresty:dev .
#
# Why not install the package from openresty.org on top of ubuntu:22.04 (the old
# default): openresty.org keeps only a few versions per architecture and drops older
# ones. 1.29.2.3-1~jammy1 disappeared from both repositories, and the arm64 one now
# carries 1.31.x only, so a pinned install stops building without any change here.
# A digest-pinned image does not move. That path is still available for hosts that
# want it -- pick a version the repository currently has:
#
#   docker build --build-arg BASE=ubuntu:22.04 --build-arg INSTALL_OPENRESTY=1 \
#                --build-arg OPENRESTY_VER=<version>-1~jammy1 -t llm-openresty:x .
#
# Where the build host cannot reach Docker Hub or the Ubuntu archive, pass a base that
# already carries OpenResty and the tools listed in EXTRA_PACKAGES, and skip the
# package step:
#
#   docker build --build-arg BASE=<registry>/openresty-base:1.29.2.3 \
#                --build-arg EXTRA_PACKAGES= -t llm-openresty:x .
#
# INSTALL_OPENRESTY is an explicit switch rather than a test for an existing
# installation, deliberately. Detecting it with `[ -x /usr/local/openresty/bin/
# openresty ]` looks obviously right and fails on our build runner: in that base
# the path is a symlink to ../nginx/sbin/nginx, and while the target is present
# and executable when the image runs on a cluster (same digest, verified), the
# test comes out false inside `docker run` on the runner. Build behaviour should
# not hinge on a filesystem probe that answers differently per environment.
#
# The image ships the engine and the framework config only. Per-route configs
# (session_route_<route>.conf) are NOT baked in -- they are mounted into
# conf.d/routes/ at runtime, so adding a model never requires rebuilding.

ARG BASE=openresty/openresty:1.29.2.3-jammy@sha256:024dbda91f007d7b1c55e9cf4def85bf4f782356dd58961fc3572984d26b81ab
FROM ${BASE}

# ARGs are scoped to the build stage: these must be re-declared after FROM to be
# visible in the instructions below.
ARG OPENRESTY_VER=1.29.2.3-1~jammy1
ARG OR=/usr/local/openresty
# 1 = install from openresty.org (use with BASE=ubuntu:22.04)
# 0 = the base already carries it (the default base does)
ARG INSTALL_OPENRESTY=0
# Tools operators and probes run inside the container (curl for health checks and
# debugging, ip / ps for triage). The upstream image ships without them. Installed only
# on the INSTALL_OPENRESTY=0 path; the openresty.org path installs them itself.
ARG EXTRA_PACKAGES="ca-certificates curl iproute2 procps"
ENV DEBIAN_FRONTEND=noninteractive

RUN set -eux; \
    if [ "${INSTALL_OPENRESTY}" != "1" ]; then \
        echo "INSTALL_OPENRESTY=${INSTALL_OPENRESTY}: using OpenResty from the base image"; \
        if [ -n "${EXTRA_PACKAGES}" ]; then \
            apt-get update; \
            apt-get install -y --no-install-recommends ${EXTRA_PACKAGES}; \
            rm -rf /var/lib/apt/lists/*; \
        fi; \
    else \
        apt-get update; \
        apt-get install -y --no-install-recommends \
            wget gnupg ca-certificates lsb-release curl iproute2 procps; \
        wget -qO - https://openresty.org/package/pubkey.gpg \
            | gpg --dearmor -o /usr/share/keyrings/openresty.gpg; \
        # openresty.org keeps a separate repository per architecture. Pick it from the
        # architecture being built, so one Dockerfile serves amd64 and arm64.
        arch=$(dpkg --print-architecture); \
        case "$arch" in \
            amd64) repo=http://openresty.org/package/ubuntu ;; \
            arm64) repo=http://openresty.org/package/arm64/ubuntu ;; \
            *) echo "no OpenResty repository for $arch" >&2; exit 1 ;; \
        esac; \
        echo "deb [arch=$arch signed-by=/usr/share/keyrings/openresty.gpg] $repo jammy main" \
            > /etc/apt/sources.list.d/openresty.list; \
        apt-get update; \
        apt-get install -y --no-install-recommends "openresty=${OPENRESTY_VER}"; \
        rm -rf /var/lib/apt/lists/*; \
    fi

# Vendored lua-resty-logger-socket, used by the body-log path (async, cosocket).
# Copied unconditionally: harmless when the base already has it, required otherwise.
COPY vendor/resty/logger/socket.lua ${OR}/lualib/resty/logger/socket.lua

RUN set -eux; \
    mkdir -p /etc/nginx/sites-enabled ${OR}/nginx/logs; \
    ln -sf /dev/stdout ${OR}/nginx/logs/access.log; \
    ln -sf /dev/stderr ${OR}/nginx/logs/error.log

# 1) main config
COPY nginx.conf ${OR}/nginx/conf/nginx.conf
# 2) framework base (shared dicts, upstream, init block, global defaults) and the
#    shared location fragment included by every per-route server block
COPY session_base.conf router_locations.inc ${OR}/nginx/conf/conf.d/
# 3) the Lua engine
COPY lua/ ${OR}/nginx/conf/conf.d/lua/

# routes/ is where per-route configs are mounted; sock/ holds the unix sockets the
# 8080 dispatcher forwards to. Both must exist before the first per-route server
# binds, so create them in the image rather than at startup.
RUN mkdir -p ${OR}/nginx/conf/conf.d/routes ${OR}/nginx/sock

# The body-log listener address is a per-deployment value: blank it here so the
# container takes it from the environment. Unset means body logging is off, with no
# fallback address -- shipping request bodies to a host this deployment never named
# would be a data-exfiltration shape, not a convenience.
RUN set -eux; \
    sed -ri 's|^(\s*env\s+BODYLOG_LISTENER_HOST)\s*=[^;]*;|\1;|' ${OR}/nginx/conf/nginx.conf; \
    sed -ri 's|^(\s*env\s+BODYLOG_LISTENER_PORT)\s*=[^;]*;|\1;|' ${OR}/nginx/conf/nginx.conf

# No `openresty -t` at build time: routes/ is empty in the image, and
# router_locations.inc references variables that per-route server blocks declare.
# With no routes mounted, -t reports a spurious "unknown routed_session_id".
# It is meaningful only after routes are mounted.

# 8080 = path dispatch (the single external port), 8090 = admin/health.
EXPOSE 8080 8090

# nginx treats SIGTERM as fast shutdown, which cuts in-flight requests. SIGQUIT
# drains them. LLM responses can stream for minutes, so this matters.
STOPSIGNAL SIGQUIT
CMD ["/usr/local/openresty/bin/openresty", "-g", "daemon off;"]
