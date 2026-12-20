# shellcheck shell=bash
# llm-model-fetch <model-dir> <manifest>
#
# Download pinned Hugging Face files and publish each one only after its sha256
# verifies. Manifest lines: "<owner/repo> <commit> <path-in-repo> <sha256-hex>".
# A file lands at <model-dir>/<owner/repo>/<path>, with a "<file>.sha256" marker
# written after verification; a file whose marker matches is skipped, so re-runs are
# cheap. Downloads go to "<file>.part" and resume across runs. Exits non-zero if any
# file could not be fetched or verified (the others are still processed).
#
# Wrapped by writeShellApplication (bash strict mode + shellcheck; PATH has only
# coreutils + curl).

dir=$1
manifest=$2
rc=0

while read -r repo rev path sha; do
  [[ -z ${repo:-} ]] && continue
  dest="$dir/$repo/$path"
  marker="$dest.sha256"
  part="$dest.part"

  if [[ -f $dest && -f $marker && $(<"$marker") == "$sha" ]]; then
    echo "ok       $repo/$path"
    continue
  fi

  mkdir -p "$(dirname "$dest")"
  echo "fetching $repo@$rev/$path"
  curl_ok=1
  # --continue-at - resumes a .part left by an earlier run. On an already-complete
  # .part the server answers 416 and curl fails; the hash check below decides.
  curl --fail --location --silent --show-error \
    --retry 5 --retry-delay 15 --retry-all-errors \
    --continue-at - --output "$part" \
    "https://huggingface.co/$repo/resolve/$rev/$path" || curl_ok=0

  if [[ ! -f $part ]]; then
    echo "FAILED   $repo/$path: nothing downloaded" >&2
    rc=1
    continue
  fi

  got=$(sha256sum "$part" | cut -d' ' -f1)
  if [[ $got == "$sha" ]]; then
    mv -f "$part" "$dest"
    echo "$sha" >"$marker"
    echo "verified $repo/$path"
  elif ((curl_ok)); then
    # A complete transfer with the wrong content: drop it, don't resume from it.
    rm -f "$part"
    echo "FAILED   $repo/$path: sha256 $got, expected $sha" >&2
    rc=1
  else
    # Interrupted: keep the .part so the next run resumes it.
    echo "FAILED   $repo/$path: download interrupted; will resume next run" >&2
    rc=1
  fi
done <"$manifest"

exit "$rc"
