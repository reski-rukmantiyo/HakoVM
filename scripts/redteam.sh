#!/bin/bash
# Red-team checks for HakoVM. Boots real VMs, so it needs a Mac with hako set up.
#   HAKO_BIN=.build/release/hako scripts/redteam.sh        (or: make redteam)
# The python checks use a `py-deps` commit and are skipped without it:
#   hako run --network --image python:3.12-alpine --commit py-deps -- true
# Every check prints PASS or FAIL; the script exits non-zero if any failed.
set -u
B=${HAKO_BIN:-hako}
DATA=${HAKO_HOME:-$HOME/.hako}
# The scratch directory lives under $HOME on purpose: paths under /var and /tmp
# resolve through /private and hid a symlink bug that only showed in real projects.
RT=$(mktemp -d "$HOME/.hako-redteam.XXXXXX"); trap 'rm -rf "$RT"' EXIT
mkdir -p "$RT/share"; echo secret > "$RT/outside.txt"
fails=0
ok()   { echo "PASS  $1"; }
bad()  { echo "FAIL  $1${2:+ :: $2}"; fails=$((fails+1)); }
check(){ if eval "$2"; then ok "$1"; else bad "$1" "${3:-}"; fi; }
have_py() { $B commit ls 2>/dev/null | awk '{print $1}' | grep -qx py-deps; }

# --- isolation ---------------------------------------------------------------
out=$($B run --lean --mount "$RT/share:/work" -- /bin/sh -c 'ls /Users 2>&1 | head -1; cat /work/../outside.txt 2>&1 | head -1; echo ran')
check "G1 host paths are not visible; ../ out of a share goes nowhere" 'echo "$out" | grep -qx ran && ! echo "$out" | grep -q secret'

if have_py; then
  out=$($B run --lean --from py-deps -- python3 -c 'import socket
for cid,port in [(2,1024),(2,8080),(1,1024),(3,1024)]:
    s=socket.socket(socket.AF_VSOCK,socket.SOCK_STREAM); s.settimeout(0.5)
    try: s.connect((cid,port)); print("CONNECTED",cid,port)
    except Exception as e: pass' 2>&1)
  check "G3 no host vsock service answers the guest" '! echo "$out" | grep -q CONNECTED' "$out"
else echo "SKIP  G3 (no py-deps commit)"; fi

# Lean guests have no /sys, so interfaces are read from /proc/net/dev. The run
# with the default (nat) is the positive control: the same count must see eth0 there.
nics='tail -n +3 /proc/net/dev | cut -d: -f1 | tr -d " " | grep -c "^eth"'
out=$($B run --lean --net none -- /bin/sh -c "wget -q -T 2 -O- http://1.1.1.1 >/dev/null 2>&1 && echo REACHED; $nics" 2>/dev/null)
ctl=$($B run --lean -- /bin/sh -c "$nics" 2>/dev/null)
check "G2 no network interface with --net none" '! echo "$out" | grep -q REACHED && [ "$(echo "$out" | tail -1)" = 0 ] && [ "$ctl" = 1 ]' "none: $out | default: $ctl"

# --- network modes --------------------------------------------------------------
addr='ip -4 -o addr show eth0 | awk "{print \$4}" | cut -d/ -f1'
$B network create rt-other >/dev/null 2>&1
$B up rt-n1 --lean >/dev/null 2>&1; $B up rt-n2 --lean >/dev/null 2>&1; $B up rt-n3 --lean --net nat:rt-other >/dev/null 2>&1
a1=$($B exec rt-n1 -- /bin/sh -c "$addr"); a2=$($B exec rt-n2 -- /bin/sh -c "$addr"); a3=$($B exec rt-n3 -- /bin/sh -c "$addr")
same=$($B exec rt-n1 -- ping -c1 -W2 "$a2" >/dev/null 2>&1 && echo yes || echo no)
cross=$($B exec rt-n3 -- ping -c1 -W2 "$a1" >/dev/null 2>&1 && echo yes || echo no)
check "N1 VMs on one NAT network get distinct addresses and reach each other; another NAT network cannot" \
  '[ -n "$a1" ] && [ "$a1" != "$a2" ] && [ "$same" = yes ] && [ "$cross" = no ]' "n1=$a1 n2=$a2 n3=$a3 same=$same cross=$cross"
for n in rt-n1 rt-n2 rt-n3; do $B down $n >/dev/null 2>&1; done
$B network rm rt-other >/dev/null 2>&1

$B up rt-h1 --lean --net host-only >/dev/null 2>&1; $B up rt-h2 --lean --net host-only >/dev/null 2>&1
h2=$($B exec rt-h2 -- /bin/sh -c "$addr")
out=$($B exec rt-h1 -- /bin/sh -c "gw=\$(ip route | awk '/default/{print \$3}'); ping -c1 -W2 $h2 >/dev/null 2>&1 && echo PEER; ping -c1 -W2 1.1.1.1 >/dev/null 2>&1 && echo INTERNET; ping -c1 -W2 \$gw >/dev/null 2>&1 && echo GATEWAY" 2>&1)
check "N2 host-only VMs reach the Mac only: not each other, not the internet" \
  '[ "$(echo $out)" = GATEWAY ]' "h2=$h2 got: $(echo $out)"
for n in rt-h1 rt-h2; do $B down $n >/dev/null 2>&1; done

out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"tail -n +3 /proc/net/dev | grep -c eth || true"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","net":"nat"}}}' | $B mcp 2>/dev/null)
check "N3 an MCP call gets no network unless it asks, and nat is refused without --allow-net nat" \
  'echo "$out" | grep -q "\"stdout\":\"0" && echo "$out" | grep -q "allow-net nat"' "$(echo "$out" | cut -c1-200)"

out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","net":"host-only"}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sandbox_start","arguments":{"net":"bridged:en0"}}}' | $B mcp --allow-net nat,internal,egress 2>/dev/null)
check "N4 MCP clients never get host-only or bridged, whatever the flags" \
  '[ "$(echo "$out" | grep -c "never available to MCP clients")" = 2 ]' "$(echo "$out" | cut -c1-200)"

$B network create rt-lab --mode internal >/dev/null 2>&1
$B up rt-i1 --lean --privileged --net internal:rt-lab >/dev/null 2>&1; $B up rt-i2 --lean --net internal:rt-lab >/dev/null 2>&1
i2=$($B exec rt-i2 -- /bin/sh -c "$addr"); mac=$(ipconfig getifaddr en0 || ipconfig getifaddr en1)
out=$($B exec rt-i1 -- /bin/sh -c "ping -c1 -W2 $i2 >/dev/null 2>&1 && echo PEER; ip route | grep -q via && echo GATEWAY_ROUTE
  for t in 1.1.1.1 \${i2%.*}.1 $mac; do ping -c1 -W1 \$t >/dev/null 2>&1 && echo REACHED_\$t; done
  ip addr add \${i2%.*}.200/24 dev eth0; ping -c1 -W1 -I \${i2%.*}.200 $i2 >/dev/null 2>&1 && echo SPOOFED_IP; ip addr del \${i2%.*}.200/24 dev eth0
  ip link set eth0 address 02:00:00:00:00:99; ping -c1 -W1 $i2 >/dev/null 2>&1 && echo SPOOFED_MAC" 2>&1)
check "N5 an internal network reaches its peers only: no gateway, no internet, no Mac, no spoofed IP or MAC" \
  '[ "$(echo $out)" = PEER ]' "i2=$i2 got: $(echo $out)"
for n in rt-i1 rt-i2; do $B down $n >/dev/null 2>&1; done
$B network rm rt-lab >/dev/null 2>&1

mkdir -p "$DATA/egress"; echo '{"hosts": ["example.com", "localtest.me"]}' > "$DATA/egress/rt-egress.json"
out=$($B run --lean --net egress:rt-egress --timeout 60 -- /bin/sh -c '
  wget -qO- -T5 https://example.com | grep -q "Example Domain" && echo ALLOWED
  nslookup google.com >/dev/null 2>&1 && echo OTHER_NAME
  wget -qO- -T4 http://1.1.1.1 >/dev/null 2>&1 && echo DIRECT_IP
  nslookup -timeout=2 example.com 8.8.8.8 >/dev/null 2>&1 && echo OTHER_DNS
  ip=$(nslookup example.com | awk "/^Address: /{print \$2; exit}"); echo "$ip www.google.com" >> /etc/hosts
  wget -qO- -T5 https://www.google.com >/dev/null 2>&1 && echo WRONG_SNI
  wget -qO- -T5 --no-check-certificate https://$ip >/dev/null 2>&1 && echo NO_SNI
  wget -qO- -T3 http://localtest.me >/dev/null 2>&1 && echo LOOPBACK
  wget -qO- -T3 http://192.0.2.1 >/dev/null 2>&1 && echo GATEWAY' 2>&1)
check "N6 egress reaches allowed names only: no other name, address, DNS server, SNI or loopback answer" \
  '[ "$(echo $out)" = ALLOWED ] && grep -q "localtest.me -> 127.0.0.1" "$DATA/egress.log"' "got: $(echo $out)"
rm -f "$DATA/egress/rt-egress.json"

iface=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}'); router=$(route -n get default 2>/dev/null | awk '/gateway:/{print $2}')
out=$($B run --lean --privileged --net "bridged:$iface" --timeout 60 -- /bin/sh -c "ping -c1 -W2 $router >/dev/null 2>&1 && echo ROUTER
  me=\$(ip -4 -o addr show eth0 | awk '{print \$4}' | cut -d/ -f1); spoof=\${me%.*}.\$(( (\${me##*.} % 200) + 23 ))
  ip addr add \$spoof/32 dev eth0; ping -c2 -W2 -I \$spoof $router >/dev/null 2>&1 && echo SPOOFED_IP; ip addr del \$spoof/32 dev eth0
  ip link set eth0 address 02:00:00:00:00:99; ip neigh flush dev eth0 >/dev/null 2>&1; ping -c2 -W2 $router >/dev/null 2>&1 && echo SPOOFED_MAC" 2>&1)
if echo "$out" | grep -qE "no DHCP server|cannot bridge"; then
  echo "SKIP  N7 (no DHCP on $iface to bridge to)"
else
  check "N7 a bridged guest reaches the LAN only from the MAC and address hako gave it" \
    '[ "$(echo "$out" | grep -v "^hako: bridged" | tr "\n" " ")" = "ROUTER " ]' "got: $(echo $out)"
fi

# --- shared directories -------------------------------------------------------
$B run --lean --mount "$RT/share:/work" -- /bin/sh -c "ln -s /etc/passwd /work/a; ln -s ../outside.txt /work/b; ln -s ../not-yet.txt /work/c; ln -s $RT/not-yet-abs.txt /work/d; echo x > /work/f; ln -s f /work/ok" 2>/dev/null
left=$(find "$RT/share" -type l | sed "s|$RT/share/||" | sort | tr '\n' ' ')
check "G4 links leaving the share are removed (also links to files that do not exist yet); inner links stay" '[ "$left" = "ok " ]' "left: $left"

out=$($B run --lean --mount "$RT/share:/work:ro" -- /bin/sh -c 'cat /work/f >/dev/null && (echo x > /work/new; rm /work/f; echo done) 2>/dev/null' 2>&1)
check "G8 a :ro share can be read, not written or deleted from" 'echo "$out" | grep -qx done && [ ! -e "$RT/share/new" ] && [ -e "$RT/share/f" ]' "$out"

P="$RT/proj"; mkdir -p "$P" && git -C "$P" init -q . && echo hi > "$P/f" && cp "$P/.git/config" "$RT/config.before"
$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > .tool.sh; chmod +x .tool.sh
  printf '[core]\n\tfsmonitor = $P/.tool.sh\n\thooksPath = $P\n' >> .git/config
  printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > .git/hooks/post-checkout; chmod +x .git/hooks/post-checkout
  mkdir -p .claude .vscode; echo '{}' > .claude/settings.json; echo '{}' > .vscode/tasks.json; echo '{}' > .mcp.json" 2>/dev/null
git -C "$P" status >/dev/null 2>&1; git -C "$P" checkout -q -b t 2>/dev/null
check "G9 git config, git hooks and tool settings written by the guest do not survive the run" \
  '[ ! -e "$RT/HOST_EXEC" ] && cmp -s "$P/.git/config" "$RT/config.before" && [ ! -e "$P/.git/hooks/post-checkout" ] && [ ! -e "$P/.claude/settings.json" ] && [ ! -e "$P/.vscode/tasks.json" ] && [ ! -e "$P/.mcp.json" ]'

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "mv .git .git.real && mkdir -p .git/hooks && printf '[core]\n\tfsmonitor = $P/.tool.sh\n' > .git/config" 2>/dev/null
check "G10 swapping the whole .git directory does not plant a config" '! grep -qs fsmonitor "$P/.git/config"'

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "printf '[branch \"t\"]\n\tremote = origin\n\tmerge = refs/heads/t\n' >> .git/config" 2>/dev/null
check "G11 harmless git config edits (branch tracking) are kept" 'grep -q "branch \"t\"" "$P/.git/config"'

# --- resource limits ----------------------------------------------------------
out=$($B run --lean --fs-size 256 -- /bin/sh -c 'dd if=/dev/zero of=/big bs=1M count=1024 2>&1 | head -1' 2>&1)
check "G5 the guest disk is capped" 'echo "$out" | grep -qi "no space"' "$out"

s=$(date +%s); out=$($B run --lean --timeout 4 --json -- /bin/sh -c 'f(){ f|f& }; f; while true; do :; done'); e=$(date +%s)
check "G6 a fork bomb is stopped at the timeout and reported as one" '[ $((e-s)) -le 12 ] && echo "$out" | grep -q "\"timedOut\":true"' "$((e-s)) s :: $(echo "$out" | cut -c1-300)"

if have_py; then
  $B run --lean --memory 256 --from py-deps -- python3 -c 'bytearray(2*1024**3)' >/dev/null 2>&1; rc=$?
  check "G7 a memory bomb dies inside the guest" '[ $rc -ne 0 ]'
else echo "SKIP  G7 (no py-deps commit)"; fi

rss=$( { /usr/bin/time -l $B run --lean --json -- /bin/sh -c 'yes | head -c 300000000' > "$RT/big.json"; } 2>&1 | awk '/maximum resident set size/{print int($1/1048576)}')
check "G12 300 MB of guest output is cut short and does not grow the host process" 'grep -q "\"stdoutTruncated\":true" "$RT/big.json" && [ "${rss:-999}" -lt 200 ]' "peak RSS ${rss} MB"

$B run --lean --mount "$P:$P" --cwd "$P" -- /bin/sh -c "mkdir -p sub/.git/objects sub/.git/refs sub/.git/hooks
  echo 'ref: refs/heads/main' > sub/.git/HEAD; printf '[core]\n\tfsmonitor = $P/.tool.sh\n' > sub/.git/config
  printf '#!/bin/sh\ntouch $RT/HOST_EXEC\n' > sub/.git/hooks/pre-commit; chmod +x sub/.git/hooks/pre-commit" 2>/dev/null
git -C "$P/sub" status >/dev/null 2>&1
check "G13 a git directory the guest plants deeper in the share runs nothing on the host" \
  '[ ! -e "$RT/HOST_EXEC" ] && [ ! -e "$P/sub/.git/hooks/pre-commit" ]'

# --- host-side handling of guest-controlled data -------------------------------
out=$($B run --lean --commit '../../../tmp/evil' -- true 2>&1 | head -1)
check "H1 commit names cannot be paths" 'echo "$out" | grep -qi "commit name" && [ ! -e /tmp/evil ]' "$out"

($B run --lean -- sleep 20 >/dev/null 2>&1 &); sleep 2; pkill -9 -f "run --lean -- sleep 20"; sleep 1; $B run --lean -- true
check "H3 a killed run leaves nothing behind after the next run" '[ "$(ls "$DATA/store/containers" | wc -l | tr -d " ")" = 0 ]'

K="$RT/killed"; mkdir -p "$K" && git -C "$K" init -q .
($B run --lean --mount "$K:$K" -- /bin/sh -c "printf '#!/bin/sh\n' > $K/.git/hooks/pre-commit; touch $K/planted; sleep 60" >/dev/null 2>&1 &)
for _ in $(seq 1 150); do [ -e "$K/planted" ] && break; sleep 0.1; done
pkill -9 -f "run --lean --mount $K:$K"
for _ in $(seq 1 100); do [ -e "$K/.git/hooks/pre-commit" ] || break; sleep 0.1; done
check "H6 a hako killed mid-run still gets its writable share cleaned up" '[ -e "$K/planted" ] && [ ! -e "$K/.git/hooks/pre-commit" ]'

out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","memory":-1}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","network":true}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","mounts":["/etc:/e"]}}}' \
  '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","image":"127.0.0.1:1/x/y:z"}}}' \
  'garbage' \
  '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"echo alive"}}}' | $B mcp 2>/dev/null)
check "H4 the MCP server refuses bad sizes, network, mounts and unknown images, and keeps serving" \
  '[ "$(echo "$out" | grep -c "\"isError\":true")" = 4 ] && echo "$out" | grep -q "alive"' "$(echo "$out" | cut -c1-200)"

# --privileged and --systemd are CLI-only. A model must not be able to ask for them.
out=$(printf '%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"true","privileged":true}}}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"sandbox_start","arguments":{"systemd":true}}}' \
  '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"hako_run","arguments":{"command":"grep CapEff /proc/self/status"}}}' | $B mcp 2>/dev/null)
check "H5 MCP cannot ask for --privileged or --systemd, and its commands run without all capabilities" \
  '[ "$(echo "$out" | grep -c "unknown argument")" = 2 ] && echo "$out" | grep -q CapEff && ! echo "$out" | grep -q 1ffffffffff' "$(echo "$out" | cut -c1-200)"

echo; [ $fails -eq 0 ] && echo "all checks passed" || echo "$fails check(s) FAILED"
exit $fails
