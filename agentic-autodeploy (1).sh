#!/bin/sh
#-----------------------------------------------------------------------------
#  Agentic Auto-Deploy  (read build-id -> pull -> tag :latest -> run latest)
#
#  The ECR repo, local image name and BUILD_ID for every service are read from
#  a CSV file (default: build_ids.csv next to this script). Editing the CSV is
#  all that is needed to point a release at a new build - no code changes.
#
#  For each selected service it:
#    1. resolves ECR repo / image / build-id from the CSV (keyed by container)
#    2. pulls  $ECR_REGISTRY/$repo:$BUILD_ID   (retry + exponential backoff)
#    3. retags it locally as IMAGE:latest  (and IMAGE:$BUILD_ID for traceability)
#    4. stops & removes the currently running container (docker rm -f)
#    5. runs the latest image with the canonical flags for that service
#
#  USAGE
#    ./Agentic-AutoDeploy.sh [--service <name|all>] [--csv <file>] \
#                            [--log-region <region>] [--env <name>] \
#                            [--no-sudo] [--list]
#
#    --service <name|all> single container name (see --list) or 'all'.
#                         If omitted, an interactive numbered menu is shown.
#    --csv <file>         build-id CSV to read (default: build_ids.csv)
#    --log-region <r>     AWS region for CloudWatch logs (default: ap-south-1)
#    --env <name>         log-group prefix suffix -> /concierto-<name>
#                         (default prefix: /concierto-cacft)
#    --no-sudo            call 'docker' instead of 'sudo docker'
#    --list               print the known service names and exit
#    -h | --help          show this help
#
#  Interactive selection accepts:  a single number (6), a range (2-9),
#  a comma list (6,19,20), any mix (1,4-7,11), or the word 'all'.
#
#  Examples
#    # Redeploy one service at the build-id recorded in the CSV
#    ./Agentic-AutoDeploy.sh --service agentic-ai
#
#    # Redeploy everything
#    ./Agentic-AutoDeploy.sh --service all
#
#    # Pick services from the interactive menu
#    ./Agentic-AutoDeploy.sh
#-----------------------------------------------------------------------------

set -u

# -- Static config -----------------------------------------------------------
ECR_REGISTRY="405549770500.dkr.ecr.ap-south-1.amazonaws.com"
AWS_REGION="ap-south-1"
NETWORK="cmigrate"
MAX_RETRIES=3
RETRY_DELAY=5

# -- Runtime config (overridable via args) -----------------------------------
SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
DOCKER="sudo docker"
AWS_LOG_REGION="ap-south-1"
LOG_PREFIX="/concierto-cacft"
SERVICE=""
BUILD_CSV="$SCRIPT_DIR/build_ids.csv"   # source of ECR repo / image / build-id

log_info() { echo "[INFO]  $*"; }
log_ok()   { echo "[OK]    $*"; }
log_warn() { echo "[WARN]  $*"; }
log_err()  { echo "[ERROR] $*" >&2; }

# -- All known container names (order = deploy order for 'all') ---------------
ALL_SERVICES="federated-iam agentic-pp-ui cmigrate-auth cmigrate-admin \
cmigrate-cloudadmin cmigrate-backend tco tco-redis tco-celery-worker \
agentic-common-pricing agentic-ai cmdb-etl cmdb-ciclass-manager \
cmdb-integration cmdb-kafka cmdb-plugins cmdb-reporting cmigrate-app2-container \
cmigrate-IPU-microservices cmigrate-db-modernization discovery-consumer \
discovery-engine discovery-producer discovery-scheduler herculesengine \
masterservice cmigrate-prep prereq-engine prereq-messaging requestforms \
cmigrate-secret-manager discovery-admin c3ediscovery agentic-common-ppt \
atxmigration concierto_mgn_migration unified-assessment-agent unified-assessment block_sync_migration"

# -- CSV-backed lookups (keyed by container --name) ---------------------------
# build_ids.csv columns: SERIAL,CONTAINER_NAME,ECR_REPO,IMAGE_NAME,BUILD_ID
# Returns the requested column ($2, 1-based) for the row whose CONTAINER_NAME
# ($1) matches. Header row is skipped. Empty output -> no match / no value.
csv_lookup() {
  awk -F',' -v name="$1" -v col="$2" '
    NR > 1 && $2 == name { gsub(/[\r ]+$/, "", $col); print $col; exit }
  ' "$BUILD_CSV"
}

get_ecr_repo_name() { csv_lookup "$1" 3; }   # bare repo (no :tag); tag = build-id
get_image_name()    { csv_lookup "$1" 4; }   # local IMAGE the docker run uses
get_build_id()      { csv_lookup "$1" 5; }   # ECR tag to pull for this service

# -- Dependency checks --------------------------------------------------------
dependency_checks() {
  echo "========================================="
  echo "  Running dependency checks..."
  echo "========================================="

  command -v aws >/dev/null 2>&1 || { log_err "AWS CLI not installed/in PATH."; exit 1; }
  log_ok "AWS CLI: $(aws --version 2>&1)"

  $DOCKER info >/dev/null 2>&1 || { log_err "Docker daemon not reachable ('$DOCKER info' failed)."; exit 1; }
  log_ok "Docker daemon reachable."

  if ! aws sts get-caller-identity --region "$AWS_REGION" >/dev/null 2>&1; then
    log_err "AWS credentials not configured / IAM role not attached."; exit 1
  fi
  log_ok "AWS identity: $(aws sts get-caller-identity --region "$AWS_REGION" --query 'Arn' --output text)"

  if ! $DOCKER network inspect "$NETWORK" >/dev/null 2>&1; then
    log_warn "Docker network '$NETWORK' does not exist. Create it: $DOCKER network create $NETWORK"
  else
    log_ok "Docker network '$NETWORK' exists."
  fi
  echo ""
}

# -- ECR login ----------------------------------------------------------------
ecr_login() {
  log_info "Logging in to ECR ($ECR_REGISTRY)..."
  ECR_PASS=$(aws ecr get-login-password --region "$AWS_REGION" 2>&1)
  if [ $? -ne 0 ] || [ -z "$ECR_PASS" ]; then
    log_err "Failed to retrieve ECR password: $ECR_PASS"; exit 1
  fi
  echo "$ECR_PASS" | $DOCKER login --username AWS --password-stdin "$ECR_REGISTRY"
  if [ $? -ne 0 ]; then
    log_err "ECR docker login failed."; exit 1
  fi
  unset ECR_PASS
  log_ok "ECR login successful."
  echo ""
}

# -- Pull with retry + exponential backoff ------------------------------------
docker_pull_with_retry() {
  FULL_URI=$1
  ATTEMPT=1
  DELAY=$RETRY_DELAY
  while [ $ATTEMPT -le $MAX_RETRIES ]; do
    echo "  [Attempt $ATTEMPT/$MAX_RETRIES] Pulling: $FULL_URI"
    if $DOCKER pull "$FULL_URI"; then
      return 0
    fi
    if [ $ATTEMPT -lt $MAX_RETRIES ]; then
      echo "  [WARN] Pull failed. Retrying in ${DELAY}s..."
      sleep "$DELAY"
      DELAY=$((DELAY * 2))
    fi
    ATTEMPT=$((ATTEMPT + 1))
  done
  log_err "All $MAX_RETRIES attempts failed for: $FULL_URI"
  return 1
}

# -- Pull the mapped repo:tag, retag IMAGE:latest (+ IMAGE:tag), drop ECR ref --
pull_and_tag() {
  cname=$1
  image=$(get_image_name "$cname")
  repo=$(get_ecr_repo_name "$cname")
  tag=$(get_build_id "$cname")

  if [ -z "$image" ]; then
    log_err "No IMAGE_NAME in $BUILD_CSV for '$cname'."; return 1
  fi
  if [ -z "$repo" ]; then
    log_err "No ECR_REPO in $BUILD_CSV for '$cname'."; return 1
  fi
  # No build-id recorded -> fall back to ':latest' (docker default behaviour).
  [ -z "$tag" ] && tag="latest"

  uri="$ECR_REGISTRY/$repo:$tag"
  log_info "[$cname] pull $uri  ->  $image"
  docker_pull_with_retry "$uri" || return 1

  if ! $DOCKER tag "$uri" "$image"; then
    log_err "docker tag $uri -> $image failed."; return 1
  fi
  $DOCKER tag "$uri" "$image:$tag" >/dev/null 2>&1   # traceability tag
  $DOCKER rmi "$uri" >/dev/null 2>&1                 # drop the registry-qualified ref
  log_ok "[$cname] retagged $image (build $tag)"
  return 0
}

# -- Stop & remove a running/existing container -------------------------------
remove_container_if_exists() {
  cname=$1
  if ! $DOCKER inspect "$cname" >/dev/null 2>&1; then
    log_info "[$cname] no existing container - nothing to remove."
    return 0
  fi
  log_info "[$cname] stopping & removing existing container (docker rm -f)..."
  out=$($DOCKER rm -f "$cname" 2>&1)
  ec=$?
  if [ "$ec" -ne 0 ]; then
    log_err "docker rm -f '$cname' failed (exit $ec): $out"
    return "$ec"
  fi
  log_ok "[$cname] removed."
  return 0
}

# -- Pull+tag, remove old, then run the canonical docker run for this service --
# Args: <container-name> <full docker run command...>
deploy_run() {
  cname=$1
  shift
  pull_and_tag "$cname" || return 1
  remove_container_if_exists "$cname" || return 1
  log_info "[$cname] starting latest container..."
  "$@"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    log_err "[$cname] docker run failed (exit $rc)."
    return "$rc"
  fi
  log_ok "[$cname] running."
  return 0
}

# -- Canonical per-service run definitions
# All images are referenced as IMAGE:latest (pull_and_tag has set that tag).
run_service() {
  cname=$1
  case "$cname" in
    federated-iam)
      deploy_run federated-iam $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-federation-iam -d -p 9000:8080 --restart=always --env-file /home/alpine/deploy/agentic-federated-iam/.env --name federated-iam --cpus="2" --memory="4096m" agentic-pp-federated-iam
      ;;
    agentic-pp-ui)
      deploy_run agentic-pp-ui $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/xmigrate-ui -d --restart=always -p 3000:3000 --name agentic-pp-ui --env-file /home/alpine/deploy/agentic-ui/.env agentic-pp-ui
      ;;
    cmigrate-auth)
      deploy_run cmigrate-auth $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-auth -d -p 8086:8086 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-auth/.env --name cmigrate-auth --cpus="1" --memory="2048m" agentic-pp-auth
      ;;
    cmigrate-admin)
      deploy_run cmigrate-admin $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-admin -d -p 8083:8083 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-admin/.env --name cmigrate-admin --cpus="1" --memory="3072m" agentic-pp-admin
      ;;
    cmigrate-cloudadmin)
      deploy_run cmigrate-cloudadmin $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-cloudadmin -d -p 8084:8084 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-cloudadmin/.env --name cmigrate-cloudadmin --cpus="1" --memory="3072m" agentic-pp-cloudadmin
      ;;
    cmigrate-backend)
      deploy_run cmigrate-backend $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/xmigrate-app -d -p 8080:8080 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-mcs/.env --name cmigrate-backend --cpus="6" --memory="16384m" agentic-pp-mcs
      ;;
    tco)
      deploy_run tco $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-tco -d -p 9001:9001 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-tco/.env --name tco agentic-pp-tco
      ;;
    tco-redis)
      deploy_run tco-redis $DOCKER run -d --name tco-redis --network cmigrate --restart=always --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-tco-redis -p 6379:6379 --env-file /home/alpine/deploy/agentic-tco/.env agentic-pp-redis
      ;;
    tco-celery-worker)
      deploy_run tco-celery-worker $DOCKER run -d --name tco-celery-worker --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-tco/.env --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-tco-celery-worker agentic-pp-worker celery -A app.celery_app worker --loglevel=info
      ;;
    agentic-common-pricing)
      deploy_run agentic-common-pricing $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-common-pricing -d -p 8001:8001 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-common-pricing/.env --name agentic-common-pricing agentic-pp-agentic-common-pricing
      ;;
    agentic-ai)
      deploy_run agentic-ai $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/agentic-ai -d -p 8003:8001 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-agentic-ai/.env --name agentic-ai agentic-pp-agentic-ai
      ;;
    cmdb-etl)
      deploy_run cmdb-etl $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-etl -d -p 3057:3057 --network cmigrate --restart=always --user 1500:1500 --env-file /home/alpine/deploy/agentic-cmdb-etl/.env --name cmdb-etl --cpus="1" --memory="3072m" agentic-pp-cmdb-etl
      ;;
    cmdb-ciclass-manager)
      deploy_run cmdb-ciclass-manager $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-ciclass-manager -d -p 4000:4000 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmdb-ciclass-manager/.env --name cmdb-ciclass-manager --cpus="1" --memory="3072m" agentic-pp-cmdb-ciclass-manager
      ;;
    cmdb-integration)
      deploy_run cmdb-integration $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-integration -d -p 4003:4003 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmdb-integration/.env --name cmdb-integration --cpus="1" --memory="3072m" agentic-pp-cmdb-integration
      ;;
    cmdb-kafka)
      deploy_run cmdb-kafka $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-kafka -d -p 4002:4002 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmdb-kafka/.env --name cmdb-kafka --cpus="1" --memory="3072m" agentic-pp-cmdb-kafka
      ;;
    cmdb-plugins)
      deploy_run cmdb-plugins $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-plugins -d -p 4001:4001 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmdb-plugins/.env --name cmdb-plugins --cpus="1" --memory="3072m" agentic-pp-cmdb-plugins
      ;;
    cmdb-reporting)
      deploy_run cmdb-reporting $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmdb-reporting -d -p 5006:5006 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmdb-reporting/.env --name cmdb-reporting --cpus="2" --memory="4096m" agentic-pp-cmdb-reporting
      ;;
    cmigrate-app2-container)
      deploy_run cmigrate-app2-container $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-app2-container -d -p 8092:8092 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-cmigrate-app2-container/.env --name cmigrate-app2-container --cpus="1" --memory="3072m" agentic-pp-cmigrate-app2-container
      ;;
    cmigrate-IPU-microservices)
      deploy_run cmigrate-IPU-microservices $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/IPU-microservices -d -p 8091:8091 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-cmigrate-IPU-microservices/.env --name cmigrate-IPU-microservices --cpus="2" --memory="4096m" agentic-pp-cmigrate-ipu-microservices
      ;;
    cmigrate-db-modernization)
      deploy_run cmigrate-db-modernization $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-db-modernization -d -p 8090:8090 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-cmigrate-db-modernization/.env --name cmigrate-db-modernization --cpus="1" --memory="2048m" agentic-pp-cmigrate-db-modernization
      ;;
    discovery-consumer)
      deploy_run discovery-consumer $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/discovery-consumer -d -p 5002:5002 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-discovery-consumer/.env --name discovery-consumer --cpus="1" --memory="3072m" agentic-pp-discovery-consumer
      ;;
    discovery-engine)
      deploy_run discovery-engine $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/discovery-engine -d -p 5001:5001 --network cmigrate --restart=always -v /var/run/docker.sock:/var/run/docker.sock --user 1500:1500 --env-file /home/alpine/deploy/agentic-discovery-engine/.env -v /discovery-engine-data/:/discovery-logs --name discovery-engine --cpus="2" --memory="4096m" agentic-pp-discovery-engine
      ;;
    discovery-producer)
      deploy_run discovery-producer $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/discovery-producer -d -p 5004:5004 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-discovery-producer/.env --name discovery-producer --cpus="1" --memory="3072m" agentic-pp-discovery-producer
      ;;
    discovery-scheduler)
      deploy_run discovery-scheduler $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/discovery-scheduler -d -p 5003:5003 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-discovery-scheduler/.env --name discovery-scheduler --cpus="1" --memory="3072m" agentic-pp-discovery-scheduler
      ;;
    herculesengine)
      deploy_run herculesengine $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/hercules-engine -d -p 5007:5007 --network cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-herculesengine/.env -v /hercules-engine/:/ar_logs --name herculesengine --cpus="2" --memory="4096m" agentic-pp-herculesengine
      ;;
    masterservice)
      deploy_run masterservice $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/masterservice -d -p 3006:3006 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-masterservice/.env --name masterservice --cpus="2" --memory="4096m" agentic-pp-masterservice
      ;;
    cmigrate-prep)
      deploy_run cmigrate-prep $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-prep -d -p 6100:6100 --network cmigrate -v /prereq-logs:/prereq-engine-logs --restart=always --user 1700:1700 --env-file /home/alpine/deploy/agentic-prep/.env --name cmigrate-prep --cpus="2" --memory="4096m" agentic-pp-prep
      ;;
    prereq-engine)
      deploy_run prereq-engine $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/prereq-engine -d -p 6101:6101 --network cmigrate -v /prereq-logs:/prereq-engine-logs --restart=always --user 1700:1700 --env-file /home/alpine/deploy/agentic-prerq-eng/.env --name prereq-engine --cpus="2" --memory="4096m" agentic-pp-prerq-eng
      ;;
    prereq-messaging)
      deploy_run prereq-messaging $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/prereq-messaging -d -p 6102:6102 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-prerq-msg/.env --name prereq-messaging --cpus="2" --memory="4096m" agentic-pp-prerq-msg
      ;;
    requestforms)
      deploy_run requestforms $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/requestforms -d -p 3016:3016 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-requestforms/.env -v /hercules-engine/:/ansible_runner/logs --name requestforms --cpus="2" --memory="4096m" agentic-pp-requestforms
      ;;
    cmigrate-secret-manager)
      deploy_run cmigrate-secret-manager $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-secret-manager -d -p 5015:5015 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-secret-manager/.env --name cmigrate-secret-manager --cpus="1" --memory="3072m" agentic-pp-secret-manager
      ;;
    discovery-admin)
      deploy_run discovery-admin $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/discovery-admin -d -p 4004:4004 --network cmigrate --restart=always --user 1500:1500 --env-file /home/alpine/deploy/agentic-discovery-admin/.env -v /discovery-engine-data/:/discovery-logs --name discovery-admin --cpus="2" --memory="4096m" agentic-pp-discovery-admin
      ;;
    c3ediscovery)
      deploy_run c3ediscovery $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cediscovery -d -p 5005:5005 --network cmigrate --restart=always --env-file /home/alpine/deploy/agentic-c3ediscovery/.env --name c3ediscovery --cpus="0.25" --memory="512m" agentic-pp-c3ediscovery
      ;;
    agentic-common-ppt)
      deploy_run agentic-common-ppt $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-common-ppt -d -p 3001:3001 --network=cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-common-ppt/.env --name agentic-common-ppt agentic-pp-agentic-common-ppt
      ;;
    atxmigration)
      deploy_run atxmigration $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-atx -d -p 8087:8087 --network=cmigrate --restart=always --user 1600:1600 --env-file /home/alpine/deploy/agentic-atxmigration/.env --name atxmigration agentic-pp-atxmigration
      ;;
    agentic-pp-mgn-migration)
      deploy_run agentic-pp-mgn-migration $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-atx -d -p 8008:8008 --network=cmigrate --restart=always --env-file /home/alpine/deploy/agentic-atxmigration/.env --name concierto_mgn_migration agentic-pp-mgn-migration
      ;;
    agentic-pp-unified-assessment-agent)
      deploy_run agentic-pp-unified-assessment-agent $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-atx -d -p 8096:8096 --network=cmigrate --restart=always --env-file /home/alpine/deploy/agentic-atxmigration/.env --name unified-assessment-agent agentic-pp-unified-assessment-agent
      ;;
    agentic-pp-unified-assessment)
      deploy_run agentic-pp-unified-assessment $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-atx -d -p 8095:8095 --network=cmigrate --restart=always --env-file /home/alpine/deploy/agentic-atxmigration/.env --name unified-assessment agentic-pp-unified-assessment
      ;;
    agentic-pp-cmigrate-bb-migration)
      deploy_run agentic-pp-cmigrate-bb-migration $DOCKER run --log-driver=awslogs --log-opt awslogs-region=${AWS_LOG_REGION} --log-opt awslogs-group=${LOG_PREFIX}/cmigrate-agentic-atx -d -p 9006:9006 --network=cmigrate --restart=always --env-file /home/alpine/deploy/agentic-atxmigration/.env --name block_sync_migration agentic-pp-cmigrate-bb-migration
      ;;
    *)
      log_err "Unknown service '$cname'. Run with --list to see valid names."
      return 2
      ;;
  esac
}

# -- Deploy one or all --------------------------------------------------------
deploy_all() {
  FAILED=""
  for s in $ALL_SERVICES; do
    echo ""
    echo "----------------------------------------------------------------"
    echo "  Service: $s"
    echo "----------------------------------------------------------------"
    run_service "$s" || FAILED="$FAILED $s"
  done
  echo ""
  echo "================================================================"
  if [ -n "$FAILED" ]; then
    echo "  COMPLETED WITH ERRORS - failed:$FAILED"
  else
    echo "  All services deployed successfully."
  fi
  echo "================================================================"
  $DOCKER ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
  [ -n "$FAILED" ] && return 1
  return 0
}

# -- Usage --------------------------------------------------------------------
usage() {
  cat <<'EOF'
Usage: Agentic-AutoDeploy.sh [--service <name|all>] [options]

  --service <name|all>  single container name (see --list) or 'all'.
                        Omit to choose from the interactive numbered menu.
  --csv <file>          build-id CSV to read (default: build_ids.csv)
  --log-region <r>      pre-fill the AWS log-region prompt (default: ap-south-1)
  --env <name>          pre-fill the log-prefix prompt -> /concierto-<name>
  --no-sudo             call 'docker' instead of 'sudo docker'

The AWS log region and log-group prefix are confirmed interactively at start;
press Enter at each prompt to keep the shown default.
  --list                print the known service names and exit
  -h, --help            show this help

Interactive selection accepts:  6  |  2-9  |  6,19,20  |  1,4-7,11  |  all

Examples:
  ./Agentic-AutoDeploy.sh --service agentic-ai
  ./Agentic-AutoDeploy.sh --service all
  ./Agentic-AutoDeploy.sh                       # interactive menu
EOF
}

list_services() {
  echo "Known services:"
  for s in $ALL_SERVICES; do
    printf "  %-30s ecr=%s:%s\n" "$s" "$(get_ecr_repo_name "$s")" "$(get_build_id "$s")"
  done
}

# -- Numbered service menu ( driven by build_ids.csv) --
# Stays in sync with the CSV automatically: serial / container --name / image /
# build-id are printed straight from the file.
print_menu() {
  echo ""
  echo "Available services (serial -> container name / image / build-id):"
  echo "──────────────────────────────────────────────────────────────────────────────"
  printf " %2s  %-30s  %-34s  %s\n" "#" "Service (container --name)" "Image" "Build"
  echo "──────────────────────────────────────────────────────────────────────────────"
  awk -F',' 'NR>1 {
    gsub(/[\r ]+$/, "", $5)
    printf "  %2s  %-30s  %-34s  %s\n", $1, $2, $4, $5
  }' "$BUILD_CSV"
  echo "──────────────────────────────────────────────────────────────────────────────"
  echo ""
}

# -- CSV serial helpers -------------------------------------------------------
service_count()      { awk -F',' 'END { print NR - 1 }' "$BUILD_CSV"; }
get_service_by_serial() {
  awk -F',' -v s="$1" 'NR>1 && $1==s { print $2; exit }' "$BUILD_CSV"
}

# Map one serial -> container name, validating against the CSV range.
# Echoes the name on success; logs and returns 1 on any problem.
serial_to_name() {
  s=$1; mx=$2
  if [ "$s" -lt 1 ] || [ "$s" -gt "$mx" ]; then
    log_err "Selection '$s' out of range (1-$mx)."; return 1
  fi
  name=$(get_service_by_serial "$s")
  if [ -z "$name" ]; then
    log_err "No service mapped to serial '$s' in $BUILD_CSV."; return 1
  fi
  printf '%s' "$name"
}

# -- Expand a selection string into SERVICE -----------------------------------
# Accepts:  a single number (6), a range (2-9), a comma list (6,19,20),
# any mix (1,4-7,11), or the word 'all'. On success SERVICE holds either
# "all" or a space-separated list of container names.
expand_selection() {
  sel=$(printf '%s' "$1" | tr -d '[:space:]')
  if [ -z "$sel" ]; then
    log_err "Empty selection."; return 1
  fi
  if [ "$sel" = "all" ]; then
    SERVICE="all"; return 0
  fi

  mx=$(service_count)
  names=""
  oIFS=$IFS
  IFS=','
  for part in $sel; do
    IFS=$oIFS
    case "$part" in
      *-*)
        start=${part%%-*}; end=${part##*-}
        case "$start" in *[!0-9]*|"") log_err "Invalid range '$part'."; return 1 ;; esac
        case "$end"   in *[!0-9]*|"") log_err "Invalid range '$part'."; return 1 ;; esac
        if [ "$start" -gt "$end" ]; then
          log_err "Range start > end in '$part'."; return 1
        fi
        i=$start
        while [ "$i" -le "$end" ]; do
          n=$(serial_to_name "$i" "$mx") || return 1
          names="$names $n"
          i=$((i + 1))
        done
        ;;
      *[!0-9]*|"")
        log_err "Invalid selection token '$part'."; return 1 ;;
      *)
        n=$(serial_to_name "$part" "$mx") || return 1
        names="$names $n"
        ;;
    esac
    IFS=','
  done
  IFS=$oIFS

  # Trim the leading space.
  SERVICE=${names# }
}

# -- Prompt for CloudWatch logging config (Enter keeps the shown default) -----
# AWS_LOG_REGION and LOG_PREFIX are entered interactively here. Any value
# supplied via --log-region / --env pre-fills the default shown at the prompt.
prompt_logging_config() {
  input=""
  echo ""
  echo "CloudWatch logging configuration (press Enter to keep the default):"

  printf "  AWS log region [%s]: " "$AWS_LOG_REGION"
  read -r input
  [ -n "$input" ] && AWS_LOG_REGION="$input"

  printf "  Log group prefix [%s]: " "$LOG_PREFIX"
  read -r input
  [ -n "$input" ] && LOG_PREFIX="$input"

  log_info "Using AWS log region '$AWS_LOG_REGION' and log prefix '$LOG_PREFIX'."
}

# -- Interactive selection (used when --service is not passed) ----------------
interactive_select() {
  print_menu
  mx=$(service_count)
  printf "Enter selection (e.g. 6  |  2-9  |  6,19,20  |  1,4-7,11  |  all)  [1-%d]: " "$mx"
  read -r CHOICE
  expand_selection "$CHOICE" || exit 1
  log_info "Selected: $SERVICE"
}

# -- Argument parsing ---------------------------------------------------------
parse_args() {
  while [ $# -gt 0 ]; do
    case "$1" in
      --service)    SERVICE="$2";        shift 2 ;;
      --csv)        BUILD_CSV="$2";      shift 2 ;;
      --log-region) AWS_LOG_REGION="$2"; shift 2 ;;
      --env)        LOG_PREFIX="/concierto-$2"; shift 2 ;;
      --no-sudo)    DOCKER="docker";     shift ;;
      --list)       list_services; exit 0 ;;
      -h|--help)    usage; exit 0 ;;
      *)            log_err "Unknown argument: $1"; usage; exit 1 ;;
    esac
  done

  if [ ! -f "$BUILD_CSV" ]; then
    log_err "Build-id CSV not found: $BUILD_CSV"; exit 1
  fi

  # If --service was not supplied, fall back to the interactive menu.
  [ -z "$SERVICE" ] && interactive_select
}

# -- Main ---------------------------------------------------------------------
main() {
  prompt_logging_config
  echo "[CONFIG] service='$SERVICE'  csv=$BUILD_CSV  log-region=$AWS_LOG_REGION  log-prefix=$LOG_PREFIX  docker='$DOCKER'"
  dependency_checks
  ecr_login

  if [ "$SERVICE" = "all" ]; then
    deploy_all
    exit $?
  fi

  # One or more explicit services (space-separated names).
  FAILED=""
  for s in $SERVICE; do
    echo ""
    echo "----------------------------------------------------------------"
    echo "  Service: $s"
    echo "----------------------------------------------------------------"
    run_service "$s" || FAILED="$FAILED $s"
  done

  echo ""
  echo "================================================================"
  if [ -n "$FAILED" ]; then
    echo "  COMPLETED WITH ERRORS - failed:$FAILED"
  else
    echo "  All selected services deployed successfully."
  fi
  echo "================================================================"
  $DOCKER ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
  [ -n "$FAILED" ] && exit 1
  exit 0
}

parse_args "$@"
main
