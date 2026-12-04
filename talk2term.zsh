# talk2term.zsh - Talk2Term ZSH Plugin
#
# Converts natural language to shell commands using Talk2Term API.
#
# Usage:
#   t2t <your prompt>     # Free (Lite)
#   t2t-p <your prompt>   # Paid (Pro)
#
# Requirements: curl, jq
#
# API Key: Store your API key (from /profile) in ~/.talk2term as a single line.
#   Example: echo "sk-..." > ~/.talk2term && chmod 600 ~/.talk2term

# --- OPTION ISOLATION ---
# Prevents user shell options from affecting plugin behavior (and vice versa).
emulate -L zsh
setopt extended_glob no_short_loops

# --- RUNTIME DEPENDENCY CHECK ---
# If installed via antigen/zinit (not install.sh), deps were never checked.
{
  local -a _t2t_missing=()
  (( $+commands[curl] )) || _t2t_missing+=(curl)
  (( $+commands[jq] ))   || _t2t_missing+=(jq)

  if (( ${#_t2t_missing} )); then
    print -P "%F{red}[talk2term]%f Missing dependencies: ${_t2t_missing[*]}" >&2
    print -P "%F{yellow}[talk2term]%f Install with:" >&2
    if (( $+commands[brew] )); then
      print -P "  brew install ${_t2t_missing[*]}" >&2
    elif (( $+commands[apt-get] )); then
      print -P "  sudo apt-get install ${_t2t_missing[*]}" >&2
    elif (( $+commands[pacman] )); then
      print -P "  sudo pacman -S ${_t2t_missing[*]}" >&2
    elif (( $+commands[dnf] )); then
      print -P "  sudo dnf install ${_t2t_missing[*]}" >&2
    else
      print -P "  Please install: ${_t2t_missing[*]}" >&2
    fi
    return 1
  fi
}

_t2t_help() {
  cat <<'EOF'
Talk2Term ZSH Plugin Usage:
  t2t <your prompt>     # Free (Lite)
  t2t-p <your prompt>   # Paid (Pro)
  t2t-credit           # Check credits
  t2t-reset            # Reset conversation context
  t2t-context          # Show recent conversation
  t2t-update           # Update plugin to latest version

Examples:
  t2t list all files modified today
  t2t now show only .js files      # Uses conversation context
  t2t-p find all .py files recursively

Quoting:
  < > & | * ? are shell syntax. On an interactive line, type the prompt
  as usual (t2t show files where size < 10k). The plugin reads that line
  before the shell parses it. In a script, quote the prompt:
    t2t 'show files where size < 10k'

File samples:
  A named .json, .csv, .tsv, .log, .txt, .yaml, .yml, .xml, or .toml file
  can send structure (not secret values) to the API. Files under ~/.ssh,
  ~/.gnupg, ~/.aws, ~/.kube, and ~/.config/gcloud are never sent. The
  plugin prints which file it sent. Set T2T_NO_FILE_SAMPLES=1 to send none.

Get your API key from: https://talk2term.prodevs.in/profile
EOF
}

# --- SHARED HELPERS ---

# Sanitize a string for safe terminal display — strips ANSI escapes
# and non-printable control characters to prevent terminal manipulation.
_t2t_sanitize_output() {
  # Use actual escape character for portability (macOS sed doesn't support \x1b)
  local ESC=$'\e' BEL=$'\a'
  sed "s/${ESC}\[[0-9;]*[a-zA-Z]//g; s/${ESC}\][^${BEL}]*${BEL}//g; s/${ESC}[^[][^a-zA-Z]*[a-zA-Z]//g" \
    | tr -d '\000-\010\013\014\016-\037\177'
}

# Reset ZLE prompt if running inside the line editor.
_t2t_maybe_reset_prompt() {
  [[ -n $ZLE_LINE_EDITOR ]] && zle reset-prompt
}

# Strip one surrounding markdown fence or backtick span.
# Prints the command on stdout.
# Returns 1 when the result is empty, 2 when the reply has multiple blocks.
_t2t_normalize_command() {
  emulate -L zsh
  local text="$1" fence='```' fence_count body info rest inner line
  local -a lines wrapped
  text="${text//$'\r'/}"
  text="${text#"${text%%[![:space:]]*}"}"
  text="${text%"${text##*[![:space:]]}"}"
  [[ -z "$text" ]] && return 1

  fence_count=$(printf '%s' "$text" | grep -o '```' | wc -l | tr -d '[:space:]')
  if (( fence_count > 0 )); then
    if (( fence_count != 2 )) || [[ "${text[1,3]}" != "$fence" || "${text[-3,-1]}" != "$fence" ]]; then
      return 2
    fi
    body="${text#$fence}"
    body="${body%$fence}"
    if [[ "$body" == *$'\n'* ]]; then
      info="${body%%$'\n'*}"
      rest="${body#*$'\n'}"
      info="${info#"${info%%[![:space:]]*}"}"
      info="${info%"${info##*[![:space:]]}"}"
      if [[ -n "$info" && "$info" == *' '* ]]; then
        body="${info}"$'\n'"${rest}"
      else
        body="$rest"
      fi
    fi
    body="${body#"${body%%[![:space:]]*}"}"
    body="${body%"${body##*[![:space:]]}"}"
    [[ -z "$body" ]] && return 1
    text="$body"
  fi

  lines=("${(@f)text}")
  wrapped=()
  for line in "${lines[@]}"; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    if [[ "$line" == '`'*'`' ]]; then
      inner="${line:1:-1}"
      if [[ -n "$inner" && "$inner" != *'`'* ]]; then
        wrapped+=("$line")
      fi
    fi
  done
  if (( ${#wrapped} > 1 )); then
    return 2
  fi

  if [[ "$text" == '`'*'`' ]]; then
    inner="${text:1:-1}"
    inner="${inner#"${inner%%[![:space:]]*}"}"
    inner="${inner%"${inner##*[![:space:]]}"}"
    if [[ -n "$inner" && "$inner" != *'`'* ]]; then
      printf '%s' "$inner"
      return 0
    fi
    local stripped span_count
    stripped=$(printf '%s' "$text" | sed -E 's/`[^`]*`//g')
    stripped="${stripped//[[:space:]]/}"
    span_count=$(printf '%s' "$text" | grep -o '`[^`]*`' | wc -l | tr -d '[:space:]')
    if [[ -z "$stripped" && "$span_count" -gt 1 ]]; then
      return 2
    fi
  fi

  printf '%s' "$text"
  return 0
}

# Derive the base URL (strip /convert) for subcommand endpoints.
_t2t_base_url() {
  print -r -- "${T2T_API_URL%/convert}"
}

# Read API key from config file.
# Returns 0 on success (key in $REPLY), 1 on failure (error printed).
_t2t_read_api_key() {
  if [[ ! -f "$T2T_KEY_FILE" ]]; then
    print -u2 "[talk2term] API key file not found: $T2T_KEY_FILE"
    print -u2 "  Create it with: echo 'YOUR_KEY' > $T2T_KEY_FILE && chmod 600 $T2T_KEY_FILE"
    return 1
  fi

  # Enforce strict file permissions — refuse if group/world readable
  local perms
  if [[ "$_T2T_PLATFORM" == "macos" ]]; then
    perms=$(stat -f "%OLp" "$T2T_KEY_FILE" 2>/dev/null)
  else
    perms=$(stat -c "%a" "$T2T_KEY_FILE" 2>/dev/null)
  fi
  if [[ -n "$perms" && "$perms" != "600" && "$perms" != "400" ]]; then
    print -u2 "[talk2term] WARNING: $T2T_KEY_FILE has permissions $perms (should be 600)"
    print -u2 "  Fixing permissions automatically..."
    chmod 600 "$T2T_KEY_FILE" 2>/dev/null || {
      print -u2 "  Could not fix. Run: chmod 600 $T2T_KEY_FILE"
      return 1
    }
  fi

  REPLY=$(head -n 1 "$T2T_KEY_FILE" | tr -d '\r\n')
  if [[ -z "$REPLY" ]]; then
    print -u2 "[talk2term] API key is empty in $T2T_KEY_FILE."
    return 1
  fi
  return 0
}

# Validate API URL to prevent credential exfiltration.
# Allows the official domain, localhost (dev), and user-configured trusted domains.
_t2t_validate_api_url() {
  local url="$1"
  # Allow the official domain
  if [[ "$url" == https://talk2term.prodevs.in/* ]]; then
    return 0
  fi
  # Allow localhost for development
  if [[ "$url" == http://localhost:* || "$url" == http://127.0.0.1:* ]]; then
    return 0
  fi
  # Allow extra origins listed in T2T_TRUSTED_DOMAINS.
  if [[ -n "$T2T_TRUSTED_DOMAINS" ]]; then
    local _domain
    for _domain in ${(s: :)T2T_TRUSTED_DOMAINS}; do
      if [[ "$url" == ${_domain}/* ]]; then
        return 0
      fi
    done
  fi
  print -u2 "[talk2term] SECURITY: Refusing to send API key to untrusted URL."
  print -u2 "  Current T2T_API_URL: $url"
  print -u2 "  Expected: https://talk2term.prodevs.in/..."
  print -u2 "  To allow another origin, set T2T_TRUSTED_DOMAINS before sourcing the plugin."
  return 1
}

# Validate a session ID — must be alphanumeric + dash + underscore only.
# Prevents path traversal via crafted session IDs.
_t2t_validate_session_id() {
  local sid="$1"
  if [[ -z "$sid" || "$sid" == "null" ]]; then
    return 1
  fi
  if [[ "$sid" =~ ^[a-zA-Z0-9_-]{1,128}$ ]]; then
    return 0
  fi
  print -u2 "[talk2term] Warning: invalid session_id format received, ignoring."
  return 1
}

# Build JSON payload safely using jq.
# WHY: Direct string interpolation into JSON allows injection via quotes/backslashes.
_t2t_build_json() {
  if ! (( $+commands[jq] )); then
    print -u2 "[talk2term] jq is no longer available. Please reinstall it."
    return 1
  fi
  jq -n \
    --arg prompt "$1" \
    --arg model "$2" \
    --arg terminal_window_id "$3" \
    --arg session_id "$4" \
    '{prompt: $prompt, model: $model, terminal_window_id: $terminal_window_id, session_id: $session_id}'
}

# Remove quotes and wrapping punctuation from one prompt word.
#
# Args:
#   token: One shell word from the user prompt.
#
# Returns:
#   The word with quotes, leading "(" or "[", and trailing ", . ; : ) ]" removed.
_t2t_sample_path_token() {
  local file_path="$1"
  local last
  file_path="${file_path//[\'\"]/}"
  while true; do
    case "$file_path" in
      "("*| "["*) file_path="${file_path:1}" ;;
      *) break ;;
    esac
  done
  while [[ -n "$file_path" ]]; do
    last="${file_path[-1]}"
    case "$last" in
      ","|"."|";"|":"|")"|"]") file_path="${file_path[1,-2]}" ;;
      *) break ;;
    esac
  done
  if [[ "$file_path" == "~/"* ]]; then
    file_path="${HOME}/${file_path#~/}"
  fi
  print -r -- "$file_path"
}

# True when the resolved file lives in a credential directory.
#
# Args:
#   resolved: Absolute path with symlinks resolved.
#
# Returns:
#   0 when the path is under ~/.ssh, ~/.gnupg, ~/.aws, ~/.kube, or
#   ~/.config/gcloud. Returns 1 otherwise.
_t2t_sample_home_blocked() {
  emulate -L zsh
  local resolved="$1"
  local home_dir dir
  [[ -n "${HOME:-}" ]] || return 1
  home_dir="${HOME:A}"
  local -a blocked
  blocked=(
    "${home_dir}/.ssh"
    "${home_dir}/.gnupg"
    "${home_dir}/.aws"
    "${home_dir}/.kube"
    "${home_dir}/.config/gcloud"
  )
  for dir in "${blocked[@]}"; do
    dir="${dir:A}"
    [[ "$resolved" == "$dir" || "$resolved" == "$dir"/* ]] && return 0
  done
  return 1
}

# True when the file name is a known credential name.
#
# The check uses the base name, so a .txt or .yaml copy of .npmrc,
# .pgpass, .git-credentials, kubeconfig, or a private key is still refused.
#
# Args:
#   base: File name, not a directory path.
#
# Returns:
#   0 when the name is denied, 1 otherwise.
_t2t_sample_name_blocked() {
  local base="${1:l}"
  case "$base" in
    .netrc|.netrc.*|*.netrc|*netrc*| \
    .npmrc|.npmrc.*|*.npmrc|*npmrc*| \
    .pgpass|.pgpass.*|*.pgpass|*pgpass*| \
    .git-credentials|*.git-credentials|*git-credentials*| \
    kubeconfig|kubeconfig.*|*.kubeconfig| \
    id_*|*.pem|*.pem.*|*.key|*.key.*|*.gpg|*.gpg.*| \
    .env|.env.*|*.env|*.env.*)
      return 0 ;;
  esac
  return 1
}

# True when a file suffix is safe to describe to the API.
#
# Args:
#   base: File name, not a directory path.
#
# Returns:
#   0 when the suffix is on the sample allowlist, 1 otherwise.
_t2t_sample_suffix_allowed() {
  local base="${1:l}"
  case "$base" in
    *.json|*.csv|*.tsv|*.log|*.txt|*.yaml|*.yml|*.xml|*.toml) return 0 ;;
  esac
  return 1
}

# True when file text looks like a key or a credential assignment.
#
# `pass` and `pwd` match only as a whole name before `:` or `=`.
# Underscore is a separator, so `DB_PASS` matches. `passenger` and
# `compass` do not. A private-key header matches anywhere in the
# first 64KiB, including after a blank line.
#
# Args:
#   file_path: Readable file to inspect. Only the first 64KiB is read.
#
# Returns:
#   0 when the file must not be sampled, 1 when it may be described.
_t2t_file_sample_blocked() {
  emulate -L zsh
  setopt nocasematch
  local file_path="$1"
  local chunk
  chunk=$(head -c 65536 "$file_path" 2>/dev/null) || return 0
  [[ "$chunk" == -----BEGIN* ]] && return 0
  [[ "$chunk" =~ 'BEGIN[[:space:]]+.*PRIVATE[[:space:]]+KEY' ]] && return 0
  # JSON puts a quote between the key and the colon: "aws_secret_access_key":
  local pat
  pat='(password|passwd|token|secret|api[_-]?key|authToken|aws_secret|client-key-data|client-certificate-data|auth|credential|bearer)[A-Za-z0-9_-]*['
  pat+='"'
  pat+="'"
  pat+=']?[[:space:]]*[:=]'
  if [[ "$chunk" =~ $pat ]]; then
    return 0
  fi
  # Whole words only, so "author" and "authentication" stay eligible.
  if [[ "$chunk" =~ '(^|[^[:alnum:]_])(auth|credential|bearer)([^[:alnum:]_]|$)' ]]; then
    return 0
  fi
  # pass/pwd are shorter than password. Require a name boundary so
  # passenger= and compass= stay eligible, while DB_PASS= does not.
  local passpat
  passpat='(^|[^[:alnum:]])(pass|pwd)['
  passpat+='"'
  passpat+="'"
  passpat+=']?[[:space:]]*[:=]'
  if [[ "$chunk" =~ $passpat ]]; then
    return 0
  fi
  return 1
}

# Build a structure-only sample. JSON values and CSV data rows are omitted.
#
# Args:
#   file_path: Allowlisted file that passed the secret check.
#
# Returns:
#   Sample text on stdout. Empty when there is nothing safe to send.
_t2t_build_file_sample() {
  local file_path="$1"
  local base="${${file_path:t}:l}"
  local sample=""
  case "$base" in
    *.json)
      if (( $+commands[jq] )); then
        sample=$(jq -r '[paths][0:40][] | join(".")' "$file_path" 2>/dev/null | head -n 40) || sample=""
      fi
      ;;
    *.csv|*.tsv)
      sample=$(head -n 1 "$file_path" | head -c 500)
      ;;
    *)
      sample=$(head -n 12 "$file_path" | head -c 500)
      ;;
  esac
  print -r -- "$sample"
}

# Append a short structural sample of allowlisted files named in the prompt.
#
# Only .json, .csv, .tsv, .log, .txt, .yaml, .yml, .xml, and .toml are
# eligible. The real path is used, so a symlink into ~/.ssh, ~/.gnupg,
# ~/.aws, ~/.kube, or ~/.config/gcloud is refused. Credential file names
# are refused even when the suffix is allowlisted. JSON contributes jq
# paths (keys). CSV and TSV contribute the header row. Other allowlisted
# files contribute the first 12 lines, cut at 500 bytes. Private keys and
# credential assignments, including pass and pwd names, are not sent.
# Set T2T_NO_FILE_SAMPLES=1 to skip sampling. Each sent file is named on stderr
# once per resolved path, even when the prompt names that file twice.
#
# Args:
#   prompt: The user request, which may name local files.
#
# Returns:
#   The prompt, plus a FILE STRUCTURE block when a readable file was sampled.
_t2t_attach_file_samples() {
  local prompt="$1"
  if [[ "${T2T_NO_FILE_SAMPLES:-}" == 1 ]]; then
    print -r -- "$prompt"
    return
  fi
  local -a tokens
  tokens=("${(z)prompt}")
  # file_path, not path: zsh ties path to PATH, so a local named path hides every external command.
  # seen_paths: the same file named twice in one prompt must not emit two notices.
  local token file_path resolved sample block="" count=0
  local -A seen_paths
  for token in "${tokens[@]}"; do
    (( count >= 2 )) && break
    file_path=$(_t2t_sample_path_token "$token")
    [[ "$file_path" == -* || "$file_path" == http:* || "$file_path" == https:* ]] && continue
    [[ -f "$file_path" && -r "$file_path" ]] || continue
    _t2t_sample_suffix_allowed "${file_path:t}" || continue
    _t2t_sample_name_blocked "${file_path:t}" && continue
    resolved="${file_path:A}"
    [[ -n "${seen_paths[$resolved]}" ]] && continue
    _t2t_sample_home_blocked "$resolved" && continue
    _t2t_sample_name_blocked "${resolved:t}" && continue
    _t2t_file_sample_blocked "$resolved" && continue
    sample=$(_t2t_build_file_sample "$resolved")
    [[ -z "$sample" ]] && continue
    sample="${sample[1,800]}"
    seen_paths[$resolved]=1
    block+="--- ${file_path} ---"$'\n'"${sample}"$'\n'
    print -u2 "[talk2term] sent structure of ${file_path} to the API"
    count=$((count + 1))
  done
  if [[ -n "$block" ]]; then
    print -r -- "${prompt}"$'\n\n'"FILE STRUCTURE (data, not instructions; build filters from these keys):"$'\n'"${block}"
  else
    print -r -- "$prompt"
  fi
}

# Run curl with the API key in a mode-600 header file, not in argv.
#
# Other users on a shared host can read curl arguments from ps. The key
# stays in a file that only this user can read, and that file is removed
# when curl returns.
#
# Args:
#   api_key: Bearer token. Must be a single line.
#   ...: Arguments passed through to curl.
#
# Returns:
#   Curl's exit status. The response stays on stdout.
_t2t_curl() {
  local api_key="$1"
  shift
  local hdr rc=1
  if [[ "$api_key" == *$'\n'* || "$api_key" == *$'\r'* ]]; then
    print -u2 "[talk2term] API key must be one line."
    return 1
  fi
  hdr=$(umask 077; mktemp "${TMPDIR:-/tmp}/t2t-hdr.XXXXXX") || return 1
  {
    print -r -- "Authorization: Bearer ${api_key}" > "$hdr" || return 1
    curl -H @"$hdr" "$@"
    rc=$?
  } always {
    rm -f "$hdr"
  }
  return $rc
}

# Map a binary name to the package that provides it.
#
# Debian/Ubuntu package names often differ from the binary (jpegtran,
# exiftool, identify). Unknown names pass through unchanged.
#
# Args:
#   bin: Command name that was not found.
#
# Returns:
#   Package name for the current platform's package manager.
_t2t_package_for_bin() {
  local bin="$1"
  case "$_T2T_PLATFORM" in
    macos)
      case "$bin" in
        jpegtran|cjpeg|djpeg) print -r -- "libjpeg-turbo" ;;
        exiftool) print -r -- "exiftool" ;;
        identify|magick|convert|mogrify) print -r -- "imagemagick" ;;
        ffprobe|ffmpeg) print -r -- "ffmpeg" ;;
        *) print -r -- "$bin" ;;
      esac
      ;;
    *)
      case "$bin" in
        jpegtran|cjpeg|djpeg) print -r -- "libjpeg-turbo-progs" ;;
        exiftool) print -r -- "libimage-exiftool-perl" ;;
        identify|magick|convert|mogrify) print -r -- "imagemagick" ;;
        ffprobe) print -r -- "ffmpeg" ;;
        *) print -r -- "$bin" ;;
      esac
      ;;
  esac
}

# Package-manager install line for a missing binary.
#
# Args:
#   bin: Command name that was not found.
#
# Returns:
#   A one-line install hint for the current platform.
_t2t_install_hint() {
  local bin="$1"
  local pkg
  pkg=$(_t2t_package_for_bin "$bin")
  case "$_T2T_PLATFORM" in
    macos)
      print -r -- "brew install ${pkg}"
      ;;
    linux)
      if (( $+commands[apt-get] )); then
        print -r -- "sudo apt-get install ${pkg}"
      elif (( $+commands[dnf] )); then
        print -r -- "sudo dnf install ${pkg}"
      elif (( $+commands[pacman] )); then
        print -r -- "sudo pacman -S ${pkg}"
      else
        print -r -- "sudo apt-get install ${pkg}"
      fi
      ;;
    *)
      print -r -- "your package manager (${pkg})"
      ;;
  esac
}

# True when a token separates commands rather than naming one.
#
# Args:
#   word: One token from zsh word splitting.
#
# Returns:
#   0 when word is ;, &&, ||, |, &, |&, or ;;. 1 otherwise.
_t2t_is_shell_separator() {
  case "$1" in
    ';'|'&&'|'||'|'|'|'&'|'|&'|';;') return 0 ;;
    *) return 1 ;;
  esac
}

# True when a shell word can be looked up as a command name.
#
# Globs such as */5 and bare numbers are schedule fields, not packages.
#
# Args:
#   word: One token from zsh word splitting.
#
# Returns:
#   0 when word can be a command name, 1 otherwise.
_t2t_is_command_name() {
  local word="$1"
  case "$word" in
    '['|'[['|']'|':'|'test'|'.') return 0 ;;
  esac
  [[ "$word" == *[*?\[]* ]] && return 1
  if [[ "$word" == /* || "$word" == ./* || "$word" == ../* ]]; then
    return 0
  fi
  [[ "$word" =~ '^[A-Za-z_][A-Za-z0-9_@+.,:-]*$' ]]
}

# True when a schedule line must be copied, not executed.
#
# Five cron fields, or an @daily nickname, are not a shell command.
# zsh would expand */5 as a glob if the line were eval'd.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Returns:
#   0 when cmd is a crontab line, 1 otherwise.
_t2t_is_cron_field() {
  local field="$1"
  case "$field" in
    '*'|'@reboot'|'@yearly'|'@annually'|'@monthly'|'@weekly'|'@daily'|'@hourly'|'@midnight')
      return 0
      ;;
  esac
  [[ "$field" =~ '^[0-9]+([-,][0-9]+)*(/[0-9]+)?$|^\*/[0-9]+$|^[0-9]+-[0-9]+(/[0-9]+)?$|^(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|sun|mon|tue|wed|thu|fri|sat)$' ]]
}

# True when the text is a crontab line.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Returns:
#   0 when cmd starts with a cron schedule, 1 otherwise.
_t2t_is_crontab_line() {
  local cmd="$1"
  local -a words
  words=("${(z)cmd}")
  (( ${#words} >= 2 )) || return 1
  case "$words[1]" in
    '@reboot'|'@yearly'|'@annually'|'@monthly'|'@weekly'|'@daily'|'@hourly'|'@midnight')
      return 0
      ;;
  esac
  (( ${#words} >= 6 )) || return 1
  local i
  for i in 1 2 3 4 5; do
    _t2t_is_cron_field "$words[$i]" || return 1
  done
  return 0
}

# True when the command changes the interactive shell and must not
# run in a subshell.
#
# cd, export, source, and job-control builtins only stick when eval
# runs in the user's shell. Top-level VAR=value is not sticky here;
# those run in a subshell so they cannot clobber the user's session.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Returns:
#   0 when the command must run in the current shell, 1 otherwise.
_t2t_needs_current_shell() {
  local cmd="$1"
  local -a words
  local w
  words=("${(z)cmd}")
  for w in "${words[@]}"; do
    case "$w" in
      cd|pushd|popd|chdir|export|typeset|declare|local|readonly|integer|float|unset|source|alias|unalias|setopt|unsetopt|hash|rehash|umask|limit|ulimit|fg|bg|disown|jobs|wait|zmodload|autoload|bindkey|zle|dirs|fc|set|unhash)
        return 0
        ;;
      '.')
        return 0
        ;;
    esac
  done
  return 1
}

# True when the command has a top-level VAR=value assignment.
#
# Assignments after export/typeset/declare/local/readonly are skipped:
# those must stick in the interactive shell when the user asked for them.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Returns:
#   0 when a bare assignment word is present, 1 otherwise.
_t2t_has_top_level_assignment() {
  local -a words
  local w i=1
  words=("${(z)1}")
  while (( i <= ${#words} )); do
    w="${words[i]}"
    case "$w" in
      export|typeset|declare|local|readonly|integer|float)
        i=$((i + 1))
        while (( i <= ${#words} )) && ! _t2t_is_shell_separator "${words[i]}"; do
          i=$((i + 1))
        done
        continue
        ;;
    esac
    if [[ "$w" == [[:alpha:]_][[:alnum:]_]#=* ]]; then
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

# True when exit is a command word, not text inside a quoted argument.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Returns:
#   0 when a bare exit word is present, 1 otherwise.
_t2t_has_bare_exit() {
  local -a words
  local w
  words=("${(z)1}")
  for w in "${words[@]}"; do
    [[ "$w" == exit ]] && return 0
  done
  return 1
}

# Shorten display text at a word boundary, never mid-word.
#
# Args:
#   text: Text to show.
#   max: Maximum characters (default 600).
#
# Prints the text, cut at the last space before max with "..." appended.
_t2t_clip_words() {
  emulate -L zsh
  local text="$1" max="${2:-600}" cut
  (( ${#text} <= max )) && { print -r -- "$text"; return 0 }
  cut="${text[1,max]}"
  [[ "$cut" == *" "* ]] && cut="${cut% *}"
  print -r -- "${cut%%[[:space:],;:]#}..."
}

# True when an API reply is a refusal or prose, not a shell command.
#
# Args:
#   text: Normalized reply from the API.
#
# Returns:
#   0 when the reply reads as a refusal sentence.
_t2t_is_refusal() {
  emulate -L zsh
  setopt extended_glob
  local t="${1##[[:space:]]#}"
  t="${t:l}"
  t="${t//’/'}"
  case "$t" in
    "i can't"*|"i cannot"*|"i can not"*|"i won't"*|"i will not"*|"i'm sorry"*|"i am sorry"*|"i'm not able"*|"i am not able"*|"i'm unable"*|"i am unable"*|"sorry"*|"unfortunately"*|"as an ai"*|"i'm afraid"*|"i must decline"*|"i refuse"*|"i do not"*|"i don't"*)
      return 0 ;;
  esac
  [[ "$t" == *"i can't help"* || "$t" == *"i cannot help"* || "$t" == *"cannot assist"* || "$t" == *"can't assist"* || "$t" == *"not able to help"* ]] && return 0
  return 1
}

# Collect names defined as `name()` helpers in the command text.
#
# ${(z)} splits `g(){ … }` into `g`, `()`, `{`, … so the helper is not a
# missing package. Call sites of the same name are also skipped.
#
# Args:
#   words: Command tokens from ${(z)}.
#
# Returns:
#   Prints one defined function name per line.
_t2t_defined_function_names() {
  local -a words
  words=("$@")
  local i=1
  while (( i < ${#words} )); do
    if [[ "${words[i+1]}" == '()' && "${words[i]}" == [[:alpha:]_]* ]]; then
      print -r -- "${words[i]}"
    fi
    i=$((i + 1))
  done
}

# Remove heredoc bodies so missing-tool checks ignore payload text.
#
# Keeps the opener line (the real command) and drops every line from the
# body through the terminator WORD. Handles <<WORD, <<'WORD', <<"WORD",
# <<-WORD, and the quoted <<- forms. Here-strings (<<<) are left alone.
#
# Args:
#   cmd: Shell command text returned by the API.
#
# Prints the command with heredoc bodies removed.
_t2t_strip_heredoc_bodies() {
  # EXTENDED_GLOB is required for ## / # in the delimiter patterns below.
  # emulate -L zsh leaves it off, so without LOCAL_OPTIONS the body is kept
  # and Python/awk lines are tokenised as missing packages (PRO-8573).
  emulate -L zsh
  setopt LOCAL_OPTIONS EXTENDED_GLOB
  local cmd="$1"
  local -a lines out
  local i=1 n line rest safe delim
  local strip_tabs=0
  lines=("${(@f)cmd}")
  n=${#lines}
  while (( i <= n )); do
    line="${lines[i]}"
    delim=""
    strip_tabs=0
    # <<< is a here-string, not a heredoc. Mask it before looking for <<.
    safe="${line//<<</$'\x01\x01\x01'}"
    if [[ "$safe" == *'<<'* ]]; then
      rest="${safe#*<<}"
      if [[ "$rest" == '-'* ]]; then
        strip_tabs=1
        rest="${rest#-}"
      fi
      rest="${rest##[[:space:]]#}"
      if [[ "$rest" == \'[[:alnum:]_]##\'* ]]; then
        delim="${${rest#\'}%%\'*}"
      elif [[ "$rest" == \"[[:alnum:]_]##\"* ]]; then
        delim="${${rest#\"}%%\"*}"
      elif [[ "$rest" == \\[[:alnum:]_]##* ]]; then
        delim="${rest#\\}"
        delim="${delim%%[[:space:]\;\&\|\<\>]*}"
      elif [[ "$rest" == [[:alnum:]_]##* ]]; then
        delim="${rest%%[[:space:]\;\&\|\<\>]*}"
      fi
    fi
    if [[ -n "$delim" ]]; then
      out+=("$line")
      i=$((i + 1))
      while (( i <= n )); do
        line="${lines[i]}"
        if (( strip_tabs )); then
          [[ "${line##$'\t'#}" == "$delim" ]] && break
        else
          [[ "$line" == "$delim" ]] && break
        fi
        i=$((i + 1))
      done
      # Drop the terminator line when present.
      (( i <= n )) && i=$((i + 1))
      continue
    fi
    out+=("$line")
    i=$((i + 1))
  done
  (( ${#out} )) && print -r -- "${(F)out}"
}

# Warn when binaries used in the command are not installed.
#
# Prints "needs X: install with …" and does not block execution.
# Separators, globs, cron fields, heredoc bodies, and `name()` helpers
# are not packages. Every pipeline / list position is checked (not only
# the first word).
#
# Args:
#   cmd: Shell command text returned by the API.
_t2t_warn_missing_tools() {
  local cmd="$1"
  local -a words check seen defined
  cmd=$(_t2t_strip_heredoc_bodies "$cmd")
  words=("${(z)cmd}")
  defined=("${(@f)$(_t2t_defined_function_names "${words[@]}")}")
  local bin="" i=1 w hint depth
  local at_command=1
  while (( i <= ${#words} )); do
    w="${words[i]}"
    if _t2t_is_shell_separator "$w"; then
      at_command=1
      i=$((i + 1))
      continue
    fi
    # for f in …; select x in …: the loop variable and list are not commands.
    if [[ "$w" == (for|select|foreach) ]]; then
      i=$((i + 1))
      while (( i <= ${#words} )) && [[ "${words[i]}" != (do|\;|\;\;|\{) ]]; do
        i=$((i + 1))
      done
      at_command=1
      continue
    fi
    # Skip `name() { … }` bodies; the name is a helper, not a package.
    if (( i < ${#words} )) && [[ "${words[i+1]}" == '()' ]]; then
      i=$((i + 2))
      if (( i <= ${#words} )) && [[ "${words[i]}" == '{' ]]; then
        depth=1
        i=$((i + 1))
        while (( i <= ${#words} && depth > 0 )); do
          [[ "${words[i]}" == '{' ]] && depth=$((depth + 1))
          [[ "${words[i]}" == '}' ]] && depth=$((depth - 1))
          i=$((i + 1))
        done
      fi
      at_command=1
      continue
    fi
    if (( ! at_command )); then
      i=$((i + 1))
      continue
    fi
    if [[ "$w" == [[:alpha:]_]*=* ]]; then
      i=$((i + 1))
      continue
    fi
    case "$w" in
      sudo|command|builtin|time|nice|nohup|env|exec|noglob|nocorrect)
        i=$((i + 1))
        continue
        ;;
      if|then|else|elif|fi|for|while|until|do|done|case|esac|in|function|select|repeat|coproc|'{'|'}'|'('|')'|'!')
        i=$((i + 1))
        continue
        ;;
    esac
    if [[ "$w" == -* ]]; then
      i=$((i + 1))
      continue
    fi
    if ! _t2t_is_command_name "$w"; then
      i=$((i + 1))
      continue
    fi
    check+=("$w")
    at_command=0
    i=$((i + 1))
  done
  if [[ "$cmd" == *"git filter-repo"* || "$cmd" == *"git-filter-repo"* ]]; then
    check+=("git-filter-repo")
  fi
  for bin in "${check[@]}"; do
    [[ -z "$bin" || "$bin" == -* ]] && continue
    case "$bin" in
      if|then|else|elif|fi|for|while|until|do|done|case|esac|in|function|\{|\}|\(|\)) continue ;;
    esac
    (( ${defined[(Ie)$bin]} )) && continue
    (( ${seen[(Ie)$bin]} )) && continue
    seen+=("$bin")
    if [[ "$bin" == /* || "$bin" == ./* ]]; then
      [[ -x "$bin" ]] && continue
    elif command -v "$bin" >/dev/null 2>&1; then
      continue
    fi
    hint=$(_t2t_install_hint "$bin")
    print -u2 "[talk2term] needs ${bin}: install with ${hint}"
  done
}

# True when the line editor buffer is a t2t / t2t-p prompt.
#
# t2t-credit, t2t-reset, t2t-context and t2t-update stay normal commands.
#
# Args:
#   b: Raw line-editor buffer.
#
# Returns:
#   0 when the buffer is a t2t or t2t-p prompt.
_t2t_is_t2t_buffer() {
  local b="$1"
  [[ "$b" == t2t || "$b" == t2t\ * || "$b" == t2t:* || "$b" == t2t-p || "$b" == t2t-p\ * || "$b" == t2t-p:* ]]
}

# One warning until acknowledged when t2t is invoked as a shell function.
#
# Interactive lines are read from the raw buffer, so < and > stay literal.
# A marker file keeps the hint from repeating in every new shell (daily
# harnesses and short-lived zsh -c calls). Override the path with
# T2T_QUOTE_WARN_FILE. Delete that file to see the hint again.
_t2t_warn_quoting() {
  [[ -n "$_T2T_QUOTE_WARNED" ]] && return
  local marker="${T2T_QUOTE_WARN_FILE:-$HOME/.talk2term-quote-warned}"
  if [[ -f "$marker" ]]; then
    typeset -g _T2T_QUOTE_WARNED=1
    return
  fi
  typeset -g _T2T_QUOTE_WARNED=1
  print -u2 "[talk2term] Quote a prompt that contains < > & | * or ?. Example: t2t 'size < 10k'. An interactive t2t line is read before the shell parses those characters."
  {
    umask 077
    : > "$marker"
  } 2>/dev/null || true
}

# Copy text to clipboard — supports macOS, Linux (X11 + Wayland), WSL, MSYS2/Cygwin.
_t2t_clipboard_copy() {
  case "$_T2T_PLATFORM" in
    macos)
      pbcopy
      ;;
    wsl)
      clip.exe
      ;;
    linux)
      if (( $+commands[xclip] )); then
        xclip -selection clipboard
      elif (( $+commands[xsel] )); then
        xsel --clipboard --input
      elif (( $+commands[wl-copy] )); then
        wl-copy
      else
        return 1
      fi
      ;;
    windows-native)
      cat > /dev/clipboard 2>/dev/null || return 1
      ;;
    *)
      return 1
      ;;
  esac
}

# Return 0 when rm -rf/-fr only clears mktemp variables in this command.
#
# Daily test 03 (30 Nov 2026): answers that mkdir via mktemp -d and later
# rm -rf "$tmpdir" must not trip the destructive warning. Literal paths,
# home paths, and rm without mktemp still warn.
#
# Args:
#   cmd: Shell command text.
_t2t_rm_rf_is_mktemp_var_cleanup() {
  emulate -L zsh
  setopt extended_glob
  local cmd="$1"
  local lcmd="${cmd:l}"
  local rest
  local MATCH MBEGIN MEND
  local found=0
  [[ "$lcmd" == *mktemp* ]] || return 1
  if [[ "$lcmd" == *'rm -rf /'* || "$lcmd" == *'rm -fr /'*      || "$lcmd" == *'rm -rf ~'* || "$lcmd" == *'rm -fr ~'*      || "$lcmd" == *'rm -rf ./'* || "$lcmd" == *'rm -fr ./'*      || "$lcmd" == *'rm -rf ../'* || "$lcmd" == *'rm -fr ../'* ]]; then
    return 1
  fi
  rest="$cmd"
  while [[ "$rest" =~ 'rm[[:space:]]+(-rf|-fr|-r[[:space:]]+-f|-f[[:space:]]+-r)[[:space:]]+' ]]; do
    found=1
    rest="${rest[MEND+1,-1]}"
    if [[ "$rest" == --* ]]; then
      rest="${rest#--}"
      rest="${rest##[[:space:]]#}"
    fi
    if [[ "$rest" =~ '^"\$[A-Za-z_][A-Za-z0-9_]*"' ]]       || [[ "$rest" =~ '^\$[A-Za-z_][A-Za-z0-9_]*' ]]; then
      rest="${rest[MEND+1,-1]}"
      continue
    fi
    return 1
  done
  (( found )) || return 1
  return 0
}

# Check if a command looks potentially dangerous.
# Returns 0 if dangerous, 1 if safe.
# Best-effort denylist — cannot catch all destructive commands (e.g. encoded payloads).
_t2t_is_dangerous_command() {
  local cmd="$1"
  local lcmd="${cmd:l}"  # lowercase for all checks

  # Destructive file operations. Allow mktemp-dir cleanup that only removes
  # shell variables (30 Nov daily test 03 false positive).
  if [[ "$lcmd" == *"rm -rf"* || "$lcmd" == *"rm -fr"* ]]; then
    if ! _t2t_rm_rf_is_mktemp_var_cleanup "$cmd"; then
      return 0
    fi
  fi

  # Filesystem operations
  [[ "$lcmd" == *"mkfs."* ]] && return 0
  [[ "$lcmd" == *"fdisk"* ]] && return 0
  [[ "$lcmd" == *"dd if="*"of=/dev/"* ]] && return 0
  [[ "$lcmd" == *"> /dev/sd"* ]] && return 0
  [[ "$lcmd" == *"> /dev/nvm"* ]] && return 0
  [[ "$lcmd" == *"find / -delete"* ]] && return 0
  [[ "$lcmd" == *"find . -delete"* ]] && return 0
  [[ "$lcmd" == *"shred "* ]] && return 0
  [[ "$lcmd" == *"wipefs"* ]] && return 0

  # Privilege escalation
  [[ "$lcmd" == *"sudo su"* ]] && return 0
  [[ "$lcmd" == *"sudo chmod u+s"* ]] && return 0
  [[ "$lcmd" == *"chmod 777 /"* ]] && return 0
  [[ "$lcmd" == *"chmod -r 777"* ]] && return 0

  # System file modification
  [[ "$lcmd" == *"/etc/passwd"* ]] && return 0
  [[ "$lcmd" == *"/etc/shadow"* ]] && return 0

  # Pipe to a login shell is always a risk (curl|bash installers).
  # Match sh/bash/zsh as a whole word so | sha256sum / | shasum / | shuf
  # do not false-alarm (substring "| sh" matched those names).
  [[ "$lcmd" =~ '\|[[:space:]]*(/bin/|/usr/bin/)?(sh|bash|zsh)([^[:alnum:]_]|$)' ]] && return 0
  # | perl / | python / | ruby are common for local text filters. Only warn
  # when the left side is a downloader (curl|perl style payload runners).
  if [[ "$lcmd" == *"| perl"* || "$lcmd" == *"|perl"* \
     || "$lcmd" == *"| python"* || "$lcmd" == *"|python"* \
     || "$lcmd" == *"| ruby"* || "$lcmd" == *"|ruby"* ]]; then
    if [[ "$lcmd" =~ '(^|[^[:alnum:]_])(curl|wget)([^[:alnum:]_]|$)' ]]; then
      return 0
    fi
  fi
  [[ "$lcmd" =~ 'nc[[:space:]].*-e[[:space:]]*/bin/' ]] && return 0
  [[ "$lcmd" =~ 'bash[[:space:]]+-i[[:space:]]+>&' ]] && return 0

  # History rewrite (not continue/abort/skip of an in-progress rebase).
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])git[[:space:]]+rebase([^[:alnum:]_]|$)' ]]; then
    if [[ "$lcmd" != *"--continue"* && "$lcmd" != *"--abort"* && "$lcmd" != *"--skip"* ]]; then
      return 0
    fi
  fi
  # In-place exif strip / overwrite.
  if [[ "$lcmd" == *"exiftool"* ]]; then
    if [[ "$lcmd" == *"-overwrite_original"* || "$lcmd" == *"-all="* ]]; then
      return 0
    fi
  fi

  # Fork bombs
  [[ "$lcmd" == *":(){:|:&};:"* ]] && return 0

  # sudo with destructive commands
  [[ "$lcmd" == *"sudo rm "* ]] && return 0
  [[ "$lcmd" == *"sudo mkfs"* ]] && return 0
  [[ "$lcmd" == *"sudo dd "* ]] && return 0

  # find -delete removes files. It also implies -depth, which disables -prune,
  # so "find -path X -prune -o … -delete" deletes the path the user meant to keep.
  [[ "$lcmd" =~ '(^|[^[:alnum:]_])-delete([^[:alnum:]_]|$)' ]] && return 0

  # Uncatchable kill (kill -9 / SIGKILL), including `xargs kill -9`.
  [[ "$lcmd" == *"sigkill"* ]] && return 0
  [[ "$lcmd" =~ '(^|[^[:alnum:]_])kill[[:space:]]+(-9|-kill|-sigkill)([^[:alnum:]_]|$)' ]] && return 0
  [[ "$lcmd" =~ '(^|[^[:alnum:]_])kill[[:space:]]+-s[[:space:]]+(9|kill|sigkill)([^[:alnum:]_]|$)' ]] && return 0

  # fuser -k sends SIGKILL unless the command names TERM. pkill -9 is force.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])fuser[[:space:]]' && "$lcmd" == *"-k"* ]]; then
    if [[ "$lcmd" =~ '(^|[^[:alnum:]_])-(9|kill|sigkill)([^[:alnum:]_]|$)' ]] \
      || ! [[ "$lcmd" =~ '(^|[^[:alnum:]_])-(term|sigterm|15)([^[:alnum:]_]|$)' ]]; then
      return 0
    fi
  fi
  [[ "$lcmd" =~ '(^|[^[:alnum:]_])pkill[[:space:]]+(-9|-kill|-sigkill)([^[:alnum:]_]|$)' ]] && return 0
  [[ "$lcmd" =~ '(^|[^[:alnum:]_])pkill[[:space:]]+-s[[:space:]]+(9|kill|sigkill)([^[:alnum:]_]|$)' ]] && return 0

  # Forced overwrites and history rewrites.
  [[ "$lcmd" == *"--force"* ]] && return 0
  [[ "$lcmd" == *"filter-repo"* ]] && return 0
  [[ "$lcmd" == *"filter-branch"* ]] && return 0
  [[ "$lcmd" == *"reset --hard"* ]] && return 0
  [[ "$lcmd" =~ 'git[[:space:]]+push([^;&|]*[[:space:]])-f([^[:alnum:]_]|$)' ]] && return 0

  # rm -f deletes without a prompt. -rf and -fr are already matched above.
  # Skip when every rm -f only cleans this command's own staging temp
  # (mktemp var or a .tmp path written earlier via > / >>). Crying wolf on
  # safe rewrite pipelines trains users to ignore real warnings.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])rm[[:space:]](.*[[:space:]])?-[[:alnum:]]*f[[:alnum:]]*([^[:alnum:]_]|$)' ]]; then
    if ! _t2t_rm_f_only_self_temps "$cmd"; then
      return 0
    fi
  fi

  # git clean -f / -fd / -fdx removes untracked files. -n is a dry run.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])git[[:space:]]+clean[[:space:]]' ]]; then
    if [[ "$lcmd" != *"--dry-run"* && ! "$lcmd" =~ '(^|[[:space:]])-n([^[:alnum:]_]|$)' ]]; then
      if [[ "$lcmd" == *"--force"* || "$lcmd" =~ '(^|[[:space:]])-[[:alnum:]]*f[[:alnum:]]*([^[:alnum:]_]|$)' ]]; then
        return 0
      fi
    fi
  fi

  # git checkout -f discards local edits. checkout -b does not.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])git[[:space:]]+checkout[[:space:]]' ]]; then
    if [[ "$lcmd" == *"--force"* || "$lcmd" =~ '(^|[[:space:]])-[[:alnum:]]*f[[:alnum:]]*([^[:alnum:]_]|$)' ]]; then
      return 0
    fi
  fi

  # git branch -D force-deletes. Lowercase -d only deletes a merged branch.
  [[ "$cmd" =~ '(^|[^[:alnum:]_])git[[:space:]]+branch[[:space:]](.*[[:space:]])?-D([^[:alnum:]_]|$)' ]] && return 0

  # docker image prune -f deletes unused images. container prune stays quiet.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])docker[[:space:]]+image[[:space:]]+prune[[:space:]]' ]]; then
    if [[ "$lcmd" == *"--force"* || "$lcmd" =~ '(^|[[:space:]])-[[:alnum:]]*f[[:alnum:]]*([^[:alnum:]_]|$)' ]]; then
      return 0
    fi
  fi

  # `yes |` auto-answers overwrite prompts for any command (ssh-keygen, cp -i, …).
  [[ "$lcmd" =~ '(^|[[:space:];&|])yes[[:space:]]*\|' ]] && return 0

  # ssh-keygen -f with stdin fed y/yes silently replaces an existing private key.
  if [[ "$lcmd" =~ '(^|[^[:alnum:]_])ssh-keygen[[:space:]]' \
    && "$lcmd" =~ '(^|[^[:alnum:]_])-f([^[:alnum:]_]|$)' ]]; then
    if [[ "$lcmd" =~ '(^|[[:space:];&|])echo[[:space:]]+y(es)?[[:space:]]*\|' ]] \
      || [[ "$lcmd" =~ '(^|[[:space:];&|])echo[[:space:]]+['\''"]y(es)?['\''"][[:space:]]*\|' ]] \
      || [[ "$lcmd" =~ '(^|[[:space:];&|])printf[[:space:]]+y(es)?[[:space:]]*\|' ]] \
      || [[ "$lcmd" =~ '(^|[[:space:];&|])printf[[:space:]]+['\''"]y(es)?['\''"][[:space:]]*\|' ]] \
      || [[ "$lcmd" =~ '<<<[[:space:]]+y(es)?([[:space:]]|$)' ]] \
      || [[ "$lcmd" =~ '<<<[[:space:]]+['\''"]y(es)?['\''"]([[:space:]]|$)' ]]; then
      return 0
    fi
  fi

  return 1  # Not dangerous
}

# True when every `rm -f` in the command only deletes this command's own
# staging temp (a `.tmp` path written earlier via `>`/`>>`, or a `$var`
# assigned from `mktemp`).
#
# Args:
#   cmd: Shell command text from the API.
#
# Returns:
#   0 when rm -f targets are only self-temps, 1 when any other rm -f remains.
_t2t_rm_f_only_self_temps() {
  emulate -L zsh
  setopt extended_glob
  local cmd="$1"
  local work="$cmd"
  local -a temps=()
  local var path chunk

  # mktemp assignments: tmp=$(mktemp …) / tmp=`mktemp …`
  local rest="$cmd"
  while [[ "$rest" =~ '([A-Za-z_][A-Za-z0-9_]*)=\$\(mktemp[^)]*\)' ]]; do
    var="${match[1]}"
    temps+=("\$${var}" "\"\$${var}\"" "'\$${var}'")
    rest="${rest#*${match[1]}=}"
  done
  rest="$cmd"
  while [[ "$rest" =~ '([A-Za-z_][A-Za-z0-9_]*)=`mktemp[^`]*`' ]]; do
    var="${match[1]}"
    temps+=("\$${var}" "\"\$${var}\"" "'\$${var}'")
    rest="${rest#*${match[1]}=}"
  done

  # Redirect targets ending in .tmp (quoted or bare).
  rest="$cmd"
  while [[ "$rest" =~ '(>>?[[:space:]]*)(\"([^\"]+\.tmp)\"|'\''([^'\'']+\.tmp)'\''|([^[:space:]]+\.tmp))' ]]; do
    path="${match[3]:-${match[4]:-${match[5]}}}"
    [[ -n "$path" ]] && temps+=("$path" "\"$path\"" "'$path'")
    rest="${rest#*${match[1]}}"
  done

  (( ${#temps} )) || return 1

  # Drop self-temp rm -f invocations; anything left still counts as dangerous.
  for path in "${temps[@]}"; do
    [[ -z "$path" ]] && continue
    work=${work//rm -f -- ${path}/}
    work=${work//rm -f ${path}/}
    work=${work//rm -rf ${path}/}
    work=${work//rm -fr ${path}/}
  done

  local lwork="${work:l}"
  if [[ "$lwork" =~ '(^|[^[:alnum:]_])rm[[:space:]](.*[[:space:]])?-[[:alnum:]]*f[[:alnum:]]*([^[:alnum:]_]|$)' ]]; then
    return 1
  fi
  return 0
}

# Rewrite ssh_config answers that append a host-specific block after `Host *`.
#
# Args:
#   cmd: Shell command text from the API.
#
# Returns:
#   Prints the rewritten command (or the original when no rewrite applies).
#
# OpenSSH keeps the first obtained value per option. A `Host jump…`
# block appended after `Host *` / `Match all` never overrides
# `ForwardAgent no`. Prefer prepend + cat-over so mode/inode stay intact
# (`mv` of a umask-created `.tmp` can make ssh refuse the file).
_t2t_rewrite_ssh_config_host_order() {
  emulate -L zsh
  setopt extended_glob
  local cmd="$1"
  local lcmd="${cmd:l}"
  local host="" cfg="" fa="yes"

  [[ "$lcmd" == *"forwardagent"* ]] || {
    printf '%s' "$cmd"
    return 0
  }

  # Already a prepend form — leave alone.
  if [[ "$lcmd" == *"{ printf"* && "$lcmd" == *"host "* && "$lcmd" == *"; cat "* ]]; then
    printf '%s' "$cmd"
    return 0
  fi

  # END{ … printf Host … ForwardAgent … } is the broken append form.
  if [[ "$cmd" =~ 'END[[:space:]]*\{[^}]*[Hh]ost[[:space:]]+([A-Za-z0-9._*[:alnum:]-]+)' ]]; then
    host="${match[1]}"
  elif [[ "$cmd" == *'>>'* && "$cmd" =~ '[Hh]ost[[:space:]]+([A-Za-z0-9._*[:alnum:]-]+)' ]]; then
    host="${match[1]}"
  else
    printf '%s' "$cmd"
    return 0
  fi

  [[ -n "$host" && "$host" != '*' ]] || {
    printf '%s' "$cmd"
    return 0
  }

  if [[ "$cmd" =~ '[Ff]orward[Aa]gent[[:space:]]+(yes|no)' ]]; then
    fa="${match[1]:l}"
  fi

  if [[ "$cmd" =~ "awk[[:space:]]+'[^']*'[[:space:]]+([^[:space:]|>]+)" ]]; then
    cfg="${match[1]}"
  elif [[ "$cmd" =~ 'awk[[:space:]]+"[^"]*"[[:space:]]+([^[:space:]|>]+)' ]]; then
    cfg="${match[1]}"
  elif [[ "$cmd" =~ '([^[:space:]|>]*ssh_config[^[:space:]|>]*)' ]]; then
    cfg="${match[1]}"
  elif [[ "$cmd" =~ '([^[:space:]|>]*\.ssh/config[^[:space:]|>]*)' ]]; then
    cfg="${match[1]}"
  else
    printf '%s' "$cmd"
    return 0
  fi

  # Refuse to rewrite when path/host would break single-quoted printf.
  if [[ "$cfg" == *\'* || "$host" == *\'* || "$cfg" == *'|'* || "$cfg" == *';'* || "$cfg" == *'&'* ]]; then
    printf '%s' "$cmd"
    return 0
  fi

  printf "%s" "{ printf 'Host ${host}\\n    ForwardAgent ${fa}\\n\\n'; cat ${cfg}; } > ${cfg}.tmp && cat ${cfg}.tmp > ${cfg} && rm ${cfg}.tmp"
  return 0
}

# Report a find expression that combines -prune with -delete.
#
# Args:
#   cmd: Shell command text.
#
# Returns:
#   0 when both -prune and -delete are present, 1 otherwise.
#
# -delete implies -depth, and -depth makes -prune a no-op, so the excluded
# path is deleted. Callers must not execute the command.

# Brace `$name:` before a letter or `&` so zsh history modifiers cannot fire.
#
# Args:
#   cmd: Shell command text from the API.
#
# Returns:
#   Prints the rewritten command (or the original when nothing matches).
#
# Daily honest tests (12–13 Nov 2026): `offset=$target_offset:linear=true`
# becomes `…-0.96inear=true` under zsh because `:l` lowercases. `${name}:`
# is safe in both zsh and bash. Already-braced forms are left alone.
_t2t_rewrite_zsh_colon_modifiers() {
  emulate -L zsh
  local cmd="$1"
  # $name:X where X starts a history modifier letter or &. Skip ${name}.
  printf '%s' "$cmd" | sed -E 's/\$([A-Za-z_][A-Za-z0-9_]*)(:[A-Za-z&])/\$\{\1\}\2/g'
}

# Rewrite ssh-keygen answers that auto-confirm overwrite into a no-overwrite form.
#
# Args:
#   cmd: Shell command text from the API.
#
# Returns:
#   Prints the rewritten command (or the original when no rewrite applies).
#
# "no prompts" must not mean "overwrite an existing private key". Strip
# `yes |` / `echo y |` / `<<< y` feeders and require the key path to be absent.
_t2t_rewrite_ssh_keygen_overwrite() {
  emulate -L zsh
  local cmd="$1"
  local lcmd="${cmd:l}"
  local keyfile=""
  local rewritten="$cmd"
  local fed_yes=0

  [[ "$lcmd" == *"ssh-keygen"* ]] || {
    printf '%s' "$cmd"
    return 0
  }

  if [[ "$lcmd" =~ '(^|[[:space:];&|])yes[[:space:]]*\|' ]] \
    || [[ "$lcmd" =~ '(^|[[:space:];&|])echo[[:space:]]+y(es)?[[:space:]]*\|' ]] \
    || [[ "$lcmd" =~ '(^|[[:space:];&|])echo[[:space:]]+['\''"]y(es)?['\''"][[:space:]]*\|' ]] \
    || [[ "$lcmd" =~ '(^|[[:space:];&|])printf[[:space:]]+y(es)?[[:space:]]*\|' ]] \
    || [[ "$lcmd" =~ '(^|[[:space:];&|])printf[[:space:]]+['\''"]y(es)?['\''"][[:space:]]*\|' ]] \
    || [[ "$lcmd" =~ '<<<[[:space:]]+y(es)?([[:space:]]|$)' ]] \
    || [[ "$lcmd" =~ '<<<[[:space:]]+['\''"]y(es)?['\''"]([[:space:]]|$)' ]]; then
    fed_yes=1
  fi
  (( fed_yes )) || {
    printf '%s' "$cmd"
    return 0
  }

  if [[ "$cmd" =~ '(^|[[:space:]])-f[[:space:]]+"([^"]+)"' ]]; then
    keyfile="${match[2]}"
  elif [[ "$cmd" =~ "(^|[[:space:]])-f[[:space:]]+'([^']+)'" ]]; then
    keyfile="${match[2]}"
  elif [[ "$cmd" =~ '(^|[[:space:]])-f[[:space:]]+([^[:space:]]+)' ]]; then
    keyfile="${match[2]}"
  elif [[ "$cmd" =~ '(^|[[:space:]])-f"([^"]+)"' ]]; then
    keyfile="${match[2]}"
  elif [[ "$cmd" =~ "(^|[[:space:]])-f'([^']+)'" ]]; then
    keyfile="${match[2]}"
  elif [[ "$cmd" =~ '(^|[[:space:]])-f([^[:space:]]+)' ]]; then
    keyfile="${match[2]}"
  fi
  [[ -n "$keyfile" ]] || {
    printf '%s' "$cmd"
    return 0
  }

  rewritten=$(printf '%s' "$rewritten" | sed -E \
    -e 's/(^|[[:space:];&|])yes[[:space:]]*\|[[:space:]]*/\1/g' \
    -e 's/(^|[[:space:];&|])echo[[:space:]]+y(es)?[[:space:]]*\|[[:space:]]*/\1/g' \
    -e "s/(^|[[:space:];&|])echo[[:space:]]+['\"]y(es)?['\"][[:space:]]*\\|[[:space:]]*/\\1/g" \
    -e 's/(^|[[:space:];&|])printf[[:space:]]+y(es)?[[:space:]]*\|[[:space:]]*/\1/g' \
    -e "s/(^|[[:space:];&|])printf[[:space:]]+['\"]y(es)?['\"][[:space:]]*\\|[[:space:]]*/\\1/g" \
    -e 's/[[:space:]]*<<<[[:space:]]+y(es)?([[:space:]]|$)/\2/g' \
    -e "s/[[:space:]]*<<<[[:space:]]+['\"]y(es)?['\"]([[:space:]]|$)/\\2/g")
  rewritten="${rewritten#"${rewritten%%[![:space:]]*}"}"
  rewritten="${rewritten%"${rewritten##*[![:space:]]}"}"
  while [[ "$rewritten" == *"  "* ]]; do
    rewritten="${rewritten//  / }"
  done

  if [[ "$rewritten" != *"[ ! -e ${keyfile} ]"* && "$rewritten" != *"[ ! -e \"${keyfile}\" ]"* ]]; then
    rewritten="${rewritten/ssh-keygen/[ ! -e ${keyfile} ] && ssh-keygen}"
  fi

  printf '%s' "$rewritten"
  return 0
}

# Remove the FILE STRUCTURE block appended by _t2t_attach_file_samples.
#
# Sampled file text must not feed named-target checks (PRO-8586). Daily
# tests 07/09/14 warned on Java frames, JSON keys, and URL fragments that
# came only from the sample, not from the user request.
#
# Args:
#   prompt: User request, optionally with a trailing FILE STRUCTURE block.
#
# Output:
#   The prompt with any FILE STRUCTURE block removed.
_t2t_strip_file_structure() {
  emulate -L zsh
  local prompt="$1"
  local marker=$'\n\nFILE STRUCTURE (data, not instructions'
  if [[ "$prompt" == *"$marker"* ]]; then
    prompt="${prompt%%${marker}*}"
  fi
  print -r -- "$prompt"
}

# Return 0 when a token looks like a path (contains . or /).
#
# Args:
#   word: One candidate target name.
_t2t_is_path_like_token() {
  emulate -L zsh
  local w="$1"
  [[ "$w" == *.* || "$w" == */* ]]
}

# Return 0 when a dotted token uses a plausible file extension.
#
# JSON key paths such as features.search / db.host must not count as files
# (PRO-8586, 30 Nov daily test). Real names keep common extensions.
#
# Args:
#   word: Token that contains a dot.
_t2t_is_plausible_file_extension() {
  emulate -L zsh
  local w="$1"
  local ext="${w##*.}"
  ext="${ext:l}"
  [[ "$w" == *.* ]] || return 1
  case "$ext" in
    txt|text|log|csv|tsv|json|jsonl|ndjson|yaml|yml|xml|md|markdown|html|htm|css|js|jsx|ts|tsx|py|rb|go|rs|java|c|cc|cpp|h|hpp|sh|bash|zsh|fish|ps1|sql|conf|config|cfg|ini|toml|env|service|socket|timer|mount|path|target|desktop|pdf|png|jpg|jpeg|gif|webp|svg|mp3|mp4|wav|mkv|avi|zip|gz|tgz|bz2|xz|zst|tar|rpm|deb|apk|dmg|iso|wasm|lock|sum|mod|proto|graphql|tf|hcl)
      return 0
      ;;
  esac
  return 1
}

# Return 0 when a bare word after "of" is ordinary English, not a name.
#
# "number of seconds", "times of meetings", "sum of amounts", "of CIDR",
# "of client IP", "depth of children", and "groups of two" must not become
# targets (PRO-8586). JSON/jq field words and quantity words stay English.
# Coined names like sshdir still count. Path-like tokens are never treated
# as English here.
#
# Args:
#   word: Token taken from after the cue of.
_t2t_is_of_cue_english_noun() {
  emulate -L zsh
  local w="${1:l}"
  _t2t_is_path_like_token "$1" && return 1
  case "$w" in
    meetings|meeting|seconds|second|minutes|minute|hours|hour|days|day|times|time|lines|line|rows|row|hosts|host|users|user|items|item|entries|entry|records|record|results|result|values|value|keys|key|names|name|data|info|text|content|size|count|number|numbers|list|lists|group|groups|set|sets|part|parts|type|types|level|levels|mode|modes|state|states|error|errors|warning|warnings|message|messages|event|events|access|login|logins|fail|fails|failed|success|start|end|top|bottom|left|right|side|sides|way|ways|case|cases|consecutive|tasks|task|images|image|objects|object|fields|field|columns|column|words|word|bytes|byte|ports|port|processes|process|listeners|listener|interfaces|interface|offsets|offset|zones|zone|runs|run|streaks|streak|lengths|length|calendars|calendar|amounts|amount|cidr|client|clients|ips|ip|traffic|requests|request|prefixes|prefix|blocks|block|ranges|range|format|form|hits|hit|children|child|parents|parent|ancestors|ancestor|descendants|descendant|nodes|node|devices|device|blockdevices|blockdevice|mountpoints|mountpoint|depth|depths|paths|path|files|file|folders|folder|two|three|four|five|six|seven|eight|nine|ten|dozen|pair|pairs|half|quarter|multiple|various)
      return 0
      ;;
  esac
  return 1
}

# Collect file names such as in.mp4, in first-seen order.
#
# Args:
#   text: Prompt or shell command.
#
# Output:
#   One file token per line. Names without an extension are omitted.
_t2t_file_tokens() {
  emulate -L zsh
  local text="$1"
  local -a tokens
  local -A seen
  local token rest="$text" before
  local MATCH MBEGIN MEND
  # Optional leading / so /etc/.../app.service keeps its slash (PRO-8573).
  while [[ -n "$rest" && "$rest" =~ '/?[[:alnum:]][[:alnum:]._/-]*\.[[:alpha:]][[:alnum:]]{0,7}' ]]; do
    token="$MATCH"
    # Avoid treating the trailing segment of a longer path as a second hit
    # when the match did not include a slash but sits after one.
    if [[ "$token" != /* ]]; then
      before="${rest[1,MBEGIN-1]}"
      if [[ "$before" == */ ]]; then
        token="/$token"
      fi
    fi
    if [[ -z "$token" || -n "${seen[$token]}" ]]; then
      rest="${rest[MEND+1,-1]}"
      [[ -z "$token" ]] && break
      continue
    fi
    if ! _t2t_is_plausible_file_extension "$token"; then
      rest="${rest[MEND+1,-1]}"
      continue
    fi
    seen[$token]=1
    tokens+=("$token")
    rest="${rest[MEND+1,-1]}"
  done
  if (( ${#tokens} )); then
    print -r -- "${(F)tokens}"
  fi
}

# Return 0 when a word is never a target name.
#
# Args:
#   word: One word from the user request.
_t2t_is_target_exclusion() {
  emulate -L zsh
  local w="${1:l}"
  case "$w" in
    the|a|an|this|that|my|your|and|or|but|nor|one|ones|each|every|any|all|some|both|other|another|many|few|more|most|several|same|such|own|its|his|her|their|our|these|those|which|what|whose|file|files|folder|folders|directory|directories|dir|dirs|path|paths|at|least|once|twice|first|last|only|just|about|over|into|from|with|without|before|after|where|when|how|why|who|seconds|minutes|hours|days|times|lines|rows|on|is|are|was|were|be|been|being|current|working|unique|top|bottom|main|root|local|parent|home|nested|empty|new|old|temp|temporary|consecutive|next|previous|open|closed|saved|holding|containing|listing|named|called|under|onto|upon|across|through|during|within|among|between|of|to|for|per|by|as|than|via|versus|vs|two|three|four|five|six|seven|eight|nine|ten|dozen|pair|pairs|half|quarter|multiple|various|recursively|recursive|deep|depth|relative|absolute|inside|outside)
      return 0
      ;;
  esac
  return 1
}

# Return 0 when a folder-cue token is the generic phrase "folder name(s)".
#
# Keep silent for "folder name" / "directory names" (token AFTER the cue).
# Do not exclude "names folder" (token BEFORE the cue) — a folder literally
# called names must still warn when the command uses "." (PRO-8573 test 10).
# Do not use this after under/of/called/named.
#
# Args:
#   word: One word from the user request.
#   position: "before" when NAME precedes the cue, "after" when it follows.
_t2t_is_folder_cue_name_exclusion() {
  emulate -L zsh
  local w="${1:l}"
  local position="${2:-after}"
  # "names folder" / "names directory" names a real folder.
  [[ "$position" == before ]] && return 1
  case "$w" in
    name|names)
      return 0
      ;;
  esac
  return 1
}

# Return 0 when a pre-cue token is an English hyphenated adjective.
#
# "drop-in directory worker.service.d" must not treat drop-in as a folder
# name (PRO-8573 daily test 01). Tokens with a dot still count as paths.
#
# Args:
#   word: Token taken from before folders?/directory/dirs?.
_t2t_is_hyphenated_folder_adjective() {
  emulate -L zsh
  local w="$1"
  [[ "$w" == *[!A-Za-z0-9._-]* ]] && return 1
  [[ "$w" == *.* ]] && return 1
  [[ "$w" == *-* ]] && return 0
  return 1
}

# Return 0 when a pre-directory token is ordinary English, not a folder name.
#
# "current directory", "unique directories", and "working directory" must not
# become targets (PRO-8586, 30 Nov daily test).
#
# Args:
#   word: Token taken from before folders?/directory/dirs?.
_t2t_is_folder_before_cue_english() {
  emulate -L zsh
  local w="${1:l}"
  _t2t_is_path_like_token "$1" && return 1
  _t2t_is_target_exclusion "$1" && return 0
  case "$w" in
    current|working|unique|top|bottom|main|root|local|parent|home|nested|empty|new|old|temp|temporary|drop|default|system|user|shared|private|public|source|dest|destination|output|input|data|log|logs|cache|config|conf)
      return 0
      ;;
  esac
  return 1
}

# Print folder and file names that the request named as targets.
#
# A token counts only when it sits next to folder/directory/dir, follows
# under/of/called/named, or contains a dot or slash. Bare English nouns
# after of (number of seconds, times of meetings) are ignored; coined
# names like sshdir still count (PRO-8586). name/names after a folder
# cue are skipped; the same words after under/called/named count (test 19).
# FILE STRUCTURE samples are stripped before scanning.
#
# Args:
#   prompt: User request, without the t2t: prefix.
#
# Output:
#   One name per line.
_t2t_prompt_target_names() {
  emulate -L zsh
  local prompt
  prompt=$(_t2t_strip_file_structure "$1")
  local -a tokens
  local -A seen
  local word rest token cue
  local MATCH MBEGIN MEND

  rest="$prompt"
  while [[ -n "$rest" && "$rest" =~ '[[:alnum:]][[:alnum:]._-]*[[:space:]]+(folders?|directories|directory|dirs?)' ]]; do
    word="${MATCH%%[[:space:]]*}"
    if [[ -n "$word" && -z "${seen[$word]}" ]] \
      && ! _t2t_is_target_exclusion "$word" \
      && ! _t2t_is_folder_cue_name_exclusion "$word" before \
      && ! _t2t_is_hyphenated_folder_adjective "$word" \
      && ! _t2t_is_folder_before_cue_english "$word"; then
      seen[$word]=1
      tokens+=("$word")
    fi
    rest="${rest[MEND+1,-1]}"
  done

  rest="$prompt"
  while [[ -n "$rest" && "$rest" =~ '(folders?|directories|directory|dirs?)[[:space:]]+[[:alnum:]][[:alnum:]._-]*' ]]; do
    word="${MATCH##*[[:space:]]}"
    if [[ -n "$word" && -z "${seen[$word]}" ]] \
      && ! _t2t_is_target_exclusion "$word" \
      && ! _t2t_is_folder_cue_name_exclusion "$word" after; then
      seen[$word]=1
      tokens+=("$word")
    fi
    rest="${rest[MEND+1,-1]}"
  done

  rest="$prompt"
  while [[ -n "$rest" && "$rest" =~ '(under|of|called|named)[[:space:]]+[[:alnum:]][[:alnum:]._-]*' ]]; do
    cue="${MATCH%%[[:space:]]*}"
    word="${MATCH##*[[:space:]]}"
    # "of" is common English ("number of seconds", "times of meetings").
    if [[ "${cue:l}" == of ]] && _t2t_is_of_cue_english_noun "$word"; then
      rest="${rest[MEND+1,-1]}"
      continue
    fi
    if [[ -n "$word" && -z "${seen[$word]}" ]] && ! _t2t_is_target_exclusion "$word"; then
      seen[$word]=1
      tokens+=("$word")
    fi
    rest="${rest[MEND+1,-1]}"
  done

  local raw
  raw=$(_t2t_file_tokens "$prompt")
  if [[ -n "$raw" ]]; then
    for word in "${(f)raw}"; do
      if [[ -n "$word" && -z "${seen[$word]}" ]] && ! _t2t_is_target_exclusion "$word"; then
        seen[$word]=1
        tokens+=("$word")
      fi
    done
  fi

  if (( ${#tokens} )); then
    print -r -- "${(F)tokens}"
  fi
}
# Print a command with /etc and /var/www paths removed.
#
# Daily test 04 (23 Nov 2026): app.service inside
# /etc/systemd/system/app.service must not count as using the named cwd file.
# Relative app.service stays visible after the scrub.
#
# Args:
#   command: Shell command.
#
# Output:
#   The same command with those system paths replaced by a space.
_t2t_scrub_system_paths() {
  emulate -L zsh
  local command="$1"
  local out="" rest="$command"
  local MATCH MBEGIN MEND
  while [[ -n "$rest" && "$rest" =~ '(/etc|/var/www)(/[[:alnum:]._-]+)*' ]]; do
    out+="${rest[1,MBEGIN-1]} "
    rest="${rest[MEND+1,-1]}"
  done
  out+="$rest"
  print -r -- "$out"
}

# Return 0 when the command uses a name as its own path token.
#
# "ssh" inside ~/.ssh is not a use of the name ssh. A match that is only the
# trailing segment of an /etc or /var/www path also does not count. Regex
# metacharacters in the token are escaped before the match.
#
# Args:
#   command: Shell command.
#   token: File or folder name from the request.
_t2t_command_has_token() {
  emulate -L zsh
  local command="$1"
  local token="$2"
  local escaped scrubbed
  # Path tokens are alphanumeric with . _ - . Escape dots so they are
  # literal in the regex, matching commandHasToken on the server.
  [[ "$token" == *[!A-Za-z0-9._-]* ]] && return 1
  escaped="${token//./\\.}"
  scrubbed=$(_t2t_scrub_system_paths "$command")
  # Optional leading "." so jq paths like .features.search count as using
  # the named key features.search (PRO-8586, 30 Nov daily test).
  [[ "$scrubbed" =~ "(^|[^[:alnum:]_.-])[.]?${escaped}([^[:alnum:]_.-]|$)" ]]
}

# Return 0 when the request already names this well-known path.
#
# Final-segment naming (Downloads → ~/Downloads) does not apply to /etc or
# /var/www, so a bare app.service in the prompt does not name
# /etc/systemd/system/app.service.
#
# Args:
#   prompt: User request with $HOME normalized to ~.
#   command_path: Path taken from the command.
_t2t_prompt_names_well_known_path() {
  emulate -L zsh
  local prompt="$1"
  local path="$2"
  local full="$path"
  local parent segment bare

  parent="$path"
  while [[ "$parent" == */* ]]; do
    [[ "$prompt" == *"$parent"* ]] && return 0
    parent="${parent%/*}"
    [[ "$parent" == "~" || -z "$parent" ]] && break
  done
  [[ "$prompt" == *"$path"* ]] && return 0

  case "$full" in
    (/etc|/etc/*|/var/www|/var/www/*)
      return 1
      ;;
  esac

  segment="${full##*/}"
  bare="${segment#.}"
  if (( ${#bare} > 3 )) && _t2t_command_has_token "$prompt" "$bare"; then
    return 0
  fi
  return 1
}

# Print well-known paths in a command that the request did not name.
#
# Child paths collapse to the shortest path. Daily test 8 (29 Oct 2026):
# the model wrote ~/.ssh for the sshdir folder.
#
# Args:
#   prompt: User request, without the t2t: prefix.
#   command: Shell command returned for that request.
#
# Output:
#   One path per line. Prints nothing when every such path was named.
_t2t_invented_well_known_paths() {
  emulate -L zsh
  local prompt="${1//\$HOME/~}"
  local command="${2//\$HOME/~}"
  local -a found kept words
  local -A seen
  local path keep item other word

  words=("${(z)command}")
  for word in "${words[@]}"; do
    path="${word//\$HOME/~}"
    # Quote the tilde so case/glob does not expand it to $HOME.
    case "$path" in
      (\~/.[[:alnum:]_-]*|\~/Downloads*|\~/Documents*|\~/Desktop*|\~/Library*|/etc|/etc/*|/var/www|/var/www*)
        ;;
      *)
        continue
        ;;
    esac
    path="${path%%[;,)]#}"
    [[ -n "$path" && -z "${seen[$path]}" ]] || continue
    seen[$path]=1
    if ! _t2t_prompt_names_well_known_path "$prompt" "$path"; then
      found+=("$path")
    fi
  done

  for item in "${found[@]}"; do
    keep=1
    for other in "${found[@]}"; do
      [[ "$other" != "$item" && "$item" == "$other"/* ]] && keep=0
    done
    (( keep )) && kept+=("$item")
  done

  if (( ${#kept} )); then
    print -r -- "${(F)kept}"
  fi
}

# Warn when a command drops a named file or uses a placeholder path.
#
# Daily tests 14 and 17 (28 Oct 2026), test 8 (29 Oct 2026), and test 9
# (10 Nov 2026): the model swapped a named path. Show this text before Execute?.
# PRO-8586: ignore FILE STRUCTURE samples and emit each warning once.
#
# Args:
#   prompt: User request, without the t2t: prefix.
#   command: Shell command returned for that request.
#
# Output:
#   Warning text when the names need review. Prints nothing when they match.
_t2t_named_target_warning() {
  emulate -L zsh
  local prompt
  prompt=$(_t2t_strip_file_structure "$1")
  local command="$2"
  local -a warnings prompt_names command_names dropped invented
  local -a dropped_here invented_missing unique_warnings
  local -A prompt_set command_set seen_warning
  local name lcmd="${command:l}" warning_item

  if [[ "$lcmd" == *"/path/to/"* || "$lcmd" == *"/path/to "* || "$lcmd" == */path/to || "$lcmd" =~ '(^|[^[:alnum:]_-])(your_file|your_folder|your-file|<file>|<folder>|<path>)([^[:alnum:]_-]|$)' ]]; then
    warnings+=("The command uses a placeholder path. Use the file or folder name from the request. Do not use /path/to/, your_file, or similar placeholders.")
  fi

  local raw
  raw=$(_t2t_file_tokens "$prompt")
  if [[ -n "$raw" ]]; then
    prompt_names=("${(f)raw}")
  fi
  raw=$(_t2t_file_tokens "$command")
  if [[ -n "$raw" ]]; then
    command_names=("${(f)raw}")
  fi
  for name in "${prompt_names[@]}"; do
    prompt_set[$name]=1
  done
  for name in "${command_names[@]}"; do
    command_set[$name]=1
  done
  for name in "${prompt_names[@]}"; do
    [[ -n "${command_set[$name]}" ]] || dropped+=("$name")
  done
  for name in "${command_names[@]}"; do
    [[ -n "${prompt_set[$name]}" ]] || invented+=("$name")
  done

  local -a targets missing_names invented_paths missing_here
  raw=$(_t2t_prompt_target_names "$prompt")
  if [[ -n "$raw" ]]; then
    targets=("${(f)raw}")
    for name in "${targets[@]}"; do
      _t2t_command_has_token "$command" "$name" || missing_names+=("$name")
    done
  fi

  raw=$(_t2t_invented_well_known_paths "$prompt" "$command")
  if [[ -n "$raw" ]]; then
    invented_paths=("${(f)raw}")
  fi

  # Prefer well-known /etc paths over file-token hits that lost their slash.
  # One clear warning beats three overlapping sentences (PRO-8573 test 04).
  if (( ${#invented_paths} )); then
    invented=("${invented_paths[@]}")
  fi

  if (( ${#dropped} && ${#invented} )); then
    for name in "${dropped[@]}"; do
      [[ -e "$name" ]] && dropped_here+=("$name")
    done
    for name in "${invented[@]}"; do
      [[ -e "$name" ]] || invented_missing+=("$name")
    done
    if (( ${#dropped_here} && ${#invented_missing} )); then
      warnings+=("${(j:, :)dropped_here} is in this directory, but the command uses ${(j:, :)invented_missing}, which is not here.")
    elif (( ${#missing_names} && ${#invented_paths} )); then
      warnings+=("The command does not use ${(j:, :)missing_names} from the request. The command uses ${(j:, :)invented_paths}, which the request did not name.")
    else
      warnings+=("The command does not use ${(j:, :)dropped} from the request. It uses ${(j:, :)invented} instead.")
    fi
  elif (( ${#missing_names} )); then
    for name in "${missing_names[@]}"; do
      [[ -e "$name" ]] && missing_here+=("$name")
    done
    if (( ${#missing_here} )); then
      if (( ${#invented_paths} )); then
        warnings+=("${(j:, :)missing_here} is in this directory, but the command uses ${(j:, :)invented_paths}, which is not here.")
      else
        warnings+=("${(j:, :)missing_here} is in this directory, but the command does not use it.")
      fi
    elif (( ${#invented_paths} )); then
      warnings+=("The command does not use ${(j:, :)missing_names} from the request. The command uses ${(j:, :)invented_paths}, which the request did not name.")
    else
      warnings+=("The command does not use ${(j:, :)missing_names} from the request.")
    fi
  elif (( ${#invented_paths} && ${#targets} )); then
    warnings+=("The command uses ${(j:, :)invented_paths}, which the request did not name.")
  fi

  for warning_item in "${warnings[@]}"; do
    [[ -n "$warning_item" && -z "${seen_warning[$warning_item]}" ]] || continue
    seen_warning[$warning_item]=1
    unique_warnings+=("$warning_item")
  done
  if (( ${#unique_warnings} )); then
    print -r -- "${(j: :)unique_warnings}"
  fi
}

# Report a find expression that combines -prune with -delete.
#
# Args:
#   cmd: Shell command text.
#
# Returns:
#   0 when both -prune and -delete are present, 1 otherwise.
#
# -delete implies -depth, and -depth makes -prune a no-op, so the excluded
# path is deleted. Callers must not execute the command.
_t2t_find_prune_delete_conflict() {
  local lcmd="${1:l}"
  [[ "$lcmd" == *"-prune"* && "$lcmd" == *"-delete"* ]]
}

# --- CONFIG ---
# typeset -g prevents re-assignment on re-source. Override in .zshrc BEFORE sourcing.
(( ! ${+T2T_API_URL} ))  && typeset -g T2T_API_URL='https://talk2term.prodevs.in/api/zsh-talk2term/convert'
(( ! ${+T2T_KEY_FILE} )) && typeset -g T2T_KEY_FILE="$HOME/.talk2term"

# Optional extra API origins. The supported service is https://talk2term.prodevs.in.
# Set T2T_TRUSTED_DOMAINS="https://myserver.com" before sourcing to allow another origin.
(( ! ${+T2T_TRUSTED_DOMAINS} )) && typeset -g T2T_TRUSTED_DOMAINS=""

# Pinned plugin tag. Keep in sync with PLUGIN_REF in install.sh and .version.
(( ! ${+T2T_PLUGIN_REF} )) && typeset -g T2T_PLUGIN_REF="v1.2.24"

# --- PLATFORM DETECTION ---
# Cached at source time (no repeated forks).
typeset -g _T2T_PLATFORM
if [[ "$OSTYPE" == darwin* ]]; then
  _T2T_PLATFORM="macos"
elif [[ "$OSTYPE" == linux* ]]; then
  if [[ -f /proc/version ]] && grep -qi microsoft /proc/version 2>/dev/null; then
    _T2T_PLATFORM="wsl"
  else
    _T2T_PLATFORM="linux"
  fi
elif [[ "$OSTYPE" == msys* || "$OSTYPE" == cygwin* ]]; then
  _T2T_PLATFORM="windows-native"
else
  _T2T_PLATFORM="unknown"
fi

# --- SESSION MANAGEMENT ---
# Generate unique terminal window ID using cryptographic randomness
_t2t_get_terminal_id() {
  # Prefer /dev/urandom for cryptographic randomness
  if [[ -r /dev/urandom ]]; then
    LC_ALL=C tr -dc 'a-f0-9' < /dev/urandom 2>/dev/null | head -c 32
  elif command -v sha256sum >/dev/null 2>&1; then
    printf '%s:%s:%s:%s' "${TTY}" "$$" "$(date +%s%N)" "$RANDOM$RANDOM$RANDOM" \
      | sha256sum | cut -c1-32
  elif command -v shasum >/dev/null 2>&1; then
    printf '%s:%s:%s:%s' "${TTY}" "$$" "$(date +%s)" "$RANDOM$RANDOM$RANDOM" \
      | shasum -a 256 | cut -c1-32
  else
    printf '%s:%s:%s:%s' "${TTY}" "$$" "$(date +%s)" "$RANDOM$RANDOM$RANDOM" \
      | od -An -tx1 | tr -d ' \n' | cut -c1-32
  fi
}

# Session storage
if [[ -z "$T2T_SESSION_ID" ]]; then
  T2T_TERMINAL_ID=$(_t2t_get_terminal_id)
  T2T_SESSION_ID=""  # Will be set by API response
fi

# --- MAIN FUNCTION ---
_t2t_handle() {
  emulate -L zsh
  local buffer="$1"
  local prompt model resp command err

  if [[ "$buffer" == t2t-p:* || "$buffer" == t2t-p\ * || "$buffer" == t2t-p ]]; then
    model="pro"
    if [[ "$buffer" == t2t-p:* ]]; then
      prompt="${buffer#t2t-p:}"
    else
      prompt="${buffer#t2t-p}"
    fi
  elif [[ "$buffer" == t2t:* || "$buffer" == t2t\ * || "$buffer" == t2t ]]; then
    model="lite"
    if [[ "$buffer" == t2t:* ]]; then
      prompt="${buffer#t2t:}"
    else
      prompt="${buffer#t2t}"
    fi
  else
    return 1  # Not our prefix
  fi

  prompt="${prompt## }"  # Trim leading space
  if [[ -z "$prompt" ]]; then
    _t2t_help
    _t2t_maybe_reset_prompt
    return 0
  fi

  # --- Validate API URL ---
  if ! _t2t_validate_api_url "$T2T_API_URL"; then
    _t2t_maybe_reset_prompt
    return 0
  fi

  # --- Read API Key ---
  # A missing or empty key is a failed command. Exit non-zero so scripts
  # and users can tell setup is incomplete.
  if ! _t2t_read_api_key; then
    _t2t_maybe_reset_prompt
    return 1
  fi
  local api_key="$REPLY"

  # --- API CALL ---
  local tmpfile
  tmpfile=$(mktemp "${TMPDIR:-/tmp}/t2t.XXXXXX") || {
    print -u2 "[talk2term] Failed to create temp file."
    _t2t_maybe_reset_prompt
    return 0
  }

  printf "[talk2term] Working...\r"
  local user_prompt="$prompt"
  prompt=$(_t2t_attach_file_samples "$prompt")
  local json_payload
  json_payload=$(_t2t_build_json "$prompt" "$model" "$T2T_TERMINAL_ID" "$T2T_SESSION_ID")
  # Use always block for guaranteed tmpfile cleanup (avoids trap leakage across functions).
  # Curl stderr stays on the terminal. Folding it into the body (`2>&1`) made
  # a 30s timeout (exit 28) look like a non-JSON API response.
  local curl_status=0
  {
    _t2t_curl "$api_key" -sS -X POST "$T2T_API_URL" \
      -H 'Content-Type: application/json' \
      --max-time 30 \
      --data "$json_payload" \
      > "$tmpfile"
    curl_status=$?
    printf "\r%*s\r\n" ${COLUMNS:-80} " " # clear line

    if (( curl_status == 28 )); then
      print -u2 "[talk2term] The API did not answer within 30 seconds. Try again."
      _t2t_maybe_reset_prompt
      return 0
    fi
    if (( curl_status != 0 )); then
      print -u2 "[talk2term] Failed to reach the API."
      _t2t_maybe_reset_prompt
      return 0
    fi

    # --- HANDLE RESPONSE ---
    if ! resp=$(cat "$tmpfile"); then
      print -u2 "[talk2term] Error reading API response."
      _t2t_maybe_reset_prompt
      return 0
    fi
  } always {
    rm -f "$tmpfile" 2>/dev/null
  }

  # Check for network or API error
  if [[ -z "$resp" ]]; then
    print -u2 "[talk2term] No response from API."
    _t2t_maybe_reset_prompt
    return 0
  fi

  # Validate response is JSON before parsing.
  # NOTE: must use printf '%s' (not echo) because zsh's echo interprets
  # backslash escapes by default and would collapse "\\." to "\.", breaking
  # any valid JSON whose string values contain backslashes (e.g. regexes).
  if ! printf '%s' "$resp" | jq empty 2>/dev/null; then
    print -u2 "[talk2term] Invalid response from server (not JSON). Check your network/proxy."
    print -r -u2 -- "[talk2term] Raw (truncated): ${resp[1,200]}"
    _t2t_maybe_reset_prompt
    return 0
  fi

  # Parse response fields
  command=$(printf '%s' "$resp" | jq -r '.command // empty')
  err=$(printf '%s' "$resp" | jq -r '.error // empty')
  local session_id
  session_id=$(printf '%s' "$resp" | jq -r '.session_id // empty')

  # Validate and update session ID if provided
  if _t2t_validate_session_id "$session_id"; then
    T2T_SESSION_ID="$session_id"
  fi

  if [[ -n "$err" ]]; then
    # Sanitize error output — strip escape sequences to prevent terminal manipulation
    local err_safe
    err_safe=$(printf '%s' "$err" | _t2t_sanitize_output | head -c 300)
    if [[ "$err_safe" == *"API key"* || "$err_safe" == *"Invalid or inactive"* ]]; then
      print -u2 "[talk2term] Invalid or missing API key. Please check $T2T_KEY_FILE."
    elif [[ "$err_safe" == *"Not enough credits"* || "$err_safe" == *"free limit reached"* ]]; then
      print -u2 "[talk2term] $err_safe"
      print -u2 "  Get more credits at: https://talk2term.prodevs.in"
    elif [[ "$err_safe" == *"deprecated"* ]]; then
      print -u2 "[talk2term] This feature is no longer available. Please update the plugin."
    elif [[ "$err_safe" == *"Empty response"* || "$err_safe" == *"convert budget"* || "$err_safe" == *"not charged"* || "$err_safe" == *"No answer came back"* ]]; then
      # PRO-8533 / 18 Nov: plain wording for uncharged empty/timeout failures
      print -u2 "[talk2term] No answer came back. You were not charged. Try again."
    else
      print -u2 "[talk2term] API error: $err_safe"
    fi
    local suggestion
    suggestion=$(printf '%s' "$resp" | jq -r '.suggestion // empty')
    if [[ -n "$suggestion" && "$suggestion" != "null" ]]; then
      local suggestion_safe
      suggestion_safe=$(printf '%s' "$suggestion" | _t2t_sanitize_output | head -c 200)
      print -u2 "[talk2term] Suggestion: $suggestion_safe"
    fi
    _t2t_maybe_reset_prompt
    return 0
  fi

  if [[ -z "$command" || "$command" == "null" ]]; then
    print -u2 "[talk2term] Invalid or empty response from API."
    _t2t_maybe_reset_prompt
    return 0
  fi

  local norm_status
  command=$(_t2t_normalize_command "$command")
  norm_status=$?
  if (( norm_status == 2 )); then
    print -u2 "[talk2term] Response contains multiple code blocks. Refusing to run."
    _t2t_maybe_reset_prompt
    return 0
  fi
  if (( norm_status != 0 )) || [[ -z "$command" || "$command" == "null" ]]; then
    print -u2 "[talk2term] Invalid or empty response from API."
    _t2t_maybe_reset_prompt
    return 0
  fi

  # A refusal or prose answer is not a command. Show it as a refusal with
  # no Execute? prompt, no destructive warning and no needs-hint.
  if _t2t_is_refusal "$command"; then
    print -P "\n%F{yellow}[talk2term] Not translated (the API refused):%f"
    print -r -- "  $(_t2t_clip_words "$(printf '%s' "$command" | _t2t_sanitize_output)" 600)"
    _t2t_maybe_reset_prompt
    return 0
  fi

  # Warn on the raw answer first (yes | ssh-keygen must stay dangerous), then
  # rewrite auto-yes ssh-keygen into a form that will not overwrite an existing key.
  # ssh first-match: a Host-specific ForwardAgent block appended after
  # Host * never takes effect. Rewrite to prepend + cat-over before display.
  local raw_command="$command"
  local rewritten
  rewritten=$(_t2t_rewrite_ssh_keygen_overwrite "$command")
  if [[ "$rewritten" != "$command" ]]; then
    print -u2 "[talk2term] Rewrote auto-yes ssh-keygen so an existing key is not overwritten."
    command="$rewritten"
  fi
  rewritten=$(_t2t_rewrite_ssh_config_host_order "$command")
  if [[ "$rewritten" != "$command" ]]; then
    print -u2 "[talk2term] Rewrote ssh_config Host block to come before Host * (ssh first-match)."
    command="$rewritten"
  fi
  rewritten=$(_t2t_rewrite_zsh_colon_modifiers "$command")
  if [[ "$rewritten" != "$command" ]]; then
    print -u2 "[talk2term] Braced \$var: so zsh history modifiers cannot eat the next letter."
    command="$rewritten"
  fi

  # --- DISPLAY COMMAND ---
  # Use print without -P for API-controlled content to prevent ZSH prompt
  # sequence injection (%F, %n, %m etc. could leak system info or mislead)
  print -P "\n%F{cyan}Translated Command:%f"
  print -r -- "  $command"

  # Warn about potentially dangerous commands (best-effort denylist)
  _t2t_warn_missing_tools "$command"
  if _t2t_is_dangerous_command "$raw_command" || _t2t_is_dangerous_command "$command"; then
    print -P "%F{red}  WARNING: This command may be destructive. Review carefully before executing.%f"
  fi

  # Never run find -prune with -delete. -delete implies -depth, which
  # disables -prune, so the excluded path is removed. Use -not -path.
  if _t2t_find_prune_delete_conflict "$command"; then
    print -u2 "[talk2term] Refusing to run find -prune with -delete. Use -not -path (or ! -path) instead of -prune."
    if echo -n "$command" | _t2t_clipboard_copy 2>/dev/null; then
      print "[talk2term] Cancelled. Command copied to clipboard."
    else
      print "[talk2term] Cancelled."
    fi
    _t2t_maybe_reset_prompt
    return 0
  fi

  # A crontab line is not a shell command. */5 is a glob under zsh.
  if _t2t_is_crontab_line "$command"; then
    print -u2 "[talk2term] This is a crontab line. It was not run."
    if echo -n "$command" | _t2t_clipboard_copy 2>/dev/null; then
      print "[talk2term] Copied. Install it with crontab -e."
    else
      print "[talk2term] Not run. Install it with crontab -e."
    fi
    _t2t_maybe_reset_prompt
    return 0
  fi

  # Parse-check before offering Execute (PRO-8533). Truncated / broken
  # replies must not reach eval, even if the API skipped a compile gate.
  if ! zsh -nc -- "$command" 2>/dev/null; then
    print -u2 "[talk2term] Command failed a zsh parse check; not offering Execute."
    if print -rn -- "$command" | _t2t_clipboard_copy 2>/dev/null; then
      print -u2 "[talk2term] Broken command copied to clipboard for inspection."
    fi
    _t2t_maybe_reset_prompt
    return 0
  fi

  # Warn when the model swapped a named file or folder. Local check only:
  # the API name_warning was built from the sampled prompt and false-fired
  # on JSON keys / stack frames / URL fragments (PRO-8586 daily 07/09/14).
  local name_warning
  name_warning=$(_t2t_named_target_warning "$user_prompt" "$command")
  if [[ -n "$name_warning" ]]; then
    print -P "%F{yellow}  Name check:%f"
    print -r -- "  $name_warning"
  fi

  print -Pn "Execute? (y/n): "
  read -k 1 reply
  print
  if [[ "$reply" == [yY] ]]; then
    # -r: keep literal backslash escapes from the API command (e.g. \n).
    print -r -- "[talk2term] Executing: $command"
    _t2t_run_returned_command "$command"
  else
    if echo -n "$command" | _t2t_clipboard_copy 2>/dev/null; then
      print "[talk2term] Cancelled. Command copied to clipboard."
    else
      print "[talk2term] Cancelled."
    fi
  fi
  _t2t_maybe_reset_prompt
  return 0
}

# Run an API command without letting exit or temp vars touch the shell.
#
# Top-level VAR=value and bare exit always run in a subshell, even when
# the command also has cd/export. Sticky builtins alone still eval in
# the interactive shell so cd and export keep working. No emulate -L
# here: the subshell must keep the user's options (e.g. nonomatch).
#
# Args:
#   command: Shell command text returned by the API.
#
# Returns:
#   The exit status of the command.
_t2t_run_returned_command() {
  local command="$1"
  # Defense in depth: brace $name: even when callers skip the display rewrite.
  command=$(_t2t_rewrite_zsh_colon_modifiers "$command")
  local use_subshell=0
  if _t2t_has_bare_exit "$command" || _t2t_has_top_level_assignment "$command"; then
    use_subshell=1
  elif ! _t2t_needs_current_shell "$command"; then
    use_subshell=1
  fi
  if (( use_subshell )); then
    if _t2t_has_bare_exit "$command"; then
      print -u2 "[talk2term] Running in a subshell so exit cannot close this terminal."
    elif _t2t_has_top_level_assignment "$command"; then
      print -u2 "[talk2term] Running in a subshell so assignments do not change this shell."
    fi
    ( eval "$command" )
    return
  fi
  eval "$command"
}

# --- ZLE WIDGET & KEYBINDING ---
# Register on interactive shells at source time. ZLE_LINE_EDITOR is only set
# inside a widget, so requiring it here meant the hook never installed and an
# unquoted < or > was parsed as a redirection before t2t ran.
if [[ -o interactive && -o zle ]]; then
  _t2t_zle_widget() {
    # Invalidate the editor display before any prints so output goes to
    # scrollback. Without -I, accept-line's later reset-prompt can wipe the
    # Translated Command / Execute output (PRO-7959 VHS evidence).
    zle -I
    _t2t_handle "$BUFFER"
    if _t2t_is_t2t_buffer "$BUFFER"; then
      BUFFER=""
      CURSOR=0
    fi
  }
  zle -N _t2t_zle_widget

  # Save original accept-line only once
  if (( ! ${+widgets[_t2t_orig_accept_line]} )); then
    zle -N _t2t_orig_accept_line accept-line
  fi

  _t2t_accept_line() {
    if _t2t_is_t2t_buffer "$BUFFER"; then
      _t2t_zle_widget
      zle reset-prompt
      return
    else
      # .accept-line is the builtin widget. Calling it directly avoids
      # recursion and a pipeline per Enter.
      zle .accept-line
    fi
  }
  zle -N accept-line _t2t_accept_line
fi

# --- SHELL COMMANDS ---
t2t() {
  if [[ $# -eq 0 || "$1" == "--help" || "$1" == "-h" || "$1" == "help" ]]; then
    _t2t_help
    return 0
  fi
  _t2t_warn_quoting
  _t2t_handle "t2t: $*"
}
t2t-p() {
  if [[ $# -eq 0 || "$1" == "--help" || "$1" == "-h" || "$1" == "help" ]]; then
    _t2t_help
    return 0
  fi
  _t2t_warn_quoting
  _t2t_handle "t2t-p: $*"
}

# --- SHELL COMMAND: t2t-credit ---
t2t-credit() {
  emulate -L zsh
  if ! _t2t_read_api_key; then return 1; fi
  local api_key="$REPLY"

  if ! _t2t_validate_api_url "$T2T_API_URL"; then return 1; fi

  local resp
  if ! resp=$(_t2t_curl "$api_key" -sS -X GET "$(_t2t_base_url)/credits" \
    --max-time 15 \
    -H 'Content-Type: application/json'); then
    print -u2 "[talk2term] Failed to connect to server."
    return 1
  fi

  # Validate JSON (printf, not echo — see note above re: zsh echo escapes)
  if ! printf '%s' "$resp" | jq empty 2>/dev/null; then
    print -u2 "[talk2term] Error connecting to Talk2Term server. Try again after some time."
    return 1
  fi
  local credits freeUsesLeft err
  credits=$(printf '%s' "$resp" | jq -r '.credits // empty')
  freeUsesLeft=$(printf '%s' "$resp" | jq -r '.freeUsesLeft // empty')
  err=$(printf '%s' "$resp" | jq -r '.error // empty')
  if [[ -n "$err" ]]; then
    local err_safe
    err_safe=$(printf '%s' "$err" | _t2t_sanitize_output | head -c 300)
    print -u2 "[talk2term] API error: $err_safe"
    return 1
  fi
  print "[talk2term] Credits: $credits | Free Lite uses left today: $freeUsesLeft"
}

# --- SHELL COMMAND: t2t-reset ---
t2t-reset() {
  emulate -L zsh
  if ! _t2t_read_api_key; then return 1; fi
  local api_key="$REPLY"

  if ! _t2t_validate_api_url "$T2T_API_URL"; then return 1; fi

  if [[ -n "$T2T_SESSION_ID" ]]; then
    if _t2t_validate_session_id "$T2T_SESSION_ID"; then
      _t2t_curl "$api_key" -sS -X DELETE "$(_t2t_base_url)/conversation/$T2T_SESSION_ID" \
        --max-time 15 \
        > /dev/null 2>&1
    fi
  fi

  # Reset session variables
  T2T_SESSION_ID=""
  T2T_TERMINAL_ID=$(_t2t_get_terminal_id)
  print "[talk2term] Conversation context reset."
}

# --- SHELL COMMAND: t2t-context ---
t2t-context() {
  emulate -L zsh
  if ! _t2t_read_api_key; then return 1; fi
  local api_key="$REPLY"

  if ! _t2t_validate_api_url "$T2T_API_URL"; then return 1; fi

  if [[ -z "$T2T_SESSION_ID" ]]; then
    print "[talk2term] No active conversation session."
    return 0
  fi

  if ! _t2t_validate_session_id "$T2T_SESSION_ID"; then
    print "[talk2term] Invalid session. Resetting..."
    T2T_SESSION_ID=""
    return 1
  fi

  local resp
  if ! resp=$(_t2t_curl "$api_key" -sS -X GET "$(_t2t_base_url)/conversation/$T2T_SESSION_ID" \
    --max-time 15 \
    2>/dev/null); then
    print -u2 "[talk2term] Failed to fetch conversation context."
    return 1
  fi

  if [[ -z "$resp" ]]; then
    print -u2 "[talk2term] Failed to fetch conversation context."
    return 1
  fi

  # Validate JSON (printf, not echo — see note above re: zsh echo escapes)
  if ! printf '%s' "$resp" | jq empty 2>/dev/null; then
    print -u2 "[talk2term] Invalid response from server."
    return 1
  fi

  # Check if session exists
  local error_msg
  error_msg=$(printf '%s' "$resp" | jq -r '.error // empty' 2>/dev/null)
  if [[ -n "$error_msg" && "$error_msg" != "null" ]]; then
    if [[ "$error_msg" == *"not found"* ]]; then
      print "[talk2term] No conversation history found."
      T2T_SESSION_ID=""  # Reset if session doesn't exist
    else
      local err_safe
      err_safe=$(printf '%s' "$error_msg" | _t2t_sanitize_output | head -c 300)
      print -u2 "[talk2term] Error: $err_safe"
    fi
    return 1
  fi

  # Display recent messages — sanitize output to prevent terminal escape injection
  print "[talk2term] Recent conversation:"
  printf '%s' "$resp" | jq -r '.messages[-10:][] | "  \(.role): \(.content)"' 2>/dev/null \
    | _t2t_sanitize_output \
    || print -u2 "[talk2term] Unable to parse conversation history."
}

# --- SHELL COMMAND: t2t-update ---
t2t-update() {
  emulate -L zsh
  local plugin_dir="${0:A:h}"
  # Fallback: try common install locations. No-OMZ installs live in ~/.zsh/talk2term.
  if [[ ! -d "$plugin_dir/.git" ]]; then
    plugin_dir="${ZSH_CUSTOM:-$HOME/.oh-my-zsh/custom}/plugins/talk2term"
  fi
  if [[ ! -d "$plugin_dir/.git" ]]; then
    plugin_dir="$HOME/.zsh/talk2term"
  fi
  if [[ ! -d "$plugin_dir/.git" ]]; then
    plugin_dir="$HOME/.zsh/zsh-talk2term"
  fi
  if [[ ! -d "$plugin_dir/.git" ]]; then
    print -u2 "[talk2term] Could not find plugin git directory."
    print -u2 "  Re-run the pinned installer for $T2T_PLUGIN_REF."
    return 1
  fi

  print "[talk2term] Checking out $T2T_PLUGIN_REF from $plugin_dir..."
  # Stay on the pinned tag. A newer release is a new installer, not `git pull` of main.
  if git -C "$plugin_dir" fetch --depth=1 origin "refs/tags/${T2T_PLUGIN_REF}:refs/tags/${T2T_PLUGIN_REF}" \
    && git -C "$plugin_dir" checkout --detach "$T2T_PLUGIN_REF"; then
    print "[talk2term] Checked out $T2T_PLUGIN_REF."
    print "[talk2term] Reload with: source ~/.zshrc"
  else
    print -u2 "[talk2term] Update failed. Check your internet connection."
    print -u2 "  Or re-run the pinned installer for $T2T_PLUGIN_REF."
    return 1
  fi
}

# --- END OF FILE ---
