# Database update files

`../schema.sql` is the whole database as of the current template version, for a **new, empty** project. It
can't be run again on a database that's already in use.

There are no update files yet. This folder will hold the changes between versions, for a database that's **already running**. Each file:
- is numbered (`0001_…`, `0002_…`) and must be applied in order;
- may contain the same placeholders as `schema.sql` (time zone, units), so run `node configure.mjs` from the
  repository root and apply the rendered copy in `worker/build/migrations/`;
- records itself in `public.template_migrations` as its last statement, and is written so running it twice
  does no harm.

## Upgrading an existing database

1. See what this database already has:
   ```sql
   select id, applied_at from public.template_migrations order by id;
   ```
2. Run each rendered file in `worker/build/migrations/` that isn't listed, lowest number first (Supabase SQL
   editor, or ask Claude to run them through the Supabase connector).
3. Check `CHANGELOG.md` at the repository root for anything else the version needs (a Worker deploy, a KV
   refresh, a new secret).

## Adding a change to the template (maintainers)

Make the change in both places: add a new numbered file here (ending with its `insert into
public.template_migrations … on conflict do nothing`), and fold the same change into `../schema.sql`,
and insert its id into `template_migrations` at the end of that file. Then add a `CHANGELOG.md` entry that names the file.
