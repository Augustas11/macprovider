#!/bin/bash
# Run TLC on the streaming, framing and row-lifecycle specs.
# Requires a JDK and tla2tools.jar (TLA2TOOLS_JAR, or /tmp/tlc-2583/tla2tools.jar).
set -euo pipefail
root="$(cd "$(dirname "$0")" && pwd)"
jar="${TLA2TOOLS_JAR:-/tmp/tlc-2583/tla2tools.jar}"
java="${JAVA:-java}"
if [[ ! -f "$jar" ]]; then
  echo "tla2tools.jar not found at $jar" >&2
  exit 1
fi
cd "$root"
# Checkpoint dumps stay out of the source tree. TLC's default metadir is
# the working directory. `.gitignore` also ignores `tla/states/`.
meta="$(mktemp -d "${TMPDIR:-/tmp}/tlc-2583.XXXXXX")"
trap 'rm -rf "$meta"' EXIT
# -deadlock: a finished request and a failed frame are terminal states.
# They have no successor. That is the end of the protocol, not a stuck row.
run() {
  local name="$1"
  shift
  mkdir -p "$meta/$name"
  "$java" -XX:+UseParallelGC -jar "$jar" -metadir "$meta/$name" "$@"
}
run gateway -deadlock -workers 1 -config GatewayStream.cfg GatewayStream.tla
run parser -deadlock -workers 1 -config ParserFraming.cfg ParserFraming.tla
run row -workers 1 -config RowKVMTP.cfg RowKVMTP.tla
run count -workers auto -config RowKVCount.cfg RowKVCount.tla
run live -workers 1 -config RowKVMTPLive.cfg RowKVMTP.tla
echo "tlc: 0 violations"
