#!/usr/bin/env bash
# Installs the skill from /repo with the mechanism of each harness, then proves each one sees it.
# Runs inside test/Dockerfile. Collects every result and fails at the end.
set -uo pipefail
repo=${1:-/repo}
fail=0
has() { [[ -f $1 ]] && grep -q "$2" "$1"; } # file, pattern
export -f has
check() { # name, command...
  local name=$1; shift
  if out=$("$@" 2>&1); then echo "PASS $name"; else echo "FAIL $name"; echo "$out" | tail -20; fail=1; fi
}

# Every CLI answers its own --version before anything is gated on it.
for c in claude codex gemini opencode; do check "$c --version: $($c --version 2>&1 | head -1)" "$c" --version; done

# Skill format: agentskills.io name rule and the 1024-character description limit.
check "frontmatter name/description" python3 - "$repo/skills/ste/SKILL.md" <<'EOF'
import re, sys
text = open(sys.argv[1]).read()
fm = text.split("---")[1]
name = re.search(r"^name: (.+)$", fm, re.M).group(1).strip()
desc = re.search(r"^description: (.+)$", fm, re.M).group(1).strip()
assert re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", name) and len(name) <= 64 and name == "ste", name
assert 1 <= len(desc) <= 1024, len(desc)
print(f"name={name} description={len(desc)} chars")
EOF

# Claude Code: plugin marketplace.
# Claude Code loads a command instead of the skill of the same name, and the skill text never arrives.
check "no command hides a skill" test ! -e "$repo/commands"
check "claude plugin validate --strict" claude plugin validate "$repo" --strict
check "claude marketplace add" claude plugin marketplace add "$repo"
check "claude plugin install" claude plugin install ste@ste --scope user
check "claude skill on disk" bash -c 'f=$(find ~/.claude/plugins -path "*skills/ste/SKILL.md" | head -1); has "$f" "^name: ste" && echo "$f"'
check "claude plugin list shows ste" bash -c 'claude plugin list | grep -q "ste@ste"'
# The SessionStart hook of the installed copy prints the skill body without the frontmatter.
check "claude SessionStart hook prints the skill body" bash -c \
  'root=$(dirname "$(find ~/.claude/plugins -path "*/hooks/hooks.json" | head -1)")/..
   cmd=$(python3 -c "import json,sys; print(json.load(open(sys.argv[1]))[\"hooks\"][\"SessionStart\"][0][\"hooks\"][0][\"command\"])" "$root/hooks/hooks.json")
   out=$(CLAUDE_PLUGIN_ROOT=$root bash -c "$cmd") && dir=${out##*The skill directory is } && echo "$out"
   [[ $out == *"Write all prose"* && $out != *"name: ste"* && -f ${dir%.}/scripts/ste.py ]]'

# Codex: plugin marketplace (reads .claude-plugin/marketplace.json) and the skills directory.
# A fresh CODEX_HOME per run: the control run shares the machine and must not see the main run's cache.
export CODEX_HOME=$(mktemp -d)
check "codex marketplace add" codex plugin marketplace add "$repo"
check "codex marketplace list shows ste" bash -c 'codex plugin marketplace list | grep -q ste'
check "codex plugin add" codex plugin add ste@ste
check "codex plugin cache has the skill" bash -c 'find "$CODEX_HOME/plugins/cache" -path "*ste*" -name SKILL.md | grep -q .'
# Codex prefers a native .codex-plugin/plugin.json when present: the cache path carries its version.
# The name assert is the control-run tripwire: STE_bad must not satisfy it.
check "codex reads .codex-plugin/plugin.json" python3 - "$repo" <<'EOF'
import json, os, re, sys
from pathlib import Path
home = Path(os.environ["CODEX_HOME"])
repo = Path(sys.argv[1])
codex_v = json.loads((repo / ".codex-plugin/plugin.json").read_text())["version"]
claude_v = json.loads((repo / ".claude-plugin/plugin.json").read_text())["version"]
assert codex_v == claude_v, (codex_v, claude_v)  # one release, two manifests
hit = list(home.glob("plugins/cache/*/*/" + codex_v))
assert hit, "codex did not install from the codex manifest version"
skill = hit[0] / "skills/ste/SKILL.md"
assert skill.exists() and re.search(r"^name: ste\s*$", skill.read_text(), re.M), skill
print(f"codex native manifest won: {hit[0]}")
EOF

# Gemini CLI: extension.
check "gemini extension install" bash -c "yes | gemini extensions install '$repo' --consent"
check "gemini extensions list shows ste" bash -c 'gemini extensions list 2>&1 | grep -q ste'
check "gemini skill on disk" has ~/.gemini/extensions/ste/skills/ste/SKILL.md "^name: ste"

# By hand, as in the README, in a fresh home.
manual=$(mktemp -d)
check "manual symlink" bash -c "mkdir -p '$manual/.claude/skills' && ln -s '$repo/skills/ste' '$manual/.claude/skills/ste'"
check "manual skill on disk" has "$manual/.claude/skills/ste/SKILL.md" "^name: ste"

# The linter ships inside the skill and runs from the installed copy.
lint=$(find ~/.claude/plugins -path "*skills/ste/scripts/ste.py" | head -1)
check "installed ste.py found" test -f "$lint"
# lint exits 1 on findings: a crash (exit 2) or a silent pass (exit 0) fails this check.
check "installed ste.py lint flags a violation" bash -c \
  "echo 'We basically set up the buffer; e.g. it.' | python3 '$lint' lint | grep '^-:1: semicolon'; \
   s=(\${PIPESTATUS[@]}); [[ \${s[1]} == 1 && \${s[2]} == 0 ]]"
check "installed ste.py lint passes clean text" bash -c "echo 'The kernel reads the tile.' | python3 '$lint' lint"
semis() { printf '%s\n' "$@" | python3 "$lint" lint | grep -o '^-:[0-9]*: semicolon' | tr '\n' ' '; }
export -f semis; export lint
check "lint skips code nested in a markdown fence, keeps the wrapper's prose" bash -c '[[ $(semis \
  "\`\`\`markdown" "The kernel reads the tile." "\`\`\`cpp" "int a; int b;" "\`\`\`" "Tail; prose." "\`\`\`") \
  == "-:6: semicolon " ]]'
check "lint keeps the prose between a markdown wrapper and a later code block" bash -c '[[ $(semis \
  "\`\`\`markdown" "prose" "\`\`\`" "Outer; prose." "\`\`\`cpp" "int a; int b;" "\`\`\`" "Final; prose.") \
  == "-:4: semicolon -:8: semicolon " ]]'
check "ste.py build downloads and parses the dictionary" python3 "$lint" build
check "dictionary flags 'utilize' with its alternative" bash -c "echo 'The kernel utilizes the tile.' | python3 '$lint' lint | grep -q 'utilizes -> USE'"

(( fail )) && echo "RESULT: FAIL" || echo "RESULT: PASS"
exit $fail
