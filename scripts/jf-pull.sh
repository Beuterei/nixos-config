#!/usr/bin/env bash
# jf-pull: copy movies and series from another Jellyfin server into the local
# library on the ZFS pool, one after another. Signs in with Quick Connect, so it
# works when the other server uses SSO/OIDC and you have no Jellyfin password.
set -euo pipefail

MEDIA_ROOT=${MEDIA_ROOT:-/mnemosyne/k8s/jellyfin/jellyfin-media}
LOCAL_URL=${JF_LOCAL_URL:-https://media.luisbeu.de}
CONF_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/jf-pull
CLIENT=jf-pull
VERSION=1.1
US=$'\x1f' # field separator that keeps empty fields, unlike a tab

usage() {
  cat >&2 <<EOF
Usage: jf-pull [-n] [-s SEASON] <remote-url> <title>...
       jf-pull [-n] [-s SEASON] -q <queue-file> <remote-url>

Downloads the original files (no transcode) into
  $MEDIA_ROOT/movies/<Name (Year)>/
  $MEDIA_ROOT/shows/<Name (Year)>/Season NN/
Safe to rerun after anything fails or is interrupted: finished files are
skipped, partial ones (.part) resume, and each file is checked against the size
the server reports. Failed downloads are retried 5 times before giving up.

A title is search text or an item id. Forms that help when names clash:
  "Dune (2021)"     only matches that year
  "Severance@s2"    only season 2 of a series (@s0 = specials)

With several titles, the questions about ambiguous titles come first, then
everything downloads in order without asking.

With -q, titles come from a file, one per line (# starts a comment). You can
add lines while it runs; they are picked up after the current title. Finished
titles are written to <queue-file>.done and skipped on later runs.

  -q FILE     work through a queue file
  -s SEASON   series only: download just this season, for titles without @sN
  -n          dry run: show what would be downloaded
  -h          this help

Environment:
  JF_TOKEN        use this token for the remote server instead of Quick Connect
  JF_LOCAL_TOKEN  API key of your own server; if set, a library scan starts at the end
  JF_LOCAL_URL    your own server (default $LOCAL_URL)
  MEDIA_ROOT      library root (default $MEDIA_ROOT)

The remote token is cached in $CONF_DIR/. Delete it to sign in again.
EOF
  exit "${1:-0}"
}

die() { printf 'jf-pull: %s\n' "$*" >&2; exit 1; }
say() { printf '%s\n' "$*" >&2; }
human() { numfmt --to=iec --suffix=B "$1"; }

# --- arguments -------------------------------------------------------------
season='' dry=0 queue='' args=()
while (($#)); do
  case $1 in
    -s) [[ ${2:-} =~ ^[0-9]+$ ]] || die "-s needs a season number"; season=$((10#$2)); shift 2 ;;
    -q) [[ -n ${2:-} ]] || die "-q needs a file"; queue=$2; shift 2 ;;
    -n) dry=1; shift ;;
    -h|--help) usage ;;
    --) shift; args+=("$@"); break ;;
    -*) die "unknown option $1 (see -h)" ;;
    *) args+=("$1"); shift ;;
  esac
done
if [[ -n $queue ]]; then
  ((${#args[@]} == 1)) || usage 1
  [[ -f $queue ]] || die "queue file $queue does not exist"
else
  ((${#args[@]} >= 2)) || usage 1
fi
REMOTE=${args[0]%/}
titles=("${args[@]:1}")
[[ $REMOTE =~ ^https?:// ]] || REMOTE=https://$REMOTE

# --- client identity and token cache ----------------------------------------
mkdir -p "$CONF_DIR" && chmod 700 "$CONF_DIR"
[[ -s $CONF_DIR/device-id ]] || cat /proc/sys/kernel/random/uuid >"$CONF_DIR/device-id"
DEVICE_ID=$(<"$CONF_DIR/device-id")
TOKEN_FILE=$CONF_DIR/$(sed -E 's#^[a-z]+://##; s#[^A-Za-z0-9.-]#_#g' <<<"$REMOTE").token
TOKEN=${JF_TOKEN:-}
if [[ -z $TOKEN && -s $TOKEN_FILE ]]; then TOKEN=$(<"$TOKEN_FILE"); fi

auth() {
  local h="MediaBrowser Client=\"$CLIENT\", Device=\"$(hostname)\", DeviceId=\"$DEVICE_ID\", Version=\"$VERSION\""
  if [[ -n $TOKEN ]]; then h+=", Token=\"$TOKEN\""; fi
  printf '%s' "$h"
}

api() { # api METHOD PATH [JSON-BODY]
  local opts=(-fsS --max-time 60 --retry 3 --retry-delay 5 -X "$1" -H "Authorization: $(auth)" -H 'Accept: application/json')
  if [[ -n ${3:-} ]]; then opts+=(-H 'Content-Type: application/json' --data "$3"); fi
  curl "${opts[@]}" "$REMOTE$2"
}

uri() { jq -rn --arg s "$1" '$s|@uri'; }

login() {
  TOKEN=''
  local enabled init secret code
  enabled=$(api GET /QuickConnect/Enabled) || die "cannot reach Jellyfin at $REMOTE"
  [[ $enabled == true ]] ||
    die "Quick Connect is off on $REMOTE. Ask its admin to turn it on, or pass a token in JF_TOKEN."
  init=$(api POST /QuickConnect/Initiate 2>/dev/null) || init=$(api GET /QuickConnect/Initiate)
  secret=$(jq -r .Secret <<<"$init")
  code=$(jq -r .Code <<<"$init")
  say ""
  say "Sign in: open $REMOTE in your browser (log in with SSO),"
  say "then user menu → Quick Connect, and enter the code:   $code"
  say ""
  printf 'Waiting for approval' >&2
  for _ in $(seq 100); do # about 5 minutes
    sleep 3
    if [[ $(api GET "/QuickConnect/Connect?secret=$(uri "$secret")" | jq -r .Authenticated) == true ]]; then
      TOKEN=$(api POST /Users/AuthenticateWithQuickConnect "$(jq -nc --arg s "$secret" '{Secret: $s}')" | jq -r .AccessToken)
      [[ -n $TOKEN && $TOKEN != null ]] || die "Quick Connect was approved, but no token came back"
      (umask 077 && printf '%s' "$TOKEN" >"$TOKEN_FILE")
      say " approved."
      return
    fi
    printf '.' >&2
  done
  say ""
  die "the code was not approved in time"
}

# --- find a title -------------------------------------------------------------
# resolve TITLE: prints "id US type US name US year US season", or returns 1.
# Asks on the terminal when the title matches more than one movie or series.
resolve() {
  local q=$1 s=$season want_year='' found label c t n y
  local choices=() labels=()
  if [[ $q =~ ^(.*[^[:space:]])[[:space:]]*@[sS]([0-9]+)$ ]]; then
    q=${BASH_REMATCH[1]} s=$((10#${BASH_REMATCH[2]}))
  fi
  if [[ $q =~ ^[0-9a-fA-F]{32}$|^[0-9a-fA-F-]{36}$ ]]; then
    found=$(api GET "/Items?userId=$USER_ID&ids=$q")
  else
    if [[ $q =~ ^(.*[^[:space:]])[[:space:]]+\(([0-9]{4})\)$ ]]; then
      q=${BASH_REMATCH[1]} want_year=${BASH_REMATCH[2]}
    fi
    found=$(api GET "/Items?userId=$USER_ID&Recursive=true&IncludeItemTypes=Movie,Series&Limit=30&searchTerm=$(uri "$q")")
  fi
  # Keep movies and series of the wanted year; one exact title match wins.
  mapfile -t choices < <(jq -r --arg q "$q" --arg year "$want_year" '
    [.Items[] | select(.Type == "Movie" or .Type == "Series")
     | select($year == "" or ((.ProductionYear // 0) | tostring) == $year)]
    | (map(select((.Name | ascii_downcase) == ($q | ascii_downcase)))) as $exact
    | (if ($exact | length) == 1 then $exact else . end)
    | .[] | [.Id, .Type, .Name, (.ProductionYear // "" | tostring)] | join("\u001f")' <<<"$found")

  if ((${#choices[@]} == 0)); then
    say "  nothing found for '$1'"
    return 1
  fi
  if ((${#choices[@]} > 1)); then
    if ! (exec </dev/tty) 2>/dev/null; then
      say "  '$1' matches ${#choices[@]} titles; add the year, like \"Name (2021)\""
      return 1
    fi
    for c in "${choices[@]}"; do
      IFS=$US read -r _ t n y <<<"$c"
      labels+=("$n${y:+ ($y)}  [$t]")
    done
    say "'$1' matches several titles:"
    PS3='Number: '
    select label in "${labels[@]}"; do [[ -n ${label:-} ]] && break; done </dev/tty
    if [[ -z ${label:-} ]]; then say "  nothing picked"; return 1; fi
    choices=("${choices[REPLY - 1]}")
  fi
  printf '%s%s%s\n' "${choices[0]}" "$US" "$s"
}

# --- download one movie or series --------------------------------------------
JQ_LIB='
def clean: gsub("[/\\\\:*?\"<>|]"; "_") | sub("^[. ]+"; "") | sub("[. ]+$"; "");
def ext: (.MediaSources[0].Container // "mkv") | split(",")[0];
def srcname: (.Path // "") | sub(".*[/\\\\]"; "");
def pad: if . < 10 then "0\(.)" else tostring end;
'
DOWNLOADED=0

# pull ID TYPE NAME YEAR SEASON: returns 1 if anything failed.
pull() {
  local id=$1 type=$2 name=$3 year=$4 s=$5
  local folder base items line item dir file size rel mark dest avail
  local total=0 todo=0 i=0 bad=0 plan=()
  local fields=Path,MediaSources
  folder=$(jq -rn --arg n "$name" --arg y "$year" "$JQ_LIB"' "\($n)\(if $y != "" then " (\($y))" else "" end)" | clean')

  # One line per file: item id, folder, file name, size.
  if [[ $type == Movie ]]; then
    base=$MEDIA_ROOT/movies/$folder
    if [[ -n $s ]]; then say "  ($name is a movie, so the season is ignored)"; s=''; fi
    items=$(api GET "/Items?userId=$USER_ID&ids=$id&Fields=$fields") || items='{}'
    mapfile -t plan < <(jq -r --arg dir "$base" --arg folder "$folder" "$JQ_LIB"'
      .Items[] | select(.LocationType != "Virtual")
      | [.Id, $dir, (((srcname | select(. != "")) // "\($folder).\(ext)") | clean),
         (.MediaSources[0].Size // 0)] | @tsv' <<<"$items")
  else
    base=$MEDIA_ROOT/shows/$folder
    items=$(api GET "/Shows/$id/Episodes?userId=$USER_ID&Fields=$fields${s:+&season=$s}") || items='{}'
    mapfile -t plan < <(jq -r --arg dir "$base" --arg show "$name" "$JQ_LIB"'
      .Items[] | select(.LocationType != "Virtual")
      | (.ParentIndexNumber // 0 | pad) as $s | (.IndexNumber // 0 | pad) as $e
      | [.Id, "\($dir)/Season \($s)",
         (((srcname | select(. != "")) // "\($show) S\($s)E\($e) - \(.Name).\(ext)") | clean),
         (.MediaSources[0].Size // 0)] | @tsv' <<<"$items")
  fi

  say "==> $name${year:+ ($year)} [$type]${s:+ season $s}"
  if ((${#plan[@]} == 0)); then
    say "  no downloadable files"
    return 1
  fi
  for line in "${plan[@]}"; do
    IFS=$'\t' read -r _ dir file size <<<"$line"
    if [[ ! -f $dir/$file ]]; then # count what is still missing, minus partial downloads
      total=$((total + size - $(fsize "$dir/$file.part"))); todo=$((todo + 1))
    fi
  done
  ((total > 0)) || total=0
  say "    ${#plan[@]} file(s), $todo to download, $(human "$total") → $base"

  if ((dry)); then
    for line in "${plan[@]}"; do
      IFS=$'\t' read -r _ dir file size <<<"$line"
      if [[ -f $dir/$file ]]; then mark=have; else mark=get; fi
      rel=${dir#"$base"} rel=${rel#/}
      printf '    %-4s %8s  %s\n' "$mark" "$(human "$size")" "${rel:+$rel/}$file" >&2
    done
    return 0
  fi

  mkdir -p "$base"
  avail=$(df --output=avail -B1 "$base" | tail -n1)
  if ((total >= avail)); then
    say "  not enough space: need $(human "$total"), $(human "$avail") free"
    return 1
  fi

  for line in "${plan[@]}"; do
    IFS=$'\t' read -r item dir file size <<<"$line"
    i=$((i + 1))
    dest=$dir/$file
    if [[ -f $dest ]]; then
      say "  [$i/${#plan[@]}] have $file"
      continue
    fi
    say "  [$i/${#plan[@]}] $file ($(human "$size"))"
    mkdir -p "$dir"
    if fetch "$item" "$dest" "$size"; then
      DOWNLOADED=1
    else
      say "    giving up on this file for now; run again to resume it"
      bad=1
    fi
  done
  return "$bad"
}

fsize() { stat -c %s -- "$1" 2>/dev/null || echo 0; }

# fetch ITEM DEST SIZE: download into DEST.part, resuming whatever is already
# there, and move it to DEST only once it has the size the server reported.
# Tries 5 times; a stalled connection (under 1 KiB/s for 2 min) counts as a failure.
fetch() {
  local item=$1 dest=$2 size=$3 part=$2.part have code rc attempt
  local dl=(curl -fL --progress-bar --connect-timeout 30 --speed-limit 1024 --speed-time 120
            -w '%{http_code}' -H "Authorization: $(auth)" -o "$part" "$REMOTE/Items/$item/Download")
  for attempt in 1 2 3 4 5; do
    have=$(fsize "$part")
    if ((size > 0 && have == size)); then # finished earlier, but was not moved into place
      mv -- "$part" "$dest"
      return 0
    fi
    if ((size > 0 && have > size)); then # bigger than the source: not ours to resume
      rm -f -- "$part"
      have=0
    fi
    if ((attempt > 1)); then say "    attempt $attempt/5, from $(human "$have")"; fi
    if ((have > 0)); then
      code=$("${dl[@]}" -C -) && rc=0 || rc=$?
    else
      code=$("${dl[@]}") && rc=0 || rc=$?
    fi
    if ((rc == 0)); then
      have=$(fsize "$part")
      if ((size == 0 || have == size)); then
        mv -- "$part" "$dest"
        return 0
      fi
      say "    the transfer ended early: $(human "$have") of $(human "$size")"
    elif ((rc == 33)) || [[ $code == 416 ]]; then
      say "    the server cannot resume this file; starting it over"
      rm -f -- "$part"
      continue
    elif [[ $code == 401 || $code == 403 ]]; then
      say "    the server refused the download (HTTP $code); the next run signs in again if needed"
      return 1
    elif [[ $code == 404 ]]; then
      say "    the file is gone from the server (HTTP 404)"
      return 1
    else
      say "    download failed (curl exit $rc${code:+, HTTP $code})"
    fi
    if ((attempt < 5)); then sleep $((attempt * 15)); fi
  done
  return 1
}

# --- queue file ---------------------------------------------------------------
# next_entry: sets $entry to the first line of the queue file that is not a
# comment, not in the .done file and not tried yet in this run. Reads the file
# again every time, so lines added while it runs are picked up.
declare -A seen=()
next_entry() {
  local line
  while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    line=${line#"${line%%[![:space:]]*}"}
    line=${line%"${line##*[![:space:]]}"}
    [[ -z $line || $line == \#* || -n ${seen[$line]:-} ]] && continue
    grep -Fxq -- "$line" "$queue.done" 2>/dev/null && continue
    entry=$line
    return 0
  done <"$queue"
  return 1
}

# --- one run at a time ----------------------------------------------------------
# Two runs would write into the same .part files.
if ((!dry)); then
  exec 9>"$CONF_DIR/lock"
  flock -n 9 || die "another jf-pull is already running; add titles to its queue file instead"
fi
trap 'say ""; say "Interrupted. Run the same command again to continue where it stopped."; exit 130' INT TERM

# --- sign in ----------------------------------------------------------------
if [[ -z $TOKEN ]] || ! me=$(api GET /Users/Me 2>/dev/null); then
  login
  me=$(api GET /Users/Me)
fi
USER_ID=$(jq -r .Id <<<"$me")
say "Signed in to $REMOTE as $(jq -r .Name <<<"$me")"
jq -e '.Policy.EnableContentDownloading != false' <<<"$me" >/dev/null ||
  die "your account on $REMOTE is not allowed to download media (ask its admin to enable \"Allow media downloading\")"

# --- work through the titles -------------------------------------------------
failed=()
if [[ -n $queue ]]; then
  while next_entry; do
    seen[$entry]=1
    say ""
    say "--- $entry"
    if r=$(resolve "$entry") && IFS=$US read -r id type name year s <<<"$r" &&
      pull "$id" "$type" "$name" "$year" "$s"; then
      if ((!dry)); then printf '%s\n' "$entry" >>"$queue.done"; fi
    else
      failed+=("$entry")
    fi
  done
else
  # Look everything up first, so all questions come before the long downloads.
  resolved=()
  for t in "${titles[@]}"; do
    if r=$(resolve "$t"); then resolved+=("$r"); else failed+=("$t"); fi
  done
  if ((${#resolved[@]} > 1)); then
    say ""
    say "Queue:"
    for r in "${resolved[@]}"; do
      IFS=$US read -r _ type name year s <<<"$r"
      say "  $name${year:+ ($year)} [$type]${s:+ season $s}"
    done
  fi
  for r in "${resolved[@]}"; do
    IFS=$US read -r id type name year s <<<"$r"
    say ""
    # Failed titles are kept in a form that finds the same item again.
    pull "$id" "$type" "$name" "$year" "$s" || failed+=("$name${year:+ ($year)}${s:+@s$s}")
  done
fi

# --- finish -----------------------------------------------------------------
say ""
if ((DOWNLOADED)); then
  if [[ -n ${JF_LOCAL_TOKEN:-} ]]; then
    curl -fsS -X POST -H "Authorization: MediaBrowser Token=\"$JF_LOCAL_TOKEN\"" "$LOCAL_URL/Library/Refresh" &&
      say "Started a library scan on $LOCAL_URL" || say "Could not start a library scan on $LOCAL_URL"
  else
    say "Scan the library in your Jellyfin (Dashboard → Libraries → Scan All Libraries) to see the new files."
  fi
fi
if ((${#failed[@]})); then
  say "Not finished:"
  printf '  %s\n' "${failed[@]}" >&2
  say ""
  if [[ -n $queue ]]; then
    say "Run the same command again: finished titles are skipped, partial files resume."
  else
    say "To retry just these (partial files resume):"
    say "  jf-pull$(printf ' %q' "$REMOTE" "${failed[@]}")"
  fi
  exit 1
fi
say "Done."
