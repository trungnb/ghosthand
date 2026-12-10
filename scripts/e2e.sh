#!/usr/bin/env bash
# End-to-end check against real apps (needs Accessibility + Screen Recording, and TextEdit and
# Calculator in ~/.config/ghosthand/allow). One server process, so refs and diffs persist.
# Leaves Calculator's display changed and closes the TextEdit document it creates without saving.
set -u
BIN="${1:-$(dirname "$0")/../.build/release/ghosthand}"
export GHOSTHAND_ASK=0  # never show the permission dialog during tests: unlisted apps are refused
coproc AX { "$BIN" 2>/dev/null; }
n=0 pass=0 fail=0

rpc() {  # rpc <tool> <json-args> → sets OUT (text content) and ERR
  n=$((n + 1))
  jq -cn --arg t "$1" --argjson a "$2" --argjson i "$n" \
    '{jsonrpc:"2.0",id:$i,method:"tools/call",params:{name:$t,arguments:$a}}' >&"${AX[1]}"
  local line
  IFS= read -r line <&"${AX[0]}"
  ERR=$(jq -r '.result.isError // false' <<<"$line")
  OUT=$(jq -r '[.result.content[] | select(.type=="text") | .text] | join("\n")' <<<"$line")
}
ref() { grep -m1 -E "$1" <<<"$2" | sed -E 's/.*\[(e[0-9]+)\].*/\1/'; }
check() {  # check <name> <condition-exit-code> <output-on-failure>
  if [ "$2" = 0 ]; then pass=$((pass + 1)); echo "PASS $1"; else fail=$((fail + 1)); echo "FAIL $1"; echo "$3" | head -15; fi
}

jq -cn '{jsonrpc:"2.0",id:0,method:"initialize",params:{}}' >&"${AX[1]}"; IFS= read -r _ <&"${AX[0]}"

# 1. Calculator: press buttons by ref, read the result from the diff.
rpc snapshot '{"app":"Calculator"}'; s=$OUT
acts=$(jq -cn --arg c "$(ref 'Button "All Clear"|Button "Clear"' "$s")" --arg a "$(ref 'Button "7"' "$s")" \
  --arg p "$(ref 'Button "Add"' "$s")" --arg b "$(ref 'Button "8"' "$s")" --arg e "$(ref 'Button "Equals"' "$s")" \
  '[{press:$c},{press:$a},{press:$p},{press:$b},{press:$e}]')
rpc act "{\"app\":\"Calculator\",\"actions\":$acts}"; o=$OUT
rpc snapshot '{"app":"Calculator","find":"15"}'; r=$OUT
grep -q '"15"' <<<"$r" && grep -qE '^5\. pressed' <<<"$o"; check "calculator 7+8=15 via refs" $? "$o
$r"

# 2. Stale ref and blocked combo are refused.
rpc act '{"app":"Calculator","actions":[{"press":"e99999"}]}'; o=$OUT
[ "$ERR" = true ] && grep -q "not in the latest" <<<"$o"; check "unknown ref refused" $? "$o"
rpc act '{"app":"Calculator","actions":[{"key":"cmd+q"}]}'; o=$OUT
[ "$ERR" = true ] && grep -q blocked <<<"$o"; check "cmd+q blocked" $? "$o"

rpc act '{"app":"Calculator","actions":[{"menu":["Calculator","Quit Calculator"]}]}'; o=$OUT
[ "$ERR" = true ] && grep -q "is blocked" <<<"$o"; check "Quit menu item blocked" $? "$o"

rpc act '{"app":"Calculator","actions":[{"menu":["Calculator","Services","Services Settings…"]}]}'; o=$OUT
[ "$ERR" = true ] && grep -q "Services menu is blocked" <<<"$o"; check "Services menu blocked" $? "$o"
rpc act '{"app":"Calculator","actions":[{"key":"ctrl+f2"}]}'; o=$OUT
[ "$ERR" = true ] && grep -q "is blocked" <<<"$o"; check "menu-bar keyboard focus key blocked" $? "$o"

# 3. Apps outside the allowlist are refused.
rpc snapshot '{"app":"Music"}'; o=$OUT
[ "$ERR" = true ] && grep -q "not in the allowlist" <<<"$o"; check "non-allowlisted app refused" $? "$o"

# 4. Screenshot + background coordinate click (never a raw click into whatever is on top).
rpc screenshot '{"app":"Calculator"}'; o=$OUT
grep -q "0...1000" <<<"$o"; check "screenshot returns image note" $? "$o"
rpc act '{"app":"Calculator","actions":[{"click":[383,650]}]}'; o=$OUT  # the "5" key
# Visible window: a key is pressed through AX. Covered / Stage Manager strip / other Space: refused.
# A press must change Calculator (its own diff); a refusal must say why.
{ grep -qE "^1\. (pressed|selected|focused)" <<<"$o" && ! grep -q "(no change)" <<<"$o"; } || grep -q "is not visible" <<<"$o"
check "background coordinate click: AX press on Calculator or safe refusal" $? "$o"

# 5. TextEdit: menu, Vietnamese typing, select, set, close without saving.
rpc act '{"app":"TextEdit","actions":[{"key":"escape"}]}'
rpc act '{"app":"TextEdit","actions":[{"menu":["File","New"]}]}'; o=$OUT
grep -q "pressed File > New" <<<"$o"; check "menu File > New in background" $? "$o"
rpc snapshot '{"app":"TextEdit"}'; s=$OUT
t=$(ref 'TextArea' "$s")
rpc act "{\"app\":\"TextEdit\",\"actions\":[{\"type\":\"Xin chào thế giới\",\"ref\":\"$t\"}]}"; o=$OUT
grep -q 'Xin chào thế giới' <<<"$o"; check "type Vietnamese text (diff shows it)" $? "$o"
rpc act "{\"app\":\"TextEdit\",\"actions\":[{\"select\":\"$t\",\"text\":\"thế\"},{\"type\":\"cả\"}]}"; o=$OUT
grep -q 'Xin chào cả giới' <<<"$o"; check "select text then replace it" $? "$o"
rpc act "{\"app\":\"TextEdit\",\"actions\":[{\"set\":\"$t\",\"value\":\"replaced\"}]}"; o=$OUT
grep -q '"replaced"' <<<"$o"; check "set value" $? "$o"
rpc snapshot '{"app":"TextEdit"}'; w=$(grep -m1 Window <<<"$OUT")
rpc act "{\"app\":\"TextEdit\",\"actions\":[{\"press\":\"$(ref 'Button "CloseButton"' "$OUT")\"}]}"; o=$OUT
d=$(ref "Button \"(Delete|Don.t Save)\"" "$o")
[ -n "$d" ] && { rpc act "{\"app\":\"TextEdit\",\"actions\":[{\"press\":\"$d\"}]}"; o="$o
$OUT"; }
rpc snapshot '{"app":"TextEdit","window":"all"}'
! grep -qF "$w" <<<"$OUT"; check "window closed in background, nothing saved" $? "$o
$OUT"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
