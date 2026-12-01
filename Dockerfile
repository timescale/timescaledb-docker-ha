## The purpose of this Dockerfile is to build an image that contains:
## - timescale from (internal) sources
## - many PostgreSQL extensions
## - patroni for High Availability
## - Barman Cloud for CloudNativePG compatibility
## - spilo to allow the github.com/zalando/postgres-operator to be compatible
## - pgBackRest to allow good backups

## We have many base images to choose from, (alpine, bitnami) but as we're adding a lot
## of tools to the image anyway, the end result is that we would only
## reduce the final Docker image by single digit MB's, which is insignificant
## in relation to the total image size.
## By choosing a very basic base image, we do keep full control over every part
## of the build steps. This Dockerfile contains every piece of magic we want.

## To allow us to use specific glibc 2.33+ features, we need to find a way
## to run glibc 2.33. Running multiple glibc versions inside the same
## container is something we'd like to avoid, we've seen multiple glibc
## related bugs in our lifetime, adding multiple glibc versions in the mix
## would make debugging harder.

## Debian (and rust:debian) has served us well in the past, however even Debian's
## latest release (bullseye, August 2021) cannot give us glibc 2.33.
## Ubuntu however does give us glibc 2.33 - as Ubuntu is based upon Debian
## the changes required are not that big for this Docker Image. Most of the
## tools we use will be the same across the board, as most of our tools our
## installed using external repositories.
ARG DOCKER_FROM=ubuntu:22.04

# The toolchain stage has what a timescaledb or toolkit build needs: the
# operating system packages, the compilers and PostgreSQL. The extension tarball
# stages build from this stage, and build_scripts/extension_inputs hashes this
# file up to the base stage. So a step that the tarballs do not need goes in
# the base stage: a change there does not rebuild the tarballs.
FROM ${DOCKER_FROM} AS toolchain

SHELL ["/bin/bash", "-exu", "-o", "pipefail", "-c"]

# By including multiple versions of PostgreSQL we can use the same Docker image,
# regardless of the major PostgreSQL Version. It also allow us to support (eventually)
# pg_upgrade from one major version to another,
# so we need all the postgres & timescale libraries for all versions
ARG PG_VERSIONS="18 17 16 15"
ARG PG_MAJOR=17

ENV DEBIAN_FRONTEND=noninteractive

# We need full control over the running user, including the UID, therefore we
# create the postgres user as the first thing on our list
RUN adduser --home /home/postgres --uid 1000 --disabled-password --gecos "" postgres

RUN echo 'APT::Install-Recommends "false";' >> /etc/apt/apt.conf.d/01norecommend
RUN echo 'APT::Install-Suggests "false";' >> /etc/apt/apt.conf.d/01norecommend

# apt treats a transient fetch failure as fatal on the first attempt, and the
# Ubuntu mirrors intermittently refuse connections or serve a Packages.gz whose
# size disagrees with the Release file they just served.
RUN echo 'Acquire::Retries "5";' > /etc/apt/apt.conf.d/02retries

# Make sure we're as up-to-date as possible, and install the highlest level dependencies
RUN apt-get update; \
    apt-get upgrade -y; \
    apt-get install -y ca-certificates curl gnupg1 gpg gpg-agent locales lsb-release wget unzip

RUN mkdir -p /build/scripts
RUN chmod 777 /build
WORKDIR /build/

# apt trusts each key below for all packages of its repository. So the build checks the
# fingerprint of each key file before it writes the keyring.
RUN curl -fsSL --retry 5 --retry-connrefused --retry-all-errors -o /tmp/postgresql.asc https://www.postgresql.org/media/keys/ACCC4CF8.asc; \
    fpr="$(gpg --show-keys --with-colons /tmp/postgresql.asc | awk -F: '$1 == "pub" { p = 1; next } $1 == "fpr" && p { print $10; p = 0 }')"; \
    [ "$fpr" = B97B0AFCAA1A47F044F244A07FCC7D46ACCC4CF8 ] || { echo >&2 "postgresql.org key fingerprint is '${fpr}'"; exit 1; }; \
    gpg --dearmor --output /usr/share/keyrings/postgresql.keyring /tmp/postgresql.asc; \
    rm -f /tmp/postgresql.asc
RUN for t in deb deb-src; do \
        echo "$t [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/postgresql.keyring] https://apt.postgresql.org/pub/repos/apt/ $(lsb_release -s -c)-pgdg main 18" >> /etc/apt/sources.list.d/pgdg.list; \
        echo "$t [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/postgresql.keyring] https://apt-archive.postgresql.org/pub/repos/apt $(lsb_release -s -c)-pgdg-archive main" >> /etc/apt/sources.list.d/pgdg.list; \
    done

# timescaledb-tune, as well as timescaledb-parallel-copy
RUN curl -fsSL --retry 5 --retry-connrefused --retry-all-errors -o /tmp/timescaledb.asc https://packagecloud.io/timescale/timescaledb/gpgkey; \
    fpr="$(gpg --show-keys --with-colons /tmp/timescaledb.asc | awk -F: '$1 == "pub" { p = 1; next } $1 == "fpr" && p { print $10; p = 0 }')"; \
    [ "$fpr" = 1005FB68604CE9B8F6879CF759F18EDF47F24417 ] || { echo >&2 "packagecloud timescaledb key fingerprint is '${fpr}'"; exit 1; }; \
    gpg --dearmor --output /usr/share/keyrings/timescaledb.keyring /tmp/timescaledb.asc; \
    rm -f /tmp/timescaledb.asc
RUN echo "deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/timescaledb.keyring] https://packagecloud.io/timescale/timescaledb/ubuntu/ $(lsb_release -cs) main" > /etc/apt/sources.list.d/timescaledb.list

# The following tools are required for some of the processes we (TimescaleDB) regularly
# run inside the containers that use this Docker Image
# awscli is useful in many situations, for example, to list backup buckets etc
RUN apt-get update; \
    apt-get upgrade -y; \
    apt-get install -y \
        less jq strace procps awscli vim-tiny gdb gdbserver dumb-init daemontools \
        postgresql-common pgbouncer pgbackrest lz4 libpq-dev libpq5 pgtop libnss-wrapper gosu \
        pg-activity lsof htop

# A new upstream yq release must not change the image, so the build checks a fixed sha256.
# renovate: datasource=github-releases depName=mikefarah/yq extractVersion=^v(?<version>.*)$
ARG YQ_VERSION="4.54.3"
RUN arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
        amd64) sha256='129534601871538efe0ba4c5e62a34fb1d5f469bcb975c4fddeb467d82974973' ;; \
        arm64) sha256='89f69310b61b68d1245065a1241d1fc843f7a36cd6103ffd77ad987613bd1b67' ;; \
        *) echo >&2 "no yq sha256 for ${arch}"; exit 1 ;; \
    esac; \
    curl -fsSL --retry 5 --retry-connrefused --retry-all-errors -o /tmp/yq "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_${arch}"; \
    echo "${sha256}  /tmp/yq" | sha256sum -c -; \
    install -m 755 /tmp/yq /usr/local/bin/yq; \
    rm -f /tmp/yq

# forbid creation of a main cluster when package is installed
RUN sed -ri 's/#(create_main_cluster) .*$/\1 = false/' /etc/postgresql-common/createcluster.conf

# The next 2 instructions (ENV + RUN) are directly copied from https://github.com/rust-lang/docker-rust/blob/master/stable/bullseye/Dockerfile
ENV RUSTUP_HOME=/usr/local/rustup \
    CARGO_HOME=/usr/local/cargo \
    PATH=/usr/local/cargo/bin:$PATH \
    RUST_VERSION=1.96.0

RUN dpkgArch="$(dpkg --print-architecture)"; \
    case "${dpkgArch##*-}" in \
        amd64) rustArch='x86_64-unknown-linux-gnu'; rustupSha256='6aeece6993e902708983b209d04c0d1dbb14ebb405ddb87def578d41f920f56d' ;; \
        armhf) rustArch='armv7-unknown-linux-gnueabihf'; rustupSha256='3c4114923305f1cd3b96ce3454e9e549ad4aa7c07c03aec73d1a785e98388bed' ;; \
        arm64) rustArch='aarch64-unknown-linux-gnu'; rustupSha256='1cffbf51e63e634c746f741de50649bbbcbd9dbe1de363c9ecef64e278dba2b2' ;; \
        i386) rustArch='i686-unknown-linux-gnu'; rustupSha256='0a6bed6e9f21192a51f83977716466895706059afb880500ff1d0e751ada5237' ;; \
        *) echo >&2 "unsupported architecture: ${dpkgArch}"; exit 1 ;; \
    esac; \
    url="https://static.rust-lang.org/rustup/archive/1.27.1/${rustArch}/rustup-init"; \
    wget "$url"; \
    echo "${rustupSha256} *rustup-init" | sha256sum -c -; \
    chmod +x rustup-init; \
    ./rustup-init -y --no-modify-path --profile minimal --default-toolchain $RUST_VERSION --default-host ${rustArch}; \
    rm rustup-init; \
    chmod -R a+w $RUSTUP_HOME $CARGO_HOME; \
    chown -R postgres:postgres $CARGO_HOME; \
    rustup --version; \
    cargo --version; \
    rustc --version

# Setup locales, and make sure we have a en_US.UTF-8 locale available
RUN find /usr/share/i18n/charmaps/ -type f ! -name UTF-8.gz -delete; \
    find /usr/share/i18n/locales/ -type f ! -name en_US ! -name en_GB ! -name i18n* ! -name iso14651_t1 ! -name iso14651_t1_common ! -name 'translit_*' -delete; \
    echo 'en_US.UTF-8 UTF-8' > /usr/share/i18n/SUPPORTED; \
    localedef -i en_US -c -f UTF-8 -A /usr/share/locale/locale.alias en_US.UTF-8

# We install pip3, as we need it for some of the extensions. This will install a lot of dependencies, all marked as auto to help with cleanup later
RUN apt-get install -y python3 python3-pip

# We install some build dependencies and mark the installed packages as auto-installed,
# this will cause the cleanup to get rid of all of these packages
ENV BUILD_PACKAGES="binutils cmake devscripts equivs gcc git gpg gpg-agent libc-dev libc6-dev libkrb5-dev libperl-dev libssl-dev lsb-release make patchutils python2-dev python3-dev wget libsodium-dev meson ninja-build"
RUN apt-get update && apt-get install -y ${BUILD_PACKAGES}
RUN apt-mark auto ${BUILD_PACKAGES}

# https://salsa.debian.org/postgresql/postgresql/-/commit/b995beb3cd1c2b8834605007227b3cedab6462e4
# This looks like a build-/test-only dependency, and they expect us to use the real tzdata when actually running.
# TODO: keep watching this to see if they remove the limitation. If the old tzdata becomes unavailable, we'll have to
# do something more drastic.
RUN apt-get install -y --allow-downgrades tzdata="2022a-*"

# versions.yaml is copied in later, so a change to it does not rebuild the PostgreSQL install.
COPY --chown=postgres:postgres build_scripts/*.sh build_scripts/install_extensions build_scripts/postgres_versions.yaml /build/scripts/
# We install the PostgreSQL build dependencies and mark the installed packages as auto-installed.
# apt-get update runs after the postgres_versions.yaml copy, so a new pinned minor is in the index.
RUN apt-get update; \
    for pg in ${PG_VERSIONS}; do \
        mk-build-deps "postgresql-${pg}" && apt-get install -y ./postgresql-${pg}-build-deps*.deb && apt-mark auto postgresql-${pg}-build-deps || exit 1; \
    done

# TODO: There's currently a build-dependency problem related to tzdata, remove this when it's resolved
RUN apt-get install -y tzdata

RUN packages=""; \
    for pg in ${PG_VERSIONS}; do \
        export FULL_VERSION="$(/build/scripts/pg_version.sh ${pg})*" ; \
        packages="$packages postgresql-client-${pg}=${FULL_VERSION} postgresql-${pg}=${FULL_VERSION} postgresql-server-dev-${pg}=${FULL_VERSION} postgresql-${pg}-dbgsym=${FULL_VERSION} \
            postgresql-plpython3-${pg}=${FULL_VERSION} postgresql-plpython3-${pg}-dbgsym=${FULL_VERSION} \
            postgresql-plperl-${pg}=${FULL_VERSION} postgresql-plperl-${pg}-dbgsym=${FULL_VERSION} \
            postgresql-${pg}-pgextwlist postgresql-${pg}-pgextwlist-dbgsym \
            postgresql-${pg}-repack postgresql-${pg}-repack-dbgsym \
            postgresql-${pg}-unit postgresql-${pg}-unit-dbgsym \
            postgresql-${pg}-pgpcre postgresql-${pg}-pgpcre-dbgsym \
            postgresql-${pg}-wal2json postgresql-${pg}-wal2json-dbgsym \
            postgresql-${pg}-pgq3 postgresql-${pg}-pgq3-dbgsym \
            postgresql-${pg}-pgtap \
            postgresql-${pg}-semver postgresql-${pg}-semver-dbgsym \
            postgresql-${pg}-hypopg postgresql-${pg}-hypopg-dbgsym \
            postgresql-${pg}-h3 postgresql-${pg}-h3-dbgsym \
            postgresql-${pg}-pgvector postgresql-${pg}-pgvector-dbgsym \
            postgresql-${pg}-pgrouting postgresql-${pg}-pgrouting-dbgsym \
            postgresql-${pg}-cron postgresql-${pg}-cron-dbgsym \
            postgresql-${pg}-pgaudit postgresql-${pg}-pgaudit-dbgsym \
            postgresql-${pg}-pg-qualstats postgresql-${pg}-pg-qualstats-dbgsym \
            postgresql-${pg}-pg-stat-kcache postgresql-${pg}-pg-stat-kcache-dbgsym \
            postgresql-${pg}-pglogical postgresql-${pg}-pglogical-dbgsym \
            postgresql-${pg}-hll postgresql-${pg}-hll-dbgsym \
            postgresql-${pg}-pldebugger postgresql-${pg}-pldebugger-dbgsym \
            postgresql-${pg}-rum postgresql-${pg}-rum-dbgsym \
            postgresql-${pg}-orafce postgresql-${pg}-orafce-dbgsym \
            postgresql-${pg}-roaringbitmap postgresql-${pg}-roaringbitmap-dbgsym"; \
    done; \
    apt-get install -y $packages

# The following allows *new* files to be created, so that extensions can be added to a running container.
# Existing files are still owned by root and have their sticky bit (the 1 in the 1775 permission mode) set,
# and therefore cannot be overwritten or removed by the unprivileged (postgres) user.
# This ensures the following:
# - libraries and supporting files that have been installed *before this step* are immutable
# - libraries and supporting files that have been installed *after this step* are mutable
# - files owned by postgres can be overwritten in a running container
# - new files can be added to the directories mentioned here
# The toolkit tarball build installs as postgres, so this stage runs the script.
# The base stage runs it again for the directories that its packages add.
RUN /build/scripts/extension_dirs.sh ${PG_VERSIONS}

# These stages build one extension version for one pg major and pack the
# installed files. `make extension-artifacts` exports them and keeps the tarballs
# in S3, so the builder stage only unpacks. They are not part of the image.
# timescaledb installs as root, like in the builder stage; toolkit as postgres.
FROM toolchain AS timescaledb-build
ARG GITHUB_REPO=timescale/timescaledb
# the from-source builds put this in the telemetry, like the builder stage does
ARG INSTALL_METHOD=docker-ha
ARG EXT_VERSION
ARG EXT_PG
COPY --chown=postgres:postgres build_scripts/versions.yaml /build/scripts/
USER root
RUN /build/scripts/install_extensions timescaledb "${EXT_VERSION}" "${EXT_PG}"
RUN mkdir /build/out; /build/scripts/install_extensions pack timescaledb "${EXT_VERSION}" "${EXT_PG}" /build/out/extension.tar.gz

FROM scratch AS timescaledb-artifact
COPY --from=timescaledb-build /build/out/ /

FROM toolchain AS toolkit-build
ARG RUST_RELEASE=release
ARG EXT_VERSION
ARG EXT_PG
COPY --chown=postgres:postgres build_scripts/versions.yaml /build/scripts/
USER postgres
RUN /build/scripts/install_extensions toolkit "${EXT_VERSION}" "${EXT_PG}"
RUN mkdir /build/out; /build/scripts/install_extensions pack toolkit "${EXT_VERSION}" "${EXT_PG}" /build/out/extension.tar.gz

FROM scratch AS toolkit-artifact
COPY --from=toolkit-build /build/out/ /


# The base stage adds the tools and the extensions that the tarballs do not
# need. Their version pins are in pins.mk, which is not in the tarball hash.
FROM toolchain AS base

# Build args do not cross a FROM. This stage reads this again, with the same default.
ARG PG_VERSIONS="18 17 16 15"

# pgbackrest-exporter
# The sha256 values are for this version. Change the version and the values together.
# renovate: datasource=github-releases depName=woblerr/pgbackrest_exporter extractVersion=^v(?<version>.*)$
ARG PGBACKREST_EXPORTER_VERSION="0.18.0"
RUN arch="$(arch)"; [ "$arch" = aarch64 ] && arch=arm64; pkg="pgbackrest_exporter_${PGBACKREST_EXPORTER_VERSION}_linux_${arch}"; \
    case "$(dpkg --print-architecture)" in \
        amd64) sha256='2a7f4b2c29c4b6123c4f6f394c5a0933288f898595351243c2c21510d30cdf49' ;; \
        arm64) sha256='92b3f61de59225c845f977908827acd4134a79e8f5f21ebe858ee12ea1c30b0d' ;; \
        *) echo >&2 "no pgbackrest_exporter sha256 for $(dpkg --print-architecture)"; exit 1 ;; \
    esac; \
    curl --silent \
        --show-error \
        --fail \
        --retry 5 \
        --retry-connrefused \
        --retry-all-errors \
        --location \
        --output /tmp/pkg.deb \
        "https://github.com/woblerr/pgbackrest_exporter/releases/download/v${PGBACKREST_EXPORTER_VERSION}/${pkg}.deb"; \
    echo "${sha256}  /tmp/pkg.deb" | sha256sum -c -; \
    cd /tmp; \
    dpkg -i ./pkg.deb; \
    rm -rfv /tmp/pkg.deb

# pgbouncer-exporter
# The sha256 values are for this version. Change the version and the values together.
# renovate: datasource=github-releases depName=prometheus-community/pgbouncer_exporter extractVersion=^v(?<version>.*)$
ARG PGBOUNCER_EXPORTER_VERSION="0.9.0"
RUN pkg="pgbouncer_exporter-${PGBOUNCER_EXPORTER_VERSION}.linux-$(dpkg --print-architecture)"; \
    case "$(dpkg --print-architecture)" in \
        amd64) sha256='405a9eaf1576d262c933dc3d325444c87adc2aefca3d61cc523ce179f81dc9dd' ;; \
        arm64) sha256='bf6dd0bf9322eb4769017fa0c9f1a7e8d3667c42d0c752cf2244883d876c2ffb' ;; \
        *) echo >&2 "no pgbouncer_exporter sha256 for $(dpkg --print-architecture)"; exit 1 ;; \
    esac; \
    curl --silent \
        --show-error \
        --fail \
        --retry 5 \
        --retry-connrefused \
        --retry-all-errors \
        --location \
        --output /tmp/pkg.tgz \
        "https://github.com/prometheus-community/pgbouncer_exporter/releases/download/v${PGBOUNCER_EXPORTER_VERSION}/${pkg}.tar.gz"; \
    echo "${sha256}  /tmp/pkg.tgz" | sha256sum -c -; \
    cd /tmp; \
    tar xvzf /tmp/pkg.tgz "$pkg"/pgbouncer_exporter; \
    mv -v /tmp/"$pkg"/pgbouncer_exporter /usr/local/bin/pgbouncer_exporter; \
    rm -rfv /tmp/pkg.tgz /tmp/"$pkg"

ARG POSTGIS_VERSIONS="3"
RUN if [ -n "${POSTGIS_VERSIONS}" ]; then \
        for postgisv in ${POSTGIS_VERSIONS}; do \
            for pg in ${PG_VERSIONS}; do \
                apt-get install -y postgresql-${pg}-postgis-${postgisv} postgresql-${pg}-postgis-${postgisv}-dbgsym; \
            done; \
        done; \
    fi

# Add a couple 3rd party extension managers to make extension additions easier
RUN apt-get install -y pgxnclient

# pgxnclient checks the PGXN zip only against a sha1 from the same server, so the build checks
# the zip against this sha256 first. A version change needs the sha256 of the new zip.
# The URL uses api.pgxn.org, the host of pgxnclient, so the Harden-Runner baseline already has it.
RUN version=1.7.0; \
    sha256='ad625b38e8495022c509c198e51378478d8c088c0bbb0c299c2ca68423a24ee7'; \
    zip="/tmp/pg_uuidv7-${version}.zip"; \
    curl -fsSL --retry 5 --retry-connrefused --retry-all-errors -o "$zip" "https://api.pgxn.org/dist/pg_uuidv7/${version}/pg_uuidv7-${version}.zip"; \
    echo "${sha256}  ${zip}" | sha256sum -c -; \
    for pg in ${PG_VERSIONS}; do \
        PATH="/usr/lib/postgresql/${pg}/bin:$PATH" pgxnclient install --pg_config "/usr/lib/postgresql/${pg}/bin/pg_config" "$zip"; \
    done; \
    rm -f "$zip"

# The pgvecto.rs and VectorChord steps install a .deb only when this file has exactly one
# sha256 line for its file name. A version change needs new lines in the file.
COPY checksums/tensorchord.sha256 /build/checksums/tensorchord.sha256

# the strip command is due to the vectors.so size: 450mb before stripping, 12mb after
ARG PGVECTO_RS
RUN check_deb() { \
        local line; \
        line="$(awk -v f="$(basename "$1")" '$2 == f' /build/checksums/tensorchord.sha256)"; \
        [ "$(printf '%s\n' "$line" | grep -c .)" -eq 1 ] || { echo >&2 "need exactly one sha256 line for $(basename "$1")"; return 1; }; \
        (cd "$(dirname "$1")" && printf '%s\n' "$line" | sha256sum -c -); \
    }; \
    if [ -n "${PGVECTO_RS}" ]; then \
        for pg in ${PG_VERSIONS}; do \
            # Vecto.rs only support PostgreSQL 14..17
            if [[ $pg -ge 14 && $pg -lt 18 ]]; then \
                deb="$(mktemp -d)/vectors-pg${pg}_${PGVECTO_RS}_$(dpkg --print-architecture).deb"; \
                curl --silent \
                    --show-error \
                    --fail \
                    --retry 5 \
                    --retry-connrefused \
                    --retry-all-errors \
                    --location \
                    --output "$deb" \
                    "https://github.com/tensorchord/pgvecto.rs/releases/download/v${PGVECTO_RS}/$(basename "$deb")" && \
                check_deb "$deb" && \
                dpkg -i "$deb" && \
                rm -rfv "$(dirname "$deb")" && \
                strip --strip-unneeded "/usr/lib/postgresql/${pg}/lib/vectors.so" || exit 1; \
            fi \
        done; \
    fi

# VectorChord (vchord) is a PostgreSQL extension designed for scalable, high-performance, and disk-efficient vector similarity search. It's the successor of pgvecto.rs
ARG VECTORCHORD
RUN set -ex; \
    check_deb() { \
        local line; \
        line="$(awk -v f="$(basename "$1")" '$2 == f' /build/checksums/tensorchord.sha256)"; \
        [ "$(printf '%s\n' "$line" | grep -c .)" -eq 1 ] || { echo >&2 "need exactly one sha256 line for $(basename "$1")"; return 1; }; \
        (cd "$(dirname "$1")" && printf '%s\n' "$line" | sha256sum -c -); \
    }; \
    if [ -n "${VECTORCHORD}" ]; then \
        for pg in ${PG_VERSIONS}; do \
            deb="$(mktemp -d)/postgresql-${pg}-vchord_${VECTORCHORD}-1_$(dpkg --print-architecture).deb"; \
            curl --silent \
                --show-error \
                --fail \
                --retry 5 \
                --retry-connrefused \
                --retry-all-errors \
                --location \
                --output "$deb" \
                "https://github.com/tensorchord/VectorChord/releases/download/${VECTORCHORD}/$(basename "$deb")" && \
            check_deb "$deb" && \
            dpkg -i "$deb" && \
            rm -rfv "$(dirname "$deb")" && \
            # 93MB before stripping, 3.5MB after
            strip --strip-unneeded "/usr/lib/postgresql/${pg}/lib/vchord.so" || exit 1; \
        done; \
    fi

# Some Patroni prerequisites
# This need to be done after the PostgreSQL packages have been installed,
# to ensure we have the preferred libpq installations etc.
RUN apt-get install -y python3-etcd python3-requests python3-pystache python3-kubernetes python3-pysyncobj patroni

# Barman cloud
# Required for CloudNativePG compatibility
RUN pip3 install --no-cache-dir 'barman[cloud,azure,snappy,google]'

RUN apt-get install -y timescaledb-tools

## Entrypoints as they are from the Timescale image and its default upstream repositories.
## This ensures the default interface (entrypoint) equals the one of the github.com/timescale/timescaledb-docker one,
## which allows this Docker Image to be a drop-in replacement for those Docker Images.
# The ref is a commit SHA, so a push to timescaledb-docker cannot change this image.
# The HEAD check also stops a branch or tag that has the same name as the SHA.
# renovate-branch: datasource=git-refs depName=timescale/timescaledb-docker packageName=https://github.com/timescale/timescaledb-docker branch=main
ARG GITHUB_TIMESCALEDB_DOCKER_REF=bf86167470ea968e678ab1f01135acca300dacf2
ARG GITHUB_DOCKERLIB_POSTGRES_REF=master

RUN [[ "${GITHUB_TIMESCALEDB_DOCKER_REF}" =~ ^[0-9a-f]{40}$ ]] || { echo >&2 "GITHUB_TIMESCALEDB_DOCKER_REF must be a commit SHA, not '${GITHUB_TIMESCALEDB_DOCKER_REF}'"; exit 1; }; \
    cd /build; \
    git clone https://github.com/timescale/timescaledb-docker; \
    cd timescaledb-docker; \
    git checkout ${GITHUB_TIMESCALEDB_DOCKER_REF}; \
    [ "$(git rev-parse HEAD)" = "${GITHUB_TIMESCALEDB_DOCKER_REF}" ] || { echo >&2 "timescaledb-docker HEAD is not ${GITHUB_TIMESCALEDB_DOCKER_REF}"; exit 1; }; \
    cp -a docker-entrypoint-initdb.d /docker-entrypoint-initdb.d/; \
    ln -s /usr/bin/timescaledb-tune /usr/local/bin/timescaledb-tune

# Add custom entrypoint to install timescaledb_toolkit
COPY scripts/010_install_timescaledb_toolkit.sh /docker-entrypoint-initdb.d/

COPY docker-entrypoint.sh /usr/local/bin/docker-entrypoint.sh
RUN chmod +x /usr/local/bin/docker-entrypoint.sh; \
    ln -s /usr/local/bin/docker-entrypoint.sh /docker-entrypoint.sh

# The packages above added directories. See the toolchain stage for the reason.
RUN /build/scripts/extension_dirs.sh ${PG_VERSIONS}

USER postgres

ENV MAKEFLAGS=-j4

# pg_stat_monitor is a Query Performance Monitoring tool for PostgreSQL
# https://github.com/percona/pg_stat_monitor
# This clone and the two below must check out the commit that pins.mk pins for the tag.
# So an upstream tag that moves stops the build.
ARG PG_STAT_MONITOR
ARG PG_STAT_MONITOR_SHA
RUN if [ -n "${PG_STAT_MONITOR}"  ]; then \
        git clone https://github.com/percona/pg_stat_monitor /build/pg_stat_monitor; \
        cd /build/pg_stat_monitor; \
        git checkout "${PG_STAT_MONITOR}"; \
        [ "$(git rev-parse HEAD)" = "${PG_STAT_MONITOR_SHA:-}" ] || { echo >&2 "pg_stat_monitor ${PG_STAT_MONITOR} is not commit '${PG_STAT_MONITOR_SHA:-}'"; exit 1; }; \
        git reset HEAD --hard; \
        for pg in ${PG_VERSIONS}; do \
            [ "$pg" -gt 17 ] && continue; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make USE_PGXS=1 clean; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make USE_PGXS=1 all; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make USE_PGXS=1 install; \
        done; \
    fi

# pg_auth_mon is an extension to monitor authentication attempts
# It is also useful to determine whether the DB is actively used
# https://github.com/RafiaSabih/pg_auth_mon
ARG PG_AUTH_MON
ARG PG_AUTH_MON_SHA
RUN if [ -n "${PG_AUTH_MON}" ]; then \
        git clone https://github.com/RafiaSabih/pg_auth_mon /build/pg_auth_mon; \
        cd /build/pg_auth_mon; \
        git checkout "${PG_AUTH_MON}"; \
        [ "$(git rev-parse HEAD)" = "${PG_AUTH_MON_SHA:-}" ] || { echo >&2 "pg_auth_mon ${PG_AUTH_MON} is not commit '${PG_AUTH_MON_SHA:-}'"; exit 1; }; \
        for pg in ${PG_VERSIONS}; do \
            git reset HEAD --hard; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make clean; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make install; \
        done; \
    fi

# logerrors is an extension to count the number of errors logged by postgrs, grouped by the error codes
# https://github.com/munakoiso/logerrors
ARG PG_LOGERRORS
ARG PG_LOGERRORS_SHA
RUN if [ -n "${PG_LOGERRORS}" ]; then \
        git clone https://github.com/munakoiso/logerrors /build/logerrors; \
        cd /build/logerrors; \
        git checkout "${PG_LOGERRORS}"; \
        [ "$(git rev-parse HEAD)" = "${PG_LOGERRORS_SHA:-}" ] || { echo >&2 "logerrors ${PG_LOGERRORS} is not commit '${PG_LOGERRORS_SHA:-}'"; exit 1; }; \
        for pg in ${PG_VERSIONS}; do \
            git reset HEAD --hard; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make clean; \
            PATH="/usr/lib/postgresql/${pg}/bin:${PATH}" make install; \
        done; \
    fi


FROM base AS builder

# Build args do not cross a FROM. This stage reads this again.
ARG PG_VERSIONS

# INSTALL_METHOD will show up in the telemetry, which makes it easier to identify these installations
ARG INSTALL_METHOD=docker-ha
ARG OSS_ONLY

# RUST_RELEASE for some packages passes this to --profile
ARG RUST_RELEASE=release

# versions.yaml is needed from here on.
COPY --chown=postgres:postgres build_scripts/versions.yaml /build/scripts/

USER postgres

# The tarballs in build_artifacts/<arch>/ come from `make extension-artifacts`. A
# version without a tarball installs from a deb or builds from source here.
ARG TOOLKIT_VERSIONS
RUN --mount=type=bind,source=build_artifacts,target=/build/artifacts \
    /build/scripts/install_extensions toolkit

USER root

ARG ALLOW_ADDING_EXTENSIONS=true
ARG GITHUB_REPO=timescale/timescaledb
ARG TIMESCALEDB_VERSIONS
RUN --mount=type=bind,source=build_artifacts,target=/build/artifacts \
    /build/scripts/install_extensions timescaledb

USER postgres

ARG PGVECTORSCALE_VERSIONS
RUN OSS_ONLY="${OSS_ONLY}" \
    RUST_RELEASE="${RUST_RELEASE}" \
    PGVECTORSCALE_VERSIONS="${PGVECTORSCALE_VERSIONS}" \
    /build/scripts/install_extensions pgvectorscale

ARG PG_TEXTSEARCH_VERSION
RUN PG_TEXTSEARCH_VERSION="${PG_TEXTSEARCH_VERSION}" \
    /build/scripts/install_extensions pg_textsearch

ARG PG_VECTORSEARCH_VERSION
RUN PG_VECTORSEARCH_VERSION="${PG_VECTORSEARCH_VERSION}" \
    /build/scripts/install_extensions pg_vectorsearch

USER root

# shared_preload_libraries is set after all installs: `cargo pgrx init` runs initdb,
# which fails when a preloaded library is not installed yet.
RUN for file in $(find /usr/share/postgresql -name 'postgresql.conf.sample'); do \
        # We want timescaledb to be loaded in this image by every created cluster
        sed -r -i "s/[#]*\s*(shared_preload_libraries)\s*=\s*'(.*)'/\1 = 'timescaledb,\2'/;s/,'/'/" $file \
        # We need to listen on all interfaces, otherwise PostgreSQL is not accessible
        && echo "listen_addresses = '*'" >> $file; \
    done

# pg_textsearch requires shared_preload_libraries (pg17+ only)
RUN for file in $(find /usr/share/postgresql -name 'postgresql.conf.sample'); do \
        pgver="$(basename "$(dirname "$file")")"; \
        if [ "$pgver" -ge 17 ] 2>/dev/null; then \
            sed -r -i "s/(shared_preload_libraries\s*=\s*'[^']*)/\1,pg_textsearch/" "$file"; \
        fi; \
    done

# All the tools that were built in the previous steps have their ownership set to postgres
# to allow mutability. To allow one to build this image with the default privileges (owned by root)
# one can set the ALLOW_ADDING_EXTENSIONS argument to anything but "true".
ARG ALLOW_ADDING_EXTENSIONS=true
RUN if [ "${ALLOW_ADDING_EXTENSIONS}" != "true" ]; then \
        for pg in ${PG_VERSIONS}; do \
            for dir in /usr/share/doc "$(/usr/lib/postgresql/${pg}/bin/pg_config --sharedir)/extension" "$(/usr/lib/postgresql/${pg}/bin/pg_config --pkglibdir)" "$(/usr/lib/postgresql/${pg}/bin/pg_config --bindir)"; do \
                chown -R root:root "{dir}"; \
            done; \
        done; \
    fi

RUN apt-get clean

ARG PG_MAJOR
ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["postgres"]

## TimescaleDB entrypoints and configuration scripts
## Within a k8s context, we expect the ENTRYPOINT/CMD to always be explicitly specified
COPY timescaledb_entrypoint.sh /
## Backwards compatibility, some older deployments use patroni_entrypoint.sh
RUN ln -s /timescaledb_entrypoint.sh /patroni_entrypoint.sh
COPY pgbackrest_entrypoint.sh /
## Some patroni callbacks are configured by default by the operator.
COPY scripts /scripts/

## The mount being used by the Zalando postgres-operator is /home/postgres/pgdata
## for Patroni to do it's work it will sometimes move an old/invalid data directory
## inside the parent directory; therefore we need a subdirectory inside the mount

ENV PGROOT=/home/postgres \
    PGDATA=/home/postgres/pgdata/data \
    PGLOG=/home/postgres/pg_log \
    PGSOCKET=/home/postgres/pgdata \
    BACKUPROOT=/home/postgres/pgdata/backup \
    PGBACKREST_CONFIG=/home/postgres/pgdata/backup/pgbackrest.conf \
    PGBACKREST_STANZA=poddb \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:${PATH} \
    LC_ALL=C.UTF-8 \
    LANG=C.UTF-8 \
    PAGER=""

## The Zalando postgres-operator has strong opinions about the HOME directory of postgres,
## whereas we do not. Make the operator happy then
RUN usermod postgres --home "${PGROOT}" --move-home

## The /etc/supervisor/conf.d directory is a very Spilo (Zalando postgres-operator) oriented directory.
## However, to make things work the user postgres currently needs to have write access to this directory
## The /var/lib/postgresql/data is used as PGDATA by alpine/bitnami, which makes it useful to have it be owned by Postgres
RUN install -o postgres -g postgres -m 0750 -d "${PGROOT}" "${PGLOG}" "${PGDATA}" "${BACKUPROOT}" /etc/supervisor/conf.d /scripts /var/lib/postgresql

## Making sure that pgbackrest is pointing to the right file
RUN rm /etc/pgbackrest.conf && ln -s "${PGBACKREST_CONFIG}" /etc/pgbackrest.conf

## Some configurations allow daily csv files, with foreign data wrappers pointing to the files.
## to make this work nicely, they need to exist though
RUN for i in $(seq 0 7); do touch "${PGLOG}/postgresql-$i.log" "${PGLOG}/postgresql-$i.csv"; done

## Fix permissions
RUN set -e; \
    chown -R postgres:postgres "${PGLOG}" "${PGROOT}" "${PGDATA}" /var/run/postgresql/; \
    chown -R postgres:postgres /var/log/pgbackrest/ /var/lib/pgbackrest /var/spool/pgbackrest; \
    chmod -x /usr/lib/postgresql/*/lib/*.so; \
    chmod 1777 /var/run/postgresql; \
    chmod 755 "${PGROOT}"

# Build args do not cross a FROM. This stage reads these again.
ARG DOCKER_FROM
ARG POSTGIS_VERSIONS
ARG PG_AUTH_MON
ARG PG_STAT_MONITOR
ARG PG_LOGERRORS
ARG PGVECTO_RS
ARG VECTORCHORD
ARG PGBOUNCER_EXPORTER_VERSION
ARG PGBACKREST_EXPORTER_VERSION
ARG BUILDER_URL
ARG RELEASE_URL
# passed by the Makefile: a cached step would keep an old $(date)
ARG BUILD_DATE
RUN /build/scripts/install_extensions versions > /.image_config; \
    echo "OSS_ONLY=\"$OSS_ONLY\"" >> /.image_config; \
    echo "PG_LOGERRORS=\"${PG_LOGERRORS}\"" >> /.image_config; \
    echo "PG_STAT_MONITOR=\"${PG_STAT_MONITOR}\"" >> /.image_config; \
    echo "PGVECTO_RS=\"${PGVECTO_RS}\"" >> /.image_config; \
    echo "VECTORCHORD=\"${VECTORCHORD}\"" >> /.image_config; \
    echo "POSTGIS_VERSIONS=\"${POSTGIS_VERSIONS}\"" >> /.image_config; \
    echo "PG_AUTH_MON=\"${PG_AUTH_MON}\"" >> /.image_config; \
    echo "PGBOUNCER_EXPORTER_VERSION=\"${PGBOUNCER_EXPORTER_VERSION}\"" >> /.image_config; \
    echo "PGBACKREST_EXPORTER_VERSION=\"${PGBACKREST_EXPORTER_VERSION}\"" >> /.image_config; \
    echo "PGVECTORSCALE_VERSIONS=\"${PGVECTORSCALE_VERSIONS}\"" >> /.image_config; \
    echo "PG_TEXTSEARCH_VERSION=\"${PG_TEXTSEARCH_VERSION}\"" >> /.image_config; \
    echo "PG_VECTORSEARCH_VERSION=\"${PG_VECTORSEARCH_VERSION}\"" >> /.image_config; \
    echo "PG_MAJOR=\"${PG_MAJOR}\"" >> /.image_config; \
    echo "PG_VERSIONS=\"${PG_VERSIONS}\"" >> /.image_config; \
    echo "FROM=\"${DOCKER_FROM}\"" >> /.image_config; \
    echo "RELEASE_URL=\"${RELEASE_URL}\"" >> /.image_config; \
    echo "BUILDER_URL=\"${BUILDER_URL}\"" >> /.image_config; \
    echo "BUILD_DATE=\"${BUILD_DATE:-$(date -Iseconds)}\"" >> /.image_config



WORKDIR /home/postgres
EXPOSE 5432 8008 8081
USER postgres

# This is run during the image build process so that the build will fail and the results won't be pushed
# to the registry if there's a problem. It's run independently during CI so the output can be used in the GH summary
# so you don't have to trawl through the huge amount of logs to find the output.
COPY --chown=postgres:postgres cicd /cicd/
RUN /cicd/install_checks -v

FROM builder AS trimmed

USER root

ENV BUILD_PACKAGES="binutils cmake devscripts equivs gcc git gpg gpg-agent libc-dev libc6-dev libkrb5-dev libperl-dev libssl-dev lsb-release make patchutils python2-dev python3-dev wget libsodium-dev"

RUN set -ex; \
    apt-get purge -y ${BUILD_PACKAGES}; \
    apt-get autoremove -y; \
    apt-get clean; \
    rm -rf /var/lib/apt/lists/* \
            /var/cache/debconf/* \
            /usr/share/doc \
            /usr/share/man \
            /usr/share/locale/?? \
            /usr/share/locale/??_?? \
            /home/postgres/.pgx \
            /home/postgres/.cache \
            /build/ \
            /usr/local/rustup \
            /usr/local/cargo \
            /cicd; \
    find /var/log -type f -exec truncate --size 0 {} \;

USER postgres


## Create a smaller Docker image from the builder image
FROM scratch AS release
COPY --from=trimmed / /

ARG PG_MAJOR

ENV PGROOT=/home/postgres \
    PGDATA=/home/postgres/pgdata/data \
    PGLOG=/home/postgres/pg_log \
    PGSOCKET=/home/postgres/pgdata \
    BACKUPROOT=/home/postgres/pgdata/backup \
    PGBACKREST_CONFIG=/home/postgres/pgdata/backup/pgbackrest.conf \
    PGBACKREST_STANZA=poddb \
    PATH=/usr/lib/postgresql/${PG_MAJOR}/bin:${PATH} \
    LC_ALL=C.UTF-8 \
    LANG=C.UTF-8 \
    PAGER=""

# https://github.com/docker-library/postgres/commit/bfc5d81c8f5647c690f452dc558e64fddb1802f6
# We set the default STOPSIGNAL to SIGINT, which corresponds to what PostgreSQL
# calls "Fast Shutdown mode" wherein new connections are disallowed and any
# in-progress transactions are aborted, allowing PostgreSQL to stop cleanly and
# flush tables to disk, which is the best compromise available to avoid data
# corruption.
#
# Users who know their applications do not keep open long-lived idle connections
# may way to use a value of SIGTERM instead, which corresponds to "Smart
# Shutdown mode" in which any existing sessions are allowed to finish and the
# server stops when all sessions are terminated.
#
# See https://www.postgresql.org/docs/17/server-shutdown.html for more details
# about available PostgreSQL server shutdown signals.
#
# See also https://www.postgresql.org/docs/17/server-start.html for further
# justification of this as the default value, namely that the example (and
# shipped) systemd service files use the "Fast Shutdown mode" for service
# termination.
#
STOPSIGNAL SIGINT
#
# An additional setting that is recommended for all users regardless of this
# value is the runtime "--stop-timeout" (or your orchestrator/runtime's
# equivalent) for controlling how long to wait between sending the defined
# STOPSIGNAL and sending SIGKILL (which is likely to cause data corruption).
#
# The default in most runtimes (such as Docker) is 10 seconds, and the
# documentation at https://www.postgresql.org/docs/17/server-start.html notes
# that even 90 seconds may not be long enough in many instances.

WORKDIR /home/postgres
EXPOSE 5432 8008 8081
USER postgres

ENTRYPOINT ["/docker-entrypoint.sh"]
CMD ["postgres"]
