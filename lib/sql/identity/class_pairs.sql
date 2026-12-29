-- Map the relevant GIDs to classes. Use the current membership and the
-- revision projection for this transaction. Check all decisions before
-- changing reviews. This step changes only temporary tables.
CREATE TEMP TABLE identity_gid_class(
  gid INTEGER PRIMARY KEY,
  class_gid INTEGER NOT NULL,
  active_group_id INTEGER,
  class_size INTEGER NOT NULL,
  component_gid INTEGER
);
INSERT INTO identity_gid_class(gid,class_gid,active_group_id,class_size,component_gid)
SELECT relevant.gid,
       COALESCE(active.class_gid,revision.terminal_gid,relevant.gid),
       active.active_group_id,
       COALESCE(active.class_size,1),
       revision.component_gid
  FROM identity_relevant_gid AS relevant
  LEFT JOIN identity_revision_projection AS revision
    ON revision.revision_gid=relevant.gid
  LEFT JOIN identity_active_membership AS active
    ON active.gid=COALESCE(revision.terminal_gid,relevant.gid);

-- A class can have several supporting reviews. Keep the lowest review ID.
-- A conflict can occur without a supporting review. Keep it for the guard.
CREATE TEMP TABLE identity_class_pair(
  low_class_gid INTEGER NOT NULL,
  high_class_gid INTEGER NOT NULL,
  decision TEXT NOT NULL,
  supporting_review_id INTEGER,
  conflict_count INTEGER NOT NULL,
  PRIMARY KEY(low_class_gid,high_class_gid),
  CHECK(supporting_review_id IS NOT NULL OR conflict_count>0)
);
WITH pairs AS (
  SELECT MIN(lo.class_gid,hi.class_gid) AS low_class_gid,
         MAX(lo.class_gid,hi.class_gid) AS high_class_gid,
         lo.class_gid=hi.class_gid AS same_class,
         NOT (lo.component_gid IS NOT NULL AND lo.component_gid=hi.component_gid)
           AS cross_component,
         pair.current_review_id AS review_id,review.status,review.decision
    FROM identity_gid_class AS lo
    -- Start with the selected GIDs so a local decision only reads their pairs.
    CROSS JOIN gallery_identity_pairs AS pair ON pair.low_gid=lo.gid
    JOIN identity_gid_class AS hi ON hi.gid=pair.high_gid
    JOIN variant_reviews AS review ON review.id=pair.current_review_id
), decisions AS (
  SELECT low_class_gid,high_class_gid,
         -- Same-class support includes all manual same-book evidence.
         -- Only decisions across revision components can separate classes.
         MIN(review_id) FILTER (WHERE
           (same_class AND decision='same_book')
           OR (NOT same_class AND cross_component
               AND status='resolved' AND decision='different_book')
         ) AS supporting_review_id,
         COUNT(*) FILTER (WHERE cross_component AND (
           (same_class AND decision='different_book')
           OR (NOT same_class AND decision='same_book')
         )) AS class_conflicts,
         COUNT(DISTINCT decision) FILTER (
           WHERE NOT same_class AND cross_component
         ) AS decision_count
    FROM pairs
   GROUP BY low_class_gid,high_class_gid
)
INSERT INTO identity_class_pair(
  low_class_gid,high_class_gid,decision,supporting_review_id,conflict_count
)
SELECT low_class_gid,high_class_gid,
       CASE WHEN low_class_gid=high_class_gid THEN 'same_book' ELSE 'different_book' END,
       supporting_review_id,class_conflicts+(decision_count>1) AS conflict_count
  FROM decisions
 WHERE supporting_review_id IS NOT NULL OR class_conflicts>0 OR decision_count>1;

-- A self-review is valid only if the source is in a revision component.
INSERT INTO identity_invariant_guard(conflict_count)
SELECT COUNT(*) FROM (
  SELECT gid FROM identity_active_membership GROUP BY gid HAVING COUNT(*)>1
)
UNION ALL
SELECT COUNT(*)
  FROM identity_review_input AS review
  JOIN identity_gid_class AS source ON source.gid=review.source_gid
 WHERE review.review_type='candidate_identity'
   AND review.source_gid=review.candidate_gid
   AND review.superseded_at IS NULL
   AND source.component_gid IS NULL
UNION ALL
SELECT COUNT(*) FROM identity_class_pair WHERE conflict_count>0;
