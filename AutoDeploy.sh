#!/bin/sh
 
ENV_BASE="/home/alpine/deploy"
NETWORK="cmigrate"

# ── Get Configuration from User ───────────────────────────────────────────────
get_configuration() {
  echo ""
  echo "========================================="
  echo "  Configuration Setup"
  echo "========================================="
  
  # CSV File
  DEFAULT_CSV="container_information.csv"
  printf "Enter CSV filename [default: %s]: " "$DEFAULT_CSV"
  read -r USER_INPUT
  CONTAINER_FILE="${USER_INPUT:-$DEFAULT_CSV}"
  echo "[INFO] Using CSV file: $CONTAINER_FILE"
  
  # AWS Region
  DEFAULT_REGION="us-east-1"
  printf "Enter AWS Log Region [default: %s]: " "$DEFAULT_REGION"
  read -r USER_INPUT
  LOG_REGION="${USER_INPUT:-$DEFAULT_REGION}"
  echo "[INFO] Using AWS Region: $LOG_REGION"
  
  # Log Group Prefix
  DEFAULT_PREFIX="/concierto-ssp-demo"
  printf "Enter Log Group Prefix [default: %s]: " "$DEFAULT_PREFIX"
  read -r USER_INPUT
  LOG_GROUP_PREFIX="${USER_INPUT:-$DEFAULT_PREFIX}"
  echo "[INFO] Using Log Group Prefix: $LOG_GROUP_PREFIX"
  
  echo ""
}

# ── Load Build IDs from CSV ───────────────────────────────────────────────────
load_build_ids() {
  if [ ! -f "$CONTAINER_FILE" ]; then
    echo "[ERROR] Container file '$CONTAINER_FILE' not found!"
    echo "        Please ensure the file exists in: $(pwd)"
    exit 1
  fi

  echo "[INFO] Loading build IDs from $CONTAINER_FILE..."
  
  BUILD_ID_FILE="/tmp/build_ids_$$.tmp"
  > "$BUILD_ID_FILE"
  
  LINE_NUM=0
  while IFS=',' read -r CONTAINER_NAME IMAGE_NAME BUILD_ID; do
    LINE_NUM=$((LINE_NUM + 1))
    
    if [ $LINE_NUM -eq 1 ]; then
      continue
    fi
    
    IMAGE_NAME=$(echo "$IMAGE_NAME" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    BUILD_ID=$(echo "$BUILD_ID" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
    
    if [ -z "$IMAGE_NAME" ] || [ -z "$BUILD_ID" ]; then
      continue
    fi
    
    echo "${IMAGE_NAME}=${BUILD_ID}" >> "$BUILD_ID_FILE"
    echo "  [OK] Loaded: $IMAGE_NAME -> $BUILD_ID"
  done < "$CONTAINER_FILE"
  
  echo "[OK] Build IDs loaded from CSV"
  echo ""
}

# ── Get Build ID for Image ────────────────────────────────────────────────────
get_build_id() {
  IMAGE_NAME=$1
  BUILD_ID=$(grep "^${IMAGE_NAME}=" "$BUILD_ID_FILE" 2>/dev/null | cut -d'=' -f2)
  
  if [ -z "$BUILD_ID" ]; then
    echo "[ERROR] No build ID found for image: $IMAGE_NAME"
    echo "        Please check your $CONTAINER_FILE file"
    exit 1
  fi
  
  echo "$BUILD_ID"
}

# ── Check if Container is Running with Correct Image ──────────────────────────
check_container_status() {
  CONTAINER_NAME=$1
  EXPECTED_IMAGE=$2
  
  if ! docker ps --format '{{.Names}}' | grep -q "^${CONTAINER_NAME}$"; then
    return 1
  fi
  
  CURRENT_IMAGE=$(docker inspect --format='{{.Config.Image}}' "$CONTAINER_NAME" 2>/dev/null)
  
  if [ "$CURRENT_IMAGE" = "$EXPECTED_IMAGE" ]; then
    return 0
  else
    return 1
  fi
}

# ── Helper ────────────────────────────────────────────────────────────────────
run_container() {
  name=$1
  expected_image=$2
  shift 2
  
  echo ""
  echo "[INFO] Checking container: $name"
  
  if check_container_status "$name" "$expected_image"; then
    CURRENT_IMAGE=$(docker inspect --format='{{.Config.Image}}' "$name" 2>/dev/null)
    echo "[SKIP] Container '$name' already running with correct image: $CURRENT_IMAGE"
    return 0
  fi
  
  echo "[INFO] Deploying container: $name"
  
  if docker ps -a --format '{{.Names}}' | grep -q "^${name}$"; then
    echo "[WARN] Removing existing container '$name'..."
    docker rm -f "$name" >/dev/null 2>&1
  fi
  
  if docker run "$@"; then
    echo "[OK] $name started successfully with image: $expected_image"
    return 0
  else
    echo "[ERROR] Failed to start $name"
    return 1
  fi
}

# ── Service Functions ─────────────────────────────────────────────────────────

start_xmigrate_app() {
  BUILD_ID=$(get_build_id "xmigrate-app")
  IMAGE_TAG="xmigrate-app:$BUILD_ID"
  run_container cmigrate-backend "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/xmigrate-app \
    -d --network $NETWORK --restart=always \
    --user 1600:1600 \
    --env-file $ENV_BASE/xmigrate-app/.env \
    --name cmigrate-backend \
    --cpus="6" --memory="24576m" \
    -p 8080:8080 \
    $IMAGE_TAG
}

start_cmigrate_auth() {
  BUILD_ID=$(get_build_id "cmigrate-auth")
  IMAGE_TAG="cmigrate-auth:$BUILD_ID"
  run_container cmigrate-auth "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-auth \
    -d --network $NETWORK --restart=always \
    --user 1600:1600 \
    --env-file $ENV_BASE/cmigrate-auth/.env \
    --name cmigrate-auth \
    --cpus="1" --memory="2048m" \
    -p 8086:8086 \
    $IMAGE_TAG
}

start_cmigrate_admin() {
  BUILD_ID=$(get_build_id "cmigrate-admin")
  IMAGE_TAG="cmigrate-admin:$BUILD_ID"
  run_container cmigrate-admin "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-admin \
    -d --network $NETWORK --restart=always \
    --user 1600:1600 \
    --env-file $ENV_BASE/cmigrate-admin/.env \
    --name cmigrate-admin \
    --cpus="3" --memory="4096m" \
    -p 8083:8083 \
    $IMAGE_TAG
}

start_cmigrate_cloudadmin() {
  BUILD_ID=$(get_build_id "cmigrate-cloudadmin")
  IMAGE_TAG="cmigrate-cloudadmin:$BUILD_ID"
  run_container cmigrate-cloudadmin "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-cloudadmin \
    -d --network $NETWORK --restart=always \
    --user 1600:1600 \
    --env-file $ENV_BASE/cmigrate-cloudadmin/.env \
    --name cmigrate-cloudadmin \
    --cpus="1" --memory="4096m" \
    -p 8084:8084 \
    $IMAGE_TAG
}

start_cmdb_etl() {
  BUILD_ID=$(get_build_id "cmdb-etl")
  IMAGE_TAG="cmdb-etl:$BUILD_ID"
  run_container cmdb-etl "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-etl \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-etl/.env \
    --name cmdb-etl \
    --cpus="1" --memory="2048m" \
    -p 3057:3057 \
    $IMAGE_TAG
}

start_cmdb_ciclass_manager() {
  BUILD_ID=$(get_build_id "cmdb-ciclass-manager")
  IMAGE_TAG="cmdb-ciclass-manager:$BUILD_ID"
  run_container cmdb-ciclass-manager "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-ciclass-manager \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-ciclass-manager/.env \
    --name cmdb-ciclass-manager \
    --cpus="1" --memory="2048m" \
    -p 4000:4000 \
    $IMAGE_TAG
}

start_cmdb_integration() {
  BUILD_ID=$(get_build_id "cmdb-integration")
  IMAGE_TAG="cmdb-integration:$BUILD_ID"
  run_container cmdb-integration "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-integration \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-integration/.env \
    --name cmdb-integration \
    --cpus="1" --memory="2048m" \
    -p 4003:4003 \
    $IMAGE_TAG
}

start_cmdb_kafka() {
  BUILD_ID=$(get_build_id "cmdb-kafka")
  IMAGE_TAG="cmdb-kafka:$BUILD_ID"
  run_container cmdb-kafka "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-kafka \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-kafka/.env \
    --name cmdb-kafka \
    --cpus="1" --memory="2048m" \
    -p 4002:4002 \
    $IMAGE_TAG
}

start_cmdb_plugins() {
  BUILD_ID=$(get_build_id "cmdb-plugins")
  IMAGE_TAG="cmdb-plugins:$BUILD_ID"
  run_container cmdb-plugins "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-plugins \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-plugins/.env \
    --name cmdb-plugins \
    --cpus="2" --memory="4096m" \
    -p 4001:4001 \
    $IMAGE_TAG
}

start_cmdb_reporting() {
  BUILD_ID=$(get_build_id "cmdb-reporting")
  IMAGE_TAG="cmdb-reporting:$BUILD_ID"
  run_container cmdb-reporting "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmdb-reporting \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmdb-reporting/.env \
    --name cmdb-reporting \
    --cpus="1" --memory="2048m" \
    -p 5006:5006 \
    $IMAGE_TAG
}

start_app2_container() {
  BUILD_ID=$(get_build_id "cmigrate-app2-container")
  IMAGE_TAG="cmigrate-app2-container:$BUILD_ID"
  run_container cmigrate-app2-container "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-app2-container \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/cmigrate-app2-container/.env \
    --name cmigrate-app2-container \
    --cpus="1" --memory="2048m" \
    -p 8092:8092 \
    $IMAGE_TAG
}

start_ipu_microservices() {
  BUILD_ID=$(get_build_id "ipu-microservices")
  IMAGE_TAG="ipu-microservices:$BUILD_ID"
  run_container cmigrate-IPU-microservices "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/IPUmicroService \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/ipu-microservices/.env \
    --name cmigrate-IPU-microservices \
    --cpus="2" --memory="4096m" \
    -p 8091:8091 \
    $IMAGE_TAG
}

start_db_modernization() {
  BUILD_ID=$(get_build_id "db-modernization")
  IMAGE_TAG="db-modernization:$BUILD_ID"
  run_container cmigrate-db-modernization "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-db-modernization \
    -d --network $NETWORK --restart=always \
    --user 1600:1600 \
    --env-file $ENV_BASE/db-modernization/.env \
    --name cmigrate-db-modernization \
    --cpus="1" --memory="2048m" \
    -p 8090:8090 \
    $IMAGE_TAG
}

start_discovery_consumer() {
  BUILD_ID=$(get_build_id "discovery-consumer")
  IMAGE_TAG="discovery-consumer:$BUILD_ID"
  run_container discovery-consumer "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/discovery-consumer \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/discovery-consumer/.env \
    --name discovery-consumer \
    --cpus="1" --memory="2048m" \
    -p 5002:5002 \
    $IMAGE_TAG
}

start_discovery_engine() {
  BUILD_ID=$(get_build_id "discovery-engine")
  IMAGE_TAG="discovery-engine:$BUILD_ID"
  run_container discovery-engine "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/discovery-engine \
    -d --network $NETWORK --restart=always \
    -v /var/run/docker.sock:/var/run/docker.sock \
    --user 1500:1500 \
    --env-file $ENV_BASE/discovery-engine/.env \
    -v /discovery-engine-data/:/discovery-logs \
    --name discovery-engine \
    --cpus="2" --memory="4096m" \
    -p 5001:5001 \
    $IMAGE_TAG
}

start_discovery_producer() {
  BUILD_ID=$(get_build_id "discovery-producer")
  IMAGE_TAG="discovery-producer:$BUILD_ID"
  run_container discovery-producer "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/discovery-producer \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/discovery-producer/.env \
    --name discovery-producer \
    --cpus="1" --memory="2048m" \
    -p 5004:5004 \
    $IMAGE_TAG
}

start_discovery_scheduler() {
  BUILD_ID=$(get_build_id "discovery-scheduler")
  IMAGE_TAG="discovery-scheduler:$BUILD_ID"
  run_container discovery-scheduler "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/discovery-scheduler \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/discovery-scheduler/.env \
    --name discovery-scheduler \
    --cpus="1" --memory="2048m" \
    -p 5003:5003 \
    $IMAGE_TAG
}

start_hercules_engine() {
  BUILD_ID=$(get_build_id "herculesengine")
  IMAGE_TAG="herculesengine:$BUILD_ID"
  run_container herculesengine "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/hercules-engine \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/herculesengine/.env \
    -v /hercules-engine/:/ar_logs \
    --name herculesengine \
    --cpus="2" --memory="4096m" \
    -p 5007:5007 \
    $IMAGE_TAG
}

start_masterservice() {
  BUILD_ID=$(get_build_id "masterservice")
  IMAGE_TAG="masterservice:$BUILD_ID"
  run_container masterservice "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/masterservice \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/masterservice/.env \
    --name masterservice \
    --cpus="2" --memory="4096m" \
    -p 3006:3006 \
    $IMAGE_TAG
}

start_cmigrate_prep() {
  BUILD_ID=$(get_build_id "cmigrate-prep")
  IMAGE_TAG="cmigrate-prep:$BUILD_ID"
  run_container cmigrate-prep "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-prep \
    -d --network $NETWORK \
    -v /prereq-logs:/prereq-engine-logs \
    --restart=always \
    --user 1700:1700 \
    --env-file $ENV_BASE/cmigrate-prep/.env \
    --name cmigrate-prep \
    --cpus="1" --memory="2048m" \
    -p 6100:6100 \
    $IMAGE_TAG
}

start_prereq_engine() {
  BUILD_ID=$(get_build_id "prereq-engine")
  IMAGE_TAG="prereq-engine:$BUILD_ID"
  run_container prereq-engine "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/prereq-engine \
    -d --network $NETWORK \
    -v /prereq-logs:/prereq-engine-logs \
    --restart=always \
    --env-file $ENV_BASE/prereq-engine/.env \
    --name prereq-engine \
    --cpus="2" --memory="4096m" \
    -p 6101:6101 \
    $IMAGE_TAG
}

start_prereq_messaging() {
  BUILD_ID=$(get_build_id "prereq-messaging")
  IMAGE_TAG="prereq-messaging:$BUILD_ID"
  run_container prereq-messaging "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/prereq-messaging \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/prereq-messaging/.env \
    --name prereq-messaging \
    --cpus="1" --memory="2048m" \
    -p 6102:6102 \
    $IMAGE_TAG
}

start_requestforms() {
  BUILD_ID=$(get_build_id "requestforms")
  IMAGE_TAG="requestforms:$BUILD_ID"
  run_container requestforms "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/requestforms \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/requestforms/.env \
    -v /hercules-engine/:/ansible_runner/logs \
    --name requestforms \
    --cpus="1" --memory="2048m" \
    -p 3016:3016 \
    $IMAGE_TAG
}

start_secret_manager() {
  BUILD_ID=$(get_build_id "secret-manager")
  IMAGE_TAG="secret-manager:$BUILD_ID"
  run_container cmigrate-secret-manager "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/cmigrate-secret-manager \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/secret-manager/.env \
    --name cmigrate-secret-manager \
    --cpus="1" --memory="2048m" \
    -p 5015:5015 \
    $IMAGE_TAG
}

start_xmigrate_ui() {
  BUILD_ID=$(get_build_id "xmigrate-ui")
  IMAGE_TAG="xmigrate-ui:$BUILD_ID"
  run_container xmigrate-ui "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/xmigrate-ui \
    -d --restart=always \
    -p 3000:3000 \
    --env-file $ENV_BASE/xmigrate-ui/.env \
    --name xmigrate-ui \
    --cpus="4" --memory="8192m" \
    $IMAGE_TAG
}

start_discovery_admin() {
  BUILD_ID=$(get_build_id "discovery-admin")
  IMAGE_TAG="discovery-admin:$BUILD_ID"
  run_container discovery-admin "$IMAGE_TAG" \
    --log-driver=awslogs \
    --log-opt awslogs-region=$LOG_REGION \
    --log-opt awslogs-group=$LOG_GROUP_PREFIX/discovery-admin \
    -d --network $NETWORK --restart=always \
    --env-file $ENV_BASE/discovery-admin/.env \
    -v /discovery-engine-data/:/discovery-logs \
    --name discovery-admin \
    --cpus="2" --memory="4096m" \
    -p 4004:4004 \
    $IMAGE_TAG
}

start_all() {
  echo ""
  echo "========================================="
  echo "  Deploying All Services"
  echo "========================================="
  
  DEPLOYED=0
  SKIPPED=0
  FAILED=0
  
  for service_func in \
    start_xmigrate_app \
    start_cmigrate_auth \
    start_cmigrate_admin \
    start_cmigrate_cloudadmin \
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
    start_xmigrate_ui \
    start_discovery_admin; do
    
    if $service_func; then
      # Check if it was skipped or deployed
      # (skipped returns 0 but prints SKIP message)
      DEPLOYED=$((DEPLOYED + 1))
    else
      FAILED=$((FAILED + 1))
    fi
  done
  
  echo ""
  echo "========================================="
  echo "  Deployment Summary"
  echo "========================================="
  echo "  Total Services : 26"
  echo "  Completed      : $DEPLOYED"
  echo "  Failed         : $FAILED"
  echo "========================================="
  echo ""
  docker ps --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
}

# ── Get Build ID Display (for menu) ───────────────────────────────────────────
get_build_id_display() {
  IMAGE_NAME=$1
  grep "^${IMAGE_NAME}=" "$BUILD_ID_FILE" 2>/dev/null | cut -d'=' -f2 || echo "N/A"
}

# ── Menu ──────────────────────────────────────────────────────────────────────
show_menu() {
  echo ""
  echo "============================================================"
  echo "    Docker Service Deployment Menu"
  echo "    CSV: $CONTAINER_FILE | Region: $LOG_REGION"
  echo "============================================================"
  echo "   No)  Service Name                      Port      Build ID"
  echo "------------------------------------------------------------"
  printf "    1)  xmigrate-app                      8080      %s\n" "$(get_build_id_display 'xmigrate-app')"
  printf "    2)  cmigrate-auth                     8086      %s\n" "$(get_build_id_display 'cmigrate-auth')"
  printf "    3)  cmigrate-admin                    8083      %s\n" "$(get_build_id_display 'cmigrate-admin')"
  printf "    4)  cmigrate-cloudadmin               8084      %s\n" "$(get_build_id_display 'cmigrate-cloudadmin')"
  printf "    5)  cmdb-etl                          3057      %s\n" "$(get_build_id_display 'cmdb-etl')"
  printf "    6)  cmdb-ciclass-manager              4000      %s\n" "$(get_build_id_display 'cmdb-ciclass-manager')"
  printf "    7)  cmdb-integration                  4003      %s\n" "$(get_build_id_display 'cmdb-integration')"
  printf "    8)  cmdb-kafka                        4002      %s\n" "$(get_build_id_display 'cmdb-kafka')"
  printf "    9)  cmdb-plugins                      4001      %s\n" "$(get_build_id_display 'cmdb-plugins')"
  printf "   10)  cmdb-reporting                    5006      %s\n" "$(get_build_id_display 'cmdb-reporting')"
  printf "   11)  cmigrate-app2-container           8092      %s\n" "$(get_build_id_display 'cmigrate-app2-container')"
  printf "   12)  cmigrate-ipu-microservices        8091      %s\n" "$(get_build_id_display 'ipu-microservices')"
  printf "   13)  cmigrate-db-modernization         8090      %s\n" "$(get_build_id_display 'db-modernization')"
  printf "   14)  discovery-consumer                5002      %s\n" "$(get_build_id_display 'discovery-consumer')"
  printf "   15)  discovery-engine                  5001      %s\n" "$(get_build_id_display 'discovery-engine')"
  printf "   16)  discovery-producer                5004      %s\n" "$(get_build_id_display 'discovery-producer')"
  printf "   17)  discovery-scheduler               5003      %s\n" "$(get_build_id_display 'discovery-scheduler')"
  printf "   18)  hercules-engine                   5007      %s\n" "$(get_build_id_display 'herculesengine')"
  printf "   19)  masterservice                     3006      %s\n" "$(get_build_id_display 'masterservice')"
  printf "   20)  cmigrate-prep                     6100      %s\n" "$(get_build_id_display 'cmigrate-prep')"
  printf "   21)  prereq-engine                     6101      %s\n" "$(get_build_id_display 'prereq-engine')"
  printf "   22)  prereq-messaging                  6102      %s\n" "$(get_build_id_display 'prereq-messaging')"
  printf "   23)  requestforms                      3016      %s\n" "$(get_build_id_display 'requestforms')"
  printf "   24)  secret-manager                    5015      %s\n" "$(get_build_id_display 'secret-manager')"
  printf "   25)  xmigrate-ui                       3000      %s\n" "$(get_build_id_display 'xmigrate-ui')"
  printf "   26)  discovery-admin                   4004      %s\n" "$(get_build_id_display 'discovery-admin')"
  echo "------------------------------------------------------------"
  echo "   27)  Deploy ALL services (smart - skips already running)"
  echo "    0)  Exit"
  echo "============================================================"
  echo -n "  Enter your choice [0-27]: "
}

# ── Cleanup on Exit ───────────────────────────────────────────────────────────
cleanup() {
  rm -f "$BUILD_ID_FILE"
}
trap cleanup EXIT

# ── Main Entry Point ──────────────────────────────────────────────────────────
get_configuration
load_build_ids

# ── Main Loop ─────────────────────────────────────────────────────────────────
while true; do
  show_menu
  read -r choice
  case $choice in
    1)  start_xmigrate_app ;;
    2)  start_cmigrate_auth ;;
    3)  start_cmigrate_admin ;;
    4)  start_cmigrate_cloudadmin ;;
    5)  start_cmdb_etl ;;
    6)  start_cmdb_ciclass_manager ;;
    7)  start_cmdb_integration ;;
    8)  start_cmdb_kafka ;;
    9)  start_cmdb_plugins ;;
    10) start_cmdb_reporting ;;
    11) start_app2_container ;;
    12) start_ipu_microservices ;;
    13) start_db_modernization ;;
    14) start_discovery_consumer ;;
    15) start_discovery_engine ;;
    16) start_discovery_producer ;;
    17) start_discovery_scheduler ;;
    18) start_hercules_engine ;;
    19) start_masterservice ;;
    20) start_cmigrate_prep ;;
    21) start_prereq_engine ;;
    22) start_prereq_messaging ;;
    23) start_requestforms ;;
    24) start_secret_manager ;;
    25) start_xmigrate_ui ;;
    26) start_discovery_admin ;;
    27) start_all ;;
    0)  echo "Exiting. Bye!"; exit 0 ;;
    *)  echo "[ERROR] Invalid option '$choice'. Please enter a number between 0 and 27." ;;
  esac
done
