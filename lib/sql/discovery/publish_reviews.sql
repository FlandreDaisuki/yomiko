-- Apply ratings and update reviews before the second identity reconciliation.
-- Use :group_id, :revision, variant_publish_context, variant_publish_candidates,
-- variant_publish_group_owner, variant_publish_affected_groups, and
-- variant_publish_revision_projection.
-- Create variant_publish_rating_projection. Update galleries, variant_jobs,
-- and variant_reviews.

-- Feedback precedes discovery, so newly confirmed members inherit the
-- current class rating in the same transaction that publishes identity.
CREATE TEMP TABLE variant_publish_rating_projection AS
  SELECT member.gid, grouped.desired_rating,
         grouped.latest_feedback_at
   FROM variant_groups AS grouped
    JOIN gallery_variants AS member ON member.group_id=grouped.id
   WHERE grouped.id IN (SELECT owner_group_id
                          FROM variant_publish_group_owner)
     AND grouped.identity_active=1
     AND member.membership_state='confirmed'
     AND EXISTS (SELECT 1 FROM variant_publish_context);
UPDATE galleries
   SET self_rating=(SELECT projection.desired_rating
                      FROM variant_publish_rating_projection AS projection
                     WHERE projection.gid=galleries.gid),
       feedbacked_at=(SELECT projection.latest_feedback_at
                        FROM variant_publish_rating_projection AS projection
                       WHERE projection.gid=galleries.gid),
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE gid IN (SELECT gid FROM variant_publish_rating_projection)
   AND EXISTS (
     SELECT 1 FROM variant_publish_rating_projection AS projection
      WHERE projection.gid=galleries.gid
        AND (galleries.self_rating IS NOT projection.desired_rating
             OR galleries.feedbacked_at IS NOT projection.latest_feedback_at));

UPDATE variant_jobs
   SET source_gid=(SELECT source_gid FROM variant_groups
                    WHERE id=variant_jobs.group_id),
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE group_id IN (SELECT group_id FROM variant_publish_affected_groups)
   AND source_gid IS NOT (SELECT source_gid FROM variant_groups
                           WHERE id=variant_jobs.group_id);
UPDATE variant_reviews
   SET superseded_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
       evidence_json=json_set(evidence_json,'$.internal_visibility',json_object(
         'reason','replaced_gallery'))
 WHERE group_id IN (SELECT group_id FROM variant_publish_affected_groups)
   AND status='pending' AND superseded_at IS NULL
   AND (EXISTS (
          SELECT 1 FROM variant_groups AS grouped
           JOIN variant_publish_revision_projection AS revision_projection
             ON revision_projection.revision_gid=grouped.source_gid
            AND revision_projection.ready=1
            AND revision_projection.is_terminal=0
          WHERE grouped.id=variant_reviews.group_id)
     OR EXISTS (
          SELECT 1 FROM variant_publish_revision_projection AS revision_projection
           WHERE revision_projection.revision_gid=CAST(json_extract(
                    variant_reviews.evidence_json,'$.source_snapshot.gid') AS INTEGER)
             AND revision_projection.ready=1
             AND revision_projection.is_terminal=0)
     OR EXISTS (
          SELECT 1 FROM variant_publish_revision_projection AS revision_projection
           WHERE revision_projection.revision_gid=variant_reviews.candidate_gid
             AND revision_projection.ready=1
             AND revision_projection.is_terminal=0)
     OR (variant_reviews.candidate_gid IS NOT NULL AND NOT EXISTS (
          SELECT 1 FROM scoreable_revision_terminals AS scoreable_terminal
           WHERE scoreable_terminal.gid=variant_reviews.candidate_gid)));
-- A source promotion can turn a historical candidate row into a
-- self-review (the frozen candidate is now the group's terminal). Keep
-- that immutable review for audit, but supersede it before rebuilding the
-- identity projection so it cannot violate the self-review invariant.
UPDATE variant_reviews AS review
   SET superseded_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
       evidence_json=json_set(review.evidence_json,'$.internal_visibility',
         json_object('reason','provider_revision_component'))
 WHERE review.review_type='candidate_identity'
   AND review.status='pending'
   AND review.superseded_at IS NULL
   AND review.candidate_gid IS NOT NULL
   AND review.group_id IN (SELECT group_id FROM variant_publish_affected_groups)
   AND review.candidate_gid = (SELECT grouped.source_gid
                                 FROM variant_groups AS grouped
                                WHERE grouped.id=review.group_id);

INSERT OR IGNORE INTO variant_reviews(
  review_type, group_id, candidate_gid, policy_revision_id,
  matching_revision, evidence_json, choices_json)
  SELECT 'candidate_identity', :group_id, member.gid,
         context.policy_revision_id, :revision,
         json_set(candidate.evidence_json,
           '$.source_snapshot', json_object(
             'gid', source_member.gid,
             'title', source_gallery.title,
             'title_jpn', source_gallery.title_jpn,
             'filecount', source_gallery.file_count,
             'tags', CASE WHEN json_valid(source_gallery.tags)
                          THEN json(source_gallery.tags) ELSE json('[]') END),
           '$.candidate_snapshot', json_object(
             'gid', member.gid,
             'title', candidate_gallery.title,
             'title_jpn', candidate_gallery.title_jpn,
             'filecount', candidate_gallery.file_count,
             'tags', CASE WHEN json_valid(candidate_gallery.tags)
                          THEN json(candidate_gallery.tags) ELSE json('[]') END)),
         json_array('same_book', 'different_book')
    FROM gallery_variants AS member
    JOIN variant_publish_candidates AS candidate
      ON candidate.gid = member.gid
    JOIN variant_publish_context AS context
    JOIN gallery_variants AS source_member
      ON source_member.group_id = :group_id
     AND source_member.gid = (SELECT source_gid FROM variant_groups
                              WHERE id = :group_id)
    JOIN galleries AS source_gallery ON source_gallery.gid = source_member.gid
    JOIN galleries AS candidate_gallery ON candidate_gallery.gid = member.gid
   WHERE member.group_id = :group_id
     AND member.membership_state = 'candidate'
     -- A provider revision component is one identity unit.  Once the
     -- owner source has been promoted to its terminal, do not create a
     -- self-review for another member of that same component.
     AND NOT EXISTS (
       SELECT 1
         FROM variant_publish_revision_projection AS source_revision
         JOIN variant_publish_revision_projection AS candidate_revision
           ON candidate_revision.component_gid = source_revision.component_gid
        WHERE source_revision.revision_gid = (SELECT source_gid
                                           FROM variant_groups
                                          WHERE id = :group_id)
          AND candidate_revision.revision_gid = member.gid);
