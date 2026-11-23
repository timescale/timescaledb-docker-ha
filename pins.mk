# The version pins of the tools and the extensions that the image build installs
# outside the extension tarballs. The Makefile includes this file.
# build_scripts/extension_inputs does not hash this file, so a new pin here does
# not rebuild the tarballs. Thus each variable here must be used only in the base
# stage of the Dockerfile or in a later stage, not in the toolchain stage or in
# the tarball stages.

# Additional PostgreSQL extensions we want to include with specific version/commit tags
PGVECTORSCALE_VERSIONS?=all
POSTGIS_VERSIONS?=3
# renovate-digest: datasource=github-tags depName=RafiaSabih/pg_auth_mon
PG_AUTH_MON?=v5.0
PG_AUTH_MON_SHA?=d1ca2c2a8349475f60cfde2d81f5f141d0f7c701
# renovate-digest: datasource=github-tags depName=percona/pg_stat_monitor
PG_STAT_MONITOR?=2.4.1
PG_STAT_MONITOR_SHA?=33eeadf2a4b7bfe9797fbd867d506a4c0cb176db
# renovate-digest: datasource=github-tags depName=munakoiso/logerrors
PG_LOGERRORS?=v2.1.6
PG_LOGERRORS_SHA?=7d2596e6e97fc277c0f2a18dc4b17d593c416fdc
PGVECTO_RS?=0.4.0
# renovate: datasource=github-releases depName=tensorchord/VectorChord
VECTORCHORD?=0.5.3
TIMESCALEDB_VERSIONS?=all
TOOLKIT_VERSIONS?=all
# renovate: datasource=github-releases depName=timescale/pg_textsearch
PG_TEXTSEARCH_VERSION?=v1.6.0
# renovate: datasource=github-releases depName=timescale/pg_vectorsearch
PG_VECTORSEARCH_VERSION?=v0.2.0
# The Dockerfile ARG defaults repeat these two pins, so Renovate updates both.
# renovate: datasource=github-releases depName=prometheus-community/pgbouncer_exporter extractVersion=^v(?<version>.*)$
PGBOUNCER_EXPORTER_VERSION?=0.9.0
# renovate: datasource=github-releases depName=woblerr/pgbackrest_exporter extractVersion=^v(?<version>.*)$
PGBACKREST_EXPORTER_VERSION?=0.18.0

# These parameters control which entrypoints we add to the scripts
GITHUB_DOCKERLIB_POSTGRES_REF=master
# The Dockerfile ARG default repeats this pin, so Renovate updates both.
# renovate-branch: datasource=git-refs depName=timescale/timescaledb-docker packageName=https://github.com/timescale/timescaledb-docker branch=main
GITHUB_TIMESCALEDB_DOCKER_REF=bf86167470ea968e678ab1f01135acca300dacf2
