-- Select the GIDs connected to :review_id. Include staged GIDs and pending
-- reviews from inactive owners. Keep this set for both passes of the decision.
-- Only identity_reconcile_scope_gid changes.
CREATE TEMP TABLE identity_reconcile_scope_gid(gid INTEGER PRIMARY KEY);
WITH RECURSIVE identity_scope_walk(gid) AS (
  SELECT grouped.source_gid
    FROM variant_reviews AS review
    JOIN variant_groups AS grouped ON grouped.id=review.group_id
   WHERE review.id=:review_id
     AND review.review_type='candidate_identity'
     AND review.status='pending'
     AND review.superseded_at IS NULL
  UNION
  SELECT review.candidate_gid
    FROM variant_reviews AS review
   WHERE review.id=:review_id
     AND review.review_type='candidate_identity'
     AND review.status='pending'
     AND review.superseded_at IS NULL
     AND review.candidate_gid IS NOT NULL
  UNION
  SELECT gid FROM identity_reconcile_extra_gid
  UNION
  SELECT target.gid
    FROM identity_scope_walk AS walk
    JOIN galleries AS source ON source.gid=walk.gid
    JOIN galleries AS target
      ON target.gid=source.parent_gid
     AND target.token IS source.parent_token
   WHERE source.parent_gid IS NOT NULL
     AND source.parent_token IS NOT NULL
  UNION
  SELECT source.gid
    FROM identity_scope_walk AS walk
    JOIN galleries AS target ON target.gid=walk.gid
    JOIN galleries AS source
      ON source.parent_gid=target.gid
     AND source.parent_token IS target.token
   WHERE source.parent_token IS NOT NULL
  UNION
  SELECT target.gid
    FROM identity_scope_walk AS walk
    JOIN galleries AS source ON source.gid=walk.gid
    JOIN galleries AS target
      ON target.gid=source.current_gid
     AND target.token IS source.current_token
   WHERE source.current_gid IS NOT NULL
     AND source.current_token IS NOT NULL
  UNION
  SELECT source.gid
    FROM identity_scope_walk AS walk
    JOIN galleries AS target ON target.gid=walk.gid
    JOIN galleries AS source
      ON source.current_gid=target.gid
     AND source.current_token IS target.token
   WHERE source.current_token IS NOT NULL
  UNION
  SELECT member.gid
    FROM identity_scope_walk AS walk
    JOIN gallery_variants AS hit
      ON hit.gid=walk.gid AND hit.membership_state='confirmed'
    JOIN variant_groups AS owner
      ON owner.id=hit.group_id AND owner.identity_active=1
    JOIN gallery_variants AS member
      ON member.group_id=owner.id AND member.membership_state='confirmed'
  UNION
  SELECT pair.high_gid
    FROM identity_scope_walk AS walk
    JOIN gallery_identity_pairs AS pair ON pair.low_gid=walk.gid
  UNION
  SELECT pair.low_gid
    FROM identity_scope_walk AS walk
    JOIN gallery_identity_pairs AS pair ON pair.high_gid=walk.gid
  UNION
  -- Look up both endpoints from the current GID on each recursive step.
  SELECT review.candidate_gid
    FROM identity_scope_walk AS walk
    CROSS JOIN variant_groups AS owner ON owner.source_gid=walk.gid
    CROSS JOIN variant_reviews AS review ON review.group_id=owner.id
   WHERE review.review_type='candidate_identity'
     AND review.status='pending'
     AND review.candidate_gid IS NOT NULL
  UNION
  SELECT owner.source_gid
    FROM identity_scope_walk AS walk
    CROSS JOIN variant_reviews AS review ON review.candidate_gid=walk.gid
    JOIN variant_groups AS owner ON owner.id=review.group_id
   WHERE review.review_type='candidate_identity'
     AND review.status='pending'
)
INSERT OR IGNORE INTO identity_reconcile_scope_gid(gid)
SELECT gid FROM identity_scope_walk WHERE gid IS NOT NULL;
