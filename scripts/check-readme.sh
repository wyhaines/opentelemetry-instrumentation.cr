#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
if (( $# == 0 )); then
  set -- crystal
fi

examples=$(mktemp -d)
trap 'rm -rf -- "$examples"' EXIT

awk -v dir="$examples" '
  FNR == 1 && block { exit 1 }
  !block && /^[[:space:]]*```crystal[[:space:]]*$/ {
    block = 1
    first = 1
    skip = 0
    file = dir "/" FILENAME "-" FNR ".cr"
    next
  }
  block && /^[[:space:]]*```[[:space:]]*$/ {
    if (!skip) {
      printf "" > file
      close(file)
    }
    block = 0
    next
  }
  block {
    if (first && /^[[:space:]]*# readme: skip[[:space:]]*$/) skip = 1
    first = 0
    if (!skip) print > file
  }
  END {
    if (block) {
      print "Unclosed Crystal block in " file > "/dev/stderr"
      exit 1
    }
  }
' README.md UPGRADING.md

export CRYSTAL_PATH="$PWD/src:$("$@" env CRYSTAL_PATH)"
read -r -a flags <<< "${CRYSTAL_FLAGS:-}"
shopt -s nullglob
for example in "$examples"/*.cr; do
  printf 'Checking %s\n' "${example##*/}"
  "$@" build --threads 2 --no-codegen "${flags[@]}" "$example"
done
