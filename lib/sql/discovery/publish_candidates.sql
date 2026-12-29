-- Apply known identity decisions to gallery_variants for :group_id and :revision.
-- Use variant_publish_context, variant_publish_candidates, and
-- variant_publish_revision_projection with identity_gid_class,
-- identity_revision_projection, and identity_class_pair.
-- Create variant_publish_identity and variant_publish_identity_guard.

CREATE TEMP TABLE variant_publish_identity AS
  SELECT candidate.gid,
         CASE WHEN source_class.class_gid=candidate_class.class_gid THEN (
           SELECT MIN(pair.current_review_id)
             FROM gallery_identity_pairs AS pair
             JOIN variant_reviews AS support ON support.id=pair.current_review_id
             JOIN identity_gid_class AS support_low ON support_low.gid=pair.low_gid
             JOIN identity_gid_class AS support_high ON support_high.gid=pair.high_gid
            WHERE support.decision='same_book'
              AND support_low.class_gid=source_class.class_gid
              AND support_high.class_gid=source_class.class_gid
         ) ELSE class_pair.supporting_review_id END AS current_review_id,
         CASE WHEN source_class.class_gid=candidate_class.class_gid
              THEN 'same_book' ELSE class_pair.decision END AS decision,
         review.resolved_at,
         0 AS uploader_revision_link
    FROM variant_publish_candidates AS candidate
    JOIN variant_groups AS grouped ON grouped.id = :group_id
    JOIN identity_gid_class AS source_class ON source_class.gid=grouped.source_gid
    JOIN identity_gid_class AS candidate_class ON candidate_class.gid=candidate.gid
    LEFT JOIN identity_revision_projection AS source_revision
      ON source_revision.revision_gid=grouped.source_gid
    LEFT JOIN identity_revision_projection AS candidate_revision
      ON candidate_revision.revision_gid=candidate.gid
    LEFT JOIN identity_class_pair AS class_pair
      ON class_pair.low_class_gid=MIN(source_class.class_gid,candidate_class.class_gid)
     AND class_pair.high_class_gid=MAX(source_class.class_gid,candidate_class.class_gid)
    LEFT JOIN variant_reviews AS review ON review.id=CASE
      WHEN source_class.class_gid=candidate_class.class_gid THEN (
        SELECT MIN(pair.current_review_id)
          FROM gallery_identity_pairs AS pair
          JOIN variant_reviews AS support ON support.id=pair.current_review_id
          JOIN identity_gid_class AS support_low ON support_low.gid=pair.low_gid
          JOIN identity_gid_class AS support_high ON support_high.gid=pair.high_gid
         WHERE support.decision='same_book'
           AND support_low.class_gid=source_class.class_gid
           AND support_high.class_gid=source_class.class_gid
      ) ELSE class_pair.supporting_review_id END
   WHERE candidate.gid <> grouped.source_gid
     -- A provider-declared uploader-revision component is one identity
     -- unit, not a manual same-book decision. Cross-component identity
     -- decisions remain represented by the class-pair projection.
     AND NOT (source_revision.component_gid IS NOT NULL
              AND source_revision.component_gid=candidate_revision.component_gid)
     AND (source_class.class_gid=candidate_class.class_gid
          OR class_pair.decision='different_book');
-- A stored same-book decision must already have merged active groups.
-- Treat any violation as corruption and roll back the complete snapshot.
CREATE TEMP TABLE variant_publish_identity_guard(
  conflict_count INTEGER NOT NULL CHECK (conflict_count = 0)
);
INSERT INTO variant_publish_identity_guard(conflict_count)
  SELECT count(*)
    FROM variant_publish_identity AS identity
    JOIN gallery_variants AS other ON other.gid = identity.gid
    JOIN variant_groups AS other_group
      ON other_group.id = other.group_id AND other_group.identity_active = 1
   WHERE identity.decision = 'same_book'
     AND other.membership_state = 'confirmed'
     AND other.group_id <> :group_id
     -- A shared ready provider component can legitimately still be
     -- present in a second legacy group; the owner normalization below
     -- merges that group atomically. Only an unrelated cross-chain
     -- confirmed member is a publication invariant violation.
     AND NOT EXISTS (
       SELECT 1
         FROM variant_publish_revision_projection AS candidate_revision
         JOIN variant_publish_revision_projection AS other_revision
           ON other_revision.component_gid = candidate_revision.component_gid
        WHERE candidate_revision.revision_gid = identity.gid
          AND other_revision.revision_gid = other.gid);

INSERT INTO gallery_variants(
  group_id, gid, membership_state, decision_source, match_score,
  evidence_json, matching_revision, decided_at)
  SELECT :group_id, candidate.gid,
         CASE
           WHEN candidate.gid = (SELECT source_gid FROM variant_groups
                                  WHERE id = :group_id) THEN 'confirmed'
           WHEN EXISTS (
             SELECT 1
               FROM variant_publish_revision_projection AS source_revision
               JOIN variant_publish_revision_projection AS candidate_revision
                 ON candidate_revision.component_gid=source_revision.component_gid
              WHERE source_revision.revision_gid=(SELECT source_gid
                                               FROM variant_groups
                                              WHERE id=:group_id)
                AND candidate_revision.revision_gid=candidate.gid
                AND candidate_revision.ready=1
                AND candidate_revision.is_terminal=1)
             -- Promote a revision terminal only after losing groups have
             -- been made historical below.  Inserting it as confirmed
             -- here can trip the one-active-group guard when another
             -- affected group already owns that terminal.
             THEN 'candidate'
           WHEN identity.decision = 'same_book' THEN 'confirmed'
           WHEN identity.decision = 'different_book' THEN 'rejected'
           WHEN EXISTS (
             SELECT 1 FROM variant_publish_revision_projection AS revision_projection
              WHERE revision_projection.revision_gid = candidate.gid
                AND revision_projection.ready = 1
                AND revision_projection.is_terminal = 0)
             THEN 'rejected'
           WHEN json_extract(candidate.evidence_json, '$.in_scope') = 1
             THEN 'candidate'
           ELSE 'rejected' END,
         CASE WHEN identity.decision IS NULL THEN 'automatic' ELSE 'manual' END,
         json_extract(candidate.evidence_json, '$.score'),
         CASE WHEN identity.decision IS NULL
              THEN candidate.evidence_json
              ELSE json_set(candidate.evidence_json,
                '$.manual_decision', identity.decision,
                '$.manual_review_id', identity.current_review_id,
                '$.manual_decided_at', identity.resolved_at)
              END,
         :revision,
         CASE WHEN identity.decision IS NOT NULL THEN identity.resolved_at
              WHEN json_extract(candidate.evidence_json, '$.category') = 'independent'
                THEN NULL
              ELSE strftime('%Y-%m-%dT%H:%M:%SZ', 'now') END
    FROM variant_publish_candidates AS candidate
    LEFT JOIN variant_publish_identity AS identity ON identity.gid = candidate.gid
  WHERE candidate.evidence_json IS NOT NULL
     AND EXISTS (SELECT 1 FROM variant_publish_context)
ON CONFLICT(group_id, gid) DO UPDATE SET
  membership_state = CASE
    WHEN excluded.decision_source = 'manual' THEN excluded.membership_state
    WHEN gallery_variants.decision_source = 'automatic'
      AND gallery_variants.membership_state = 'confirmed'
      AND gallery_variants.gid <> (SELECT source_gid FROM variant_groups
                                    WHERE id = :group_id)
      AND NOT EXISTS (
        SELECT 1 FROM variant_publish_revision_projection AS revision_projection
         WHERE revision_projection.revision_gid = gallery_variants.gid
           AND revision_projection.ready = 1)
      AND excluded.membership_state <> 'confirmed'
      THEN excluded.membership_state
    WHEN gallery_variants.membership_state = 'confirmed'
      THEN gallery_variants.membership_state
    ELSE excluded.membership_state END,
  decision_source = CASE
    WHEN excluded.decision_source = 'manual' THEN 'manual'
    WHEN gallery_variants.membership_state = 'confirmed'
      THEN gallery_variants.decision_source
    ELSE excluded.decision_source END,
  match_score = CASE
    WHEN excluded.decision_source = 'manual' THEN excluded.match_score
    WHEN gallery_variants.membership_state = 'confirmed'
      THEN gallery_variants.match_score
    ELSE excluded.match_score END,
  evidence_json = CASE
    WHEN excluded.decision_source = 'manual' THEN excluded.evidence_json
    WHEN gallery_variants.membership_state = 'confirmed'
      THEN json_set(gallery_variants.evidence_json, '$.latest_discovery',
                    json(excluded.evidence_json))
    ELSE excluded.evidence_json END,
  matching_revision = excluded.matching_revision,
  decided_at = CASE
    WHEN excluded.decision_source = 'manual' THEN excluded.decided_at
    WHEN gallery_variants.membership_state = 'confirmed'
      THEN gallery_variants.decided_at
    ELSE COALESCE(excluded.decided_at, gallery_variants.decided_at) END,
  updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now');
