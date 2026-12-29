-- Use :group_id, :revision, variant_publish_candidates, and
-- variant_publish_revision_projection to select the surviving groups.
-- Create variant_publish_components, variant_publish_affected_groups,
-- variant_publish_group_owner, and variant_publish_feedback_owner.
-- Update variant_publish_component_owner, variant_groups, and gallery_variants.

-- Normalize every active group touched by a refreshed uploader-revision
-- component.  The provider component is the identity unit: a terminal
-- is promoted once, while predecessor rows remain exact-GID history.
CREATE TEMP TABLE variant_publish_components(
  component_gid INTEGER PRIMARY KEY,
  terminal_gid INTEGER NOT NULL
);
INSERT INTO variant_publish_components(component_gid, terminal_gid)
  SELECT revision_projection.component_gid,
         MIN(revision_projection.terminal_gid)
    FROM variant_publish_revision_projection AS revision_projection
    JOIN variant_publish_candidates AS candidate
      ON candidate.gid = revision_projection.revision_gid
   WHERE revision_projection.ready = 1
   GROUP BY revision_projection.component_gid;
CREATE TEMP TABLE variant_publish_affected_groups(
  group_id INTEGER PRIMARY KEY
);
INSERT INTO variant_publish_affected_groups(group_id)
  SELECT DISTINCT member.group_id
    FROM gallery_variants AS member
    JOIN variant_publish_revision_projection AS revision_projection
      ON revision_projection.revision_gid = member.gid
    JOIN variant_publish_components AS component
      ON component.component_gid = revision_projection.component_gid
   WHERE member.membership_state = 'confirmed';
INSERT OR IGNORE INTO variant_publish_affected_groups(group_id)
  SELECT :group_id;
DELETE FROM variant_publish_component_owner;
INSERT INTO variant_publish_component_owner(component_gid, owner_group_id)
  SELECT component_gid, owner_group_id
    FROM (
      SELECT component.component_gid,
             grouped.id AS owner_group_id,
             ROW_NUMBER() OVER (
               PARTITION BY component.component_gid
               ORDER BY grouped.identity_active DESC, grouped.id) AS rank
        FROM variant_publish_components AS component
        JOIN variant_publish_revision_projection AS revision_projection
          ON revision_projection.component_gid = component.component_gid
        JOIN gallery_variants AS member
          ON member.gid = revision_projection.revision_gid
        JOIN variant_groups AS grouped ON grouped.id = member.group_id
       WHERE member.membership_state = 'confirmed'
    ) AS ranked
   WHERE rank = 1;
CREATE TEMP TABLE variant_publish_group_owner(
  group_id INTEGER PRIMARY KEY,
  owner_group_id INTEGER NOT NULL
);
-- A group can contain several provider components.  If two groups share
-- one component, all of their components belong to the same identity
-- owner; reducing each component independently would leave the second
-- group's other members behind in an active group.  Compute connected
-- group sets first, then map every component and group to one survivor.
WITH RECURSIVE group_components(group_id, component_gid) AS (
  SELECT DISTINCT affected.group_id, revision_projection.component_gid
    FROM variant_publish_affected_groups AS affected
    JOIN gallery_variants AS member
      ON member.group_id = affected.group_id
    JOIN variant_publish_revision_projection AS revision_projection
      ON revision_projection.revision_gid = member.gid
    JOIN variant_publish_components AS component
      ON component.component_gid = revision_projection.component_gid
   WHERE member.membership_state = 'confirmed'
), group_links(group_id, other_group_id) AS (
  SELECT left_group.group_id, right_group.group_id
    FROM group_components AS left_group
    JOIN group_components AS right_group
      ON right_group.component_gid = left_group.component_gid
     AND right_group.group_id <> left_group.group_id
  UNION
  SELECT right_group.group_id, left_group.group_id
    FROM group_components AS left_group
    JOIN group_components AS right_group
      ON right_group.component_gid = left_group.component_gid
     AND right_group.group_id <> left_group.group_id
), reachable(root_group, group_id) AS (
  SELECT group_id, group_id FROM variant_publish_affected_groups
  UNION
  SELECT reachable.root_group, links.other_group_id
    FROM reachable
    JOIN group_links AS links ON links.group_id = reachable.group_id
), group_sets(group_id, root_group) AS (
  SELECT group_id, MIN(root_group)
    FROM reachable
   GROUP BY group_id
), owners(root_group, owner_group_id) AS (
  SELECT sets.root_group,
         COALESCE(MIN(CASE WHEN grouped.identity_active = 1
                           THEN sets.group_id END), MIN(sets.group_id))
    FROM group_sets AS sets
    JOIN variant_groups AS grouped ON grouped.id = sets.group_id
   GROUP BY sets.root_group
)
INSERT INTO variant_publish_group_owner(group_id, owner_group_id)
  SELECT sets.group_id, owners.owner_group_id
    FROM group_sets AS sets
    JOIN owners ON owners.root_group = sets.root_group;
UPDATE variant_publish_component_owner AS component_owner
   SET owner_group_id = (
         SELECT MIN(group_owner.owner_group_id)
           FROM gallery_variants AS member
           JOIN variant_publish_revision_projection AS revision_projection
             ON revision_projection.revision_gid = member.gid
           JOIN variant_publish_group_owner AS group_owner
             ON group_owner.group_id = member.group_id
          WHERE member.membership_state = 'confirmed'
            AND revision_projection.component_gid = component_owner.component_gid);
-- Components can form a path through a group that also owns a second
-- component (A={X,Y}, B={Y,Z}).  Close that bipartite projection once
-- more: the first pass discovers the shared Y owner, this pass carries
-- that survivor across B to Z.  The recursive group-set calculation is
-- still authoritative; this is a defensive materialization of its
-- transitive result before membership copying begins.
UPDATE variant_publish_group_owner AS group_owner
   SET owner_group_id = (
         SELECT MIN(component_owner.owner_group_id)
           FROM variant_publish_component_owner AS component_owner
           JOIN variant_publish_revision_projection AS revision_projection
             ON revision_projection.component_gid = component_owner.component_gid
           JOIN gallery_variants AS member
             ON member.gid = revision_projection.revision_gid
          WHERE member.group_id = group_owner.group_id
            AND member.membership_state = 'confirmed')
 WHERE EXISTS (
         SELECT 1 FROM variant_publish_component_owner AS component_owner
          JOIN variant_publish_revision_projection AS revision_projection
            ON revision_projection.component_gid = component_owner.component_gid
          JOIN gallery_variants AS member
            ON member.gid = revision_projection.revision_gid
         WHERE member.group_id = group_owner.group_id
           AND member.membership_state = 'confirmed');
UPDATE variant_publish_component_owner AS component_owner
   SET owner_group_id = (
         SELECT MIN(group_owner.owner_group_id)
           FROM gallery_variants AS member
           JOIN variant_publish_revision_projection AS revision_projection
             ON revision_projection.revision_gid = member.gid
           JOIN variant_publish_group_owner AS group_owner
             ON group_owner.group_id = member.group_id
          WHERE member.membership_state = 'confirmed'
            AND revision_projection.component_gid = component_owner.component_gid);
INSERT OR IGNORE INTO variant_publish_group_owner(group_id, owner_group_id)
  SELECT :group_id, :group_id;
CREATE TEMP TABLE variant_publish_feedback_owner(
  owner_group_id INTEGER PRIMARY KEY,
  desired_rating INTEGER NOT NULL,
  latest_feedback_at TEXT
);
INSERT INTO variant_publish_feedback_owner(
  owner_group_id, desired_rating, latest_feedback_at)
  SELECT owner_group_id, desired_rating, latest_feedback_at
    FROM (
      SELECT map.owner_group_id, grouped.desired_rating,
             grouped.latest_feedback_at,
             ROW_NUMBER() OVER (
               PARTITION BY map.owner_group_id
               ORDER BY COALESCE(grouped.latest_feedback_at, '') DESC,
                        grouped.id DESC) AS rank
        FROM variant_publish_group_owner AS map
        JOIN variant_groups AS grouped ON grouped.id = map.group_id
    ) AS ranked
   WHERE rank = 1;
UPDATE variant_groups AS grouped
   SET desired_rating = feedback.desired_rating,
       latest_feedback_at = feedback.latest_feedback_at,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
  FROM variant_publish_feedback_owner AS feedback
 WHERE grouped.id = feedback.owner_group_id;

-- Retain a deterministic identity owner when a provider component joins
-- two previously separate groups.  Inactive groups remain audit history.
UPDATE variant_groups
   SET identity_active = 0,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE identity_active = 1
   AND id IN (SELECT group_id FROM variant_publish_affected_groups)
   AND id NOT IN (SELECT owner_group_id FROM variant_publish_component_owner);
-- Copy the other active group's confirmed cross-chain members to the
-- deterministic owner before the old group is left as history.
INSERT OR IGNORE INTO gallery_variants(
  group_id, gid, membership_state, decision_source, match_score,
  evidence_json, variant_score, variant_state, decided_at,
  matching_revision)
  SELECT owner.owner_group_id, member.gid, member.membership_state,
         member.decision_source, member.match_score, member.evidence_json,
         member.variant_score, member.variant_state, member.decided_at,
         member.matching_revision
    FROM gallery_variants AS member
    JOIN variant_publish_revision_projection AS revision_projection
      ON revision_projection.revision_gid = member.gid
    JOIN variant_publish_component_owner AS owner
      ON owner.component_gid = revision_projection.component_gid
    WHERE member.membership_state = 'confirmed'
     AND member.group_id <> owner.owner_group_id
  ON CONFLICT(group_id, gid) DO UPDATE SET
    membership_state = CASE
      WHEN gallery_variants.membership_state = 'confirmed'
        OR excluded.membership_state = 'confirmed' THEN 'confirmed'
      ELSE gallery_variants.membership_state END,
    decision_source = CASE
      WHEN gallery_variants.decision_source = 'manual'
        OR excluded.decision_source = 'manual' THEN 'manual'
      ELSE gallery_variants.decision_source END,
    match_score = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.match_score
      WHEN excluded.decision_source = 'manual' THEN excluded.match_score
      ELSE COALESCE(excluded.match_score, gallery_variants.match_score) END,
    evidence_json = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.evidence_json
      WHEN excluded.decision_source = 'manual' THEN excluded.evidence_json
      ELSE COALESCE(excluded.evidence_json, gallery_variants.evidence_json) END,
    variant_score = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.variant_score
      WHEN excluded.decision_source = 'manual' THEN excluded.variant_score
      ELSE COALESCE(excluded.variant_score, gallery_variants.variant_score) END,
    variant_state = COALESCE(gallery_variants.variant_state, excluded.variant_state),
    decided_at = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.decided_at
      WHEN excluded.decision_source = 'manual' THEN excluded.decided_at
      ELSE COALESCE(excluded.decided_at, gallery_variants.decided_at) END,
    matching_revision = excluded.matching_revision,
    updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now');
-- A losing group may own components that were not staged in this
-- discovery (for example B={Y,Z} while the run refreshed Y).  Copy the
-- complete confirmed losing-group membership through the connected
-- group owner, otherwise deactivating B would orphan Z's active truth.
INSERT OR IGNORE INTO gallery_variants(
  group_id, gid, membership_state, decision_source, match_score,
  evidence_json, variant_score, variant_state, decided_at,
  matching_revision)
  SELECT group_owner.owner_group_id, member.gid, member.membership_state,
         member.decision_source, member.match_score, member.evidence_json,
         member.variant_score, member.variant_state, member.decided_at,
         member.matching_revision
    FROM gallery_variants AS member
    JOIN variant_publish_group_owner AS group_owner
      ON group_owner.group_id = member.group_id
    WHERE member.membership_state = 'confirmed'
     AND member.group_id <> group_owner.owner_group_id
  ON CONFLICT(group_id, gid) DO UPDATE SET
    membership_state = CASE
      WHEN gallery_variants.membership_state = 'confirmed'
        OR excluded.membership_state = 'confirmed' THEN 'confirmed'
      ELSE gallery_variants.membership_state END,
    decision_source = CASE
      WHEN gallery_variants.decision_source = 'manual'
        OR excluded.decision_source = 'manual' THEN 'manual'
      ELSE gallery_variants.decision_source END,
    match_score = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.match_score
      WHEN excluded.decision_source = 'manual' THEN excluded.match_score
      ELSE COALESCE(excluded.match_score, gallery_variants.match_score) END,
    evidence_json = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.evidence_json
      WHEN excluded.decision_source = 'manual' THEN excluded.evidence_json
      ELSE COALESCE(excluded.evidence_json, gallery_variants.evidence_json) END,
    variant_score = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.variant_score
      WHEN excluded.decision_source = 'manual' THEN excluded.variant_score
      ELSE COALESCE(excluded.variant_score, gallery_variants.variant_score) END,
    variant_state = COALESCE(gallery_variants.variant_state, excluded.variant_state),
    decided_at = CASE
      WHEN gallery_variants.decision_source = 'manual' THEN gallery_variants.decided_at
      WHEN excluded.decision_source = 'manual' THEN excluded.decided_at
      ELSE COALESCE(excluded.decided_at, gallery_variants.decided_at) END,
    matching_revision = excluded.matching_revision,
    updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now');
UPDATE variant_groups
   SET canonical_gid = NULL,
       active_evaluation_id = NULL,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE id IN (SELECT owner_group_id FROM variant_publish_component_owner)
   AND EXISTS (
     SELECT 1 FROM gallery_variants AS member
      JOIN variant_publish_revision_projection AS revision_projection
        ON revision_projection.revision_gid = member.gid
      JOIN variant_publish_components AS component
        ON component.component_gid = revision_projection.component_gid
     WHERE member.group_id = variant_groups.id
       AND member.membership_state = 'confirmed'
       AND revision_projection.revision_gid <> revision_projection.terminal_gid
   );
INSERT OR IGNORE INTO gallery_variants(
  group_id, gid, membership_state, decision_source, match_score,
  evidence_json, matching_revision, decided_at)
  SELECT owner.owner_group_id, component.terminal_gid, 'confirmed',
         'automatic', 0,
         json_object('kind','uploader_revision_terminal'),
         :revision, strftime('%Y-%m-%dT%H:%M:%SZ','now')
    FROM variant_publish_component_owner AS owner
    JOIN variant_publish_components AS component
      ON component.component_gid = owner.component_gid;
UPDATE gallery_variants AS member
   SET membership_state = CASE
         WHEN member.gid = revision_projection.terminal_gid THEN 'confirmed'
         ELSE 'rejected' END,
       decision_source = CASE WHEN member.gid = revision_projection.terminal_gid
                              THEN member.decision_source ELSE 'automatic' END,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
  FROM variant_publish_revision_projection AS revision_projection
  JOIN variant_publish_components AS component
    ON component.component_gid = revision_projection.component_gid
  JOIN variant_publish_component_owner AS owner
    ON owner.component_gid = component.component_gid
 WHERE member.group_id = owner.owner_group_id
   AND member.gid = revision_projection.revision_gid
   AND member.membership_state <> CASE
         WHEN member.gid = revision_projection.terminal_gid THEN 'confirmed'
         ELSE 'rejected' END;
