-- Check the lease, seed membership, and gallery tokens before updating galleries.
-- Use :run_id, :job_id, :group_id, :owner, and :revision.
-- Create variant_publish_context, variant_publish_candidates, variant_publish_guard,
-- variant_publish_member_guard, and variant_publish_token_guard.
-- Save the prior membership and manual choices in variant_publish_old_confirmed_member
-- and variant_publish_decision_before.

CREATE TEMP TABLE variant_publish_context(
  run_id INTEGER PRIMARY KEY, policy_revision_id INTEGER NOT NULL
);
INSERT INTO variant_publish_context(run_id, policy_revision_id)
  SELECT run.id, policy.id
    FROM variant_discovery_runs AS run
    JOIN variant_jobs AS job ON job.id = run.job_id
    JOIN variant_groups AS grouped ON grouped.id = run.group_id
    JOIN variant_policy_revisions AS policy ON policy.is_active = 1
   WHERE run.id = :run_id AND run.job_id = :job_id
     AND run.group_id = :group_id AND run.phase = 'publish'
     AND run.status = 'running' AND run.lease_owner = :owner
     AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
     AND run.matching_revision = :revision
     AND job.status = 'leased' AND job.lease_owner = :owner
     AND grouped.identity_active = 1;
CREATE TEMP TABLE variant_publish_guard(
  singleton INTEGER NOT NULL CHECK(singleton = 1)
);
INSERT INTO variant_publish_guard(singleton)
  SELECT count(*) FROM variant_publish_context;
CREATE TEMP TABLE variant_publish_candidates AS
  SELECT candidate.*
    FROM variant_discovery_candidates AS candidate
   WHERE candidate.run_id = :run_id AND candidate.state = 'complete';
-- The preflight runs before BEGIN IMMEDIATE. Recheck the frozen seed
-- membership under the writer lock so a group edit cannot publish a
-- snapshot built from a stale member set.
CREATE TEMP TABLE variant_publish_member_guard(
  conflict_count INTEGER NOT NULL CHECK (conflict_count = 0)
);
INSERT INTO variant_publish_member_guard(conflict_count)
  SELECT CASE WHEN
    COALESCE((SELECT json_group_array(gid) FROM (
      SELECT member.gid
        FROM gallery_variants AS member
       WHERE member.group_id = :group_id
         AND member.membership_state = 'confirmed'
       ORDER BY member.gid)), '[]') IS NOT
    COALESCE((SELECT json_group_array(gid) FROM (
      SELECT DISTINCT candidate.gid
        FROM variant_publish_candidates AS candidate
       WHERE EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
                      WHERE json_extract(value,'$.kind') = 'seed')
       ORDER BY candidate.gid)), '[]')
    THEN 1 ELSE 0 END
   FROM variant_publish_context;
-- A GID is identified by its token.  Choosing MIN(token) here would
-- silently publish a mixed provider snapshot; reject the complete run
-- instead and let the worker refresh it from the provider.
CREATE TEMP TABLE variant_publish_token_guard(
  conflict_count INTEGER NOT NULL CHECK (conflict_count = 0)
);
INSERT INTO variant_publish_token_guard(conflict_count)
  SELECT count(*)
    FROM (
      SELECT gid
        FROM variant_publish_candidates
       GROUP BY gid
       HAVING COUNT(DISTINCT token) > 1
      UNION ALL
      SELECT candidate.gid
        FROM variant_publish_candidates AS candidate
        JOIN galleries AS existing ON existing.gid = candidate.gid
       WHERE existing.token IS NOT candidate.token
          OR existing.token IS NOT
               json_extract(candidate.gdata_json, '$.token')
    );
-- Capture the pre-publish membership authority.  Manual choices may
-- follow a provider revision terminal, but new/removed identity members
-- must not silently refresh their frozen member fingerprint.
CREATE TEMP TABLE variant_publish_old_confirmed_member(
  group_id INTEGER NOT NULL, gid INTEGER NOT NULL,
  PRIMARY KEY(group_id,gid)
);
INSERT INTO variant_publish_old_confirmed_member(group_id,gid)
  SELECT group_id,gid FROM gallery_variants
   WHERE membership_state='confirmed'
     AND EXISTS (SELECT 1 FROM variant_canonical_decisions AS decision
                  WHERE decision.group_id=gallery_variants.group_id
                    AND decision.status='active');
CREATE TEMP TABLE variant_publish_decision_before(
  group_id INTEGER PRIMARY KEY, decision_id INTEGER NOT NULL,
  canonical_gid INTEGER NOT NULL, fingerprint_valid INTEGER NOT NULL
);
INSERT INTO variant_publish_decision_before(
  group_id,decision_id,canonical_gid,fingerprint_valid)
  SELECT decision.group_id,decision.id,decision.canonical_gid,
         CASE WHEN EXISTS (SELECT 1 FROM gallery_variants AS selected
                            WHERE selected.group_id=decision.group_id
                              AND selected.gid=decision.canonical_gid
                              AND selected.membership_state='confirmed')
                AND decision.member_fingerprint=(
                  SELECT json_group_array(gid) FROM (
                    SELECT gid FROM gallery_variants
                     WHERE group_id=decision.group_id
                       AND membership_state='confirmed'
                     ORDER BY gid))
              THEN 1 ELSE 0 END
    FROM variant_canonical_decisions AS decision
   WHERE decision.status='active';

INSERT INTO galleries(
  gid, token, title, title_jpn, file_count, expunged, tags, rating,
  uploader, posted, filesize, thumb, first_gid, first_token,
  parent_gid, parent_token, current_gid, current_token,
  favorite_count, rating_count, popularity_fetched_at)
  SELECT candidate.gid,
         json_extract(candidate.gdata_json, '$.token'),
         json_extract(candidate.gdata_json, '$.title'),
         json_extract(candidate.gdata_json, '$.title_jpn'),
         json_extract(candidate.gdata_json, '$.filecount'),
         CASE json_extract(candidate.gdata_json, '$.expunged')
           WHEN 1 THEN 1 ELSE 0 END,
         json(json_extract(candidate.gdata_json, '$.tags')),
         json_extract(candidate.gdata_json, '$.rating'),
         json_extract(candidate.gdata_json, '$.uploader'),
         json_extract(candidate.gdata_json, '$.posted'),
         json_extract(candidate.gdata_json, '$.filesize'),
         json_extract(candidate.gdata_json, '$.thumb'),
         json_extract(candidate.gdata_json, '$.first_gid'),
         json_extract(candidate.gdata_json, '$.first_token'),
         json_extract(candidate.gdata_json, '$.parent_gid'),
         json_extract(candidate.gdata_json, '$.parent_token'),
         json_extract(candidate.gdata_json, '$.current_gid'),
         json_extract(candidate.gdata_json, '$.current_token'),
         json_extract(candidate.popularity_json, '$.favorite_count'),
         json_extract(candidate.popularity_json, '$.rating_count'),
         json_extract(candidate.popularity_json, '$.popularity_fetched_at')
    FROM variant_publish_candidates AS candidate
   WHERE EXISTS (SELECT 1 FROM variant_publish_context)
ON CONFLICT(gid) DO UPDATE SET
  token = excluded.token, title = excluded.title,
  title_jpn = excluded.title_jpn, file_count = excluded.file_count,
  expunged = excluded.expunged, tags = excluded.tags,
  rating = excluded.rating,
  uploader = excluded.uploader, posted = excluded.posted,
  filesize = excluded.filesize, thumb = excluded.thumb,
  first_gid = excluded.first_gid, first_token = excluded.first_token,
  parent_gid = excluded.parent_gid, parent_token = excluded.parent_token,
  current_gid = excluded.current_gid, current_token = excluded.current_token,
  favorite_count = excluded.favorite_count,
  rating_count = excluded.rating_count,
  popularity_fetched_at = excluded.popularity_fetched_at,
  updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now');
