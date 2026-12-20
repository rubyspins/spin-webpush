# spin-webpush

A minimal, dependency-free Ruby gem template that works on **CRuby** (via RubyGems and Bundler) and **Spinel** (via `spin` packages and native AOT compilation) from day one.

Built on top of upstream Spinel's library workflow (`spin new mylib --lib`) with RubyGems packaging, dual-spelling `Bundler.require` support, single-initialization checks, and cross-runtime parity verification.

## Quick start

### Option A: Create a sibling gem locally

```sh
./bin/new-gem spin-slug          # Ruby Spins family name
# or any independent name:
./bin/new-gem my-library
```

`bin/new-gem` creates a clean sibling directory (`../spin-slug`) without touching this template checkout, copying `.git`, or inheriting credentials.

### Option B: GitHub "Use this template"

After creating your repository from this template and cloning it locally, run the one-time in-place rename:

```sh
./bin/new-gem --in-place spin-slug
```

Then update the editable metadata in `spin-slug.gemspec`, `LICENSE`, and this `README.md`.

### Verify both runtimes

```sh
./bin/verify
```

To emit a machine-readable compatibility report (including gem version, source digest, compiler repository and full revision, target, platform, adapter, entry points, commands, separated `compile`/`load`/`behavior`/`unsupported_or_skipped` stages, and outcome):

```sh
./bin/verify --spinel-root /path/to/spinel --report build/compat-report.json
./bin/compat-report check build/compat-report.json --compiler-repo ... --compiler-rev ...
./bin/compat-report table build/compat-report.json
```

`bin/verify` exits nonzero if any tool is missing, compilation fails, or CRuby and Spinel disagree:

1. Checks version agreement across `spin.toml`, `lib/spin_webpush.rb`, and `spin-webpush.gemspec`.
2. Runs `ruby -Ilib test/spin_webpush_test.rb` and `spin test` against the committed `test/spin_webpush_test.expected` snapshot (never silently regenerating snapshots).
3. Validates `sig/` with `rbs -I sig validate` and builds the same test with Spinel seeded from it (`--rbs sig --strict-rbs`, C compiled with `-DSP_RBS_CHECK`), against the same snapshot.
4. Builds and installs the `.gem` into an isolated `GEM_HOME`/`GEM_PATH`, runs `bundle install --local` with a plain `Gemfile` (`gem "spin-webpush"`, no `require:` override), asserts `Bundler.require` defines the exact constant and version, and checks both require orders execute initialization exactly once, and checks the installed gem ships `sig/spin_webpush.rbs`.
5. Scaffolds an independent sibling Spinel app (`spin new consumer && spin add spin-webpush --path ...`), tests each literal `require` spelling via `spin run`, and compares stdout and exit status against the installed CRuby gem.

## Package layout (one implementation)

| File | Responsibility |
| --- | --- |
| `lib/spin_webpush.rb` | Canonical `SpinWebpush` implementation |
| `lib/spin-webpush.rb` | `require_relative "spin_webpush"` for plain `Bundler.require` |
| `spin-webpush.rb` | `require_relative "lib/spin_webpush"` for `spin` package default `require "spin-webpush"` |
| `spin_webpush.rb` | `require_relative "lib/spin_webpush"` for explicit native `require "spin_webpush"` |
| `spin.toml` | Spinel package manifest (`[package]` name and version) |
| `sig/spin_webpush.rbs` | Handwritten RBS signatures for the public API, shipped in the gem |
| `spin-webpush.gemspec` | RubyGems package specification (works before first git commit) |
| `test/spin_webpush_test.rb` | Pure Spinel-compilable parity test (CRuby-only tooling stays in `bin/verify`) |

For single-word gem names without hyphens (for example `mylib`), `bin/new-gem` omits the redundant hyphenated forwarding files automatically.

## Type signatures (RBS)

Every gem made from this template ships handwritten RBS signatures for its public API in `sig/spin_webpush.rbs` (`bin/new-gem` renames it with the gem). Editors and type checkers that read RBS pick them up from the installed gem, and `bin/verify` needs the `rbs` gem (`gem install rbs`) to validate them.

Spinel can take them too, with `--rbs`. It trusts a signature and emits native code from it, so a wrong signature is a wrong native program. Build with `--strict-rbs`: it refuses a build where the code contradicts a signature or silently drops one, which a plain `--rbs` build ignores. `-DSP_RBS_CHECK` in the C flags also aborts when a value reaches a signed slot with another type at run time. `bin/verify` builds the parity test that way:

```sh
spinel --strict-require --rbs sig --strict-rbs --cc="cc -DSP_RBS_CHECK" -I lib test/spin_webpush_test.rb -o build/test/spin_webpush_test_rbs
```

Conventions, from the Ruby Spins gems that adopted RBS:

- Write the signature from the code, and change both together. Keep the run-time checks in the code: a signed build still passes nil and values whose type is known only at run time.
- In Spinel, `untyped` (and a union such as `:a | :b`) pins a slot to a boxed value. An interface (`_Database`) or a generic method (`[T]`) is left to Spinel's own inference. Describe a dependency without signatures by an interface of the methods you call.
- Where `--strict-rbs` refuses a value that comes out of an untyped source (a database row, a header), convert it at the source (`.to_i`) when the value stays the same, or declare the slot `untyped`.
- `spinel_rbs_extract sig` prints the seed each signature becomes.

## Compatibility & tested revisions

Report only verified combinations here. Distinguish upstream `matz/spinel` releases from fork builds.

| Runtime | Revision / tag | OS & arch | Compiler | Verified checks |
| --- | --- | --- | --- | --- |
| CRuby | `4.0.10` (`a704b7cd95`) | macOS arm64 | — | Direct test, isolated gem install, `Bundler.require`, dual-order load |
| Spinel (fork pin) | `2026.11.29+5440` (`2cee0d012074`) | macOS arm64 | Apple clang 17.0.0 | `spin test`, sibling `--path` and `--git` consumer apps |
| Spinel (upstream release) | `2026.11.29` (`355f03cb3c2b`) | Linux amd64, macOS arm64 | System `cc` | Configured in `.github/workflows/ci.yml` (verified in CI) |

### Upstream Spinel references (pinned to `2026.11.29`)

- [Library workflow (`docs/spin.md`)](https://github.com/matz/spinel/blob/355f03cb3c2b2fa2ce345dce8986419a0e8b815d/docs/spin.md#starting-a-library)
- [Limitations (`docs/limitations.md`)](https://github.com/matz/spinel/blob/355f03cb3c2b2fa2ce345dce8986419a0e8b815d/docs/limitations.md)
- [`require` resolution (`docs/require.md`)](https://github.com/matz/spinel/blob/355f03cb3c2b2fa2ce345dce8986419a0e8b815d/docs/require.md)
- [Upstream contribution guidance (`CONTRIBUTING.md`)](https://github.com/matz/spinel/blob/355f03cb3c2b2fa2ce345dce8986419a0e8b815d/CONTRIBUTING.md)

### Known gaps

- `spin` resolves package root requires relative to the package root, while RubyGems/Bundler resolves from `lib/`. Keeping the thin root and `lib/` forwarding files bridges both worlds with one implementation.
- Dynamic `require` expressions and runtime `$LOAD_PATH` mutations are unsupported under Spinel AOT (`--strict-require` / `spin build`); keep every `require` literal.
- Publishing to `spin-index` stays manual.

## Releasing

Pushing a `vX.Y.Z` tag runs `.github/workflows/release.yml`: it pushes the gem to RubyGems and creates the GitHub release from `CHANGELOG.md`, so the two never drift.

Before the first release:

1. Add a [pending trusted publisher](https://rubygems.org/profile/oidc/pending_trusted_publishers) for the gem: this repository, workflow `release.yml`, no environment.
2. Set the repository variable `RUBYGEMS_OWNER` to the account ID that page shows: `gh variable set RUBYGEMS_OWNER --body ID`. RubyGems refuses to create a gem without it.

## License

MIT — see [LICENSE](LICENSE).
