#!/usr/bin/env python3
"""Warn when a newer upstream version exists than the Taskfile vars pin.

Read-only — prints a table; exits 1 if anything is behind (use it in CI or
before a bundle refresh). Sources: GitHub releases, GitLab releases, Docker
Hub tags, the Adoptium API and the Elastic artifacts versions API.
"""

import json
import re
import sys
import urllib.parse
import urllib.request
from pathlib import Path

TASKFILE = Path(__file__).resolve().parent.parent / "Taskfile.yaml"
UA = {"User-Agent": "elastic-offline-installer"}

# var name -> (kind, locator)
#   github  : "owner/repo"         -> releases/latest .tag_name
#   gitlab  : "group/project"      -> releases[0] .tag_name
#   dockerhub: "namespace/repo"    -> highest x.y.z tag
#   adoptium: None                 -> newest GA release of the pinned feature
#   elastic : None                 -> latest 9.x on artifacts-api
SOURCES = {
    "STACK_VERSION": ("elastic", None),
    "SNMP_EXPORTER_VERSION": ("github", "prometheus/snmp_exporter"),
    "TRIVY_VERSION": ("github", "aquasecurity/trivy"),
    "CHECKOV_VERSION": ("github", "bridgecrewio/checkov"),
    "KSM_VERSION": ("github", "kubernetes/kube-state-metrics"),
    "GITLAB_RUNNER_VERSION": ("gitlab", "gitlab-org/gitlab-runner"),
    "AUDITOR_VERSION": ("dockerhub", "cincproject/auditor"),
    "VENOM_VERSION": ("github", "ovh/venom"),
    "SKOPEO_VERSION": ("github", "containers/skopeo"),
    "BUILDAH_VERSION": ("github", "containers/buildah"),
    "CADDY_VERSION": ("github", "caddyserver/caddy"),
    "DIAG_VERSION": ("github", "elastic/support-diagnostics"),
    "JRE_RELEASE": ("adoptium", None),
    "ELASTIC_PACKAGE_VERSION": ("github", "elastic/elastic-package"),
    "EPR_VERSION": ("github", "elastic/package-registry"),
    "DOCS_BUILDER_VERSION": ("github", "elastic/docs-builder"),
    "PANDOC_VERSION": ("github", "jgm/pandoc"),
    "TYPST_VERSION": ("github", "typst/typst"),
    "KUBECTL_VERSION": ("github", "kubernetes/kubernetes"),
    "HELM_VERSION": ("github", "helm/helm"),
    "KUSTOMIZE_VERSION": ("github", "kubernetes-sigs/kustomize"),
    "K9S_VERSION": ("github", "derailed/k9s"),
}


def get_json(url: str):
    req = urllib.request.Request(url, headers=UA)
    with urllib.request.urlopen(req, timeout=30) as r:
        return json.load(r)


def taskfile_vars() -> dict:
    vars_ = {}
    in_vars = False
    for line in TASKFILE.read_text().splitlines():
        if line == "vars:":
            in_vars = True
            continue
        if in_vars:
            if line.strip() and not line.startswith((" ", "\t")):
                break  # dedented out of the vars block
            m = re.match(r"^  (\w+):\s*\"?([^\"\s]+)", line)
            if m:
                vars_[m.group(1)] = m.group(2)
    return vars_


def latest(kind: str, loc: str | None, cur: str) -> str | None:
    if kind == "github":
        tag = get_json(
            f"https://api.github.com/repos/{loc}/releases/latest"
        ).get("tag_name")
        # monorepo tags carry a module prefix (kustomize/v5.8.3)
        return tag.rsplit("/", 1)[-1] if tag else tag
    if kind == "gitlab":
        rels = get_json(
            f"https://gitlab.com/api/v4/projects/{loc.replace('/', '%2F')}/releases"
        )
        return max((r["tag_name"] for r in rels), key=version_key, default=None)
    if kind == "dockerhub":
        tags = get_json(
            f"https://hub.docker.com/v2/repositories/{loc}/tags?page_size=100"
        )["results"]
        semver = [t["name"] for t in tags if re.fullmatch(r"\d+\.\d+\.\d+", t["name"])]
        return max(semver, key=version_key, default=None)
    if kind == "adoptium":
        feature = int(re.match(r"jdk-(\d+)", cur).group(1))
        rng = urllib.parse.quote(f"[{feature},{feature + 1})")
        rels = get_json(
            "https://api.adoptium.net/v3/info/release_names?release_type=ga"
            f"&vendor=eclipse&version={rng}&sort_order=DESC&page_size=1"
        )["releases"]
        return rels[0] if rels else None
    if kind == "elastic":
        data = get_json("https://artifacts-api.elastic.co/v1/versions")
        nines = [
            v for v in data.get("versions", [])
            if re.fullmatch(r"9\.\d+\.\d+", v)
        ]
        return max(nines, key=version_key, default=None)
    return None


def version_key(v: str) -> list:
    # strip any non-numeric prefix (v1.2.3, jdk-21.0.13.1+2)
    parts = re.split(r"[.+-]", re.sub(r"^\D+", "", v))
    return [int(x) if x.isdigit() else 0 for x in parts]


def main() -> int:
    pinned = taskfile_vars()
    rows, behind = [], False
    for name, (kind, loc) in SOURCES.items():
        cur = pinned.get(name)
        if cur is None:
            continue
        try:
            new = latest(kind, loc, cur)
        except Exception as e:  # noqa: BLE001 - report the failure, keep checking
            rows.append((name, cur, f"check failed: {e}", "?"))
            continue
        state = "ok"
        if cur == "latest":
            state = f"-> {new}"
        elif new and version_key(new) > version_key(cur):
            state, behind = f"UPDATE -> {new}", True
        rows.append((name, cur, new or "?", state))

    width = max(len(r[0]) for r in rows)
    for name, cur, new, state in rows:
        print(f"{name:<{width}}  pinned={cur:<10} latest={new:<14} {state}")
    return 1 if behind else 0


if __name__ == "__main__":
    sys.exit(main())
