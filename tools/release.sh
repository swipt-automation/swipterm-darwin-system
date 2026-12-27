#!/bin/bash
set -euo pipefail

package=build/SwiptermDarwinSystem
temporary=$(mktemp -d "$PWD/build/release.XXXXXX")
trap 'rm -rf "$temporary"' EXIT
export GIT_INDEX_FILE="$temporary/index"
git add --force LICENSE README.md
git --work-tree="$package" add --force .gitattributes Package.swift Sources
tree=$(git write-tree)
unset GIT_INDEX_FILE

version=$(git tag --list '0.1.*' --format='%(tree) %(refname:short)' |
    awk -v tree="$tree" '$1 == tree { version = $2 } END { print version }')
if [ -z "$version" ]; then
    day=$(date -u +%Y%m%d)
    latest=$({
        git tag --list "0.1.$day*"
        git ls-remote --tags --refs origin "refs/tags/0.1.$day*"
    } | sed 's|.*\.||' | sort -n | tail -1)
    version=0.1.$((${latest:-${day}00} + 1))
    commit=$(git commit-tree "$tree" -p HEAD -m "Release SwiptermDarwinSystem $version")
    git tag "$version" "$commit"
fi

git push origin "refs/tags/$version"
gh release view "$version" --json url --jq .url 2>/dev/null ||
    gh release create "$version" --verify-tag --title "$version" --notes "SwiptermDarwinSystem $(git rev-parse --short "$version^")"
