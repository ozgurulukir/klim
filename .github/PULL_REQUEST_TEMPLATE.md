# Pull request

## Summary

- What changed and why?

## Type of change

- [ ] Bug fix
- [ ] New feature
- [ ] Documentation / i18n
- [ ] Refactor / chore

## Verification

- [ ] `bundle exec ruby test/audit_manager_test.rb`
- [ ] Ruby syntax check (`ruby -c`) on modified files
- [ ] `shellcheck` (if shell scripts changed)
- [ ] `gem build klim.gemspec` (if gemspec/packaging changed)

## Checklist

- [ ] Changes stay strictly user-level (no `/etc`, `/var/log`, `/usr/local/bin`)
- [ ] External commands use `Open3` argument arrays without shell interpolation
- [ ] Docs updated (canonical English `*.md`, and Turkish `*.tr.md` / `locales/tr.yml` if applicable)
- [ ] No personal paths, credentials, or secrets included
