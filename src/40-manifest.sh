# ---- manifest (workspace.conf) ---------------------------------------------
# Same shape as virtual-workspace: a bash REPOS=( ... ) array of quoted entries
#   "name|git-url"            clone
#   "name|git-url|branch"     clone of a branch
#   "name|worktree:src|branch" worktree of project src
# ws parses it line by line and never sources it.

conf_init() {
  local f="$1/workspace.conf"
  [[ -f "$f" ]] && return 0
  cat > "$f" <<'EOF'
# Clones, links and worktrees for this workspace. Managed by ws; safe to edit.
#   "name|git-url"
#   "name|link:<git-url>|<branch>"
#   "name|git-url|branch"
#   "name|worktree:<project>|<branch>"   (list the project before its worktrees)
# Rebuild on another machine with: ws --bootstrap <workspace>
REPOS=(
)
EOF
}

conf_list() {
  local f="$1/workspace.conf" line
  [[ -f "$f" ]] || return 0
  while IFS= read -r line; do
    [[ "$line" =~ ^[[:space:]]*\"([^\"]*)\" ]] && printf '%s\n' "${BASH_REMATCH[1]}"
  done < "$f"
  return 0
}

conf_get() { # dir name -> full entry
  local e
  while IFS= read -r e; do
    [[ "${e%%|*}" == "$2" ]] && { printf '%s\n' "$e"; return 0; }
  done < <(conf_list "$1")
  return 1
}

conf_add() { # dir entry
  local dir=$1 entry=$2 f="$1/workspace.conf" tmp line done_=0
  conf_init "$dir"
  conf_get "$dir" "${entry%%|*}" >/dev/null && return 0
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$done_" -eq 0 && "$line" == ")" ]]; then
      if [[ "${3:-}" == comment ]]; then
        printf '  # local-only: %s\n' "${entry%%|*}"
      else
        printf '  "%s"\n' "$entry"
      fi
      done_=1
    fi
    printf '%s\n' "$line"
  done < "$f" > "$tmp"
  [[ "$done_" -eq 1 ]] || { rm -f "$tmp"; die "$f has no closing ')' line"; }
  mv "$tmp" "$f"
}

conf_del() { # dir name
  local f="$1/workspace.conf" tmp line
  [[ -f "$f" ]] || return 0
  tmp=$(mktemp)
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" != "  # local-only: $2" ]] || continue
    if [[ "$line" =~ ^[[:space:]]*\"([^\"|]*)[\"|] && "${BASH_REMATCH[1]}" == "$2" ]]; then
      continue
    fi
    printf '%s\n' "$line"
  done < "$f" > "$tmp"
  mv "$tmp" "$f"
}

# Directory name for a git url: last path segment without .git, query, or fragment.
repo_name_from_url() {
  local u=${1%%[?#]*}
  u=${u%/}
  u=${u%.git}
  u=${u##*/}
  u=${u##*:}
  printf '%s' "$u"
}

safe_branch() { printf '%s' "${1//[^A-Za-z0-9._-]/-}"; }

is_git() { [[ -d "$1/.git" || -f "$1/.git" ]]; }


# Reject local paths, transport helpers, embedded HTTPS credentials and delimiters.
portable_origin() {
  [[ "$1" != *['"|?#']* && "$1" != *[[:space:]]* ]] || return 1
  [[ "$1" =~ ^(https?|git)://[^/@]+/[^@]+$ ||
     "$1" =~ ^ssh://([a-zA-Z0-9._-]+@)?[^/@]+/[^@]+$ ||
     "$1" =~ ^([a-zA-Z0-9._-]+@)?[a-zA-Z0-9._-]+:[^:/].*$ ]]
}

record_link() {
  local url branch
  is_git "$3" || return 0
  url=$(git -C "$3" config --local --get remote.origin.url || true)
  branch=$(git -C "$3" symbolic-ref -q --short HEAD || true)
  if portable_origin "$url" && [[ "$branch" != *['"|']* ]]; then
    conf_add "$1" "$2|link:$url|$branch"
  else
    echo "ws: $2 has no portable origin or branch, recording as local-only" >&2
    conf_add "$1" "$2|local-only" comment
  fi
}

bootstrap_link() {
  local dir=$1 name=$2 url=$3 branch=$4 root candidate target=""
  valid_name "$name"
  [[ "$name" != .* && "$name" != *.code-workspace ]] || die "reserved project name"
  portable_origin "$url" || die "invalid link origin for $name"
  [[ -z "$branch" ]] || git check-ref-format --branch "$branch" >/dev/null || die "invalid branch"
  if [[ -L "$dir/$name" && -d "$dir/$name" ]]; then
    [[ $(git -C "$dir/$name" config --local --get remote.origin.url) == "$url" ]] || die "origin mismatch for $name"
    echo "ws: $name present"
    return
  fi
  [[ ! -e "$dir/$name" && ! -L "$dir/$name" ]] || die "$name already exists"
  root=$(abs_path "${WS_REPOS_ROOT:-$HOME/repos}")
  mkdir -p "$root"
  root=$(realpath "$root")
  while IFS= read -r -d '' candidate; do
    candidate=${candidate%/.git}
    if [[ $(git -C "$candidate" config --local --get remote.origin.url) == "$url" ]]; then
      target=$candidate
      break
    fi
  done < <(find "$root" -name .git -prune -print0)
  if [[ -z "$target" ]]; then
    target="$root/$name"
    [[ ! -e "$target" && ! -L "$target" ]] || die "$target already exists"
    git clone ${branch:+-b "$branch"} -- "$url" "$target" || die "clone failed for $name"
  fi
  ln -s "$target" "$dir/$name"
}
