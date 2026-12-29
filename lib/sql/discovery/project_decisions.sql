-- Map identity pairs and canonical decisions to the new revision terminals.
-- Use variant_publish_revision_projection, variant_publish_components,
-- variant_publish_component_owner, variant_publish_group_owner,
-- variant_publish_decision_before, and variant_publish_old_confirmed_member.
-- Create variant_publish_pair_source, variant_publish_pairs,
-- variant_publish_expected_decision_member, variant_publish_preserved_decision,
-- and variant_publish_valid_canonical_decision.
-- Update gallery_identity_pairs, variant_groups, variant_canonical_decisions,
-- gallery_variants, and galleries.

-- Only pairs touching a refreshed revision component need projection.
-- Untouched pairs remain in place; the temporary relation still folds
-- aliases in touched components and keeps the newest colliding review.
CREATE TEMP TABLE variant_publish_pair_source AS
  SELECT pair.low_gid,pair.high_gid,pair.current_review_id
    FROM gallery_identity_pairs AS pair
   WHERE EXISTS (
     SELECT 1 FROM variant_publish_revision_projection AS revision_projection
      JOIN variant_publish_components AS component
        ON component.component_gid=revision_projection.component_gid
     WHERE revision_projection.revision_gid=pair.low_gid)
      OR EXISTS (
     SELECT 1 FROM variant_publish_revision_projection AS revision_projection
      JOIN variant_publish_components AS component
        ON component.component_gid=revision_projection.component_gid
     WHERE revision_projection.revision_gid=pair.high_gid);
CREATE TEMP TABLE variant_publish_pairs(
  low_gid INTEGER NOT NULL,
  high_gid INTEGER NOT NULL,
  current_review_id INTEGER NOT NULL,
  PRIMARY KEY(low_gid, high_gid)
);
WITH normalized AS (
  SELECT MIN(COALESCE(low_revision.terminal_gid, pair.low_gid),
             COALESCE(high_revision.terminal_gid, pair.high_gid)) AS low_gid,
         MAX(COALESCE(low_revision.terminal_gid, pair.low_gid),
             COALESCE(high_revision.terminal_gid, pair.high_gid)) AS high_gid,
         pair.current_review_id,
         ROW_NUMBER() OVER (
           PARTITION BY
             MIN(COALESCE(low_revision.terminal_gid, pair.low_gid),
                 COALESCE(high_revision.terminal_gid, pair.high_gid)),
             MAX(COALESCE(low_revision.terminal_gid, pair.low_gid),
                 COALESCE(high_revision.terminal_gid, pair.high_gid))
           ORDER BY pair.current_review_id DESC) AS rank
    FROM variant_publish_pair_source AS pair
    LEFT JOIN variant_publish_revision_projection AS low_revision
      ON low_revision.revision_gid = pair.low_gid AND low_revision.ready = 1
    LEFT JOIN variant_publish_revision_projection AS high_revision
      ON high_revision.revision_gid = pair.high_gid AND high_revision.ready = 1
   WHERE COALESCE(low_revision.terminal_gid, pair.low_gid) <
         COALESCE(high_revision.terminal_gid, pair.high_gid)
)
INSERT INTO variant_publish_pairs(low_gid, high_gid, current_review_id)
  SELECT low_gid, high_gid, current_review_id
    FROM normalized WHERE rank = 1;
DELETE FROM gallery_identity_pairs
 WHERE EXISTS (
   SELECT 1 FROM variant_publish_pair_source AS affected
    WHERE affected.low_gid=gallery_identity_pairs.low_gid
      AND affected.high_gid=gallery_identity_pairs.high_gid);
INSERT INTO gallery_identity_pairs(low_gid, high_gid, current_review_id)
  SELECT low_gid, high_gid, current_review_id
    FROM variant_publish_pairs
   WHERE 1
  ON CONFLICT(low_gid,high_gid) DO UPDATE SET
    current_review_id=MAX(gallery_identity_pairs.current_review_id,
                          excluded.current_review_id);
UPDATE variant_groups
   SET source_gid = COALESCE((
         SELECT revision_projection.terminal_gid
           FROM variant_publish_revision_projection AS revision_projection
          WHERE revision_projection.revision_gid = variant_groups.source_gid
            AND revision_projection.ready = 1), source_gid),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE id IN (SELECT owner_group_id FROM variant_publish_component_owner);
UPDATE variant_canonical_decisions AS decision
   SET canonical_gid = COALESCE((
         SELECT revision_projection.terminal_gid
           FROM variant_publish_revision_projection AS revision_projection
          WHERE revision_projection.revision_gid = decision.canonical_gid
            AND revision_projection.ready = 1), decision.canonical_gid)
 WHERE decision.status = 'active'
   AND decision.group_id IN (SELECT owner_group_id
                               FROM variant_publish_component_owner);
-- A manual canonical follows revision replacement only when the old
-- fingerprint was valid and every old member maps to the new member set.
-- A newly discovered identity member therefore cannot inherit a stale
-- manual choice merely because its fingerprint was rewritten.
CREATE TEMP TABLE variant_publish_expected_decision_member(
  decision_id INTEGER NOT NULL, owner_group_id INTEGER NOT NULL,
  gid INTEGER NOT NULL, PRIMARY KEY(decision_id,gid)
);
INSERT OR IGNORE INTO variant_publish_expected_decision_member(
  decision_id,owner_group_id,gid)
  SELECT before.decision_id, owner.owner_group_id,
         COALESCE(revision.terminal_gid,old_member.gid)
    FROM variant_publish_decision_before AS before
    JOIN variant_publish_old_confirmed_member AS old_member
      ON old_member.group_id=before.group_id
    JOIN variant_publish_group_owner AS owner
      ON owner.group_id=before.group_id
    LEFT JOIN variant_publish_revision_projection AS revision
      ON revision.revision_gid=old_member.gid AND revision.ready=1;
CREATE TEMP TABLE variant_publish_preserved_decision(
  decision_id INTEGER PRIMARY KEY, group_id INTEGER NOT NULL
);
INSERT INTO variant_publish_preserved_decision(decision_id,group_id)
  SELECT decision.id,decision.group_id
    FROM variant_canonical_decisions AS decision
    JOIN variant_publish_decision_before AS before
      ON before.decision_id=decision.id AND before.fingerprint_valid=1
   WHERE decision.status='active'
     AND decision.group_id IN (SELECT owner_group_id
                                 FROM variant_publish_component_owner)
     AND EXISTS (SELECT 1 FROM gallery_variants AS selected
                  WHERE selected.group_id=decision.group_id
                    AND selected.gid=decision.canonical_gid
                    AND selected.membership_state='confirmed')
     AND NOT EXISTS (SELECT 1 FROM variant_publish_expected_decision_member AS expected
                      WHERE expected.decision_id=decision.id
                        AND NOT EXISTS (SELECT 1 FROM gallery_variants AS current
                                         WHERE current.group_id=decision.group_id
                                           AND current.membership_state='confirmed'
                                           AND current.gid=expected.gid))
     AND NOT EXISTS (SELECT 1 FROM gallery_variants AS current
                      WHERE current.group_id=decision.group_id
                        AND current.membership_state='confirmed'
                        AND NOT EXISTS (SELECT 1 FROM variant_publish_expected_decision_member AS expected
                                         WHERE expected.decision_id=decision.id
                                           AND expected.gid=current.gid));
UPDATE variant_canonical_decisions AS decision
   SET member_fingerprint=(
         SELECT json_group_array(gid) FROM (
           SELECT gid FROM gallery_variants
            WHERE group_id=decision.group_id AND membership_state='confirmed'
            ORDER BY gid))
 WHERE id IN (SELECT decision_id FROM variant_publish_preserved_decision);
CREATE TEMP TABLE variant_publish_valid_canonical_decision(
  group_id INTEGER PRIMARY KEY,
  canonical_gid INTEGER NOT NULL
);
INSERT INTO variant_publish_valid_canonical_decision(group_id,canonical_gid)
  SELECT decision.group_id, decision.canonical_gid
    FROM variant_canonical_decisions AS decision
    JOIN variant_publish_preserved_decision AS preserved
      ON preserved.decision_id=decision.id
   WHERE decision.status='active'
     AND decision.group_id IN (SELECT owner_group_id
                                 FROM variant_publish_component_owner)
     AND EXISTS (SELECT 1 FROM gallery_variants AS selected
                  WHERE selected.group_id=decision.group_id
                    AND selected.gid=decision.canonical_gid
                    AND selected.membership_state='confirmed')
     AND decision.member_fingerprint=(
       SELECT json_group_array(gid) FROM (
         SELECT gid FROM gallery_variants
          WHERE group_id=decision.group_id AND membership_state='confirmed'
          ORDER BY gid));
UPDATE variant_canonical_decisions AS decision
   SET status='superseded',
       superseded_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
       supersede_reason=CASE WHEN NOT EXISTS (
         SELECT 1 FROM gallery_variants AS selected
          WHERE selected.group_id=decision.group_id
            AND selected.gid=decision.canonical_gid
            AND selected.membership_state='confirmed')
         THEN 'selected_member_removed' ELSE 'member_set_changed' END
 WHERE decision.status='active'
   AND decision.group_id IN (SELECT owner_group_id
                               FROM variant_publish_component_owner)
   AND NOT EXISTS (SELECT 1 FROM variant_publish_valid_canonical_decision AS valid
                    WHERE valid.group_id=decision.group_id);
UPDATE variant_groups
   SET active_evaluation_id=NULL,
       canonical_gid=(SELECT decision.canonical_gid
                        FROM variant_publish_valid_canonical_decision AS decision
                       WHERE decision.group_id=variant_groups.id),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE id IN (SELECT owner_group_id FROM variant_publish_component_owner);
UPDATE gallery_variants AS member
   SET variant_state = CASE
         WHEN member.gid = grouped.canonical_gid THEN 'canonical'
         WHEN grouped.canonical_gid IS NOT NULL THEN 'alternate'
         ELSE 'undetermined' END,
       variant_score=NULL,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
  FROM variant_groups AS grouped
 WHERE grouped.id IN (SELECT owner_group_id
                        FROM variant_publish_component_owner)
   AND member.group_id = grouped.id
   AND member.membership_state = 'confirmed';
UPDATE gallery_variants AS member
   SET variant_state = 'undetermined',
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE member.group_id IN (SELECT owner_group_id
                             FROM variant_publish_component_owner)
   AND member.membership_state <> 'confirmed';
UPDATE galleries
   SET self_rating = (
         SELECT grouped.desired_rating
           FROM variant_groups AS grouped
           JOIN gallery_variants AS member ON member.group_id = grouped.id
          WHERE member.gid = galleries.gid
            AND member.membership_state = 'confirmed'
            AND grouped.id IN (SELECT owner_group_id
                                 FROM variant_publish_component_owner)),
       feedbacked_at = (
         SELECT grouped.latest_feedback_at
           FROM variant_groups AS grouped
           JOIN gallery_variants AS member ON member.group_id = grouped.id
          WHERE member.gid = galleries.gid
            AND member.membership_state = 'confirmed'
            AND grouped.id IN (SELECT owner_group_id
                                 FROM variant_publish_component_owner)),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE gid IN (
   SELECT member.gid FROM gallery_variants AS member
    WHERE member.membership_state='confirmed'
      AND member.group_id IN (SELECT owner_group_id
                                FROM variant_publish_component_owner));
