#!/usr/bin/env bash
# External Docker contract fixture. Running image identity comes from the actual
# last Compose override supplied by the CLI, rather than from expected pins.
set -euo pipefail
state="$TEST_RELEASE_ROOT/containers.json"
log="$TEST_RELEASE_ROOT/lifecycle.log"
if [[ ! -f "$state" ]]; then echo '{"daemon":"old-backend","web":"old-web","worker":"old-backend"}' > "$state"; fi
image_id() { printf 'sha256:'; printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
case "$*" in
  'image ls --no-trunc --digests --format {{json .}}')
    [[ "${TEST_FAILURE:-}" != image-list ]] || exit 1
    if [[ -f "$TEST_RELEASE_ROOT/images.jsonl" ]]; then cat "$TEST_RELEASE_ROOT/images.jsonl"; fi; exit 0 ;;
  'container ls --all --quiet')
    [[ "${TEST_FAILURE:-}" != container-list ]] || exit 1
    if [[ -f "$TEST_RELEASE_ROOT/image-containers.json" ]]; then jq -r 'keys[]' "$TEST_RELEASE_ROOT/image-containers.json"; fi; exit 0 ;;
  'container inspect --format {{.Image}} fixture-daemon') image_id "$(jq -er .daemon "$state")"; exit ;;
  'container inspect --format {{.Image}} '*)
    [[ "${TEST_FAILURE:-}" != container-inspect ]] || exit 1
    jq -er --arg id "${*: -1}" '.[$id]' "$TEST_RELEASE_ROOT/image-containers.json"; exit ;;
  'image rm '*)
    [[ "$#" == 3 && "$3" != -* ]] || exit 1
    [[ "${TEST_FAILURE:-}" != image-remove ]] || exit 1
    printf '%s\n' "$3" >> "$TEST_RELEASE_ROOT/removed-images"
    printf 'remove %s\n' "$3" >> "$log"
    jq -c --arg ref "$3" 'select((.Repository + ":" + .Tag) != $ref)' "$TEST_RELEASE_ROOT/images.jsonl" > "$TEST_RELEASE_ROOT/images.next"
    mv "$TEST_RELEASE_ROOT/images.next" "$TEST_RELEASE_ROOT/images.jsonl"; exit 0 ;;
  'login '*) cat >/dev/null; exit 0 ;;
  'manifest inspect '*) exit 0 ;;
  'pull '*) [[ "${TEST_FAILURE:-}" != pull ]] || exit 1; printf '%s %s\n' "$3" "${*: -1}" >> "$TEST_RELEASE_ROOT/pull-platforms"; printf '%s\n' "${*: -1}" >> "$TEST_RELEASE_ROOT/pulled-images"; exit 0 ;;
  'inspect --format {{.State.Running}} fixture-worker') jq -er '.worker != null' "$state"; exit 0 ;;
  'inspect --format {{.Image}} fixture-'*) service="${*: -1}"; image="$(jq -er --arg service "${service#fixture-}" '.[$service]' "$state")"; image_id "$image"; exit 0 ;;
  'image inspect --format {{.Os}}/{{.Architecture}} '* )
    image="${*: -1}"
    if [[ "${TEST_FAILURE:-}" == platform || ( "${TEST_FAILURE:-}" == provider-platform && "$image" == "$(jq -r '.services["opensandbox-server"].image' "$TEST_RELEASE_ROOT/compose.json")" ) || ( "${TEST_FAILURE:-}" == custom-platform && "$image" == customer.invalid/workload:v2.3.4 ) ]]; then
      echo linux/s390x
    else
      case "$(uname -m)" in x86_64|amd64) echo linux/amd64 ;; aarch64|arm64) echo linux/arm64 ;; esac
    fi
    exit 0 ;;
  'image inspect --format {{.Id}} '*) [[ "${TEST_FAILURE:-}" != previous-image-missing ]] || exit 1; image_id "${*: -1}"; exit 0 ;;
  'image inspect --format {{index .Config.Labels "org.opencontainers.image.version"}} '*|'image inspect --format {{index .Config.Labels "org.opencontainers.image.revision"}} '*)
    installed="${OPSRABBIT_DEPLOY_DIR}/.release/current.json"
    field=version
    if [[ "$*" == *org.opencontainers.image.revision* ]]; then field=revision; fi
    if [[ -f "$installed" && "${*: -1}" == "$(image_id "$(jq -er .images.backend "$installed")")" ]]; then
      jq -er --arg field "$field" '.[$field]' "$installed"
    elif [[ "$field" == revision ]]; then
      echo aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    elif [[ "${TEST_FAILURE:-}" == metadata ]]; then
      echo v0.0.0
    else
      echo v1.1.1
    fi
    exit 0 ;;
  'image inspect '*) grep -Fxq "${*: -1}" "$TEST_RELEASE_ROOT/pulled-images"; exit 0 ;;
  'inspect '*) echo connected; exit 0 ;;
  'network '*) exit 0 ;;
  'compose '*) ;;
  *) echo "Unsupported Docker fixture operation: $*" >&2; exit 1 ;;
esac
args="$*"
case "$args" in
  *'config --services')
    printf 'daemon\nweb\nopensandbox-server\n'
    # This customer's worker belongs to the background profile.
    if [[ "$args" == *'--profile *'* || "$args" == *'--profile background'* ]]; then echo worker; fi
    exit 0 ;;
  *'config --format json') cat "$TEST_RELEASE_ROOT/compose.json"; exit 0 ;;
  *' pull') [[ "${TEST_FAILURE:-}" != provider-pull ]]; exit ;;
  *'config --quiet'|*' ps'|*' restart') exit 0 ;;
  *' run --rm -T --no-deps --pull never --entrypoint node daemon --input-type=module -')
    cat >/dev/null
    [[ "${TEST_FAILURE:-}" != preserve-skills ]] || exit 1
    while [[ "$#" -gt 0 && "$1" != run ]]; do
      if [[ "$1" == -f ]]; then scope="$2"; shift; fi
      shift
    done
    jq -er '.services.daemon.image | select(test("^sha256:[a-f0-9]{64}$"))' "$scope" > "$TEST_RELEASE_ROOT/preserved-image"
    printf '%s\n' 'preserve-skills' >> "$log"; exit 0 ;;
  *' ps --all --quiet daemon')
    if [[ "${TEST_NO_DAEMON:-}" != 1 ]] && jq -e '.daemon != null' "$state" >/dev/null; then echo fixture-daemon; fi
    exit 0 ;;
  *' ps -q '*) service="${*: -1}"; if jq -e --arg service "$service" '.[$service] != null' "$state" >/dev/null; then echo "fixture-$service"; fi; exit 0 ;;
esac
service="${*: -1}"
if [[ "$args" == *' stop '* ]]; then
  printf 'stop %s\n' "$service" >> "$log"
  jq --arg service "$service" '.[$service]=null' "$state" > "$state.next"; mv "$state.next" "$state"
  exit 0
fi
if [[ "$args" == *' up '* ]]; then
  [[ "${TEST_FAILURE:-}" != "$service" ]] || { echo "Fixture $service startup failed" >&2; exit 1; }
  if [[ "$service" == opensandbox-server ]]; then
    if [[ "${TEST_FAILURE:-}" == provider-unhealthy && "$args" == *'--wait '* ]]; then
      echo 'Fixture lifecycle service unhealthy' >&2; exit 1
    fi
    image="$(jq -er '.services["opensandbox-server"].image' "$TEST_RELEASE_ROOT/compose.json")"
    if [[ "${TEST_FAILURE:-}" == provider-image ]]; then image=customer.invalid/lifecycle:old; fi
    printf 'up %s %s\n' "$service" "$image" >> "$log"
    jq --arg image "$image" '.["opensandbox-server"]=$image' "$state" > "$state.next"; mv "$state.next" "$state"
    exit 0
  fi
  override=""
  while [[ "$#" -gt 0 ]]; do
    if [[ "$1" == -f ]]; then override="$2"; shift; fi
    shift
  done
  image="$(jq -er --arg service "$service" '.services[$service].image' "$override")"
  printf 'up %s %s\n' "$service" "$image" >> "$log"
  jq --arg service "$service" --arg image "$image" '.[$service]=$image' "$state" > "$state.next"; mv "$state.next" "$state"
  exit 0
fi
echo "Unsupported Compose fixture operation: $args" >&2; exit 1
