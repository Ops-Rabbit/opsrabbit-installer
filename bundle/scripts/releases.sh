#!/usr/bin/env bash
# Sourced by opsrabbitctl. JSON is data, never shell input.
release_catalog_url="https://opsrabbit-releases-921870554228-us-east-1.s3.us-east-1.amazonaws.com/releases"
release_dir="${deploy_dir}/.release"
release_candidate=""

release_host_platform() {
  local machine_arch
  machine_arch="$(uname -m)" || return 1
  case "${machine_arch}" in
    x86_64|amd64) printf '%s\n' linux/amd64 ;;
    aarch64|arm64) printf '%s\n' linux/arm64 ;;
    *) echo "Unsupported host architecture: ${machine_arch}. OpsRabbit requires x86-64 or ARM64 (including AWS Graviton)." >&2; return 1 ;;
  esac
}

release_validate() {
  local host_platform
  host_platform="$(release_host_platform)" || return 1
  jq -e --arg host_platform "${host_platform}" --arg registry "${ecr_registry}" '
    def pin($repo): type == "string" and startswith($registry + "/" + $repo + ":") and (ltrimstr($registry + "/" + $repo + ":") | test("^v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"));
    .schema_version == 1 and .protocol == 1 and .platform == "linux/amd64"
    and (if has("platforms") then
      (.platforms | type == "array" and sort == ["linux/amd64", "linux/arm64"])
      and (.platforms | index($host_platform) != null)
      else $host_platform == "linux/amd64" end)
    and (.version | type == "string" and test("^v(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"))
    and (.revision | type == "string" and test("^[a-f0-9]{40}$"))
    and (.images.backend | pin("vg-backend")) and (.images.frontend | pin("vg-webapp"))
    and (.images.sandbox | pin("vg-sandbox"))
    and (.images.collector == null or (.images.collector | pin("vg-otel-anomaly-collector")))
    and (.images.backend | endswith(":" + $version))
  ' --arg version "$(jq -r .version "$1")" "$1" >/dev/null || return 1
  [[ "$(jq -r .images.frontend "$1")" == *":$(jq -r .version "$1")" ]]
}

release_discover() {
  local requested="${1:-}" response versions version
  if [[ -n "${requested}" && ! "${requested}" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]]; then
    echo "Expected --version vMAJOR.MINOR.PATCH." >&2; return 1
  fi
  response="$(curl --fail --silent --show-error --location --max-time 30 --proto '=https' \
    "${release_catalog_url}/catalog.json")" || return 1
  versions="$(jq -ec '
    if .schema_version == 1 and (.versions | type == "array")
      and all(.versions[]; type == "string" and test("^v(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$")
        and (ltrimstr("v") | split(".") | map(tonumber) | all(.[]; . <= 9007199254740991)))
      and ((.versions | unique | length) == (.versions | length))
    then .versions else error("Invalid release catalog") end
  ' <<<"${response}")" || return 1
  if [[ -z "${requested}" ]]; then
    requested="$(jq -er 'sort_by(ltrimstr("v") | split(".") | map(tonumber)) | last // error("No complete stable product releases")' <<<"${versions}")" || return 1
  fi
  jq -en --argjson versions "${versions}" --arg version "${requested}" '$versions | index($version) != null' >/dev/null \
    || { echo "Requested version is not a published stable product release." >&2; return 1; }
  release_candidate="$(mktemp "${release_dir}/candidate.XXXXXX")" || return 1
  curl --fail --silent --show-error --location --max-time 30 --proto '=https' \
    "${release_catalog_url}/${requested}/release.json" -o "${release_candidate}" || return 1
  release_validate "${release_candidate}" || { echo "Invalid or unsupported product release manifest." >&2; return 1; }
  [[ "$(jq -r .version "${release_candidate}")" == "${requested}" ]] || return 1
  version="$(jq -r .version "${release_dir}/current.json" 2>/dev/null || true)"
  if [[ -n "${version}" ]]; then
    jq -en --arg current "${version}" --arg target "${requested}" \
      '($target | ltrimstr("v") | split(".") | map(tonumber)) >= ($current | ltrimstr("v") | split(".") | map(tonumber))' >/dev/null \
      || { echo "Downgrade requires a separate database-compatible recovery procedure." >&2; return 1; }
  fi
  echo "Selected OpsRabbit ${requested}."
}

release_verify() {
  local manifest="$1" service image
  for service in daemon web; do
    if [[ "${service}" == daemon ]]; then image="$(jq -r .images.backend "${manifest}")"; else image="$(jq -r .images.frontend "${manifest}")"; fi
    verify_service_image "${service}" "${image}" || return 1
  done
}

release_manages_sandbox() {
  local image="$1" tag="${1##*:}"
  case "${image}" in
    opsrabbit-release:unconfigured|opsrabbit-sandbox:latest|"${ecr_registry}/vg-sandbox:latest"|"") return 0 ;;
  esac
  if [[ "${image}" == "${ecr_registry}/vg-sandbox:"* && "${tag}" =~ ^[0-9]{8}-[0-9]+(-[0-9]+)?$ ]]; then return 0; fi
  [[ "${image}" == "$(jq -r '.images.sandbox // empty' "${release_dir}/current.json" 2>/dev/null || true)" ]]
}

release_update_env() {
  local manifest="$1" temporary_env current_sandbox managed_sandbox=false
  temporary_env="$(mktemp "${deploy_dir}/.env.XXXXXX")"
  current_sandbox="$(sed -n 's/^OPSRABBIT_SANDBOX_IMAGE=//p' "${env_file}" | tail -n 1)"
  if release_manages_sandbox "${current_sandbox}"; then managed_sandbox=true; fi
  # Preserve custom sandbox choices, unrelated settings and secrets verbatim.
  awk -v managed="${managed_sandbox}" '!/^(OPSRABBIT_DAEMON_IMAGE|OPSRABBIT_WEB_IMAGE)=/ && !(managed == "true" && /^OPSRABBIT_SANDBOX_IMAGE=/)' "${env_file}" > "${temporary_env}"
  jq -r '"OPSRABBIT_DAEMON_IMAGE=" + .images.backend, "OPSRABBIT_WEB_IMAGE=" + .images.frontend' "${manifest}" >> "${temporary_env}"
  if [[ "${managed_sandbox}" == true ]]; then jq -r '"OPSRABBIT_SANDBOX_IMAGE=" + .images.sandbox' "${manifest}" >> "${temporary_env}"; fi
  chmod 0600 "${temporary_env}"
  mv -- "${temporary_env}" "${env_file}"
}

release_pull_native() {
  local host_platform="$1" image="$2" actual_platform
  docker pull --platform "${host_platform}" "${image}" || return 1
  # Docker's classic image store can warn rather than fail for a single-image
  # platform mismatch. Inspect the pulled configuration before maintenance.
  actual_platform="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${image}")" || return 1
  if [[ "${actual_platform}" != "${host_platform}" ]]; then
    echo "Image ${image} has platform ${actual_platform}; this host requires ${host_platform}." >&2
    return 1
  fi
}

release_cleanup_images() {
  local installed="${release_dir}/current.json" images containers used='[]' protected plan image
  local manifests=("${release_dir}/current.json")
  [[ -f "${installed}" ]] || return 0
  [[ -z "${release_candidate}" ]] || manifests+=("${release_candidate}")
  [[ ! -f "${release_dir}/pending.json" ]] || manifests+=("${release_dir}/pending.json")
  # Snapshot all tags and container identities before deleting anything. Stopped
  # containers and sandbox workloads belong to the operator too.
  images="$(docker image ls --no-trunc --digests --format '{{json .}}')" || return 1
  containers="$(docker container ls --all --quiet)" || return 1
  if [[ -n "${containers}" ]]; then
    while IFS= read -r image; do
      image="$(docker container inspect --format '{{.Image}}' "${image}")" || return 1
      used="$(jq -c --arg image "${image}" '. + [$image]' <<<"${used}")" || return 1
    done <<<"${containers}"
  fi
  protected="$(jq -sc --arg sandbox "${sandbox_image}" '[.[].images[] | select(type == "string")] + [$sandbox]' "${manifests[@]}")" || return 1
  plan="$(jq -sr --arg registry "${ecr_registry}" --argjson installed "$(cat "${installed}")" \
    --argjson protected "${protected}" --argjson used "${used}" '
    def semver: ltrimstr("v") | split(".") | map(tonumber);
    . as $images
    | ($used + [$images[] | select(
        (.Repository + ":" + .Tag) as $ref | (.Repository + "@" + .Digest) as $digest
        | ($protected | index($ref) != null or index($digest) != null)) | .ID]) as $keep
    | $images[]
    | select(.Repository == ($registry + "/vg-backend") or .Repository == ($registry + "/vg-webapp") or .Repository == ($registry + "/vg-sandbox"))
    | select(.Tag | test("^v?(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$"))
    | (if .Repository == ($registry + "/vg-backend") then $installed.images.backend
       elif .Repository == ($registry + "/vg-webapp") then $installed.images.frontend
       else $installed.images.sandbox end | split(":") | last) as $installed_tag
    | select((.Tag | semver) < ($installed_tag | semver))
    | select(.ID as $id | $keep | index($id) == null)
    | .Repository + ":" + .Tag
  ' <<<"${images}" | sort -u)" || return 1
  while IFS= read -r image; do
    [[ -n "${image}" ]] || continue
    echo "Removing older unused OpsRabbit image: ${image}"
    # Docker remains the final reference/race guard. Never force deletion.
    docker image rm "${image}" || { echo "Image cleanup failed; inspect Docker references and retry the update." >&2; return 1; }
  done <<<"${plan}"
}

# Old images may hold Managed Skills outside the persistent volume. Copy the
# verified collection from the current image before it is replaced.
release_preserve_managed_skills() {
  local current=(docker compose --env-file "${env_file}" -f "${compose_file}")
  local use_previous_manifest="${1:-false}" container="" image image_id pinned_scope result
  if [[ -f "${release_dir}/current.compose.json" ]]; then
    current+=(-f "${release_dir}/current.compose.json")
  fi
  if [[ "${use_previous_manifest}" != true ]]; then
    container="$("${current[@]}" ps --all --quiet daemon)" || return 1
  fi
  if [[ -n "${container}" ]]; then
    image_id="$(docker container inspect --format '{{.Image}}' "${container}")" || return 1
  else
    if [[ -f "${release_dir}/current.json" ]]; then
      image="$(jq -er '.images.backend' "${release_dir}/current.json")" || return 1
    else
      if [[ "${use_previous_manifest}" == true ]]; then
        echo "The previous image cannot be verified for this legacy pending upgrade. Resume it with the previous installer before updating." >&2
        return 1
      fi
      image="$(read_env OPSRABBIT_DAEMON_IMAGE)"
      [[ -n "${image}" ]] || return 1
      [[ "${image}" != opsrabbit-release:unconfigured ]] || return 0
    fi
    image_id="$(docker image inspect --format '{{.Id}}' "${image}")" || return 1
    if [[ -f "${release_dir}/current.json" ]]; then
      [[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "${image_id}")" == "$(jq -er '.version' "${release_dir}/current.json")" ]] || return 1
      [[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "${image_id}")" == "$(jq -er '.revision' "${release_dir}/current.json")" ]] || return 1
    fi
  fi
  [[ "${image_id}" =~ ^sha256:[a-f0-9]{64}$ ]] || return 1
  pinned_scope="$(mktemp "${release_dir}/preserve-skills.XXXXXX.json")" || return 1
  jq -n --arg image "${image_id}" '{services:{daemon:{image:$image}}}' > "${pinned_scope}" || { rm -f -- "${pinned_scope}"; return 1; }
  result=0
  "${current[@]}" -f "${pinned_scope}" run --rm -T --no-deps --pull never --entrypoint node daemon --input-type=module - <<'NODE' || result=$?
import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";

const source = "/opt/opsrabbit/resources/oob-skills";
try {
  await fs.access(path.join(source, "manifest.json"));
} catch (error) {
  if (error.code === "ENOENT") process.exit(0);
  throw error;
}
const store = path.join(process.env.OPSRABBIT_NODE_DATA_DIR || path.join(os.homedir(), ".opsrabbit"), "managed-skills");
const active = path.join(store, "active");
const { loadBundledSkills } = await import(
  "/opt/opsrabbit/apps/backend/dist/services/bundled-skills.js"
);
async function hasInstalledGeneration() {
  let target;
  try {
    target = await fs.readlink(active);
  } catch (error) {
    if (error.code === "ENOENT") return false;
    throw error;
  }
  if (!/^generation-[a-zA-Z0-9]+$/.test(target) ||
      !loadBundledSkills(path.join(store, target)).skills.length) {
    throw new Error("The installed Managed Skill store is invalid.");
  }
  return true;
}
if (await hasInstalledGeneration()) process.exit(0);
async function syncDirectory(directory) {
  const handle = await fs.open(directory, "r");
  try {
    await handle.sync();
  } finally {
    await handle.close();
  }
}
const manifest = loadBundledSkills(source);
if (!manifest.skills.length) process.exit(0);
await fs.mkdir(store, { recursive: true, mode: 0o700 });
const generation = await fs.mkdtemp(path.join(store, "generation-"));
let activated = false;
try {
  const directories = new Set([generation]);
  for (const skill of manifest.skills) {
    for (const filename of Object.keys(skill.files)) {
      const relative = path.join(skill.name, filename);
      const destination = path.join(generation, relative);
      await fs.mkdir(path.dirname(destination), { recursive: true, mode: 0o700 });
      for (let directory = path.dirname(destination); directory !== generation; directory = path.dirname(directory)) {
        directories.add(directory);
      }
      await fs.writeFile(destination, await fs.readFile(path.join(source, relative)), {
        mode: 0o600,
        flag: "wx",
        flush: true,
      });
    }
  }
  await fs.writeFile(path.join(generation, "manifest.json"), JSON.stringify(manifest), {
    mode: 0o600,
    flag: "wx",
    flush: true,
  });
  loadBundledSkills(generation);
  for (const directory of [...directories].sort((left, right) => right.length - left.length)) {
    await syncDirectory(directory);
  }
  await syncDirectory(store);
  try {
    await fs.symlink(path.basename(generation), active);
    activated = true;
    await syncDirectory(store);
    await syncDirectory(path.dirname(store));
    console.log("Preserved the installed Managed Skill packages.");
  } catch (error) {
    if (error.code !== "EEXIST" || !await hasInstalledGeneration()) throw error;
  }
} finally {
  if (!activated) await fs.rm(generation, { recursive: true, force: true });
}
NODE
  rm -f -- "${pinned_scope}"
  return "${result}"
}

release_deploy() {
  local requested="" adopt=false backup=false skip_backup=false ecr_password_stdin=false option override worker_running=false worker_defined=false pending_file worker_id image host_platform lifecycle_image
  while [[ "$#" -gt 0 ]]; do
    option="$1"; shift
    case "${option}" in
      --version) [[ "$#" -gt 0 ]] || return 1; requested="$1"; shift ;;
      --adopt) adopt=true ;;
      --backup-confirmed) backup=true ;;
      --skip-backup) skip_backup=true ;;
      --ecr-password-stdin) ecr_password_stdin=true ;;
      *) echo "Unknown release option: ${option}" >&2; return 1 ;;
    esac
  done
  host_platform="$(release_host_platform)" || return 1
  command -v jq >/dev/null || { echo "Install jq before upgrading." >&2; return 1; }
  if [[ ! -f "${release_dir}/current.json" && "${adopt}" != true ]]; then
    echo "Legacy deployment: use migrate.sh, or deploy --adopt --backup-confirmed after reviewing the upgrade requirements." >&2; return 1
  fi
  if [[ "${backup}" == true && "${skip_backup}" == true ]]; then
    echo "Choose either --backup-confirmed or --skip-backup." >&2; return 1
  fi
  [[ "${backup}" == true || "${skip_backup}" == true ]] || { echo "Back up PostgreSQL, the OpsRabbit data volume, opensandbox-state and deployment configuration, then pass --backup-confirmed, or explicitly choose --skip-backup." >&2; return 1; }
  if [[ "${ecr_password_stdin}" == true ]]; then
    ecr_login --ecr-password-stdin || return 1
  else
    auth_load && auth_prepare && auth_identity && ecr_login || return 1
  fi
  release_discover "${requested}" || return 1
  if [[ -f "${release_dir}/pending.json" && "$(jq -r .version "${release_dir}/pending.json")" != "$(jq -r .version "${release_candidate}")" ]]; then
    echo "An interrupted release is pending. Resume that exact version before selecting another release." >&2; return 1
  fi
  printf 'Selected OpsRabbit solution release %s.\n' "$(jq -r .version "${release_candidate}")"
  echo "Managed Agents update with the solution. Installed Managed Skills and tenant permissions are preserved."
  release_cleanup_images || return 1
  while IFS= read -r image; do release_pull_native "${host_platform}" "${image}" || return 1; done < <(jq -r '.images | .backend,.frontend,.sandbox' "${release_candidate}")
  # A custom workload is preserved rather than replaced by the release default.
  if [[ "${sandbox_image}" != "$(jq -r .images.sandbox "${release_candidate}")" ]] && ! release_manages_sandbox "${sandbox_image}"; then
    release_pull_native "${host_platform}" "${sandbox_image}" || return 1
  fi
  # A digest-pinned lifecycle server must also support the native host.
  # Fail before maintenance rather than starting an emulated/incompatible server.
  lifecycle_image="$(opensandbox_image)" || return 1
  release_pull_native "${host_platform}" "${lifecycle_image}" || return 1
  if [[ -f "${release_dir}/pending.json" ]]; then worker_running="$(jq -r '._deployment.worker_was_running // false' "${release_dir}/pending.json")"; fi
  if docker compose --env-file "${env_file}" -f "${compose_file}" --profile '*' config --services | grep -Fxq worker; then
    worker_defined=true
    worker_id="$(docker compose --env-file "${env_file}" -f "${compose_file}" --profile '*' ps -q worker)"
    if [[ -n "${worker_id}" && "$(docker inspect --format '{{.State.Running}}' "${worker_id}")" == true ]]; then worker_running=true; fi
  fi
  for image in "$(jq -r .images.backend "${release_candidate}")" "$(jq -r .images.frontend "${release_candidate}")"; do
    [[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.version"}}' "${image}")" == "$(jq -r .version "${release_candidate}")" ]] || return 1
    [[ "$(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "${image}")" == "$(jq -r .revision "${release_candidate}")" ]] || return 1
  done
  override="${release_candidate}.compose.json"
  jq --argjson worker "${worker_defined}" \
    '{services: ({daemon: {image: .images.backend}, web: {image: .images.frontend}} + (if $worker then {worker: {image: .images.backend}} else {} end))}' \
    "${release_candidate}" > "${override}"
  compose+=( -f "${override}" )
  "${compose[@]}" config --quiet || return 1
  # Pull non-product dependencies too, before stopping any service.
  "${compose[@]}" pull || return 1
  local pending="${release_dir}/pending.json" previous_manifest_only=false
  if [[ ! -f "${pending}" ]] || ! jq -e '._deployment.managed_skills_preserved == true' "${pending}" >/dev/null; then
    if [[ -f "${pending}" ]]; then previous_manifest_only=true; fi
    release_preserve_managed_skills "${previous_manifest_only}" || { echo "Could not preserve installed Managed Skills. Existing services were left untouched." >&2; return 1; }
  fi
  pending_file="$(mktemp "${release_dir}/pending.XXXXXX")"
  jq --argjson worker "${worker_running}" '._deployment={worker_was_running:$worker,managed_skills_preserved:true}' "${release_candidate}" > "${pending_file}"
  chmod 0600 "${pending_file}"
  mv -- "${pending_file}" "${release_dir}/pending.json"
  release_started=true
  "${compose[@]}" stop web
  if [[ "${worker_running}" == true ]]; then docker compose --env-file "${env_file}" -f "${compose_file}" --profile '*' stop worker; fi
  "${compose[@]}" stop daemon
  release_update_env "${release_candidate}"
  sandbox_image="$(read_env OPSRABBIT_SANDBOX_IMAGE)"
  start_opensandbox || return 1
  "${compose[@]}" up -d --no-build --wait daemon
  if [[ "${worker_running}" == true ]]; then
    # Worker uses exactly the daemon image; stopped optional workers remain stopped.
    docker compose --env-file "${env_file}" -f "${compose_file}" -f "${override}" --profile '*' up -d --no-build --wait worker
  fi
  "${compose[@]}" up -d --no-build --wait web
  if ! release_verify "${release_candidate}"; then
    "${compose[@]}" stop web
    echo "Release verification failed; web is stopped. Resume the pending version after investigating." >&2; return 1
  fi
  # Atomic rename keeps a partially written override from blocking recovery.
  # Keep the candidate available to cleanup through the commit. In particular,
  # a signal after the installed override rename must still be able to stop web.
  cp -- "${override}" "${override}.current"
  mv -- "${override}.current" "${release_dir}/current.compose.json"
  mv -- "${release_candidate}" "${release_dir}/current.json"
  release_candidate=""
  release_started=false
  rm -f -- "${release_dir}/pending.json" "${override}"
  echo "Installed $(jq -r .version "${release_dir}/current.json")."
  release_cleanup_images || return 1
}
