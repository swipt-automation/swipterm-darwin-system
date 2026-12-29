#!/usr/bin/env bash
set -euo pipefail

if [[ -n $(git status --porcelain) ]]; then
  echo "Commit changes before releasing SwiptermDarwinSystem" >&2
  exit 1
fi

commit=$(git rev-parse HEAD)
stage="$PWD/build/release"
tool="$stage/release"
plan="$stage/plan"
archive=build/LibSwiptermDarwinSystem.xcframework.zip

if [[ -f $plan ]]; then
  read -r prepared version binary < "$plan"
fi

if [[ $1 == release_upload ]]; then
  if [[ ! -f $plan ]]; then
    echo "Run make release_build before uploading" >&2
    exit 1
  fi
  if [[ $prepared != "$commit" || (-n ${VERSION:-} && $VERSION != "$version") ]]; then
    echo "Prepared SwiptermDarwinSystem $version is for $prepared. Run make release_build for this release" >&2
    exit 1
  fi
  ref="refs/tags/$version"
  remote=$(git ls-remote --refs origin "$ref")
  if [[ -n $remote ]]; then
    git fetch --no-tags origin "$ref:$ref"
  fi
  existing_tree=
  if git show-ref --verify --quiet "$ref"; then
    if [[ $(git show -s --format=%P "$ref") != "$commit" ]]; then
      echo "$version already tags a different package" >&2
      exit 1
    fi
    existing_tree=$(git rev-parse "$ref^{tree}")
  fi

  "$tool" upload "$binary"
  index=$(mktemp -d "$stage/index.XXXXXX")
  trap 'rm -rf "$index"' EXIT
  export GIT_INDEX_FILE="$index/index"
  git add --force LICENSE README.md swift
  git --work-tree="$stage" add --force Package.swift
  git diff --cached -- Package.swift
  tree=$(git write-tree)

  if [[ -z $existing_tree ]]; then
    package=$(git commit-tree "$tree" -p "$commit" -m "Release SwiptermDarwinSystem $version")
    git tag "$version" "$package"
  elif [[ $existing_tree != "$tree" ]]; then
    echo "$version already tags a different package" >&2
    exit 1
  fi
  if [[ -z $remote ]]; then
    git push origin "$ref"
  fi
  "$tool" publish "$version" "$binary"
  touch "$stage/published"
  exit 0
fi

if [[ $1 == release_build && -f $plan && ! -f $stage/published && $prepared == "$commit" && ${VERSION:-$version} == "$version" ]]; then
  echo "Resuming SwiptermDarwinSystem $version ($binary)"
  exit 0
fi

mkdir -p "$stage"
go build -o "$tool" ./internal/cmd/release
work=$(mktemp -d "$stage/build.XXXXXX")
trap 'rm -rf "$work"' EXIT
if [[ $1 == release_build || -z ${BINARY_TAG:-} ]]; then
  resolved=$("$tool" resolve "${VERSION:-}")
  while IFS= read -r setting; do
    declare "$setting"
  done <<< "$resolved"
fi

if [[ $BINARY_EXISTS == false && ! -d $stage/$BINARY_TAG ]]; then
  make -s cmake
  go run ./cmd/build -archive
  mkdir "$work/binary"
  cp "$archive" "$work/binary"
  mv "$work/binary" "$stage/$BINARY_TAG"
fi

echo "$commit $VERSION $BINARY_TAG" > "$work/plan"
rm -f "$stage/published"
mv "$work/plan" "$plan"
echo "Prepared SwiptermDarwinSystem $VERSION ($BINARY_TAG)"
