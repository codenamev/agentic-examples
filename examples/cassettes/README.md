# Cassettes: recorded live LLM runs

Each `.yml` here is a real recorded interaction between a `live_*`
example and an actual LLM, captured once via `bin/record <name>` and
replayed deterministically by every subsequent run - CI, the showcase,
and contributors without keys included.

House rules:

- Only commit cassettes produced by `bin/record` against a real model.
  Hand-written or stub-recorded cassettes would turn "a real captured
  run" into fiction - the one sin this catalog cannot afford.
- Keys are scrubbed automatically (`<LLM_TOKEN>`; the Authorization,
  x-api-key and x-goog-api-key headers dropped), but eyeball a new
  cassette once before committing.
- Each cassette has a `<name>.model.json` beside it naming the provider
  and model it was recorded with (any RubyLLM provider; see
  `bin/record`). Replay reads it to build the same requests, so commit
  the pair.
- Re-record when an example's prompts change: stale cassettes fail
  replay loudly (VCR raises on unmatched requests) rather than lie.
- One example may have several recordings, one per provider:
  `<name>.yml` is the default, `<name>_<variant>.yml` (with its
  `<name>_<variant>.model.json`) is another, recorded with
  `bin/record <name> --as <variant>` and replayed with
  `LIVE_CASSETTE=<variant>`. With no default, replay uses the first
  variant, so CI still exercises a real recording.
