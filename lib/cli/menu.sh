# shellcheck shell=bash disable=SC2034,SC2154,SC1090

model_register() {
  local id="$1" spec="$2" file old meta
  mkdir -p "$OVERRIDES_DIR"
  file="$OVERRIDES_DIR/$(localvllm_safe_id "$id").conf"
  if [ -f "$file" ]; then
    meta="$(localvllm_override_meta "$file")"
    IFS=$'\037' read -r _ old _ <<< "$meta"
    [ -z "$old" ] || [ "$old" = "$spec" ] || { echo "Error: $id already points to a different model." >&2; return 1; }
    if [ -n "$old" ]; then return 0; fi
  fi
  # Append identity to a settings-only override without discarding its tuning.
  { printf 'ID=%q\n' "$id"; printf 'MODEL=%q\n' "$spec"; } >> "$file"
  chmod 600 "$file"
}

pull_cmd() {
  local model="${1:-}" revision="" file snapshot
  [ "$#" -gt 0 ] || fail 'usage: localvllm pull ORG/MODEL [--revision REF]'
  shift
  if [ "$#" -gt 0 ]; then
    if [ "$#" != 2 ] || [ "$1" != --revision ]; then
      fail 'usage: localvllm pull ORG/MODEL [--revision REF]'
    fi
    revision="$2"
    [ -n "$revision" ] || fail 'revision cannot be empty'
  fi
  [[ "$model" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || fail 'use a Hugging Face ID such as ORG/MODEL'
  [ -x "$VENV_DIR/bin/python" ] || fail "install the engine first: localvllm backend install $LOCALVLLM_BACKEND"
  file="$OVERRIDES_DIR/$(localvllm_safe_id "$model").conf"
  if [ -z "$revision" ] && [ -f "$file" ]; then
    revision="$( (set +u; unset REVISION; . "$file"; printf '%s' "${REVISION:-main}") )"
  fi
  revision="${revision:-main}"
  fit_gate "$model" "$revision" || return 1
  download_guidance
  echo "Downloading $model ($revision) for $LOCALVLLM_BACKEND; existing cached files are reused."
  if ! snapshot="$(HF_HOME="${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}" HF_TOKEN="${LOCALVLLM_HF_TOKEN:-${HF_TOKEN:-}}" \
    "$VENV_DIR/bin/python" - "$model" "$revision" <<'PY'
import sys
from huggingface_hub import snapshot_download
print(snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2]))
PY
  )"; then
    echo 'Download failed. Run the same command to resume cached files.' >&2
    download_guidance >&2
    return 1
  fi
  { [ -f "$snapshot/config.json" ] || [ -f "$snapshot/model_index.json" ]; } || { echo 'Downloaded repository is not a complete supported model folder (missing config.json or model_index.json).' >&2; return 1; }
  model_register "$model" "$model" || return 1
  printf 'REVISION=%q\n' "$revision" >> "$file"
  localvllm_link_cached_model "$model" "$revision"
  echo "Downloaded: $model"
  echo "Files: $snapshot"
  echo "Registered. Run localvllm --backend $LOCALVLLM_BACKEND reload to refresh automatic routing when ready."
}

add_cmd() {
  local path id
  [ "$#" -ge 1 ] || fail 'usage: localvllm add ORG/MODEL [--revision REF] | localvllm add /path/to/model'
  path="$(expand_path "$1")"
  # An existing local path always wins over a Hugging Face name.
  if [ ! -e "$path" ] && [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
    pull_cmd "$@"
    return
  fi
  [ "$#" = 1 ] || fail 'usage: localvllm add /path/to/model'
  if [ ! -d "$path" ] || ! { [ -f "$path/config.json" ] || [ -f "$path/model_index.json" ]; }; then
    fail 'choose a complete model folder containing config.json (or model_index.json) and all model components'
  fi
  path="$(realpath "$path")"
  id="$(basename "$path")"
  model_register "$id" "$path" || return 1
  echo "Added $id from $path. Files were not moved or copied."
  echo "Registered. Run localvllm --backend $LOCALVLLM_BACKEND reload to refresh automatic routing when ready."
}

menu_run() {
  "$SCRIPT_PATH" --backend "$LOCALVLLM_BACKEND" "$@"
}

menu_ensure_engine() {
  local answer
  localvllm_backend_installed "$LOCALVLLM_BACKEND" && return 0
  printf 'Install %s now? This downloads engine packages. [Y/n]: ' "$LOCALVLLM_BACKEND_LABEL"
  read -r answer || return 1
  case "$answer" in ''|y|Y|yes) menu_run backend install "$LOCALVLLM_BACKEND" ;; *) return 1 ;; esac
}

menu_start_model() {
  local id="$1"
  menu_ensure_engine || return 1
  if [ "$(localvllm_serving_mode)" = swap ]; then
    menu_run load "$id" || return 1
    echo "Ready. Use model '$id' at $(api_base_url)/v1."
  else
    menu_run use "$id" && menu_run start
  fi
}

# Prompt into MENU_REPLY; an empty answer cancels.
menu_ask() {
  MENU_REPLY=""
  printf '%s' "$1"
  read -r MENU_REPLY && [ -n "$MENU_REPLY" ]
}

menu_confirm() {
  menu_ask "$1 [y/N]: " || return 1
  case "$MENU_REPLY" in y|Y|yes) return 0 ;; *) return 1 ;; esac
}

# Run a command and keep its output on screen until Enter.
menu_show() {
  echo
  menu_run "$@" || echo 'That did not work; see the message above.'
  printf '\nPress Enter to continue. '
  read -r _ || true
}

menu_open_ui() {
  if [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    menu_run ui --open || echo 'Open the printed URL in your browser.'
  else
    menu_run ui
  fi
}

menu_use_after_add() {
  printf 'Use this model now? [Y/n]: '
  read -r MENU_REPLY || return 0
  case "$MENU_REPLY" in ''|y|Y|yes) menu_start_model "$1" || echo 'Could not start; see the error above.' ;; esac
}

menu_download() {
  local id
  menu_ask 'Hugging Face model ID (ORG/MODEL; empty cancels): ' || return 0
  id="$MENU_REPLY"
  if menu_ensure_engine && menu_run pull "$id"; then menu_use_after_add "$id"; fi
}

menu_add_folder() {
  local value
  echo 'Keep the complete model folder, including config.json or model_index.json and every required component.'
  menu_ask 'Model folder path (empty cancels): ' || return 0
  value="$MENU_REPLY"
  if menu_run add "$value"; then menu_use_after_add "$(basename "$(realpath "$(expand_path "$value")")")"; fi
}

menu_example() {
  local id=""
  model_examples
  menu_ask 'Download example number (empty cancels): ' || return 0
  if [ "$LOCALVLLM_BACKEND" = omni ]; then
    [ "$MENU_REPLY" != 1 ] || id=Qwen/Qwen2.5-Omni-3B
  else
    case "$MENU_REPLY" in 1) id=Qwen/Qwen3-4B ;; 2) id=Qwen/Qwen3-0.6B ;; esac
  fi
  if [ -n "$id" ] && menu_ensure_engine; then menu_run pull "$id" || echo 'Download failed; see the error above.'; fi
}

menu_search() {
  local rows id
  menu_ask 'Search Hugging Face for (empty cancels): ' || return 0
  rows="$(model_search_rows "$MENU_REPLY")" || { echo 'Search failed; check your network.'; return 0; }
  [ -n "$rows" ] || { echo 'No models found.'; return 0; }
  model_search_print <<< "$rows"
  menu_ask 'Download which number? (empty cancels): ' || return 0
  [[ "$MENU_REPLY" =~ ^[0-9]{1,2}$ ]] || { echo 'Choose a listed number.'; return 0; }
  id="$(awk -F'\t' -v n="$MENU_REPLY" 'NR == n + 0 {print $1}' <<< "$rows")"
  [ -n "$id" ] || { echo 'Choose a listed number.'; return 0; }
  if menu_ensure_engine && menu_run pull "$id"; then menu_use_after_add "$id"; fi
}

menu_models() {
  while true; do
    echo
    echo "Models | $LOCALVLLM_BACKEND_LABEL"
    echo '  Get      1) Search Hugging Face      2) Download by ID'
    echo '           3) Download an example      4) Add an existing folder'
    echo '  Check    5) Will it fit my GPU?      6) Suggest settings'
    echo '           7) Benchmark speed          8) Advanced tuning files'
    echo '  Manage   9) List models             10) Disk usage'
    echo '          11) Remove, keep files      12) Remove and delete files'
    menu_ask 'Choose (Enter goes back): ' || return 0
    case "$MENU_REPLY" in
      1) menu_search ;;
      2) menu_download ;;
      3) menu_example ;;
      4) menu_add_folder ;;
      5) if menu_ask 'Hugging Face ID (ORG/MODEL): '; then menu_show fit "$MENU_REPLY"; fi ;;
      6) menu_show suggest ;;
      7) menu_show bench ;;
      8)
        echo "Model tuning files: $OVERRIDES_DIR"
        echo 'Omni: preserve the upstream model deployment recipe; set ENGINE_DEFAULTS=1 to keep its native tuning.'
        echo 'Guide: https://github.com/hossbit/comai-linux-assistant-wiki/blob/main/Local-vLLM-Advanced.md' ;;
      9) menu_show models ;;
      10) menu_show disk ;;
      11)
        echo 'Remove registration and managed cache link only. Weight files and shared cache are preserved.'
        menu_ask 'Model ID (empty cancels): ' || continue
        local id="$MENU_REPLY"
        if menu_confirm 'Remove this registration?'; then menu_run remove "$id" || echo 'Removal failed; see the guidance above.'; fi ;;
      12)
        menu_ask 'Model ID to delete (empty cancels): ' || continue
        menu_show remove "$MENU_REPLY" --delete-files ;;
      *) echo 'Choose a listed number.' ;;
    esac
  done
}

menu_server() {
  local mode
  while true; do
    mode="$(localvllm_serving_mode)" || return 1
    echo
    echo "Server | $LOCALVLLM_BACKEND_LABEL | $mode"
    echo '  1) Start                             2) Stop'
    echo '  3) Restart                           4) Apply model changes (may restart)'
    echo '  5) Direct or automatic switching     6) Choose vLLM or Omni'
    echo '  7) Autostart at boot                 8) Sleep or unload the model'
    menu_ask 'Choose (Enter goes back): ' || return 0
    case "$MENU_REPLY" in
      1) if menu_ensure_engine; then menu_run start || echo 'Choose or add a model, then retry.'; fi ;;
      2) menu_run stop || echo 'Stop failed; see the error above.' ;;
      3) menu_run restart || echo 'Restart failed; see the error above.' ;;
      4) menu_run reload || echo 'Reload failed; see the error above.' ;;
      5)
        echo '1) Direct — clients connect straight to the engine (default)'
        echo '2) Automatic — install/use llama-swap; models load when requested'
        menu_ask 'Serving mode [1/2]: ' || continue
        case "$MENU_REPLY" in
          1) menu_run mode direct || echo 'Mode change failed; previous mode was retained.' ;;
          2) if menu_ensure_engine; then menu_run mode swap || echo 'Mode change failed; previous mode was retained.'; fi ;;
          *) echo 'Choose 1 or 2.' ;;
        esac ;;
      6)
        echo '1) vLLM — text, vision input, embeddings and reranking'
        echo '2) Omni — supported audio, image, video and multimodal generation'
        menu_ask 'Engine [1/2]: ' || continue
        case "$MENU_REPLY" in 1) localvllm_use_backend vllm ;; 2) localvllm_use_backend omni ;; *) echo 'Choose 1 or 2.' ;; esac ;;
      7)
        menu_run autostart status || true
        menu_ask 'Autostart [on/off, Enter keeps]: ' || continue
        case "$MENU_REPLY" in on|off) menu_run autostart "$MENU_REPLY" || echo 'Autostart change failed.' ;; *) echo 'Type on or off.' ;; esac ;;
      8) menu_run unload || echo 'Unload failed; see the error above.' ;;
      *) echo 'Choose a listed number.' ;;
    esac
  done
}

menu_keys() {
  local action
  while true; do
    echo
    echo "API keys | $LOCALVLLM_BACKEND_LABEL"
    echo '  1) List      2) Create      3) Rotate      4) Revoke'
    echo '  Changing a key may restart a running server.'
    menu_ask 'Choose (Enter goes back): ' || return 0
    case "$MENU_REPLY" in
      1) menu_run key list || true ;;
      2)
        printf 'Key name [default]: '; read -r MENU_REPLY || return 0
        menu_show key create "${MENU_REPLY:-default}" ;;
      3|4)
        action=rotate; [ "$MENU_REPLY" = 3 ] || action=revoke
        menu_run key list || continue
        menu_ask "Key ID to $action (empty cancels): " || continue
        local key_id="$MENU_REPLY"
        if menu_confirm "Really $action $key_id?"; then menu_show key "$action" "$key_id"; fi ;;
      *) echo 'Choose a listed number.' ;;
    esac
  done
}

menu_api() {
  while true; do
    echo
    echo "Chat and API | $LOCALVLLM_BACKEND_LABEL"
    echo '  1) Chat in this terminal'
    if [ "$(localvllm_serving_mode)" = swap ]; then echo '  2) Open model dashboard'; else echo '  2) Open API documentation'; fi
    echo '  3) API and storage details           4) API keys'
    menu_ask 'Choose (Enter goes back): ' || return 0
    case "$MENU_REPLY" in
      1) menu_run chat || echo 'Chat is unavailable; see the message above.' ;;
      2) menu_open_ui ;;
      3) menu_run models --paths || true; menu_show ui ;;
      4) menu_keys ;;
      *) echo 'Choose a listed number.' ;;
    esac
  done
}

menu_health() {
  while true; do
    echo
    echo "Health and updates | $LOCALVLLM_BACKEND_LABEL"
    echo '  1) Status                            2) Speed and queue metrics'
    echo '  3) Recent logs                       4) Doctor (find problems)'
    echo '  5) Versions                          6) Check for updates'
    echo '  7) Update all installed components   8) Roll back the last update'
    menu_ask 'Choose (Enter goes back): ' || return 0
    case "$MENU_REPLY" in
      1) menu_show status ;;
      2) menu_show status --metrics ;;
      3) menu_show logs --no-follow -n 40 ;;
      4) menu_show doctor ;;
      5) menu_show version ;;
      6) menu_show update --check ;;
      7)
        if menu_confirm 'Update manager, engines and router? Running services may restart.'; then
          "$SCRIPT_PATH" update --all || echo 'Update failed; see the error above.'
        fi ;;
      8) if menu_confirm "Return $LOCALVLLM_BACKEND to its previous environment?"; then menu_show update --rollback "$LOCALVLLM_BACKEND"; fi ;;
      *) echo 'Choose a listed number.' ;;
    esac
  done
}

menu_loop() {
  local choice id source model format path active state marker n mode runtime live
  local -a ids=()
  while true; do
    ids=(); active="$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)"
    state=stopped; service_is_active && state=running
    mode="$(localvllm_serving_mode)" || return 1
    runtime='{"states":{},"runtime_state_available":false}'
    if [ "$mode" = swap ]; then runtime="$(model_runtime_info)" || return 1; fi
    echo
    echo "Local vLLM | $LOCALVLLM_BACKEND_LABEL | $mode | $state"
    echo "Model folders: $MODELS_DIR"
    n=0
    while IFS=$'\t' read -r id source model format path; do
      [ -n "$id" ] || continue
      ids+=("$id"); n=$((n + 1)); marker='not downloaded'
      [ ! -d "$path" ] || marker='local files'
      if [ "$mode" = direct ] && [ "$id" = "$active" ]; then marker="$marker, selected"; fi
      if [ "$mode" = swap ]; then
        live="$(jq -r --arg id "$id" 'if .runtime_state_available then (.states[$id] // "unloaded") else "unavailable" end' <<< "$runtime")"
        marker="$marker, $live"
      fi
      printf '  %s) %s [%s]\n'  "$n" "$id" "$marker"
    done < <(localvllm_model_entries "$MODELS_DIR" "$OVERRIDES_DIR")
    [ "$n" -gt 0 ] || echo '  No models yet. Press d to download one.'
    echo
    echo '  Quick:  d) Download   r) Start   s) Stop   c) Chat'
    echo '  Menus:  m) Models     v) Server  a) Chat and API   h) Health and updates'
    echo '  q) Quit'
    printf 'Choose a model number or a letter: '
    read -r choice || return 0
    case "$choice" in
      q|Q) return 0 ;;
      d|D) menu_download ;;
      r|R) if menu_ensure_engine; then menu_run start || echo 'Choose or add a model, then retry.'; fi ;;
      s|S) menu_run stop || echo 'Stop failed; see the error above.' ;;
      c|C) menu_run chat || echo 'Chat is unavailable; see the message above.' ;;
      m|M) menu_models ;;
      v|V) menu_server ;;
      a|A) menu_api ;;
      h|H) menu_health ;;
      *)
        if [[ "$choice" =~ ^[0-9]{1,4}$ ]] && ((10#$choice > 0 && 10#$choice <= ${#ids[@]})); then
          menu_start_model "${ids[10#$choice-1]}" || echo 'Could not start; see the error above.'
        else
          echo 'Choose a listed model number or letter.'
        fi ;;
    esac
  done
}

setup_flow() {
  local engine mode source model answer previous_backend="$LOCALVLLM_BACKEND"
  echo 'Guided setup — choose a backend, serving method, and model.'
  echo 'Nothing is started automatically. You can always use the independent commands instead.'
  echo '1) vLLM — text, coding, supported vision input, embeddings and reranking'
  echo '2) Omni — supported image/audio/video generation; model-specific recipes may be required'
  printf 'Backend [1/2, empty cancels]: '; read -r engine || return 0
  case "$engine" in 1) engine=vllm ;; 2) engine=omni ;; '') return 0 ;; *) echo 'Error: choose 1 or 2. Retry: localvllm setup' >&2; return 1 ;; esac
  localvllm_use_backend "$engine" || return 1
  if service_is_active; then
    echo "Error: $engine is running. Setup will not restart it or interrupt requests." >&2
    echo "Next: localvllm --backend $engine stop, then localvllm setup" >&2
    localvllm_use_backend "$previous_backend"
    return 1
  fi
  echo '1) Direct/manual — choose one model yourself (recommended starting point)'
  echo '2) Automatic switching — clients choose model IDs; adds llama-swap and a dashboard'
  printf 'Serving method [1/2, default 1]: '; read -r mode || return 0
  case "$mode" in ''|1) mode=direct ;; 2) mode=swap ;; *) echo 'Error: choose 1 or 2. Retry: localvllm setup' >&2; return 1 ;; esac
  echo '1) Download a Hugging Face model'
  echo '2) Use your own complete model folder'
  echo '3) Choose a model already registered in this backend'
  printf 'Model source [1/2/3, empty cancels]: '; read -r source || return 0
  case "$source" in
    1) printf 'Hugging Face ID (ORG/MODEL): ' ;;
    2) printf 'Complete model folder path: ' ;;
    3) menu_run models || return 1; printf 'Registered model ID: ' ;;
    '') return 0 ;;
    *) echo 'Error: choose 1, 2, or 3. Retry: localvllm setup' >&2; return 1 ;;
  esac
  read -r model || return 0
  [ -n "$model" ] || { echo 'Cancelled; no configuration was changed.'; return 0; }
  if [ "$source" = 1 ] && ! [[ "$model" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    echo 'Error: enter a Hugging Face ID such as ORG/MODEL. No configuration was changed.' >&2; return 1
  fi
  if [ "$source" = 2 ]; then
    model="$(expand_path "$model")"
    if [ ! -d "$model" ] || ! { [ -f "$model/config.json" ] || [ -f "$model/model_index.json" ]; }; then
      echo 'Error: choose a complete model folder with config.json or model_index.json.' >&2
      echo "Next: localvllm --backend $engine help models" >&2; return 1
    fi
  fi
  if [ "$source" = 3 ] && ! localvllm_find_entry "$MODELS_DIR" "$model" "$OVERRIDES_DIR" >/dev/null 2>&1; then
    echo "Error: model is not registered for $engine. Next: localvllm --backend $engine models" >&2; return 1
  fi
  echo "Plan: backend=$engine; serving=$mode; model=$model"
  echo 'Missing engine packages may be installed after an explicit prompt.'
  [ "$source" != 1 ] || echo 'This downloads model files; check disk space and model access first.'
  [ "$mode" != swap ] || echo 'Enabling automatic switching may download the verified llama-swap binary.'
  echo 'The final step saves this backend as your default. Services remain stopped.'
  printf 'Apply this setup? [y/N]: '; read -r answer || return 0
  case "$answer" in y|Y|yes) ;; *) echo 'Cancelled; no configuration was changed.'; return 0 ;; esac
  localvllm_acquire_global_lock
  if service_is_active; then
    echo "Error: $engine was started while setup was open; no setup commands were applied." >&2
    echo "Next: localvllm --backend $engine stop, then retry setup when ready." >&2
    return 1
  fi
  menu_ensure_engine || return 1
  if [ "$source" = 1 ]; then menu_run pull "$model" || return 1; fi
  menu_run use "$model" || return 1
  menu_run mode "$mode" || return 1
  menu_run backend default "$engine" || return 1
  echo "Configured $engine in $mode mode. No service or model was started."
  echo "Next: localvllm --backend $engine start"
  echo "Check: localvllm --backend $engine status"
  if [ "$mode" = swap ]; then echo 'Clients send a registered model ID in each request; ui opens the model dashboard.'
  else echo 'Clients use the selected model; ui opens API documentation, not a chat interface.'; fi
  echo "After starting: localvllm --backend $engine ui --open"
}

setup_cmd() {
  if [ "$#" = 1 ] && { [ "$1" = --help ] || [ "$1" = -h ]; }; then help_topic paths; return; fi
  [ "$#" = 0 ] || fail 'usage: localvllm setup'
  if [ ! -t 0 ] || [ ! -t 1 ]; then
    echo 'Error: guided setup needs an interactive terminal.' >&2
    echo 'Next: localvllm help paths for independent commands usable in scripts.' >&2
    return 1
  fi
  setup_flow
}

menu_cmd() {
  [ "$#" = 0 ] || fail 'usage: localvllm menu'
  if [ ! -t 0 ] || [ ! -t 1 ]; then
    fail "menu needs an interactive terminal; scripts can use 'localvllm add', 'use', 'start', and 'mode'"
  fi
  if ! menu_configured; then
    menu_offer_setup
    return
  fi
  menu_loop
}

# menu_configured: true when any installed backend has a registered model.
menu_configured() {
  local original="$LOCALVLLM_BACKEND" name found=1
  while IFS= read -r name; do
    localvllm_use_backend "$name" || continue
    if localvllm_backend_installed "$name" && localvllm_has_model_entries "$MODELS_DIR" "$OVERRIDES_DIR"; then
      found=0
      break
    fi
  done < <(localvllm_backend_list)
  localvllm_use_backend "$original" >/dev/null 2>&1 || true
  return "$found"
}

menu_offer_setup() {
  local answer
  printf 'No engine with a model is set up yet. Run the guided setup? [Y/n]: '
  read -r answer || return 1
  case "${answer,,}" in
    ''|y|yes) setup_flow ;;
    *) menu_loop ;;
  esac
}

# Estimates describe unquantized weight storage, not total inference memory.
model_examples() {
  if [ "$LOCALVLLM_BACKEND" = omni ]; then
    echo '1) Omni example: Qwen/Qwen2.5-Omni-3B — audio/vision; roughly 6 GB of BF16 core weights.'
    echo 'https://huggingface.co/Qwen/Qwen2.5-Omni-3B'
    echo 'Multi-stage generation needs extra memory and the matching upstream deployment recipe:'
    echo 'https://docs.vllm.ai/projects/vllm-omni/en/latest/models/supported_models/'
  else
    echo '1) Chat example: Qwen/Qwen3-4B — roughly 8 GB of BF16 weights.'
    echo 'https://huggingface.co/Qwen/Qwen3-4B'
    echo '2) Small chat example: Qwen/Qwen3-0.6B — roughly 1.2 GB of BF16 weights.'
    echo 'https://huggingface.co/Qwen/Qwen3-0.6B'
  fi
  echo 'Inference needs additional memory for caches and runtime; context and concurrency increase it.'
  echo "Download: localvllm --backend $LOCALVLLM_BACKEND add ORG/MODEL"
  echo 'Custom Hugging Face IDs and existing model folders are also supported.'
}

download_guidance() {
  local cache="${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}" probe
  probe="$cache"
  while [ ! -d "$probe" ] && [ "$probe" != / ]; do probe="$(dirname "$probe")"; done
  echo "Download cache: $cache"
  df -h --output=avail,target "$probe" 2>/dev/null || true
  echo 'Allow space for all repository files; downloads reuse cached files.'
  echo 'Gated/private model: accept access conditions on its Hugging Face page first.'
  echo 'Provide a read token through HF_TOKEN or LOCALVLLM_HF_TOKEN in your environment.'
  echo 'If access is denied, check your account permissions; for connection errors, check your network.'
}

remove_cmd() {
  local id="" file link backup delete=0 yes=0 arg spec="" repo="" answer
  for arg in "$@"; do
    case "$arg" in
      --delete-files) delete=1 ;;
      --yes) yes=1 ;;
      -*) fail 'usage: localvllm remove MODEL [--delete-files [--yes]]' ;;
      *) [ -z "$id" ] || fail 'usage: localvllm remove MODEL [--delete-files [--yes]]'; id="$arg" ;;
    esac
  done
  [ -n "$id" ] || fail 'usage: localvllm remove MODEL [--delete-files [--yes]]'
  file="$(localvllm_override_file_for_id "$OVERRIDES_DIR" "$id")" || file=""
  if [ -z "$file" ] || [ ! -f "$file" ]; then
    fail "No registration found for '$id'. Move manually managed folders outside the model library to stop discovering them."
  fi
  [ "$delete" = 1 ] || [ "$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)" != "$id" ] || fail 'Select another direct-mode model before removing this one.'
  if service_is_active; then fail 'Stop this backend before removing a registration.'; fi
  link="$MODELS_DIR/$(localvllm_safe_id "$id")"
  if [ -e "$link" ] && [ ! -L "$link" ]; then fail 'Move this model folder outside the library first; its files were preserved.'; fi
  if [ "$delete" = 1 ]; then
    IFS=$'\037' read -r _ spec _ <<< "$(localvllm_override_meta "$file")"
    [[ "$spec" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && [ ! -e "$spec" ] ||
      fail 'Only downloaded Hugging Face models can be deleted; your own folders are never touched.'
    ! model_used_elsewhere "$spec" "$file" || fail "Another registration still uses $spec; remove it first."
    repo="$(hf_cache_dir)/hub/models--${spec//\//--}"
    [ -d "$repo" ] || fail "No downloaded files found for $spec."
    echo "This permanently deletes $(disk_path_size "$repo") in $repo (all revisions)."
    if [ "$yes" != 1 ]; then
      [ -t 0 ] || fail 'add --yes to delete without a prompt'
      printf 'Delete these files? [y/N]: '
      read -r answer || return 1
      case "$answer" in y|Y|yes) ;; *) echo 'Cancelled; nothing was removed.'; return 0 ;; esac
    fi
  fi
  backup="$(mktemp -d "$CONF_DIR/removed-model.XXXXXX")" || return 1
  cp -a "$file" "$backup/registration.conf" || return 1
  if [ -L "$link" ]; then
    case "$(readlink -f "$link")" in
      "${LOCALVLLM_HF_HOME:-$AI_DIR/$LOCALVLLM_HF_CACHE_SUBDIR}"/hub/models--*/snapshots/*) mv "$link" "$backup/library-link" || return 1 ;;
      *) fail 'This is a user-managed link. Move it outside the library first.' ;;
    esac
  fi
  mv "$file" "$backup/original.conf" || return 1
  if [ "$delete" = 1 ]; then
    rm -rf -- "$repo" || return 1
    if [ "$(cat "$ACTIVE_MODEL_FILE" 2>/dev/null || true)" = "$id" ]; then
      rm -f "$ACTIVE_MODEL_FILE"
      echo 'No model is selected now.'
    fi
    echo "Removed $id and deleted its downloaded files. Registration backup: $backup"
  else
    echo "Removed registration: $id. Model weights and cache were preserved. Backup: $backup"
  fi
  echo "Run localvllm --backend $LOCALVLLM_BACKEND reload before starting to refresh the launcher."
}
