# shellcheck shell=bash
# Sourced by deploy-tofu.sh. Re-runs a tofu command when it fails on a TRANSIENT
# gateway error from the API it is driving, and only then.
#
# Why: the provider APIs behind the OpenTofu targets are live services that blip.
# The case that motivated this (Deploy fleet run 50687787542, 2026-12-20): Authentik's
# gunicorn recycles each web worker after ~1,000 requests (web.max_requests, about 17
# times a day on krg-prod). For the ~2 s the replacement worker boots, Authentik's Go
# front end answers `503 {"error":"authentik starting"}`. A plan makes hundreds of API
# calls, so it can land in that window. The target failed, the tofu phase stopped,
# and every later target was skipped, for a blip that was gone seconds later.
#
# Re-running is safe: plan and apply converge from state, so a second apply after a
# partial one only does what is still left.
#
# Kept deliberately NARROW. Only these signatures retry:
#   - HTTP 502 / 503 / 504 reported by a provider (`HTTP Error '503 ...'`), the
#     gateway codes for "the service behind me is not answering right now";
#   - Authentik's own "authentik starting".
# Anything else fails on the first attempt, exactly as before. That includes a 500,
# which is a real server-side bug (the 2026-12-19 RBAC assign failure was one), and
# every plan/validation error. A real error that recurs on every attempt still
# fails, just a little later.
#
# Knobs (env): TOFU_TRANSIENT_RETRIES (extra attempts, default 2; 0 disables),
# TOFU_TRANSIENT_DELAY (seconds before retry n is n × this, default 20),
# TOFU_BIN (the tofu executable; tests point it at a fake).

TOFU_TRANSIENT_PATTERN="HTTP Error '50[234] |authentik starting"

# tofu_retrying <tofu args...> — run tofu, streaming its output; on a non-zero exit
# whose output matches TOFU_TRANSIENT_PATTERN, wait and run it again. Returns tofu's
# last exit code.
tofu_retrying() {
  local retries="${TOFU_TRANSIENT_RETRIES:-2}"
  local delay="${TOFU_TRANSIENT_DELAY:-20}"
  local attempt=0 rc out
  out="$(mktemp)"
  while :; do
    rc=0
    # pipefail (set by the caller) makes the pipeline's status tofu's, not tee's.
    # stderr is merged so the error text can be matched; it still reaches the log.
    "${TOFU_BIN:-tofu}" "$@" 2>&1 | tee "$out" || rc=$?
    if [[ $rc -eq 0 ]]; then
      break
    fi
    if (( attempt >= retries )) || ! grep -qE "$TOFU_TRANSIENT_PATTERN" "$out"; then
      break
    fi
    attempt=$((attempt + 1))
    echo "::warning::tofu ${1:-} hit a transient API error (502/503/504 or 'authentik starting'); retry ${attempt}/${retries} in $((delay * attempt))s"
    sleep "$((delay * attempt))"
  done
  rm -f "$out"
  return "$rc"
}
