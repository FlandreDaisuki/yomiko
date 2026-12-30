-- Return the highest priority block and its count, or no row if ready.
-- Only components that contain a complete candidate can block :run_id.
WITH RECURSIVE
valid_edges(from_gid,to_gid,relation) AS MATERIALIZED (
  SELECT CAST(CASE WHEN relation='parent' THEN target_gid ELSE source_gid END AS INTEGER),
         CAST(CASE WHEN relation='parent' THEN source_gid ELSE target_gid END AS INTEGER),
         relation
    FROM preflight_relations
   WHERE relation IN ('parent','current') AND NOT incomplete AND NOT unmatched
),
neighbors(source_gid,target_gid) AS (
  SELECT from_gid,to_gid FROM valid_edges
  UNION SELECT to_gid,from_gid FROM valid_edges
),
walk(root_gid,gid) AS (
  SELECT gid,gid FROM preflight_rows WHERE staged
  UNION
  SELECT walk.root_gid,edge.target_gid
    FROM walk JOIN neighbors AS edge ON edge.source_gid=walk.gid
),
-- A chain can start at several candidates. Use the lowest GID in the
-- full chain, including stored members that are absent from this run.
members AS MATERIALIZED (
  SELECT DISTINCT gid,CAST(MIN(gid) OVER (PARTITION BY root_gid) AS INTEGER) AS component_gid
    FROM walk
),
cycle_reach(start_gid,gid) AS (
  SELECT edge.from_gid,edge.to_gid
    FROM members JOIN valid_edges AS edge ON edge.from_gid=members.gid
  UNION
  SELECT reach.start_gid,edge.to_gid
    FROM cycle_reach AS reach JOIN valid_edges AS edge ON edge.from_gid=reach.gid
),
outgoing AS (
  SELECT from_gid,COUNT(*) FILTER (WHERE relation='parent')>1 OR
                  COUNT(*) FILTER (WHERE relation='current')>1 AS branched
    FROM valid_edges GROUP BY from_gid
),
-- A gallery can have multiple references. Count each terminal only once.
-- A first reference can point outside the walk. It never joins two chains.
components AS MATERIALIZED (
  SELECT member.component_gid,
         MAX(row.duplicate_gid) AS duplicate_gid,
         MAX(row.staged AND ref.incomplete) AS incomplete_pair,
         MAX(row.token_changed OR (row.staged AND ref.token_changed)) AS token_changed,
         MAX(row.staged AND ref.missing) AS missing_reference,
         MAX(row.token_changed OR ref.unmatched) AS token_conflict,
         MAX(ref.incomplete OR ref.unmatched) AS broken_reference,
         MAX(member.gid IN (SELECT start_gid FROM cycle_reach WHERE start_gid=gid)) AS cycle,
         MAX(outgoing.branched) AS branch,
         COUNT(DISTINCT member.gid) FILTER (WHERE outgoing.from_gid IS NULL) AS terminals,
         COUNT(DISTINCT member.gid)>1 AND MAX(
           ref.relation='first' AND NOT ref.incomplete AND NOT ref.missing
           AND target.component_gid IS NOT member.component_gid
         ) AS first_outside,
         MAX(row.needs_score) AS needs_score,
         MAX(row.file_count IS NULL OR row.favorite_count IS NULL OR row.rating_count IS NULL)
           FILTER (WHERE outgoing.from_gid IS NULL) AS missing_score,
         MAX(NOT EXISTS (SELECT 1 FROM json_each(row.tags) WHERE value='language:chinese')
             OR NOT EXISTS (SELECT 1 FROM json_each(row.tags) WHERE value='other:tankoubon'))
           FILTER (WHERE outgoing.from_gid IS NULL) AS missing_scope
    FROM members AS member
    JOIN preflight_rows AS row ON row.gid=member.gid
    LEFT JOIN outgoing ON outgoing.from_gid=member.gid
    LEFT JOIN preflight_relations AS ref ON ref.source_gid=member.gid
    LEFT JOIN members AS target ON ref.relation='first' AND target.gid=ref.target_gid
   GROUP BY member.component_gid
),
-- The smallest priority wins. The stored count includes all components
-- affected by that reason, even when a component has several problems.
blocks(priority,reason,blocked_count) AS (
  SELECT 5,'reference_incomplete',COUNT(*) FROM variant_discovery_candidates
   WHERE run_id=:run_id AND state='error'
  UNION ALL
  SELECT CASE WHEN MAX(duplicate_gid) THEN 10 ELSE 30 END,'token_mismatch',
         MAX(1,COUNT(*) FILTER (WHERE token_conflict)) FROM components
  HAVING MAX(duplicate_gid OR token_changed)
  UNION ALL
  SELECT CASE WHEN MAX(incomplete_pair) THEN 20 ELSE 44 END,'relation_conflict',
         MAX(1,COUNT(*) FILTER (WHERE broken_reference)) FROM components
  HAVING MAX(incomplete_pair OR first_outside)
  -- Without a provider error, a missing reference counts as one blocked run.
  UNION ALL SELECT 40,'reference_incomplete',1 WHERE EXISTS (
    SELECT 1 FROM components WHERE missing_reference)
  UNION ALL SELECT 41,'cycle',COUNT(*) FROM components WHERE cycle
  UNION ALL SELECT 42,'branch',COUNT(*) FROM components WHERE branch
  UNION ALL SELECT 43,'multiple_terminals',COUNT(*) FROM components WHERE terminals<>1
  UNION ALL SELECT 50,'scoring_input_incomplete',COUNT(*) FROM components
   WHERE needs_score AND missing_score
  UNION ALL SELECT 60,'scope_incomplete',COUNT(*) FROM components
   WHERE needs_score AND missing_scope
)
SELECT reason,blocked_count FROM blocks WHERE blocked_count>0 ORDER BY priority LIMIT 1;
