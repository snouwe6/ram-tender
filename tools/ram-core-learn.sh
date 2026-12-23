# Writes the list of program files that starting up needs, for `ram-core`.
#   ram-core-learn FOLDER   (the recordings of ram-recorder)
# One line a file: its step and its path. A file counts if the last start opened it,
# or two of the last five did. Whether it had to be read doesn't matter: once the core
# works, nothing has to be. The steps:
#   0      opened before the recorder was there (ram-core notes them, in the initrd)
#   1-99   until you log in, 4 s each. The log knows when that was; if it doesn't,
#          the login screen is there when nothing new is opened for 6 s. No program
#          is named.
#   100-   after that
# With FAVORITES="app other-app" it lists what those apps open instead, whenever that
# is, from the last recording each was properly used in (at least half as many files
# as in the fullest of the last five); not what is on the core's own list
# (MAIN) already. An app counts by the names of its programs.
logs=${1:-/var/log/ram} store=${STORE:-/nix/store} limit=${LIMIT_MB:-1024}
early=${EARLY:-/run/ram-core-early} old=${OLD:-/var/lib/ram-core/list}

# The newest recording of each of the last five starts, newest first.
mapfile -t files < <(find "$logs" -name 'files-*.tsv' -printf '%T@ %p\n' 2>/dev/null | sort -rn | cut -d' ' -f2- |
  awk '{boot=$0; sub(/.*-/,"",boot); if (!(boot in seen)) {seen[boot]=1; print}}' | head -5)
[ ${#files[@]} -gt 0 ] || exit 0

# After an update a file lives somewhere else: name without its hash and version -> new place.
closure=${CLOSURE-$(nix-store -qR /run/current-system 2>/dev/null || true)}

# From when on did the recorder see for itself? What was noted after that is known already.
there=$(awk -F'\t' '!/^#/ && (from=="" || $7+0<from) {from=$7+0} END {print from+0}' "${files[0]}")

# When did somebody log in, in seconds after that start? (LOGINS: a table, for tests)
login() {
  if [ -n "${LOGINS:-}" ]; then awk -v b="$1" '$1==b {print int($2); exit}' "$LOGINS"; return; fi
  local id
  id=$(journalctl --list-boots --no-pager -o json 2>/dev/null | grep -oE "\"boot_id\":\"$1[0-9a-f]*" | cut -d'"' -f4) || return 0
  [ -n "$id" ] || return 0
  journalctl -b "$id" -u systemd-logind -o short-monotonic --no-pager 2>/dev/null |
    awk "/class 'user'/"' {gsub(/[][]/,""); print int($1); exit}'
}

favorites() {
  mapfile -t files < <(find "$logs" -name 'files-*.tsv' -printf '%T@ %p\n' | sort -rn | cut -d' ' -f2-)
  local n=0 app last main=${MAIN:-/var/lib/ram-core/list}
  [ -e "$main" ] || main=/dev/null
  for app in $FAVORITES; do
    n=$((n + 1))
    last=$(for file in "${files[@]}"; do
      awk -F'\t' -v store="$store/" -v app="$app" '
        !/^#/ && index($8,store)==1 && index(tolower($1),tolower(app)) && !here[$8]++ {n++}
        END {if (n) print n "\t" FILENAME}' "$file"
    done | awk -F'\t' 'NR>5 {next} {n[NR]=$1; name[NR]=$2; if ($1>most) most=$1}
      END {for (i=1;i<=NR && i<=5;i++) if (n[i]*2>=most) {print name[i]; exit}}')
    [ -n "$last" ] || continue
    awk -F'\t' -v store="$store/" -v app="$app" -v n="$n" '
      FILENAME==ARGV[1] {known[$2]=1; next}
      /^#/ || index($8,store)!=1 || !index(tolower($1),tolower(app)) {next}
      !($8 in known) && !here[$8]++ {print n "\t" $5 "\t" $8}' "$main" "$last"
  done
}

startup() {
  { if [ -s "$early" ]; then awk -F'\t' -v there="$there" '$1<there && NF==2 {print $2}' "$early"; elif [ -e "$old" ]; then awk -F'\t' '$1==0 {print $2}' "$old"; fi; } |
    while read -r path; do
      if [ -f "$path" ]; then printf '0\t%d\t%s\n' $(($(stat -Lc %s "$path") / 1024)) "$path"; fi
    done

  for i in "${!files[@]}"; do # start, when, KB, path; in the order they were first opened
    boot=${files[$i]##*-}
    awk -F'\t' -v store="$store/" -v start="$i" -v login="$(login "${boot%.tsv}")" '
      /^#/ || $4+0==0 || index($8,store)!=1 {next}
      $1 ~ /^(vmtouch|ram-core|nix|systemd-repart)/ {next} # they read on behalf of nobody
      {print start "\t" $7 "\t" $5 "\t" $8 "\t" login}' "${files[$i]}" | sort -t$'\t' -k2,2n
  done | awk -F'\t' '
      $1!=start || NR==1 {start=$1; before=$2; from=$2; late=0; split("",here)}
      {if ($5!="" ? $2>=$5 : $2-before>=6) late=1; before=$2}
      here[$4]++ {next}
      {starts[$4]++; if (start==0) last[$4]=1
       if (!($4 in step)) {kb[$4]=$3; n=1+int(($2-from)/4); step[$4]=late ? 100+n : n>99 ? 99 : n}}
      END {for (f in starts) if (last[f] || starts[f]>1) printf "%d\t%d\t%s\n", step[f], kb[f], f}' |
    sort -t$'\t' -k1,1n -k3,3
}

if [ -n "${FAVORITES:-}" ]; then favorites; else startup; fi | awk -F'\t' -v store="$store/" -v closure="$closure" -v limit=$((limit * 1024)) '
  # The name without its version: from the first part that starts with a digit on, every
  # part with a digit in it goes (0.2.53-nightly.10, 0-unstable-2026-12-01); -lib stays.
  function key(name,   part,n,i,version,out) {
    n=split(name,part,"-")
    for (i=2;i<=n;i++) {if (part[i] ~ /^[0-9]/) version=1; if (!version || part[i] !~ /[0-9]/) out=out "-" part[i]}
    return out
  }
  BEGIN {n=split(closure,all,"\n"); for (i=1;i<=n;i++) {name=all[i]; sub(/.*\//,"",name); now[key(name)]=all[i]; here[all[i]]=1}}
  {
    path=$3; rest=substr(path,length(store)+1); top=rest; sub(/\/.*/,"",top)
    if (closure!="" && !((store top) in here) && key(top) in now) {
      newer=now[key(top)] substr(rest,length(top)+1)
      if ((getline line < newer)>=0) path=newer # only if it really has that file
      close(newer)
    }
    if (done[path]++ || used+$2>limit) next
    if ((getline line < path)<0) next # gone
    close(path); used+=$2; print $1 "\t" path
  }'
