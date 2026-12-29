-- Use variant_publish_component_owner, variant_publish_group_owner, and
-- variant_publish_revision_projection to move jobs and actions to their owners.
-- Create variant_publish_job_rank and variant_publish_action_retarget.
-- Update variant_actions, variant_jobs, variant_discovery_runs, and
-- variant_discovery_candidates.

-- An already claimed canonical action may be between lease and remote
-- mutation. Superseding it here fences its preflight and finish checks.
UPDATE variant_actions
   SET status='superseded', lease_owner=NULL, lease_expires_at=NULL,
       lease_job_id=NULL,
       completed_at=COALESCE(completed_at,strftime('%Y-%m-%dT%H:%M:%SZ','now')),
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
 WHERE group_id IN (SELECT owner_group_id FROM variant_publish_component_owner)
   AND (action_type IN ('favorite_move','hath_request')
        OR (action_type='archive_cleanup' AND EXISTS (
          SELECT 1 FROM variant_groups AS grouped
           WHERE grouped.id=variant_actions.group_id
             AND grouped.desired_rating=11)))
   AND NOT EXISTS (
     SELECT 1 FROM variant_groups AS grouped
     JOIN variant_evaluations AS evaluation
       ON evaluation.id=grouped.active_evaluation_id
      AND evaluation.state='completed'
      AND evaluation.canonical_gid=grouped.canonical_gid
     JOIN gallery_variants AS canonical
       ON canonical.group_id=grouped.id
      AND canonical.gid=grouped.canonical_gid
      AND canonical.membership_state='confirmed'
     WHERE grouped.id=variant_actions.group_id
       AND grouped.identity_active=1 AND grouped.is_active=1
       AND grouped.desired_rating=11 AND grouped.canonical_gid IS NOT NULL)
   AND status IN ('pending','retryable_error','configuration_error','in_flight');

-- Coalesce every current job for an affected group before changing its
-- group owner.  Releasing duplicate leases first makes the survivor's
-- group/source update safe against the partial unique job index; a stale
-- worker can only finish a cancelled row, which is deliberately a no-op.
CREATE TEMP TABLE variant_publish_job_rank(
  job_id INTEGER PRIMARY KEY,
  owner_group_id INTEGER NOT NULL,
  rank INTEGER NOT NULL
);
INSERT INTO variant_publish_job_rank(job_id, owner_group_id, rank)
  SELECT job.id, owner.owner_group_id,
         ROW_NUMBER() OVER (
           PARTITION BY job.job_type, owner.owner_group_id
           ORDER BY CASE job.status WHEN 'leased' THEN 0 ELSE 1 END,
                    job.id DESC)
    FROM variant_jobs AS job
    JOIN variant_publish_group_owner AS owner
      ON owner.group_id = job.group_id
   WHERE job.status IN ('queued', 'leased');
UPDATE variant_discovery_runs AS run
   SET status = 'cancelled', lease_owner = NULL,
       lease_expires_at = NULL, completed_at = NULL,
       last_error_class = NULL,
       last_error = 'uploader revision publication coalesced duplicate job',
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE run.job_id IN (
   SELECT job_id FROM variant_publish_job_rank WHERE rank > 1)
   AND run.status IN ('running', 'retryable');
DELETE FROM variant_discovery_candidates
 WHERE run_id IN (
   SELECT run.id FROM variant_discovery_runs AS run
    JOIN variant_publish_job_rank AS ranked ON ranked.job_id = run.job_id
   WHERE ranked.rank > 1);
UPDATE variant_jobs AS job
   SET status = 'cancelled', lease_owner = NULL,
       lease_expires_at = NULL,
       completed_at = COALESCE(job.completed_at,
                               strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
       last_error_class = NULL,
       last_error = 'uploader revision publication coalesced duplicate job',
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE job.id IN (
   SELECT job_id FROM variant_publish_job_rank WHERE rank > 1);
UPDATE variant_jobs AS job
   SET group_id = ranked.owner_group_id,
       source_gid = (SELECT grouped.source_gid FROM variant_groups AS grouped
                      WHERE grouped.id = ranked.owner_group_id),
       expected_evaluation_id = CASE WHEN job.job_type = 'evaluate'
                                     THEN NULL ELSE job.expected_evaluation_id END,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
  FROM variant_publish_job_rank AS ranked
 WHERE ranked.job_id = job.id AND ranked.rank = 1;
UPDATE variant_discovery_runs AS run
   SET group_id = (SELECT ranked.owner_group_id
                     FROM variant_publish_job_rank AS ranked
                    WHERE ranked.job_id = run.job_id AND ranked.rank = 1),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE EXISTS (SELECT 1 FROM variant_publish_job_rank AS ranked
                WHERE ranked.job_id = run.job_id AND ranked.rank = 1);

-- Current rating/favourite work follows the terminal, but an in-flight
-- request is first fenced off as superseded.  Its old lease can no
-- longer finish after this transaction; a fresh terminal action is then
-- inserted with the same desired state.  H@H and archive cleanup remain
-- exact-GID history and are intentionally excluded.
CREATE TEMP TABLE variant_publish_action_retarget(
  action_id INTEGER PRIMARY KEY,
  terminal_gid INTEGER NOT NULL,
  owner_group_id INTEGER NOT NULL,
  evaluation_id INTEGER,
  action_type TEXT NOT NULL,
  desired_value TEXT NOT NULL,
  policy_revision_id INTEGER NOT NULL
);
INSERT INTO variant_publish_action_retarget(
  action_id, terminal_gid, owner_group_id, evaluation_id,
  action_type, desired_value, policy_revision_id)
  SELECT action.id, revision_projection.terminal_gid, owner.owner_group_id,
         action.evaluation_id, action.action_type, action.desired_value,
         action.policy_revision_id
    FROM variant_actions AS action
    JOIN variant_publish_revision_projection AS revision_projection
      ON revision_projection.revision_gid = action.gid
     AND revision_projection.ready = 1
     AND revision_projection.revision_gid <> revision_projection.terminal_gid
    JOIN gallery_variants AS terminal_member
      ON terminal_member.gid = revision_projection.terminal_gid
     AND terminal_member.membership_state = 'confirmed'
    -- Losing groups retain exact-GID history, including the terminal.
    -- Retarget through the one surviving owner row to avoid duplicating
    -- an action when a component merged previously separate groups.
    JOIN variant_publish_group_owner AS owner
      ON owner.group_id = terminal_member.group_id
     AND owner.group_id = owner.owner_group_id
   WHERE action.action_type IN ('rating', 'favorite_move', 'favorite_remove')
     AND action.status IN ('pending', 'retryable_error',
                          'configuration_error', 'in_flight');
UPDATE variant_actions AS action
   SET status = 'superseded', lease_owner = NULL,
       lease_expires_at = NULL, lease_job_id = NULL,
       completed_at = COALESCE(action.completed_at,
                               strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE action.id IN (SELECT action_id FROM variant_publish_action_retarget);
INSERT INTO variant_actions(
  group_id, evaluation_id, gid, action_type, desired_value,
  policy_revision_id, status)
  SELECT retarget.owner_group_id, retarget.evaluation_id,
         retarget.terminal_gid, retarget.action_type,
         retarget.desired_value, retarget.policy_revision_id, 'pending'
    FROM variant_publish_action_retarget AS retarget
   WHERE 1
 ON CONFLICT(action_type, gid, desired_value, policy_revision_id)
 DO UPDATE SET
   group_id = excluded.group_id,
   evaluation_id = excluded.evaluation_id,
   status = CASE WHEN variant_actions.status IN ('superseded', 'permanent_error')
                 THEN 'pending' ELSE variant_actions.status END,
   completed_at = CASE WHEN variant_actions.status IN ('superseded', 'permanent_error')
                      THEN NULL ELSE variant_actions.completed_at END,
   available_at = CASE WHEN variant_actions.status IN ('superseded', 'permanent_error')
                      THEN strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
                      ELSE variant_actions.available_at END,
   updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now');
