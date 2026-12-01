#!/usr/bin/env bash
# The everyday `telecons` CLI end to end over iroh on loopback, with the test pattern
# backend (any build): pairing by QR ticket and by PIN (typed at the prompt), config.toml,
# `share` and `connect` by name, Ctrl-C on `share`, and `devices` allow, rename and rm.
#
#   tools/cli/e2e.sh path/to/telecons [scratch-dir]     (zig build test-cli runs it)
set -u
B=$1
T=${2:-$(mktemp -d)}
PORT=$((40000 + $$ % 20000))
fail() { echo "FAIL: $*"; for f in "$T"/*.log; do echo "--- $f"; grep -v '[█▀▄]' "$f"; done; exit 1; }
want() { grep -q "$2" "$1" || fail "$1 has no '$2'"; }

rm -rf "$T/h" "$T/c" "$T/tk" "$T/tk.addr"
mkdir -p "$T/h" "$T/c"
chmod 700 "$T" "$T/h" "$T/c"

# Settings in config.toml: direct only (loopback), a fixed host port, the test pattern.
cat > "$T/h/config.toml" <<EOF
relay = "off"   # direct only
bind = "127.0.0.1:$PORT"
name = "studio"
[share]
backend = "synthetic"
stats = true
EOF
cat > "$T/c/config.toml" <<EOF
relay = "off"
name = "laptop"
[connect]
backend = "synthetic"
[host.studio]
seconds = 3
EOF

# A bad setting is a usage error (exit 2).
"$B" share --state-dir "$T/h" --no-such-flag > /dev/null 2>&1
[ $? -eq 2 ] || fail "an unknown option should exit 2"

# 1. Pair by QR ticket.
"$B" pair --state-dir "$T/h" --seconds 20 --ticket-file "$T/tk" > "$T/pair1.log" 2>&1 &
HP=$!
for _ in $(seq 100); do [ -s "$T/tk" ] && break; sleep 0.1; done
[ -s "$T/tk" ] || fail "no ticket file"
"$B" pair "$(cat "$T/tk")" --state-dir "$T/c" > "$T/client1.log" 2>&1 || fail "client pair (QR)"
wait $HP || fail "host pair (QR)"
want "$T/pair1.log" "paired with laptop"
want "$T/client1.log" "Paired with studio"

# 2. Pair a second client by PIN, typed at the prompt.
mkdir -p "$T/c2"; chmod 700 "$T/c2"
cp "$T/c/config.toml" "$T/c2/config.toml"
"$B" pair --state-dir "$T/h" --seconds 20 --pin-only > "$T/pair2.log" 2>&1 &
HP=$!
for _ in $(seq 100); do grep -q '^PIN' "$T/pair2.log" && break; sleep 0.1; done
PIN=$(sed -n 's/^PIN: //p' "$T/pair2.log" | tr -d ' ')
TK=$(awk '/telecons pair TELECONS/{print $3}' "$T/pair2.log")
[ -n "$PIN" ] && [ -n "$TK" ] || fail "no PIN or address ticket"
echo "$PIN" | "$B" pair "$TK" --state-dir "$T/c2" --name tablet > "$T/client2.log" 2>&1 || fail "client pair (PIN)"
wait $HP || fail "host pair (PIN)"
want "$T/pair2.log" "paired with tablet"

# 3. Share; connect by name (its [host.studio] section stops it after 3 s); Ctrl-C the host.
"$B" share --state-dir "$T/h" > "$T/share.log" 2>&1 &
SP=$!
sleep 1
"$B" connect studio --state-dir "$T/c" --stats > "$T/connect.log" 2>&1 || fail "connect by name"
want "$T/connect.log" "Streaming from studio"
want "$T/connect.log" "0 lost"
kill -INT $SP
wait $SP || fail "share should exit 0 on Ctrl-C"
want "$T/share.log" "connected: passthrough"
want "$T/share.log" "disconnected (closed by the other side)"
want "$T/share.log" "sent [0-9]* frames"

# 4. A host this device has not paired with, and one that is not running.
"$B" connect nobody --state-dir "$T/c" > "$T/none.log" 2>&1 && fail "connect to an unknown name should fail"
want "$T/none.log" "no paired host is named nobody"
"$B" connect --state-dir "$T/c" --timeout 2 > "$T/down.log" 2>&1 && fail "connect to a stopped host should fail"

# 5. devices: allow and rename by name, rm by ID prefix.
"$B" devices allow laptop view --state-dir "$T/h" > /dev/null || fail "devices allow"
"$B" devices rename tablet "old tablet" --state-dir "$T/h" > /dev/null || fail "devices rename"
"$B" devices --state-dir "$T/h" > "$T/devices.log"
want "$T/devices.log" "laptop  \[view\]"
want "$T/devices.log" "old tablet  \[input,clipboard\]"
ID=$(awk '/old tablet/{print $1}' "$T/devices.log")
"$B" devices rm "$ID" --state-dir "$T/h" > /dev/null || fail "devices rm"
"$B" devices --state-dir "$T/h" | grep -q "old tablet" && fail "rm left the device"
"$B" devices rm studio --state-dir "$T/c" > /dev/null || fail "devices rm by name"
"$B" connect --state-dir "$T/c" > "$T/nohosts.log" 2>&1 && fail "connect with no paired hosts should fail"
want "$T/nohosts.log" "no paired hosts yet"
echo "telecons CLI end to end: ok"
