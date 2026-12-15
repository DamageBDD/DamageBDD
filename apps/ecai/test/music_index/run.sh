#!/usr/bin/env bash
set -euo pipefail
APP="$(cd "$(dirname "$0")/../.." && pwd)"
BUILD="$(mktemp -d "${TMPDIR:-/tmp}/ecai-music-index.XXXXXX")"
trap 'rm -rf "$BUILD"' EXIT
erlc -Werror -o "$BUILD" \
  "$APP/src/ecai_music_index.erl" \
  "$APP/src/ecai_terms.erl" \
  "$APP/src/ecai_tokenizer.erl" \
  "$APP/src/ecai_private_policy.erl" \
  "$APP/src/ecai_private_store.erl" \
  "$APP/src/ecai_disk_segment.erl" \
  "$APP/src/ecai_disk_docstore.erl" \
  "$APP/src/ecai_disk_manifest.erl" \
  "$APP/src/ecai_disk_search.erl" \
  "$APP/src/ecai_text_query.erl" \
  "$APP/test/ecai_music_index_tests.erl"
erl -noshell -pa "$BUILD" -eval \
  'case eunit:test(ecai_music_index_tests,[verbose]) of ok -> halt(0); _ -> halt(1) end.'
erlc -Werror -DMUSIC_INDEX_LIMIT_TESTS -o "$BUILD" "$APP/src/ecai_music_index.erl"
erl -noshell -pa "$BUILD" -eval \
  'ecai_music_index_tests:budget_limits(), io:format("Both native export budget regressions passed.~n"), halt(0).'
