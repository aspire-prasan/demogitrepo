#!/bin/bash
set -euo pipefail

# ══════════════════════════════════════════════════════════════════════════════
# Concierto 2.0 — Post-Deploy Startup Script (with Step Selector)
# Steps:
# 1. Run partition.sh
# 2. Fix NATS JetStream data directory permissions
# 3. Patch all .env files with environment-specific values
# 4. Start Docker services (Phase 1: core one-by-one; wait for port ready before next)
#    (Phase 2: remaining in parallel)
# ══════════════════════════════════════════════════════════════════════════════

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\[0;31m'; GREEN='\[0;32m'; YELLOW='\[1;33m'
CYAN='\[0;36m'; BOLD='\[1m'; RESET='\[0m'
info() { echo -e "${CYAN}[INFO]${RESET} $*"; }
ok()   { echo -e "${GREEN}[OK]${RESET} $*"; }
warn() { echo -e "${YELLOW}[WARN]${RESET} $*"; }
err()  { echo -e "${RED}[ERROR]${RESET} $*" >&2; }
header(){ echo -e "
${BOLD}${CYAN}══════════════════════════════════════════════════${RESET}";
          echo -e "${BOLD}${CYAN} $*${RESET}";
          echo -e "${BOLD}${CYAN}══════════════════════════════════════════════════${RESET}"; }
divider(){ echo -e "${CYAN}──────────────────────────────────────────────────${RESET}"; }
prompt() {
  # prompt <variable_name> <display_label> <default_value>
  local __var=$1 label=$2 default=$3 _val
  read -r -p " ${label} [default: ${default}]: " _val
  printf -v "$__var" '%s' "${_val:-$default}"
}

# ─────────────────────────────────────────────────────────────────────────────
# Step Selection (single: "4", range: "2-3", list: "1,4", or "all")
# ─────────────────────────────────────────────────────────────────────────────
RUN_STEP_1=false
RUN_STEP_2=false
RUN_STEP_3=false
RUN_STEP_4=false

normalize_spec() {
  local s="$1"
  s="${s,,}"          # lowercase
  s="${s// to /-}"    # allow "2 to 3"
  s="${s// /}"        # remove spaces
  echo "$s"
}

set_flags_from_spec() {
  local spec; spec="$(normalize_spec "$1")"
  local tok start end i

  # Default to 'all' if empty
  if [[ -z "$spec" || "$spec" == "all" ]]; then
    RUN_STEP_1=true; RUN_STEP_2=true; RUN_STEP_3=true; RUN_STEP_4=true
    return
  fi

  IFS=',' read -ra TOKS <<< "$spec"
  for tok in "${TOKS[@]}"; do
    if [[ "$tok" =~ ^([1-4])\-([1-4])$ ]]; then
      start="${BASH_REMATCH[1]}"; end="${BASH_REMATCH[2]}"
      if (( start <= end )); then
        for i in $(seq "$start" "$end"); do
          case "$i" in
            1) RUN_STEP_1=true ;;
            2) RUN_STEP_2=true ;;
            3) RUN_STEP_3=true ;;
            4) RUN_STEP_4=true ;;
          esac
        done
      fi
    elif [[ "$tok" =~ ^[1-4]$ ]]; then
      case "$tok" in
        1) RUN_STEP_1=true ;;
        2) RUN_STEP_2=true ;;
        3) RUN_STEP_3=true ;;
        4) RUN_STEP_4=true ;;
      esac
    else
      warn "Ignoring invalid step token: '$tok'"
    fi
  done
}

# Optional CLI: ./post-deploy.sh --steps "2-3,4"
STEPS_SPEC=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --steps) STEPS_SPEC="$2"; shift 2 ;;
    -h|--help)
      cat <<'HELP'
Usage: ./post-deploy.sh [--steps "<spec>"]

  <spec> can be:
    all        -> run steps 1-4
    4          -> run only step 4
    2-3        -> run steps 2 and 3
    1,4        -> run steps 1 and 4
    2 to 4     -> range with the word 'to' also works

Examples:
  ./post-deploy.sh
  ./post-deploy.sh --steps "4"
  ./post-deploy.sh --steps "2-3,4"
HELP
      exit 0
      ;;
    *) shift ;;
  esac
done

if [[ -z "$STEPS_SPEC" ]]; then
  echo ""
  info "Choose which steps to run: single (e.g., 4), range (2-3), list (1,4), or 'all'"
  prompt STEPS_SPEC "Steps to run" "all"
fi

set_flags_from_spec "$STEPS_SPEC"
echo ""
ok "Selected steps: $( [[ $RUN_STEP_1 == true ]] && echo -n '1 ' )$( [[ $RUN_STEP_2 == true ]] && echo -n '2 ' )$( [[ $RUN_STEP_3 == true ]] && echo -n '3 ' )$( [[ $RUN_STEP_4 == true ]] && echo -n '4 ' )"
divider

# Provide safe defaults for variables that Step 4 might need even if Step 3 is skipped
ENV_BASE_DEFAULT="/home/alpine/deploy"
NETWORK="cmigrate"

# ══════════════════════════════════════════════════════════════════════════════
# Step 1 — Run partition.sh
# ══════════════════════════════════════════════════════════════════════════════
if $RUN_STEP_1; then
  header "Step 1 — Run partition.sh"
  prompt PARTITION_SCRIPT "Path to partition.sh" "/home/alpine/partition.sh"
  if [[ -f "$PARTITION_SCRIPT" ]]; then
    info "Running $PARTITION_SCRIPT ..."
    bash "$PARTITION_SCRIPT"
    ok "partition.sh completed."
  else
    warn "File not found: $PARTITION_SCRIPT — skipping."
    read -r -p " Continue anyway? [y/N]: " _cont
    [[ "${_cont,,}" == "y" ]] || { err "Aborted by user."; exit 1; }
  fi
fi

# ══════════════════════════════════════════════════════════════════════════════
# Step 2 — NATS JetStream Directory Permissions
# ══════════════════════════════════════════════════════════════════════════════
if $RUN_STEP_2; then
  header "Step 2 — NATS JetStream Directory Permissions"
  prompt NATS_DIR "NATS JetStream data path" "/opt/cmigrate/nats/jetstream_data"
  info "Setting chmod 777 on $NATS_DIR ..."
  if [[ -d "$NATS_DIR" ]]; then
    chmod 777 "$NATS_DIR"
    ok "Permissions set on $NATS_DIR"
  else
    warn "Directory not found: $NATS_DIR"
    read -r -p " Create it and apply permissions? [y/N]: " _create
    if [[ "${_create,,}" == "y" ]]; then
      mkdir -p "$NATS_DIR"
      chmod 777 "$NATS_DIR"
      ok "Created and set permissions on $NATS_DIR"
    else
      warn "Skipped NATS directory permissions."
    fi
  fi
fi

# ══════════════════════════════════════════════════════════════════════════════
# Step 3 — Patch .env Files
# ══════════════════════════════════════════════════════════════════════════════
if $RUN_STEP_3; then
  header "Step 3 — Patch .env Files"

  prompt ENV_BASE "Base directory containing service .env files" "$ENV_BASE_DEFAULT"
  if [[ ! -d "$ENV_BASE" ]]; then
    err "Directory not found: $ENV_BASE"
    exit 1
  fi

  echo ""
  info "Each replacement below will be applied to all *.env files under: $ENV_BASE"
  info "Press Enter to accept the default shown in [brackets]."
  divider

  patch_pair() {
    local label=$1 def_srch=$2 def_repl=$3
    local _srch _repl

    echo -e "
  ${BOLD}$label${RESET}"
    prompt _srch  "  Search " "$def_srch"
    prompt _repl  "  Replace" "$def_repl"

    # Use '|' delimiter to avoid escaping '/' in values; also escape '|' if present
    local _srch_escaped="${_srch//|/\|}"
    local _repl_escaped="${_repl//|/\|}"
    find "$ENV_BASE" -type f -name "*.env" -exec sed -i "s|${_srch_escaped}|${_repl_escaped}|g" {} +
    ok "Replaced  '${_srch}'  →  '${_repl}'"
  }

  # Defaults preserved from your uploaded script
  patch_pair "1) Domain Name"       "ssp-pp.concierto.cloud"              "ssp-test.cmigrate.com"
  patch_pair "2) Environment Tag"   "-ssp-pp-"                             "-ssp-test-"
  patch_pair "3) AWS Region"        "ap-south-1"                            "ap-south-1"
  patch_pair "4) Log Group Path"    "/concierto-ssp-pp"                    "/concierto-ssp-test"
  patch_pair "5) SSP Env Value"     "=SSP-PP"                              "=SSP-TEST"
  patch_pair "6) Secret Name Prefix" "concierto-ssp-pp-ap-south-1-cmdb2-secmgr-secmgr-2-" "secret-np-ap-south-1-wl-tg_ssp-test_cmdb2-secmgr-2-"
  patch_pair "7) Assessment Migration Logs Group" "concierto-ssp-pp-assessment-migration-logs" "concierto-ssp-test-assessment-migration-logs"
  patch_pair "8) DB Host" "db-concierto-ssp-pp.cxko60em8qrl.ap-south-1.rds.amazonaws.com" "db-concierto-ssp-test.cde3ii4sb1br.ap-south-1.rds.amazonaws.com"

  divider
  ok "All .env files patched."
fi

# ══════════════════════════════════════════════════════════════════════════════
# Step 4 — Docker Service Deployment
# ══════════════════════════════════════════════════════════════════════════════

# --- Helper used by many start_* functions ---
run_container() {
  local name=$1; shift
  echo ""
  info "Starting container: ${BOLD}$name${RESET}"
  if docker ps -a --format '{{.Names}}' | grep -q "^${name}$"; then
    warn "Container '$name' already exists — removing..."
    docker rm -f "$name"
  fi
  docker run "$@"
  ok "$name started."
}

# Core services use `docker run -d`, which returns as soon as the container exists — not when the
# app is listening. Wait until the published port accepts TCP so the next core service truly runs
# only after the previous one is up (strict sequential startup).
# Override: CORE_WAIT_MAX_ATTEMPTS (default 90), CORE_WAIT_DELAY_SEC (default 2).
wait_for_tcp_listen() {
  local label=$1 host=${2:-127.0.0.1} port=$3
  local max_attempts="${CORE_WAIT_MAX_ATTEMPTS:-90}" delay="${CORE_WAIT_DELAY_SEC:-2}" n=0
  echo ""
  info "Waiting until ${BOLD}$label${RESET} is ready (listening on ${host}:${port}) ..."
  while (( n++ < max_attempts )); do
    if { echo >/dev/tcp/"$host"/"$port"; } 2>/dev/null; then
      ok "$label is ready — proceeding to next core service."
      return 0
    fi
    sleep "$delay"
  done
  err "Timeout waiting for $label on $host:$port (${max_attempts} attempts × ${delay}s)."
  return 1
}

# Run multiple start_* functions concurrently; fail the script if any child fails.
run_start_functions_parallel() {
  local -a pids=()
  local fn pid fail=0
  for fn in "$@"; do
    info "Scheduling (parallel): ${BOLD}$fn${RESET}"
    (
      set -e
      "$fn"
    ) &
    pids+=($!)
  done
  for pid in "${pids[@]}"; do
    wait "$pid" || fail=1
  done
  return "$fail"
}

# --- Service Functions (definitions are safe even if Step 4 is skipped) ---
start_xmigrate_ui() {
  run_container xmigrate-ui     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/xmigrate-ui"     -d --restart=always     -p 3000:3000     --env-file "$ENV_BASE/xmigrate-ui/.env"     --name xmigrate-ui     --cpus="0.25" --memory="512m"     xmigrate-ui:60782
}
wait 20
start_cmigrate_auth() {
  run_container cmigrate-auth     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-auth"     -d --network "$NETWORK" --restart=always     --user 1600:1600     --env-file "$ENV_BASE/cmigrate-auth/.env"     --name cmigrate-auth     --cpus="1" --memory="2048m"     -p 8086:8086     cmigrate-auth:60688
}
wait 30
start_cmigrate_admin() {
  run_container cmigrate-admin     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-admin"     -d --network "$NETWORK" --restart=always     --user 1600:1600     --env-file "$ENV_BASE/cmigrate-admin/.env"     --name cmigrate-admin     --cpus="1" --memory="2048m"     -p 8083:8083     cmigrate-admin:60689
}
wait 30
start_cmigrate_cloudadmin() {
  run_container cmigrate-cloudadmin     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-cloudadmin"     -d --network "$NETWORK" --restart=always     --user 1600:1600     --env-file "$ENV_BASE/cmigrate-cloudadmin/.env"     --name cmigrate-cloudadmin     --cpus="1" --memory="2048m"     -p 8084:8084     cmigrate-cloudadmin:60500
}
wait 30
start_xmigrate_app() {
  run_container cmigrate-backend     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/xmigrate-app"     -d --network "$NETWORK" --restart=always     --user 1600:1600     --env-file "$ENV_BASE/xmigrate-app/.env"     --name cmigrate-backend     --cpus="6" --memory="12288m"     -p 8080:8080     xmigrate-app:60618
}
wait 30
start_cmdb_etl() {
  run_container cmdb-etl     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-etl"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-etl/.env"     --name cmdb-etl     --cpus="0.25" --memory="512m"     -p 3057:3057     cmdb-etl:60462
}
start_cmdb_ciclass_manager() {
  run_container cmdb-ciclass-manager     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-ciclass-manager"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-ciclass-manager/.env"     --name cmdb-ciclass-manager     --cpus="0.25" --memory="512m"     -p 4000:4000     cmdb-ciclass-manager:60379
}
wait 30
start_cmdb_integration() {
  run_container cmdb-integration     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-integration"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-integration/.env"     --name cmdb-integration     --cpus="0.25" --memory="512m"     -p 4003:4003     cmdb-integration:60603
}
start_cmdb_kafka() {
  run_container cmdb-kafka     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-kafka"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-kafka/.env"     --name cmdb-kafka     --cpus="0.25" --memory="512m"     -p 4002:4002     cmdb-kafka:60440
}
start_cmdb_plugins() {
  run_container cmdb-plugins     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-plugins"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-plugins/.env"     --name cmdb-plugins     --cpus="0.5" --memory="1024m"     -p 4001:4001     cmdb-plugins:60606
}
start_cmdb_reporting() {
  run_container cmdb-reporting     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmdb-reporting"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmdb-reporting/.env"     --name cmdb-reporting     --cpus="2" --memory="3072m"     -p 5006:5006     cmdb-reporting:60376
}
start_app2_container() {
  run_container cmigrate-app2-container     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-app2-container"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/cmigrate-app2-container/.env"     --name cmigrate-app2-container     --cpus="1" --memory="2048m"     -p 8092:8092     cmigrate-app2-container:60620
}
start_ipu_microservices() {
  run_container cmigrate-IPU-microservices     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/IPU-microservices"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/ipu-microservices/.env"     --name cmigrate-IPU-microservices     --cpus="2" --memory="4096m"     -p 8091:8091     ipu-microservices:60408
}
start_db_modernization() {
  run_container cmigrate-db-modernization     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-db-modernization"     -d --network "$NETWORK" --restart=always     --user 1600:1600     --env-file "$ENV_BASE/db-modernization/.env"     --name cmigrate-db-modernization     --cpus="1" --memory="2048m"     -p 8090:8090     db-modernization:60447
}
start_discovery_consumer() {
  run_container discovery-consumer     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/discovery-consumer"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/discovery-consumer/.env"     --name discovery-consumer     --cpus="1" --memory="2048m"     -p 5002:5002     discovery-consumer:60442
}
start_discovery_engine() {
  run_container discovery-engine     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/discovery-engine"     -d --network "$NETWORK" --restart=always     -v /var/run/docker.sock:/var/run/docker.sock     --user 1500:1500     --env-file "$ENV_BASE/discovery-engine/.env"     -v /discovery-engine-data/:/discovery-logs     --name discovery-engine     --cpus="1" --memory="2048m"     -p 5001:5001     discovery-engine:60458
}
start_discovery_producer() {
  run_container discovery-producer     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/discovery-producer"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/discovery-producer/.env"     --name discovery-producer     --cpus="0.25" --memory="512m"     -p 5004:5004     discovery-producer:60441
}
start_discovery_scheduler() {
  run_container discovery-scheduler     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/discovery-scheduler"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/discovery-scheduler/.env"     --name discovery-scheduler     --cpus="0.25" --memory="512m"     -p 5003:5003     discovery-scheduler:60368
}
start_hercules_engine() {
  run_container herculesengine     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/hercules-engine"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/herculesengine/.env"     -v /hercules-engine/:/ar_logs     --name herculesengine     --cpus="2" --memory="4096m"     -p 5007:5007     herculesengine:60446
}
start_masterservice() {
  run_container masterservice     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/masterservice"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/masterservice/.env"     --name masterservice     --cpus="2" --memory="4096m"     -p 3006:3006     masterservice:60406
}
start_cmigrate_prep() {
  run_container cmigrate-prep     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-prep"     -d --network "$NETWORK"     -v /prereq-logs:/prereq-engine-logs     --restart=always     --user 1700:1700     --env-file "$ENV_BASE/cmigrate-prep/.env"     --name cmigrate-prep     --cpus="0.25" --memory="512m"     -p 6100:6100     cmigrate-prep:60588
}
start_prereq_engine() {
  run_container prereq-engine     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/prereq-engine"     -d --network "$NETWORK"     -v /prereq-logs:/prereq-engine-logs     --restart=always     --env-file "$ENV_BASE/prereq-engine/.env"     --name prereq-engine     --cpus="0.25" --memory="512m"     -p 6101:6101     prereq-engine:60609
}
start_prereq_messaging() {
  run_container prereq-messaging     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/prereq-messaging"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/prereq-messaging/.env"     --name prereq-messaging     --cpus="2" --memory="4096m"     -p 6102:6102     prereq-messaging:60586
}
start_requestforms() {
  run_container requestforms     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/requestforms"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/requestforms/.env"     -v /hercules-engine/:/ansible_runner/logs     --name requestforms     --cpus="0.25" --memory="512m"     -p 3016:3016     requestforms:60405
}
start_secret_manager() {
  run_container cmigrate-secret-manager     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/cmigrate-secret-manager"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/secret-manager/.env"     --name cmigrate-secret-manager     --cpus="0.25" --memory="512m"     -p 5015:5015     secret-manager:60607
}
start_discovery_admin() {
  run_container discovery-admin     --log-driver=awslogs     --log-opt awslogs-region="$LOG_REGION"     --log-opt awslogs-group="$LOG_GROUP_PREFIX/discovery-admin"     -d --network "$NETWORK" --restart=always     --env-file "$ENV_BASE/discovery-admin/.env"     -v /discovery-engine-data/:/discovery-logs     --name discovery-admin     --cpus="0.25" --memory="512m"     -p 4004:4004     discovery-admin:60389
}

if $RUN_STEP_4; then
  header "Step 4 — Docker Service Deployment"

  # Ensure ENV_BASE has a value even if Step 3 wasn't run
  : "${ENV_BASE:=$ENV_BASE_DEFAULT}"

  echo ""
  prompt LOG_REGION       "AWS CloudWatch Log Region"      "us-east-1"
  prompt LOG_GROUP_PREFIX "CloudWatch Log Group Prefix"    "/concierto-ssp-demo"
  echo ""
  ok "LOG_REGION = $LOG_REGION"
  ok "LOG_GROUP_PREFIX = $LOG_GROUP_PREFIX"
  divider

  # Ensure Docker network exists
  if ! docker network inspect "$NETWORK" >/dev/null 2>&1; then
    info "Creating Docker network: $NETWORK"
    docker network create "$NETWORK"
    ok "Network '$NETWORK' created."
  else
    ok "Docker network '$NETWORK' already exists."
  fi

  # ── Phase 1: Core services — strictly one after another (wait for port before next) ─
  echo ""
  echo -e "${BOLD}${CYAN} Phase 1 — Core services (strictly sequential)${RESET}"
  divider
  info "Each service starts only after the previous one is listening: UI → auth → admin → cloudadmin → backend."
  start_xmigrate_ui
  wait_for_tcp_listen "xmigrate-ui" "127.0.0.1" 3000

  start_cmigrate_auth
  wait_for_tcp_listen "cmigrate-auth" "127.0.0.1" 8086

  start_cmigrate_admin
  wait_for_tcp_listen "cmigrate-admin" "127.0.0.1" 8083

  start_cmigrate_cloudadmin
  wait_for_tcp_listen "cmigrate-cloudadmin" "127.0.0.1" 8084

  start_xmigrate_app
  wait_for_tcp_listen "cmigrate-backend (xmigrate-app)" "127.0.0.1" 8080

  # ── Phase 2: Remaining services (parallel; all start after Phase 1 completes) ─
  echo ""
  echo -e "${BOLD}${CYAN} Phase 2 — Remaining services (parallel)${RESET}"
  divider
  info "Core containers are up; starting all other services concurrently."
  run_start_functions_parallel \
    start_cmdb_etl \
    start_cmdb_ciclass_manager \
    start_cmdb_integration \
    start_cmdb_kafka \
    start_cmdb_plugins \
    start_cmdb_reporting \
    start_app2_container \
    start_ipu_microservices \
    start_db_modernization \
    start_discovery_consumer \
    start_discovery_engine \
    start_discovery_producer \
    start_discovery_scheduler \
    start_hercules_engine \
    start_masterservice \
    start_cmigrate_prep \
    start_prereq_engine \
    start_prereq_messaging \
    start_requestforms \
    start_secret_manager \
    start_discovery_admin

  # ── Summary ─────────────────────────────────────────────────────────────────
  echo ""
  echo -e "${BOLD}${GREEN}══════════════════════════════════════════════════${RESET}"
  echo -e "${BOLD}${GREEN} All containers deployed successfully!${RESET}"
  echo -e "${BOLD}${GREEN}══════════════════════════════════════════════════${RESET}"
  echo ""
  docker ps --format "table {{.Names}}	{{.Status}}	{{.Ports}}"
fi
