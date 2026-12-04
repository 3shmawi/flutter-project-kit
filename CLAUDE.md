# flutter-project-kit

Generates Flutter apps (`new_project.sh`) from `templates/`. The rules for
the apps themselves live in `templates/base/CLAUDE.md`; this file is for
work on the kit.

## Checks before a PR
```bash
bash -n new_project.sh setup_kit_repo.sh .github/scripts/*.sh   # syntax
pipx run zizmor==1.31.1 --min-severity low .github/workflows \
  templates/*/.github/workflows templates/*/*/.github/workflows templates/base/.github/actions
```
CI (**Validate kit**) generates real apps for several option sets and
builds them; its macOS job takes ~30 min.

## Ship it yourself (`.claude/skills/ship/`)
A finished change is merged, not left as a PR. Without asking: push, open
the PR, wait for every CI check, fix what fails (root cause, never by
skipping or weakening a check) and push again, then squash-merge once all
checks on the head commit are green. Stop and report only after 3 failed
fix attempts on the same check, a decision only the owner can make, or a
reviewer asking for changes.

Conventional Commits for PR titles (they are the squash commit). Add a
`CHANGELOG.md` → "Unreleased" entry for anything apps get.
