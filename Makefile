SHELL = bash
.SHELLFLAGS = -ec
.ONESHELL:
.DELETE_ON_ERROR:

all: help

PG_MAJOR?=17
# All PG_VERSIONS binaries/libraries will be included in the Dockerfile
# specifying multiple versions will allow things like pg_upgrade etc to work.
PG_VERSIONS?=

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
PG_TEXTSEARCH_VERSION?=v1.5.1
# renovate: datasource=github-releases depName=timescale/pg_vectorsearch
PG_VECTORSEARCH_VERSION?=v0.1.0
# The Dockerfile ARG defaults repeat these two pins, so Renovate updates both.
# renovate: datasource=github-releases depName=prometheus-community/pgbouncer_exporter extractVersion=^v(?<version>.*)$
PGBOUNCER_EXPORTER_VERSION?=0.12.1
# renovate: datasource=github-releases depName=woblerr/pgbackrest_exporter extractVersion=^v(?<version>.*)$
PGBACKREST_EXPORTER_VERSION?=0.25.0

# This is used to build the docker --platform, so pick amd64 or arm64
PLATFORM?=amd64

DOCKER_TAG_POSTFIX?=
ALL_VERSIONS?=false
OSS_ONLY?=false

# If you're using ephemeral runners, then we want to use the cache, otherwise we don't want caching so that
# we always get updated upstream packages
USE_DOCKER_CACHE?=true
ifeq ($(strip $(USE_DOCKER_CACHE)),true)
  DOCKER_CACHE :=
else
  DOCKER_CACHE := --no-cache
endif
# BuildKit layer cache through the GitHub Actions cache API. On runs-on the
# Magic Cache serves that API from S3. The API scopes a cache to the branch,
# its base branch and master, so a branch reads its own cache and master's.
# The workflow exports ACTIONS_CACHE_URL, ACTIONS_RESULTS_URL and
# ACTIONS_RUNTIME_TOKEN before the build. DOCKER_CACHE_SCOPE turns it on.
DOCKER_CACHE_FROM?=true
ifneq ($(strip $(DOCKER_CACHE_SCOPE)),)
  DOCKER_CACHE_GHA=type=gha,scope=$(DOCKER_CACHE_SCOPE)
  DOCKER_CACHE += --cache-to $(DOCKER_CACHE_GHA),mode=max
  ifneq ($(DOCKER_CACHE_FROM),false)
    DOCKER_CACHE_FROM_ARGS := --cache-from $(DOCKER_CACHE_GHA)
    DOCKER_CACHE += $(DOCKER_CACHE_FROM_ARGS)
  endif
endif

ifeq ($(ALL_VERSIONS),true)
  DOCKER_TAG_POSTFIX := $(strip $(DOCKER_TAG_POSTFIX))-all
  ifeq ($(PG_MAJOR),18)
    PG_VERSIONS := 18 17 16 15
  else ifeq ($(PG_MAJOR),17)
    PG_VERSIONS := 17 16 15
  else ifeq ($(PG_MAJOR),16)
    PG_VERSIONS := 16 15
  else ifeq ($(PG_MAJOR),15)
    PG_VERSIONS := 15
  else ifeq ($(PG_MAJOR),14)
    $(error pg14 is no longer supported)
  else ifeq ($(PG_MAJOR),13)
    $(error pg13 is no longer supported)
  else ifeq ($(PG_MAJOR),12)
    $(error pg12 is no longer supported)
  endif
else
  PG_VERSIONS := $(PG_MAJOR)
endif

ifeq ($(OSS_ONLY),true)
  DOCKER_TAG_POSTFIX := $(strip $(DOCKER_TAG_POSTFIX))-oss
endif

DOCKER_FROM?=ubuntu:22.04
DOCKER_EXTRA_BUILDARGS?=
DOCKER_OUTPUT?=--load
DOCKER_METADATA_FILE=/tmp/docker-metadata.json
DOCKER_REGISTRY?=localhost:5000
DOCKER_REPOSITORY?=timescale/timescaledb-ha
DOCKER_PUBLISH_URL?=$(DOCKER_REGISTRY)/$(DOCKER_REPOSITORY)

DOCKER_BUILDER_URL=$(DOCKER_PUBLISH_URL):pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)-builder
DOCKER_BUILDER_ARCH_URL=$(DOCKER_PUBLISH_URL):pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)-builder-$(PLATFORM)
DOCKER_RELEASE_URL=$(DOCKER_PUBLISH_URL):pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)
DOCKER_RELEASE_ARCH_URL=$(DOCKER_PUBLISH_URL):pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)-$(PLATFORM)
CICD_URL=$(DOCKER_PUBLISH_URL):cicd-$(shell printf "%.7s" "$(GITHUB_SHA)")
CICD_ARCH_URL=$(CICD_URL)-$(PLATFORM)

GITHUB_STEP_SUMMARY?=/dev/null
GITHUB_OUTPUT?=/dev/null

# These parameters control which entrypoints we add to the scripts
GITHUB_DOCKERLIB_POSTGRES_REF=master
# The Dockerfile ARG default repeats this pin, so Renovate updates both.
# renovate-branch: datasource=git-refs depName=timescale/timescaledb-docker packageName=https://github.com/timescale/timescaledb-docker branch=main
GITHUB_TIMESCALEDB_DOCKER_REF=bf86167470ea968e678ab1f01135acca300dacf2

ALLOW_ADDING_EXTENSIONS?=true

# These variables have to do with this Docker repository
GIT_REMOTE=$(shell git config --get remote.origin.url | sed 's/.*@//g')
GIT_STATUS=$(shell git status --porcelain | paste -sd "," -)
GIT_REV?=$(shell git rev-parse HEAD)

INSTALL_METHOD?=docker-ha

# These variables have to do with what software we pull in from github for timescaledb
GITHUB_REPO?=timescale/timescaledb

# We need dynamic variables here, that is why we do not use $(shell awk ...)
VERSION_INFO = /tmp/outputs/version_info
VAR_PGMAJORMINOR="$$(awk -F '=' '/postgresql.version=/ {print $$2}' $(VERSION_INFO) 2>/dev/null)"
VAR_TSVERSION="$$(awk -F '=' '/timescaledb.version=/ {print $$2}' $(VERSION_INFO) 2>/dev/null)"
VAR_TSMAJOR="$$(awk -F '[.=]' '/timescaledb.version=/ {print $$3 "." $$4}' $(VERSION_INFO))"
# The manifest loops push a snapshot tag with the same command as the other tags, so all tags of a manifest get one digest.
SNAPSHOT_BUILDER_TAG=$(if $(SNAPSHOT),pg$(VAR_PGMAJORMINOR)$(DOCKER_TAG_POSTFIX)-builder-$(SNAPSHOT))
SNAPSHOT_RELEASE_TAG=$(if $(SNAPSHOT),pg$(VAR_PGMAJORMINOR)-ts$(VAR_TSVERSION)$(DOCKER_TAG_POSTFIX)-$(SNAPSHOT))

# In these steps we do some introspection to find out some details of the versions
# that are inside the Docker image. As we use the Ubuntu packages, we do not know until
# after we have built the image, what patch version of PostgreSQL, or PostGIS is installed.
#
# We will then attach this information as OCI labels to the final Docker image
# docker buildx build does a push to export it, so it doesn't exist in the regular local registry yet
VERSION_TAG?=
ifeq ($(VERSION_TAG),)
VERSION_TAG := pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)-builder-$(PLATFORM)
$(VERSION_INFO): builder
endif
VERSION_IMAGE := $(DOCKER_PUBLISH_URL):$(VERSION_TAG)

# On the runs-on AMI, docker exec processes cannot signal each other under the
# docker-default AppArmor profile, and PostgreSQL 18 hangs.
DOCKER_APPARMOR_ARG=--security-opt apparmor=unconfined

# The purpose of publishing the images under many tags, is to provide
# some choice to the user as to their appetite for volatility.
#
#  1. timescale/timescaledb-ha:pg17
#  2. timescale/timescaledb-ha:pg17-ts2.19
#  3. timescale/timescaledb-ha:pg17.3-ts2.19
#  4. timescale/timescaledb-ha:pg17.3-ts2.19.0

# Run the pushed image by digest: the runs-on ECR mirror can serve a stale tag.
$(VERSION_INFO):
	docker rm --force builder_inspector >&/dev/null || true
	image="$(VERSION_IMAGE)"; \
	case "$(DOCKER_OUTPUT)" in *--push*) \
		image="$(DOCKER_PUBLISH_URL)@$$(jq -r '.["containerimage.digest"]' $(DOCKER_METADATA_FILE))";; \
	esac; \
	echo "smoketest image: $$image"; \
	docker run --rm -d $(DOCKER_APPARMOR_ARG) --name builder_inspector -e PGDATA=/tmp/pgdata --user=postgres "$$image" sleep 300
	docker cp ./cicd "builder_inspector:/cicd/"
	docker exec builder_inspector /cicd/smoketest.sh || (docker logs -n100 builder_inspector && exit 1)
	mkdir -p /tmp/outputs
	docker cp builder_inspector:/tmp/version_info.log "$(VERSION_INFO)"
	docker rm --force builder_inspector || true

# We require the use of buildkit, as we use the --secret arguments for docker build
export DOCKER_BUILDKIT = 1

# We label all the Docker Images with the versions of PostgreSQL, TimescaleDB and some other extensions
# afterwards, by using introspection, as minor versions may differ even when using the same
# Dockerfile
DOCKER_BUILD_COMMAND=docker buildx build \
					 $(DOCKER_OUTPUT) \
					 --metadata-file "$(DOCKER_METADATA_FILE)" \
					 $(DOCKER_CACHE) \
					 --provenance=false \
					 --platform "linux/$(PLATFORM)" \
					 --pull \
					 --progress=plain \
					 --build-arg DOCKER_FROM="$(DOCKER_FROM)" \
					 --build-arg ALLOW_ADDING_EXTENSIONS="$(ALLOW_ADDING_EXTENSIONS)" \
					 --build-arg GITHUB_DOCKERLIB_POSTGRES_REF="$(GITHUB_DOCKERLIB_POSTGRES_REF)" \
					 --build-arg GITHUB_REPO="$(GITHUB_REPO)" \
					 --build-arg GITHUB_TIMESCALEDB_DOCKER_REF="$(GITHUB_TIMESCALEDB_DOCKER_REF)" \
					 --build-arg INSTALL_METHOD="$(INSTALL_METHOD)" \
					 --build-arg PGVECTORSCALE_VERSIONS="$(PGVECTORSCALE_VERSIONS)" \
					 --build-arg PG_AUTH_MON="$(PG_AUTH_MON)" \
					 --build-arg PG_AUTH_MON_SHA="$(PG_AUTH_MON_SHA)" \
					 --build-arg PG_LOGERRORS="$(PG_LOGERRORS)" \
					 --build-arg PG_LOGERRORS_SHA="$(PG_LOGERRORS_SHA)" \
					 --build-arg PG_MAJOR=$(PG_MAJOR) \
					 --build-arg PG_STAT_MONITOR="$(PG_STAT_MONITOR)" \
					 --build-arg PG_STAT_MONITOR_SHA="$(PG_STAT_MONITOR_SHA)" \
					 --build-arg PG_VERSIONS="$(PG_VERSIONS)" \
					 --build-arg POSTGIS_VERSIONS=$(POSTGIS_VERSIONS) \
					 --build-arg OSS_ONLY="$(OSS_ONLY)" \
					 --build-arg TIMESCALEDB_VERSIONS="$(TIMESCALEDB_VERSIONS)" \
					 --build-arg TOOLKIT_VERSIONS="$(TOOLKIT_VERSIONS)" \
					 --build-arg PG_TEXTSEARCH_VERSION="$(PG_TEXTSEARCH_VERSION)" \
					 --build-arg PG_VECTORSEARCH_VERSION="$(PG_VECTORSEARCH_VERSION)" \
					 --build-arg PGVECTO_RS="$(PGVECTO_RS)" \
					 --build-arg VECTORCHORD="$(VECTORCHORD)" \
					 --build-arg RELEASE_URL="$(DOCKER_RELEASE_URL)" \
					 --build-arg BUILDER_URL="$(DOCKER_BUILDER_URL)" \
					 --build-arg PGBOUNCER_EXPORTER_VERSION=$(PGBOUNCER_EXPORTER_VERSION) \
					 --build-arg PGBACKREST_EXPORTER_VERSION=$(PGBACKREST_EXPORTER_VERSION) \
					 --build-arg BUILD_DATE="$$(date -Iseconds -u)" \
					 --label com.timescaledb.image.install_method=$(INSTALL_METHOD) \
					 --label org.opencontainers.image.created="$$(date -Iseconds -u)" \
					 --label org.opencontainers.image.revision="$(GIT_REV)" \
					 --label org.opencontainers.image.source="$(GIT_REMOTE)" \
					 --label org.opencontainers.image.vendor=Timescale \
					 $(DOCKER_EXTRA_BUILDARGS) \
					 .

# Extension tarballs, one per timescaledb or toolkit version, pg major and
# architecture. The image unpacks them instead of installing or building.
# EXTENSION_ARTIFACTS=true fetches the tarballs from the CI artifacts bucket and
# builds the missing ones. Each tarball has a .sha256 file next to it, and the
# image build stops if a tarball does not match it. Without
# EXTENSION_ARTIFACTS=true the image installs the versions itself. An empty
# EXTENSION_ARTIFACTS_BUCKET builds the tarballs without S3. Only the "Publish
# images" workflow on master stores tarballs in S3, with
# `make extension-artifacts-upload`. Other builds only read them.
# build_scripts/extension_builds needs yq.
EXTENSION_ARTIFACTS?=false
EXTENSION_ARTIFACTS_DIR=build_artifacts/$(PLATFORM)
EXTENSION_ARTIFACTS_BUCKET?=timescale-ci-artifacts
# The S3 prefix is a hash of what goes into a tarball, see
# build_scripts/extension_inputs. A change to an input gives a new prefix, so the
# next CI build rebuilds every tarball. To rebuild the tarballs for another
# reason, set EXTENSION_ARTIFACTS_REBUILD=true (the "Publish images" workflow has
# an input for it). If the hash is empty, a recipe that uses the S3 prefix stops.
EXTENSION_ARTIFACTS_REBUILD?=false
EXTENSION_ARTIFACTS_INPUTS:=$(shell ./build_scripts/extension_inputs)
EXTENSION_ARTIFACTS_S3=$(if $(EXTENSION_ARTIFACTS_INPUTS),s3://$(EXTENSION_ARTIFACTS_BUCKET)/timescaledb-docker-ha/extension-tarballs/$(subst :,-,$(DOCKER_FROM))/$(PLATFORM)/$(EXTENSION_ARTIFACTS_INPUTS),$(error cannot hash the extension tarball inputs (see EXTENSION_ARTIFACTS_INPUTS)))
EXTENSION_CACHE=EXTENSION_ARTIFACTS_REGION="$(RUNS_ON_AWS_REGION)" ./build_scripts/extension_cache
ifeq ($(EXTENSION_ARTIFACTS),true)
  # no pipe here: .SHELLSTATUS reports the last command of the pipeline
  EXTENSION_BUILDS:=$(shell OSS_ONLY="$(OSS_ONLY)" PG_VERSIONS="$(PG_VERSIONS)" TIMESCALEDB_VERSIONS="$(TIMESCALEDB_VERSIONS)" TOOLKIT_VERSIONS="$(TOOLKIT_VERSIONS)" ./build_scripts/extension_builds)
  ifneq ($(.SHELLSTATUS),0)
    $(error build_scripts/extension_builds failed)
  endif
  EXTENSION_ARTIFACT_FILES=$(addprefix $(EXTENSION_ARTIFACTS_DIR)/,$(addsuffix .tar.gz,$(EXTENSION_BUILDS)))
  builder release build build-oss build-sha: extension-artifacts
endif

# One fetch gets every tarball of the platform for PG_VERSIONS in parallel, and
# checks each one against its .sha256 file in S3.
# It removes the local tarballs if .inputs has a different base image or hash,
# or for a rebuild. A rebuild also removes the build cache of the current
# builder, so the first tarball build makes a new base stage and the others use
# it. A rebuild does not fetch from S3, so the next step builds every tarball.
.PHONY: extension-artifacts-sync
extension-artifacts-sync:
	stamp="$(EXTENSION_ARTIFACTS_DIR)/.inputs"
	key="$(DOCKER_FROM) $(EXTENSION_ARTIFACTS_INPUTS)"
	if [ "$(EXTENSION_ARTIFACTS_REBUILD)" = true ] || [ "$$(cat "$$stamp" 2>/dev/null)" != "$$key" ]; then
		rm -f "$(EXTENSION_ARTIFACTS_DIR)"/*.tar.gz "$(EXTENSION_ARTIFACTS_DIR)"/*.tar.gz.sha256 "$(EXTENSION_ARTIFACTS_DIR)"/*.tar.gz.upload
		echo "$$key" > "$$stamp"
	fi
	if [ "$(EXTENSION_ARTIFACTS_REBUILD)" = true ]; then
		docker buildx prune --all --force
		exit 0
	fi
	[ -n "$(EXTENSION_ARTIFACTS_BUCKET)" ] || exit 0
	$(EXTENSION_CACHE) fetch "$(EXTENSION_ARTIFACTS_S3)" "$(EXTENSION_ARTIFACTS_DIR)" $(PG_VERSIONS)

# A second make builds what is still missing after the sync: make decides what a
# target needs before it runs any recipe, so this make cannot see the synced files.
.PHONY: extension-artifacts
extension-artifacts: extension-artifacts-sync # fetch or build the extension tarballs the image unpacks
	[ -z "$(EXTENSION_ARTIFACT_FILES)" ] || $(MAKE) --no-print-directory $(EXTENSION_ARTIFACT_FILES)

# Build one tarball from the <extension>-artifact stage, and write its .sha256
# file and the .upload file that marks it for extension-artifacts-upload. The
# build reads the layer cache but does not write it: a write would replace the
# manifest the image build reads with one that has only the base layers. A
# rebuild does not read the layer cache. USE_DOCKER_CACHE=false uses no cache,
# as for the image. The export goes to a directory per target, so `make -j`
# builds do not share a file name.
$(EXTENSION_ARTIFACTS_DIR)/%.tar.gz: DOCKER_OUTPUT=--output type=local,dest=$(EXTENSION_ARTIFACTS_DIR)/$*.out
$(EXTENSION_ARTIFACTS_DIR)/%.tar.gz: DOCKER_CACHE=$(if $(filter false,$(USE_DOCKER_CACHE)),--no-cache,$(if $(filter true,$(EXTENSION_ARTIFACTS_REBUILD)),,$(DOCKER_CACHE_FROM_ARGS)))
$(EXTENSION_ARTIFACTS_DIR)/%.tar.gz: DOCKER_EXTRA_BUILDARGS=
$(EXTENSION_ARTIFACTS_DIR)/%.tar.gz:
	IFS=- read -r pkg ver pg <<< "$*"
	$(DOCKER_BUILD_COMMAND) --target "$$pkg-artifact" --build-arg EXT_VERSION="$$ver" --build-arg EXT_PG="$${pg#pg}"
	mv "$(EXTENSION_ARTIFACTS_DIR)/$*.out/extension.tar.gz" "$@"
	rmdir "$(EXTENSION_ARTIFACTS_DIR)/$*.out"
	(cd "$(@D)" && sha256sum "$(@F)") > "$@.sha256"
	touch "$@.upload"

# Store the tarballs that this directory built in S3. Only the "Publish images"
# workflow on master runs this, with credentials that can write the S3 prefix.
.PHONY: extension-artifacts-upload
extension-artifacts-upload:
	[ -n "$(EXTENSION_ARTIFACTS_BUCKET)" ] || exit 0
	$(EXTENSION_CACHE) upload "$(EXTENSION_ARTIFACTS_S3)" "$(EXTENSION_ARTIFACTS_DIR)"

# We provide the fast target as the first (=default) target, as it will skip installing
# many optional extensions, and it will only install a single timescaledb (master) version.
# This is basically useful for developers of this repository, to allow fast feedback cycles.
.PHONY: fast
fast: DOCKER_EXTRA_BUILDARGS= --build-arg GITHUB_TAG=master
fast: ALL_VERSIONS=false
fast: PG_AUTH_MON=
fast: PG_LOGERRORS=
fast: PG_VERSIONS=17
fast: POSTGIS_VERSIONS=
fast: TOOLKIT_VERSIONS=
fast: PGVECTORSCALE_VERSIONS=
fast: build

.PHONY: latest
latest: ALL_VERSIONS=false
latest: TIMESCALEDB_VERSIONS=latest
latest: TOOLKIT_VERSIONS=latest
latest: PGVECTORSCALE_VERSIONS=latest
latest: build

prune: # docker system prune -af
	docker system prune -af

ifeq ($(USE_DOCKER_CACHE),false)
builder: prune
endif

.PHONY: get-image-config
get-image-config:
	docker run --platform "linux/$(PLATFORM)" --rm $(or $(CHECK_IMAGE),$(DOCKER_RELEASE_URL)) cat /.image_config

.PHONY: builder
builder: # build the `builder` target image
builder: DOCKER_EXTRA_BUILDARGS=--target builder
builder:
	$(DOCKER_BUILD_COMMAND) --tag "$(DOCKER_BUILDER_ARCH_URL)"

.PHONY: publish-builder
publish-builder: # build and publish the `builder` target image
publish-builder: DOCKER_OUTPUT=--push
publish-builder: builder $(VERSION_INFO)
	echo "builder_id=$(DOCKER_REPOSITORY)@$$(jq -r '.["containerimage.digest"]' $(DOCKER_METADATA_FILE))" | tee -a "$(GITHUB_OUTPUT)"

# The prepare step does not build the final image, as we need to use introspection
# to find out what versions of software are installed in this image
.PHONY: release
release: # build the `release` target image
release: DOCKER_EXTRA_BUILDARGS=--target release
release: $(VERSION_INFO)
	$(DOCKER_BUILD_COMMAND) --tag "$(DOCKER_RELEASE_ARCH_URL)" \
		$$(awk -F '=' '{printf "--label com.timescaledb.image."$$1"="$$2" "}' $(VERSION_INFO))

publish-release: # build and publish the `release` target image
publish-release: DOCKER_OUTPUT=--push
publish-release: release
	echo "release_id=$(DOCKER_REPOSITORY)@$$(jq -r '.["containerimage.digest"]' $(DOCKER_METADATA_FILE))" | tee -a "$(GITHUB_OUTPUT)"

.PHONY: build-sha
build-sha: # build a specific git commit
build-sha: DOCKER_EXTRA_BUILDARGS=--target release
build-sha: is_ci
ifeq ($(strip $(GITHUB_SHA)),)
	$(error GITHUB_SHA is empty, is this running in github actions?)
endif
	$(DOCKER_BUILD_COMMAND) --tag "$(CICD_ARCH_URL)"

.PHONY: publish-sha
publish-sha: # push the specific git commit image
publish-sha: is_ci
	docker push "$(CICD_ARCH_URL)"

.PHONY: build-tag
build-tag: DOCKER_TAG_POSTFIX?=$(GITHUB_TAG)
build-tag: release

.PHONY: build-oss
build-oss: # build an OSS-only image
build-oss: OSS_ONLY=true
build-oss: DOCKER_TAG_POSTFIX=-oss
build-oss:
	$(DOCKER_BUILD_COMMAND)

.PHONY: build
build: # build a local docker image
build: DOCKER_TAG_POSTFIX=-local
build:
	$(DOCKER_BUILD_COMMAND)

.PHONY: publish-combined-builder-manifest
publish-combined-builder-manifest: $(VERSION_INFO) # publish a combined builder image manifest
	@set -x
	images=()
	for image in $$(cd /tmp/outputs && echo builder-* | sed 's/builder-/sha256:/g'); do
		images+=("--amend" "$(DOCKER_PUBLISH_URL)@$$image")
	done
	cat $(VERSION_INFO) || true
	echo "Creating manifest $(DOCKER_BUILDER_URL) that includes $(DOCKER_BUILDER_URL)-amd64 and $(DOCKER_BUILDER_URL)-arm64 for pg $(VAR_PGMAJORMINOR)}"
	for tag in $(SNAPSHOT_BUILDER_TAG) pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX)-builder pg$(VAR_PGMAJORMINOR)$(DOCKER_TAG_POSTFIX)-builder; do
		url="$(DOCKER_PUBLISH_URL):$$tag"
		docker manifest rm "$$url" || true
		docker manifest create "$$url" "$${images[@]}"
		docker manifest push "$$url"
		echo "Pushed $$url ($${images[@]})" | tee -a "$(GITHUB_STEP_SUMMARY)"
	done

.PHONY: publish-combined-manifest
publish-combined-manifest: # publish the main combined manifest that includes amd64 and arm64 images
publish-combined-manifest: $(VERSION_INFO)
	@set -x
	images=()
	for image in $$(cd /tmp/outputs && echo release-* | sed 's/release-/sha256:/g'); do
		images+=("--amend" "$(DOCKER_PUBLISH_URL)@$$image")
	done
	cat $(VERSION_INFO) || true
	echo "Creating manifest $(DOCKER_RELEASE_URL) that includes $(DOCKER_RELEASE_URL)-amd64 and $(DOCKER_RELEASE_URL)-arm64 for pg $(VAR_PGMAJORMINOR)"
	for tag in $(SNAPSHOT_RELEASE_TAG) pg$(PG_MAJOR)$(DOCKER_TAG_POSTFIX) pg$(PG_MAJOR)-ts$(VAR_TSMAJOR)$(DOCKER_TAG_POSTFIX) pg$(VAR_PGMAJORMINOR)-ts$(VAR_TSVERSION)$(DOCKER_TAG_POSTFIX); do
		url="$(DOCKER_PUBLISH_URL):$$tag"
		docker manifest rm "$$url" || true
		docker manifest create "$$url" "$${images[@]}"
		docker manifest push "$$url"
		# the publish jobs checked each image; this checks the list points at both
		docker manifest inspect "$$url" | jq -e '([.manifests[].platform.architecture] | sort) == ["amd64", "arm64"]' > /dev/null
		echo "Pushed $$url ($${images[@]})" | tee -a "$(GITHUB_STEP_SUMMARY)"
	done

.PHONY: publish-manifests
publish-manifests: # publish the combined manifests for the builder and the release images
publish-manifests: publish-combined-builder-manifest publish-combined-manifest

.PHONY: publish-combined-sha
publish-combined-sha: is_ci # publish a combined image manifest for a CICD branch build
	@echo "Creating manifest $(CICD_URL) that includes $(CICD_URL)-amd64 and $(CICD_URL)-arm64"
	amddigest_image="$$(./fetch_tag_digest $(CICD_URL)-amd64)"
	armdigest_image="$$(./fetch_tag_digest $(CICD_URL)-arm64)"
	echo "AMD: $$amddigest_image ARM: $$armdigest_image"
	docker manifest rm "$(CICD_URL)" >& /dev/null || true
	docker manifest create "$(CICD_URL)" --amend "$$amddigest_image" --amend "$$armdigest_image"
	docker manifest push "$(CICD_URL)"
	echo "pushed $(CICD_URL)"
	echo "Pushed $(CICD_URL) (amd:$$amddigest_image, arm:$$armdigest_image)" >> "$(GITHUB_STEP_SUMMARY)"

CHECK_NAME=ha-check
# Which architectures `check` verifies. Callers that run on a native runner of
# one architecture override this so nothing has to be emulated.
CHECK_ARCHES?=amd64 arm64
# The image that `check` verifies, by digest (<registry>/<repository>@sha256:...).
# A job that pushed the image sets this to the digest it pushed. Without it,
# `check` looks up the digest of the tag. The digest is of one platform, so set
# CHECK_ARCHES to that platform.
CHECK_IMAGE?=

.PHONY: check
check: # check images to see if they have all the requested content
	@set -x
	for arch in $(CHECK_ARCHES); do
		key="$$(mktemp -u XXXXXX)"
		check_name="$(CHECK_NAME)-$$key"
		echo "### Checking $$arch $(DOCKER_RELEASE_URL)" >> $(GITHUB_STEP_SUMMARY)
		docker rm --force "$$check_name" >&/dev/null || true
		# By digest, not by tag: the runs-on ECR mirror answers a mutable tag
		# from its own cache for up to 24 hours, so --pull always can hand us
		# the image an earlier run pushed. A digest is content-addressed, so
		# the mirror cannot answer it with the wrong image. fetch_tag_digest
		# asks Docker Hub, and only Docker Hub tags can be resolved this way.
		# Docker Hub can give the previous digest for some seconds after a push,
		# so a job that pushed the image gives its digest in CHECK_IMAGE.
		check_image="$(DOCKER_RELEASE_URL)"
		if [ -n "$(CHECK_IMAGE)" ]; then
			check_image="$(CHECK_IMAGE)"
		else
			case "$(DOCKER_RELEASE_URL)" in docker.io/*) \
				check_image="$$(./fetch_tag_digest "$(DOCKER_RELEASE_URL)")";; \
			esac
		fi
		echo "checking image: $$check_image"
		docker run \
			--platform linux/"$$arch" \
			$(DOCKER_APPARMOR_ARG) \
			--pull always \
			-d \
			--name "$$check_name" \
			-e PGDATA=/tmp/pgdata \
			--user=postgres \
			"$$check_image" sleep 300
		docker exec -u root "$$check_name" mkdir -p /cicd/scripts
		docker exec -u root "$$check_name" chown -R postgres: /cicd
		tar -cf - -C ./cicd . | docker exec -i "$$check_name" tar -C /cicd -x
		tar -cf - -C ./build_scripts . | docker exec -i "$$check_name" tar -C /cicd/scripts -x
		docker exec -e GITHUB_STEP_SUMMARY="/tmp/step_summary-$$key" -e CI="$(CI)" "$$check_name" /cicd/install_checks -v || { docker logs -n100 "$$check_name"; exit 1; }
		docker exec "$$check_name" cat "/tmp/step_summary-$$key" >> "$(GITHUB_STEP_SUMMARY)" 2>&1
		docker rm --force "$$check_name" >&/dev/null || true
		# Drop the image once checked; the pg*-all images are large enough that
		# keeping them around fills the disk.
		docker rmi --force "$$check_image" >&/dev/null || true
	done

.PHONY: check-sha
check-sha: # check a specific git commit-based image
	@echo "### Checking $(CICD_ARCH_URL)" >> $(GITHUB_STEP_SUMMARY)
	case "$(CICD_ARCH_URL)" in
	*-amd64) arch=amd64;;
	*-arm64) arch=arm64;;
	*) echo "unknown architecture for $(CICD_ARCH_URL)" >&2; exit 1;;
	esac
	key="$$(mktemp -u XXXXXX)"
	check_name="$(CHECK_NAME)-$$key"
	docker rm --force "$$check_name" >&/dev/null || true
	docker run \
		--platform linux/"$$arch" \
		$(DOCKER_APPARMOR_ARG) \
		-d \
		--name "$$check_name" \
		-e PGDATA=/tmp/pgdata \
		--user=postgres \
		"$(CICD_ARCH_URL)" sleep 300
	docker exec -u root "$$check_name" mkdir -p /cicd/scripts
	docker exec -u root "$$check_name" chown -R postgres: /cicd
	tar -cf - -C ./cicd . | docker exec -i "$$check_name" tar -C /cicd -x
	tar -cf - -C ./build_scripts . | docker exec -i "$$check_name" tar -C /cicd/scripts -x
	docker exec -e GITHUB_STEP_SUMMARY="/tmp/step_summary-$$key" -e CI="$(CI)" "$$check_name" /cicd/install_checks -v || { docker logs -n100 "$$check_name"; exit 1; }
	docker exec -i "$$check_name" cat "/tmp/step_summary-$$key" >> "$(GITHUB_STEP_SUMMARY)" 2>&1
	docker rm --force "$$check_name" >&/dev/null || true

.PHONY: is_ci
is_ci:
	@if [ "$${CI}" != "true" ]; then echo "environment variable CI is not set to \"true\", are you running this in Github Actions?"; exit 1; fi

.PHONY: list-images
list-images: # list local images
	docker images --filter "label=com.timescaledb.image.install_method=$(INSTALL_METHOD)" --filter "dangling=false"

HELP_TARGET_DEPTH ?= \#
help: # Show how to get started & what targets are available
	@printf "This is a list of all the make targets that you can run, e.g. $(BOLD)make check$(NORMAL)\n\n"
	@awk -F':+ |$(HELP_TARGET_DEPTH)' '/^[0-9a-zA-Z._%-]+:+.+$(HELP_TARGET_DEPTH).+$$/ { printf "$(GREEN)%-20s\033[0m %s\n", $$1, $$3 }' $(MAKEFILE_LIST)
	@echo
