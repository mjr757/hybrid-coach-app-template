# Changelog

What changed in each version of the template, and what someone already running it needs to do to pick it up.
Newest first. Each entry says which parts it touches:

- **Worker**: code in `worker/src` or `worker/scripts`. Pick it up with `node configure.mjs`, then
  `npx wrangler deploy` from `worker/`.
- **Database**: needs the numbered update files listed in the entry (see
  `worker/supabase/migrations/README.md`). New projects get them from `schema.sql` automatically.
- **Coaching files**: routines, analytics framework, card builder, injury tracker, design system. Compare
  with your own copies and keep your changes; these files are yours once you fill them in.
- **Docs**: `STARTER_KIT.md`, `SETUP.md`, READMEs. Nothing to run.
- **Config**: a key added to or removed from `coach.config.json`.

Each version is a git tag (`v1.0`, `v1.1`, …). To see everything that changed since yours:
`git diff v1.0 v1.1 --stat` (or on GitHub, compare the two tags). Tags are also listed under the repository's Tags.

An easy way to upgrade: give your Claude this file and your current version and say "bring my setup up to the
latest template version, keeping my own changes".

## v1.0 (2027-01-01)
First public version: starter kit, setup guide, blank coaching project, Worker, Hub, database schema and a plain
starter theme.
