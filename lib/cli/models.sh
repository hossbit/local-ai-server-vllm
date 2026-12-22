# shellcheck shell=bash disable=SC2034,SC2153,SC2154

# Read runtime state without loading a model. /v1/models is an inventory,
# whereas /running reports the router's actual loaded/loading workers.
router_model_states() {
  local payload
  api_auth_curl_args
  payload="$(curl "${AUTH_CURL_ARGS[@]}" --max-time 5 -fsS "$(api_base_url)/running")" || return 1
  jq -ec '
    if (.running | type) != "array" then error("invalid router state") else
      .running | map(
        if (.model | type) != "string" or (.state | type) != "string"
        then error("invalid worker state") else
          {key: .model, value: (
            if .state == "ready" then "loaded"
            elif .state == "starting" then "loading"
            elif .state == "stopping" then "unloading"
            elif .state == "stopped" then "unloaded"
            else "unknown" end)}
        end) | from_entries
    end' <<< "$payload"
}

# Shared snapshot for model lists, status, version, and the interactive menu.
model_runtime_info() {
  local mode selected="" service=stopped states='{}' known=true active='[]'
  mode="$(localvllm_serving_mode)" || return 1
  if localvllm_resolve_active "$MODELS_DIR" "$ACTIVE_MODEL_FILE" "$OVERRIDES_DIR" 2>/dev/null; then selected="$ACTIVE_ID"; fi
  if service_is_active; then
    service=running
    if [ "$mode" = swap ]; then
      if ! states="$(router_model_states 2>/dev/null)"; then states='{}'; known=false; fi
      active="$(jq -c '[to_entries[] | select(.value == "loaded") | .key]' <<< "$states")"
    elif ! active="$(api_models 2>/dev/null | jq -Rsc 'split("\n") | map(select(length > 0))')" || [ "$active" = '[]' ]; then
      active='[]'; known=false
    fi
  fi
  jq -cn --arg mode "$mode" --arg selected "$selected" --arg service "$service" \
    --argjson states "$states" --argjson known "$known" --argjson active "$active" \
    '{mode:$mode,direct_model:$selected,service:$service,states:$states,
      runtime_state_available:$known,active_models:$active,
      active_model:(if ($active|length)==1 then $active[0] else "" end)}'
}

models_cmd() {
  local active_id="" served="" use_color_flag=0 selector json=0 paths=0
  local -a col_model=() col_source=() col_format=() col_type=() col_size=() col_active=()
  local -a positional=()
  local w_model=5 w_source=6 w_format=6 w_type=4 w_size=4 w_active=6
  local id source model format path size_display active_display i model_type arg
  local service_state="not installed" entries mode column=SELECTED divider=--------
  local snapshot runtime_known=true state_json='{}' runtime_id runtime_state loaded_ids="" actual_active=""
  local -A runtime_states=()

  for arg in "$@"; do
    case "$arg" in
      --json) json=1 ;;
      --paths) paths=1 ;;
      -*) fail "usage: localvllm models [--json|--paths] [BACKEND]" ;;
      *) positional+=("$arg") ;;
    esac
  done
  [ "${#positional[@]}" -le 1 ] || fail "usage: localvllm models [--json|--paths] [BACKEND]"
  if [ "${#positional[@]}" -eq 1 ]; then
    selector="$(localvllm_resolve_selector "${positional[0]}")" || return 1
    [ "$selector" != "all" ] || fail "choose one backend: localvllm models vllm | localvllm models omni"
    localvllm_use_backend "$selector" || return 1
  fi

  if localvllm_resolve_active "$MODELS_DIR" "$ACTIVE_MODEL_FILE" "$OVERRIDES_DIR" 2>/dev/null; then
    active_id="$ACTIVE_ID"
  fi
  if service_is_active; then
    service_state="running"
  elif has_user_service; then
    service_state="stopped"
  fi

  entries="$(localvllm_model_entries "$MODELS_DIR" "$OVERRIDES_DIR" 2>/dev/null)"

  snapshot="$(model_runtime_info)" || return 1
  mode="$(jq -r .mode <<< "$snapshot")"
  runtime_known="$(jq -r .runtime_state_available <<< "$snapshot")"
  state_json="$(jq -c .states <<< "$snapshot")"
  actual_active="$(jq -r .active_model <<< "$snapshot")"
  served="$actual_active"
  if [ "$mode" = swap ]; then
    column=STATE; divider=-----
    while IFS=$'\t' read -r runtime_id runtime_state; do
      [ -n "$runtime_id" ] || continue
      runtime_states["$runtime_id"]="$runtime_state"
    done < <(jq -r 'to_entries[] | [.key,.value] | @tsv' <<< "$state_json")
    loaded_ids="$(jq -r '[to_entries[] | select(.value == "loaded") | .key] | join(", ")' <<< "$state_json")"
    actual_active="$(jq -r '[to_entries[] | select(.value == "loaded") | .key] | if length == 1 then .[0] else "" end' <<< "$state_json")"
    served="$actual_active"
  fi

  if [ "$json" -eq 1 ]; then
    command -v jq >/dev/null 2>&1 || fail "jq is required for --json output"
    printf '%s\n' "$entries" | jq -R -s \
      --arg backend "$LOCALVLLM_BACKEND" \
      --arg mode "$mode" \
      --arg actual "$actual_active" \
      --argjson runtime "$snapshot" \
      --argjson states "$state_json" \
      --argjson known "$runtime_known" \
      --arg label "$LOCALVLLM_BACKEND_LABEL" \
      --arg dir "$MODELS_DIR" \
      --arg cache "${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}" \
      --arg active "$active_id" \
      --arg service "$service_state" \
      --arg served "$served" '
        split("\n")
        | map(select(length > 0) | split("\t") | {
            id: .[0], source: .[1], model: .[2], format: .[3], path: .[4],
            active: (if $mode == "swap" then ($known and $states[.[0]] == "loaded") else (.[0] as $id | $runtime.active_models | index($id)) != null end),
            state: (if $mode == "swap" then (if $known then ($states[.[0]] // "unloaded") else "unavailable" end)
                    else (if .[0] == $active then "selected" else "available" end) end)
          })
        | {backend: $backend, mode: $mode, label: $label, models_dir: $dir, cache_dir: $cache,
           active_model: $runtime.active_model,
           active_models: $runtime.active_models,
           direct_model: $active, runtime_state_available: $known,
           service: $service, served_model: $served, models: .}
      '
    return 0
  fi

  echo "Backend: $LOCALVLLM_BACKEND_LABEL ($LOCALVLLM_BACKEND)"
  echo "Serving mode: $mode"
  echo "Your model folders: $MODELS_DIR"
  echo "Shared download cache: ${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}"
  echo "Add your own: copy or link a complete model folder here, then run localvllm --backend $LOCALVLLM_BACKEND use FOLDER_NAME"
  echo "Or use an existing folder: localvllm --backend $LOCALVLLM_BACKEND use /path/to/model"
  echo

  if [ ! -d "$MODELS_DIR" ]; then
    echo "Models directory does not exist: $MODELS_DIR"
    echo "Service: $service_state"
    return 0
  fi

  if ! localvllm_has_model_entries "$MODELS_DIR" "$OVERRIDES_DIR"; then
    echo "No models found in $MODELS_DIR"
    echo "Download a model: localvllm --backend $LOCALVLLM_BACKEND pull ORG/MODEL"
    echo "Service: $service_state"
    return 0
  fi

  [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && use_color_flag=1

  while IFS=$'\t' read -r id source model format path; do
    [ -n "$id" ] || continue

    model_type="$(localvllm_model_type "$id" "$(localvllm_override_file_for_id "$OVERRIDES_DIR" "$id" 2>/dev/null || true)")"
    size_display="-"
    if [ -e "$path" ]; then
      size_display="$(format_bytes_gib "$(localvllm_model_size_bytes "$path")")"
    fi

    if [ "$mode" = swap ]; then
      if [ "$runtime_known" = true ]; then
        active_display="${runtime_states[$id]:-unloaded}"
      else
        active_display=unavailable
      fi
    elif [ "$id" = "$active_id" ]; then
      active_display="yes"
    else
      active_display=""
    fi

    col_model+=("$id")
    col_source+=("$source")
    col_format+=("$format")
    col_size+=("$size_display")
    col_active+=("$active_display")
    col_type+=("$model_type")
    if [ "$paths" = 1 ]; then
      echo "$id"
      echo "  model: $model"
      if [ -e "$path" ]; then
        echo "  files: $path"
        [ ! -L "$path" ] || echo "  cache target: $(readlink -f "$path")"
      else
        echo "  files: downloads to the shared cache on first start"
      fi
    fi

    [ "${#id}" -le "$w_model" ] || w_model="${#id}"
    [ "${#source}" -le "$w_source" ] || w_source="${#source}"
    [ "${#format}" -le "$w_format" ] || w_format="${#format}"
    [ "${#model_type}" -le "$w_type" ] || w_type="${#model_type}"
    [ "${#size_display}" -le "$w_size" ] || w_size="${#size_display}"
    [ "${#active_display}" -le "$w_active" ] || w_active="${#active_display}"
  done < <(localvllm_model_entries "$MODELS_DIR" "$OVERRIDES_DIR")

  printf "%-${w_model}s  %-${w_source}s  %-${w_format}s  %-${w_type}s  %-${w_size}s  %s\n" \
    "MODEL" "SOURCE" "FORMAT" "TYPE" "SIZE" "$column"
  printf "%-${w_model}s  %-${w_source}s  %-${w_format}s  %-${w_type}s  %-${w_size}s  %s\n" \
    "-----" "------" "------" "----" "----" "$divider"

  for ((i = 0; i < ${#col_model[@]}; i++)); do
    active_display="$(printf "%-${w_active}s" "${col_active[i]}")"
    if [ "$use_color_flag" -eq 1 ] && { [ "${col_active[i]}" = yes ] || [ "${col_active[i]}" = loaded ]; }; then
      active_display=$'\033[32m'"$active_display"$'\033[0m'
    fi
    printf "%-${w_model}s  %-${w_source}s  %-${w_format}s  %-${w_type}s  %-${w_size}s  %s\n" \
      "${col_model[i]}" "${col_source[i]}" "${col_format[i]}" "${col_type[i]}" \
      "${col_size[i]}" "$active_display"
  done

  echo
  if [ "$mode" = swap ]; then
    echo "Automatic routing: clients select any listed model in each request."
    if [ "$runtime_known" = true ]; then
      echo "Loaded models: ${loaded_ids:-none}"
    else
      echo "Runtime state unavailable; check the service/API key and retry."
    fi
    [ -z "$active_id" ] || echo "Selection for direct mode: $active_id"
  elif [ -n "$active_id" ]; then
    echo "Selected model: $active_id"
    if [ -n "$ACTIVE_OVERRIDE" ]; then
      echo "Override file: $ACTIVE_OVERRIDE"
    fi
  else
    echo "No direct-mode model selected. Run: localvllm use MODEL"
  fi

  if service_is_active; then
    echo "Service: running${served:+ (serving $served)}"
  else
    echo "Service: not running"
  fi
}

api_models() {
  api_auth_curl_args
  curl "${AUTH_CURL_ARGS[@]}" --max-time 10 -fsS "$(api_base_url)/v1/models" | jq -r '.data[]?.id'
}

model_is_embedding() {
  [ "$(localvllm_model_type "$1" "$2")" = embedding ]
}

apply_active_model_change() {
  local new_id="$1"
  local backup_dir was_active=0 status=0
  local file

  backup_dir="$(mktemp -d "${TMPDIR:-/tmp}/localvllm-use.XXXXXX")" ||
    fail "could not create a temporary rollback directory"

  service_is_active && was_active=1
  for file in "$ACTIVE_MODEL_FILE" "$SERVE_SH" "$SERVE_ENV"; do
    [ -f "$file" ] && cp -a "$file" "$backup_dir/$(basename "$file")"
  done

  if ! localvllm_write_active "$ACTIVE_MODEL_FILE" "$new_id"; then
    rm -rf "$backup_dir"
    echo "Error: failed to save the active model." >&2
    return 1
  fi

  if ! apply_config_change; then
    status=1
    if [ -f "$backup_dir/$(basename "$ACTIVE_MODEL_FILE")" ]; then
      cp -a "$backup_dir/$(basename "$ACTIVE_MODEL_FILE")" "$ACTIVE_MODEL_FILE"
    else
      rm -f "$ACTIVE_MODEL_FILE"
    fi
    if [ -f "$backup_dir/$(basename "$SERVE_SH")" ]; then
      cp -a "$backup_dir/$(basename "$SERVE_SH")" "$SERVE_SH"
    else
      rm -f "$SERVE_SH"
    fi
    if [ -f "$backup_dir/$(basename "$SERVE_ENV")" ]; then
      cp -a "$backup_dir/$(basename "$SERVE_ENV")" "$SERVE_ENV"
    else
      rm -f "$SERVE_ENV"
    fi
    if [ "$was_active" -eq 1 ]; then
      service_cmd restart || echo "Warning: could not restart the previous model." >&2
    fi
    echo "Error: active model was not changed; the previous model and launcher were restored." >&2
  fi

  rm -rf "$backup_dir"
  return "$status"
}

use_cmd() {
  local target="${1:-}" id="" spec="" entry_source="" format="" override="" candidate="" real=""
  local meta existing_model existing_override

  [ -n "$target" ] || fail "usage: localvllm use MODEL"
  [ "$#" -eq 1 ] || fail "usage: localvllm use MODEL"

  if localvllm_find_entry "$MODELS_DIR" "$target" "$OVERRIDES_DIR" >/dev/null 2>&1; then
    while IFS=$'\t' read -r id entry_source spec format _; do
      [ -n "$id" ] && break
    done < <(localvllm_find_entry "$MODELS_DIR" "$target" "$OVERRIDES_DIR")
  else
    candidate="$(expand_path "$target")"
    if [ -e "$candidate" ]; then
      if command -v realpath >/dev/null 2>&1; then
        real="$(realpath "$candidate")"
      else
        real="$(cd "$(dirname "$candidate")" && pwd)/$(basename "$candidate")"
      fi
      spec="$real"
      id="$(basename "$real")"
      format="$(localvllm_detect_format "$spec")"
    elif [[ "$target" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
      spec="$target"
      id="$target"
      format="remote"
    else
      fail "model not found: $target (not a local path, configured model, or Hugging Face repo id)"
    fi

    case "$format" in
      unknown)
        fail "$spec is not a Hugging Face model directory (missing config.json) or a .gguf file"
        ;;
      gguf)
        echo "Warning: vLLM GGUF support is experimental. Set TOKENIZER in the model override if vLLM cannot infer one." >&2
        ;;
    esac

    existing_override="$(localvllm_override_file_for_id "$OVERRIDES_DIR" "$id" 2>/dev/null || true)"
    if [ -n "$existing_override" ]; then
      meta="$(localvllm_override_meta "$existing_override")" || true
      IFS=$'\037' read -r existing_id existing_model existing_format <<<"$meta"
      [ -n "$existing_id" ] || existing_id="$id"
      if [ "$existing_model" != "$spec" ]; then
        fail "model id '$id' already exists with a different MODEL in $existing_override; edit or remove that file first"
      fi
      override="$existing_override"
    else
      mkdir -p "$OVERRIDES_DIR"
      override="$OVERRIDES_DIR/$(localvllm_safe_id "$id").conf"
      {
        printf '# Created by localvllm use on %s.\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'ID=%q\n' "$id"
        printf 'MODEL=%q\n' "$spec"
        [ "$format" = "gguf" ] && printf 'FORMAT=%q\n' gguf
      } > "$override"
      chmod 600 "$override" 2>/dev/null || true
      echo "Created model override: $override"
    fi
  fi

  echo "Backend: $LOCALVLLM_BACKEND_LABEL ($LOCALVLLM_BACKEND)"
  echo "Selected model: $id"
  echo "Model: $spec"
  [ -n "$entry_source" ] && echo "Source: $entry_source"
  [ -n "$override" ] && echo "Override file: $override"
  [ "$format" = "gguf" ] && echo "Format: gguf (experimental in vLLM)"

  apply_active_model_change "$id"
}

backend_sleep_enabled() {
  [ "$(serve_env_value LOCALVLLM_ENABLE_SLEEP)" = "1" ]
}

vllm_is_sleeping() {
  local base response
  base="$(api_base_url)"
  api_auth_curl_args
  response="$(curl "${AUTH_CURL_ARGS[@]}" --max-time 5 -fsS "$base/is_sleeping" 2>/dev/null || true)"
  if [ -z "$response" ]; then
    printf 'unknown\n'
    return 0
  fi
  jq -r '.is_sleeping // "unknown"' <<<"$response" 2>/dev/null || printf 'unknown\n'
}

load_cmd() {
  local target="${1:-}"
  local base

  [ "$#" -le 1 ] || fail "usage: localvllm load [MODEL]"

  if [ "$target" = "all" ]; then
    fail "vLLM serves one model per server; use 'localvllm use MODEL' instead of 'load all'"
  fi

  if [ -n "$target" ]; then
    use_cmd "$target"
  elif ! service_is_active; then
    localvllm_resolve_active "$MODELS_DIR" "$ACTIVE_MODEL_FILE" "$OVERRIDES_DIR" ||
      fail "no active model is selected"
  fi

  if [ "$(localvllm_serving_mode)" = swap ]; then
    service_is_active || service_cmd start || return 1
    if [ -z "$target" ]; then target="$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)"; fi
    [ -n "$target" ] || { echo "Router ready; select a model in the dashboard or in an API request."; return 0; }
    base="$(api_base_url)"
    api_auth_curl_args
    echo "Loading $target..."
    curl "${AUTH_CURL_ARGS[@]}" --max-time "$LOCALVLLM_HEALTH_CHECK_TIMEOUT" -fsS "$base/upstream/$target/health" >/dev/null
    return $?
  fi
  if service_is_active; then
    if backend_sleep_enabled; then
      base="$(api_base_url)"
      api_auth_curl_args
      echo "Waking Local $LOCALVLLM_BACKEND_LABEL if it is sleeping..."
      if curl "${AUTH_CURL_ARGS[@]}" --max-time 300 -fsS -X POST "$base/wake_up" >/dev/null 2>&1; then
        echo "Local $LOCALVLLM_BACKEND_LABEL is awake."
        return 0
      fi
    fi
    echo "Local $LOCALVLLM_BACKEND_LABEL is already running."
    return 0
  fi

  service_cmd start
}

unload_cmd() {
  local base

  [ "$#" -eq 0 ] || fail "usage: localvllm unload"

  if ! service_is_active; then
    echo "Local $LOCALVLLM_BACKEND_LABEL is not running."
    return 0
  fi

  if [ "$(localvllm_serving_mode)" = swap ]; then
    api_auth_curl_args
    curl "${AUTH_CURL_ARGS[@]}" --max-time 180 -fsS -X POST "$(api_base_url)/api/models/unload" >/dev/null || return 1
    echo "Models unloaded; automatic routing remains available."
    return 0
  fi
  if backend_sleep_enabled && [ "$(vllm_is_sleeping)" != "true" ]; then
    base="$(api_base_url)"
    api_auth_curl_args
    echo "Putting Local $LOCALVLLM_BACKEND_LABEL to sleep (sleep mode keeps the process, releases GPU memory)..."
    if curl "${AUTH_CURL_ARGS[@]}" --max-time 300 -fsS -X POST "$base/sleep?level=1" >/dev/null 2>&1; then
      echo "Model is sleeping. Run 'localvllm load' to wake it, or 'localvllm stop' to stop the service."
      return 0
    fi
    echo "Warning: sleep endpoint failed; falling back to stopping the service." >&2
  elif backend_sleep_enabled; then
    echo "Local $LOCALVLLM_BACKEND_LABEL is already sleeping."
    return 0
  fi

  echo "Stopping vLLM releases its GPU memory."
  service_cmd stop
}

ui_usage() {
  cat <<'HELP'
Usage: localvllm ui [--open] [--docs|--dashboard|--api|--models]

  --docs       API documentation (automatic mode opens its dashboard)
  --dashboard  llama-swap model dashboard (requires automatic mode)
  --api        OpenAI-compatible API base URL
  --models     Model listing endpoint
  --open       Open the destination in this Linux desktop's browser
  -h, --help   Show this help

The selected backend must already be running. This command never starts a
service, loads a model, or changes direct/swap mode. If stopped, it prints
the command to start that backend. Direct mode provides API docs, not chat.

vLLM does not ship a chat UI. Connect Open WebUI, LibreChat, or another
OpenAI-compatible client to the printed /v1 base URL.

Examples:
  localvllm ui
  localvllm ui --docs --open
HELP
}

ui_cmd() {
  local target="docs" open_browser=0 base url registry browser_log

  if [ "$#" -eq 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then
    ui_usage
    return 0
  fi

  while [ "$#" -gt 0 ]; do
    case "$1" in
      --open) open_browser=1 ;;
      --docs|--dashboard|--api|--models) target="${1#--}" ;;
      -*) fail "usage: localvllm ui [--open] [--docs|--dashboard|--api|--models]" ;;
      *) fail "usage: localvllm ui [--open] [--docs|--dashboard|--api|--models]" ;;
    esac
    shift
  done

  base="$(api_base_url)"
  echo "Backend: $LOCALVLLM_BACKEND_LABEL ($LOCALVLLM_BACKEND)"
  case "$target" in
    dashboard)
      [ "$(localvllm_serving_mode)" = swap ] || fail "enable automatic switching first: localvllm --backend $LOCALVLLM_BACKEND mode swap"
      url="$base/ui"
      echo "Model dashboard:"
      ;;
    docs)
      if [ "$(localvllm_serving_mode)" = swap ]; then
        url="$base/ui"
        echo "Model dashboard:"
      else
        url="$base/docs"
        echo "vLLM API documentation:"
      fi
      ;;
    api)
      url="$base/v1"
      echo "OpenAI-compatible API base URL:"
      ;;
    models)
      url="$base/v1/models"
      echo "Model listing endpoint:"
      ;;
  esac
  echo "  $url"
  echo
  echo "OpenAI base URL: $base/v1"
  if [ "$(localvllm_serving_mode)" = swap ]; then
    echo "Automatic switching: choose a model from /v1/models in any compatible client."
  else
    echo "Direct mode: connect any compatible client to the base URL above."
  fi

  registry="$(api_key_registry_path)"
  if [ -f "$registry" ] && [ -n "$(api_key_active_secrets "$registry" | head -n1)" ]; then
    echo
    echo "API-key auth is enabled. Use your saved key as a Bearer token."
  fi

  if ! service_is_active; then
    echo
    echo "Service is not running. Start it yourself when ready:"
    echo "  localvllm --backend $LOCALVLLM_BACKEND start"
    echo "For direct/manual mode, select a model first with: localvllm --backend $LOCALVLLM_BACKEND use MODEL"
    echo 'This command does not start services, load models, or change serving mode.'
    [ "$open_browser" = 0 ] || return 1
    return 0
  fi
  if [ "$open_browser" -eq 1 ]; then
    require_api_tools
    api_auth_curl_args
    if ! curl "${AUTH_CURL_ARGS[@]}" --max-time 5 -fsS "$base/health" >/dev/null 2>&1; then
      echo 'Error: service is marked running, but its API is unavailable or still loading.' >&2
      echo "Check: localvllm --backend $LOCALVLLM_BACKEND status" >&2
      echo "Logs: localvllm --backend $LOCALVLLM_BACKEND logs --no-follow" >&2
      return 1
    fi
    if [ -z "${DISPLAY:-}" ] && [ -z "${WAYLAND_DISPLAY:-}" ]; then
      fail "no graphical desktop detected; open the URL above in a browser on this server, or use SSH port forwarding from your computer"
    fi
    browser_log="$AI_DIR/${LOCALVLLM_LOGS_SUBDIR:-logs}/browser.log"
    mkdir -p "$(dirname "$browser_log")"
    localvllm_rotate_log "$browser_log" || return 1
    (umask 077; : > "$browser_log") || return 1
    chmod 600 "$browser_log"
    if command -v xdg-open >/dev/null 2>&1 && xdg-open "$url" 9>&- >> "$browser_log" 2>&1; then
      echo "Browser request sent: $url"
    elif command -v gio >/dev/null 2>&1 && gio open "$url" 9>&- >> "$browser_log" 2>&1; then
      echo "Browser request sent: $url"
    else
      echo "Error: could not open the browser. Open $url manually." >&2
      echo "Browser launcher details: $browser_log" >&2
      return 1
    fi
  fi
}

# Turns a stream of chat deltas into printable text. Reasoning models put
# <think>...</think> before the answer; only the answer is kept.
chat_filter() {
  local show_thinking="$1"
  jq --unbuffered -Rnj --argjson show "$show_thinking" '
    def answer:
      if $show == 1 then . else
        gsub("<think>[\\s\\S]*?</think>\\s*"; "")
        | sub("<think>[\\s\\S]*$"; "")
        | sub("<(t(h(i(n(k)?)?)?)?)?$"; "")
      end;
    foreach (inputs | ltrimstr("data: ") | fromjson?
             | .choices[0].delta.content // empty) as $delta
      ({text: "", sent: 0, out: ""};
       .text += $delta
       | (.text | answer) as $seen
       | .out = $seen[.sent:]
       | .sent = ($seen | length);
       .out)'
}

# Terminal chat with the running server. It never starts or reconfigures it.
chat_cmd() (
  local model="" message="" one_shot=0 show_thinking=0 reply history='[]' payload tmp base listed
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --think) show_thinking=1; shift ;;
      -m|--message) [ "$#" -ge 2 ] || fail "missing value for $1"; message="$2"; one_shot=1; shift 2 ;;
      -*) fail 'usage: localvllm chat [MODEL] [-m TEXT] [--think]' ;;
      *) [ -z "$model" ] || fail 'usage: localvllm chat [MODEL] [-m TEXT] [--think]'; model="$1"; shift ;;
    esac
  done
  require_api_tools
  service_is_active || fail "the server is not running; start it: localvllm --backend $LOCALVLLM_BACKEND start"
  base="$(api_base_url)"
  listed="$(api_models)" || fail 'the API did not answer; it may still be loading (localvllm status)'
  if [ -z "$model" ]; then
    if [ "$(localvllm_serving_mode)" = swap ]; then
      model="$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)"
    fi
    grep -qxF -- "$model" <<< "$listed" || model="$(head -n1 <<< "$listed")"
  fi
  [ -n "$model" ] || fail 'the server lists no model'
  grep -qxF -- "$model" <<< "$listed" || fail "the server does not serve '$model'; it serves: $(paste -sd' ' <<< "$listed")"

  tmp="$(mktemp -d)" || exit 1
  trap 'rm -rf -- "$tmp"' EXIT
  [ "$one_shot" = 1 ] || echo "Chatting with $model. /reset clears the conversation, /exit leaves."

  while true; do
    if [ "$one_shot" = 0 ]; then
      printf '\nYou: '
      IFS= read -r message || { echo; return 0; }
      case "$message" in
        '') continue ;;
        /exit|/quit|/q) return 0 ;;
        /reset) history='[]'; echo 'Conversation cleared.'; continue ;;
      esac
    fi
    history="$(jq -c --arg text "$message" '. + [{role: "user", content: $text}]' <<< "$history")"
    printf '%s' "$history" | jq -c --arg model "$model" '{model: $model, messages: ., stream: true}' > "$tmp/request.json"
    api_auth_curl_args
    : > "$tmp/stream"
    if ! curl "${AUTH_CURL_ARGS[@]}" -N --connect-timeout 10 -fsS -H 'Content-Type: application/json' \
      --data-binary "@$tmp/request.json" "$base/v1/chat/completions" |
      tee "$tmp/stream" | chat_filter "$show_thinking"; then
      echo 'Error: chat request failed. A long conversation may not fit (/reset). Check: localvllm logs --no-follow' >&2
      [ "$one_shot" = 0 ] || return 1
      history="$(jq -c '.[:-1]' <<< "$history")"
      continue
    fi
    echo
    reply="$(chat_filter 0 < "$tmp/stream")"
    [ "$one_shot" = 0 ] || return 0
    history="$(jq -c --arg text "$reply" '. + [{role: "assistant", content: $text}]' <<< "$history")"
  done
)

disk_path_size() {
  local size
  [ -e "$1" ] || { printf -- '-\n'; return 0; }
  size="$(du -sb -- "$1" 2>/dev/null | awk '{print $1; exit}')"
  format_bytes_human "${size:-0}"
}

# Read-only report of where the disk space went.
disk_cmd() {
  local original="$LOCALVLLM_BACKEND" name id source model format path size probe
  local cache="${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}"
  [ "$#" = 0 ] || fail 'usage: localvllm disk'
  while IFS= read -r name; do
    localvllm_use_backend "$name" || continue
    echo "$LOCALVLLM_BACKEND_LABEL ($name)"
    printf '  %-34s %s\n' 'Engine environment' "$(disk_path_size "$VENV_DIR")"
    [ ! -d "$VENV_DIR.previous" ] || printf '  %-34s %s\n' 'Previous environment (rollback)' "$(disk_path_size "$VENV_DIR.previous")"
    while IFS=$'\t' read -r id source model format path; do
      [ -n "$id" ] || continue
      size='not downloaded'
      [ ! -e "$path" ] || size="$(format_bytes_human "$(localvllm_model_size_bytes "$path")")"
      printf '  %-34s %s\n' "$id" "$size"
    done < <(localvllm_model_entries "$MODELS_DIR" "$OVERRIDES_DIR" 2>/dev/null)
  done < <(localvllm_backend_list)
  localvllm_use_backend "$original" >/dev/null 2>&1 || true
  echo "Shared"
  printf '  %-34s %s\n' 'Download cache' "$(disk_path_size "$cache")"
  printf '  %-34s %s\n' 'Logs' "$(disk_path_size "$AI_DIR/${LOCALVLLM_LOGS_SUBDIR:-logs}")"
  probe="$AI_DIR"
  while [ ! -d "$probe" ] && [ "$probe" != / ]; do probe="$(dirname "$probe")"; done
  printf '  %-34s %s\n' "Free on the install disk" "$(df -h --output=avail "$probe" 2>/dev/null | tail -n1 | tr -d ' ')"
  echo "Model sizes count weight files; downloaded ones are also part of the cache."
}

bench_cmd() {
  local model=""
  if [ "$#" -gt 0 ] && [[ "$1" != -* ]]; then model="$1"; shift; fi
  [ -n "$model" ] || model="$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)"
  [ -n "$model" ] || fail 'usage: localvllm bench [MODEL] [--runs N] [--tokens N] [--type TYPE] [--json]'
  benchmark_cmd "$model" "$@"
}

# --- search, fit check, weight deletion, completion --------------------------

hf_cache_dir() {
  printf '%s\n' "${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}"
}

# TSV rows of popular Hugging Face models matching a query: id, downloads, task,
# gated. GGUF repositories are left out; vLLM support for them is experimental.
model_search_rows() {
  require_api_tools
  curl --get --connect-timeout 10 --max-time 30 -fsS "${HF_ENDPOINT:-https://huggingface.co}/api/models" \
    --data-urlencode "search=$1" -d sort=downloads -d direction=-1 -d limit=30 \
    -d 'expand[]=downloads' -d 'expand[]=pipeline_tag' -d 'expand[]=gated' -d 'expand[]=tags' |
    jq -r '[.[] | select((.tags // []) | index("gguf") | not)][:10][]
      | [.id, (.downloads // 0), (.pipeline_tag // "-"), (if (.gated // false) == false then "" else "gated" end)] | @tsv'
}

model_search_print() {
  awk -F'\t' '{printf "  %2d) %-55s %12s downloads  %s %s\n", NR, $1, $2, $3, $4}'
}

search_cmd() {
  local rows
  [ "$#" -ge 1 ] || fail 'usage: localvllm search WORDS'
  rows="$(model_search_rows "$*")" || fail 'Hugging Face search failed; check your network'
  [ -n "$rows" ] || { echo "No models found for: $*"; return 0; }
  model_search_print <<< "$rows"
  echo
  echo 'Check one: localvllm fit ORG/MODEL    Download: localvllm add ORG/MODEL'
}

# Prints "WEIGHT_BYTES TOTAL_BYTES" for a repository without downloading it.
model_remote_size() {
  [ -x "$VENV_DIR/bin/python" ] || return 1
  HF_HOME="$(hf_cache_dir)" HF_TOKEN="${LOCALVLLM_HF_TOKEN:-${HF_TOKEN:-}}" \
    "$VENV_DIR/bin/python" - "$1" "${2:-main}" 2>/dev/null <<'PY'
import sys
from huggingface_hub import HfApi
files = HfApi().model_info(sys.argv[1], revision=sys.argv[2], files_metadata=True, timeout=20).siblings
sizes = {f.rfilename: f.size or 0 for f in files}
def pick(suffix):
    found = {n: s for n, s in sizes.items() if n.endswith(suffix)}
    main = {n: s for n, s in found.items() if not n.rsplit('/', 1)[-1].startswith('consolidated')}
    return sum((main or found).values())
print(pick('.safetensors') or pick('.bin') or pick('.pt'), sum(sizes.values()))
PY
}

# fit_report ORG/MODEL [REVISION]: status 0 fits or unknown GPU, 3 does not fit
# the GPU, 4 not enough disk, 1 size unavailable.
fit_report() {
  local model="$1" revision="${2:-main}" sizes weights total vram gpus probe free status=0
  sizes="$(model_remote_size "$model" "$revision")" || return 1
  read -r weights total <<< "$sizes"
  [[ "$weights" =~ ^[0-9]+$ ]] && [ "$weights" -gt 0 ] || return 1
  echo "Model:    $model"
  echo "Weights:  $(format_bytes_gib "$weights") (whole download: $(format_bytes_gib "$total"))"
  vram="$(gpu_vram_total_min_bytes)"; gpus="$(gpu_count)"
  [ "$gpus" -ge 1 ] 2>/dev/null || gpus=1
  if [ "${vram:-0}" -gt 0 ]; then
    echo "GPU:      $(format_bytes_gib "$vram") x $gpus"
    case "$(awk -v m="$weights" -v v="$vram" -v g="$gpus" 'BEGIN {
      G = 1024 * 1024 * 1024; m /= G; t = v * g / G
      print (m * 1.15 + 1.5 <= t) ? "fits" : (m * 1.05 + 0.8 <= t) ? "tight" : "big" }')" in
      fits) echo 'Verdict:  should fit' ;;
      tight) echo 'Verdict:  tight; expect to lower MAX_MODEL_LEN' ;;
      big) echo 'Verdict:  too big for this GPU; look for a smaller or quantized (AWQ, GPTQ) version'; status=3 ;;
    esac
  else
    echo 'Verdict:  GPU memory unknown; cannot judge'
  fi
  if ! localvllm_cached_model_path "$model" "$revision" >/dev/null 2>&1; then
    probe="$(hf_cache_dir)"
    while [ ! -d "$probe" ] && [ "$probe" != / ]; do probe="$(dirname "$probe")"; done
    free="$(df -B1 --output=avail "$probe" 2>/dev/null | tail -n1 | tr -d ' ')"
    if [[ "$free" =~ ^[0-9]+$ ]] && [ "$free" -lt "$total" ]; then
      echo "Disk:     only $(format_bytes_gib "$free") free; not enough for this download"
      status=4
    fi
  fi
  return "$status"
}

fit_cmd() {
  local status=0
  if [ "$#" != 1 ] && { [ "$#" != 3 ] || [ "${2:-}" != --revision ]; }; then
    fail 'usage: localvllm fit ORG/MODEL [--revision REF]'
  fi
  [[ "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail 'use a Hugging Face ID such as ORG/MODEL'
  fit_report "$1" "${3:-main}" || status=$?
  [ "$status" != 1 ] || fail 'could not read the model size (network, access, or no engine installed)'
  return "$status"
}

# Asked before a download. An unreadable size never blocks it.
fit_gate() {
  local status=0 answer
  fit_report "$1" "$2" || status=$?
  [ "$status" = 3 ] || [ "$status" = 4 ] || return 0
  if [ -t 0 ] && [ -t 1 ]; then
    printf 'Download anyway? [y/N]: '
    read -r answer || return 1
    case "$answer" in y|Y|yes) return 0 ;; *) echo 'Nothing was downloaded.'; return 1 ;; esac
  fi
  [ "$status" != 4 ]
}

# Registrations in any backend, other than $2, that use model $1.
model_used_elsewhere() {
  local spec="$1" skip="$2" original="$LOCALVLLM_BACKEND" name file other found=1
  while IFS= read -r name; do
    localvllm_use_backend "$name" || continue
    for file in "$OVERRIDES_DIR"/*.conf; do
      [ -f "$file" ] && [ "$file" != "$skip" ] || continue
      IFS=$'\037' read -r _ other _ <<< "$(localvllm_override_meta "$file")"
      [ "$other" != "$spec" ] || found=0
    done
  done < <(localvllm_backend_list)
  localvllm_use_backend "$original" >/dev/null 2>&1 || true
  return "$found"
}

completion_cmd() {
  [ "$#" = 0 ] || [ "$*" = bash ] || fail 'usage: localvllm completion [bash]'
  cat <<EOF
# Tab completion for localvllm (bash).
_localvllm() {
  local cur prev words
  cur="\${COMP_WORDS[COMP_CWORD]}"
  prev="\${COMP_WORDS[COMP_CWORD-1]}"
  case "\$prev" in
    --backend|-b) words='vllm omni' ;;
    use|remove|chat|bench|load|suggest)
      words="\$(localvllm models --json 2>/dev/null | jq -r '.models[].id' 2>/dev/null)" ;;
    start|stop|restart|reload|status|doctor|logs|version) words='vllm omni all' ;;
    mode) words='direct swap' ;;
    autostart) words='on off status' ;;
    key) words='create list revoke rotate help' ;;
    backend) words='list install default' ;;
    add) compopt -o default; COMPREPLY=(); return ;;
    *) words='$LOCALVLLM_COMMAND_NAMES' ;;
  esac
  mapfile -t COMPREPLY < <(compgen -W "\$words" -- "\$cur")
}
complete -F _localvllm localvllm
EOF
}
