-- Walk validated parent and current links in both directions. Only these
-- links connect revisions. The first reference is a consistency check.
DROP VIEW revision_members;
CREATE VIEW revision_members AS
WITH RECURSIVE
revision_walk(root_gid,gid) AS (
  SELECT gid,gid FROM galleries
  UNION
  SELECT walk.root_gid,target.gid
    FROM revision_walk AS walk
    JOIN galleries AS source ON source.gid=walk.gid
    JOIN galleries AS target
      ON (target.gid=source.parent_gid AND target.token=source.parent_token)
      OR (target.gid=source.current_gid AND target.token=source.current_token)
  UNION
  SELECT walk.root_gid,source.gid
    FROM revision_walk AS walk
    JOIN galleries AS target ON target.gid=walk.gid
    JOIN galleries AS source
      ON (source.parent_gid=target.gid AND source.parent_token=target.token)
      OR (source.current_gid=target.gid AND source.current_token=target.token)
),
component_member(gid,component_gid) AS MATERIALIZED (
  SELECT gid,CAST(MIN(root_gid) AS INTEGER) FROM revision_walk GROUP BY gid
),
-- Use the base columns for the cycle check. Expanding uploader_revision_edges
-- again here exceeds the SQLite 3.54.1 limit in variant_identity_group_review_state.
valid_edges(from_gid,to_gid,relation) AS MATERIALIZED (
  SELECT parent.gid,child.gid,'parent'
    FROM galleries AS child
    JOIN galleries AS parent ON parent.gid=child.parent_gid AND parent.token=child.parent_token
  UNION ALL
  SELECT predecessor.gid,replacement.gid,'current'
    FROM galleries AS predecessor
    JOIN galleries AS replacement
      ON replacement.gid=predecessor.current_gid AND replacement.token=predecessor.current_token
),
cycle_reach(start_gid,gid) AS (
  SELECT from_gid,to_gid FROM valid_edges
  UNION
  SELECT reach.start_gid,edge.to_gid
    FROM cycle_reach AS reach
    JOIN valid_edges AS edge ON edge.from_gid=reach.gid
),
-- Parent and current can describe the same pair. Count each relation
-- separately and keep one row per member before aggregating the component.
member_outgoing AS MATERIALIZED (
  SELECT member.component_gid,member.gid,
         COUNT(edge.from_gid) AS outgoing_count,
         COUNT(*) FILTER (WHERE edge.relation='parent') AS parent_count,
         COUNT(*) FILTER (WHERE edge.relation='current') AS current_count
    FROM component_member AS member
    LEFT JOIN valid_edges AS edge ON edge.from_gid=member.gid
   GROUP BY member.component_gid,member.gid
),
component_stats AS MATERIALIZED (
  SELECT component_gid,COUNT(*) AS component_size,
         COUNT(*) FILTER (WHERE outgoing_count=0) AS terminal_count,
         CAST(MIN(gid) FILTER (WHERE outgoing_count=0) AS INTEGER) AS terminal_gid,
         json_group_array(gid ORDER BY gid) AS component_gids,
         MAX(parent_count>1 OR current_count>1) AS has_branch,
         MAX(gid IN (SELECT start_gid FROM cycle_reach WHERE start_gid=gid)) AS has_cycle
    FROM member_outgoing
   GROUP BY component_gid
),
component_relations AS MATERIALIZED (
  SELECT member.component_gid,
         MAX(edge.blocked_reason='token_mismatch') AS token_mismatch,
         MAX(edge.blocked_reason='reference_incomplete') AS missing_reference,
         MAX(edge.blocked_reason IS NOT NULL) AS broken,
         MAX(edge.relation='first' AND edge.is_valid=1 AND target.gid IS NULL) AS first_outside,
         json_group_array(json_object(
           'from_gid',edge.from_gid,'to_gid',edge.to_gid,'relation',edge.relation)
           ORDER BY edge.from_gid,edge.to_gid,edge.relation)
           FILTER (WHERE edge.is_valid=1 AND edge.relation IN ('parent','current')) AS edge_provenance
    FROM component_member AS member
    JOIN uploader_revision_edges AS edge ON edge.source_gid=member.gid
    LEFT JOIN component_member AS target
      ON edge.relation='first' AND target.gid=edge.target_gid
     AND target.component_gid=member.component_gid
   GROUP BY member.component_gid
),
component_classification AS MATERIALIZED (
  SELECT stats.component_gid,stats.component_size,stats.terminal_gid,stats.component_gids,
         COALESCE(relations.edge_provenance,'[]') AS edge_provenance,
         CASE
           WHEN relations.token_mismatch THEN 'token_mismatch'
           WHEN relations.missing_reference THEN 'reference_incomplete'
           WHEN relations.broken THEN 'relation_conflict'
           WHEN stats.has_cycle THEN 'cycle'
           WHEN stats.has_branch THEN 'branch'
           WHEN stats.terminal_count<>1 THEN 'multiple_terminals'
           WHEN stats.component_size>1 AND relations.first_outside THEN 'relation_conflict'
           WHEN terminal.gid IS NULL THEN 'scope_incomplete'
           WHEN terminal.file_count IS NULL OR terminal.favorite_count IS NULL
             OR terminal.rating_count IS NULL THEN 'scoring_input_incomplete'
           WHEN json_valid(terminal.tags) IS NOT 1 THEN 'scope_incomplete'
           WHEN NOT EXISTS (SELECT 1 FROM json_each(terminal.tags) WHERE value='language:chinese')
             OR NOT EXISTS (SELECT 1 FROM json_each(terminal.tags) WHERE value='other:tankoubon')
             THEN 'scope_incomplete'
         END AS blocked_reason
    FROM component_stats AS stats
    LEFT JOIN component_relations AS relations ON relations.component_gid=stats.component_gid
    LEFT JOIN galleries AS terminal ON terminal.gid=stats.terminal_gid
)
SELECT member.gid,component.component_gid,component.component_size,component.terminal_gid,
       component.blocked_reason IS NULL AS ready,
       CASE WHEN member.gid=component.terminal_gid THEN 1 ELSE 0 END AS is_terminal,
       component.blocked_reason,component.component_gids,component.edge_provenance
  FROM component_member AS member
  JOIN component_classification AS component ON component.component_gid=member.component_gid;

DROP VIEW variant_identity_gid_class;
CREATE VIEW variant_identity_gid_class AS
WITH relevant(gid) AS (
    SELECT gid FROM variant_identity_active_membership
    UNION
    SELECT grouped.source_gid
      FROM variant_reviews AS review
      JOIN variant_groups AS grouped ON grouped.id = review.group_id
     WHERE review.review_type = 'candidate_identity'
       AND review.status = 'pending'
    UNION
    SELECT candidate_gid FROM variant_reviews
     WHERE review_type = 'candidate_identity'
       AND status = 'pending'
    UNION
    SELECT low_gid FROM gallery_identity_pairs
    UNION
    SELECT high_gid FROM gallery_identity_pairs
)
SELECT relevant.gid,
       CAST(COALESCE(active.class_gid,projection.terminal_gid,relevant.gid) AS INTEGER) AS class_gid,
       active.active_group_id,
       COALESCE(active.class_size,1) AS class_size,
       CAST(COALESCE(projection.terminal_gid,relevant.gid) AS INTEGER) AS terminal_gid,
       projection.component_gid,
       COALESCE(projection.ready=1 AND projection.is_terminal=1,0) AS is_scoreable_terminal
  FROM relevant
  LEFT JOIN current_revision_projection AS projection ON projection.revision_gid=relevant.gid
  LEFT JOIN variant_identity_active_membership AS active
    ON active.gid=COALESCE(projection.terminal_gid,relevant.gid);

DROP VIEW variant_identity_class_pair;
CREATE VIEW variant_identity_class_pair AS
SELECT CAST(MIN(low_class.class_gid, high_class.class_gid) AS INTEGER) AS low_class_gid,
       CAST(MAX(low_class.class_gid, high_class.class_gid) AS INTEGER) AS high_class_gid,
       'different_book' AS decision,
       MIN(pair.current_review_id) AS supporting_review_id
  FROM gallery_identity_pairs AS pair
  JOIN variant_reviews AS review ON review.id = pair.current_review_id
  JOIN variant_identity_gid_class AS low_class ON low_class.gid = pair.low_gid
  JOIN variant_identity_gid_class AS high_class ON high_class.gid = pair.high_gid
 WHERE review.status = 'resolved'
   AND review.decision = 'different_book'
   AND low_class.class_gid <> high_class.class_gid
   AND NOT (low_class.component_gid IS NOT NULL
            AND low_class.component_gid = high_class.component_gid)
 GROUP BY 1, 2;

DROP VIEW variant_identity_pending_candidate;
CREATE VIEW variant_identity_pending_candidate AS
WITH classified AS (
    SELECT review.id AS review_id,
           review.group_id,
           grouped.source_gid,
           review.candidate_gid,
           source_class.active_group_id AS source_active_group_id,
           candidate_class.active_group_id AS candidate_active_group_id,
           MIN(source_class.class_gid, candidate_class.class_gid) AS low_class_gid,
           MAX(source_class.class_gid, candidate_class.class_gid) AS high_class_gid,
           source_class.class_size AS source_class_size,
           candidate_class.class_size AS candidate_class_size,
           CASE WHEN grouped.identity_active = 1 THEN 1 ELSE 0 END AS owner_is_active,
           (source_class.is_scoreable_terminal AND candidate_class.is_scoreable_terminal) AS is_visible,
           review.superseded_at,
           CASE
             WHEN source_class.class_gid = candidate_class.class_gid
               THEN 'same_book'
             WHEN class_pair.decision = 'different_book'
               THEN 'different_book'
             ELSE NULL
           END AS implied_decision,
           class_pair.supporting_review_id
      FROM variant_reviews AS review
      JOIN variant_groups AS grouped ON grouped.id = review.group_id
      JOIN variant_identity_gid_class AS source_class
        ON source_class.gid = grouped.source_gid
      JOIN variant_identity_gid_class AS candidate_class
        ON candidate_class.gid = review.candidate_gid
      LEFT JOIN variant_identity_class_pair AS class_pair
        ON class_pair.low_class_gid = MIN(source_class.class_gid, candidate_class.class_gid)
       AND class_pair.high_class_gid = MAX(source_class.class_gid, candidate_class.class_gid)
     WHERE review.review_type = 'candidate_identity'
       AND review.status = 'pending'
)
SELECT classified.*,
       CASE WHEN classified.implied_decision IS NULL AND classified.is_visible = 1
            THEN ROW_NUMBER() OVER (
              PARTITION BY classified.low_class_gid, classified.high_class_gid
              ORDER BY classified.is_visible DESC,
                       classified.owner_is_active DESC, classified.review_id)
       END AS rank
  FROM classified;

DROP VIEW variant_identity_actionable_review;
CREATE VIEW variant_identity_actionable_review AS
SELECT review_id, group_id, source_gid, candidate_gid,
       low_class_gid, high_class_gid, source_class_size,
       candidate_class_size, owner_is_active,
       source_active_group_id, candidate_active_group_id
  FROM variant_identity_pending_candidate
 WHERE implied_decision IS NULL AND is_visible = 1 AND rank = 1
   AND superseded_at IS NULL;

DROP VIEW variant_identity_group_review_state;
CREATE VIEW variant_identity_group_review_state AS
-- Include the original owner even if its group is now inactive.
WITH actionable AS MATERIALIZED (
    SELECT group_id, source_active_group_id, candidate_active_group_id
      FROM variant_identity_actionable_review
)
SELECT grouped.id AS group_id,
       CASE
         WHEN EXISTS (
           SELECT 1
             FROM actionable AS a
            WHERE grouped.id IN (a.group_id, a.source_active_group_id, a.candidate_active_group_id)
         )
           THEN 'candidate_pending'
         WHEN EXISTS (
           SELECT 1 FROM variant_reviews AS winner
           JOIN variant_identity_review_visibility AS visibility ON visibility.review_id = winner.id
          WHERE winner.group_id = grouped.id
            AND winner.review_type = 'winner'
            AND winner.status = 'pending'
            AND winner.superseded_at IS NULL
            AND grouped.desired_rating = 11
            AND visibility.is_visible = 1
         ) THEN 'winner_pending'
         ELSE 'none' END AS review_state
  FROM variant_groups AS grouped;
