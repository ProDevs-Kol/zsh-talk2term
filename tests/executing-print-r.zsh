#!/usr/bin/env zsh
# PRO-7959: Executing echo must use print -r so \n in the command stays literal.
emulate -L zsh
setopt no_unset
typeset -i fail=0
ok()  { print "PASS $1" }
bad() { print -u2 "FAIL $1"; fail=1 }

plugin="${0:A:h}/../talk2term.zsh"

# Source must contain print -r for the Executing line (not bare print).
if grep -E 'print -r -- "\[talk2term\] Executing:' "$plugin" >/dev/null; then
  ok "Executing line uses print -r"
else
  bad "Executing line missing print -r"
fi

# Build a command string that contains the two characters \ and n.
bs=$'\\'
cmd="printf \"a${bs}nb\""
bare=$(print "[talk2term] Executing: $cmd")
raw=$(print -r -- "[talk2term] Executing: $cmd")
[[ "$bare" == *$'\n'* ]] && ok "sanity: bare print expands backslash-n" || bad "sanity: bare print did not expand"
[[ "$raw" == *"a${bs}nb"* ]] && ok "print -r keeps literal backslash-n" || bad "print -r lost literal backslash-n: $raw"

# Widget path must call zle -I before handle (source contract).
if grep -A6 '_t2t_zle_widget()' "$plugin" | grep -q 'zle -I'; then
  ok "zle widget calls zle -I"
else
  bad "zle widget missing zle -I"
fi

(( fail == 0 )) && print "ALL PASS" || { print -u2 "SOME FAILED"; exit 1 }
