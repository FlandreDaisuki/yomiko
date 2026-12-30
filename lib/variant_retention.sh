#!/usr/bin/env bash

# Local retention and H@H coordination primitives.  These helpers deliberately
# do not execute remote actions or delete archives on their own except for the
# explicitly guarded alternate-cleanup helper.  The worker owns action
# scheduling; archive completion calls the queue helpers after its final rename.

VARIANTS_HATH_LOCK_DIR="/tmp"
VARIANTS_RETENTION_PRIORITY=500
VARIANTS_HATH_RETRY_INTERVAL_SECONDS=43200
# shellcheck disable=SC2034 # Read by the action executor after this helper returns.
VARIANTS_RETENTION_DELETE_RESULT=""

variants_retention_validate_gid() {
  [[ "${1:-}" =~ ^[1-9][0-9]*$ ]]
}

# Return the stable lock pathname used by both manual and variant-worker H@H
# requests.  The lock is per GID so unrelated requests can proceed in parallel.
variants_hath_lock_path() {
  local gid="$1"
  variants_retention_validate_gid "${gid}" || return 1
  printf '%s/yomiko-hath-%s.lock\n' "${VARIANTS_HATH_LOCK_DIR}" "${gid}"
}

# Acquire a non-blocking per-GID H@H lock.  The second argument is the name of
# a caller-owned variable that receives the open file descriptor.  Status 75
# means another process already owns the lock, matching archive-lock behavior.
variants_hath_lock_acquire() {
  local gid="$1" fd_var="$2" lock_path fd
  variants_retention_validate_gid "${gid}" || return 1
  [[ "${fd_var}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || return 1
  lock_path="$(variants_hath_lock_path "${gid}")" || return
  exec {fd}>"${lock_path}"
  if ! flock -n "${fd}"; then
    eval "exec ${fd}>&-"
    return 75
  fi
  printf -v "${fd_var}" '%s' "${fd}"
}

variants_hath_lock_release() {
  local fd="$1"
  [[ "${fd}" =~ ^[0-9]+$ ]] || return 1
  eval "exec ${fd}>&-"
}

variants_archive_lock_path() {
  local gid="$1"
  variants_retention_validate_gid "${gid}" || return 1
  printf '%s/yomiko-archive-%s.lock\n' "${VARIANTS_HATH_LOCK_DIR}" "${gid}"
}

variants_archive_lock_acquire() {
  local gid="$1" fd_var="$2" lock_path fd
  variants_retention_validate_gid "${gid}" || return 1
  [[ "${fd_var}" =~ ^[a-zA-Z_][a-zA-Z0-9_]*$ ]] || return 1
  lock_path="$(variants_archive_lock_path "${gid}")" || return
  exec {fd}>"${lock_path}"
  if ! flock -n "${fd}"; then
    eval "exec ${fd}>&-"
    return 75
  fi
  printf -v "${fd_var}" '%s' "${fd}"
}

variants_archive_lock_release() {
  local fd="$1"
  [[ "${fd}" =~ ^[0-9]+$ ]] || return 1
  eval "exec ${fd}>&-"
}

# Any parseable same-GID directory below HATH_DOWNLOAD_DIR is considered to be
# in progress or complete.  In particular, galleryinfo.txt is not required:
# the H@H client may have created the directory before the completion marker.
variants_retention_hath_tree_contains_gid() {
  local gid="$1" root="${2:-${HATH_DOWNLOAD_DIR}}" candidate
  local candidate_gid
  variants_retention_validate_gid "${gid}" || return 1
  [[ -d "${root}" ]] || return 1

  while IFS= read -r -d '' candidate; do
    if exh_parse_path_meta_fields "${candidate}" candidate_gid \
      2>/dev/null && [[ "${candidate_gid}" == "${gid}" ]]; then
      return 0
    fi
  done < <(find "${root}" -type d -print0 2>/dev/null)
  return 1
}

# Validate an archive filename and require a regular, non-symlink file beneath
# ARCHIVED_DIR.  Return 2 for an unsafe filename so callers can expose a
# configuration error rather than treating it as an ordinary missing file.
variants_retention_archive_is_regular() {
  local file_path="$1" archive_file
  archive_filename_is_safe "${file_path}" || return 2
  archive_file="${ARCHIVED_DIR}/${file_path}"
  [[ -f "${archive_file}" && ! -L "${archive_file}" ]]
}

# Return the exact GIDs whose recorded archive path is committed. Normal
# callers require a regular file beneath ARCHIVED_DIR; the isolated debug
# playground opts into DB-only evidence for its payload-free snapshot. The SQL
# archive_source_galleries view remains a cheap database projection, so callers
# that need local archive state should use this helper.
variants_retention_committed_archive_gids_json() {
  local rows gid file_path committed_gids=''
  local use_recorded_archive_evidence="${YOMIKO_PLAYGROUND_RECORDED_ARCHIVE_EVIDENCE:-false}"
  rows="$(db_query \
    "SELECT gid || char(9) || COALESCE(file_path,'')
       FROM galleries
      WHERE length(COALESCE(file_path,'')) > 0;")" || return
  while IFS=$'\t' read -r gid file_path; do
    [[ -n "${gid}" && -n "${file_path}" ]] || continue
    # The generated debug playground has the DB snapshot but intentionally
    # omits archive payloads. Its explicit opt-in models recorded archive
    # evidence; all normal callers still require a regular file.
    if [[ "${use_recorded_archive_evidence}" == true ]] ||
      variants_retention_archive_is_regular "${file_path}" 2>/dev/null; then
      committed_gids+="${gid},"
    fi
  done <<<"${rows}"
  if [[ -n "${committed_gids}" ]]; then
    printf '[%s]\n' "${committed_gids%,}"
  else
    printf '[]\n'
  fi
}

# Commit an archive only after its final rename has succeeded.  The path,
# stale deletion marker, and retention/action handoff are one SQLite commit;
# the on-disk manifest retained by the caller makes the rename/database
# boundary recoverable if this transaction fails or the process dies.
variants_retention_commit_archive() {
  local gid="$1" file_path="$2" priority="${3:-${VARIANTS_RETENTION_PRIORITY}}"
  local target_count
  variants_retention_validate_gid "${gid}" || return 1
  archive_filename_is_safe "${file_path}" || return 1
  [[ "${priority}" =~ ^[0-9]+$ ]] || return 1
  variants_retention_archive_is_regular "${file_path}" 2>/dev/null || return 1

  target_count="$(db_write \
    ".parameter set :gid ${gid}" \
    ".parameter set :file_path $(db_parameter_text "${file_path}")" \
    ".parameter set :priority ${priority}" \
    "BEGIN IMMEDIATE;
     CREATE TEMP TABLE variant_archive_commit_target(gid INTEGER PRIMARY KEY);
     INSERT INTO variant_archive_commit_target(gid)
       SELECT gid FROM galleries WHERE gid=:gid;
     UPDATE galleries
        SET file_path=:file_path,
            rated_then_deleted_at=NULL,
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE gid=:gid;
     CREATE TEMP TABLE variant_archive_commit_queue(
       group_id INTEGER PRIMARY KEY,
       source_gid INTEGER NOT NULL
     );
     INSERT INTO variant_archive_commit_queue(group_id,source_gid)
       SELECT grouped.id,grouped.source_gid
         FROM variant_groups AS grouped
        WHERE grouped.identity_active=1 AND grouped.is_active=1
          AND grouped.desired_rating=11
          AND grouped.canonical_gid=:gid;
     UPDATE variant_jobs
        SET priority=MAX(priority,:priority),
            available_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE job_type='reconcile_retention' AND status='queued'
        AND group_id IN (SELECT group_id FROM variant_archive_commit_queue);
     UPDATE variant_jobs
        SET priority=MAX(priority,:priority),
            available_at=strftime('%Y-%m-%dT%H:%M:%SZ','now'),
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE job_type='reconcile_actions' AND status IN ('queued','leased')
        AND group_id IN (SELECT group_id FROM variant_archive_commit_queue);
     INSERT OR IGNORE INTO variant_jobs(
       job_type,group_id,source_gid,priority,status)
       SELECT 'reconcile_retention',group_id,source_gid,:priority,'queued'
         FROM variant_archive_commit_queue;
     INSERT OR IGNORE INTO variant_jobs(
       job_type,group_id,source_gid,priority,status)
       SELECT 'reconcile_actions',group_id,source_gid,:priority,'queued'
         FROM variant_archive_commit_queue;
     SELECT count(*) FROM variant_archive_commit_target;
     COMMIT;")" || return
  [[ "${target_count}" == 1 ]]
}

# Recover a staged archive after any crash between manifest creation, final
# rename, and the path/queue transaction.  A manifest is intentionally kept
# until the commit transaction succeeds, so rerunning this helper is safe.
variants_retention_recover_archive_staging() {
  local stage_dir manifest staged_archive manifest_json gid file_path final_archive
  local lock_fd lock_status commit_count=0
  local had_nullglob=0
  local -a stage_dirs=()

  [[ -d "${ARCHIVED_DIR}" ]] || {
    printf '0\n'
    return 0
  }
  shopt -q nullglob && had_nullglob=1
  shopt -s nullglob
  stage_dirs=("${ARCHIVED_DIR}"/.yomiko-archive-*/)
  for stage_dir in "${stage_dirs[@]}"; do
    manifest="${stage_dir}/commit.json"
    staged_archive="${stage_dir}/archive.7z"
    [[ -f "${manifest}" && ! -L "${manifest}" ]] || continue
    manifest_json="$(<"${manifest}")" || continue
    gid="$(jq -r 'select(.version == 1) | .gid // empty' <<<"${manifest_json}")" || continue
    file_path="$(jq -r 'select(.version == 1) | .file_path // empty' <<<"${manifest_json}")" || continue
    variants_retention_validate_gid "${gid}" || continue
    archive_filename_is_safe "${file_path}" || continue
    final_archive="${ARCHIVED_DIR}/${file_path}"

    lock_fd=''
    lock_status=0
    variants_archive_lock_acquire "${gid}" lock_fd || lock_status=$?
    [[ "${lock_status}" -eq 0 ]] || continue

    # A final regular file may be the result of a rename completed just before
    # the crash.  If the staged payload still exists, it is the newer commit
    # for this manifest and replaces the same deterministic target atomically.
    if [[ -f "${staged_archive}" && ! -L "${staged_archive}" ]]; then
      if [[ -e "${final_archive}" ]] &&
        { [[ ! -f "${final_archive}" ]] || [[ -L "${final_archive}" ]]; }; then
        variants_archive_lock_release "${lock_fd}" || true
        continue
      fi
      if ! mv -f -- "${staged_archive}" "${final_archive}"; then
        variants_archive_lock_release "${lock_fd}" || true
        continue
      fi
    fi

    if variants_retention_archive_is_regular "${file_path}" 2>/dev/null &&
      variants_retention_commit_archive "${gid}" "${file_path}" >/dev/null; then
      rm -rf -- "${stage_dir}"
      commit_count=$((commit_count + 1))
    fi
    variants_archive_lock_release "${lock_fd}" || true
  done
  if [[ "${had_nullglob}" -eq 0 ]]; then
    shopt -u nullglob
  fi
  printf '%s\n' "${commit_count}"
}

# The group and its confirmed members own the archive and its predecessors.
variants_retention_revisions_sql() {
  heredoc_print <<'SQL'
WITH RECURSIVE revision_seed(gid) AS MATERIALIZED (
  SELECT source_gid FROM variant_groups
   WHERE id IN (SELECT group_id FROM variant_retention_target_group)
  UNION
  SELECT gid FROM gallery_variants
   WHERE group_id IN (SELECT group_id FROM variant_retention_target_group)
     AND membership_state='confirmed'
),
SQL
  variants_revision_projection_sql chain
}

# Emit the archive-source CTEs over a caller-supplied target-seeded revision
# projection. These rows preserve migration 028's predecessor fallback and
# blocked-component behavior without expanding its global view.
variants_retention_archive_source_ctes_sql() {
  local revision_relation="${1:-revision_projection}"
  case "${revision_relation}" in
  revision_projection|variant_action_revision_projection) ;;
  *) return 2 ;;
  esac
  cat <<SQL
archive_rows AS (
  SELECT member.terminal_gid AS gid,
         member.component_gid,
         member.revision_gid AS archive_gid,
         gallery.file_path,
         CASE WHEN member.is_terminal=1 THEN 0 ELSE 1 END AS archive_rank
    FROM ${revision_relation} AS member
    JOIN galleries AS gallery ON gallery.gid=member.revision_gid
   WHERE member.ready=1
     AND length(COALESCE(gallery.file_path,''))>0
), ranked AS (
  SELECT archive_rows.*,
         ROW_NUMBER() OVER (
           PARTITION BY archive_rows.gid
           ORDER BY archive_rows.archive_rank,archive_rows.archive_gid DESC
         ) AS rank
    FROM archive_rows
), blocked_archive_rows AS (
  SELECT member.gid,
         member.gid AS terminal_gid,
         revision_projection.component_gid,
         member.gid AS archive_gid,
         gallery.file_path,
         1 AS is_effective,
         0 AS archive_rank
    FROM gallery_variants AS member
    JOIN ${revision_relation} AS revision_projection
      ON revision_projection.revision_gid=member.gid
     AND revision_projection.ready=0
    JOIN galleries AS gallery ON gallery.gid=member.gid
   WHERE member.membership_state='confirmed'
     AND length(COALESCE(gallery.file_path,''))>0
), archive_source AS (
  SELECT terminal.revision_gid AS gid,
         terminal.terminal_gid,
         terminal.component_gid,
         ranked.archive_gid,
         ranked.file_path,
         CASE WHEN ranked.archive_gid=terminal.revision_gid THEN 1 ELSE 0 END AS is_effective,
         COALESCE(ranked.rank,0) AS archive_rank
    FROM ${revision_relation} AS terminal
    LEFT JOIN ranked
      ON ranked.gid=terminal.revision_gid AND ranked.rank=1
   WHERE terminal.ready=1 AND terminal.is_terminal=1
  UNION ALL
  SELECT blocked.gid,blocked.terminal_gid,blocked.component_gid,
         blocked.archive_gid,blocked.file_path,blocked.is_effective,
         blocked.archive_rank
    FROM blocked_archive_rows AS blocked
)
SQL
}

# Resolve the archive source for one or more groups without reading the
# schema-28 global archive_source_galleries view. The target groups seed the
# same uploader-revision projection used by evaluation.
variants_retention_archive_source_snapshot() {
  local group_ids="$1" target_sql='CREATE TEMP TABLE variant_retention_target_group(
    group_id INTEGER PRIMARY KEY
  );' group_id eligible_only="${2:-1}"
  local target_count=0

  [[ "${eligible_only}" == 0 || "${eligible_only}" == 1 ]] || return 1

  while IFS= read -r group_id; do
    [[ -n "${group_id}" ]] || continue
    variants_retention_validate_gid "${group_id}" || return 1
    target_sql+=$'\n'
    target_sql+="INSERT INTO variant_retention_target_group(group_id)
      VALUES (${group_id});"
    target_count=$((target_count + 1))
  done <<<"${group_ids}"
  ((target_count > 0)) || {
    printf '%s\n' ''
    return 0
  }

  db_query \
    "${target_sql}" \
    ".parameter set :eligible_only ${eligible_only}" \
    "$(variants_retention_revisions_sql),
     $(variants_retention_archive_source_ctes_sql)
       SELECT grouped.id || char(9) || grouped.canonical_gid || char(9) ||
            COALESCE(archive_source.archive_gid,'') || char(9) ||
            COALESCE(archive_source.file_path,'')
       FROM variant_retention_target_group AS target
       JOIN variant_groups AS grouped ON grouped.id=target.group_id
      LEFT JOIN archive_source
         ON archive_source.gid=grouped.canonical_gid
      WHERE (:eligible_only=0 OR
        (grouped.identity_active=1 AND grouped.is_active=1
         AND grouped.desired_rating=11))
        AND grouped.canonical_gid IS NOT NULL
      ORDER BY grouped.id;"
}

# Recheck and, when safe, clear a stale canonical path while holding the same
# per-GID lock used by archive.  The result is a small diagnostic object so the
# worker and dry-run surfaces can distinguish waiting states.
variants_retention_recover_group() {
  local group_id="$1" snapshot="${2:-}" group_gid file_path archive_gid
  local lock_fd='' lock_status=0
  local state deadline
  variants_retention_validate_gid "${group_id}" || return 1

  if [[ -z "${snapshot}" ]]; then
    snapshot="$(variants_retention_archive_source_snapshot "${group_id}")" || return
  fi
  [[ -n "${snapshot}" ]] || return 0
  IFS=$'\t' read -r _ group_gid archive_gid file_path <<<"${snapshot}"
  if [[ "${archive_gid}" != "${group_gid}" ]]; then
    file_path=''
  fi

  variants_archive_lock_acquire "${group_gid}" lock_fd || lock_status=$?
  if [[ "${lock_status}" -eq 75 ]]; then
    jq -nc --argjson group_id "${group_id}" --argjson gid "${group_gid}" \
      '{group_id:$group_id,gid:$gid,state:"archive_lock_busy"}'
    return 0
  elif [[ "${lock_status}" -ne 0 ]]; then
    return "${lock_status}"
  fi

  # The archive lock closes the SQLite-update/final-rename race.  Re-read all
  # intent after acquiring it; the first snapshot is only a lock target.
  snapshot="$(variants_retention_archive_source_snapshot "${group_id}")" || {
    variants_archive_lock_release "${lock_fd}" || true
    return 1
  }
  if [[ -z "${snapshot}" ]]; then
    variants_archive_lock_release "${lock_fd}" || true
    return 0
  fi
  IFS=$'\t' read -r _ group_gid archive_gid file_path <<<"${snapshot}"
  if [[ "${archive_gid}" != "${group_gid}" ]]; then
    file_path=''
  fi

  if [[ -n "${file_path}" ]] && ! archive_filename_is_safe "${file_path}"; then
    jq -nc --argjson group_id "${group_id}" --argjson gid "${group_gid}" \
      '{group_id:$group_id,gid:$gid,state:"unsafe_or_non_regular_archive_path"}'
    variants_archive_lock_release "${lock_fd}" || true
    return 0
  fi
  if [[ -n "${file_path}" ]] && [[ -e "${ARCHIVED_DIR}/${file_path}" ||
    -L "${ARCHIVED_DIR}/${file_path}" ]]; then
    if variants_retention_archive_is_regular "${file_path}"; then
      db_write \
        ".parameter set :gid ${group_gid}" \
        ".parameter set :file_path $(db_parameter_text "${file_path}")" \
        "UPDATE galleries
            SET rated_then_deleted_at = NULL,
                updated_at = strftime('%Y-%m-%dT%H:%M:%SZ','now')
          WHERE gid=:gid AND file_path=:file_path
            AND rated_then_deleted_at IS NOT NULL;" || {
        variants_archive_lock_release "${lock_fd}" || true
        return 1
      }
      jq -nc --argjson group_id "${group_id}" --argjson gid "${group_gid}" \
        --arg file_path "${file_path}" \
        '{group_id:$group_id,gid:$gid,state:"canonical_archive_present",file_path:$file_path}'
      variants_archive_lock_release "${lock_fd}" || true
      return 0
    fi
    jq -nc --argjson group_id "${group_id}" --argjson gid "${group_gid}" \
      '{group_id:$group_id,gid:$gid,state:"unsafe_or_non_regular_archive_path"}'
    variants_archive_lock_release "${lock_fd}" || true
    return 0
  fi

  if [[ -n "${file_path}" ]]; then
    db_write \
      ".parameter set :group_id ${group_id}" \
      ".parameter set :gid ${group_gid}" \
      ".parameter set :file_path $(db_parameter_text "${file_path}")" \
      "BEGIN IMMEDIATE;
       UPDATE galleries
          SET file_path=NULL, updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
        WHERE gid=:gid AND file_path=:file_path
          AND EXISTS (SELECT 1 FROM variant_groups AS grouped
                       JOIN variant_evaluations AS evaluation
                         ON evaluation.id=grouped.active_evaluation_id
                        AND evaluation.state='completed'
                      WHERE grouped.id=:group_id AND grouped.identity_active=1
                        AND grouped.is_active=1
                        AND grouped.desired_rating=11
                        AND grouped.canonical_gid=:gid);
       COMMIT;" || {
      variants_archive_lock_release "${lock_fd}" || true
      return 1
    }
  fi

  if variants_retention_hath_tree_contains_gid "${group_gid}"; then
    state=hath_tree_present
    deadline="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  else
    deadline="$(db_query \
      ".parameter set :gid ${group_gid}" \
      ".parameter set :interval ${VARIANTS_HATH_RETRY_INTERVAL_SECONDS}" \
      "SELECT CASE WHEN COALESCE(gallery.hath_last_attempted_at,'') = ''
             THEN strftime('%Y-%m-%dT%H:%M:%SZ','now')
             ELSE MAX(strftime('%Y-%m-%dT%H:%M:%SZ','now'),
                      strftime('%Y-%m-%dT%H:%M:%SZ',gallery.hath_last_attempted_at,
                               '+' || :interval || ' seconds')) END
         FROM galleries AS gallery WHERE gallery.gid=:gid;")" || {
      variants_archive_lock_release "${lock_fd}" || true
      return 1
    }
    if [[ "$(db_query ".parameter set :deadline $(db_parameter_text "${deadline}")" \
      "SELECT CASE WHEN :deadline <= strftime('%Y-%m-%dT%H:%M:%SZ','now')
                    THEN 1 ELSE 0 END;")" == 1 ]]; then
      state=hath_request_due
    else
      state=hath_cooldown
    fi
  fi

  variants_retention_schedule_group "${group_id}" "${state}" "${deadline}" || {
    variants_archive_lock_release "${lock_fd}" || true
    return 1
  }
  jq -nc --argjson group_id "${group_id}" --argjson gid "${group_gid}" \
    --arg state "${state}" --arg available_at "${deadline}" \
    '{group_id:$group_id,gid:$gid,state:$state,available_at:$available_at}'
  variants_archive_lock_release "${lock_fd}" || true
}

variants_retention_schedule_group() {
  local group_id="$1" state="$2" available_at="$3"
  variants_retention_validate_gid "${group_id}" || return 1
  [[ "${state}" == hath_tree_present || "${state}" == hath_cooldown ||
    "${state}" == hath_request_due ]] || return 1
  [[ "${available_at}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1

  db_write \
    ".parameter set :group_id ${group_id}" \
    ".parameter set :state $(db_parameter_text "${state}")" \
    ".parameter set :available_at $(db_parameter_text "${available_at}")" \
    "BEGIN IMMEDIATE;
     CREATE TEMP TABLE variant_current_recovery AS
       SELECT grouped.id AS group_id, grouped.source_gid, grouped.canonical_gid,
              grouped.active_evaluation_id AS evaluation_id,
              evaluation.policy_revision_id AS revision_id
         FROM variant_groups AS grouped
         JOIN variant_evaluations AS evaluation
           ON evaluation.id=grouped.active_evaluation_id
          AND evaluation.state='completed'
        WHERE grouped.id=:group_id AND grouped.identity_active=1
          AND grouped.is_active=1
          AND grouped.desired_rating=11 AND grouped.canonical_gid IS NOT NULL;
     UPDATE variant_actions
        SET status='superseded', lease_owner=NULL, lease_expires_at=NULL,
            lease_job_id=NULL,
            completed_at=COALESCE(variant_actions.completed_at,
                                  strftime('%Y-%m-%dT%H:%M:%SZ','now')),
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE group_id=:group_id AND action_type='archive_cleanup'
        AND status IN ('pending','retryable_error','configuration_error','in_flight')
        AND gid <> (SELECT canonical_gid FROM variant_current_recovery);
     INSERT INTO variant_actions(
       group_id,evaluation_id,gid,action_type,desired_value,
       policy_revision_id)
       SELECT group_id,evaluation_id,canonical_gid,'hath_request','request',revision_id
         FROM variant_current_recovery
        WHERE 1
     ON CONFLICT(action_type,gid,desired_value,policy_revision_id)
     DO UPDATE SET
       group_id=excluded.group_id, evaluation_id=excluded.evaluation_id,
       status=CASE
         WHEN variant_actions.status='in_flight' THEN variant_actions.status
         WHEN :state='hath_tree_present' AND variant_actions.status='succeeded'
           THEN variant_actions.status ELSE 'pending' END,
       available_at=:available_at,
       completed_at=CASE
         WHEN variant_actions.status='in_flight' THEN variant_actions.completed_at
         WHEN :state='hath_tree_present' AND variant_actions.status='succeeded'
           THEN variant_actions.completed_at ELSE NULL END,
       last_error_class=CASE
         WHEN variant_actions.status='in_flight' THEN variant_actions.last_error_class
         WHEN :state='hath_tree_present' AND variant_actions.status='succeeded'
           THEN variant_actions.last_error_class ELSE NULL END,
       last_error=CASE
         WHEN variant_actions.status='in_flight' THEN variant_actions.last_error
         WHEN :state='hath_tree_present' AND variant_actions.status='succeeded'
           THEN variant_actions.last_error ELSE NULL END,
       updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now');
     UPDATE variant_jobs
        SET priority=MAX(priority, ${VARIANTS_RETENTION_PRIORITY}),
            available_at=:available_at,
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE group_id=:group_id AND job_type='reconcile_actions'
        AND status IN ('queued','leased');
     INSERT OR IGNORE INTO variant_jobs(
       job_type,group_id,source_gid,priority,status,available_at)
       SELECT 'reconcile_actions',group_id,source_gid,${VARIANTS_RETENTION_PRIORITY},
              'queued',:available_at FROM variant_current_recovery;
     COMMIT;"
}

variants_retention_schedule_recovery() {
  local group_rows group_id recovery_required groups='' result count=0
  local snapshots snapshot_group snapshot_gid snapshot_archive_gid snapshot_file_path
  local -A recovery_marked_group=()
  group_rows="$(db_query \
    "SELECT grouped.id || char(9) || CASE
              WHEN canonical.rated_then_deleted_at IS NOT NULL THEN '1' ELSE '0' END
         FROM variant_groups AS grouped
         JOIN variant_evaluations AS evaluation
           ON evaluation.id=grouped.active_evaluation_id AND evaluation.state='completed'
         LEFT JOIN galleries AS canonical ON canonical.gid=grouped.canonical_gid
        WHERE grouped.identity_active=1 AND grouped.is_active=1
          AND grouped.desired_rating=11 AND grouped.canonical_gid IS NOT NULL
        ORDER BY grouped.id;")" || return
  [[ -n "${group_rows}" ]] || {
    printf '0\n'
    return 0
  }
  while IFS=$'\t' read -r group_id recovery_required; do
    [[ -n "${group_id}" ]] || continue
    groups+="${group_id}"$'\n'
    [[ "${recovery_required}" == 1 ]] && recovery_marked_group["${group_id}"]=1
  done <<<"${group_rows}"
  groups="${groups%$'\n'}"
  snapshots="$(variants_retention_archive_source_snapshot "${groups}")" || return
  while IFS=$'\t' read -r snapshot_group snapshot_gid snapshot_archive_gid snapshot_file_path; do
    [[ -n "${snapshot_group}" ]] || continue
    # Healthy canonical archives need no per-GID lock, projection recheck, or
    # no-op UPDATE on every worker tick. Missing, predecessor, unsafe, and
    # non-regular paths still take the full locked recovery path below.
    if [[ -z "${recovery_marked_group[${snapshot_group}]:-}" &&
      "${snapshot_archive_gid}" == "${snapshot_gid}" &&
      -n "${snapshot_file_path}" ]] &&
      archive_filename_is_safe "${snapshot_file_path}" &&
      [[ -f "${ARCHIVED_DIR}/${snapshot_file_path}" &&
        ! -L "${ARCHIVED_DIR}/${snapshot_file_path}" ]]; then
      continue
    fi
    result="$(variants_retention_recover_group "${snapshot_group}" \
      "${snapshot_group}"$'\t'"${snapshot_gid}"$'\t'"${snapshot_archive_gid}"$'\t'"${snapshot_file_path}")" || return
    [[ -n "${result}" ]] && count=$((count + 1))
  done <<<"${snapshots}"
  printf '%s\n' "${count}"
}

# Delete one alternate only when a separately supplied canonical archive is
# currently present.  A missing alternate is an idempotent no-op.  Unsafe paths
# and an absent canonical are visible non-success results and must not mutate
# the database; the worker records the corresponding action outcome.
variants_retention_delete_alternate() {
  local canonical_path="$1" alternate_path="$2"
  local canonical_file alternate_file

  VARIANTS_RETENTION_DELETE_RESULT=""
  variants_retention_archive_is_regular "${canonical_path}" || return $?
  archive_filename_is_safe "${alternate_path}" || return 2
  canonical_file="${ARCHIVED_DIR}/${canonical_path}"
  alternate_file="${ARCHIVED_DIR}/${alternate_path}"
  [[ "${canonical_file}" != "${alternate_file}" ]] || return 2

  if [[ ! -e "${alternate_file}" ]]; then
    VARIANTS_RETENTION_DELETE_RESULT="missing"
    return 0
  fi
  [[ -f "${alternate_file}" && ! -L "${alternate_file}" ]] || return 2
  rm -- "${alternate_file}" || return 1
  # shellcheck disable=SC2034 # Read by the action executor.
  VARIANTS_RETENTION_DELETE_RESULT="deleted"
}

# Coalesce retention reconciliation after a successful archive rename.  The
# filesystem gate is intentionally checked before this transaction, while the
# SQL transaction rechecks that the GID is still the active rating-11
# canonical.  Existing queued/leased jobs are preserved and only their
# priority/availability are refreshed.
variants_retention_queue_for_gid() {
  local gid="$1" priority="${2:-${VARIANTS_RETENTION_PRIORITY}}"
  variants_retention_validate_gid "${gid}" || return 1
  [[ "${priority}" =~ ^[0-9]+$ ]] || return 1

  db_write \
    ".parameter set :gid ${gid}" \
    ".parameter set :priority ${priority}" \
    "BEGIN IMMEDIATE;
     CREATE TEMP TABLE variant_retention_queue(
       group_id INTEGER PRIMARY KEY,
       source_gid INTEGER NOT NULL
     );
     INSERT INTO variant_retention_queue(group_id, source_gid)
       SELECT grouped.id, grouped.source_gid
         FROM variant_groups AS grouped
        WHERE grouped.identity_active = 1 AND grouped.is_active = 1
          AND grouped.desired_rating = 11
          AND grouped.canonical_gid = :gid;
     UPDATE variant_jobs
        SET priority = MAX(priority, :priority),
            available_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
            updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
      WHERE job_type = 'reconcile_retention' AND status = 'queued'
        AND group_id IN (SELECT group_id FROM variant_retention_queue);
     UPDATE variant_jobs
        SET priority = MAX(priority, :priority),
            available_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
            updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
      WHERE job_type = 'reconcile_actions' AND status IN ('queued','leased')
        AND group_id IN (SELECT group_id FROM variant_retention_queue);
     INSERT OR IGNORE INTO variant_jobs(
       job_type, group_id, source_gid, priority, status
     )
       SELECT 'reconcile_retention', group_id, source_gid, :priority, 'queued'
         FROM variant_retention_queue;
     INSERT OR IGNORE INTO variant_jobs(
       job_type, group_id, source_gid, priority, status
     )
       SELECT 'reconcile_actions', group_id, source_gid, :priority, 'queued'
         FROM variant_retention_queue;
     SELECT count(*) FROM variant_retention_queue;
     COMMIT;"
}

# Startup self-heal for the unavoidable rename/database handoff window: the
# archive is already committed, but the process may have died before the
# post-rename queue call.  Only canonical paths that are safe regular files are
# queued; a stale database path never authorizes cleanup.
variants_retention_self_heal() {
  local group_id canonical_gid archive_gid file_path queued=0 groups snapshots
  groups="$(db_query \
    "SELECT grouped.id
       FROM variant_groups AS grouped
      WHERE grouped.identity_active=1 AND grouped.is_active=1
        AND grouped.desired_rating=11
        AND grouped.canonical_gid IS NOT NULL
        AND NOT EXISTS (
          SELECT 1 FROM variant_jobs AS job
           WHERE job.group_id=grouped.id
             AND job.job_type='reconcile_retention'
             AND job.status='completed'
             AND job.completed_at>=COALESCE((SELECT terminal.updated_at
                                              FROM galleries AS terminal
                                             WHERE terminal.gid=grouped.canonical_gid), '')
        )
      ORDER BY grouped.id;")" || return
  [[ -n "${groups}" ]] || {
    printf '0\n'
    return 0
  }
  snapshots="$(variants_retention_archive_source_snapshot "${groups}")" || return

  while IFS=$'\t' read -r group_id canonical_gid archive_gid file_path; do
    [[ -n "${group_id}" ]] || continue
    if [[ "${archive_gid}" == "${canonical_gid}" ]] &&
      [[ -n "${file_path}" ]] && variants_retention_archive_is_regular "${file_path}"; then
      variants_retention_queue_for_gid "${canonical_gid}" >/dev/null || return
      queued=$((queued + 1))
    fi
  done <<<"${snapshots}"
  printf '%s\n' "${queued}"
}
