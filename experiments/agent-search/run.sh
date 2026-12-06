#!/bin/bash
# Runs the live agent search evaluation.
# Usage: experiments/agent-search/run.sh <variant> <instructions-file> <models-json> [only-json] [extra-json]
#   models-json: '[{"name":"gpt-6-luna","reasoningEffort":"low"}]'
#   only-json:   '["v1","s2"]' or 'null' for every query
#   extra-json:  overrides such as '{"maxTurns":4}'
# The API key is read from apps/client-macos-swift/.env into this process's environment only.
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
eval_dir="$root/tmp/agent-core/eval"
variant="$1"; instructions="$2"; models="$3"; only="${4:-null}"; extra="${5:-}"
[[ -d "$eval_dir/library" ]] || uv run --no-project python "$root/experiments/agent-search/generate_library.py"
config="$eval_dir/config-$variant.json"
python3 - "$config" "$eval_dir" "$variant" "$instructions" "$models" "$only" "$extra" "$root" <<'PY'
import json, sys
config, eval_dir, variant, instructions, models, only, extra, root = sys.argv[1:]
data = {"library": f"{eval_dir}/library", "queries": f"{root}/experiments/agent-search/queries.json",
        "output": f"{eval_dir}/runs/{variant}", "models": json.loads(models),
        "instructions": open(instructions, encoding="utf-8").read(), "only": json.loads(only),
        "embeddingCache": f"{eval_dir}/embeddings.json", "concurrency": 6}
data.update(json.loads(extra or "{}"))
json.dump(data, open(config, "w"), indent=1)
PY
cd "$root/apps/client-macos-swift"
set -a; source .env >/dev/null 2>&1; set +a
AGENT_EVAL_CONFIG="$config" bash scripts/test-macos.sh --filter AgentSearchLiveEvaluation 2>&1 | grep -E "✔|✘|error:" | tail -5
