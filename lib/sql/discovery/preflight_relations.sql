-- Use one read snapshot for this step and preflight_block.sql.
-- Complete candidates for :run_id replace the stored rows for the same GID.
-- Keep duplicate GIDs so that the block check can detect different tokens.
CREATE TEMP TABLE preflight_rows AS
WITH staged AS MATERIALIZED (
  SELECT gid,token,origin_json,gdata_json,popularity_json
    FROM variant_discovery_candidates
   WHERE run_id=:run_id AND state='complete'
)
SELECT candidate.gid,candidate.token,1 AS staged,
       COUNT(*) OVER (PARTITION BY candidate.gid)>1 AS duplicate_gid,
       stored.gid IS NOT NULL AND
         (stored.token IS NOT candidate.token OR
          stored.token IS NOT json_extract(candidate.gdata_json,'$.token')) AS token_changed,
       EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
                WHERE json_extract(value,'$.kind') IN ('seed','uploader_revision')) AS needs_score,
       json_extract(candidate.gdata_json,'$.first_gid') AS first_gid,
       json_extract(candidate.gdata_json,'$.first_token') AS first_token,
       json_extract(candidate.gdata_json,'$.parent_gid') AS parent_gid,
       json_extract(candidate.gdata_json,'$.parent_token') AS parent_token,
       json_extract(candidate.gdata_json,'$.current_gid') AS current_gid,
       json_extract(candidate.gdata_json,'$.current_token') AS current_token,
       json_extract(candidate.gdata_json,'$.filecount') AS file_count,
       json_extract(candidate.gdata_json,'$.tags') AS tags,
       json_extract(candidate.popularity_json,'$.favorite_count') AS favorite_count,
       json_extract(candidate.popularity_json,'$.rating_count') AS rating_count
  FROM staged AS candidate
  LEFT JOIN galleries AS stored ON stored.gid=candidate.gid
UNION ALL
SELECT gid,token,0,0,0,0,first_gid,first_token,parent_gid,parent_token,
       current_gid,current_token,file_count,tags,favorite_count,rating_count
  FROM galleries
 WHERE NOT EXISTS (SELECT 1 FROM staged WHERE staged.gid=galleries.gid);
CREATE INDEX preflight_rows_gid ON preflight_rows(gid,token);

-- Validate each reference once. The stored token can differ from the token
-- in this run. Keep the two checks separate for the publication guard.
CREATE TEMP TABLE preflight_relations AS
WITH pairs(source_gid,relation,target_gid,target_token) AS (
  SELECT gid,'first',first_gid,first_token FROM preflight_rows
  UNION ALL SELECT gid,'parent',parent_gid,parent_token FROM preflight_rows
  UNION ALL SELECT gid,'current',current_gid,current_token FROM preflight_rows
)
SELECT pair.source_gid,pair.relation,pair.target_gid,
       pair.target_gid IS NULL OR pair.target_token IS NULL AS incomplete,
       stored.gid IS NOT NULL AND stored.token IS NOT pair.target_token AS token_changed,
       pair.target_gid IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM preflight_rows WHERE gid=pair.target_gid
       ) AS missing,
       pair.target_gid IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM preflight_rows WHERE gid=pair.target_gid AND token IS pair.target_token
       ) AS unmatched
  FROM pairs AS pair
  LEFT JOIN galleries AS stored ON stored.gid=pair.target_gid
 WHERE pair.target_gid IS NOT NULL OR pair.target_token IS NOT NULL;
