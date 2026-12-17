#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."
stub=$(mktemp -d)
trap 'rm -rf "$stub"' EXIT
source tests/lib/fake-cli.sh
cat > "$stub/gh" <<'STUB'
#!/usr/bin/env bash
set -eu
case "$*" in
  "auth token "*) echo fixture ;;
  "api user --jq .login") echo expected ;;
  "api repos/owner/example/pulls/123 --method GET") cat live.json ;;
  "api repos/owner/example/pulls/123/reviews --method POST --input "*)
    cat "$6" >> received.json ;;
  *) echo "unexpected call" >&2; exit 9 ;;
esac
STUB
fake_cli_exact "$stub/gh"
PATH="$stub:$PATH" python3 tests/scripts/review_evidence_test.py "$@"
