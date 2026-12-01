#!/bin/bash

# these are the functions that perform the actual installations/builds of the extensions

get_package_suffix() {
  local distro="${DISTRO:-}"
  local version="${DISTRO_VERSION:-}"

  case "${distro}:${version}" in
    ubuntu:jammy) echo "~ubuntu22.04" ;;
    ubuntu:noble) echo "~ubuntu24.04" ;;
    *)
      echo "Unsupported distribution: ${distro} ${version}" >&2
      return 1
      ;;
  esac
}

construct_package_name() {
    local pg_version=$1
    local ts_version=$2
    local package_suffix=$3
    local oss_only="${OSS_ONLY:-}"
    local arch="${ARCH:-}"
    
    if [ "${oss_only}" = true ]; then
        # example: timescaledb-2-oss-postgresql-18=2.23.0~ubuntu24.04-1801
        echo "timescaledb-2-oss-postgresql-${pg_version}=${ts_version}${package_suffix}"
    else
        # example: timescaledb-2-2.23.0-postgresql-18=2.23.0~ubuntu24.04-1801
        echo "timescaledb-2-${ts_version}-postgresql-${pg_version}=${ts_version}${package_suffix}"
    fi
}

construct_loader_package_name() {
    local pg_version=$1
    local ts_version=$2
    local package_suffix=$3

    # example: timescaledb-2-loader-postgresql-18=2.23.0~ubuntu24.04-1801
    echo "timescaledb-2-loader-postgresql-${pg_version}=${ts_version}${package_suffix}"
}

# runs once per process: the apt index does not change between the installs
ensure_packagecloud_repo() {
    [ -n "$PACKAGECLOUD_REPO_READY" ] && return 0
    PACKAGECLOUD_REPO_READY=true
    if apt-cache policy | grep -qi "packagecloud.io/timescale/timescaledb"; then
        log "timescale packagecloud repository already configured, skipping re-add."
        apt-get update -y
        return 0
    fi

    log "configuring Timescale packagecloud repository..."
    curl -fsSL https://packagecloud.io/timescale/timescaledb/gpgkey | gpg --dearmor > /etc/apt/keyrings/timescale_timescaledb-archive-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/timescale_timescaledb-archive-keyring.gpg] https://packagecloud.io/timescale/timescaledb/ubuntu \
        $(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}") main" \
        > /etc/apt/sources.list.d/timescale_timescaledb.list
    apt-get update -y
}

install_timescaledb_for_pg_version() {
    local pg_version=$1
    local ts_version=$2
    local pg_full_suffix=$3
    local os_suffix
    local suffix
    local package_suffix
    local loader_package
    local main_package
    local candidate
    local -a suffixes=()

    os_suffix="$(get_package_suffix)"

    # Try the pinned PG minor first, then walk back through preceding minors.
    # Two reasons a single step back is not enough: packages for a new PG minor
    # are published some time after the minor itself, and an older timescaledb
    # version is only ever built against the minor that was current when it was
    # released, so it can sit several minors behind the pin.
    #
    # Minors upstream never shipped are stepped over, since they would be tried
    # and always miss. PostgreSQL 18.5 "was not shipped due to a regression",
    # which makes 18.4 the real predecessor of 18.6:
    # https://www.postgresql.org/about/news/postgresql-186-1711-1615-1519-1424-and-19-beta-3-released-3365/
    local -r skipped_minors=" 1805 "
    local -r fallback_depth=3

    candidate="${pg_full_suffix}"
    while [ "${#suffixes[@]}" -lt "${fallback_depth}" ]; do
        if [[ "${skipped_minors}" != *" ${candidate} "* ]]; then
            suffixes+=("${candidate}")
        fi
        candidate=$((candidate - 1))
    done

    for suffix in "${suffixes[@]}"; do
        package_suffix="${os_suffix}-${suffix}"
        loader_package=$(construct_loader_package_name "${pg_version}" "${ts_version}" "${package_suffix}")
        main_package=$(construct_package_name "${pg_version}" "${ts_version}" "${package_suffix}")

        log "loader package: ${loader_package}"
        log "main package: ${main_package}"

        if apt-get install "${loader_package}" "${main_package}" -y 2>/dev/null; then
            log "successfully installed TimescaleDB ${ts_version} for PostgreSQL ${pg_version}"
            return 0
        fi

        log "packages with suffix ${suffix} unavailable, trying previous minor..."
    done

    error "failed to install TimescaleDB ${ts_version} for PostgreSQL ${pg_version}"
    return 1
}

# 18.1 -> 1801
# 18.10 -> 1810
format_pg_major_minor_version() {
    local pg_version=$1
    local major="${pg_version%%.*}"
    local minor="${pg_version#*.}"
    echo $((major * 100 + minor))
}

# Run a command as nobody if this shell is root, so that tar never reads a
# tarball with root rights. As postgres, the command runs as postgres.
run_unprivileged() {
    if [ "$(id -u)" -eq 0 ]; then
        setpriv --reuid=nobody --regid=nogroup --clear-groups -- "$@"
    else
        "$@"
    fi
}

# Unpack $1-$2 for pg$3 from a tarball of `make extension-artifacts`, mounted by
# the Dockerfile. Returns 1 when there is no tarball. A tarball that does not
# unpack fails the build: a fallback install would hide a corrupt object in S3.
# The tarball must match its .sha256 file, and must hold only regular files
# with the names that `install_extensions pack` gives, in the lib and extension
# directories of pg$3. Each file gets mode 644 and the user of this shell as
# owner, as with the deb packages and the source builds.
# The callers run this in a condition, where set -e does not apply, so each
# step checks its own result.
unpack_artifact() {
    local pkg="$1" version="$2" pg="$3" arch="$ARCH" artifact want="" got name allowed list line work stage file
    [ "$arch" = aarch64 ] && arch=arm64
    artifact="/build/artifacts/$arch/$pkg-$version-pg$pg.tar.gz"
    [ -e "$artifact" ] || return 1
    [ "$DRYRUN" = true ] && { log "would unpack $artifact"; return 0; }

    if [ -f "$artifact.sha256" ]; then
        read -r want _ < "$artifact.sha256" || true
    fi
    if [[ ! "$want" =~ ^[0-9a-f]{64}$ ]]; then
        error "no sha256 for $artifact: remove it, or make it again with \`make extension-artifacts\`"
        exit 1
    fi
    if ! got="$(sha256sum < "$artifact")" || [ "${got%% *}" != "$want" ]; then
        error "$artifact does not match its sha256 $want"
        exit 1
    fi

    case "$pkg" in
    timescaledb) name='timescaledb[-.][A-Za-z0-9._-]*';;
    toolkit) name='timescaledb_toolkit[A-Za-z0-9._-]*';;
    *) error "no file names known for $pkg"; exit 1;;
    esac
    allowed="^usr/(lib/postgresql/$pg/lib|share/postgresql/$pg/extension)/$name\$"

    # GNU tar escapes control characters in names, so each entry is one line.
    if ! list="$(run_unprivileged tar --quoting-style=escape -tvzf "$artifact")"; then
        error "failed listing $artifact"
        exit 1
    fi
    while IFS= read -r line; do
        if [[ "$line" != -* ]]; then
            error "$artifact has an entry that is not a regular file: $line"
            exit 1
        fi
    done <<< "$list"
    if ! list="$(run_unprivileged tar --quoting-style=escape -tzf "$artifact")"; then
        error "failed listing $artifact"
        exit 1
    fi
    while IFS= read -r line; do
        if [[ ! "$line" =~ $allowed ]]; then
            error "$artifact has an entry that is not a file of $pkg for pg$pg: $line"
            exit 1
        fi
    done <<< "$list"

    # tar writes only into $stage. The list of files goes into $work, which tar
    # cannot write when it runs as nobody.
    if ! work="$(mktemp -d)" || ! chmod 711 "$work" || ! mkdir "$work/stage" \
        || { [ "$(id -u)" -eq 0 ] && ! chown nobody:nogroup "$work/stage"; }; then
        error "failed making a directory to unpack $artifact"
        exit 1
    fi
    stage="$work/stage"
    if ! run_unprivileged tar --no-same-owner --no-same-permissions -xzf "$artifact" -C "$stage"; then
        error "failed unpacking $artifact"
        exit 1
    fi
    if ! list="$(find "$stage" -mindepth 1 ! -type f ! -type d -print -quit)" || [ -n "$list" ]; then
        error "$artifact unpacked an entry that is not a regular file"
        exit 1
    fi
    if ! find "$stage" -type f -print0 > "$work/files"; then
        error "failed listing the files unpacked from $artifact"
        exit 1
    fi
    while IFS= read -r -d '' file; do
        file="${file#"$stage"/}"
        if [[ ! "$file" =~ $allowed ]]; then
            error "$artifact unpacked $file, which is not a file of $pkg for pg$pg"
            exit 1
        fi
        if ! install -m 0644 "$stage/$file" "/$file"; then
            error "failed installing /$file from $artifact"
            exit 1
        fi
    done < "$work/files"
    rm -rf "$work"
    log "unpacked $artifact"
}

# $2: optional pg majors; the caller has checked support
install_timescaledb() {
    local version="$1" pg_list="$2" pg pkg=timescaledb unsupported_reason oss_only=""
    [ "$OSS_ONLY" = true ] && oss_only="-DAPACHE_ONLY=1"

    ARCH=$(dpkg --print-architecture)
    log "detected architecture: ${ARCH}"
    
    # map OS to packagecloud naming
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_ID="${ID}"
        OS_VERSION_CODENAME="${VERSION_CODENAME}"
    else
        error "cannot detect OS distribution"
        exit 1
    fi
    
    DISTRO="${OS_ID}"
    DISTRO_VERSION="${OS_VERSION_CODENAME}"

    for pg in ${pg_list:-$(available_pg_versions)}; do
        if [ -z "$pg_list" ]; then
            unsupported_reason="$(supported_timescaledb "$pg" "$version")"
            if [ -n "$unsupported_reason" ]; then
                log "$pkg-$version: $unsupported_reason"
                continue
            fi
        fi

        if [[ "$version" = main && "$pg" -lt 14 ]]; then
            log "$pkg-$version: unsupported for < pg14"
            continue
        fi

        pg_full_version=$("$SCRIPT_DIR/pg_version.sh" "${pg}")
        pg_full_suffix=$(format_pg_major_minor_version "${pg_full_version}")

        log "installing $pkg-$version for pg$pg"

        # The tarball carries timescaledb-tsl. APACHE_ONLY only leaves out the tsl
        # directory of the build, so an OSS_ONLY image removes the file, as the deb
        # path does.
        if unpack_artifact "$pkg" "$version" "$pg"; then
            if [ "$OSS_ONLY" = true ]; then
                log "removing timescaledb-tsl due to OSS_ONLY"
                rm -f /usr/lib/postgresql/"$pg"/lib/timescaledb-tsl-"$version".so
            fi
            continue
        fi

        [[ "$DRYRUN" = true ]] && continue

        # use deb packages only with timescaledb versions >= 2.24
        # skip deb install for branch names (main, feature/foo, etc.) and build from source instead
        if [[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+ ]] && [ "$(printf '%s\n' "$version" "2.24.0" | sort -V | tail -n1)" = "$version" ]; then
            log "installing deb package for $pkg-$version for pg$pg"

            # only the deb path needs the repository; a tarball build never touches apt
            ensure_packagecloud_repo
            install_timescaledb_for_pg_version "${pg}" "${version}" "${pg_full_suffix}"
            err=$?

            if [ $err -eq 0 ]; then
                log "installed $pkg-$version for pg$pg"
            else
                error "failed install $pkg-$version for pg$pg ($err)"
            fi

            if [ "$OSS_ONLY" = true ]; then
                log "removing timescaledb-tsl due to OSS_ONLY"
                rm -f /usr/lib/postgresql/"$pg"/lib/timescaledb-tsl-*
            fi
        else
            log "building $pkg-$version for pg$pg"

            PATH="/usr/lib/postgresql/$pg/bin:${ORIGINAL_PATH}"
            # Stop on a clone or checkout error. With continue, the build
            # passed and the image did not have this version.
            git_clone "https://github.com/${GITHUB_REPO}" "$pkg" || return
            git_checkout $pkg "$version" || return
            (
                set -e
                cd /build/$pkg

                # Set architecture-specific flags
                local cmake_c_flags=""
                # this part could use a more precise check, but most modern ARM CPUs already support
                # +crypto extensions, so in reality we can just rely on the architecture.
                if [ "$(uname -m)" = "aarch64" ] || [ "$(uname -m)" = "arm64" ]; then
                    cmake_c_flags="-DCMAKE_C_FLAGS=-march=armv8.2-a+crypto"
                fi

                ./bootstrap \
                    -DTAP_CHECKS=OFF \
                    -DWARNINGS_AS_ERRORS=off \
                    -DCMAKE_BUILD_TYPE=RelWithDebInfo \
                    -DREGRESS_CHECKS=OFF \
                    -DGENERATE_DOWNGRADE_SCRIPT=ON \
                    -DPROJECT_INSTALL_METHOD="${INSTALL_METHOD}" \
                    -DUSE_UMASH=1 \
                    ${cmake_c_flags} \
                    ${oss_only}

                cd build

                make

                make install

                if [ "$OSS_ONLY" = true ]; then
                    log "removing timescaledb-tsl due to OSS_ONLY"
                    rm -f /usr/lib/postgresql/"$pg"/lib/timescaledb-tsl-*
                fi
            )
            err=$?
            if [ $err -eq 0 ]; then
                log "installed $pkg-$version for pg$pg"
            else
                error "failed building $pkg-$version for pg$pg ($err)"
            fi
        fi
    done
}

# $3: optional pg majors; the caller has checked support
install_toolkit() {
    local rust_release cargo_pgrx_version="$1" version="$2" pg_list="$3" pg pkg=toolkit dpkg deb_version unsupported_reason pgrx_cmd
    [ -n "$RUST_RELEASE" ] && rust_release=release || rust_release=debug
    pgrx_cmd="$(cargo_pgrx_cmd "$cargo_pgrx_version")"

    if [ "$OSS_ONLY" = true ]; then
        log "skipped toolkit-$version due to OSS_ONLY"
        return
    fi

    for pg in ${pg_list:-$(available_pg_versions)}; do
        if [ -z "$pg_list" ]; then
            unsupported_reason="$(supported_toolkit "$pg" "$version")"
            if [ -n "$unsupported_reason" ]; then
                log "$pkg-$version: $unsupported_reason"
                continue
            fi
        fi

        unpack_artifact "$pkg" "$version" "$pg" && continue

        read -rs dpkg deb_version <<< "$(find_deb "timescaledb-toolkit-postgresql-$pg" "$version")"
        if [[ -n "$dpkg" && -n "$deb_version" ]]; then
            [[ "$DRYRUN" = true ]] && { log "would install debian package $dpkg-$deb_version (cargo-$pgrx_cmd: $cargo_pgrx_version)"; continue; }
            if install_deb "$dpkg" "$deb_version"; then continue; fi
            log "failed installing $dpkg $deb_version"
        else
            log "couldn't find debian package for timescaleb-toolkit-postgresql-$pg $version"
        fi

        log "building $pkg-$version for pg$pg (cargo-$pgrx_cmd: $cargo_pgrx_version)"

        [ "$DRYRUN" = true ] && continue

        PATH="/usr/lib/postgresql/$pg/bin:${ORIGINAL_PATH}"
        # Stop on an error. With continue, the build passed and the image did
        # not have this version.
        cargo_pgrx_init "$cargo_pgrx_version" "$pg" || return
        git_clone https://github.com/timescale/timescaledb-toolkit.git $pkg || return
        git_checkout $pkg "$version" || return
        (
            cd /build/$pkg || exit 1
            CARGO_TARGET_DIR_NAME=target ./tools/build "-pg$pg" -profile "$rust_release" install || { echo "failed toolkit build for pg$pg, $pkg-$version"; exit 1; }
        )
        err=$?
        if [ $err -eq 0 ]; then
            log "installed $pkg-$version for pg$pg"
        else
            error "failed building $pkg-$version for pg$pg ($err)"
        fi
    done
    PATH="$ORIGINAL_PATH"
}

install_pgvectorscale() {
    local version="$1" pg pkg=pgvectorscale unsupported_reason arch_deb="$ARCH"
    if [ "$arch_deb" = aarch64 ]; then
        arch_deb=arm64
    fi

    for pg in $(available_pg_versions); do
        unsupported_reason="$(supported_pgvectorscale "$pg" "$version")"
        if [ -n "$unsupported_reason" ]; then
            log "$pkg-$version: $unsupported_reason"
            continue
        fi

        log "building $pkg-$version for pg$pg"

        [[ "$DRYRUN" = true ]] && continue

        (
            set -ex

            rm -rf /build/pgvectorscale
            mkdir /build/pgvectorscale
            cd /build/pgvectorscale

            curl --silent \
                 --fail \
                 --retry 5 \
                 --retry-connrefused \
                 --retry-all-errors \
                 --location \
                 --output artifact.zip \
                 "https://github.com/timescale/pgvectorscale/releases/download/$version/pgvectorscale-$version-pg${pg}-${arch_deb}.zip"

            unzip artifact.zip
            dpkg --install --log=/build/pgvectorscale/dpkg.log --admindir=/build/pgvectorscale/ --force-depends --force-not-root --force-overwrite pgvectorscale*"${arch_deb}".deb
        )
    done
}

install_pg_textsearch() {
    local version="${PG_TEXTSEARCH_VERSION}" pg pkg="pg_textsearch" arch="$ARCH"

    if [ -z "$version" ]; then
        log "PG_TEXTSEARCH_VERSION not set, skipping"
        return 0
    fi

    if [ "${arch}" = x86_64 ]; then
        arch="amd64"
    fi

    if [ "${arch}" = aarch64 ]; then
        arch="arm64"
    fi

    for pg in $(available_pg_versions); do
        # pg_textsearch supports PostgreSQL 17 and 18
        if [ "$pg" != "17" ] && [ "$pg" != "18" ]; then
            log "pg_textsearch-$version: skipping pg$pg (only pg17 and pg18 supported)"
            continue
        fi

        log "installing pg_textsearch-$version for pg$pg-$arch"

        [[ "$DRYRUN" = true ]] && continue

        (
            set -ex

            rm -rf /build/pg_textsearch
            mkdir -p /build/pg_textsearch
            cd /build/pg_textsearch

            artifact="pg-textsearch-${version}-pg${pg}-${arch}.zip"
            curl --silent \
                 --fail \
                 --retry 5 \
                 --retry-connrefused \
                 --retry-all-errors \
                 --location \
                 --output artifact.zip \
                 "https://github.com/timescale/pg_textsearch/releases/download/${version}/${artifact}"

            unzip artifact.zip
            dpkg --install --log=/build/pg_textsearch/dpkg.log --admindir=/build/pg_textsearch/ --force-depends --force-not-root --force-overwrite pg-textsearch*.deb
        )
        err=$?
        if [ $err -eq 0 ]; then
            log "installed pg_textsearch-$version for pg$pg-$arch"
        else
            error "failed installing pg_textsearch-$version for pg$pg-$arch"
            return 1
        fi
    done
}

install_pg_vectorsearch() {
    local version="${PG_VECTORSEARCH_VERSION}" relver pg src

    if [ -z "$version" ]; then
        log "PG_VECTORSEARCH_VERSION not set, skipping"
        return 0
    fi

    # Release tags are vX.Y.Z. The source tarball and the versioned
    # library (pg_vectorsearch-X.Y.Z.so) use the version without the v.
    relver="${version#v}"
    src="/build/pg_vectorsearch/pg_vectorsearch-${relver}"

    log "fetching pg_vectorsearch-$relver source"

    if [[ "$DRYRUN" != true ]]; then
        (
            set -ex

            rm -rf /build/pg_vectorsearch
            mkdir -p /build/pg_vectorsearch
            cd /build/pg_vectorsearch

            # set -e is off in this subshell (it is the left side of ||),
            # so a failed download must exit before tar runs.
            curl --silent \
                 --show-error \
                 --fail \
                 --retry 5 \
                 --retry-connrefused \
                 --retry-all-errors \
                 --location \
                 --output "pg_vectorsearch-${relver}.tar.gz" \
                 "https://github.com/timescale/pg_vectorsearch/releases/download/${version}/pg_vectorsearch-${relver}.tar.gz" \
                || exit 1

            tar xzf "pg_vectorsearch-${relver}.tar.gz"
        ) || {
            error "failed fetching pg_vectorsearch-$relver"
            return 1
        }
    fi

    for pg in $(available_pg_versions); do
        # pg_vectorsearch supports PostgreSQL 18+
        if [ "$pg" -lt 18 ]; then
            log "pg_vectorsearch-$version: skipping pg$pg (only pg18+ supported)"
            continue
        fi

        log "building pg_vectorsearch-$version for pg$pg"

        [[ "$DRYRUN" = true ]] && continue

        (
            set -ex

            cd "$src"
            # Do not link BLAS: an auto-detected library would be a
            # runtime dependency of the extension, and the trimmed
            # image does not keep it. postgresql=enabled fails setup
            # if this pg major has no server headers, instead of
            # skipping the extension.
            meson setup "build-pg${pg}" \
                --buildtype=release \
                -Dpostgresql=enabled \
                -Dpg_config="/usr/lib/postgresql/${pg}/bin/pg_config" \
                -Dtools=disabled \
                -Dblas=disabled \
                || exit 1
            meson install -C "build-pg${pg}"
        ) || {
            error "failed installing pg_vectorsearch-$version for pg$pg"
            return 1
        }
        log "installed pg_vectorsearch-$version for pg$pg"
    done

    rm -rf /build/pg_vectorsearch
}
