#!/usr/bin/env bash
# =============================================================================
# Prueba de límites del AWS Academy Learner Lab
# Proyecto: Plataforma de Streaming Educativo en Vivo (Diseño de Sistemas Escalables)
#
# Uso (en la terminal del Learner Lab o en CloudShell, región us-east-1):
#   bash probe-learner-lab.sh          # rápido: ~5-10 min, < $0.10 USD de crédito
#   bash probe-learner-lab.sh --full   # agrega RDS, ElastiCache, NAT y CloudFront:
#                                      # ~30-40 min, < $0.50 USD de crédito
#
# Qué hace:
#   1. Revisa acceso de lectura a cada servicio de la arquitectura.
#   2. Crea recursos de prueba con prefijo "probe-<timestamp>" y los BORRA al
#      terminar (también si lo interrumpes con Ctrl+C).
#   3. Escribe todo en probe-results-<timestamp>.txt para que lo compartas.
#
# No imprime ni guarda credenciales.
# =============================================================================
set -u
FULL=0; [[ "${1:-}" == "--full" ]] && FULL=1
export AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
ID=$(date +%s)
P="probe-$ID"
OUT="probe-results-$ID.txt"
TMPD=$(mktemp -d)
R=""

# ---------- utilidades ----------
CLEANUP=()
defer() { CLEANUP+=("$*"); }
retry() { local i; for i in $(seq 1 20); do "$@" && return 0; sleep 10; done; return 1; }
log() { local m="${3:-}"; [[ -n "${ACCOUNT:-}" ]] && m="${m//$ACCOUNT/<account>}"
  printf '%-5s | %-55s | %s\n' "$1" "$2" "$m" | tee -a "$OUT"; }
sec() { echo | tee -a "$OUT"; echo "## $*" | tee -a "$OUT"; }
run() {
  local name=$1; shift
  local err="$TMPD/err"
  if R=$("$@" 2>"$err"); then log OK "$name"; return 0
  else log FAIL "$name" "$(tr '\n' ' ' <"$err" | tr -s ' ' | cut -c1-240)"; return 1; fi
}
cleanup() {
  echo; echo "== Limpiando recursos de prueba (no cierres la terminal) =="
  local i
  for ((i=${#CLEANUP[@]}-1; i>=0; i--)); do
    echo "  borrando: ${CLEANUP[$i]}" | cut -c1-120
    eval "${CLEANUP[$i]}" >/dev/null 2>&1 || echo "    (no se pudo; revísalo a mano en la consola)"
  done
  echo
  echo "OK: $(grep -c '^OK' "$OUT")   FAIL: $(grep -c '^FAIL' "$OUT")"
  echo "Resultados en: $(pwd)/$OUT  -> comparte este archivo"
}
trap cleanup EXIT
trap 'exit 130' INT TERM
defer rm -rf "$TMPD"

cf_delete() {
  local id=$1 etag
  aws cloudfront get-distribution-config --id "$id" > "$TMPD/cf.json" || return 1
  etag=$(python3 -c "import json;print(json.load(open('$TMPD/cf.json'))['ETag'])")
  python3 -c "import json;d=json.load(open('$TMPD/cf.json'))['DistributionConfig'];d['Enabled']=False;json.dump(d,open('$TMPD/cfc.json','w'))"
  aws cloudfront update-distribution --id "$id" --if-match "$etag" \
    --distribution-config "file://$TMPD/cfc.json" >/dev/null || return 1
  aws cloudfront wait distribution-deployed --id "$id"
  etag=$(aws cloudfront get-distribution --id "$id" --query ETag --output text)
  aws cloudfront delete-distribution --id "$id" --if-match "$etag"
}

echo "Learner Lab probe $P  (modo: $([[ $FULL == 1 ]] && echo full || echo rápido))" | tee "$OUT"
date -u +"Fecha UTC: %Y-%m-%dT%H:%M:%SZ" | tee -a "$OUT"

# ---------- 1. identidad y regiones ----------
sec "Identidad y regiones"
ACCOUNT=$(aws sts get-caller-identity --query Account --output text 2>/dev/null) || {
  echo "No hay credenciales válidas. ¿Iniciaste el lab (Start Lab) y estás en su terminal?"; exit 1; }
WHO=$(aws sts get-caller-identity --query Arn --output text)
if [[ "$WHO" == *"/runserver/"* || "$WHO" != *"voclabs"* ]]; then
  cat <<EOF
ALTO: la CLI está usando la identidad "${WHO##*:assumed-role/}", no las credenciales del lab.
Arreglo:
  1. En la página del lab, dale Start Lab y espera a que el punto junto a "AWS" esté VERDE.
  2. Revisa que exista el archivo:  ls -l ~/.aws/credentials
     Si no existe o está vacío: botón "AWS Details" -> "AWS CLI: Show", copia el bloque
     [default] completo y pégalo con:  mkdir -p ~/.aws && nano ~/.aws/credentials
  3. Comprueba:  aws sts get-caller-identity   (debe decir .../voclabs/...)
  4. Vuelve a correr este script.
Si ya ves "voclabs" y aun así sale este aviso, corre:  SKIP_ID_CHECK=1 bash $0 ${1:-}
EOF
  [[ "${SKIP_ID_CHECK:-0}" == 1 ]] || { trap - EXIT; rm -rf "$TMPD"; exit 1; }
fi
run "sts get-caller-identity" aws sts get-caller-identity --query Arn --output text && log INFO "Principal" "${R//$ACCOUNT/<account>}"
LABROLE="arn:aws:iam::$ACCOUNT:role/LabRole"
run "IAM leer LabRole" aws iam get-role --role-name LabRole --query Role.Arn --output text && LABROLE=$R
run "IAM leer trust policy de LabRole" aws iam get-role --role-name LabRole \
  --query 'Role.AssumeRolePolicyDocument.Statement[].Principal.Service' --output text \
  && log INFO "Servicios que pueden asumir LabRole" "$R"
for r in us-east-1 us-west-2 eu-west-1 sa-east-1; do
  run "Región $r" aws ec2 describe-vpcs --region "$r" --max-items 1
done
run "Service Quotas: Fargate On-Demand vCPU" aws service-quotas get-service-quota \
  --service-code fargate --quota-code L-3032A538 --query Quota.Value --output text \
  && log INFO "Cuota Fargate vCPU" "$R"

# ---------- 2. lectura por servicio ----------
sec "Acceso de lectura por servicio"
run "ECS"                   aws ecs list-clusters
run "ECR"                   aws ecr describe-repositories
run "RDS"                   aws rds describe-db-instances
run "ElastiCache"           aws elasticache describe-cache-clusters
run "DynamoDB"              aws dynamodb list-tables
run "S3"                    aws s3api list-buckets
run "CloudFront"            aws cloudfront list-distributions
run "ELBv2 (ALB/NLB)"       aws elbv2 describe-load-balancers
run "Cognito User Pools"    aws cognito-idp list-user-pools --max-results 1
run "Lambda"                aws lambda list-functions --max-items 1
run "EventBridge"           aws events list-rules
run "SNS"                   aws sns list-topics
run "Secrets Manager"       aws secretsmanager list-secrets --max-results 1
run "CloudWatch"            aws cloudwatch list-dashboards
run "CloudWatch Logs"       aws logs describe-log-groups --limit 1
run "CloudTrail"            aws cloudtrail describe-trails
run "CloudFormation"        aws cloudformation list-stacks --max-items 1
run "KMS"                   aws kms list-keys --limit 1
run "ACM"                   aws acm list-certificates
run "WAFv2"                 aws wafv2 list-web-acls --scope REGIONAL
run "IVS"                   aws ivs list-channels
run "Transcribe"            aws transcribe list-transcription-jobs --max-results 1
run "DocumentDB"            aws docdb describe-db-clusters
run "CodePipeline"          aws codepipeline list-pipelines
run "CodeBuild"             aws codebuild list-projects
run "Budgets"               aws budgets describe-budgets --account-id "$ACCOUNT"
run "Application Auto Scaling" aws application-autoscaling describe-scalable-targets --service-namespace ecs

# ---------- 3. crear/borrar (baratos) ----------
sec "Crear y borrar recursos baratos"
echo hola > "$TMPD/t.txt"

TRUST='{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ecs-tasks.amazonaws.com"},"Action":"sts:AssumeRole"}]}'
if run "IAM crear rol propio" aws iam create-role --role-name "$P-role" --assume-role-policy-document "$TRUST"; then
  defer aws iam delete-role --role-name "$P-role"; fi
if run "IAM crear OIDC provider de GitHub" aws iam create-open-id-connect-provider \
     --url https://token.actions.githubusercontent.com --client-id-list sts.amazonaws.com \
     --query OpenIDConnectProviderArn --output text; then
  defer aws iam delete-open-id-connect-provider --open-id-connect-provider-arn "$R"; fi

B="$P-bucket"
if run "S3 crear bucket us-east-1" aws s3api create-bucket --bucket "$B"; then
  defer aws s3 rb "s3://$B" --force
  run "S3 subir objeto" aws s3api put-object --bucket "$B" --key t.txt --body "$TMPD/t.txt"
  run "S3 notificaciones a EventBridge" aws s3api put-bucket-notification-configuration \
    --bucket "$B" --notification-configuration '{"EventBridgeConfiguration":{}}'
  run "S3 versionado" aws s3api put-bucket-versioning --bucket "$B" --versioning-configuration Status=Enabled
  run "S3 lifecycle a Glacier" aws s3api put-bucket-lifecycle-configuration --bucket "$B" \
    --lifecycle-configuration '{"Rules":[{"ID":"g","Status":"Enabled","Filter":{"Prefix":"vod/"},"Transitions":[{"Days":90,"StorageClass":"GLACIER"}]}]}'
fi
if run "S3 crear bucket us-west-2 (réplica)" aws s3api create-bucket --bucket "$B-w2" --region us-west-2 \
     --create-bucket-configuration LocationConstraint=us-west-2; then
  defer aws s3 rb "s3://$B-w2" --force --region us-west-2; fi

if run "DynamoDB crear tabla on-demand" aws dynamodb create-table --table-name "$P-chat" \
     --attribute-definitions AttributeName=classId,AttributeType=S AttributeName=ts,AttributeType=N \
     --key-schema AttributeName=classId,KeyType=HASH AttributeName=ts,KeyType=RANGE \
     --billing-mode PAY_PER_REQUEST; then
  defer aws dynamodb delete-table --table-name "$P-chat"
  aws dynamodb wait table-exists --table-name "$P-chat" 2>/dev/null
  run "DynamoDB activar PITR" aws dynamodb update-continuous-backups --table-name "$P-chat" \
    --point-in-time-recovery-specification PointInTimeRecoveryEnabled=true
fi

if run "SNS crear topic" aws sns create-topic --name "$P-topic" --query TopicArn --output text; then
  defer aws sns delete-topic --topic-arn "$R"; fi
if run "Secrets Manager crear secreto" aws secretsmanager create-secret --name "$P-secret" --secret-string x; then
  defer aws secretsmanager delete-secret --secret-id "$P-secret" --force-delete-without-recovery; fi
if run "ECR crear repositorio" aws ecr create-repository --repository-name "$P-repo"; then
  defer aws ecr delete-repository --repository-name "$P-repo" --force; fi
LG="/probe/$P"
if run "CloudWatch Logs crear log group" aws logs create-log-group --log-group-name "$LG"; then
  defer aws logs delete-log-group --log-group-name "$LG"; fi
if run "CloudWatch crear dashboard" aws cloudwatch put-dashboard --dashboard-name "$P" \
     --dashboard-body '{"widgets":[]}'; then
  defer aws cloudwatch delete-dashboards --dashboard-names "$P"; fi
if run "EventBridge crear regla S3 Object Created" aws events put-rule --name "$P-rule" \
     --event-pattern '{"source":["aws.s3"],"detail-type":["Object Created"]}'; then
  defer aws events delete-rule --name "$P-rule"; fi

if run "Cognito crear User Pool" aws cognito-idp create-user-pool --pool-name "$P-pool" \
     --query UserPool.Id --output text; then
  POOL=$R; defer aws cognito-idp delete-user-pool --user-pool-id "$POOL"
  if run "Cognito crear dominio (login hospedado)" aws cognito-idp create-user-pool-domain \
       --user-pool-id "$POOL" --domain "$P"; then
    defer aws cognito-idp delete-user-pool-domain --user-pool-id "$POOL" --domain "$P"; fi
  run "Cognito crear app client OAuth" aws cognito-idp create-user-pool-client --user-pool-id "$POOL" \
    --client-name web --allowed-o-auth-flows code --allowed-o-auth-scopes openid email \
    --allowed-o-auth-flows-user-pool-client --callback-urls https://example.com/callback \
    --supported-identity-providers COGNITO
fi

python3 - "$TMPD" <<'PY'
import sys, zipfile, os
with zipfile.ZipFile(os.path.join(sys.argv[1], 'fn.zip'), 'w') as z:
    z.writestr('index.py', 'def handler(e, c):\n    return {"ok": True}\n')
PY
if run "Lambda crear función con LabRole" aws lambda create-function --function-name "$P-fn" \
     --runtime python3.12 --handler index.handler --role "$LABROLE" --zip-file "fileb://$TMPD/fn.zip"; then
  defer aws lambda delete-function --function-name "$P-fn"
  aws lambda wait function-active-v2 --function-name "$P-fn" 2>/dev/null
  run "Lambda invocar" aws lambda invoke --function-name "$P-fn" "$TMPD/out.json"
fi

if run "IVS crear canal" aws ivs create-channel --name "$P" --query channel.arn --output text; then
  defer aws ivs delete-channel --arn "$R"; fi
if run "Transcribe iniciar job" aws transcribe start-transcription-job --transcription-job-name "$P" \
     --media MediaFileUri="s3://$B/no-existe.mp4" --language-code es-US; then
  defer aws transcribe delete-transcription-job --transcription-job-name "$P"; fi

# ---------- 4. red, ECS Fargate y balanceadores ----------
sec "Red, ECS Fargate y balanceadores"
if run "VPC propia 10.99.0.0/16" aws ec2 create-vpc --cidr-block 10.99.0.0/16 --query Vpc.VpcId --output text; then
  NV=$R; defer retry aws ec2 delete-vpc --vpc-id "$NV"
  if run "VPC endpoint gateway S3" aws ec2 create-vpc-endpoint --vpc-id "$NV" \
       --service-name "com.amazonaws.$AWS_DEFAULT_REGION.s3" --query VpcEndpoint.VpcEndpointId --output text; then
    defer aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$R"; fi
fi

VPC=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text 2>/dev/null)
if [[ -z "$VPC" || "$VPC" == "None" ]]; then
  log FAIL "VPC por defecto" "no existe; se omiten las pruebas de ECS y ELB"
else
  log OK "VPC por defecto" ""
  read -r SUB1 SUB2 _ <<<"$(aws ec2 describe-subnets --filters Name=vpc-id,Values="$VPC" Name=default-for-az,Values=true \
      --query 'Subnets[].SubnetId' --output text)"
  SG=$(aws ec2 describe-security-groups --filters Name=vpc-id,Values="$VPC" Name=group-name,Values=default \
      --query 'SecurityGroups[0].GroupId' --output text)

  TASKS=()
  if run "ECS crear cluster" aws ecs create-cluster --cluster-name "$P"; then
    defer retry aws ecs delete-cluster --cluster "$P"
    for size in "512 1024" "2048 4096" "4096 8192" "4096 16384" "8192 16384"; do
      read -r CPU MEM <<<"$size"
      CD="[{\"name\":\"probe\",\"image\":\"public.ecr.aws/docker/library/busybox:latest\",\"command\":[\"sh\",\"-c\",\"echo ok\"],\"essential\":true,\"logConfiguration\":{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"$LG\",\"awslogs-region\":\"$AWS_DEFAULT_REGION\",\"awslogs-stream-prefix\":\"p\"}}}]"
      if run "ECS task def Fargate ${CPU} CPU / ${MEM} MB" aws ecs register-task-definition --family "$P-$CPU-$MEM" \
           --requires-compatibilities FARGATE --network-mode awsvpc --cpu "$CPU" --memory "$MEM" \
           --execution-role-arn "$LABROLE" --task-role-arn "$LABROLE" --container-definitions "$CD" \
           --query taskDefinition.taskDefinitionArn --output text; then
        TD=$R; defer aws ecs deregister-task-definition --task-definition "$TD"
        if run "ECS run-task ${CPU}/${MEM}" aws ecs run-task --cluster "$P" --launch-type FARGATE \
             --task-definition "$TD" \
             --network-configuration "awsvpcConfiguration={subnets=[$SUB1],securityGroups=[$SG],assignPublicIp=ENABLED}" \
             --query '[tasks[0].taskArn, failures[0].reason]' --output text; then
          read -r TA FR <<<"$R"
          if [[ "$TA" == "None" ]]; then log FAIL "  -> tarea ${CPU}/${MEM} rechazada" "$FR"
          else TASKS+=("$TA"); fi
        fi
      fi
    done
    if [[ ${#TASKS[@]} -gt 0 ]]; then
      echo "  esperando a que terminen las tareas Fargate (1-3 min)..."
      aws ecs wait tasks-stopped --cluster "$P" --tasks "${TASKS[@]}" 2>/dev/null
      aws ecs describe-tasks --cluster "$P" --tasks "${TASKS[@]}" \
        --query 'tasks[].[cpu,memory,containers[0].exitCode,stoppedReason]' --output text |
      while read -r c m code reason; do
        if [[ "$code" == "0" ]]; then log OK "  -> tarea ${c}/${m} corrió (bajó imagen pública, escribió logs)"
        else log FAIL "  -> tarea ${c}/${m} no terminó bien" "exit=$code $reason"; fi
      done
    fi
  fi

  if run "ELB crear ALB" aws elbv2 create-load-balancer --name "$P-alb" --type application \
       --subnets "$SUB1" "$SUB2" --security-groups "$SG" --query 'LoadBalancers[0].LoadBalancerArn' --output text; then
    defer aws elbv2 delete-load-balancer --load-balancer-arn "$R"; fi
  if run "ELB crear NLB" aws elbv2 create-load-balancer --name "$P-nlb" --type network \
       --subnets "$SUB1" "$SUB2" --query 'LoadBalancers[0].LoadBalancerArn' --output text; then
    defer aws elbv2 delete-load-balancer --load-balancer-arn "$R"; fi
  if run "ELB target group TCP 1935 tipo ip" aws elbv2 create-target-group --name "$P-tg" --protocol TCP \
       --port 1935 --target-type ip --vpc-id "$VPC" --query 'TargetGroups[0].TargetGroupArn' --output text; then
    defer retry aws elbv2 delete-target-group --target-group-arn "$R"; fi
fi

# ---------- 5. modo full: servicios caros/lentos ----------
if [[ $FULL == 1 && -n "${SUB1:-}" ]]; then
  sec "Modo full: NAT, RDS, ElastiCache, CloudFront"

  if run "EC2 reservar Elastic IP" aws ec2 allocate-address --domain vpc --query AllocationId --output text; then
    EIP=$R; defer retry aws ec2 release-address --allocation-id "$EIP"
    if run "NAT Gateway crear" aws ec2 create-nat-gateway --subnet-id "$SUB1" --allocation-id "$EIP" \
         --query NatGateway.NatGatewayId --output text; then
      NAT=$R; defer aws ec2 delete-nat-gateway --nat-gateway-id "$NAT"
      run "NAT Gateway disponible" aws ec2 wait nat-gateway-available --nat-gateway-ids "$NAT"
    fi
  fi

  DBPASS=$(python3 -c "import secrets;print(secrets.token_hex(12))")
  DB1=0; DB2=0; EC1=0; EC2=0
  run "RDS PostgreSQL db.t3.micro Single-AZ" aws rds create-db-instance --db-instance-identifier "$P-db" \
    --engine postgres --db-instance-class db.t3.micro --allocated-storage 20 --master-username probeadmin \
    --master-user-password "$DBPASS" --no-multi-az --no-publicly-accessible --backup-retention-period 1 \
    --storage-encrypted && DB1=1
  run "RDS PostgreSQL Multi-AZ" aws rds create-db-instance --db-instance-identifier "$P-dbmaz" \
    --engine postgres --db-instance-class db.t3.micro --allocated-storage 20 --master-username probeadmin \
    --master-user-password "$DBPASS" --multi-az --no-publicly-accessible --backup-retention-period 1 && DB2=1
  run "ElastiCache Redis cache.t3.micro (1 nodo)" aws elasticache create-cache-cluster \
    --cache-cluster-id "$P-r" --engine redis --cache-node-type cache.t3.micro --num-cache-nodes 1 && EC1=1
  run "ElastiCache Redis réplica + failover Multi-AZ + TLS" aws elasticache create-replication-group \
    --replication-group-id "$P-rg" --replication-group-description probe --engine redis \
    --cache-node-type cache.t3.micro --num-cache-clusters 2 --automatic-failover-enabled \
    --multi-az-enabled --transit-encryption-enabled --at-rest-encryption-enabled && EC2=1

  CF=""
  if run "CloudFront crear distribución (origen S3)" aws cloudfront create-distribution \
       --origin-domain-name "$B.s3.amazonaws.com" --query Distribution.Id --output text; then CF=$R; fi

  echo "  esperando a que RDS y ElastiCache estén disponibles (10-20 min)..."
  [[ $DB1 == 1 ]] && run "RDS Single-AZ disponible" aws rds wait db-instance-available --db-instance-identifier "$P-db"
  [[ $DB2 == 1 ]] && run "RDS Multi-AZ disponible" aws rds wait db-instance-available --db-instance-identifier "$P-dbmaz"
  [[ $EC1 == 1 ]] && run "Redis 1 nodo disponible" aws elasticache wait cache-cluster-available --cache-cluster-id "$P-r"
  [[ $EC2 == 1 ]] && run "Redis replication group disponible" aws elasticache wait replication-group-available --replication-group-id "$P-rg"

  # borrar en orden: estos se encolan al final para que se ejecuten primero
  [[ $DB1 == 1 ]] && defer aws rds delete-db-instance --db-instance-identifier "$P-db" --skip-final-snapshot --delete-automated-backups
  [[ $DB2 == 1 ]] && defer aws rds delete-db-instance --db-instance-identifier "$P-dbmaz" --skip-final-snapshot --delete-automated-backups
  [[ $EC1 == 1 ]] && defer aws elasticache delete-cache-cluster --cache-cluster-id "$P-r"
  [[ $EC2 == 1 ]] && defer aws elasticache delete-replication-group --replication-group-id "$P-rg"
  [[ -n "$CF" ]] && { echo "  (al limpiar, CloudFront tarda 5-15 min en deshabilitarse)"; defer cf_delete "$CF"; }
fi

echo | tee -a "$OUT"
echo "Pruebas terminadas." | tee -a "$OUT"
