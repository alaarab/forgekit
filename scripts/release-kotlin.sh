#!/usr/bin/env bash
# Adds the Kotlin library's current version to a checkout of the `maven` branch:
#   git worktree add ../forgekit-maven maven && scripts/release-kotlin.sh ../forgekit-maven
# It commits and pushes nothing. A version that is already there is never replaced.
set -euo pipefail
target=$(cd "${1:?usage: release-kotlin.sh DIRECTORY}" && pwd)
cd "$(dirname "$0")/../kotlin"
version=$(sed -n 's/^version = "\(.*\)"$/\1/p' build.gradle.kts)
[ -n "$version" ] || { echo "No version in build.gradle.kts" >&2; exit 1; }
for name in forgekit forgekit-core; do
  [ ! -e "$target/dev/gitboy/$name/$version" ] || { echo "$name $version is already released" >&2; exit 1; }
done
./gradlew --quiet publishAllPublicationsToReleaseRepository -PreleaseDirectory="$target"
echo "Added $version to $target"
