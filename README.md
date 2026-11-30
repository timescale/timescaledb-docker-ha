# TimescaleDB Docker image for Kubernetes

This directory contains everything that allows us to create a Docker image with the following pieces of software:

- PostgreSQL
- Some PostgreSQL extensions, most notably PostGIS
- TimescaleDB, multiple versions
- pgBackRest
- scripts to make it all work in a Kubernetes Context

Currently, our base image is Ubuntu, as we require glibc 2.33+.

It's currently pushing the resulting images to: https://hub.docker.com/r/timescale/timescaledb-ha

## Build images

To build an image, run the following make target:

```console
make
```

As building the whole image takes considerably amounts of time, the default will only install 1 timescaledb version:
The head of the `master` branch of the github.com/timescale/timescaledb.

For more robust build runs do:

```console
make build
```

Or, if you only want to exclude Timescale License code you can use the following command:

```console
make build-oss
```

> For more information about licensing, please read our [blog post](https://blog.timescale.com/blog/how-we-are-building-an-open-source-business-a7701516a480/) about the subject.

By default, the Docker image contains many extensions, including [TimescaleDB](https://github.com/timescale/timescaledb) and [PostGIS](https://postgis.net/).
You can override which version of the extensions are built by setting environment variables, some examples:

```console
# Build without any PostGIS
POSTGIS_VERSIONS="" make build
```

For further environment variables that can be set, we point you to the [Makefile](Makefile) itself.

For updating changes in versions for timescaledb, pgvectorscale, or toolkit, update `build_scripts/versions.yaml`.

Installing the timescaledb and toolkit versions takes most of the build time. CI builds each version once per
PostgreSQL major and architecture, and keeps the tarball in the CI artifacts bucket `timescale-ci-artifacts` under
`timescaledb-docker-ha/extension-tarballs/<base image>/<arch>/<inputs>/`: the file
`<extension>-<version>-pg<major>.tar.gz.sha256` holds the sha256 of the tarball, and `sha256/<sha256>.tar.gz` holds
the tarball. `<inputs>` is a hash of the Dockerfile up to the `base` stage, of `build_scripts/` without
`versions.yaml` and of the `Makefile`. A change to one of them, such as a new PostgreSQL minor or Rust version,
rebuilds every tarball. A new version in `build_scripts/versions.yaml` adds tarballs and does not change the hash.
The tarball stages build from the `toolchain` stage of the Dockerfile. The `base` stage and `pins.mk` are not in the
hash, so a new pin of a tool or of another extension does not rebuild the tarballs. Put a step that the tarballs do
not need in the `base` stage, and its pin in `pins.mk`.
The workflows are not in the hash, because they select which tarballs to build and do not change their contents. `make extension-artifacts` fetches the tarballs into `build_artifacts/<arch>/` and checks them
against their sha256. It builds the missing ones from the `timescaledb-artifact` and `toolkit-artifact` Dockerfile
stages. Only the "Publish images" workflow on master stores tarballs in the bucket, with `make
extension-artifacts-upload`. The other builds only read them. The repository variables `EXTENSION_ARTIFACTS_BUCKET`
and `EXTENSION_ARTIFACTS_ROLE_ARN` turn the reads and the upload on. On master, the "Publish images" workflow stops
before the build when one of them is empty. `make extension-artifacts` removes the local
tarballs when the base image or the hash changes. The image build unpacks the tarballs it finds and installs the
rest itself. It stops if a tarball does not match its sha256, or has a file outside the extension files of its
PostgreSQL major. It unpacks a tarball as an unprivileged user and copies only those files into place. The first scheduled publish of each month rebuilds
every tarball, because the hash does not include the unpinned packages of the toolchain stage. To rebuild every tarball
for another reason, such as a change to the entry of an existing version in `versions.yaml`, run the
"Publish images" workflow with "rebuild_extension_artifacts". Locally, `EXTENSION_ARTIFACTS_REBUILD=true` does the same and also removes the build cache of the current Docker builder. Without `EXTENSION_ARTIFACTS=true`, such as a
local build, the image installs every version itself.

The scripts outside the image need `yq`, `jq` and `shellcheck`. `mise install` installs the pinned versions from
`mise.toml`.

## Pinned inputs

The build downloads these inputs from outside this repository. It checks each download against a pin in this
repository. The build stops when a download does not match its pin. When you change the version of an input, change
its pin in the same pull request.

| Input | Version | Pin | How to update |
|---|---|---|---|
| yq | `YQ_VERSION` in the Dockerfile | sha256 of `yq_linux_amd64` and `yq_linux_arm64`, in the Dockerfile | Renovate changes only the version. Add both sha256 values to its pull request. |
| pgbackrest_exporter | `PGBACKREST_EXPORTER_VERSION` in `pins.mk` and the Dockerfile | sha256 of `pgbackrest_exporter_<version>_linux_<arch>.deb` for amd64 and arm64, in the Dockerfile | Renovate changes only the version. Add both sha256 values to its pull request. |
| pgbouncer_exporter | `PGBOUNCER_EXPORTER_VERSION` in `pins.mk` and the Dockerfile | sha256 of `pgbouncer_exporter-<version>.linux-<arch>.tar.gz` for amd64 and arm64, in the Dockerfile | Renovate changes only the version. Add both sha256 values to its pull request. |
| VectorChord | `VECTORCHORD` in `pins.mk` | one line for each `postgresql-<major>-vchord_<version>-1_<arch>.deb` in `checksums/tensorchord.sha256` | Renovate changes only the version. Add the lines to its pull request. |
| pgvecto.rs | `PGVECTO_RS` in `pins.mk` | one line for each `vectors-pg<major>_<version>_<arch>.deb` in `checksums/tensorchord.sha256` | Change the version and the lines by hand. |
| pg_auth_mon, pg_stat_monitor, logerrors | `PG_AUTH_MON`, `PG_STAT_MONITOR`, `PG_LOGERRORS` in `pins.mk` | commit of the tag, in the `_SHA` variable on the next line | Renovate changes both. A pull request that changes only the commit means that the tag moved upstream. Find the cause before you merge it. |
| timescaledb-docker | none | `GITHUB_TIMESCALEDB_DOCKER_REF` commit, in `pins.mk` and the Dockerfile | Renovate changes both in the "timescale extensions" pull request. |
| rustup-init | rustup version in the download URL in the Dockerfile | sha256 for each architecture, in the Dockerfile | Copy the URL and the values from the Dockerfile of [rust-lang/docker-rust](https://github.com/rust-lang/docker-rust). |
| pg_uuidv7 | `version` in its `RUN` step in the Dockerfile | sha256 of the PGXN zip `pg_uuidv7-<version>.zip`, in the same step | Change the version and the sha256 by hand. |
| postgresql.org and packagecloud apt keys | none | key fingerprint, in the Dockerfile | A new key stops the build. Check its fingerprint against a second source, such as `keyserver.ubuntu.com`, before you change the pin. |

To get the new values:

```console
# sha256 of a release file
curl -fsSL "<release file URL>" | sha256sum
# commit of a tag, also for an annotated tag
gh api repos/<owner>/<repo>/commits/<tag> --jq .sha
# fingerprint of a key file
gpg --show-keys --with-colons <key file> | awk -F: '$1 == "fpr" { print $10; exit }'
```

## Verify your work

For every commit pushed to a branch, the "Build branch" workflow builds the image for amd64 and arm64 and runs the
install checks on it. It does not push the image, so there is no `cicd-*` image to pull. To test a branch, build the
image locally, see [Build images](#build-images).

## Versioning and Releases

### Release Process

Between releases, we keep track of notable changes in CHANGELOG.md.

When we want to make a release we should update CHANGELOG.md to contain the release notes for the planned release in a section for
the proposed release number. This update is the commit that will be tagged with as the actual release which ensures that each release
contains a copy of it's own release notes.

We should also copy the release notes to the Github releases page, but CHANGELOG.md is the primary place to keep the release notes.

The release commit should be tagged with a signed tag:

```console
git tag -s vx.x.x
git push --tags
```

If you use the release notes in the tag commit message and it will automatically appear in the Github release. On the Github releases
page click `Draft a new release` and then type your tag in the drop down contain `@master`. The release will automatically be created
using the tag commit text.

### Publish the images to Docker Hub and other registries

The "Publish images" workflow pushes each image to a staging tag such as
`timescale/timescaledb-ha:staging-pg17-all-amd64`. Do not use the staging tags. The `Publish manifest` jobs then move
the release tags to the checked digests. Only `master` can publish, and each change to `master` needs an approved pull
request. Each run also adds snapshot tags that end in `-r<run number>.<attempt>`. No run pushes a snapshot tag again.

They will be written under quite a few aliases, for example, for PostgreSQL 15.2 and Timescale 2.10.3, the following images will be built and pushed/overwritten:

- timescale/timescaledb-ha:pg15
- timescale/timescaledb-ha:pg15-all
- timescale/timescaledb-ha:pg15-ts2.10
- timescale/timescaledb-ha:pg15-ts2.10-all
- timescale/timescaledb-ha:pg15.2-ts2.10.3
- timescale/timescaledb-ha:pg15.2-ts2.10.3-all

For `OSS_ONLY` builds, the following tags will be published:
- timescale/timescaledb-ha:pg15-oss
- timescale/timescaledb-ha:pg15-all-oss
- timescale/timescaledb-ha:pg15-ts2.10-oss
- timescale/timescaledb-ha:pg15-ts2.10-all-oss
- timescale/timescaledb-ha:pg15.2-ts2.10.3-oss
- timescale/timescaledb-ha:pg15.2-ts2.10.3-all-oss

The `-all` portion of the tags specifies that the image contains pg15, as well as version 13, and 14. Otherwise, only
the single version of PostgreSQL is included in the image.
