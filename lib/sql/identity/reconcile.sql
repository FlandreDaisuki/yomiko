-- Use the pending reviews, GID classes, and checked class pairs for this pass.
-- Select one visible review for each unknown pair. Update variant_reviews,
-- variant_groups, and variant_jobs in the caller's transaction.

CREATE TEMP TABLE identity_pending_candidate AS
SELECT classified.*,
       CASE WHEN classified.implied_decision IS NULL THEN
         ROW_NUMBER() OVER (
           PARTITION BY classified.low_class_gid,classified.high_class_gid
           ORDER BY classified.is_visible DESC,
                    classified.owner_is_active DESC,classified.review_id
         )
       END AS rank
  FROM (
    SELECT review.review_id,review.group_id,review.source_gid,review.candidate_gid,
           MIN(source_class.class_gid,candidate_class.class_gid) AS low_class_gid,
           MAX(source_class.class_gid,candidate_class.class_gid) AS high_class_gid,
           source_class.class_size AS source_class_size,
           candidate_class.class_size AS candidate_class_size,
           review.owner_is_active,review.is_visible,
           -- Class membership is sufficient even without a manual review.
           CASE WHEN source_class.class_gid=candidate_class.class_gid
                THEN 'same_book' ELSE class_pair.decision END AS implied_decision,
           class_pair.supporting_review_id
      FROM identity_review_input AS review
      JOIN identity_gid_class AS source_class ON source_class.gid=review.source_gid
      JOIN identity_gid_class AS candidate_class ON candidate_class.gid=review.candidate_gid
      LEFT JOIN identity_class_pair AS class_pair
        ON class_pair.low_class_gid=MIN(source_class.class_gid,candidate_class.class_gid)
       AND class_pair.high_class_gid=MAX(source_class.class_gid,candidate_class.class_gid)
     WHERE review.review_type='candidate_identity'
  ) AS classified;

CREATE TEMP TABLE identity_actionable_review(
  review_id INTEGER PRIMARY KEY,
  group_id INTEGER NOT NULL,
  low_class_gid INTEGER NOT NULL,
  high_class_gid INTEGER NOT NULL
);
INSERT INTO identity_actionable_review(review_id,group_id,low_class_gid,high_class_gid)
SELECT review_id,group_id,low_class_gid,high_class_gid
  FROM identity_pending_candidate
 WHERE implied_decision IS NULL AND is_visible=1 AND rank=1;

CREATE TEMP TABLE identity_affected_group(
  group_id INTEGER PRIMARY KEY,
  prior_review_state TEXT NOT NULL
);
INSERT OR IGNORE INTO identity_affected_group(group_id,prior_review_state)
SELECT DISTINCT classes.active_group_id,grouped.review_state
  FROM identity_pending_candidate AS pending
  JOIN identity_gid_class AS classes
    ON classes.class_gid IN (pending.low_class_gid,pending.high_class_gid)
  JOIN variant_groups AS grouped ON grouped.id=classes.active_group_id
 WHERE classes.active_group_id IS NOT NULL;
INSERT OR IGNORE INTO identity_affected_group(group_id,prior_review_state)
SELECT pending.group_id,grouped.review_state
  FROM identity_pending_candidate AS pending
  JOIN variant_groups AS grouped ON grouped.id=pending.group_id;

-- Keep the first supersession time. Update the evidence only when it changes.
WITH superseded AS (
  SELECT pending.review_id,
         json_object(
           'reason',CASE
             WHEN pending.implied_decision='same_book' THEN 'same_class'
             WHEN pending.implied_decision='different_book' THEN 'known_different_book'
             ELSE 'duplicate_class_pair' END,
           'implied_decision',pending.implied_decision,
           'supporting_review_id',pending.supporting_review_id,
           'representative_review_id',representative.review_id
         ) AS evidence
    FROM identity_pending_candidate AS pending
    LEFT JOIN identity_actionable_review AS representative
      ON pending.implied_decision IS NULL
     AND representative.low_class_gid=pending.low_class_gid
     AND representative.high_class_gid=pending.high_class_gid
   WHERE pending.is_visible=1
     AND (pending.implied_decision IS NOT NULL OR pending.rank>1)
)
UPDATE variant_reviews AS review
   SET superseded_at=COALESCE(review.superseded_at,strftime('%Y-%m-%dT%H:%M:%SZ','now')),
       evidence_json=json_set(review.evidence_json,'$.identity_projection',json(superseded.evidence))
  FROM superseded
 WHERE review.id=superseded.review_id
   AND (review.superseded_at IS NULL OR
        json_extract(review.evidence_json,'$.identity_projection') IS NOT superseded.evidence);

UPDATE variant_reviews
   SET superseded_at=NULL,
       evidence_json=json_remove(evidence_json,'$.identity_projection')
 WHERE id IN (SELECT review_id FROM identity_actionable_review)
   AND (superseded_at IS NOT NULL
        OR json_type(evidence_json,'$.identity_projection') IS NOT NULL);

-- The publication scope can already contain owners without pending candidates.
INSERT OR IGNORE INTO identity_group_review_state(group_id,review_state)
SELECT group_id,'none' FROM identity_affected_group;

UPDATE identity_group_review_state AS target
   SET review_state=CASE
         WHEN EXISTS (
           SELECT 1 FROM identity_actionable_review AS actionable
            JOIN identity_gid_class AS member_class
              ON member_class.class_gid IN (
                   actionable.low_class_gid,actionable.high_class_gid)
           WHERE member_class.active_group_id=grouped.id
         ) OR grouped.id IN (SELECT group_id FROM identity_actionable_review)
           THEN 'candidate_pending'
         WHEN grouped.desired_rating=11 AND grouped.id IN (
           SELECT group_id FROM identity_review_input
            WHERE review_type='winner' AND superseded_at IS NULL AND is_visible=1
         ) THEN 'winner_pending'
         ELSE 'none' END
  FROM variant_groups AS grouped
 WHERE grouped.id=target.group_id;

UPDATE variant_groups AS grouped
   SET review_state=projected.review_state,
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
  FROM identity_group_review_state AS projected
 WHERE projected.group_id=grouped.id
   AND grouped.review_state<>projected.review_state;

-- Only an actual candidate-block transition needs a fresh evaluation.  The
-- pending projection intentionally includes superseded reviews so an
-- ungroup can reopen them, but stable superseded evidence must not keep
-- scheduling the same groups forever.
CREATE TEMP TABLE identity_evaluation_due_group(
  group_id INTEGER PRIMARY KEY
);
INSERT INTO identity_evaluation_due_group(group_id)
SELECT affected.group_id
  FROM identity_affected_group AS affected
  JOIN variant_groups AS grouped ON grouped.id=affected.group_id
 WHERE affected.prior_review_state='candidate_pending'
   AND grouped.identity_active=1
   AND grouped.desired_rating=11
   AND grouped.review_state='none';

UPDATE variant_jobs
   SET priority=MAX(priority,1000),
       available_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE job_type='evaluate' AND status='queued'
   AND (priority<1000
        OR available_at>strftime('%Y-%m-%dT%H:%M:%SZ','now'))
   AND group_id IN (SELECT group_id FROM identity_evaluation_due_group);
INSERT OR IGNORE INTO variant_jobs(job_type,group_id,source_gid,priority,status)
SELECT 'evaluate',due.group_id,grouped.source_gid,1000,'queued'
  FROM identity_evaluation_due_group AS due
  JOIN variant_groups AS grouped ON grouped.id=due.group_id;
