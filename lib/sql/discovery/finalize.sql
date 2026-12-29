-- Finish :run_id and :job_id for :group_id. Use :revision and :annual_days
-- to schedule discovery. Read variant_publish_context, variant_publish_candidates,
-- variant_publish_component_owner, variant_publish_job_rank, identity_gid_class,
-- identity_actionable_review, and identity_group_review_state.
-- Create variant_publish_counts. Update variant_groups, variant_jobs,
-- variant_discovery_candidates, and variant_discovery_runs. Return the result as JSON.

CREATE TEMP TABLE variant_publish_counts(
  published INTEGER NOT NULL, pending_reviews INTEGER NOT NULL
);
INSERT INTO variant_publish_counts(published, pending_reviews)
  SELECT (SELECT count(*) FROM variant_publish_candidates),
         (SELECT count(DISTINCT actionable.review_id)
            FROM identity_actionable_review AS actionable
            JOIN identity_gid_class AS member_class
              ON member_class.class_gid IN (
                   actionable.low_class_gid, actionable.high_class_gid)
           WHERE member_class.active_group_id=:group_id);

UPDATE variant_groups
   SET review_state = (
         SELECT projected.review_state
           FROM identity_group_review_state AS projected
          WHERE projected.group_id=variant_groups.id),
       last_discovered_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       completed_matching_revision = :revision,
       next_discovery_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now',
                             '+' || :annual_days || ' days'),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE id IN (SELECT owner_group_id FROM variant_publish_component_owner)
   AND EXISTS (SELECT 1 FROM variant_publish_context);
UPDATE variant_jobs
   SET priority = MAX(priority, 100),
       available_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
 WHERE group_id IN (SELECT owner_group_id FROM variant_publish_component_owner)
   AND job_type = 'evaluate' AND status = 'queued'
   AND EXISTS (SELECT 1 FROM variant_groups AS grouped
                WHERE grouped.id = variant_jobs.group_id AND grouped.desired_rating = 11)
   AND NOT EXISTS (
     SELECT 1 FROM identity_actionable_review AS actionable
     JOIN identity_gid_class AS member_class
       ON member_class.class_gid IN (
            actionable.low_class_gid,actionable.high_class_gid)
     WHERE member_class.active_group_id=variant_jobs.group_id);
INSERT OR IGNORE INTO variant_jobs(
  job_type, group_id, source_gid, priority, status)
  SELECT 'evaluate', grouped.id, grouped.source_gid, 100, 'queued'
    FROM variant_groups AS grouped
   WHERE grouped.id IN (SELECT owner_group_id FROM variant_publish_component_owner)
     AND grouped.desired_rating = 11
     AND NOT EXISTS (
       SELECT 1 FROM identity_actionable_review AS actionable
       JOIN identity_gid_class AS member_class
         ON member_class.class_gid IN (
              actionable.low_class_gid,actionable.high_class_gid)
       WHERE member_class.active_group_id=grouped.id);
-- Lower ratings do not create winner work, but a terminal replacement
-- must still reconcile the exact-GID remote rating/favorite actions.
INSERT OR IGNORE INTO variant_jobs(
  job_type, group_id, source_gid, priority, status)
  SELECT 'reconcile_actions', grouped.id, grouped.source_gid, 100, 'queued'
    FROM variant_groups AS grouped
   WHERE grouped.id IN (SELECT owner_group_id FROM variant_publish_component_owner)
     AND grouped.desired_rating BETWEEN 1 AND 10;
-- Candidate staging is disposable only after publication has completed.
-- Keeping this deletion in the same transaction makes rollback preserve
-- both the frozen candidates and the resumable cursor.
DELETE FROM variant_discovery_candidates WHERE run_id = :run_id;
UPDATE variant_discovery_runs SET cursor_json = NULL
 WHERE id = :run_id AND EXISTS (SELECT 1 FROM variant_publish_context)
   AND EXISTS (SELECT 1 FROM variant_publish_job_rank AS ranked
                WHERE ranked.job_id = :job_id AND ranked.rank = 1);
UPDATE variant_discovery_runs
   SET status = 'completed', lease_owner = NULL, lease_expires_at = NULL,
       completed_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       last_error_class = NULL, last_error = NULL,
       blocked_reason = NULL, blocked_component_count = 0
 WHERE id = :run_id AND EXISTS (SELECT 1 FROM variant_publish_context)
   AND EXISTS (SELECT 1 FROM variant_publish_job_rank AS ranked
                WHERE ranked.job_id = :job_id AND ranked.rank = 1);
UPDATE variant_jobs
   SET status = 'completed', lease_owner = NULL, lease_expires_at = NULL,
       completed_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
       last_error_class = NULL, last_error = NULL
 WHERE id = :job_id AND EXISTS (SELECT 1 FROM variant_publish_context)
   AND EXISTS (SELECT 1 FROM variant_publish_job_rank AS ranked
                WHERE ranked.job_id = :job_id AND ranked.rank = 1);
SELECT json_object(
  'job_type', 'discover',
  'source_gid', (SELECT source_gid FROM variant_groups WHERE id = :group_id),
  'status', 'completed',
  'published', (SELECT published FROM variant_publish_counts),
  'pending_reviews', (SELECT pending_reviews FROM variant_publish_counts),
  'evaluation_queued', json(CASE WHEN EXISTS (
     SELECT 1 FROM variant_jobs WHERE group_id = :group_id
       AND job_type = 'evaluate' AND status = 'queued')
     THEN 'true' ELSE 'false' END));
