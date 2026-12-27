#!/bin/sh
# Usage: LUAU=/path/to/luau tests/run.sh [module]   (CLI: github.com/luau-lang/luau/releases)
set -e
dir=$(cd "$(dirname "$0")" && pwd)
module=${1:-$dir/../LagCompensation.luau}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
{
	cat "$dir/mock.luau"
	echo 'local M = (function()'
	tr -d '\r' < "$module" | sed 's/^export type/type/'
	echo
	echo 'end)()'
	cat "$dir/spec.luau"
} > "$tmp/all.luau"
"${LUAU:-luau}" "$tmp/all.luau"
