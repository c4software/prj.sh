#!/usr/bin/env bash
# proj - fzf-powered project launcher
# Requires: fzf, gum, git

PROJ_PATH="${PROJ_PATH:-${HOME}/projets}"
# Drop trailing slashes so "${full#"$PROJ_PATH/"}" strips the prefix reliably.
while [[ "$PROJ_PATH" == */ && "$PROJ_PATH" != / ]]; do PROJ_PATH="${PROJ_PATH%/}"; done

# === Helpers ===

# Hands the directory to cd into back to the `proj` shell function.
# The function passes a file in PROJ_CD_FILE, so stdout stays on the terminal
# (list, help, TUIs…). Run directly, without the function, the path is printed.
emit_cd() {
  if [[ -n "${PROJ_CD_FILE:-}" ]]; then
    printf '%s' "$1" >"$PROJ_CD_FILE"
  else
    echo "$1"
  fi
  exit 0
}

unique_name() {
  local base="$1"
  local candidate="$base"
  local i=2
  while [[ -e "$PROJ_PATH/$candidate" ]]; do
    candidate="${base}-$i"
    ((i++))
  done
  echo "$candidate"
}

# Cleans a relative path segment by segment: spaces become dashes, characters
# outside [a-zA-Z0-9_.-] are dropped, and empty, "." and ".." segments are
# removed, so the result can never leave PROJ_PATH. Fails if nothing is left.
sanitize_rel_path() {
  local -a raw=() parts=()
  local seg
  IFS='/' read -ra raw <<<"$1"
  for seg in "${raw[@]}"; do
    seg="${seg// /-}"
    seg="${seg//[^a-zA-Z0-9_.-]/}"
    [[ -z "$seg" || "$seg" == "." || "$seg" == ".." ]] && continue
    parts+=("$seg")
  done
  [[ ${#parts[@]} -eq 0 ]] && return 1
  local IFS='/'
  echo "${parts[*]}"
}

# Depending of the OS, stat has different syntax.
# This function abstracts that away and returns the most recent modification epoch for a project dir (considering .git if present).
if stat -c %Y / >/dev/null 2>&1; then
  _stat_mtime() { stat -c %Y "$@" 2>/dev/null; }
else
  _stat_mtime() { stat -f %m "$@" 2>/dev/null; }
fi

get_modified_epoch() {
  local dir="$1" epoch=""
  if [[ -d "$dir/.git" ]]; then
    epoch=$(_stat_mtime "$dir/.git/refs" "$dir/.git/COMMIT_EDITMSG" | sort -rn | head -n1)
  fi
  [[ -z "$epoch" ]] && epoch=$(_stat_mtime "$dir")
  echo "${epoch:-0}"
}

# Sets AGE to a human age ("today", "3d ago"…): a variable rather than stdout,
# so callers looping over every project don't pay a subshell per call.
epoch_to_age() {
  local mod_epoch="${1:-0}"
  local epoch_now="${2:-$(date +%s)}"
  local diff=$(((epoch_now - mod_epoch) / 86400))
  if ((diff < 1)); then
    AGE="today"
  elif ((diff < 7)); then
    AGE="${diff}d ago"
  elif ((diff < 30)); then
    AGE="$((diff / 7))w ago"
  elif ((diff < 365)); then
    AGE="$((diff / 30))mo ago"
  else
    AGE="$((diff / 365))y ago"
  fi
}

# Returns the list of leaf project dirs to display in the selector.
#
# Traversal strategy: breadth-first queue, up to 2 levels deep.
# Each queue entry is "path:remaining_depth".
#
# For each dir we encounter:
#   - Is a git repo, or has visible files (non-hidden) → it's a project, emit it.
#   - Otherwise, has subdirs + depth remaining → push subdirs onto queue.
#   - Otherwise (no subdirs, or depth exhausted) → emit as-is (empty leaf).
#
# Why globs instead of `find | grep -q`:
#   find+grep spawns 2 processes per directory. Globs run in the current shell,
#   which is significantly faster when scanning many directories.
#
# Why iterative (index-based) instead of recursive:
#   Each recursive call in bash forks a subshell. An index walk over an array
#   avoids that overhead entirely.
collect_projects() {
  local -a queue=()
  local item dir depth f found sub

  # Seed the queue with top-level dirs, each at full depth (2).
  while IFS= read -r dir; do
    [[ -n "$dir" ]] && queue+=("$dir:2")
  done < <(find "$PROJ_PATH" -mindepth 1 -maxdepth 1 -type d 2>/dev/null)

  local i=0
  while ((i < ${#queue[@]})); do
    item="${queue[i++]}"
    dir="${item%:*}"
    depth="${item##*:}"

    # A git repo is always a project, even with only dotfiles and subdirs at its root.
    found=0
    [[ -e "$dir/.git" ]] && found=1

    # Glob `dir/*` matches only non-hidden entries; check for at least one file.
    if ((!found)); then
      for f in "$dir"/*; do
        [[ -f "$f" ]] && { found=1; break; }
      done
    fi

    if ((found)); then
      echo "$dir"
    else
      # Collect subdirs via trailing-slash glob (no `find` subprocess).
      local -a subdirs=()
      for f in "$dir"/*/; do
        [[ -d "$f" ]] && subdirs+=("${f%/}")
      done
      if [[ ${#subdirs[@]} -eq 0 ]] || ((depth <= 0)); then
        echo "$dir"
      else
        for sub in "${subdirs[@]}"; do
          queue+=("$sub:$((depth - 1))")
        done
      fi
    fi
  done
}

# Prints "epoch<space>path" for every project, most recently modified first.
#
# Same dates as get_modified_epoch, but with a single `stat` call for every
# project instead of a few processes per project: the paths to stat are
# gathered first, then each mtime is mapped back to its project by position.
sorted_projects() {
  local -a dirs=() files=() owners=() mtimes=() git_epoch=()
  local dir f i line

  while IFS= read -r dir; do
    [[ -n "$dir" ]] && dirs+=("$dir")
  done < <(collect_projects)
  ((${#dirs[@]})) || return 0

  # owners[k] = "<project index>:d" (the dir itself) or ":g" (a .git entry).
  for i in "${!dirs[@]}"; do
    dir="${dirs[i]}"
    files+=("$dir")
    owners+=("$i:d")
    if [[ -d "$dir/.git" ]]; then
      for f in "$dir/.git/refs" "$dir/.git/COMMIT_EDITMSG"; do
        if [[ -e "$f" || -L "$f" ]]; then
          files+=("$f")
          owners+=("$i:g")
        fi
      done
    fi
  done

  while IFS= read -r line; do
    mtimes+=("$line")
  done < <(_stat_mtime "${files[@]}")

  # If stat skipped a path, positions no longer line up: fall back to the
  # per-project computation rather than show wrong dates.
  if ((${#mtimes[@]} != ${#files[@]})); then
    for dir in "${dirs[@]}"; do
      printf '%s %s\n' "$(get_modified_epoch "$dir")" "$dir"
    done | sort -rn
    return
  fi

  # Most recent .git entry per project.
  local -a dir_epoch=()
  for i in "${!files[@]}"; do
    local idx="${owners[i]%:*}" m="${mtimes[i]}"
    if [[ "${owners[i]}" == *:d ]]; then
      dir_epoch[idx]="$m"
    elif [[ -z "${git_epoch[idx]:-}" ]] || ((m > git_epoch[idx])); then
      git_epoch[idx]="$m"
    fi
  done

  for i in "${!dirs[@]}"; do
    printf '%s %s\n' "${git_epoch[i]:-${dir_epoch[i]:-0}}" "${dirs[i]}"
  done | sort -rn
}

# === Check projects dir exists ===
check_proj_path() {
  if [[ ! -d "$PROJ_PATH" ]]; then
    echo "❌ Projects directory not found: $PROJ_PATH" >&2
    echo "   Create it manually or set PROJ_PATH to an existing directory." >&2
    return 1
  fi
}

# === Run action on a project ===
run_action() {
  local action="$1"
  local full_path="$2"

  case "$action" in
  cd)
    emit_cd "$full_path"
    ;;
  open)
    # xdg-open first: on some Linux distros `open` is openvt, not a file opener.
    if command -v xdg-open >/dev/null 2>&1; then
      xdg-open "$full_path" >/dev/null 2>&1
    elif command -v open >/dev/null 2>&1; then
      open "$full_path"
    else
      echo "❌ Neither 'xdg-open' nor 'open' is available." >&2
      exit 1
    fi
    exit
    ;;
  opencode)
    command -v opencode >/dev/null 2>&1 || { echo "❌ 'opencode' command not found." >&2; exit 1; }
    opencode "$full_path"
    exit
    ;;
  claude)
    # claude takes a prompt, not a directory: start it from inside the project.
    command -v claude >/dev/null 2>&1 || { echo "❌ 'claude' command not found." >&2; exit 1; }
    cd "$full_path" && claude
    exit
    ;;
  esac
}

# === Main selector (fzf-based) ===
selector() {
  check_proj_path || return 1

  local query="${1:-}"

  # Detect if query looks like a Git URL and auto-clone
  if [[ -n "$query" ]] && [[ "$query" =~ ^(https?://|git@|ssh://) || "$query" =~ \.git$ ]]; then
    cmd_clone "$query" "${2:-}"
    return
  fi

  local epoch_now mod_epoch full dir entry line AGE
  epoch_now=$(date +%s)

  local choices=()
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    mod_epoch="${entry%% *}"
    full="${entry#* }"
    dir="${full#"$PROJ_PATH/"}"

    # Filter by query
    if [[ -n "$query" ]] && [[ "$dir" != *"$query"* ]]; then
      continue
    fi

    epoch_to_age "$mod_epoch" "$epoch_now"
    printf -v line "%s\t%-40s  %s" "$full" "$dir" "$AGE"
    choices+=("$line")
  done < <(sorted_projects)

  if [[ ${#choices[@]} -eq 0 ]] && [[ -z "$query" ]]; then
    echo "📂 No projects found in $PROJ_PATH" >&2
    return 1
  fi

  # autojump-style: with a query, jump directly to the first (most recent) match
  if [[ -n "$query" ]] && [[ ${#choices[@]} -gt 0 ]]; then
    run_action cd "${choices[0]%%$'\t'*}"
  fi

  # Reaching the picker with a query means nothing matched: only offer to create it.
  if [[ -n "$query" ]]; then
    choices+=("NEW	+ New project: $query	")
  else
    choices+=("NEW	+ New project	")
  fi

  # fzf runs --preview through $SHELL: force bash, the snippet below is bash.
  local user_selection
  user_selection=$(printf "%s\n" "${choices[@]}" |
    SHELL="$(command -v bash)" fzf --ansi --reverse --height=30 \
      --with-nth=2.. \
      --delimiter=$'\t' \
      --prompt="Select a project: " \
      --header="$(printf '%d projects in %s' "$((${#choices[@]} - 1))" "$PROJ_PATH")" \
      --footer="Enter: cd  |  Ctrl-O: open  |  Ctrl-E: opencode  |  Ctrl-A: claude  |  Ctrl-N: new" \
      --expect=enter,ctrl-o,ctrl-e,ctrl-a,ctrl-n \
      --preview='dir={1}; if [[ ! -d "$dir" ]]; then echo "(new project)"; else readme=$(find "$dir" -maxdepth 1 -iname "readme*" -type f 2>/dev/null | head -1); if [[ -n "$readme" ]]; then if command -v bat >/dev/null 2>&1; then bat --style=plain --color=always "$readme"; else cat "$readme"; fi; else ls --color=always -lAh --group-directories-first "$dir" 2>/dev/null || ls -lAh "$dir"; fi; fi' \
      --preview-window=down:5:wrap)

  local key selected
  key=$(echo "$user_selection" | head -n1)
  selected=$(echo "$user_selection" | sed -n 2p)

  # Ctrl-N works even when nothing matches; any other key needs a selection.
  if [[ "$key" == "ctrl-n" ]] || [[ "$selected" == NEW$'\t'* ]]; then
    cmd_new "$query"
    return
  fi

  [[ -z "$selected" ]] && return 0

  local full_path="${selected%%$'\t'*}"

  case "$key" in
  enter) run_action cd "$full_path" ;;
  ctrl-o) run_action open "$full_path" ;;
  ctrl-e) run_action opencode "$full_path" ;;
  ctrl-a) run_action claude "$full_path" ;;
  esac
}

# === Create new project ===
cmd_new() {
  check_proj_path || return 1

  local suggested="${1:-}"
  local name

  if [[ -n "$suggested" ]]; then
    name="$suggested"
  else
    name=$(gum input --placeholder "e.g. my-new-project" --prompt "Project name: ")
    [[ -z "$name" ]] && return 1
  fi

  local base="${name// /-}"
  base="${base//[^a-zA-Z0-9_-]/}"
  if [[ -z "$base" ]]; then
    echo "❌ Invalid project name: $name (use letters, digits, '-' or '_')" >&2
    return 1
  fi
  base=$(unique_name "$base")

  local dir="$PROJ_PATH/$base"
  mkdir -p "$dir" || return 1
  echo "✅ Created $dir" >&2
  emit_cd "$dir"
}

# Strips trailing slashes and a trailing ".git" from a URI.
_trim_uri() {
  local uri="$1"
  while [[ "$uri" == */ ]]; do uri="${uri%/}"; done
  echo "${uri%.git}"
}

# Extracts the "namespace/repo" path carried by a git URI, so a clone mirrors
# the remote layout instead of flattening everything at the root of PROJ_PATH.
#
#   git@github.com:acme/api.git          → acme/api
#   https://gitlab.com/acme/team/api.git → acme/team/api
#   ssh://git@host:2222/acme/api.git     → acme/api
#   /srv/git/api.git                     → api          (no namespace available)
repo_path_from_uri() {
  local uri path
  uri=$(_trim_uri "$1")

  if [[ "$uri" == file://* ]]; then
    path="${uri#file://}" # local repo behind a URL: no namespace to reuse
    path="${path##*/}"
  elif [[ "$uri" == *://* ]]; then
    path="${uri#*://}" # drop scheme
    [[ "$path" == */* ]] || return 1 # host only, no repository path
    path="${path#*/}"  # drop [user@]host[:port]
  elif [[ "$uri" == *:* && "$uri" != /* ]]; then
    path="${uri#*:}" # scp-like syntax: user@host:namespace/repo.git
  else
    path="${uri##*/}" # plain local path: keep the repo dir only
  fi

  path=$(sanitize_rel_path "$path") || return 1
  echo "$path" | tr '[:upper:]' '[:lower:]'
}

# Identifies a repository regardless of how its URI is spelled: the https and
# ssh forms of a remote give the same "host/namespace/repo", while the same
# namespace on two hosts (github vs gitlab) stays distinct.
repo_id_from_uri() {
  local uri host path resolved
  uri="$1"

  if [[ "$uri" == file://* || "$uri" == /* || "$uri" == .* || "$uri" != *:* ]]; then
    path="${uri#file://}"
    while [[ "$path" == */ ]]; do path="${path%/}"; done
    # Local repository: compare resolved absolute paths (resolved before
    # dropping ".git", so bare repos like /srv/git/api.git are found).
    if [[ -d "$path" ]] && resolved=$(cd "$path" 2>/dev/null && pwd -P); then
      path="$resolved"
    fi
    path="${path%.git}"
    [[ -n "$path" ]] || return 1
    echo "local:$path"
    return
  fi

  uri=$(_trim_uri "$uri")
  if [[ "$uri" == *://* ]]; then
    uri="${uri#*://}"
    [[ "$uri" == */* ]] || return 1
    host="${uri%%/*}"
    path="${uri#*/}"
    host="${host##*@}" # drop user@
    host="${host%%:*}" # drop :port
  else
    host="${uri%%:*}"
    host="${host##*@}"
    path="${uri#*:}"
  fi

  path=$(sanitize_rel_path "$path") || return 1
  [[ -n "$host" ]] || return 1
  echo "$host/$path" | tr '[:upper:]' '[:lower:]'
}

# === Clone repo ===
cmd_clone() {
  check_proj_path || return 1
  [[ $# -eq 0 ]] && echo "Usage: proj clone <uri> [name]" >&2 && return 1

  local uri="$1"
  local custom="${2:-}"
  local name

  if ! command -v git >/dev/null 2>&1; then
    echo "❌ git command not found. Please install Git." >&2
    return 1
  fi

  if [[ -n "$custom" ]]; then
    name=$(sanitize_rel_path "$custom") || {
      echo "❌ Invalid project name: $custom" >&2
      return 1
    }
  else
    name=$(repo_path_from_uri "$uri") || {
      echo "❌ Unable to derive a project name from: $uri" >&2
      return 1
    }
  fi

  # Already cloned? Open the existing checkout instead of cloning it again.
  local existing="$PROJ_PATH/$name"
  if [[ -e "$existing/.git" ]]; then
    local origin wanted_id origin_id
    origin=$(git -C "$existing" remote get-url origin 2>/dev/null)
    wanted_id=$(repo_id_from_uri "$uri")
    origin_id=$(repo_id_from_uri "$origin")
    if [[ -n "$wanted_id" && "$wanted_id" == "$origin_id" ]]; then
      echo "📂 Already cloned, opening $existing" >&2
      run_action cd "$existing"
    fi
  fi

  name=$(unique_name "$name")
  local target="$PROJ_PATH/$name"

  # Remember the first parent that does not exist yet, to clean up on failure.
  local created="" parent
  parent=$(dirname "$target")
  while [[ ! -d "$parent" && "$parent" != "$PROJ_PATH" ]]; do
    created="$parent"
    parent=$(dirname "$parent")
  done
  mkdir -p "$(dirname "$target")" || return 1

  echo "📦 Cloning $uri → $target..." >&2
  if git clone "$uri" "$target" >&2; then
    emit_cd "$target"
  fi

  # Remove the namespace dirs created for nothing, so they don't show as projects.
  if [[ -n "$created" ]]; then
    parent=$(dirname "$target")
    while [[ "$parent" != "$(dirname "$created")" ]] && rmdir "$parent" 2>/dev/null; do
      parent=$(dirname "$parent")
    done
  fi
  return 1
}

# === List projects ===
cmd_list() {
  check_proj_path || return 1

  local entries
  entries=$(sorted_projects)
  if [[ -z "$entries" ]]; then
    echo "📂 No projects found in $PROJ_PATH"
    return
  fi

  echo
  echo "📂 Projects in $PROJ_PATH  (sorted by last modification)"
  echo

  local entry full mod_epoch dir epoch_now AGE
  epoch_now=$(date +%s)
  while IFS= read -r entry; do
    [[ -z "$entry" ]] && continue
    mod_epoch="${entry%% *}"
    full="${entry#* }"
    dir="${full#"$PROJ_PATH/"}"
    epoch_to_age "$mod_epoch" "$epoch_now"
    printf "  %-35s  %s\n" "$dir" "$AGE"
  done <<<"$entries"
}

# Absolute path of this script (realpath is missing on older macOS).
script_abspath() {
  local src="${BASH_SOURCE[0]}"
  if command -v realpath >/dev/null 2>&1; then
    realpath "$src"
  else
    printf '%s/%s\n' "$(cd "$(dirname "$src")" && pwd -P)" "$(basename "$src")"
  fi
}

# === Init (for zshrc/bashrc) ===
cmd_init() {
  local script_q proj_path_q
  printf -v script_q '%q' "$(script_abspath)"
  printf -v proj_path_q '%q' "$PROJ_PATH"

  cat <<EOF
# >>> proj initialization >>>
export PROJ_PATH=$proj_path_q
proj() {
  if ! command -v fzf >/dev/null 2>&1; then
    echo "proj requires fzf. Please install fzf." >&2
    return 1
  fi
  if ! command -v gum >/dev/null 2>&1; then
    echo "proj requires gum. Please install gum." >&2
    return 1
  fi
  local proj_cd_file proj_rc proj_target
  proj_cd_file=\$(mktemp "\${TMPDIR:-/tmp}/proj.XXXXXX") || return 1
  PROJ_CD_FILE="\$proj_cd_file" bash $script_q "\$@"
  proj_rc=\$?
  proj_target=\$(cat "\$proj_cd_file" 2>/dev/null)
  rm -f "\$proj_cd_file"
  if [[ \$proj_rc -eq 0 && -n "\$proj_target" && -d "\$proj_target" ]]; then
    cd -- "\$proj_target" || return
  fi
  return \$proj_rc
}
# <<< proj initialization <<<
EOF
}

# === Help ===
cmd_help() {
  cat <<'EOF'
  proj - fzf-powered project launcher

  USAGE:
    proj                        # Open project selector
    proj <query>                # Jump to first matching project (autojump-style)
    proj <git-url> [name]       # Clone a git repo directly
    proj new [name]             # Create a new project folder
    proj clone <uri> [name]     # Clone a git repo (explicit)
    proj list|ls                # List all projects
    proj init                   # Print shell init code (use with eval)
    proj -h|--help|help         # Show this help

  ACTIONS (keyboard shortcuts in the selector):
    Enter      → cd into the project directory
    Ctrl-O     → open directory (Finder / file manager)
    Ctrl-E     → open with opencode
    Ctrl-A     → open with claude
    Ctrl-N     → create a new project

  SETUP:
    Add to your .zshrc / .bashrc:
      eval "$(~/.local/bin/proj init)"

  TIPS:
    • PROJ_PATH env var overrides the default ~/projets directory
    • Folders with only subfolders (no files) are expanded, up to 2 levels deep
    • Clones mirror the remote namespace: git@github.com:acme/api.git
      lands in $PROJ_PATH/acme/api. Pass an explicit [name] to override.
    • Cloning a repo that is already there opens the existing checkout
EOF
}

# === Main entry point ===
_proj_main() {
  local cmd="${1:-}"
  shift 2>/dev/null || true

  case "$cmd" in
  "") selector ;;
  new) cmd_new "$@" ;;
  clone) cmd_clone "$@" ;;
  list | ls) cmd_list ;;
  init) cmd_init ;;
  -h | --help | help) cmd_help ;;
  *) selector "$cmd" "$@" ;;
  esac
}

_proj_main "$@"
