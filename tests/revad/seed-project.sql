-- Seed one project space so it shows up as a drive in
-- /graph/v1beta1/me/drives.
--
-- localfs has no CreateStorageSpace, so the projects manager
-- (pkg/projects/manager/sql) only serves projects that exist as rows in the
-- `projects` table. This script inserts one such row. It is idempotent.
--
-- Usage (PostgreSQL, as a user that can write the reva database):
--
--   psql -d reva -f tests/revad/seed-project.sql
--
-- Override the defaults with psql variables:
--
--   psql -d reva \
--     -v name=myProjectSpace \
--     -v owner=einstein \
--     -v readers=physics-lovers \
--     -v writers=quantum-lovers \
--     -v admins=sailing-lovers \
--     -f tests/revad/seed-project.sql
--
-- space_id is base32(<mount path>) with the padding kept:
--   base32("/projects") = F5YHE33KMVRXI4Y=
-- storage_id is the mount id, i.e. the mount path without the leading slash.
--
-- revad caches the project list, so restart it after seeding:
--   systemctl restart revad

\if :{?space_id}
\else
  \set space_id F5YHE33KMVRXI4Y=
\endif
\if :{?storage_id}
\else
  \set storage_id projects
\endif
\if :{?path}
\else
  \set path /projects
\endif
\if :{?name}
\else
  \set name myProjectSpace
\endif
\if :{?owner}
\else
  \set owner einstein
\endif
\if :{?readers}
\else
  \set readers physics-lovers
\endif
\if :{?writers}
\else
  \set writers quantum-lovers
\endif
\if :{?admins}
\else
  \set admins sailing-lovers
\endif
\if :{?description}
\else
  \set description project space
\endif

-- Every text column is set explicitly: the projects manager scans rows into
-- plain string fields, so a NULL in any of them fails the whole drive listing.
INSERT INTO projects (
  created_at, updated_at, deleted_at,
  space_id, storage_id, path, name, status,
  owner, readers, writers, admins, description,
  readme_path, thumbnail_path, archived_at, capabilities,
  user_provided_description, service_account, comments,
  snow_ticket, backup_job_id, initial_capacity_bytes
) VALUES (
  now(), now(), NULL,
  :'space_id', :'storage_id', :'path', :'name', 'active',
  :'owner', :'readers', :'writers', :'admins', :'description',
  '', '', NULL, '',
  '', '', '', '', '', 0
)
ON CONFLICT (space_id) DO NOTHING;

SELECT space_id, storage_id, path, name, status, owner, readers, writers, admins
FROM projects
WHERE space_id = :'space_id';
