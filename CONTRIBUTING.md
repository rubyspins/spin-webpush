# Contributing

## First contribution walkthrough

1. Install Ruby (>= 3.4), Bundler, and Spinel (`spin` and `spinel` on `PATH`).
2. Edit `lib/spin_webpush.rb` and add test cases in `test/spin_webpush_test.rb` (and update `test/spin_webpush_test.expected` intentionally after checking CRuby output).
3. Run `./bin/lint`, `./bin/strict` and `./bin/verify`. Both CRuby (isolated gem + Bundler) and Spinel (`spin test` + sibling native consumer) must match byte for byte.
4. Keep CRuby-only test dependencies outside `test/*.rb` so `spin test` stays self-contained.

## Testing index resolution locally

Run `./bin/verify --index` to add the disposable Git index check. It exercises
exact and compatible versions, transitive pins, replay from a lock and stale
cache recovery. It also checks diagnostics for a missing loader, a missing
dependency and a manifest version that differs from the index entry.

The index check starts with an empty home and allows Git's local file transport
only. It creates and removes synthetic repositories as part of the run.

## Reporting Spinel differences

If a small pure-Ruby example behaves differently on CRuby vs Spinel:

1. Check [Spinel's current limitations](https://github.com/matz/spinel/blob/master/docs/limitations.md) first.
2. Reduce the issue to one self-contained file using synthetic data.
3. Include exact versions (`ruby --version`, `spinel --version`, `uname -sm`, `cc --version`) and follow [upstream contribution guidance](https://github.com/matz/spinel/blob/master/CONTRIBUTING.md) for compiler bugs.
