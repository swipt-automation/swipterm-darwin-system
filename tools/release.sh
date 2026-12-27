#!/bin/bash
set -euo pipefail

day=$(date -u +%Y%m%d)
latest=$(git ls-remote --tags --refs origin "refs/tags/0.1.$day*" | sed 's|.*\.||' | sort -n | tail -1)
version=0.1.$((${latest:-${day}00} + 1))

package=build/SwiptermDarwinSystem
cp LICENSE README.md "$package/"
temporary=$(mktemp -d "$PWD/build/release.XXXXXX")
trap 'rm -rf "$temporary"' EXIT
export GIT_INDEX_FILE="$temporary/index"
git --work-tree="$package" add --force .gitattributes LICENSE README.md Package.swift Sources
tree=$(git write-tree)
unset GIT_INDEX_FILE

commit=$(git commit-tree "$tree" -p HEAD -m "Release SwiptermDarwinSystem $version")
git push origin "$commit:refs/tags/$version"
gh release create "$version" --verify-tag --title "$version" --notes "SwiptermDarwinSystem $(git rev-parse --short HEAD)"
