#!/bin/bash
# Runs the live agent search evaluation.
# Usage: experiments/agent-search/run.sh <variant> <instructions-file|app> <models-json> [only-json] [extra-json]
#   instructions: a file, or "app" for the app's Smart Search instructions
#   models-json: '[{"name":"gpt-6-luna","api":"responses","reasoningEffort":"low"}]'
#                api: automatic (default), responses or chatCompletions
#   only-json:   '["v1","s2"]' or 'null' for every query
#   extra-json:  overrides such as '{"maxTurns":4,"task":"smart"}'
# Environment: AGENT_EVAL_LIBRARY and AGENT_EVAL_QUERIES point at another library folder and
# query file (default: the generated synthetic library and queries.json). AGENT_EVAL_DIR moves
# configs, runs and the embedding cache (default: tmp/agent-core/eval).
# The API key is read from apps/client-macos-swift/.env into this process's environment only.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
eval_dir="${AGENT_EVAL_DIR:-$root/tmp/agent-core/eval}"
library="${AGENT_EVAL_LIBRARY:-$eval_dir/library}"
queries="${AGENT_EVAL_QUERIES:-$root/experiments/agent-search/queries.json}"
variant="$1"; instructions="$2"; models="$3"; only="${4:-null}"; extra="${5:-}"
[[ -n "${AGENT_EVAL_LIBRARY:-}" || -d "$eval_dir/library" ]] || uv run --no-project python "$root/experiments/agent-search/generate_library.py"
config="$eval_dir/config-$variant.json"
mkdir -p "$eval_dir"
python3 - "$config" "$eval_dir" "$variant" "$instructions" "$models" "$only" "$extra" "$library" "$queries" <<'PY'
import json, sys
config, eval_dir, variant, instructions, models, only, extra, library, queries = sys.argv[1:]
data = {"library": library, "queries": queries,
        "output": f"{eval_dir}/runs/{variant}", "models": json.loads(models),
        "instructions": None if instructions == "app" else open(instructions, encoding="utf-8").read(),
        "only": json.loads(only),
        "embeddingCache": f"{eval_dir}/embeddings.json", "concurrency": 6}
data.update(json.loads(extra or "{}"))
json.dump(data, open(config, "w"), indent=1)
PY
cd "$root/apps/client-macos-swift"
set -a; source .env >/dev/null 2>&1; set +a
AGENT_EVAL_CONFIG="$config" bash scripts/test-macos.sh --filter AgentSearchLiveEvaluation 2>&1 | grep -E "✔|✘|error:" | tail -5
