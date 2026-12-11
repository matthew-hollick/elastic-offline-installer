#!/usr/bin/env bash
# Build a signed apt repository from the stack .debs already mirrored by
# download:ear, so the Ubuntu servers can `apt install elasticsearch` etc.
# straight from the EAR.
#
# Layout produced (OUT_DIR, served at <scheme>://<ear-host>/apt):
#   dists/<codename>/{InRelease,Release,Release.gpg,main/binary-<arch>/...}
#   pool/main/<x>/<pkg>/<pkg>_<ver>_<arch>.deb  (hardlinks into ../downloads)
#   ear.gpg  ear.asc                             (public signing key)
#
# Client side:
#   deb [signed-by=/etc/apt/keyrings/ear.gpg] <scheme>://<ear-host>/apt stable main
#
# reprepro's own state (conf/, db/) lives in STATE_DIR, outside the docroot.
# The repo is rebuilt from scratch each run so it always holds exactly the
# STACK_VERSION debs; pool files are then replaced by hardlinks to the
# downloads/ originals so the bundle doesn't carry every deb twice (tar
# stores a hardlink once; use `rsync -aH` to keep them linked on deploy).
#
# Env knobs:
#   APT_GPG_KEY_ID  signing key (required; gpg --list-secret-keys --keyid-format long)
#   STACK_VERSION   which debs to include (required)
#   TARGET_ARCH     deb arch (default amd64)
#   APT_CODENAME    suite/codename (default stable, as upstream)
#   APT_COMPONENT   component (default main)
#   EAR_DIR         EAR root holding downloads/ (default dist/ear)
#   OUT_DIR         repository root (default $EAR_DIR/apt)
#   STATE_DIR       reprepro conf/db (default .build/apt)
set -euo pipefail

APT_GPG_KEY_ID="${APT_GPG_KEY_ID:-}"
STACK_VERSION="${STACK_VERSION:?STACK_VERSION is required}"
TARGET_ARCH="${TARGET_ARCH:-amd64}"
APT_CODENAME="${APT_CODENAME:-stable}"
APT_COMPONENT="${APT_COMPONENT:-main}"
EAR_DIR="$(realpath -m "${EAR_DIR:-dist/ear}")"
OUT_DIR="$(realpath -m "${OUT_DIR:-$EAR_DIR/apt}")"
STATE_DIR="$(realpath -m "${STATE_DIR:-.build/apt}")"

[[ -n "$APT_GPG_KEY_ID" ]] || {
  echo "error: APT_GPG_KEY_ID is not set — set it in Taskfile.yaml (or task build:apt APT_GPG_KEY_ID=<id>)" >&2
  echo "       list candidates with: gpg --list-secret-keys --keyid-format long" >&2
  exit 1
}
for c in reprepro gpg dpkg-deb sha512sum; do
  command -v "$c" >/dev/null || { echo "error: '$c' not found (reprepro: sudo apt install reprepro)" >&2; exit 1; }
done
gpg --list-secret-keys "$APT_GPG_KEY_ID" >/dev/null 2>&1 \
  || { echo "error: no secret key '$APT_GPG_KEY_ID' in the gpg keyring" >&2; exit 1; }

# reprepro signs via gpgme, which can't show a passphrase prompt of its own
# (pinentry times out). Point pinentry at our terminal and unlock the key
# up front so gpg-agent has the passphrase cached when reprepro signs.
if [[ -t 0 ]]; then GPG_TTY="$(tty)"; export GPG_TTY; fi
echo "== unlocking signing key $APT_GPG_KEY_ID (gpg may ask for its passphrase)"
echo unlock | gpg --local-user "$APT_GPG_KEY_ID" --clearsign >/dev/null || {
  echo "error: could not sign with '$APT_GPG_KEY_ID' — run from a terminal so gpg can prompt," >&2
  echo "       or unlock it first: echo | gpg -u $APT_GPG_KEY_ID --clearsign >/dev/null" >&2
  exit 1
}

mapfile -t debs < <(find "$EAR_DIR/downloads" -name "*-${STACK_VERSION}-${TARGET_ARCH}.deb" 2>/dev/null | sort)
(( ${#debs[@]} )) || { echo "error: no *-${STACK_VERSION}-${TARGET_ARCH}.deb under $EAR_DIR/downloads — run task download:ear" >&2; exit 1; }

echo "== apt repo $APT_CODENAME/$APT_COMPONENT ($TARGET_ARCH), key $APT_GPG_KEY_ID -> $OUT_DIR"

echo "== verifying sha512 of ${#debs[@]} debs"
for d in "${debs[@]}"; do
  (cd "$(dirname "$d")" && sha512sum -c "$(basename "$d").sha512")
done

rm -rf "$STATE_DIR" "$OUT_DIR/dists" "$OUT_DIR/pool"
mkdir -p "$STATE_DIR/conf" "$OUT_DIR"
cat > "$STATE_DIR/conf/distributions" <<EOF
Origin: EAR
Label: Elastic offline mirror
Codename: $APT_CODENAME
Suite: $APT_CODENAME
Architectures: $TARGET_ARCH
Components: $APT_COMPONENT
Description: Elastic Stack $STACK_VERSION debs mirrored for offline install
SignWith: $APT_GPG_KEY_ID
EOF

rr=(reprepro --silent --confdir "$STATE_DIR/conf" --dbdir "$STATE_DIR/db"
    --listdir "$STATE_DIR/lists" --logdir "$STATE_DIR/logs" --outdir "$OUT_DIR")

echo "== including debs"
"${rr[@]}" -C "$APT_COMPONENT" includedeb "$APT_CODENAME" "${debs[@]}"

echo "== hardlinking pool -> downloads"
for d in "${debs[@]}"; do
  pkg=$(dpkg-deb -f "$d" Package)
  # shellcheck disable=SC2016  # ${$filekey} is a reprepro format var
  pool="$OUT_DIR/$("${rr[@]}" -C "$APT_COMPONENT" -A "$TARGET_ARCH" \
           --list-format '${$filekey}\n' list "$APT_CODENAME" "$pkg")"
  if ! cmp -s "$d" "$pool"; then
    echo "error: pool file for $pkg missing or differs from $d" >&2; exit 1
  fi
  ln -f "$d" "$pool"
  echo "  ${pool#"$OUT_DIR"/} -> ${d#"$EAR_DIR"/}"
done

gpg --export "$APT_GPG_KEY_ID" > "$OUT_DIR/ear.gpg"
gpg --armor --export "$APT_GPG_KEY_ID" > "$OUT_DIR/ear.asc"

echo "== checking repository"
"${rr[@]}" check "$APT_CODENAME"
"${rr[@]}" checkpool fast
"${rr[@]}" list "$APT_CODENAME"
echo "== wrote $OUT_DIR (dists/, pool/, ear.gpg, ear.asc)"
