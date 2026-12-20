---
name: Upstream Spinel compatibility report
about: Minimal reproduction for a difference between CRuby and Spinel
---

## Summary

One sentence describing what worked on CRuby and failed or differed under Spinel.

## Environment

- Spinel (`spinel --version`):
- Ruby (`ruby --version`):
- OS & architecture (`uname -sm`):
- C compiler (`cc --version`):

## Minimal reproduction

Use synthetic data only. Keep the repro self-contained in one file.

```ruby
# repro.rb
```

## Commands

```sh
ruby repro.rb
spinel --strict-require repro.rb -o /tmp/repro && /tmp/repro
```

## Expected (CRuby) vs actual (Spinel)

- CRuby output / exit status:
- Spinel output / compile diagnostic / exit status:

## Upstream guidance

Before filing compiler issues upstream, review:
- https://github.com/matz/spinel/blob/master/docs/limitations.md
- https://github.com/matz/spinel/blob/master/CONTRIBUTING.md
