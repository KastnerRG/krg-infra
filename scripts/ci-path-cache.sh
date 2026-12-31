#!/usr/bin/env bash
# Keep ONE expensive store path (waiter's CUDA llama.cpp) in the GitHub Actions
# cache as a single file. Used only by .github/workflows/build.yml.
#
# Why not leave it to magic-nix-cache: it looks up every path in the closure, GitHub
# rate-limits it within the first minute, and it then stops ALL cache traffic for
# the rest of the job, uploads included. llama.cpp finishes ~25 min later, so it was
# never saved and every waiter build recompiled it.
#
# Only the path itself is stored, not its closure: llama.cpp links CUDA dynamically,
# so NVIDIA's libraries stay out of a cache that a public repo exposes.
#
#   find <installable>        print "drv=" and "out=" lines (nothing if no match)
#   import <drv> <out> <dir>  put the cached path in the store
#   export <out> <dir>        write the path and its reference list to <dir>
set -euo pipefail

# Derivation names worth caching this way. Must match at most one per host.
PATTERN='-llama-cpp-0-b[0-9]+\.drv$'

case "${1:-}" in
  find)
    drv="$(nix path-info --derivation -r "$2" | grep -E -- "$PATTERN" || true)"
    [[ -n "$drv" ]] || exit 0
    if [[ "$(wc -l <<<"$drv")" -ne 1 ]]; then
      echo "expected one match for $PATTERN, got: $drv" >&2
      exit 1
    fi
    echo "drv=$drv"
    echo "out=$(nix-store -q --binding out "$drv")"
    ;;
  import)
    drv="$2" out="$3" dir="$4"
    # An import needs the path's references to be valid first. Fetch each one, or
    # build it when no cache has it (the CUDA libraries).
    while read -r ref; do
      [[ "$ref" != "$out" ]] || continue
      nix-store --realise "$ref" >/dev/null 2>&1 && continue
      refdrv="$(comm -12 <(nix-store -q --valid-derivers "$ref" | sort) \
        <(nix-store -qR "$drv" | sort) | head -n1)"
      [[ -n "$refdrv" ]] || { echo "no derivation for $ref" >&2; exit 1; }
      nix build --no-link "${refdrv}^*"
    done <"$dir/references"
    # Root, because the export is unsigned (full path: sudo's PATH has no nix). Fine here: CI only checks that hosts
    # build, and nothing it produces is ever deployed.
    zstd -dc "$dir/path.zst" | sudo "$(command -v nix-store)" --import >/dev/null
    nix-store --check-validity "$out"
    ;;
  export)
    out="$2" dir="$3"
    mkdir -p "$dir"
    nix-store -q --references "$out" >"$dir/references"
    nix-store --export "$out" | zstd -T0 -q -f -o "$dir/path.zst"
    du -h "$dir/path.zst"
    ;;
  *)
    echo "usage: $0 find <installable> | import <drv> <out> <dir> | export <out> <dir>" >&2
    exit 2
    ;;
esac
