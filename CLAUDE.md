# wsl-maint

## Agent skills

### Issue tracker

The owner tracks work as markdown files under `.scratch/<feature>/`, a local directory
that is not published. Outside contributors use GitHub issues. See `docs/agents/issue-tracker.md`.

### Triage labels

The five canonical roles, each label string equal to its name. See
`docs/agents/triage-labels.md`.

### Domain docs

Single-context. `GLOSSARY.md` at the repo root is the glossary of domain terms; there is
no `docs/adr/` yet. `README.md` and `docs/how-it-works.md` describe behaviour, and
`docs/agents/domain.md` describes how to read them.

### Coding standards

`CODING_STANDARDS.md`: rules every review checks a diff against, together with the
Pitfalls in `docs/how-it-works.md`. Read it before writing Windows-side or test code.
