# Elastic offline installer

Downloads everything needed to install and run the Elastic Stack (currently **9.6.0**) in an air-gapped environment, and packages it into one tar file to carry across.

The bundle provides:

- **EAR** (Elastic Artifact Registry) — a static mirror of `artifacts.elastic.co`, served by Caddy: stack debs plus a signed apt repo, agent and beat binaries, Elastic Defend artifacts, GeoIP databases, ML models and threat/vulnerability feeds.
- **EPR** (Elastic Package Registry) — [package-registry](https://github.com/elastic/package-registry) with every integration from `epr.elastic.co`.
- Container images, CLIs and a smoke-test profile for the offline side.

Elastic's references: [air-gapped install](https://www.elastic.co/docs/deploy-manage/deploy/self-managed/air-gapped-install), [Fleet air-gapped](https://www.elastic.co/docs/reference/fleet/air-gapped), [Debian package install](https://www.elastic.co/docs/deploy-manage/deploy/self-managed/install-elasticsearch-with-debian-package). The targets are Ubuntu servers.

## Quick start

Build host: Linux with Docker, [mise](https://mise.jdx.dev), `reprepro` and a GPG key to sign the apt repo.

```bash
mise install                                # task, go, python, shellcheck, ...
sudo apt install reprepro                   # mise has no reprepro backend
gpg --list-secret-keys --keyid-format long  # then set APT_GPG_KEY_ID in Taskfile.yaml
task all                                    # download + build + package
```

`task all` writes `elastic-offline-bundle-<version>-<YYYY-MM-DD>-<NN>.tar` (about 10 GB for 9.6.0). Signing the apt repo asks for the key's passphrase. If other output hides the prompt, unlock the key first: `echo | gpg -u <key-id> --clearsign >/dev/null`.

## Configuration

Every setting is a var at the top of `Taskfile.yaml`. Override one on the command line, e.g. `task download:ear TARGET_ARCH=arm64`.

| Var | Purpose |
|---|---|
| `STACK_VERSION` | Elastic Stack version |
| `TARGET_ARCH` | Target servers' arch for debs, tarballs and Caddy (`amd64` or `arm64`) |
| `CONTAINER_PLATFORM` | Platform of the exported container images; follows `TARGET_ARCH` |
| `APT_GPG_KEY_ID`, `APT_CODENAME` | apt repo signing key and suite |
| `CONTAINERS` | The managed container list — see [Containers](#distcontainers) |
| `ML_MODELS` | Models fetched by `task download:models` |
| `*_VERSION`, `JRE_RELEASE` | Pins for everything else |

Everything shipped for the targets follows `TARGET_ARCH`: debs, agent tarballs, Caddy, package-registry, the `dist/tools` CLIs and the container images.

`task check:versions` compares the pins with upstream releases and exits non-zero if any is behind; run it before refreshing a bundle.

## Tasks

| Task | What it does |
|---|---|
| `task all` | `download`, `build`, `package` |
| `task download` | All the `download:*` tasks below except the opt-in ones |
| `download:ear` | Stack artifacts, Elastic GPG key, Defend artifacts, GeoIP → `dist/ear` |
| `download:integrations` | Integration zips + signatures → `dist/epr/packages` (`-- nginx system` limits it to those packages) |
| `download:containers` | The `CONTAINERS` list → `dist/containers` |
| `download:webserver` | Caddy, Caddyfile and unit → `dist/web` |
| `download:tools` | CLIs and scripts → `dist/tools`; audit profile → `dist/audit` |
| `download:feeds` | Third-party feeds → `dist/ear/feeds` |
| `download:models` | Opt-in: ML models → `dist/ear/models` |
| `task build` | `build:apt` (asks for the key passphrase first), then `build:epr` |
| `build:epr` | Compile package-registry for `TARGET_ARCH` → `dist/epr` |
| `build:apt` | Signed apt repo of the stack debs → `dist/ear/apt` (re-run after a `STACK_VERSION` bump) |
| `build:epr-image` | Opt-in: EPR image with every integration baked in → `dist/containers/elastic` (privileged Docker) |
| `build:docs` | Opt-in, linux/amd64 build hosts only: the Elastic docs site → `dist/ear/docs` |
| `build:integration -- <git-url> [subdir] [ref]` | Build a custom integration zip into `dist/epr/packages` |
| `task package` | Verify checksums, record `dist/manifest.json`, tar `dist/` |
| `package:delta` | Tar only what is new or changed since the last package — see [Incremental updates](#incremental-updates) |
| `manifest`, `manifest:diff`, `manifest:verify` | Write, diff or re-check `dist/manifest.json` |
| `verify` | Check the sha512 of everything in `dist/ear` |
| `docs:pdf` | Render this README as an A4 PDF → `dist/docs` |
| `ear:dev` | Serve `dist/ear` on <http://localhost:9988> with the production Caddy rules |
| `check:versions` | Compare pins with upstream |
| `clean` | Remove `dist/` (except `manifest.json`) and bundle tars |

Downloads are incremental: every downloader skips files already in `dist/`, so a re-run after a version bump fetches only what is new. Delete a file to force a refetch.

## What's in the bundle

### `dist/ear` — the EAR webroot

`dist/ear/` mirrors the upstream URL space 1:1 (`dist/ear/downloads/` is `artifacts.elastic.co/downloads/`), so it can be used directly as Fleet's agent binary download source.

- `downloads/` — debs for elasticsearch, kibana, logstash and elastic-agent (`TARGET_ARCH`), plus linux tar.gz and windows zip for every agent-downloadable component: elastic-agent, [fleet-server](https://www.elastic.co/docs/reference/fleet/fleet-server), apm-server, auditbeat, filebeat, heartbeat, metricbeat, osquerybeat, packetbeat, endpoint-security (Elastic Defend), cloudbeat (linux only) and winlogbeat (windows only). Every file comes with its `.sha512` and `.asc`, and `download:ear` checks every signature against Elastic's key.
- `downloads/endpoint/` — Elastic Defend's client-side detection artifacts (malware signatures, behavioural models, trust and block lists; *not* the SIEM rules), mirrored from `artifacts.security.elastic.co` per the [offline endpoints guide](https://www.elastic.co/docs/solutions/security/configure-elastic-defend/configure-offline-endpoints-air-gapped-environments): `manifest/artifacts-<stack>.zip` plus content-addressed blobs (filename = sha256, verified at download).
- `GPG-KEY-elasticsearch` — Elastic's signing key, so the `.asc` signatures can be checked offline.
- `apt/` — a signed apt repository (`stable main`, built with [reprepro](https://salsa.debian.org/debian/reprepro)) holding the `STACK_VERSION` debs, so servers can `apt install elasticsearch kibana logstash elastic-agent`. Signed with *your* key (`APT_GPG_KEY_ID`); the public half is at `apt/ear.gpg` and `apt/ear.asc`. Pool files are hardlinks to the `downloads/` debs, so the bundle carries each deb once. reprepro's own `conf/` and `db/` stay in `.build/apt`.
- `geoip/` — GeoLite2 databases plus a rewritten `database.json` for `ingest.geoip.downloader.endpoint` ([ingest settings](https://www.elastic.co/docs/reference/elasticsearch/configuration-reference/ingest-settings), [geoip processor](https://www.elastic.co/docs/reference/enrich-processor/geoip-processor)). Many integrations' geoip and enrich pipelines fail silently without it.
- `models/` — opt-in ML models (`task download:models`). `ML_MODELS` defaults to `elser_model_2_linux-x86_64` (275 MB); also available are `elser_model_2` (438 MB, any arch), `multilingual-e5-small[_linux-x86_64]` (423–482 MB) and `rerank-v1` (777 MB). See [ELSER](https://www.elastic.co/docs/explore-analyze/machine-learning/nlp/ml-nlp-elser).
- `feeds/` — third-party feeds; see [Feeds](#feeds).
- `docs/` — opt-in Elastic documentation site; see [Documentation mirror](#documentation-mirror).

### `dist/epr` — the package registry

package-registry built from source, so it runs without Docker, plus `config.yml`, `epr.service` and `packages/` (every integration's latest version and signature from `epr.elastic.co` — the [integrations catalog](https://www.elastic.co/docs/reference/integrations)). `task build:epr-image` also builds it as a container image.

### `dist/containers`

Images exported for `CONTAINER_PLATFORM` as `dist/containers/<project>/<name>-<tag>.tar.gz`. The set is the `CONTAINERS` var: one `<project>:<local-name>:<upstream-ref>:<tag>` per line, where `project` is both the directory and the Harbor project it is pushed to. Add a line to add an image.

| Project | Image | Purpose |
|---|---|---|
| elastic | Elastic Agent | Also covers containerised Fleet Server (there is no separate image) |
| elastic | [Logstash](https://www.elastic.co/docs/reference/logstash) | |
| elastic | Elastic Maps Server (`elastic-maps-server-ubi`) | [Offline Kibana maps](https://www.elastic.co/guide/en/kibana/current/maps-connect-to-ems.html) |
| elastic | `elastic-epr` (opt-in, `task build:epr-image`) | package-registry with every integration baked in — Elastic's recommended "distribution" image |
| monitoring | Prometheus SNMP exporter | |
| monitoring | [kube-state-metrics](https://github.com/kubernetes/kube-state-metrics) | Kubernetes object state for the agent's kubernetes integration |
| security | [trivy](https://github.com/aquasecurity/trivy) | Vulnerability and misconfiguration scanner; uses the mirrored DBs in `feeds/trivy/` |
| security | [checkov](https://github.com/bridgecrewio/checkov) | IaC policy scanner; checks ship in the image, nothing to mirror. Its helm/kustomize/kubernetes frameworks need the CLIs in `dist/tools/` |
| ci | [GitLab Runner](https://docs.gitlab.com/runner/) | CI pipelines on the offline side |
| audit | [Cinc Auditor](https://cinc.sh/) | Open-source build of Chef InSpec; runs `dist/audit` |
| audit | [venom](https://github.com/ovh/venom) | Integration-test runner (HTTP/exec/DB assertions from YAML) |
| tools | [skopeo](https://github.com/containers/skopeo), [buildah](https://github.com/containers/buildah) | So the image toolchain works offline too |

### `dist/tools`

- [support-diagnostics](https://github.com/elastic/support-diagnostics) — what Elastic Support asks for to capture full cluster state.
- A [Temurin JRE](https://adoptium.net/) — support-diagnostics is Java; ES nodes already have a JDK at `$ES_HOME/jdk`.
- [`elastic-package`](https://github.com/elastic/elastic-package) — build custom integrations offline ([package-spec](https://github.com/elastic/package-spec)).
- [`kubectl`](https://kubernetes.io/docs/reference/kubectl/), [`helm`](https://helm.sh/), [`kustomize`](https://kustomize.io/), [`k9s`](https://k9scli.io/) — pinned and sha256-verified. kubectl supports clusters within one minor version of itself, so pin `KUBECTL_VERSION` to suit your clusters.
- `import_cvelist.py` — loads the mirrored CVE List into Elasticsearch; see [Feeds](#feeds).
- `vulnscan.py`, `vulnscan.service`, `vulnscan.timer` — see [Vulnerability scanning](#vulnerability-scanning).
- `push_containers.sh` — pushes every image in `dist/containers/` to Harbor.

### `dist/audit`, `dist/web`, `dist/docs`

- `dist/audit/` — the smoke-test profile; see [Smoke testing](#smoke-testing).
- `dist/web/` — Caddy binary (`TARGET_ARCH`), `Caddyfile` and `ear.service`.
- `dist/docs/` — this guide as a PDF, if `task docs:pdf` was run.

## Deploying on the offline side

Unpack anywhere with `tar -xf <bundle>.tar`, then install each part.

### EAR (Caddy)

```bash
rsync -aH dist/ear/ /opt/ear/       # -H keeps the apt pool hardlinks; mind the trailing slash
rsync -a  dist/web/ /opt/ear-web/   # caddy binary, Caddyfile, ear.service
```

- Create the `caddy` user as described in `ear.service`, and replace `ear.internal` in the `Caddyfile` with the hostname in the certificate's SAN.
- TLS certificates are issued inside the offline environment: `cat server.crt ca-chain.pem > /opt/ear-web/tls/cert.pem`, with `key.pem` alongside (0600, owned by `caddy`). See Caddy's [`tls` directive](https://caddyserver.com/docs/caddyfile/directives/tls).
- Caddy serves the same content over both `https://` and `http://`. Elastic Agent cannot be given a custom CA for artifact downloads, so either add the CA to each host's system trust store or point agents at `http://`.

### apt clients (Ubuntu servers)

```bash
curl -fsSL <scheme>://<ear-fqdn>/apt/ear.gpg -o /etc/apt/keyrings/ear.gpg
echo "deb [signed-by=/etc/apt/keyrings/ear.gpg] <scheme>://<ear-fqdn>/apt stable main" > /etc/apt/sources.list.d/ear.list
apt update && apt install elasticsearch
```

Use `https://` only if the CA is in the server's system trust store.

### EPR

Either:

- **Binary:** `rsync -a dist/epr/ /opt/epr/`, create the `epr` user and install `epr.service` (listens on `:8080`).
- **Container** (if built with `task build:epr-image`): `gunzip -c dist/containers/elastic/elastic-epr-<version>.tar.gz | docker load`, then run it with the registry port published (see the podman/systemd example in [Elastic's air-gapped docs](https://www.elastic.co/docs/reference/fleet/air-gapped)).

Point Kibana at it with [`xpack.fleet.registryUrl`](https://www.elastic.co/docs/reference/kibana/configuration-reference/fleet-settings). Signature checks are off (`EPR_REQUIRE_PACKAGE_SIGNATURES=false`) because custom-built integrations are unsigned; Elastic's packages still carry their `.sig` files.

### Containers

Load one with `gunzip -c <file>.tar.gz | docker load`, or push them all to Harbor in one pass, each into the project named by its directory:

```bash
HARBOR=harbor.local dist/tools/push_containers.sh      # add -n for a dry run
# security/trivy-0.76.2.tar.gz -> harbor.local/security/trivy:0.76.2
```

### Pointing the stack at the EAR

| Consumer | Setting |
|---|---|
| Fleet agent binary download source | `<scheme>://<ear-fqdn>/downloads/` (the trailing slash matters: agents append `beats/...`) |
| Elastic Defend | In each Defend policy's advanced settings, set `advanced.artifacts.global.base_url` and its `<os>.` variants to `<scheme>://<ear-fqdn>`. Updates need the `ETag` header, which Caddy sends by default |
| GeoIP | `sed -i 's\|__EAR_BASE_URL__\|https://<ear-fqdn>\|' /opt/ear/geoip/database.json`, then `ingest.geoip.downloader.endpoint: https://<ear-fqdn>/geoip/database.json` in `elasticsearch.yml` (use `http://` if ES doesn't trust the EAR's CA) |
| ML models | `xpack.ml.model_repository: <scheme>://<ear-fqdn>/models/` in `elasticsearch.yml` ([ML settings](https://www.elastic.co/docs/reference/elasticsearch/configuration-reference/machine-learning-settings)); Kibana's Trained Models page then downloads from the EAR. Alternatively copy the files to `$ES_HOME/config/models/` on every master-eligible node and use `file://${path.home}/config/models/` |
| [CISA KEVs integration](https://www.elastic.co/docs/reference/integrations/cisa_kevs) | `url`: `<scheme>://<ear-fqdn>/feeds/cisa/known_exploited_vulnerabilities.json` |
| [ti_custom integration](https://www.elastic.co/docs/reference/integrations/ti_custom) | See [Serving TAXII feeds to ti_custom](#serving-taxii-feeds-to-ti_custom) |
| trivy | See [trivy databases](#trivy-databases) |

## Incremental updates

`task package` records every file in `dist/` (path, size, sha512, component) in `dist/manifest.json`, which ships inside the bundle.

To ship an update without carrying the whole bundle again: bump a version var, run `task download` (only new files are fetched), then `task package:delta`. That writes `elastic-offline-delta-<ver>-<timestamp>.tar` holding only new and changed files plus `manifest-delta.json` (what it contains and which baseline it was diffed against), and makes the current state the new baseline.

- A delta can't delete files on the target. Files removed from `dist/` are listed as `missing` by `task manifest:diff`, but stay on the target until removed there.
- `task clean` keeps `dist/manifest.json`, so clean → download → `package:delta` still diffs against the last shipped bundle. Delete it by hand to reset.
- Bundles are named `elastic-offline-bundle-<version>-<YYYY-MM-DD>-<NN>.tar`; `NN` counts that day's package runs (`.build/package-runs.json`).
- Bundles are plain `.tar`: the content is almost all pre-compressed, gzip made it *larger* and minutes slower, and `tar -xf` needs nothing extra on the target.

## Feeds

`task download:feeds` mirrors third-party feeds into `dist/ear/feeds/` so integrations that can be repointed work offline. The config is `files/feeds.json`; each entry has `name`, `type`, `url`, optional `dest` (relative to `feeds/`), `enabled`, `description` and `auth`.

Feed types:

- `file` — download `url` verbatim to `dest` (e.g. CISA KEV). `.json` files are validated.
- `taxii` — pull a TAXII 2.x collection: `url` is the API root and `collection` a title substring or exact id; or point `url` straight at `.../collections/<id>/objects/`. All pages are followed and flattened to `{"objects": [...]}` at `dest` (default `taxii/<name>.json`). `taxii_version` defaults to `2.1`; `limit` sets the page size.
- `github-release-asset` — download the first asset of `repo`'s latest release whose name matches the `asset` regex (for names that embed a date). `dest` is a directory; the remote filename is kept.
- `oci-artifact` — pull the first layer of an OCI artifact (`registry`/`repo`/`tag`) and verify its digest, e.g. `trivy-db:2`.

`"skip_if_exists": true` skips a feed whose file already exists — useful for large date-versioned files.

Auth is per feed. **A feed whose env var is unset is skipped, not failed**, so keyed feeds can stay in the config until the key is exported:

```json
"auth": { "type": "header", "env": "MY_FEED_KEY", "header": "Authorization", "prefix": "Bearer " }
"auth": { "type": "basic", "username": "guest", "password": "guest" }
"auth": { "type": "basic", "username_env": "FEED_USER", "password_env": "FEED_PASS" }
```

Enabled by default: CISA KEV, the CVE List V5 baseline and the two trivy DBs. Shipped as `enabled: false`: abuse.ch URLhaus and ThreatFox via [Anomali Limo](https://limo.anomali.com/) (free TAXII 2.x, guest/guest), MITRE ATT&CK, an OpenCTI collection and a keyed template. Feeds are point-in-time snapshots; re-run `task download:feeds` and redeploy to refresh.

**OpenCTI:** set `url` to your instance's `/taxii2/root` and `collection` to a collection's name or UUID (*Data → Data sharing → TAXII Collections*, filtered as you like), and export `OPENCTI_TOKEN` (a profile API key). This is the recommended pattern: OpenCTI aggregates your upstream feeds on the connected side, you curate one collection, and this task mirrors it. The `ti_opencti` integration itself can't be mirrored — it needs a live OpenCTI GraphQL API.

### CVE List V5

`cvelistv5` (~700 MB) mirrors the nightly `*_all_CVEs_at_midnight.zip.zip` into `feeds/cve/`; the dated filename means same-day re-runs skip it. It unzips to a `cves.zip` of one CVE JSON 5.0 record per file. Offline uses:

- **Search it in ES:** `dist/tools/import_cvelist.py` streams the zip and bulk-indexes one doc per CVE (`_id` = CVE id, ECS `vulnerability.*` plus `cve.*` fields; REJECTED records skipped) into a dated index, then moves an alias. CISA's ADP data adds KEV status and SSVC scores.
  `python3 import_cvelist.py --es https://es:9200 --index cvelist-2026.11.24 --alias cvelist --ca-cert ca.crt /opt/ear/feeds/cve/2026-11-24_all_CVEs_at_midnight.zip.zip`
- **Enrich findings:** a `match` enrich policy on the `cvelist` alias keyed by `vulnerability.id` adds CVE details to scanner findings (Tenable, Qualys, Wazuh) at ingest. The policy is in `import_cvelist.py --help`.
- **Local tools:** serve the zip as-is to anything that reads a CVE JSON 5 mirror.

`ti_custom` doesn't fit here: CVE records aren't STIX indicators.

### trivy databases

`feeds/trivy/db.tar.gz` is `trivy-db:2` (~140 MB) and `java-db.tar.gz` is `trivy-java-db:1` (~960 MB, needed for jar/pom scans). Both refresh on every `task download:feeds`. Seed each scanner host's cache, then run trivy fully offline:

```bash
mkdir -p ~/.cache/trivy/{db,java-db}
curl -s <scheme>://<ear-fqdn>/feeds/trivy/db.tar.gz | tar -xz -C ~/.cache/trivy/db/
curl -s <scheme>://<ear-fqdn>/feeds/trivy/java-db.tar.gz | tar -xz -C ~/.cache/trivy/java-db/
TRIVY_SKIP_DB_UPDATE=true TRIVY_SKIP_JAVA_DB_UPDATE=true trivy fs /path/to/target
```

### Serving TAXII feeds to ti_custom

[ti_custom](https://www.elastic.co/docs/reference/integrations/ti_custom)'s CEL input GETs `url` and maps `body.objects[]` into events — exactly the shape `download:feeds` writes. Configure:

- `url` → `<scheme>://<ear-fqdn>/feeds/taxii/<name>.json`
- `enable_taxii` → on, but **leave `initial_interval` empty**: when set, it appends `/?added_after=...`, which 404s on a static file. Each `interval` then re-fetches the whole snapshot.
- `restrict_stix` → `true`.
- `feed_name`, `ioc_expiration_duration` → as you like.

Indicators land in `logs-ti_custom.*` and feed [indicator-match rules](https://www.elastic.co/docs/solutions/security/detect-and-alert/indicator-match). Alternatively, ti_custom's `filestream` input reads a STIX file placed on the agent host, with no EAR involved.

## Vulnerability scanning

`vulnscan.py` turns osquery package inventory into CVE findings centrally, with no scanner on each host:

1. Pulls each host's latest package rows from `logs-osquery_manager.result-*` (best with pack queries set to `"snapshot": true`; `--lookback`, default 36h, must exceed the pack interval).
2. Writes a CycloneDX SBOM per host, with `distro`/`arch` purl qualifiers (`pkg:deb/ubuntu/libssl3@…?arch=amd64&distro=ubuntu-22.04`) so trivy matches OS packages.
3. Runs `trivy sbom` per host in the trivy container (`--parallel`), using the seeded DB cache; it never updates inside the air gap.
4. Writes findings to the `vulns-default` index. `_id = sha1(host+purl+cve)` makes re-scans idempotent, `vulnerability.first_seen`/`last_seen` track lifecycle, and `--prune-days` drops resolved findings.
5. `--enrich-index cvelist` adds description, CVSS and KEV status to each finding.

Covered osquery tables: `deb_packages`, `rpm_packages`, `python_packages`, `npm_packages` (full matching); `chocolatey_packages`, `homebrew_packages`, `flatpak_packages` and `programs` map to generic purls with sparse coverage. Windows KB patches aren't covered.

Deploy on any Docker host that isn't a data node:

```bash
install -m 0755 dist/tools/vulnscan.py /opt/tools/
install -m 0644 dist/tools/vulnscan.{service,timer} /etc/systemd/system/
# write /etc/default/vulnscan — see the comments in vulnscan.service
systemctl enable --now vulnscan.timer
```

Grant the `vulns-*` pattern in your ES roles; `logs-*` grants don't cover it.

## Smoke testing

`dist/audit/` is an [InSpec](https://www.inspec.io/) profile run by the bundled Cinc Auditor image (the Apache-2.0 build of Chef InSpec). Its 20 controls check that:

- the EAR serves artifacts, checksums, the Elastic GPG key, the GeoIP manifest and the KEV feed;
- the apt repo is valid: `InRelease` and `Release.gpg` verify with `gpgv` against `apt/ear.gpg`, index checksums match `InRelease`, every stack deb is listed at `stack_version` and its pool file matches the download, and reprepro's `conf/` and `db/` aren't served;
- the EPR answers `/health` and `/search` and serves a package zip;
- Elasticsearch answers `/` and `/_cluster/health`, every node is under its `flood_stage` disk watermark, and unauthenticated requests are rejected;
- Kibana answers `/api/status` and `/login`.

```bash
cp dist/audit/inputs.example.yml dist/audit/inputs.yml   # fill in hostnames and credentials
dist/audit/run.sh                                        # loads the image from dist/containers if needed
```

Its `stack_version`, `target_arch` and `apt_suite` defaults, and the auditor image tag, come from `Taskfile.yaml`. `run.sh` takes another inputs file as its first argument, uses `AUDITOR_IMAGE` for a different tag, and passes extra arguments to `cinc-auditor exec` (e.g. `./run.sh --reporter cli junit:report.xml`). Override single inputs with `--input name=value`. `insecure: true` skips TLS verification; set it to `false` once the hosts trust your CA.

To run the profile against a local ES/Kibana cluster during development, see [test/README.md](test/README.md).

## Documentation mirror

`task build:docs` builds the Elastic documentation site with Elastic's own [docs-builder](https://github.com/elastic/docs-builder) (the tool behind www.elastic.co/docs), in a container (`files/docs/Containerfile`), into `dist/ear/docs/`.

- **linux/amd64 build hosts only:** there's no arm64 build and the x64 one crashes under qemu-user.
- Content repos are cloned into `.build/docs-work/`, so re-runs fetch only changes; `DOCS_CLONE=0` skips cloning for a quick rebuild.
- Builds use upstream's `air-gapped` environment (`DOCS_ENVIRONMENT`).
- Private repos are skipped; set `SKIP_PRIVATE=0` and `GITHUB_TOKEN` to include them.
- To serve it, the site must answer *as `www.elastic.co`* (Kibana hardcodes that origin for doc links): point that name at the EAR host in internal DNS and issue a certificate for it from the internal CA (`elastic.co` is HSTS-preloaded).

### Guide PDF

`task docs:pdf` renders this README as an A4 PDF (`dist/docs/elastic-offline-installer-guide-<stack>.pdf`) via pandoc and [Typst](https://typst.app), themed by `files/docs/guide.typst`, so the bundle carries a printable runbook. It uses pandoc/typst from `PATH` or downloads pinned builds (amd64 or arm64).
