#!/usr/bin/env bash
set -euo pipefail

BIN="${1:-$(cd "$(dirname "$0")" && pwd)/ocamlformat-mlx}"
if [[ ! -x "$BIN" ]]; then
  echo "missing executable: $BIN" >&2
  exit 1
fi

input='let f ~value ~href ~ctx =
  ( <input type="text" aria-label="x" value=value />
  , <a href=(href)>(txt "x")</a>
  , <script defer />
  , <Layout ctx=(ctx)>(txt "x")</Layout> )
'

expected='let f ~value ~href ~ctx =
  ( <input type="text" aria-label="x" value=value />
  , <a href=href>(txt "x")</a>
  , <script defer />
  , <Layout ctx>(txt "x")</Layout> )'

out1="$(printf '%s' "$input" | "$BIN" --impl --name=test.mlx -)"
if [[ "$out1" != "$expected" ]]; then
  echo "FAIL: unexpected formatting output" >&2
  diff -u <(printf '%s\n' "$expected") <(printf '%s\n' "$out1") >&2 || true
  exit 1
fi

out2="$(printf '%s\n' "$out1" | "$BIN" --impl --name=test.mlx -)"
if [[ "$out2" != "$out1" ]]; then
  echo "FAIL: formatter is not idempotent" >&2
  diff -u <(printf '%s\n' "$out1") <(printf '%s\n' "$out2") >&2 || true
  exit 1
fi

echo "OK: ocamlformat-mlx Well MLX formatting checks passed"
