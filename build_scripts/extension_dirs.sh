#!/usr/bin/env bash

# Let the postgres group add files to the extension directories of the given pg
# majors, to /usr/share/doc and to /usr/lib/debug. The Dockerfile explains the
# 1775 mode. Run this script as root.
#
# usage: extension_dirs.sh <pg major>...

set -euo pipefail

for pg in "$@"; do
    pg_config="/usr/lib/postgresql/$pg/bin/pg_config"
    for dir in /usr/share/doc \
        "$("$pg_config" --sharedir)/extension" \
        "$("$pg_config" --pkglibdir)" \
        "$("$pg_config" --bindir)" \
        "$("$pg_config" --includedir-server)/extension"; do
        install --directory "$dir" --group postgres --mode 1775
        find "$dir" -type d -exec install --directory {} --group postgres --mode 1775 \;
    done
done

# The dbgsym packages need this. Only the directories change: a chgrp or chmod
# on a file from an earlier layer copies the whole file into this layer.
mkdir -p /usr/lib/debug
find /usr/lib/debug -type d -exec chgrp postgres {} + -exec chmod g+w {} +
