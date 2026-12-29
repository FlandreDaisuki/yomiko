-- Check variant_publish_candidates against variant_publish_revision_projection.
-- Create variant_publish_projection_guard and prepare identity_reconcile_extra_gid
-- and variant_publish_component_owner for the first identity reconciliation.
-- This step changes only temporary tables.

-- The same bounded graph projection validates the staged snapshot and the live
-- database.  No current projection is changed until this guard passes.
CREATE TEMP TABLE variant_publish_projection_guard(
  conflict_count INTEGER NOT NULL CHECK (conflict_count = 0)
);
INSERT INTO variant_publish_projection_guard(conflict_count)
  SELECT
    (SELECT COUNT(*) FROM variant_publish_candidates AS candidate
      WHERE json_extract(candidate.gdata_json, '$.token') IS NOT candidate.token)
    + (SELECT COUNT(*) FROM variant_publish_candidates AS candidate
      WHERE (json_extract(candidate.gdata_json, '$.title') IS NULL
          OR json_extract(candidate.gdata_json, '$.filecount') IS NULL
          OR json_extract(candidate.gdata_json, '$.tags') IS NULL)
        AND EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
                     WHERE json_extract(value,'$.kind') IN ('seed','uploader_revision')))
    + (SELECT COUNT(*) FROM variant_publish_revision_projection AS revision_projection
        JOIN variant_publish_candidates AS candidate
          ON candidate.gid = revision_projection.revision_gid
       WHERE revision_projection.ready = 0);

CREATE TEMP TABLE IF NOT EXISTS identity_reconcile_extra_gid(
  gid INTEGER PRIMARY KEY
);
INSERT OR IGNORE INTO identity_reconcile_extra_gid(gid)
  SELECT gid FROM variant_publish_candidates;
-- The first reconcile runs before publish components have owners.  Keep
-- an empty table available for its shared publish-scoped state builder;
-- the final reconcile below runs after this table is populated.
CREATE TEMP TABLE variant_publish_component_owner(
  component_gid INTEGER PRIMARY KEY,
  owner_group_id INTEGER NOT NULL
);
