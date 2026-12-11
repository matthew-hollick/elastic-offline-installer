#!/usr/bin/env bash
# Download support tooling for the offline site into dist/tools/, all for
# linux/$TARGET_ARCH and pinned in Taskfile.yaml:
#  - Elastic support-diagnostics (the tool Elastic Support asks for when
#    capturing full cluster/platform state — unzip on a node and run
#    support-diagnostics.sh)
#  - a Temurin JRE tarball (support-diagnostics is a Java tool; ES nodes
#    have a bundled JDK, this covers hosts that don't)
#  - the elastic-package CLI, so custom integrations can also be built
#    inside the offline environment
#  - kubectl, helm, kustomize and k9s
# Also copies the deploy-side helper scripts, and the audit profile (with
# its version defaults filled in) to dist/audit/.
set -euo pipefail
# shellcheck source=SCRIPTDIR/lib.sh
source "$(dirname "$0")/lib.sh"

for v in DIAG_VERSION JRE_RELEASE ELASTIC_PACKAGE_VERSION KUBECTL_VERSION HELM_VERSION \
         KUSTOMIZE_VERSION K9S_VERSION STACK_VERSION AUDITOR_VERSION; do
  [[ -n "${!v:-}" ]] || { echo "error: $v is required (set in Taskfile.yaml)" >&2; exit 1; }
done
TARGET_ARCH="${TARGET_ARCH:-amd64}"
APT_CODENAME="${APT_CODENAME:-stable}"
OUT_DIR="$(realpath -m "${OUT_DIR:-dist/tools}")"

case "$TARGET_ARCH" in
  amd64) jre_arch=x64 ;;
  arm64) jre_arch=aarch64 ;;
  *) echo "error: unsupported TARGET_ARCH '$TARGET_ARCH' (amd64|arm64)" >&2; exit 1 ;;
esac

mkdir -p "$OUT_DIR"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# get <url> <dest>: fetch unless <dest> already exists
get() {
  if [[ -f "$2" ]]; then echo "  exists: $(basename "$2")"; else fetch "$1" "$2"; fi
}

# --- support-diagnostics ----------------------------------------------------
echo "== support-diagnostics $DIAG_VERSION"
zip="diagnostics-${DIAG_VERSION#v}-dist.zip"
base="https://github.com/elastic/support-diagnostics/releases/download/${DIAG_VERSION}"
get "$base/$zip" "$OUT_DIR/$zip"
fetch "$base/$zip.sha256" "$OUT_DIR/$zip.sha256"
(cd "$OUT_DIR" && sha256sum -c "$zip.sha256")

# --- Temurin JRE --------------------------------------------------------------
# The asset name, link and sha256 for the pinned release come from the Adoptium API.
echo "== temurin JRE $JRE_RELEASE (linux/$jre_arch)"
asset=$(curl -fsSL "https://api.adoptium.net/v3/assets/release_name/eclipse/${JRE_RELEASE//+/%2B}?architecture=$jre_arch&heap_size=normal&image_type=jre&os=linux")
read -r jre_name jre_link jre_sum < <(python3 -c '
import json, sys
p = json.load(sys.stdin)["binaries"][0]["package"]
print(p["name"], p["link"], p["checksum"])
' <<<"$asset")
get "$jre_link" "$OUT_DIR/$jre_name"
echo "$jre_sum  $OUT_DIR/$jre_name" | sha256sum -c -

# --- elastic-package CLI --------------------------------------------------------
echo "== elastic-package $ELASTIC_PACKAGE_VERSION (linux/$TARGET_ARCH)"
epver="${ELASTIC_PACKAGE_VERSION#v}"
epbase="https://github.com/elastic/elastic-package/releases/download/${ELASTIC_PACKAGE_VERSION}"
eptar="elastic-package_${epver}_linux_${TARGET_ARCH}.tar.gz"
fetch "$epbase/$eptar" "$tmp/$eptar"
fetch "$epbase/elastic-package_${epver}_checksums.txt" "$tmp/checksums.txt"
line=$(grep "  $eptar\$" "$tmp/checksums.txt")
case "$(awk '{print length($1)}' <<<"$line")" in
  64)  sum=sha256sum ;;
  128) sum=sha512sum ;;
  *) echo "error: unexpected checksum format" >&2; exit 1 ;;
esac
(cd "$tmp" && echo "$line" | $sum -c -)
tar -xzf "$tmp/$eptar" -C "$OUT_DIR" elastic-package
chmod +x "$OUT_DIR/elastic-package"

# --- kubernetes CLIs ----------------------------------------------------------
# Single static binaries, each verified against its upstream sha256. Also the
# aux binaries checkov needs for its helm/kustomize/kubernetes frameworks.
# sha256 for <file> from a checksum list (or a bare-hash .sha256 file)
sha256_of() { curl -fsSL --retry 2 --connect-timeout 30 "$1" | awk -v f="$2" 'NF == 1 || $2 == f { print $1; exit }'; }
# <name> <version> <url> <sha256> [member of the .tar.gz at <url>]
k8s_tool() {
  local name=$1 ver=$2 url=$3 want=$4 member=${5:-} f="$tmp/$1.download"
  echo "== $name $ver (linux/$TARGET_ARCH)"
  [[ -n "$want" ]] || { echo "error: no sha256 published for $name $ver" >&2; exit 1; }
  fetch "$url" "$f"
  echo "$want  $f" | sha256sum -c --quiet -
  if [[ -n "$member" ]]; then
    tar -xzf "$f" -C "$tmp" "$member"
    f="$tmp/$member"
  fi
  install -m 0755 "$f" "$OUT_DIR/$name"
}

u="https://dl.k8s.io/release/$KUBECTL_VERSION/bin/linux/$TARGET_ARCH/kubectl"
k8s_tool kubectl "$KUBECTL_VERSION" "$u" "$(sha256_of "$u.sha256" kubectl)"

t="helm-$HELM_VERSION-linux-$TARGET_ARCH.tar.gz"
k8s_tool helm "$HELM_VERSION" "https://get.helm.sh/$t" \
  "$(sha256_of "https://get.helm.sh/$t.sha256sum" "$t")" "linux-$TARGET_ARCH/helm"

t="kustomize_${KUSTOMIZE_VERSION}_linux_${TARGET_ARCH}.tar.gz"
u="https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize%2F$KUSTOMIZE_VERSION"
k8s_tool kustomize "$KUSTOMIZE_VERSION" "$u/$t" "$(sha256_of "$u/checksums.txt" "$t")" kustomize

t="k9s_Linux_${TARGET_ARCH}.tar.gz"
u="https://github.com/derailed/k9s/releases/download/$K9S_VERSION"
k8s_tool k9s "$K9S_VERSION" "$u/$t" "$(sha256_of "$u/checksums.sha256" "$t")" k9s

# --- deploy-side helper scripts --------------------------------------------
# import_cvelist.py bulk-loads the mirrored cvelistV5 corpus (feeds/cve/) into
# an ES index for offline CVE lookup and enrich. vulnscan.py + units scan
# osquery package inventory with the trivy container and index findings.
install -m 0755 files/tools/import_cvelist.py "$OUT_DIR/import_cvelist.py"
install -m 0755 files/tools/vulnscan.py "$OUT_DIR/vulnscan.py"
install -m 0755 files/tools/push_containers.sh "$OUT_DIR/push_containers.sh"
install -m 0644 files/tools/vulnscan.service files/tools/vulnscan.timer "$OUT_DIR/"
echo "== copied import_cvelist.py, vulnscan.{py,service,timer}, push_containers.sh"

# InSpec/Cinc Auditor smoke-test profile for the deployed endpoints
AUDIT_DIR="$(dirname "$OUT_DIR")/audit"
rm -rf "$AUDIT_DIR"
cp -r files/audit "$AUDIT_DIR"
sed -i -e "s/@STACK_VERSION@/$STACK_VERSION/" -e "s/@TARGET_ARCH@/$TARGET_ARCH/" \
       -e "s/@APT_CODENAME@/$APT_CODENAME/" "$AUDIT_DIR/inspec.yml"
sed -i "s/@AUDITOR_VERSION@/$AUDITOR_VERSION/" "$AUDIT_DIR/run.sh"
echo "== copied audit profile to $AUDIT_DIR (stack $STACK_VERSION, $TARGET_ARCH, auditor $AUDITOR_VERSION)"
