#!/usr/bin/env bash

# Source lib/common.sh first for heredoc_print.

# Emit one statement. Only evaluation-family queries expand identity links
# and include ordered edge evidence. All modes use the same revision rules.
variants_revision_projection_sql() {
  local projection_mode="${1:-evaluation}" evaluation_mode
  case "${projection_mode}" in
  status|status_publish|list) evaluation_mode=0 ;;
  evaluation|reconcile|resolve|resolve_identity|review|retention) evaluation_mode=1 ;;
  *) return 2 ;;
  esac

  printf '%s\n' 'WITH RECURSIVE'
  variants_revision_seed_sql "${projection_mode}"
  heredoc_print <<'SQL'
revision_walk(root_gid,gid,phase) AS MATERIALIZED (
  SELECT gid,gid,0 FROM revision_seed WHERE gid IS NOT NULL
  UNION
  SELECT walk.root_gid,target.gid,walk.phase
    FROM revision_walk AS walk
    JOIN galleries AS source ON source.gid=walk.gid
    JOIN galleries AS target
      ON (target.gid=source.parent_gid AND target.token=source.parent_token)
      OR (target.gid=source.current_gid AND target.token=source.current_token)
  UNION
  SELECT walk.root_gid,source.gid,walk.phase
    FROM revision_walk AS walk
    JOIN galleries AS target ON target.gid=walk.gid
    JOIN galleries AS source
      ON (source.parent_gid=target.gid AND source.parent_token=target.token)
      OR (source.current_gid=target.gid AND source.current_token=target.token)
SQL
  if ((evaluation_mode)); then
    variants_revision_identity_walk_sql "${projection_mode}"
  fi
  variants_revision_components_sql "${evaluation_mode}"
}

variants_revision_seed_sql() {
  local projection_mode="$1"
  case "${projection_mode}" in
  review|resolve|resolve_identity)
    heredoc_print <<'SQL'
selected_review AS MATERIALIZED (
  SELECT grouped.source_gid,review.candidate_gid,review.review_type,review.choices_json
    FROM variant_reviews AS review
    JOIN variant_groups AS grouped ON grouped.id=review.group_id
   WHERE review.status='pending'
SQL
    if [[ "${projection_mode}" == review ]]; then
      heredoc_print <<'SQL'
     AND (review.review_type='candidate_identity'
       OR (review.review_type='winner' AND review.superseded_at IS NULL
           AND grouped.identity_active=1 AND grouped.desired_rating=11))
SQL
    else
      heredoc_print <<'SQL'
     AND review.id=:review_id AND review.superseded_at IS NULL
SQL
    fi
    printf '%s\n' '),'
    ;;
  esac

  printf '%s\n' 'revision_seed(gid) AS MATERIALIZED ('
  case "${projection_mode}" in
  status|list)
    heredoc_print <<'SQL'
  SELECT gallery.gid FROM json_each(:requested_gids) AS requested
    JOIN galleries AS gallery ON gallery.gid=CAST(requested.value AS INTEGER)
SQL
    ;;
  status_publish)
    heredoc_print <<'SQL'
  SELECT requested.gid FROM variant_publish_scope_gid AS requested
   WHERE EXISTS (SELECT 1 FROM galleries AS gallery WHERE gallery.gid=requested.gid)
SQL
    ;;
  evaluation)
    heredoc_print <<'SQL'
  SELECT source_gid FROM variant_groups WHERE id=:group_id
  UNION
  SELECT gid FROM gallery_variants
   WHERE group_id=:group_id AND membership_state='confirmed'
  UNION
  SELECT CAST(choice.value AS INTEGER)
    FROM variant_reviews AS review
    JOIN json_each(review.choices_json) AS choice
   WHERE review.group_id=:group_id AND review.review_type='winner'
     AND review.status='pending' AND review.superseded_at IS NULL
     AND json_type(choice.value)='integer'
SQL
    ;;
  retention)
    heredoc_print <<'SQL'
  SELECT source_gid FROM variant_groups
   WHERE id IN (SELECT group_id FROM variant_retention_target_group)
  UNION
  SELECT gid FROM gallery_variants
   WHERE group_id IN (SELECT group_id FROM variant_retention_target_group)
     AND membership_state='confirmed'
SQL
    ;;
  reconcile)
    heredoc_print <<'SQL'
  SELECT member.gid
    FROM gallery_variants AS member
    JOIN variant_groups AS grouped
      ON grouped.id=member.group_id AND grouped.identity_active=1
   WHERE member.membership_state='confirmed'
  UNION
  SELECT grouped.source_gid
    FROM variant_reviews AS review
    JOIN variant_groups AS grouped ON grouped.id=review.group_id
   WHERE review.review_type IN ('candidate_identity','winner')
  UNION
  SELECT candidate_gid FROM variant_reviews WHERE review_type='candidate_identity'
  UNION
  SELECT low_gid FROM gallery_identity_pairs
  UNION
  SELECT high_gid FROM gallery_identity_pairs
  UNION
  SELECT CAST(choice.value AS INTEGER)
    FROM variant_reviews AS review
    JOIN json_each(review.choices_json) AS choice
   WHERE review.review_type='winner' AND json_type(choice.value)='integer'
  UNION
  SELECT gid FROM identity_reconcile_extra_gid
SQL
    ;;
  review|resolve|resolve_identity)
    heredoc_print <<'SQL'
  SELECT source_gid FROM selected_review
  UNION
  SELECT candidate_gid FROM selected_review
  UNION
  SELECT CAST(choice.value AS INTEGER)
    FROM selected_review AS review
    JOIN json_each(review.choices_json) AS choice
   WHERE review.review_type='winner' AND json_type(choice.value)='integer'
SQL
    if [[ "${projection_mode}" != review ]]; then
      printf '%s\n' '  UNION SELECT :canonical_gid WHERE :canonical_gid>0'
    fi
    if [[ "${projection_mode}" == resolve_identity ]]; then
      printf '%s\n' '  UNION SELECT gid FROM identity_reconcile_scope_gid'
    fi
    ;;
  esac
  printf '%s\n' '),'
}

# Each identity hop starts a new revision root. Only the original roots
# (phase 0) can expand review and pair links. Both phases follow members.
variants_revision_identity_walk_sql() {
  local projection_mode="$1"
  if [[ "${projection_mode}" == evaluation ]]; then
    heredoc_print <<'SQL'
  UNION
  SELECT owner.source_gid,owner.source_gid,1
    FROM revision_walk AS walk
    JOIN variant_reviews AS review
      ON review.review_type='candidate_identity'
     AND review.status='pending'
    JOIN variant_groups AS owner ON owner.id=review.group_id
   WHERE walk.phase=0
     AND (review.group_id=:group_id
       OR owner.source_gid=walk.gid
       OR review.candidate_gid=walk.gid
       OR EXISTS (
            SELECT 1 FROM gallery_variants AS reviewed_member
             WHERE reviewed_member.group_id=review.group_id
               AND reviewed_member.membership_state='confirmed'
               AND reviewed_member.gid=walk.gid)
       OR EXISTS (
            SELECT 1 FROM gallery_identity_pairs AS pair
             WHERE (pair.low_gid=walk.gid OR pair.high_gid=walk.gid)
               AND (owner.source_gid IN (pair.low_gid,pair.high_gid)
                 OR review.candidate_gid IN (pair.low_gid,pair.high_gid))))
     AND owner.source_gid IS NOT NULL
  UNION
  SELECT review.candidate_gid,review.candidate_gid,1
    FROM revision_walk AS walk
    JOIN variant_reviews AS review
      ON review.review_type='candidate_identity'
     AND review.status='pending'
   WHERE walk.phase=0
     AND review.candidate_gid IS NOT NULL
     AND (review.group_id=:group_id
       OR EXISTS (
            SELECT 1 FROM variant_groups AS owner
             WHERE owner.id=review.group_id
               AND owner.source_gid=walk.gid)
       OR review.candidate_gid=walk.gid
       OR EXISTS (
            SELECT 1 FROM gallery_variants AS reviewed_member
             WHERE reviewed_member.group_id=review.group_id
               AND reviewed_member.membership_state='confirmed'
               AND reviewed_member.gid=walk.gid)
       OR EXISTS (
            SELECT 1 FROM gallery_identity_pairs AS pair
             WHERE (pair.low_gid=walk.gid OR pair.high_gid=walk.gid)
               AND review.candidate_gid IN (pair.low_gid,pair.high_gid)))
SQL
  fi
  heredoc_print <<'SQL'
  UNION
  SELECT pair.low_gid,pair.low_gid,1
    FROM revision_walk AS walk
    JOIN gallery_identity_pairs AS pair
      ON pair.low_gid=walk.gid OR pair.high_gid=walk.gid
   WHERE walk.phase=0
  UNION
  SELECT pair.high_gid,pair.high_gid,1
    FROM revision_walk AS walk
    JOIN gallery_identity_pairs AS pair
      ON pair.low_gid=walk.gid OR pair.high_gid=walk.gid
   WHERE walk.phase=0
  UNION
  SELECT member.gid,member.gid,1
    FROM revision_walk AS walk
    JOIN gallery_variants AS endpoint
      ON endpoint.gid=walk.gid
     AND endpoint.membership_state='confirmed'
    JOIN variant_groups AS grouped
      ON grouped.id=endpoint.group_id
     AND grouped.identity_active=1
    JOIN gallery_variants AS member
      ON member.group_id=grouped.id
     AND member.membership_state='confirmed'
SQL
}

# Each root covers one complete revision component. The lowest member
# can be outside the seed set. Several roots can reach the same component.
variants_revision_components_sql() {
  local include_evidence="$1"
  heredoc_print <<'SQL'
),
component_member AS MATERIALIZED (
  SELECT DISTINCT gid,CAST(MIN(gid) OVER (PARTITION BY root_gid) AS INTEGER) AS component_gid
    FROM revision_walk
),
relation_edges AS MATERIALIZED (
  SELECT member.component_gid,edge.relation,edge.target_gid,edge.blocked_reason,
         edge.is_valid,edge.from_gid,edge.to_gid
    FROM component_member AS member
    JOIN uploader_revision_edges AS edge ON edge.source_gid=member.gid
),
valid_edges AS MATERIALIZED (
  -- Restore integer affinity after the reference and token checks.
  SELECT CAST(from_gid AS INTEGER) AS from_gid,
         CAST(to_gid AS INTEGER) AS to_gid,relation
    FROM relation_edges
   WHERE is_valid=1 AND relation IN ('parent','current')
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
  SELECT edge.component_gid,
         MAX(edge.blocked_reason='token_mismatch') AS token_mismatch,
         MAX(edge.blocked_reason='reference_incomplete') AS missing_reference,
         MAX(edge.blocked_reason IS NOT NULL) AS broken,
         MAX(edge.relation='first' AND edge.is_valid=1 AND target.gid IS NULL) AS first_outside,
SQL
  if ((include_evidence)); then
    heredoc_print <<'SQL'
         json_group_array(json_object(
           'from_gid',edge.from_gid,'to_gid',edge.to_gid,'relation',edge.relation)
           ORDER BY edge.from_gid,edge.to_gid,edge.relation)
           FILTER (WHERE edge.is_valid=1 AND edge.relation IN ('parent','current')) AS edge_provenance
SQL
  else
    printf '%s\n' '         NULL AS edge_provenance'
  fi
  heredoc_print <<'SQL'
    FROM relation_edges AS edge
    LEFT JOIN component_member AS target
      ON edge.relation='first' AND target.gid=edge.target_gid
     AND target.component_gid=edge.component_gid
   GROUP BY edge.component_gid
),
component_classification AS MATERIALIZED (
  SELECT stats.component_gid,stats.component_size,stats.terminal_gid,stats.component_gids,
         relations.edge_provenance,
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
),
revision_projection AS MATERIALIZED (
  SELECT member.gid AS revision_gid,component.terminal_gid,
         component.component_gid,component.component_size,
         component.blocked_reason IS NULL AS ready,
         CASE WHEN member.gid=component.terminal_gid THEN 1 ELSE 0 END AS is_terminal,
         component.blocked_reason,component.component_gids
SQL
  if ((include_evidence)); then
    printf '%s\n' "         ,COALESCE(component.edge_provenance,'[]') AS edge_provenance"
  fi
  heredoc_print <<'SQL'
    FROM component_member AS member
    JOIN component_classification AS component ON component.component_gid=member.component_gid
)
SQL
}

# Emit the non-recursive identity/review projection after a caller has
# materialized target-seeded revision_projection and
# scoreable_revision_terminals TEMP views.
variants_review_identity_projection_sql() {
  heredoc_print <<'SQL'
WITH
identity_active_membership AS MATERIALIZED (
  SELECT member.gid,
         MIN(member.gid) OVER (PARTITION BY member.group_id) AS class_gid,
         COUNT(*) OVER (PARTITION BY member.group_id) AS class_size
    FROM gallery_variants AS member
    JOIN variant_groups AS grouped
      ON grouped.id=member.group_id AND grouped.identity_active=1
   WHERE member.membership_state='confirmed'
     AND EXISTS (SELECT 1 FROM scoreable_revision_terminals AS scoreable
                  WHERE scoreable.gid=member.gid)
),
identity_gid_class AS MATERIALIZED (
  SELECT projection.revision_gid AS gid,
         CAST(COALESCE(active.class_gid,projection.terminal_gid,projection.revision_gid)
              AS INTEGER) AS class_gid,
         COALESCE(active.class_size,1) AS class_size,
         projection.component_gid,
         projection.ready=1 AND projection.is_terminal=1 AS is_scoreable_terminal
    FROM revision_projection AS projection
    LEFT JOIN identity_active_membership AS active
      ON active.gid=COALESCE(projection.terminal_gid,projection.revision_gid)
),
winner_visibility AS MATERIALIZED (
  SELECT review.id AS review_id,
         EXISTS (SELECT 1 FROM scoreable_revision_terminals WHERE gid=grouped.source_gid)
         AND NOT EXISTS (
           SELECT 1 FROM json_each(review.choices_json) AS choice
            WHERE json_type(choice.value)<>'integer'
               OR NOT EXISTS (
                 SELECT 1 FROM scoreable_revision_terminals
                  WHERE gid=CAST(choice.value AS INTEGER))
         ) AS is_visible
    FROM variant_reviews AS review
    JOIN variant_groups AS grouped ON grouped.id=review.group_id
   WHERE review.review_type='winner' AND review.status='pending'
     AND review.superseded_at IS NULL
     AND grouped.identity_active=1 AND grouped.desired_rating=11
),
-- Same-class pairs can support a merge. Only a decision across two
-- distinct revision components can separate different classes.
identity_class_pair AS MATERIALIZED (
  SELECT CAST(MIN(low_class.class_gid,high_class.class_gid) AS INTEGER) AS low_class_gid,
         CAST(MAX(low_class.class_gid,high_class.class_gid) AS INTEGER) AS high_class_gid,
         MIN(pair.current_review_id) AS supporting_review_id
    FROM gallery_identity_pairs AS pair
    JOIN variant_reviews AS review ON review.id=pair.current_review_id
    JOIN identity_gid_class AS low_class ON low_class.gid=pair.low_gid
    JOIN identity_gid_class AS high_class ON high_class.gid=pair.high_gid
   WHERE (review.decision='same_book' AND low_class.class_gid=high_class.class_gid)
      OR (review.status='resolved' AND review.decision='different_book'
          AND low_class.class_gid<>high_class.class_gid
          AND NOT (low_class.component_gid IS NOT NULL
                   AND low_class.component_gid=high_class.component_gid))
   GROUP BY 1,2
),
identity_pending_candidate AS MATERIALIZED (
  SELECT classified.*,
         CASE WHEN classified.implied_decision IS NULL
                    AND classified.is_visible=1 THEN
           ROW_NUMBER() OVER (
             PARTITION BY classified.low_class_gid,classified.high_class_gid
             ORDER BY classified.is_visible DESC,
                      classified.owner_is_active DESC,classified.review_id)
         END AS rank
    FROM (
      SELECT review.id AS review_id,review.group_id,
             grouped.source_gid,review.candidate_gid,
             MIN(source_class.class_gid,candidate_class.class_gid) AS low_class_gid,
             MAX(source_class.class_gid,candidate_class.class_gid) AS high_class_gid,
             source_class.class_size AS source_class_size,
             candidate_class.class_size AS candidate_class_size,
             CASE WHEN grouped.identity_active=1 THEN 1 ELSE 0 END AS owner_is_active,
             source_class.is_scoreable_terminal AND candidate_class.is_scoreable_terminal AS is_visible,
             review.superseded_at,
             CASE WHEN source_class.class_gid=candidate_class.class_gid
                    THEN 'same_book'
                  WHEN class_pair.supporting_review_id IS NOT NULL
                    THEN 'different_book'
                  ELSE NULL END AS implied_decision,
             class_pair.supporting_review_id
        FROM variant_reviews AS review
        JOIN variant_groups AS grouped ON grouped.id=review.group_id
        JOIN identity_gid_class AS source_class
          ON source_class.gid=grouped.source_gid
        JOIN identity_gid_class AS candidate_class
          ON candidate_class.gid=review.candidate_gid
        LEFT JOIN identity_class_pair AS class_pair
          ON class_pair.low_class_gid=MIN(source_class.class_gid,candidate_class.class_gid)
         AND class_pair.high_class_gid=MAX(source_class.class_gid,candidate_class.class_gid)
       WHERE review.review_type='candidate_identity'
         AND review.status='pending'
    ) AS classified
)
SELECT 'visibility',review_id,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,
       is_visible,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL
  FROM winner_visibility
UNION ALL
SELECT 'pending',review_id,group_id,source_gid,candidate_gid,low_class_gid,
       high_class_gid,source_class_size,candidate_class_size,owner_is_active,
       is_visible,superseded_at,implied_decision,supporting_review_id,rank,
       NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL
  FROM identity_pending_candidate
UNION ALL
SELECT 'actionable',review_id,NULL,NULL,NULL,low_class_gid,high_class_gid,
       NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL
  FROM identity_pending_candidate
 WHERE implied_decision IS NULL AND is_visible=1 AND rank=1
   AND superseded_at IS NULL
SQL
}
