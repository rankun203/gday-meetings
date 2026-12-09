#!/bin/bash
# Runs the live agent search evaluation.
# Usage: experiments/agent-search/run.sh <variant> <instructions-file|app> <models-json> [only-json] [extra-json]
#   instructions: a file, or "app" for the app's Smart Search instructions
#   models-json: '[{"name":"gpt-6-luna","api":"responses","reasoningEffort":"low"}]'
#                api: automatic (default), responses or chatCompletions
#   only-json:   '["v1","s2"]', '["tier:2","tier:3"]' (every query of a tier), '["smoke"]' (the
#                queries marked "smoke": true), or 'null' for every query
#   extra-json:  overrides such as '{"maxTurns":4,"task":"smart"}'
# Environment: AGENT_EVAL_DIR selects the evaluation folder for configs, runs and the embedding cache.
# Default: the private Smart Search dataset in experiments/agent-search/private when it exists, else
# the retired synthetic library in tmp/agent-core/eval. AGENT_EVAL_LIBRARY and AGENT_EVAL_QUERIES
# override the library folder and query file (default: $AGENT_EVAL_DIR/library and its queries.json).
# The API key is read from apps/client-macos-swift/.env into this process's environment only.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
private="$root/experiments/agent-search/private"
if [[ -z "${AGENT_EVAL_DIR:-}" && -f "$private/queries.json" ]]; then
  eval_dir="$private"; default_queries="$private/queries.json"
else
  eval_dir="${AGENT_EVAL_DIR:-$root/tmp/agent-core/eval}"
  default_queries="$root/experiments/agent-search/queries.json"
  [[ -f "$eval_dir/queries.json" && -n "${AGENT_EVAL_DIR:-}" ]] && default_queries="$eval_dir/queries.json"
fi
library="${AGENT_EVAL_LIBRARY:-$eval_dir/library}"
queries="${AGENT_EVAL_QUERIES:-$default_queries}"
# The harness runs from the app folder, so relative paths from the caller must become absolute.
abs() { [[ "$1" = /* ]] && echo "$1" || echo "$PWD/$1"; }
eval_dir="$(abs "$eval_dir")"; library="$(abs "$library")"; queries="$(abs "$queries")"
variant="$1"; instructions="$2"; models="$3"; only="${4:-null}"; extra="${5:-}"
[[ -n "${AGENT_EVAL_LIBRARY:-}" || -d "$eval_dir/library" ]] || uv run --no-project python "$root/experiments/agent-search/generate_library.py"
config="$eval_dir/config-$variant.json"
mkdir -p "$eval_dir"
python3 - "$config" "$eval_dir" "$variant" "$instructions" "$models" "$only" "$extra" "$library" "$queries" <<'PY'
import json, sys
config, eval_dir, variant, instructions, models, only, extra, library, queries = sys.argv[1:]


def select(only, path):
    """Expands "tier:N" and "smoke" into query IDs, so a subset needs no hand-copied ID list."""
    if not only:
        return only
    items = json.load(open(path, encoding="utf-8"))["queries"]
    ids = []
    for entry in only:
        if entry == "smoke":
            ids += [q["id"] for q in items if q.get("smoke")]
        elif entry.startswith("tier:"):
            ids += [q["id"] for q in items if str(q.get("tier")) == entry[5:]]
        else:
            ids.append(entry)
    return list(dict.fromkeys(ids))


data = {"library": library, "queries": queries,
        "output": f"{eval_dir}/runs/{variant}", "models": json.loads(models),
        "instructions": None if instructions == "app" else open(instructions, encoding="utf-8").read(),
        "only": select(json.loads(only), queries),
        "embeddingCache": f"{eval_dir}/embeddings.json", "concurrency": 6}
data.update(json.loads(extra or "{}"))
json.dump(data, open(config, "w"), indent=1)
PY
cd "$root/apps/client-macos-swift"
set -a; source .env >/dev/null 2>&1; set +a
AGENT_EVAL_CONFIG="$config" bash scripts/test-macos.sh --filter AgentSearchLiveEvaluation 2>&1 | grep -E "✔|✘|error:" | tail -5
