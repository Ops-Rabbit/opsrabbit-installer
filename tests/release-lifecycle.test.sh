#!/usr/bin/env bash
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
test_root="$(mktemp -d)"
trap 'result=$?; if [[ $result != 0 && -f "$test_root/output" ]]; then cat "$test_root/output" >&2; fi; rm -rf "$test_root"' EXIT
mkdir -p "$test_root/bin" "$test_root/deploy"
printf '#!/usr/bin/env bash\nexit 0\n' > "$test_root/bin/docker"
bash "$repo_root/tests/release-fixture.sh" "$test_root" "$test_root/bin"
cp "$repo_root/tests/stateful-docker.sh" "$test_root/bin/docker"
chmod +x "$test_root/bin/docker"
cat > "$test_root/bin/aws" <<'AWS'
#!/usr/bin/env bash
if [[ "$*" == 'sts '* ]]; then printf '123456789012\tarn:aws:iam::123456789012:role/fixture\n'; else echo fixture-password; fi
AWS
chmod +x "$test_root/bin/aws"
cat > "$test_root/deploy/.env" <<'ENV'
AWS_REGION=us-east-1
ECR_REGISTRY=123456789012.dkr.ecr.us-east-1.amazonaws.com
OPSRABBIT_DAEMON_IMAGE=old-backend:latestv2
OPSRABBIT_WEB_IMAGE=old-web:latestv2
OPSRABBIT_SANDBOX_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:20261011-38113406925-1
OPSRABBIT_BACKEND_PORT=8384
WEB_HTTP_PORT=3000
OPENSANDBOX_PORT=8080
OPENSANDBOX_SERVER_API_KEY=fixture-secret
CUSTOM_SETTING=preserve-verbatim
ENV
printf 'profile\nfixture\n' > "$test_root/deploy/.aws-auth"
printf 'customer compose preserved\n' > "$test_root/deploy/docker-compose.yml"
export PATH="$test_root/bin:$PATH" TEST_RELEASE_ROOT="$test_root" OPSRABBIT_DEPLOY_DIR="$test_root/deploy"
ctl="$repo_root/bundle/opsrabbitctl"
# A declined backup confirmation on an existing install must precede host setup.
cat > "$test_root/bin/uname" <<'UNAME'
#!/bin/sh
echo "${TEST_MACHINE_ARCH:-x86_64}"
UNAME
cat > "$test_root/bin/apt-get" <<'APT'
#!/bin/sh
touch "$TEST_RELEASE_ROOT/host-setup-started"
exit 88
APT
chmod +x "$test_root/bin/uname" "$test_root/bin/apt-get"
if printf 'yes\nno\n' | OPSRABBIT_INPUT_DEVICE=/dev/stdin OPSRABBIT_INSTALL_DIR="$OPSRABBIT_DEPLOY_DIR" "$repo_root/bundle/install.sh" > "$test_root/output" 2>&1; then exit 1; fi
[[ ! -e "$test_root/host-setup-started" && ! -e "$test_root/lifecycle.log" ]]
# An independently selected application image must be rejected before setup.
for image_setting in OPSRABBIT_DAEMON_IMAGE OPSRABBIT_WEB_IMAGE; do
  if printf 'yes\n' | env OPSRABBIT_INPUT_DEVICE=/dev/stdin OPSRABBIT_INSTALL_DIR="$OPSRABBIT_DEPLOY_DIR" "$image_setting=customer.invalid/application:v9.0.0" "$repo_root/bundle/install.sh" > "$test_root/output" 2>&1; then exit 1; fi
  grep -q 'Independent backend/web image overrides are unsupported' "$test_root/output"
  [[ ! -e "$test_root/host-setup-started" && ! -e "$test_root/lifecycle.log" ]]
done
# A candidate pull failure must leave all services and config untouched.
cp "$OPSRABBIT_DEPLOY_DIR/.env" "$test_root/original.env"
if TEST_FAILURE=pull "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
cmp "$test_root/original.env" "$OPSRABBIT_DEPLOY_DIR/.env"
[[ ! -e "$test_root/lifecycle.log" && ! -e "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
if TEST_FAILURE=metadata "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
[[ ! -e "$test_root/lifecycle.log" && ! -e "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
cmp "$test_root/original.env" "$OPSRABBIT_DEPLOY_DIR/.env"
# A private lifecycle dependency must be pulled before any maintenance starts.
if TEST_FAILURE=provider-pull "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
[[ ! -e "$test_root/lifecycle.log" && ! -e "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
cmp "$test_root/original.env" "$OPSRABBIT_DEPLOY_DIR/.env"
# A failed preservation step leaves the old deployment active and recoverable.
if TEST_FAILURE=preserve-skills "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
grep -Fq 'Could not preserve installed Managed Skills' "$test_root/output"
[[ ! -e "$test_root/lifecycle.log" && ! -e "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
cmp "$test_root/original.env" "$OPSRABBIT_DEPLOY_DIR/.env"
# A removed daemon still requires the old image, even for a legacy adoption.
if TEST_NO_DAEMON=1 TEST_FAILURE=previous-image-missing "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
grep -Fq 'Could not preserve installed Managed Skills' "$test_root/output"
[[ ! -e "$test_root/lifecycle.log" && ! -e "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
# Readiness and actual lifecycle image identity gate application startup.
for failure in provider-unhealthy provider-image; do
  if TEST_FAILURE="$failure" "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then
    echo "Accepted $failure lifecycle server"; exit 1
  fi
  [[ "$(cat "$test_root/preserved-image")" == "sha256:$(printf '%s' old-backend | sha256sum | cut -d' ' -f1)" ]]
  jq -e '.daemon == null and .web == null' "$test_root/containers.json" >/dev/null
  jq -e '._deployment.managed_skills_preserved == true' "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" >/dev/null
  if grep -Eq '^up (daemon|web) ' "$test_root/lifecycle.log"; then echo 'Started application before lifecycle verification'; exit 1; fi
done
# A post-worker-stop failure must retain intent and prevent stale frontend serving.
if TEST_FAILURE=daemon "$ctl" deploy --adopt --backup-confirmed > "$test_root/output" 2>&1; then exit 1; fi
jq -e '.worker == null and .web == null' "$test_root/containers.json" >/dev/null
jq -e '._deployment.worker_was_running == true' "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" >/dev/null
if "$ctl" start > "$test_root/output" 2>&1; then echo 'Start bypassed pending recovery'; exit 1; fi
"$ctl" deploy --adopt --backup-confirmed --version v1.1.1 > "$test_root/output" 2>&1
grep -Fxq 'Selected OpsRabbit solution release v1.1.1.' "$test_root/output"
grep -Fxq 'Managed Agents update with the solution. Installed Managed Skills and tenant permissions are preserved.' "$test_root/output"
jq -e '.worker == .daemon and (.web | contains("vg-webapp:v1.1.1")) and (.daemon | contains("vg-backend:v1.1.1"))' "$test_root/containers.json" >/dev/null
[[ ! -f "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
jq -e '.services.worker.image == .services.daemon.image' "$OPSRABBIT_DEPLOY_DIR/.release/current.compose.json" >/dev/null
grep -Fxq CUSTOM_SETTING=preserve-verbatim "$OPSRABBIT_DEPLOY_DIR/.env"
grep -Fxq OPSRABBIT_SANDBOX_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:v1.0.0 "$OPSRABBIT_DEPLOY_DIR/.env"
if grep -Fq 'vg-sandbox:20261011-38113406925-1' "$test_root/pulled-images"; then echo 'Pulled legacy sandbox instead of release default'; exit 1; fi
# Pending receipts written by older installers do not prove preservation.
jq '._deployment={worker_was_running:true}' "$OPSRABBIT_DEPLOY_DIR/.release/current.json" > "$OPSRABBIT_DEPLOY_DIR/.release/pending.json"
previous_image="$(jq -r .images.backend "$OPSRABBIT_DEPLOY_DIR/.release/current.json")"
TEST_NO_DAEMON=1 "$ctl" update --skip-backup --version v1.1.1 > "$test_root/output" 2>&1
[[ "$(cat "$test_root/preserved-image")" == "sha256:$(printf '%s' "$previous_image" | sha256sum | cut -d' ' -f1)" ]]
[[ ! -f "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
# Every mutator must acquire the deployment lock before inspecting or changing services.
exec {held_lock}>"$OPSRABBIT_DEPLOY_DIR/.release/lock"
flock "$held_lock"
for action in start stop restart update; do
  if "$ctl" "$action" > "$test_root/output" 2>&1; then echo "$action bypassed deployment lock"; exit 1; fi
  grep -q 'Another release or service operation' "$test_root/output"
done
flock -u "$held_lock"
# Earlier CI tags lacked the attempt suffix and must also adopt the release default.
sed -i 's|^OPSRABBIT_SANDBOX_IMAGE=.*|OPSRABBIT_SANDBOX_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:20261001-123456789|' "$OPSRABBIT_DEPLOY_DIR/.env"
"$ctl" update --skip-backup --version v1.1.1 > "$test_root/output" 2>&1
grep -Fxq OPSRABBIT_SANDBOX_IMAGE=123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:v1.0.0 "$OPSRABBIT_DEPLOY_DIR/.env"
if grep -Fq 'vg-sandbox:20261001-123456789' "$test_root/pulled-images"; then echo 'Pulled earlier legacy sandbox instead of release default'; exit 1; fi
# Adoption and reapplication must preserve a deliberately customized workload.
sed -i 's|^OPSRABBIT_SANDBOX_IMAGE=.*|OPSRABBIT_SANDBOX_IMAGE=customer.invalid/workload:v2.3.4|' "$OPSRABBIT_DEPLOY_DIR/.env"
# Existing callers still need confirmation; skipping it must be explicit.
cp "$test_root/lifecycle.log" "$test_root/lifecycle-before"
for backup_options in '' '--backup-confirmed --skip-backup'; do
  if "$ctl" update $backup_options --version v1.1.1 > "$test_root/output" 2>&1; then echo 'Accepted missing or conflicting backup choice'; exit 1; fi
  if [[ -z "$backup_options" ]]; then
    grep -Fq 'PostgreSQL, the OpsRabbit data volume, opensandbox-state and deployment configuration' "$test_root/output"
  fi
  cmp "$test_root/lifecycle-before" "$test_root/lifecycle.log"
done
"$ctl" update --skip-backup --version v1.1.1 > "$test_root/output" 2>&1
grep -Fxq OPSRABBIT_SANDBOX_IMAGE=customer.invalid/workload:v2.3.4 "$OPSRABBIT_DEPLOY_DIR/.env"
OPSRABBIT_TEST_API_KEY=fixture-secret "$ctl" health > "$test_root/output" 2>&1
# Healthy endpoints cannot hide a stale running lifecycle image.
jq '.["opensandbox-server"]="customer.invalid/lifecycle:old"' "$test_root/containers.json" > "$test_root/containers.next"
mv "$test_root/containers.next" "$test_root/containers.json"
if OPSRABBIT_TEST_API_KEY=fixture-secret "$ctl" health > "$test_root/output" 2>&1; then echo 'Health accepted stale lifecycle image'; exit 1; fi
grep -q 'opensandbox-server is not running the configured image' "$test_root/output"
# Architecture selection must reach Docker unchanged, including custom sandboxes.
cp "$test_root/lifecycle.log" "$test_root/lifecycle-before"
cp "$OPSRABBIT_DEPLOY_DIR/.env" "$test_root/env-before"
cp "$test_root/pulled-images" "$test_root/pulled-before"
if TEST_MACHINE_ARCH=aarch64 "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo 'Installed legacy amd64 release on ARM64'; exit 1; fi
cmp "$test_root/lifecycle-before" "$test_root/lifecycle.log"
cmp "$test_root/env-before" "$OPSRABBIT_DEPLOY_DIR/.env"
cmp "$test_root/pulled-before" "$test_root/pulled-images"
jq '.platforms=["linux/amd64","linux/arm64"]' "$test_root/release.json" > "$test_root/release.next"
mv "$test_root/release.next" "$test_root/release.json"
# Docker may report a successful pull for a non-native single-image manifest.
# Reject mismatched release, custom sandbox and lifecycle metadata before maintenance.
for failure in platform custom-platform provider-platform; do
  if TEST_MACHINE_ARCH=aarch64 TEST_FAILURE="$failure" "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo "Accepted incompatible $failure"; exit 1; fi
  grep -q 'has platform linux/s390x; this host requires linux/arm64' "$test_root/output"
  cmp "$test_root/lifecycle-before" "$test_root/lifecycle.log"
  cmp "$test_root/env-before" "$OPSRABBIT_DEPLOY_DIR/.env"
done
for arch in aarch64 arm64; do
  : > "$test_root/pull-platforms"
  TEST_MACHINE_ARCH="$arch" "$ctl" update --skip-backup > "$test_root/output" 2>&1
  [[ "$(wc -l < "$test_root/pull-platforms")" -eq 5 ]]
  if grep -v '^linux/arm64 ' "$test_root/pull-platforms"; then echo 'Used emulation instead of native ARM64'; exit 1; fi
  grep -Fxq 'linux/arm64 customer.invalid/lifecycle:v2.3.4' "$test_root/pull-platforms"
  grep -Fxq 'linux/arm64 customer.invalid/workload:v2.3.4' "$test_root/pull-platforms"
done
# Cleanup runs through the administrator CLI, preserving container identities,
# selected sandbox pins and newer/custom/unrelated images across failed pulls.
registry=123456789012.dkr.ecr.us-east-1.amazonaws.com
jq '.version="v1.0.9" | .images.backend |= sub("v1.1.1"; "v1.0.9") | .images.frontend |= sub("v1.1.1"; "v1.0.9") | .images.sandbox |= sub("v1.0.0"; "v0.9.0")' "$test_root/release.json" > "$OPSRABBIT_DEPLOY_DIR/.release/current.json"
sed -i "s|^OPSRABBIT_SANDBOX_IMAGE=.*|OPSRABBIT_SANDBOX_IMAGE=$registry/vg-sandbox:v0.2.0|" "$OPSRABBIT_DEPLOY_DIR/.env"
jq '.images.sandbox="123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:v0.1.0"' "$test_root/release.json" > "$OPSRABBIT_DEPLOY_DIR/.release/pending.json"
cat > "$test_root/image-containers.json" <<'CONTAINERS'
{"running":"sha256:running","stopped":"sha256:stopped"}
CONTAINERS
: > "$test_root/images.jsonl"
add_image() {
  jq -nc --arg ref "$1" --arg id "$2" '{Repository:($ref|split(":")[0]),Tag:($ref|split(":")[1]),ID:$id,Digest:"<none>"}' >> "$test_root/images.jsonl"
}
for spec in 'vg-backend:v0.8.0 backlog' 'vg-webapp:v0.8.0 web-backlog' 'vg-sandbox:v0.8.0 sandbox-backlog' 'vg-backend:v1.0.9 installed-backend' 'vg-webapp:v1.0.9 installed-web' 'vg-sandbox:v0.9.0 installed-sandbox' 'vg-sandbox:v1.0.0 candidate-sandbox' 'vg-sandbox:v0.1.0 pending-sandbox' 'vg-sandbox:v0.2.0 custom-sandbox' 'vg-backend:v0.5.0 running' 'vg-webapp:v0.5.0 stopped' 'vg-backend:v1.10.0 future' 'vg-backend:latest custom-tag' 'vg-backend:20261001-123 legacy-tag' 'vg-backend-other:v0.8.0 unrelated'; do
  read -r ref id <<< "$spec"
  add_image "$registry/$ref" "sha256:$id"
done
# A second tag for a running image must also survive.
add_image "$registry/vg-backend:v0.6.0" sha256:running
add_image "$registry/vg-sandbox:v0.3.0" sha256:custom-sandbox
add_image "$registry/vg-backend:v0.7.0" sha256:candidate-sandbox
add_image other.invalid/vg-backend:v0.8.0 sha256:other-registry
add_image "$registry/vg-sandbox:v1.0.1" sha256:future-sandbox
for failure in image-list container-list container-inspect; do
  if TEST_FAILURE="$failure" "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo "Ignored $failure"; exit 1; fi
  [[ ! -e "$test_root/removed-images" ]]
done
if TEST_FAILURE=image-remove "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo 'Ignored cleanup failure'; exit 1; fi
[[ ! -e "$test_root/removed-images" ]]
if TEST_FAILURE=pull "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo 'Ignored pull failure'; exit 1; fi
printf '%s\n' "$registry/vg-backend:v0.8.0" "$registry/vg-sandbox:v0.8.0" "$registry/vg-webapp:v0.8.0" > "$test_root/expected-removed"
cmp "$test_root/expected-removed" "$test_root/removed-images"
# A cleanup failure after commit must surface without stopping the healthy pair.
if TEST_FAILURE=image-remove "$ctl" update --skip-backup > "$test_root/output" 2>&1; then echo 'Ignored post-upgrade cleanup failure'; exit 1; fi
jq -e '.version == "v1.1.1"' "$OPSRABBIT_DEPLOY_DIR/.release/current.json" >/dev/null
jq -e '.daemon != null and .web != null' "$test_root/containers.json" >/dev/null
[[ ! -f "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
cmp "$test_root/expected-removed" "$test_root/removed-images"
# Reapplying the committed version completes the outstanding cleanup.
"$ctl" update --skip-backup > "$test_root/output" 2>&1
printf '%s\n' "$registry/vg-backend:v1.0.9" "$registry/vg-sandbox:v0.1.0" "$registry/vg-sandbox:v0.9.0" "$registry/vg-webapp:v1.0.9" >> "$test_root/expected-removed"
cmp "$test_root/expected-removed" "$test_root/removed-images"
jq -e '.version == "v1.1.1"' "$OPSRABBIT_DEPLOY_DIR/.release/current.json" >/dev/null
[[ ! -f "$OPSRABBIT_DEPLOY_DIR/.release/pending.json" ]]
# Reapplication is idempotent; status and restart never clean up.
cp "$test_root/removed-images" "$test_root/removed-before"
"$ctl" update --skip-backup > "$test_root/output" 2>&1
add_image "$registry/vg-backend:v0.4.0" sha256:newly-unused
"$ctl" status > "$test_root/output" 2>&1
"$ctl" restart > "$test_root/output" 2>&1
cmp "$test_root/removed-before" "$test_root/removed-images"
# A sandbox selected by digest protects every tag for its image identity.
sed -i "s|^OPSRABBIT_SANDBOX_IMAGE=.*|OPSRABBIT_SANDBOX_IMAGE=$registry/vg-sandbox@sha256:custom-digest|" "$OPSRABBIT_DEPLOY_DIR/.env"
jq -c 'if .ID == "sha256:custom-sandbox" then .Digest="sha256:custom-digest" else . end' "$test_root/images.jsonl" > "$test_root/images.next"
mv "$test_root/images.next" "$test_root/images.jsonl"
"$ctl" update --skip-backup > "$test_root/output" 2>&1
printf '%s\n' "$registry/vg-backend:v0.4.0" >> "$test_root/removed-before"
cmp "$test_root/removed-before" "$test_root/removed-images"
# Sandbox versions advance independently of the product version.
add_image "$registry/vg-sandbox:v2.0.0" sha256:old-independent-sandbox
add_image "$registry/vg-sandbox:v2.2.0" sha256:future-independent-sandbox
jq '.images.sandbox="123456789012.dkr.ecr.us-east-1.amazonaws.com/vg-sandbox:v2.1.0"' "$test_root/release.json" > "$test_root/release.next"
mv "$test_root/release.next" "$test_root/release.json"
"$ctl" update --skip-backup > "$test_root/output" 2>&1
printf '%s\n' "$registry/vg-backend:v0.7.0" "$registry/vg-sandbox:v1.0.0" "$registry/vg-sandbox:v1.0.1" "$registry/vg-sandbox:v2.0.0" >> "$test_root/removed-before"
cmp "$test_root/removed-before" "$test_root/removed-images"
# Exercise the real root migration entrypoint in this disposable Linux container.
printf '#!/bin/sh\nexit 88\n' > /usr/local/bin/opsrabbitctl
cp "$OPSRABBIT_DEPLOY_DIR/docker-compose.yml" "$test_root/compose-before"
"$repo_root/bundle/migrate.sh" --backup-confirmed --version v1.1.1 > "$test_root/output" 2>&1
cmp "$test_root/compose-before" "$OPSRABBIT_DEPLOY_DIR/docker-compose.yml"
grep -Fxq CUSTOM_SETTING=preserve-verbatim "$OPSRABBIT_DEPLOY_DIR/.env"
echo 'PASS: pull failure isolation, interrupted worker recovery, service locks, image application and root one-time migration'
