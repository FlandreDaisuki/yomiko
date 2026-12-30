#!/usr/bin/env bash

# Resumable metadata-first discovery for one leased `discover` job. Remote
# adapters are read-only; every durable transition is guarded by the owning
# run/job lease.

VARIANTS_SEARCH_REQUESTS_PER_CONTINUATION=8
VARIANTS_GDATA_BATCH_SIZE=25
VARIANTS_GDATA_BATCHES_PER_CONTINUATION=4
VARIANTS_POPULARITY_REQUESTS_PER_CONTINUATION=25
VARIANTS_ANNUAL_REDISCOVERY_DAYS=365
VARIANTS_DISCOVERY_BLOCKED_STATUS=76
VARIANTS_DISCOVERY_SQL_DIR="${BASH_SOURCE[0]%/*}/sql/discovery"

variants_discovery_validate_id() {
  [[ "$1" =~ ^[1-9][0-9]*$ ]]
}

variants_discovery_assert_lease() {
  local run_id="$1" owner="$2"
  [[ "$(db_query \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    "SELECT count(*) FROM variant_discovery_runs
      WHERE id = :run_id AND status = 'running' AND lease_owner = :owner
        AND lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now');")" == 1 ]]
}

variants_discovery_stage_candidate() {
  local run_id="$1" gid="$2" token="$3" origin_json="$4" owner="$5"
  local changed

  variants_discovery_validate_id "${run_id}" || return 1
  variants_validate_gid "${gid}" || return 1
  [[ -n "${token}" ]] || return 1
  jq -e 'type == "object"' >/dev/null <<<"${origin_json}" || return 1
  changed="$(db_write \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :gid ${gid}" \
    ".parameter set :token $(db_parameter_text "${token}")" \
    ".parameter set :origin $(db_parameter_text "${origin_json}")" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    "INSERT INTO variant_discovery_candidates(
       run_id, gid, token, matching_revision, origin_json, state
     )
       SELECT :run_id, :gid, :token, run.matching_revision,
              json_array(json(:origin)), 'gdata_pending'
         FROM variant_discovery_runs AS run WHERE run.id = :run_id
          AND run.status = 'running' AND run.lease_owner = :owner
          AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
     ON CONFLICT(run_id, gid, token) DO UPDATE SET
       origin_json = CASE WHEN EXISTS (
         SELECT 1 FROM json_each(variant_discovery_candidates.origin_json)
          WHERE json(value) = json(:origin)
       ) THEN variant_discovery_candidates.origin_json
       ELSE json_insert(variant_discovery_candidates.origin_json, '\$[#]',
                        json(:origin)) END,
       updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now');
     SELECT changes();")" || return
  [[ "${changed}" == 1 ]]
}

variants_discovery_stage_seeds() {
  local run_id="$1" group_id="$2" owner="$3"
  local counts

  variants_discovery_assert_lease "${run_id}" "${owner}" || return 1

  counts="$(db_write \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :group_id ${group_id}" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    "BEGIN IMMEDIATE;
     INSERT OR IGNORE INTO variant_discovery_candidates(
       run_id, gid, token, matching_revision, origin_json, state
     )
       SELECT :run_id, member.gid, gallery.token, run.matching_revision,
              json_array(json_object('kind', 'seed', 'gid', member.gid)),
              'gdata_pending'
         FROM gallery_variants AS member
         JOIN galleries AS gallery ON gallery.gid = member.gid
         JOIN variant_discovery_runs AS run ON run.id = :run_id
        WHERE member.group_id = :group_id
          AND member.membership_state = 'confirmed'
          AND run.status = 'running' AND run.lease_owner = :owner
          AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
          AND length(COALESCE(gallery.token, '')) > 0;
     -- A provider-level error is not a valid empty snapshot. Requeue every
     -- errored candidate at the next seed refresh so a transient response
     -- cannot fall through to query planning (or a permanent code 66).
     UPDATE variant_discovery_candidates
        SET state='gdata_pending', last_error_class=NULL, last_error=NULL,
            updated_at=strftime('%Y-%m-%dT%H:%M:%SZ','now')
      WHERE run_id=:run_id AND state='error'
        AND EXISTS (SELECT 1 FROM variant_discovery_runs AS run
                     WHERE run.id=:run_id AND run.status='running'
                       AND run.lease_owner=:owner
                       AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ','now'));
     SELECT (SELECT count(*) FROM gallery_variants
              WHERE group_id = :group_id AND membership_state = 'confirmed')
            || '|' ||
            (SELECT count(*) FROM variant_discovery_candidates AS candidate
              WHERE candidate.run_id = :run_id AND EXISTS (
                SELECT 1 FROM json_each(candidate.origin_json)
                 WHERE json_extract(value, '$.kind') = 'seed'));
     COMMIT;")" || return
  [[ "${counts%%|*}" == "${counts#*|}" && "${counts%%|*}" != 0 ]]
}

variants_discovery_stage_chain_links() {
  local run_id="$1" source_gid="$2" metadata_json="$3" owner="$4"
  local relation linked_gid linked_token origin

  for relation in first parent current; do
    linked_gid="$(jq -r --arg relation "${relation}" '.[$relation + "_gid"] // empty' <<<"${metadata_json}")"
    linked_token="$(jq -r --arg relation "${relation}" '.[$relation + "_token"] // empty' <<<"${metadata_json}")"
    [[ "${linked_gid}" =~ ^[1-9][0-9]*$ && -n "${linked_token}" ]] || continue
    [[ "${linked_gid}" != "${source_gid}" ]] || continue
    origin="$(jq -nc --argjson from_gid "${source_gid}" --arg relation "${relation}" \
      '{kind:"uploader_revision",from_gid:$from_gid,relation:$relation}')"
    variants_discovery_stage_candidate "${run_id}" "${linked_gid}" "${linked_token}" "${origin}" "${owner}" || return
  done
}

variants_discovery_pending_gdata_json() {
  local run_id="$1" origin_kind="$2"
  local origin_filter='1'
  case "${origin_kind}" in
  seed | uploader_revision)
    origin_filter="EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
      WHERE json_extract(value, '$.kind') = '${origin_kind}')"
    ;;
  all) ;;
  *) return 1 ;;
  esac
  db_query \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :batch_size ${VARIANTS_GDATA_BATCH_SIZE}" \
    "SELECT COALESCE(json_group_array(json_array(gid, token)), json('[]'))
       FROM (SELECT candidate.gid, candidate.token
               FROM variant_discovery_candidates AS candidate
              WHERE candidate.run_id = :run_id
                AND candidate.state IN ('discovered', 'gdata_pending')
                AND ${origin_filter}
              ORDER BY candidate.gid, candidate.token
              LIMIT :batch_size);"
}

variants_discovery_store_gdata_entry() {
  local run_id="$1" entry_json="$2" follow_chain="$3" owner="$4"
  local gid token status metadata error
  gid="$(jq -r '.gid' <<<"${entry_json}")"
  token="$(jq -r '.token' <<<"${entry_json}")"
  status="$(jq -r '.status' <<<"${entry_json}")"
  if [[ "${status}" == ok ]]; then
    metadata="$(jq -c '.metadata' <<<"${entry_json}")"
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    db_write \
      ".parameter set :run_id ${run_id}" \
      ".parameter set :gid ${gid}" \
      ".parameter set :token $(db_parameter_text "${token}")" \
      ".parameter set :metadata $(db_parameter_text "${metadata}")" \
      ".parameter set :owner $(db_parameter_text "${owner}")" \
      "UPDATE variant_discovery_candidates
          SET gdata_json = json(:metadata),
              expunged = CASE json_extract(:metadata, '$.expunged')
                           WHEN 1 THEN 1 ELSE 0 END,
              state = 'gdata_complete', last_error_class = NULL,
              last_error = NULL,
              updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
        WHERE run_id = :run_id AND gid = :gid AND token = :token
          AND EXISTS (SELECT 1 FROM variant_discovery_runs AS run
                       WHERE run.id = :run_id AND run.status = 'running'
                         AND run.lease_owner = :owner
                         AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now'));" || return
    if [[ "${follow_chain}" -eq 1 ]]; then
      variants_discovery_stage_chain_links "${run_id}" "${gid}" "${metadata}" "${owner}" || return
    fi
  else
    error="$(jq -r '.error // "gdata unavailable"' <<<"${entry_json}")"
    db_write \
      ".parameter set :run_id ${run_id}" \
      ".parameter set :gid ${gid}" \
      ".parameter set :token $(db_parameter_text "${token}")" \
      ".parameter set :error $(db_parameter_text "${error}")" \
      ".parameter set :owner $(db_parameter_text "${owner}")" \
      "UPDATE variant_discovery_candidates
          SET state = 'error', last_error_class = 'permanent',
              last_error = :error,
              updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
        WHERE run_id = :run_id AND gid = :gid AND token = :token
          AND EXISTS (SELECT 1 FROM variant_discovery_runs AS run
                       WHERE run.id = :run_id AND run.status = 'running'
                         AND run.lease_owner = :owner
                         AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now'));" || return
  fi
}

# Fetch at most the fixed gdata continuation budget. Prints the number still
# pending for the selected origin kind.
variants_discovery_fetch_gdata() {
  local run_id="$1" origin_kind="$2" follow_chain="$3" owner="$4"
  local batches=0 requested response entry
  while ((batches < VARIANTS_GDATA_BATCHES_PER_CONTINUATION)); do
    requested="$(variants_discovery_pending_gdata_json "${run_id}" "${origin_kind}")" || return
    [[ "$(jq 'length' <<<"${requested}")" -gt 0 ]] || break
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    response="$(exh_api_get_gallery_data_batch "${requested}")" || return 75
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    jq -e --argjson requested "${requested}" '
      . as $response
      | type == "object" and (.entries | type == "array")
      and (.entries | length) == ($requested | length)
      and all(.entries[];
        (.gid | type == "number") and (.token | type == "string")
        and (.status == "ok" or .status == "error"))
      and all($requested[];
        . as $pair
        | any($response.entries[]; .gid == $pair[0] and .token == $pair[1]))
    ' >/dev/null 2>&1 <<<"${response}" || return 75
    while IFS= read -r entry; do
      variants_discovery_store_gdata_entry "${run_id}" "${entry}" "${follow_chain}" "${owner}" || return
    done < <(jq -c '.entries[]' <<<"${response}")
    batches=$((batches + 1))
  done
  requested="$(variants_discovery_pending_gdata_json "${run_id}" "${origin_kind}")" || return
  jq 'length' <<<"${requested}"
}

variants_discovery_set_phase() {
  local run_id="$1" owner="$2" phase="$3" cursor_json="${4:-null}"
  jq -e 'type == "object" or type == "null"' >/dev/null <<<"${cursor_json}" || return 1
  local changed
  changed="$(db_write \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    ".parameter set :phase $(db_parameter_text "${phase}")" \
    ".parameter set :cursor $(db_parameter_text "${cursor_json}")" \
    "UPDATE variant_discovery_runs
        SET phase = :phase,
            cursor_json = CASE WHEN :cursor = 'null' THEN NULL ELSE json(:cursor) END,
            updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
      WHERE id = :run_id AND status = 'running' AND lease_owner = :owner
        AND lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now');
     SELECT changes();")" || return
  [[ "${changed}" == 1 ]]
}

variants_discovery_seed_phase() {
  local run_id="$1" group_id="$2" owner="$3"
  local pending seeds_json query_plan cursor
  variants_discovery_stage_seeds "${run_id}" "${group_id}" "${owner}" || return 65
  pending="$(variants_discovery_fetch_gdata "${run_id}" seed 1 "${owner}")" || return $?
  if [[ "${pending}" -gt 0 ]]; then
    printf '{"phase":"seed_refresh","continued":true}\n'
    return 64
  fi
  [[ "$(db_query ".parameter set :run_id ${run_id}" \
    "SELECT count(*) FROM variant_discovery_candidates
      WHERE run_id=:run_id AND state='error';")" == 0 ]] || return 75
  seeds_json="$(db_query \
    ".parameter set :run_id ${run_id}" \
    "SELECT json_object('seeds', COALESCE(json_group_array(json(gdata_json)), json('[]')))
       FROM variant_discovery_candidates AS candidate
      WHERE candidate.run_id = :run_id AND candidate.gdata_json IS NOT NULL
        AND EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
                     WHERE json_extract(value, '$.kind') = 'seed');")" || return
  [[ "$(jq '.seeds | length' <<<"${seeds_json}")" -gt 0 ]] || return 66
  query_plan="$(printf '%s' "${seeds_json}" | variants_matching_plan_queries)" || return
  cursor="$(jq -c '. + {query_index:0,mode:"normal",page:0}' <<<"${query_plan}")" || return
  variants_discovery_set_phase "${run_id}" "${owner}" chain_walk "${cursor}" || return
  printf '{"phase":"chain_walk","continued":false}\n'
}

variants_discovery_chain_phase() {
  local run_id="$1" owner="$2" cursor="$3" pending
  pending="$(variants_discovery_fetch_gdata "${run_id}" uploader_revision 1 "${owner}")" || return $?
  if [[ "${pending}" -gt 0 ]]; then
    printf '{"phase":"chain_walk","continued":true}\n'
    return 64
  fi
  [[ "$(db_query ".parameter set :run_id ${run_id}" \
    "SELECT count(*) FROM variant_discovery_candidates
      WHERE run_id=:run_id AND state='error';")" == 0 ]] || return 75
  variants_discovery_set_phase "${run_id}" "${owner}" search "${cursor}" || return
  printf '{"phase":"search","continued":false}\n'
}

variants_discovery_search_throttle() {
  sleep 3
}

variants_discovery_search_phase() {
  local run_id="$1" owner="$2" cursor="$3"
  local request_count=0 query_index mode page query_entry query response terminal next_page origin result gid token query_count
  query_count="$(jq '.queries | length' <<<"${cursor}")"
  query_index="$(jq -r '.query_index' <<<"${cursor}")"
  mode="$(jq -r '.mode' <<<"${cursor}")"
  page="$(jq -r '.page' <<<"${cursor}")"
  while ((query_index < query_count && request_count < VARIANTS_SEARCH_REQUESTS_PER_CONTINUATION)); do
    query_entry="$(jq -c --argjson index "${query_index}" '.queries[$index]' <<<"${cursor}")"
    query="$(jq -r '.query' <<<"${query_entry}")"
    ((request_count == 0)) || variants_discovery_search_throttle
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    response="$(exh_search_gallery "${query}" "${mode}" "${page}")" || return 75
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    while IFS= read -r result; do
      gid="$(jq -r '.gid' <<<"${result}")"
      token="$(jq -r '.token' <<<"${result}")"
      origin="$(jq -nc --arg query "${query}" --arg mode "${mode}" \
        --argjson page "${page}" --argjson seeds "$(jq -c '.origins' <<<"${query_entry}")" \
        '{kind:"search",query:$query,mode:$mode,page:$page,query_origins:$seeds}')"
      variants_discovery_stage_candidate "${run_id}" "${gid}" "${token}" "${origin}" "${owner}" || return
    done < <(jq -c '.results[]' <<<"${response}")
    terminal="$(jq -r '.terminal' <<<"${response}")"
    if [[ "${terminal}" == true ]]; then
      if [[ "${mode}" == normal ]]; then
        mode=expunged
        page=0
      else
        query_index=$((query_index + 1))
        mode=normal
        page=0
      fi
    else
      next_page="$(jq -r '.next_page' <<<"${response}")"
      [[ "${next_page}" =~ ^[0-9]+$ && "${next_page}" -gt "${page}" ]] || return 67
      page="${next_page}"
    fi
    request_count=$((request_count + 1))
  done
  cursor="$(jq -c --argjson query_index "${query_index}" --arg mode "${mode}" \
    --argjson page "${page}" '.query_index=$query_index | .mode=$mode | .page=$page' <<<"${cursor}")"
  if ((query_index >= query_count)); then
    variants_discovery_set_phase "${run_id}" "${owner}" gdata "${cursor}" || return
    printf '{"phase":"gdata","continued":false,"search_requests":%s}\n' "${request_count}"
  else
    variants_discovery_set_phase "${run_id}" "${owner}" search "${cursor}" || return
    jq -nc --argjson requests "${request_count}" '{phase:"search",continued:true,search_requests:$requests}'
    return 64
  fi
}

variants_discovery_gdata_phase() {
  local run_id="$1" owner="$2" cursor="$3" pending
  pending="$(variants_discovery_fetch_gdata "${run_id}" all 1 "${owner}")" || return $?
  if [[ "${pending}" -gt 0 ]]; then
    printf '{"phase":"gdata","continued":true}\n'
    return 64
  fi
  variants_discovery_set_phase "${run_id}" "${owner}" popularity "${cursor}" || return
  printf '{"phase":"popularity","continued":false}\n'
}

variants_discovery_popularity_phase() {
  local run_id="$1" owner="$2" cursor="$3"
  local count=0 candidate gid token popularity fetched_at remaining
  while ((count < VARIANTS_POPULARITY_REQUESTS_PER_CONTINUATION)); do
    candidate="$(db_query \
      ".parameter set :run_id ${run_id}" \
      "SELECT json_object('gid', gid, 'token', token)
         FROM variant_discovery_candidates
        WHERE run_id = :run_id AND state = 'gdata_complete'
        ORDER BY gid, token LIMIT 1;")" || return
    [[ -n "${candidate}" ]] || break
    gid="$(jq -r '.gid' <<<"${candidate}")"
    token="$(jq -r '.token' <<<"${candidate}")"
    fetched_at="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    popularity="$(exh_get_gallery_popularity "${gid}" "${token}" "${fetched_at}")" || return 75
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    db_write \
      ".parameter set :run_id ${run_id}" \
      ".parameter set :gid ${gid}" \
      ".parameter set :token $(db_parameter_text "${token}")" \
      ".parameter set :popularity $(db_parameter_text "${popularity}")" \
      ".parameter set :owner $(db_parameter_text "${owner}")" \
      "UPDATE variant_discovery_candidates
          SET popularity_json = json(:popularity), state = 'complete',
              updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
        WHERE run_id = :run_id AND gid = :gid AND token = :token
          AND state = 'gdata_complete'
          AND EXISTS (SELECT 1 FROM variant_discovery_runs AS run
                       WHERE run.id = :run_id AND run.status = 'running'
                         AND run.lease_owner = :owner
                         AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now'));" || return
    count=$((count + 1))
  done
  remaining="$(db_query ".parameter set :run_id ${run_id}" \
    "SELECT count(*) FROM variant_discovery_candidates
      WHERE run_id = :run_id AND state = 'gdata_complete';")" || return
  if [[ "${remaining}" -gt 0 ]]; then
    jq -nc --argjson requests "${count}" '{phase:"popularity",continued:true,popularity_requests:$requests}'
    return 64
  fi
  variants_discovery_set_phase "${run_id}" "${owner}" publish "${cursor}" || return
  jq -nc --argjson requests "${count}" '{phase:"publish",continued:false,popularity_requests:$requests}'
}

# Freeze matching evidence before publication. The feedback source remains the
# comparison anchor while all confirmed members contribute search queries.
variants_discovery_build_evidence() {
  local run_id="$1" group_id="$2" owner="$3"
  local source_json chain_json candidate_json payload evidence gid token

  variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
  source_json="$(db_query \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :group_id ${group_id}" \
    "SELECT COALESCE(
       (SELECT json_patch(candidate.gdata_json,
                 COALESCE(candidate.popularity_json, json('{}')))
          FROM variant_discovery_candidates AS candidate
          JOIN variant_groups AS grouped ON grouped.source_gid = candidate.gid
         WHERE candidate.run_id = :run_id AND grouped.id = :group_id
           AND candidate.state = 'complete'
         ORDER BY candidate.token LIMIT 1),
       (SELECT json_object(
          'gid', gallery.gid, 'token', gallery.token,
          'title', gallery.title, 'title_jpn', gallery.title_jpn,
          'filecount', gallery.file_count, 'expunged', gallery.expunged,
          'tags', CASE WHEN json_valid(gallery.tags) THEN json(gallery.tags)
                       ELSE json('[]') END,
          'rating', gallery.rating,
          'uploader', gallery.uploader, 'posted', gallery.posted,
          'filesize', gallery.filesize, 'thumb', gallery.thumb,
          'first_gid', gallery.first_gid, 'first_token', gallery.first_token,
          'parent_gid', gallery.parent_gid, 'parent_token', gallery.parent_token,
          'current_gid', gallery.current_gid, 'current_token', gallery.current_token,
          'favorite_count', gallery.favorite_count,
          'rating_count', gallery.rating_count,
          'popularity_fetched_at', gallery.popularity_fetched_at)
          FROM galleries AS gallery JOIN variant_groups AS grouped
            ON grouped.source_gid = gallery.gid WHERE grouped.id = :group_id)
     );")" || return
  [[ -n "${source_json}" ]] || return 66

  chain_json="$(db_query \
    ".parameter set :run_id ${run_id}" \
    "SELECT COALESCE(json_group_array(gid), json('[]')) FROM (
       SELECT DISTINCT candidate.gid
         FROM variant_discovery_candidates AS candidate,
              json_each(candidate.origin_json) AS origin
        WHERE candidate.run_id = :run_id
          AND json_extract(origin.value, '$.kind') = 'uploader_revision'
        ORDER BY candidate.gid
     );")" || return

  while IFS= read -r candidate_json; do
    gid="$(jq -r '.gid' <<<"${candidate_json}")"
    token="$(jq -r '.token' <<<"${candidate_json}")"
    payload="$(jq -nc \
      --argjson source "${source_json}" \
      --argjson candidate "$(jq -c '.snapshot' <<<"${candidate_json}")" \
      --argjson chain_gids "${chain_json}" \
      --argjson origins "$(jq -c '.origins' <<<"${candidate_json}")" \
      '{source:$source,candidate:$candidate,chain_gids:$chain_gids,origins:$origins}')" || return
    evidence="$(printf '%s' "${payload}" | variants_matching_evidence_json)" || return
    variants_discovery_assert_lease "${run_id}" "${owner}" || return 1
    db_write \
      ".parameter set :run_id ${run_id}" \
      ".parameter set :gid ${gid}" \
      ".parameter set :token $(db_parameter_text "${token}")" \
      ".parameter set :evidence $(db_parameter_text "${evidence}")" \
      ".parameter set :owner $(db_parameter_text "${owner}")" \
      "UPDATE variant_discovery_candidates
          SET evidence_json = json(:evidence),
              updated_at = strftime('%Y-%m-%dT%H:%M:%SZ', 'now')
        WHERE run_id = :run_id AND gid = :gid AND token = :token
          AND state = 'complete'
          AND EXISTS (SELECT 1 FROM variant_discovery_runs AS run
                       WHERE run.id = :run_id AND run.status = 'running'
                         AND run.lease_owner = :owner
                         AND run.lease_expires_at > strftime('%Y-%m-%dT%H:%M:%SZ', 'now'));" || return
  done < <(db_query \
    ".parameter set :run_id ${run_id}" \
    "SELECT json_object(
       'gid', gid, 'token', token, 'origins', json(origin_json),
       'snapshot', json(json_patch(gdata_json,
                     COALESCE(popularity_json, json('{}')))))
       FROM variant_discovery_candidates
      WHERE run_id = :run_id AND state = 'complete'
      ORDER BY gid, token;")
}

# Return the first bounded reason for a staged publication that cannot be
# committed.  This runs after the publication transaction has rolled back, so
# it only inspects the durable provider snapshot and never mutates live rows.
variants_discovery_publish_block_reason() {
  local run_id="$1"
  local output_mode="${2:-reason}"
  db_query \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :mode $(db_parameter_text "${output_mode}")" \
    "WITH candidates AS (
       SELECT candidate.* FROM variant_discovery_candidates AS candidate
        WHERE candidate.run_id=:run_id AND candidate.state='complete'
     ), rows AS (
       SELECT candidate.gid, candidate.token,
              json_extract(candidate.gdata_json,'$.first_gid') AS first_gid,
              json_extract(candidate.gdata_json,'$.first_token') AS first_token,
              json_extract(candidate.gdata_json,'$.parent_gid') AS parent_gid,
              json_extract(candidate.gdata_json,'$.parent_token') AS parent_token,
              json_extract(candidate.gdata_json,'$.current_gid') AS current_gid,
              json_extract(candidate.gdata_json,'$.current_token') AS current_token,
              json_extract(candidate.gdata_json,'$.filecount') AS file_count,
              json_extract(candidate.gdata_json,'$.tags') AS tags,
              json_extract(candidate.popularity_json,'$.favorite_count') AS favorite_count,
              json_extract(candidate.popularity_json,'$.rating_count') AS rating_count
         FROM candidates AS candidate
       UNION ALL
       SELECT gallery.gid, gallery.token, gallery.first_gid, gallery.first_token,
              gallery.parent_gid, gallery.parent_token, gallery.current_gid,
              gallery.current_token, gallery.file_count, gallery.tags,
              gallery.favorite_count, gallery.rating_count
         FROM galleries AS gallery
        WHERE NOT EXISTS (SELECT 1 FROM candidates AS candidate
                           WHERE candidate.gid=gallery.gid)
     ), relation_pairs AS (
       SELECT gid AS source_gid, 'first' AS relation, first_gid AS target_gid,
              first_token AS target_token FROM rows
       UNION ALL SELECT gid, 'parent', parent_gid, parent_token FROM rows
       UNION ALL SELECT gid, 'current', current_gid, current_token FROM rows
     ), relation_facts AS (
       SELECT pair.*,
              CASE WHEN (pair.target_gid IS NULL) = (pair.target_token IS NULL)
                   THEN 1 ELSE 0 END AS pair_complete,
              CASE WHEN pair.target_gid IS NULL THEN 1
                   WHEN EXISTS (SELECT 1 FROM rows AS target
                                 WHERE target.gid=pair.target_gid) THEN 1 ELSE 0 END
                AS target_fetched,
              CASE WHEN pair.target_gid IS NULL THEN 1
                   WHEN EXISTS (SELECT 1 FROM rows AS target
                                 WHERE target.gid=pair.target_gid
                                   AND target.token IS pair.target_token) THEN 1 ELSE 0 END
                AS token_matched
         FROM relation_pairs AS pair
     ), valid_edges AS (
       SELECT CASE WHEN relation='parent' THEN target_gid ELSE source_gid END AS from_gid,
              CASE WHEN relation='parent' THEN source_gid ELSE target_gid END AS to_gid,
              relation
         FROM relation_facts
        WHERE relation IN ('parent','current') AND pair_complete=1
          AND (target_gid IS NULL OR (target_fetched=1 AND token_matched=1))
          AND target_gid IS NOT NULL
     ), undirected(from_gid,to_gid) AS (
       SELECT from_gid,to_gid FROM valid_edges
       UNION
       SELECT to_gid,from_gid FROM valid_edges
     ), walk(root_gid,gid) AS (
       SELECT gid,gid FROM rows
       UNION
       SELECT walk.root_gid,edge.to_gid
         FROM walk JOIN undirected AS edge ON edge.from_gid=walk.gid
     ), component_map AS (
       SELECT gid,MIN(root_gid) AS component_gid FROM walk GROUP BY gid
     ), component_members AS (
       SELECT gid,component_gid FROM component_map
     ), candidate_components AS (
       SELECT DISTINCT map.component_gid
         FROM candidates AS candidate
         JOIN component_map AS map ON map.gid=candidate.gid
     ), cycle_reach(start_gid,gid) AS (
       SELECT from_gid,to_gid FROM valid_edges
       UNION
       SELECT reach.start_gid,edge.to_gid
         FROM cycle_reach AS reach JOIN valid_edges AS edge
           ON edge.from_gid=reach.gid
     ), component_stats AS (
       SELECT member.component_gid,
              COUNT(*) AS component_size,
              SUM(CASE WHEN NOT EXISTS (
                    SELECT 1 FROM valid_edges AS edge
                     WHERE edge.from_gid=member.gid) THEN 1 ELSE 0 END)
                AS terminal_count,
              MAX(CASE WHEN EXISTS (
                    SELECT 1 FROM relation_facts AS fact
                     JOIN component_members AS source
                       ON source.gid=fact.source_gid
                      AND source.component_gid=member.component_gid
                    WHERE fact.pair_complete=0
                       OR (fact.target_gid IS NOT NULL
                           AND (fact.target_fetched=0 OR fact.token_matched=0)))
                       THEN 1 ELSE 0 END) AS has_broken_relation,
              MAX(CASE WHEN EXISTS (
                    SELECT 1 FROM cycle_reach AS reach
                     JOIN component_members AS cycle_member
                       ON cycle_member.component_gid=member.component_gid
                      AND cycle_member.gid=reach.start_gid
                    WHERE reach.start_gid=reach.gid)
                       THEN 1 ELSE 0 END) AS has_cycle,
              MAX(CASE WHEN (SELECT COUNT(*) FROM valid_edges AS edge
                              WHERE edge.relation='parent'
                                AND edge.from_gid=member.gid)>1
                       THEN 1 ELSE 0 END) AS has_parent_branch,
              MAX(CASE WHEN (SELECT COUNT(*) FROM valid_edges AS edge
                              WHERE edge.relation='current'
                                AND edge.from_gid=member.gid)>1
                       THEN 1 ELSE 0 END) AS has_current_branch
         FROM component_members AS member
        GROUP BY member.component_gid
     ), component_current_inputs AS (
       SELECT DISTINCT map.component_gid
         FROM candidates AS candidate
         JOIN component_map AS map ON map.gid=candidate.gid
        WHERE EXISTS (SELECT 1 FROM json_each(candidate.origin_json)
                       WHERE json_extract(value,'$.kind') IN
                             ('seed','uploader_revision'))
     ), terminal_rows AS (
       SELECT rows.*, map.component_gid
         FROM rows
         JOIN component_map AS map ON map.gid=rows.gid
        WHERE NOT EXISTS (SELECT 1 FROM valid_edges AS edge
                           WHERE edge.from_gid=rows.gid)
     ), reasons(reason, priority) AS (
       SELECT 'reference_incomplete', 5 WHERE EXISTS (
         SELECT 1 FROM variant_discovery_candidates
          WHERE run_id=:run_id AND state='error')
       UNION ALL SELECT 'token_mismatch', 10 WHERE EXISTS (
         SELECT 1 FROM candidates GROUP BY gid HAVING COUNT(DISTINCT token)>1)
       UNION ALL SELECT 'relation_conflict', 20 WHERE EXISTS (
         SELECT 1 FROM candidates
          WHERE (json_extract(gdata_json,'$.first_gid') IS NULL) IS NOT
                    (json_extract(gdata_json,'$.first_token') IS NULL)
             OR (json_extract(gdata_json,'$.parent_gid') IS NULL) IS NOT
                    (json_extract(gdata_json,'$.parent_token') IS NULL)
             OR (json_extract(gdata_json,'$.current_gid') IS NULL) IS NOT
                    (json_extract(gdata_json,'$.current_token') IS NULL))
       UNION ALL SELECT 'token_mismatch', 30 WHERE EXISTS (
         SELECT 1 FROM candidates AS candidate
          JOIN galleries AS target
            ON target.gid IN (json_extract(candidate.gdata_json,'$.first_gid'),
                              json_extract(candidate.gdata_json,'$.parent_gid'),
                              json_extract(candidate.gdata_json,'$.current_gid'))
          WHERE (target.gid=json_extract(candidate.gdata_json,'$.first_gid')
                 AND target.token IS NOT json_extract(candidate.gdata_json,'$.first_token'))
             OR (target.gid=json_extract(candidate.gdata_json,'$.parent_gid')
                 AND target.token IS NOT json_extract(candidate.gdata_json,'$.parent_token'))
             OR (target.gid=json_extract(candidate.gdata_json,'$.current_gid')
                 AND target.token IS NOT json_extract(candidate.gdata_json,'$.current_token')))
       UNION ALL SELECT 'token_mismatch', 31 WHERE EXISTS (
         SELECT 1 FROM candidates AS candidate
          JOIN galleries AS existing ON existing.gid = candidate.gid
         WHERE existing.token IS NOT candidate.token
            OR existing.token IS NOT json_extract(candidate.gdata_json,'$.token'))
       UNION ALL SELECT 'reference_incomplete', 40 WHERE EXISTS (
         SELECT 1 FROM candidates AS candidate
          JOIN json_each(json_array(
            json_object('gid',json_extract(candidate.gdata_json,'$.first_gid'),
                        'token',json_extract(candidate.gdata_json,'$.first_token')),
            json_object('gid',json_extract(candidate.gdata_json,'$.parent_gid'),
                        'token',json_extract(candidate.gdata_json,'$.parent_token')),
            json_object('gid',json_extract(candidate.gdata_json,'$.current_gid'),
                        'token',json_extract(candidate.gdata_json,'$.current_token')))) AS relation
         WHERE json_extract(relation.value,'$.gid') IS NOT NULL
           AND NOT EXISTS (SELECT 1 FROM candidates AS staged
                            WHERE staged.gid=json_extract(relation.value,'$.gid'))
           AND NOT EXISTS (SELECT 1 FROM galleries AS fetched
                            WHERE fetched.gid=json_extract(relation.value,'$.gid')))
       UNION ALL SELECT 'cycle', 41 WHERE EXISTS (
         SELECT 1 FROM component_stats AS stats
          WHERE stats.has_cycle=1
            AND stats.component_gid IN (SELECT component_gid FROM candidate_components))
       UNION ALL SELECT 'branch', 42 WHERE EXISTS (
         SELECT 1 FROM component_stats AS stats
          WHERE (stats.has_parent_branch=1 OR stats.has_current_branch=1)
            AND stats.component_gid IN (SELECT component_gid FROM candidate_components))
       UNION ALL SELECT 'multiple_terminals', 43 WHERE EXISTS (
         SELECT 1 FROM component_stats AS stats
          WHERE stats.terminal_count<>1
            AND stats.component_gid IN (SELECT component_gid FROM candidate_components))
       UNION ALL SELECT 'relation_conflict', 44 WHERE EXISTS (
         SELECT 1
           FROM relation_facts AS first_fact
           JOIN component_map AS source ON source.gid=first_fact.source_gid
           JOIN component_map AS target ON target.gid=first_fact.target_gid
           JOIN component_stats AS stats ON stats.component_gid=source.component_gid
          WHERE first_fact.relation='first'
            AND first_fact.pair_complete=1
            AND stats.component_size > 1
            AND source.component_gid IN (SELECT component_gid FROM candidate_components)
            AND source.component_gid<>target.component_gid)
       UNION ALL SELECT 'scoring_input_incomplete', 50 WHERE EXISTS (
         SELECT 1 FROM terminal_rows AS terminal
          WHERE terminal.component_gid IN
                  (SELECT component_gid FROM component_current_inputs)
            AND (terminal.file_count IS NULL
              OR terminal.favorite_count IS NULL
              OR terminal.rating_count IS NULL))
       UNION ALL SELECT 'scope_incomplete', 60 WHERE EXISTS (
         SELECT 1 FROM terminal_rows AS terminal
          WHERE terminal.component_gid IN
                  (SELECT component_gid FROM component_current_inputs)
            AND NOT (EXISTS (SELECT 1 FROM json_each(terminal.tags)
                              WHERE value='language:chinese')
                 AND EXISTS (SELECT 1 FROM json_each(terminal.tags)
                              WHERE value='other:tankoubon')))
     ), reason_counts(reason, blocked_count) AS (
       SELECT 'reference_incomplete', COUNT(*)
         FROM variant_discovery_candidates
        WHERE run_id=:run_id AND state='error'
       UNION ALL
       SELECT 'token_mismatch', COUNT(*)
         FROM (
           SELECT map.component_gid
             FROM relation_facts AS fact
             JOIN component_map AS map ON map.gid=fact.source_gid
            WHERE map.component_gid IN (SELECT component_gid FROM candidate_components)
              AND fact.token_matched=0
           UNION
           SELECT map.component_gid
             FROM candidates AS candidate
             JOIN component_map AS map ON map.gid=candidate.gid
             JOIN galleries AS existing ON existing.gid=candidate.gid
            WHERE map.component_gid IN (SELECT component_gid FROM candidate_components)
              AND (existing.token IS NOT candidate.token
                OR existing.token IS NOT json_extract(candidate.gdata_json,'$.token'))
         ) AS token_conflicts
       UNION ALL
       SELECT 'reference_incomplete', COUNT(DISTINCT map.component_gid)
         FROM relation_facts AS fact
         JOIN component_map AS map ON map.gid=fact.source_gid
        WHERE map.component_gid IN (SELECT component_gid FROM candidate_components)
          AND fact.target_gid IS NOT NULL AND fact.target_fetched=0
       UNION ALL
       SELECT 'relation_conflict', COUNT(*)
         FROM component_stats AS stats
        WHERE stats.component_gid IN (SELECT component_gid FROM candidate_components)
          AND stats.has_broken_relation=1
       UNION ALL
       SELECT 'cycle', COUNT(*)
         FROM component_stats AS stats
        WHERE stats.component_gid IN (SELECT component_gid FROM candidate_components)
          AND stats.has_cycle=1
       UNION ALL
       SELECT 'branch', COUNT(*)
         FROM component_stats AS stats
        WHERE stats.component_gid IN (SELECT component_gid FROM candidate_components)
          AND (stats.has_parent_branch=1 OR stats.has_current_branch=1)
       UNION ALL
       SELECT 'multiple_terminals', COUNT(*)
         FROM component_stats AS stats
        WHERE stats.component_gid IN (SELECT component_gid FROM candidate_components)
          AND stats.terminal_count<>1
       UNION ALL
       SELECT 'scoring_input_incomplete', COUNT(DISTINCT terminal.component_gid)
         FROM terminal_rows AS terminal
        WHERE terminal.component_gid IN
                (SELECT component_gid FROM component_current_inputs)
          AND (terminal.file_count IS NULL
            OR terminal.favorite_count IS NULL
            OR terminal.rating_count IS NULL)
       UNION ALL
       SELECT 'scope_incomplete', COUNT(DISTINCT terminal.component_gid)
         FROM terminal_rows AS terminal
        WHERE terminal.component_gid IN
                (SELECT component_gid FROM component_current_inputs)
          AND NOT (EXISTS (SELECT 1 FROM json_each(terminal.tags)
                            WHERE value='language:chinese')
               AND EXISTS (SELECT 1 FROM json_each(terminal.tags)
                            WHERE value='other:tankoubon'))
     ), selected AS (
       SELECT reason FROM reasons ORDER BY priority LIMIT 1
     )
       SELECT CASE WHEN :mode='count' THEN CAST(MAX(1, COALESCE((
                SELECT blocked_count FROM reason_counts
                 WHERE reason=selected.reason), 1)) AS TEXT)
                 ELSE selected.reason END
       FROM selected;"
}

variants_discovery_reset_blocked_run() {
  local run_id="$1" job_id="$2" reason="$3" owner="$4"
  local blocked_count retry_json
  blocked_count="$(variants_discovery_publish_block_reason "${run_id}" count)" || return
  [[ "${blocked_count}" =~ ^[1-9][0-9]*$ ]] || blocked_count=1
  retry_json="$(variants_worker_retry_discovery_job "${job_id}" "${owner}" \
    "${reason}" 1 "${reason}" "${blocked_count}")" || return
  printf '%s\n' "${retry_json}"
}

# Return the bidirectional identity/revision closure seeded by staged candidates.
# Publish calls this inside BEGIN IMMEDIATE so group and relation membership are
# fresh for the same atomic transaction that consumes the projection.
variants_discovery_publish_scope_sql() {
  cat <<'SQL'
     -- Seed from publication candidates and close over alternating identity
     -- and revision edges. This includes identities attached to a terminal
     -- reached through a predecessor/current revision chain.
     CREATE TEMP TABLE variant_publish_scope_gid(gid INTEGER PRIMARY KEY);
     WITH RECURSIVE identity_link(source_gid,target_gid) AS MATERIALIZED (
       SELECT grouped.source_gid,member.gid
         FROM variant_groups AS grouped
         JOIN gallery_variants AS member ON member.group_id=grouped.id
        WHERE grouped.identity_active=1
          AND member.membership_state='confirmed'
          AND grouped.source_gid IS NOT NULL
       UNION
       SELECT member.gid,grouped.source_gid
         FROM variant_groups AS grouped
         JOIN gallery_variants AS member ON member.group_id=grouped.id
        WHERE grouped.identity_active=1
          AND member.membership_state='confirmed'
          AND grouped.source_gid IS NOT NULL
       UNION
       SELECT low_gid,high_gid FROM gallery_identity_pairs
       UNION
       SELECT high_gid,low_gid FROM gallery_identity_pairs
       UNION
       SELECT grouped.source_gid,review.candidate_gid
         FROM variant_reviews AS review
         JOIN variant_groups AS grouped ON grouped.id=review.group_id
        WHERE review.review_type='candidate_identity'
          AND grouped.source_gid IS NOT NULL AND review.candidate_gid IS NOT NULL
       UNION
       SELECT review.candidate_gid,grouped.source_gid
         FROM variant_reviews AS review
         JOIN variant_groups AS grouped ON grouped.id=review.group_id
        WHERE review.review_type='candidate_identity'
          AND grouped.source_gid IS NOT NULL AND review.candidate_gid IS NOT NULL
       UNION
       SELECT grouped.source_gid,CAST(choice.value AS INTEGER)
         FROM variant_reviews AS review
         JOIN variant_groups AS grouped ON grouped.id=review.group_id
         JOIN json_each(review.choices_json) AS choice
        WHERE review.review_type='winner'
          AND grouped.source_gid IS NOT NULL
          AND json_type(choice.value)='integer'
       UNION
       SELECT CAST(choice.value AS INTEGER),grouped.source_gid
         FROM variant_reviews AS review
         JOIN variant_groups AS grouped ON grouped.id=review.group_id
         JOIN json_each(review.choices_json) AS choice
        WHERE review.review_type='winner'
          AND grouped.source_gid IS NOT NULL
          AND json_type(choice.value)='integer'
       UNION
       SELECT source.gid,target.gid
         FROM galleries AS source
         JOIN galleries AS target
           ON target.gid=source.parent_gid AND target.token IS source.parent_token
        WHERE source.parent_gid IS NOT NULL AND source.parent_token IS NOT NULL
       UNION
       SELECT target.gid,source.gid
         FROM galleries AS source
         JOIN galleries AS target
           ON target.gid=source.parent_gid AND target.token IS source.parent_token
        WHERE source.parent_gid IS NOT NULL AND source.parent_token IS NOT NULL
       UNION
       SELECT source.gid,target.gid
         FROM galleries AS source
         JOIN galleries AS target
           ON target.gid=source.current_gid AND target.token IS source.current_token
        WHERE source.current_gid IS NOT NULL AND source.current_token IS NOT NULL
       UNION
       SELECT target.gid,source.gid
         FROM galleries AS source
         JOIN galleries AS target
           ON target.gid=source.current_gid AND target.token IS source.current_token
        WHERE source.current_gid IS NOT NULL AND source.current_token IS NOT NULL
     ), identity_walk(gid) AS (
       SELECT gid FROM variant_publish_candidates
       UNION
       SELECT grouped.source_gid FROM variant_groups AS grouped
        WHERE grouped.id=:group_id AND grouped.source_gid IS NOT NULL
       UNION
       SELECT identity_link.target_gid
         FROM identity_walk
         JOIN identity_link ON identity_link.source_gid=identity_walk.gid
     )
     INSERT OR IGNORE INTO variant_publish_scope_gid(gid)
       SELECT gid FROM identity_walk WHERE gid IS NOT NULL;
SQL
}

# Publication uses the scope prepared in the current writer transaction.
variants_publish_revisions_sql() {
  heredoc_print <<'SQL'
CREATE TEMP TABLE variant_publish_revision_projection AS
WITH RECURSIVE revision_seed(gid) AS MATERIALIZED (
  SELECT requested.gid FROM variant_publish_scope_gid AS requested
   WHERE EXISTS (SELECT 1 FROM galleries AS gallery WHERE gallery.gid=requested.gid)
),
SQL
  variants_revision_projection_sql chain members || return
  heredoc_print <<'SQL'
SELECT revision_gid,terminal_gid,component_gid,component_size,ready,
       is_terminal,blocked_reason,component_gids FROM revision_projection;
SQL
}

# Publish a completed discovery snapshot and finish its leased job atomically.
variants_discovery_publish() {
  local run_id="$1" job_id="$2" group_id="$3" owner="$4"
  local step preflight_reason scope_sql revision_sql reconcile_sql
  local -A sql=()

  # Load every step before writing evidence or starting the publication.
  for step in prepare check_projection publish_candidates merge_groups \
    project_decisions retarget_work publish_reviews finalize; do
    if ! sql["${step}"]="$(<"${VARIANTS_DISCOVERY_SQL_DIR}/${step}.sql")" ||
      [[ -z "${sql[${step}]}" ]]; then
      log_err "Cannot load discovery publication step ${step}."
      return 1
    fi
  done

  # Run the same SQL before and after the group and review changes.
  reconcile_sql="$(variants_identity_reconcile_sql publish)" || return

  variants_discovery_build_evidence "${run_id}" "${group_id}" "${owner}" || return $?
  preflight_reason="$(variants_discovery_publish_block_reason "${run_id}")" || return 1
  if [[ -n "${preflight_reason}" ]]; then
    return "${VARIANTS_DISCOVERY_BLOCKED_STATUS}"
  fi

  scope_sql="$(variants_discovery_publish_scope_sql)" || return
  revision_sql="$(variants_publish_revisions_sql)" || return

  db_write \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :job_id ${job_id}" \
    ".parameter set :group_id ${group_id}" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    ".parameter set :revision ${VARIANTS_MATCHING_REVISION}" \
    ".parameter set :annual_days ${VARIANTS_ANNUAL_REDISCOVERY_DAYS}" \
    "BEGIN IMMEDIATE;" \
    "${sql[prepare]}" \
    "${scope_sql}" \
    "${revision_sql}" \
    "${sql[check_projection]}" \
    "${reconcile_sql}" \
    "${sql[publish_candidates]}" \
    "${sql[merge_groups]}" \
    "${sql[project_decisions]}" \
    "${sql[retarget_work]}" \
    "${sql[publish_reviews]}" \
    "${reconcile_sql}" \
    "${sql[finalize]}" \
    "COMMIT;" || return "${VARIANTS_DISCOVERY_BLOCKED_STATUS}"
}

# Advance exactly one durable phase for one leased discovery job.
variants_worker_handle_discover() {
  local job_json="$1" owner="$2"
  local job_id group_id run_id phase cursor output status=0 current_cursor
  job_id="$(jq -r '.id' <<<"${job_json}")"
  group_id="$(jq -r '.group_id' <<<"${job_json}")"
  run_id="$(jq -r '.run_id' <<<"${job_json}")"
  IFS='|' read -r phase cursor < <(db_query \
    ".parameter set :run_id ${run_id}" \
    ".parameter set :owner $(db_parameter_text "${owner}")" \
    "SELECT phase, COALESCE(cursor_json, 'null')
       FROM variant_discovery_runs
      WHERE id = :run_id AND status = 'running' AND lease_owner = :owner;" \
    )
  [[ -n "${phase:-}" ]] || return 1
  if [[ "$(db_query ".parameter set :group_id ${group_id}" \
    "SELECT identity_active FROM variant_groups WHERE id = :group_id;")" != 1 ]]; then
    variants_worker_cancel_discovery_job "${job_id}" "${owner}" || return
    jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
      '{job_type:"discover",source_gid:$source_gid,status:"cancelled"}'
    return 0
  fi
  case "${phase}" in
  seed_refresh) output="$(variants_discovery_seed_phase "${run_id}" "${group_id}" "${owner}")" || status=$? ;;
  chain_walk) output="$(variants_discovery_chain_phase "${run_id}" "${owner}" "${cursor}")" || status=$? ;;
  search) output="$(variants_discovery_search_phase "${run_id}" "${owner}" "${cursor}")" || status=$? ;;
  gdata) output="$(variants_discovery_gdata_phase "${run_id}" "${owner}" "${cursor}")" || status=$? ;;
  popularity) output="$(variants_discovery_popularity_phase "${run_id}" "${owner}" "${cursor}")" || status=$? ;;
  publish)
    variants_discovery_publish "${run_id}" "${job_id}" "${group_id}" "${owner}" || status=$?
    if [[ "${status}" -eq 0 ]]; then
      return 0
    fi
    if [[ "${status}" -eq "${VARIANTS_DISCOVERY_BLOCKED_STATUS}" ]]; then
      local blocked_reason retry_json
      blocked_reason="$(variants_discovery_publish_block_reason "${run_id}")"
      [[ "${blocked_reason}" =~ ^(reference_incomplete|scope_incomplete|scoring_input_incomplete|token_mismatch|relation_conflict|cycle|branch|multiple_terminals)$ ]] || blocked_reason='relation_conflict'
      retry_json="$(variants_discovery_reset_blocked_run "${run_id}" "${job_id}" \
        "${blocked_reason}" "${owner}")" || return
      if [[ "$(jq -r '.status' <<<"${retry_json}")" == retry_limit_exhausted ]]; then
        jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
          --argjson retry_count "$(jq '.retry_count' <<<"${retry_json}")" \
          --arg error_class "$(jq -r '.error_class' <<<"${retry_json}")" \
          --arg error "$(jq -r '.error' <<<"${retry_json}")" \
          '{job_type:"discover",source_gid:$source_gid,status:"retry_limit_exhausted",
            retry_count:$retry_count,error_class:$error_class,error:$error}'
        return 0
      fi
      jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
        --arg reason "${blocked_reason}" \
        --argjson retry_count "$(jq '.retry_count' <<<"${retry_json}")" \
        --argjson delay "$(jq '.retry_in_seconds' <<<"${retry_json}")" \
        '{job_type:"discover",source_gid:$source_gid,status:"retryable_blocked",
          blocked_reason:$reason,retry_count:$retry_count,retry_in_seconds:$delay}'
      return 0
    fi
    ;;
  *) status=67 ;;
  esac
  if [[ "${status}" -eq 0 || "${status}" -eq 64 ]]; then
    if [[ "$(db_query ".parameter set :group_id ${group_id}" \
      "SELECT identity_active FROM variant_groups WHERE id = :group_id;")" != 1 ]]; then
      variants_worker_cancel_discovery_job "${job_id}" "${owner}" || return
      jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
        '{job_type:"discover",source_gid:$source_gid,status:"cancelled"}'
      return 0
    fi
    current_cursor="$(db_query ".parameter set :run_id ${run_id}" \
      "SELECT COALESCE(cursor_json, 'null') FROM variant_discovery_runs WHERE id = :run_id;")" || return
    variants_worker_continue_job "${job_id}" "${owner}" "${current_cursor}" >/dev/null || return
    jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
      --argjson detail "${output:-null}" \
      '{job_type:"discover",source_gid:$source_gid,status:"continued",detail:$detail}'
    return 0
  fi
  if [[ "${status}" -eq 75 ]]; then
    local retry_json
    retry_json="$(variants_worker_retry_discovery_job "${job_id}" "${owner}" \
      "discovery remote read failed during ${phase}")" || return
    if [[ "$(jq -r '.status' <<<"${retry_json}")" == retry_limit_exhausted ]]; then
      jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
        --argjson retry_count "$(jq '.retry_count' <<<"${retry_json}")" \
        --arg error_class "$(jq -r '.error_class' <<<"${retry_json}")" \
        --arg error "$(jq -r '.error' <<<"${retry_json}")" \
        '{job_type:"discover",source_gid:$source_gid,status:"retry_limit_exhausted",
          retry_count:$retry_count,error_class:$error_class,error:$error}'
    else
      jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
        --argjson retry_count "$(jq '.retry_count' <<<"${retry_json}")" \
        --argjson delay "$(jq '.retry_in_seconds' <<<"${retry_json}")" \
        '{job_type:"discover",source_gid:$source_gid,status:"retryable_error",
          retry_count:$retry_count,retry_in_seconds:$delay}'
    fi
    return 0
  fi
  variants_worker_fail_job "${job_id}" "${owner}" permanent \
    "discovery failed during ${phase} with status ${status}" >/dev/null || return
  jq -nc --argjson source_gid "$(jq '.source_gid' <<<"${job_json}")" \
    --argjson code "${status}" \
    '{job_type:"discover",source_gid:$source_gid,status:"permanent_error",error_status:$code}'
}
