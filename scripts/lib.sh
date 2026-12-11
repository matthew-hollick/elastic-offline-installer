# shellcheck shell=bash
# Shared helpers, sourced by the download/build scripts:
#   source "$(dirname "$0")/lib.sh"

# fetch <url> <dest>: download to <dest>.part, then rename. -C - resumes the
# .part across the 5 attempts; --retry-all-errors covers CURLE_RECV_ERROR
# (56), which --retry alone doesn't retry on.
fetch() {
  local url="$1" dest="$2" attempt
  mkdir -p "$(dirname "$dest")"
  for attempt in 1 2 3 4 5; do
    if curl -fsSL -C - --retry 2 --retry-all-errors --connect-timeout 30 \
         -o "$dest.part" "$url"; then
      mv "$dest.part" "$dest"
      return
    fi
    echo "  attempt $attempt/5 failed ($(basename "$dest")); retrying" >&2
    sleep "$((attempt * 3))"
  done
  rm -f "$dest.part"
  echo "error: download failed: $url" >&2
  return 1
}
