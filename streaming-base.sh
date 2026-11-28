#!/usr/bin/env bash
# =============================================================================
#  Streaming Educativo en Vivo - PARTE 1: infraestructura base en AWS Academy
#  Diseño de Sistemas Escalables · ITESO
#
#  Uso (en AWS CloudShell, us-east-1, con el Learner Lab iniciado):
#     bash streaming-base.sh deploy     # crea red + datos + plataforma (~20-25 min)
#     bash streaming-base.sh status     # muestra salidas y prueba el ALB
#     bash streaming-base.sh smoke      # lanza una tarea Fargate de prueba en la subred privada
#     bash streaming-base.sh pause      # apaga NAT y detiene RDS al final de la sesión
#     bash streaming-base.sh resume     # los vuelve a prender
#     bash streaming-base.sh destroy    # borra todo (vacía el bucket primero)
#
#  Variables opcionales (antes del comando):
#     ENV=dev  MULTI_AZ=false  REDIS_REPLICA=false  NAT=true  ALERT_EMAIL=tu@correo
#  Ejemplo para la demo de alta disponibilidad:
#     MULTI_AZ=true REDIS_REPLICA=true bash streaming-base.sh deploy
# =============================================================================
# shellcheck disable=SC2154
set -euo pipefail
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
ENV="${ENV:-dev}"
MULTI_AZ="${MULTI_AZ:-false}"
REDIS_REPLICA="${REDIS_REPLICA:-false}"
NAT="${NAT:-true}"
ALERT_EMAIL="${ALERT_EMAIL:-}"
S_NET="streaming-$ENV-network"; S_DATA="streaming-$ENV-data"; S_PLAT="streaming-$ENV-platform"
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
OUTFILE="$HOME/streaming-$ENV-outputs.env"
TAGS="Project=streaming-educativo Env=$ENV"

say(){ printf '\n\033[1;36m== %s ==\033[0m\n' "$*"; }
ok(){ printf '\033[1;32m✔ %s\033[0m\n' "$*"; }
warn(){ printf '\033[1;33m! %s\033[0m\n' "$*"; }

check_identity(){
  local who; who=$(aws sts get-caller-identity --query Arn --output text 2>/dev/null) || {
    echo "Sin credenciales. Abre CloudShell desde la consola del lab (botón AWS con punto verde)."; exit 1; }
  [[ "$who" == *voclabs* ]] || warn "Identidad inesperada: $who (se esperaba voclabs). Continuo de todos modos."
  ok "Identidad: ${who##*/}"
}

ensure_slr(){
  say "Roles vinculados a servicios (necesarios para ECS, ELB, RDS, ElastiCache)"
  for s in ecs.amazonaws.com elasticloadbalancing.amazonaws.com rds.amazonaws.com elasticache.amazonaws.com; do
    if aws iam create-service-linked-role --aws-service-name "$s" >/dev/null 2>&1; then ok "creado: $s"
    else ok "ya existe: $s"; fi
  done
}

deploy_stack(){ # nombre plantilla params...
  local name=$1 tpl=$2; shift 2
  say "Desplegando $name"
  aws cloudformation deploy --stack-name "$name" --template-file "$WORK/$tpl" \
    --no-fail-on-empty-changeset --tags $TAGS --parameter-overrides "$@"
  ok "$name listo"
}

outputs(){ aws cloudformation describe-stacks --stack-name "$1" \
  --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output text 2>/dev/null || true; }

write_outputs(){
  : > "$OUTFILE"
  for s in "$S_NET" "$S_DATA" "$S_PLAT"; do
    outputs "$s" | while read -r k v; do echo "export ${k}=\"${v}\"" >> "$OUTFILE"; done
  done
  echo "export ENV=\"$ENV\" AWS_ACCOUNT_ID=\"$(aws sts get-caller-identity --query Account --output text)\"" >> "$OUTFILE"
  ok "Salidas guardadas en $OUTFILE  (úsalas con: source $OUTFILE)"
}

cmd_status(){
  say "Estado de los stacks"
  aws cloudformation describe-stacks --query "Stacks[?starts_with(StackName,'streaming-$ENV-')].[StackName,StackStatus]" --output table
  write_outputs
  # shellcheck disable=SC1090
  source "$OUTFILE"
  say "Recursos clave"
  cat <<EOF
  Web / API (ALB) : ${AlbUrl:-?}
  OBS (RTMP)      : ${RtmpUrl:-?}   llave = id de la clase
  RDS             : ${DbEndpoint:-?}:${DbPort:-5432}  db=${DbName:-?}  secreto=${DbSecretArn:-?}
  Redis (TLS)     : ${RedisEndpoint:-?}:${RedisPort:-6379}  secreto=${RedisSecretArn:-?}
  DynamoDB chat   : ${ChatTableName:-?}
  Bucket medios   : ${MediaBucket:-?}
  Cluster ECS     : ${ClusterName:-?}
  Cognito         : pool=${UserPoolId:-?} client=${UserPoolClientId:-?}
  ECR             : ${EcrApi:-?} (y web, chat, ingest, subtitles)
EOF
  if [[ -n "${AlbUrl:-}" ]]; then
    say "Prueba del ALB"
    curl -s --max-time 10 "$AlbUrl" && echo || warn "El ALB aún no responde (tarda 1-3 min en activarse)."
  fi
  local st; st=$(aws rds describe-db-instances --db-instance-identifier "streaming-$ENV-db" --query 'DBInstances[0].DBInstanceStatus' --output text 2>/dev/null || echo "-")
  echo "  RDS: $st   NAT: $(aws ec2 describe-nat-gateways --filter Name=tag:Name,Values=streaming-$ENV-nat Name=state,Values=available --query 'length(NatGateways)' --output text) activo(s)"
}

cmd_smoke(){
  say "Prueba de humo: tarea Fargate en subred privada (LabRole + NAT + logs)"
  # shellcheck disable=SC1090
  source "$OUTFILE" 2>/dev/null || { write_outputs; source "$OUTFILE"; }
  local role="arn:aws:iam::${AWS_ACCOUNT_ID}:role/LabRole" sub="${AppSubnets%%,*}" td arn code reason
  td=$(aws ecs register-task-definition --family "streaming-$ENV-smoke" --requires-compatibilities FARGATE \
    --network-mode awsvpc --cpu 256 --memory 512 --execution-role-arn "$role" --task-role-arn "$role" \
    --container-definitions "[{\"name\":\"smoke\",\"image\":\"public.ecr.aws/docker/library/busybox:latest\",\"essential\":true,\"command\":[\"sh\",\"-c\",\"echo IP de salida: \$(wget -qO- http://checkip.amazonaws.com)\"],\"logConfiguration\":{\"logDriver\":\"awslogs\",\"options\":{\"awslogs-group\":\"/streaming/$ENV/api\",\"awslogs-region\":\"us-east-1\",\"awslogs-stream-prefix\":\"smoke\"}}}]" \
    --query taskDefinition.taskDefinitionArn --output text)
  arn=$(aws ecs run-task --cluster "$ClusterName" --launch-type FARGATE --task-definition "$td" \
    --network-configuration "awsvpcConfiguration={subnets=[$sub],securityGroups=[$AppSg],assignPublicIp=DISABLED}" \
    --query 'tasks[0].taskArn' --output text)
  [[ "$arn" == None || -z "$arn" ]] && { warn "ECS no lanzó la tarea. Reintenta en 1 min (rol vinculado de ECS recién creado)."; return 1; }
  echo "  tarea: ${arn##*/} (espera 1-2 min)"
  aws ecs wait tasks-stopped --cluster "$ClusterName" --tasks "$arn"
  read -r code reason <<<"$(aws ecs describe-tasks --cluster "$ClusterName" --tasks "$arn" --query 'tasks[0].[containers[0].exitCode,stoppedReason]' --output text)"
  if [[ "$code" == 0 ]]; then
    ok "Fargate OK: bajó imagen pública por el NAT y escribió en CloudWatch Logs"
    aws logs tail "/streaming/$ENV/api" --since 10m --format short 2>/dev/null | grep -i "IP de salida" | tail -1 || true
  else warn "La tarea terminó con exit=$code ($reason)"; fi
  aws ecs deregister-task-definition --task-definition "$td" >/dev/null
}

cmd_deploy(){
  check_identity; ensure_slr
  deploy_stack "$S_NET" 01-network.yaml "Env=$ENV" "EnableNat=$NAT"
  deploy_stack "$S_PLAT" 03-platform.yaml "Env=$ENV" "AlertEmail=$ALERT_EMAIL"
  warn "El stack de datos tarda ~15 min (RDS + Redis). No cierres CloudShell."
  deploy_stack "$S_DATA" 02-data.yaml "Env=$ENV" "RdsMultiAz=$MULTI_AZ" "RedisReplica=$REDIS_REPLICA"
  cmd_status
  cmd_smoke || true
  [[ -n "$ALERT_EMAIL" ]] && warn "Confirma la suscripción de SNS en el correo $ALERT_EMAIL."
  say "Base lista. Al terminar la sesión corre: bash $0 pause"
}

cmd_pause(){
  say "Pausando para ahorrar crédito"
  aws cloudformation deploy --stack-name "$S_NET" --template-file "$WORK/01-network.yaml" \
    --no-fail-on-empty-changeset --parameter-overrides "EnableNat=false" && ok "NAT eliminado"
  aws rds stop-db-instance --db-instance-identifier "streaming-$ENV-db" >/dev/null 2>&1 && ok "RDS deteniéndose" || warn "RDS no estaba disponible para detenerse"
  for svc in $(aws ecs list-services --cluster "streaming-$ENV" --query 'serviceArns' --output text 2>/dev/null); do
    aws ecs update-service --cluster "streaming-$ENV" --service "$svc" --desired-count 0 >/dev/null && ok "servicio a 0: ${svc##*/}"
  done
  warn "Siguen cobrando poco: ALB, NLB y Redis (~1.5 USD/día). Para cero costo: bash $0 destroy"
  warn "AWS vuelve a prender RDS solo si pasa 7 días detenido."
}

cmd_resume(){
  check_identity
  aws rds start-db-instance --db-instance-identifier "streaming-$ENV-db" >/dev/null 2>&1 && ok "RDS arrancando (~5 min)" || warn "RDS ya estaba arriba"
  aws cloudformation deploy --stack-name "$S_NET" --template-file "$WORK/01-network.yaml" \
    --no-fail-on-empty-changeset --parameter-overrides "EnableNat=true" && ok "NAT creado"
  aws rds wait db-instance-available --db-instance-identifier "streaming-$ENV-db" || true
  cmd_status
}

cmd_destroy(){
  read -r -p "Esto BORRA la base '$ENV' (RDS, Redis, bucket y todo lo demás). Escribe 'borrar' para continuar: " a
  [[ "$a" == borrar ]] || { echo "Cancelado."; exit 0; }
  local b acct
  acct=$(aws sts get-caller-identity --query Account --output text)
  b="streaming-$ENV-media-$acct"
  say "Vaciando bucket $b (incluye versiones)"
  python3 - "$b" <<'PY' || true
import sys, boto3
try:
    boto3.resource("s3").Bucket(sys.argv[1]).object_versions.delete()
except Exception as e:
    print("  (bucket vacío o inexistente)", e.__class__.__name__)
PY
  for s in "$S_DATA" "$S_PLAT" "$S_NET"; do
    say "Borrando $s"
    aws cloudformation delete-stack --stack-name "$s"
    aws cloudformation wait stack-delete-complete --stack-name "$s" && ok "$s borrado" || warn "Revisa $s en la consola de CloudFormation"
  done
  rm -f "$OUTFILE"
}

# ------------------------- plantillas embebidas -------------------------
cat > "$WORK/01-network.yaml" <<'YAML_EOF'
AWSTemplateFormatVersion: '2010-09-09'
Description: >
  Streaming Educativo - Stack 1/3 RED. VPC 10.0.0.0/16 en 2 AZ con subredes
  publicas, privadas de app y privadas de datos, NAT opcional, endpoints
  gateway de S3 y DynamoDB, y security groups encadenados.

Parameters:
  Env:
    Type: String
    Default: dev
    AllowedValues: [dev, prod]
  EnableNat:
    Type: String
    Default: 'true'
    AllowedValues: ['true', 'false']
    Description: NAT Gateway para que las tareas privadas salgan a internet (~0.045 USD/h).

Conditions:
  UseNat: !Equals [!Ref EnableNat, 'true']

Resources:
  Vpc:
    Type: AWS::EC2::VPC
    Properties:
      CidrBlock: 10.0.0.0/16
      EnableDnsSupport: true
      EnableDnsHostnames: true
      Tags:
        - {Key: Name, Value: !Sub 'streaming-${Env}-vpc'}
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}

  Igw:
    Type: AWS::EC2::InternetGateway
    Properties:
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-igw'}]
  IgwAttach:
    Type: AWS::EC2::VPCGatewayAttachment
    Properties: {VpcId: !Ref Vpc, InternetGatewayId: !Ref Igw}

  # ---------- Subredes ----------
  PublicA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.0.0/24
      AvailabilityZone: !Select [0, !GetAZs '']
      MapPublicIpOnLaunch: true
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-public-a'}]
  PublicB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.1.0/24
      AvailabilityZone: !Select [1, !GetAZs '']
      MapPublicIpOnLaunch: true
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-public-b'}]
  AppA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.10.0/24
      AvailabilityZone: !Select [0, !GetAZs '']
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-app-a'}]
  AppB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.11.0/24
      AvailabilityZone: !Select [1, !GetAZs '']
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-app-b'}]
  DataA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.20.0/24
      AvailabilityZone: !Select [0, !GetAZs '']
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-data-a'}]
  DataB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: 10.0.21.0/24
      AvailabilityZone: !Select [1, !GetAZs '']
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-data-b'}]

  # ---------- Rutas ----------
  PublicRt:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-rt-public'}]
  PublicDefault:
    Type: AWS::EC2::Route
    DependsOn: IgwAttach
    Properties: {RouteTableId: !Ref PublicRt, DestinationCidrBlock: 0.0.0.0/0, GatewayId: !Ref Igw}
  PublicAAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref PublicA, RouteTableId: !Ref PublicRt}
  PublicBAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref PublicB, RouteTableId: !Ref PublicRt}

  NatEip:
    Type: AWS::EC2::EIP
    Condition: UseNat
    Properties:
      Domain: vpc
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-nat-eip'}]
  Nat:
    Type: AWS::EC2::NatGateway
    Condition: UseNat
    Properties:
      SubnetId: !Ref PublicA
      AllocationId: !GetAtt NatEip.AllocationId
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-nat'}]

  PrivateRt:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-rt-private'}]
  PrivateDefault:
    Type: AWS::EC2::Route
    Condition: UseNat
    Properties: {RouteTableId: !Ref PrivateRt, DestinationCidrBlock: 0.0.0.0/0, NatGatewayId: !Ref Nat}
  AppAAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref AppA, RouteTableId: !Ref PrivateRt}
  AppBAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref AppB, RouteTableId: !Ref PrivateRt}

  DataRt:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-rt-data'}]
  DataAAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref DataA, RouteTableId: !Ref DataRt}
  DataBAssoc:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties: {SubnetId: !Ref DataB, RouteTableId: !Ref DataRt}

  # Endpoints gateway (gratis): S3 y DynamoDB sin pasar por el NAT
  S3Endpoint:
    Type: AWS::EC2::VPCEndpoint
    Properties:
      VpcId: !Ref Vpc
      ServiceName: !Sub 'com.amazonaws.${AWS::Region}.s3'
      VpcEndpointType: Gateway
      RouteTableIds: [!Ref PrivateRt, !Ref PublicRt]
  DynamoEndpoint:
    Type: AWS::EC2::VPCEndpoint
    Properties:
      VpcId: !Ref Vpc
      ServiceName: !Sub 'com.amazonaws.${AWS::Region}.dynamodb'
      VpcEndpointType: Gateway
      RouteTableIds: [!Ref PrivateRt]

  # ---------- Security groups en cadena ----------
  AlbSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: ALB publico HTTP/HTTPS
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - {IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: 0.0.0.0/0}
        - {IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: 0.0.0.0/0}
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-alb'}]
  AppSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Tareas Fargate de web, API y chat (solo desde el ALB)
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - {IpProtocol: tcp, FromPort: 3000, ToPort: 3001, SourceSecurityGroupId: !Ref AlbSg, Description: api 3000 y chat 3001}
        - {IpProtocol: tcp, FromPort: 80, ToPort: 80, SourceSecurityGroupId: !Ref AlbSg, Description: web}
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-app'}]
  IngestSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Ingesta nginx-rtmp (RTMP desde el NLB, HLS desde el ALB)
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - {IpProtocol: tcp, FromPort: 1935, ToPort: 1935, CidrIp: 0.0.0.0/0, Description: RTMP via NLB (conserva IP del cliente)}
        - {IpProtocol: tcp, FromPort: 8080, ToPort: 8080, SourceSecurityGroupId: !Ref AlbSg, Description: HLS via ALB}
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-ingest'}]
  WorkerSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Workers sin entrada (subtitulos)
      VpcId: !Ref Vpc
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-worker'}]
  RdsSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: PostgreSQL solo desde app e ingesta
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - {IpProtocol: tcp, FromPort: 5432, ToPort: 5432, SourceSecurityGroupId: !Ref AppSg}
        - {IpProtocol: tcp, FromPort: 5432, ToPort: 5432, SourceSecurityGroupId: !Ref IngestSg}
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-rds'}]
  RedisSg:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupDescription: Redis solo desde app
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - {IpProtocol: tcp, FromPort: 6379, ToPort: 6379, SourceSecurityGroupId: !Ref AppSg}
      Tags: [{Key: Name, Value: !Sub 'streaming-${Env}-sg-redis'}]

Outputs:
  VpcId: {Value: !Ref Vpc, Export: {Name: !Sub 'streaming-${Env}-VpcId'}}
  PublicSubnets: {Value: !Join [',', [!Ref PublicA, !Ref PublicB]], Export: {Name: !Sub 'streaming-${Env}-PublicSubnets'}}
  AppSubnets: {Value: !Join [',', [!Ref AppA, !Ref AppB]], Export: {Name: !Sub 'streaming-${Env}-AppSubnets'}}
  DataSubnets: {Value: !Join [',', [!Ref DataA, !Ref DataB]], Export: {Name: !Sub 'streaming-${Env}-DataSubnets'}}
  PublicSubnetA: {Value: !Ref PublicA, Export: {Name: !Sub 'streaming-${Env}-PublicSubnetA'}}
  PublicSubnetB: {Value: !Ref PublicB, Export: {Name: !Sub 'streaming-${Env}-PublicSubnetB'}}
  DataSubnetA: {Value: !Ref DataA, Export: {Name: !Sub 'streaming-${Env}-DataSubnetA'}}
  DataSubnetB: {Value: !Ref DataB, Export: {Name: !Sub 'streaming-${Env}-DataSubnetB'}}
  AlbSg: {Value: !Ref AlbSg, Export: {Name: !Sub 'streaming-${Env}-AlbSg'}}
  AppSg: {Value: !Ref AppSg, Export: {Name: !Sub 'streaming-${Env}-AppSg'}}
  IngestSg: {Value: !Ref IngestSg, Export: {Name: !Sub 'streaming-${Env}-IngestSg'}}
  WorkerSg: {Value: !Ref WorkerSg, Export: {Name: !Sub 'streaming-${Env}-WorkerSg'}}
  RdsSg: {Value: !Ref RdsSg, Export: {Name: !Sub 'streaming-${Env}-RdsSg'}}
  RedisSg: {Value: !Ref RedisSg, Export: {Name: !Sub 'streaming-${Env}-RedisSg'}}
  NatEnabled: {Value: !Ref EnableNat}
YAML_EOF
cat > "$WORK/02-data.yaml" <<'YAML_EOF'
AWSTemplateFormatVersion: '2010-09-09'
Description: >
  Streaming Educativo - Stack 2/3 DATOS. RDS PostgreSQL, ElastiCache Redis 7
  con TLS y AUTH, DynamoDB para el historial de chat y secretos en Secrets Manager.

Parameters:
  Env:
    Type: String
    Default: dev
    AllowedValues: [dev, prod]
  RdsMultiAz:
    Type: String
    Default: 'false'
    AllowedValues: ['true', 'false']
    Description: true = standby en otra AZ (funciona en el lab, cuesta el doble).
  RedisReplica:
    Type: String
    Default: 'false'
    AllowedValues: ['true', 'false']
    Description: true = primario + replica en otra AZ con failover automatico.
  DbName:
    Type: String
    Default: streaming

Conditions:
  UseRedisReplica: !Equals [!Ref RedisReplica, 'true']
  IsMultiAz: !Equals [!Ref RdsMultiAz, 'true']

Resources:
  # ---------- Secretos ----------
  DbSecret:
    Type: AWS::SecretsManager::Secret
    Properties:
      Name: !Sub 'streaming/${Env}/rds'
      Description: Credenciales de RDS PostgreSQL (host y puerto se agregan al crear la BD)
      GenerateSecretString:
        SecretStringTemplate: '{"username":"streaming_admin"}'
        GenerateStringKey: password
        PasswordLength: 24
        ExcludePunctuation: true
  RedisSecret:
    Type: AWS::SecretsManager::Secret
    Properties:
      Name: !Sub 'streaming/${Env}/redis'
      Description: Token AUTH de Redis
      GenerateSecretString:
        SecretStringTemplate: '{}'
        GenerateStringKey: token
        PasswordLength: 32
        ExcludePunctuation: true

  # ---------- RDS PostgreSQL ----------
  DbSubnetGroup:
    Type: AWS::RDS::DBSubnetGroup
    Properties:
      DBSubnetGroupDescription: Subredes privadas de datos
      SubnetIds:
        - Fn::ImportValue: !Sub 'streaming-${Env}-DataSubnetA'
        - Fn::ImportValue: !Sub 'streaming-${Env}-DataSubnetB'
  Db:
    Type: AWS::RDS::DBInstance
    DeletionPolicy: Delete
    UpdateReplacePolicy: Delete
    Properties:
      DBInstanceIdentifier: !Sub 'streaming-${Env}-db'
      Engine: postgres
      DBInstanceClass: db.t3.micro
      AllocatedStorage: '20'
      StorageType: gp2
      StorageEncrypted: true
      DBName: !Ref DbName
      MasterUsername: !Sub '{{resolve:secretsmanager:${DbSecret}:SecretString:username}}'
      MasterUserPassword: !Sub '{{resolve:secretsmanager:${DbSecret}:SecretString:password}}'
      DBSubnetGroupName: !Ref DbSubnetGroup
      VPCSecurityGroups:
        - Fn::ImportValue: !Sub 'streaming-${Env}-RdsSg'
      MultiAZ: !If [IsMultiAz, true, false]
      PubliclyAccessible: false
      BackupRetentionPeriod: 7
      PreferredBackupWindow: '08:00-09:00'
      PreferredMaintenanceWindow: 'sun:09:30-sun:10:30'
      MonitoringInterval: 0
      DeletionProtection: false
      AutoMinorVersionUpgrade: true
      Tags:
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}
  DbSecretAttach:
    Type: AWS::SecretsManager::SecretTargetAttachment
    Properties:
      SecretId: !Ref DbSecret
      TargetId: !Ref Db
      TargetType: AWS::RDS::DBInstance

  # ---------- ElastiCache Redis ----------
  RedisSubnetGroup:
    Type: AWS::ElastiCache::SubnetGroup
    Properties:
      Description: Subredes privadas de datos
      SubnetIds:
        - Fn::ImportValue: !Sub 'streaming-${Env}-DataSubnetA'
        - Fn::ImportValue: !Sub 'streaming-${Env}-DataSubnetB'
  RedisParams:
    Type: AWS::ElastiCache::ParameterGroup
    Properties:
      CacheParameterGroupFamily: redis7
      Description: volatile-lru segun el diseno
      Properties:
        maxmemory-policy: volatile-lru
  Redis:
    Type: AWS::ElastiCache::ReplicationGroup
    Properties:
      ReplicationGroupId: !Sub 'streaming-${Env}-redis'
      ReplicationGroupDescription: Cache, pub/sub de Socket.IO, historial reciente y contadores
      Engine: redis
      EngineVersion: '7.1'
      CacheNodeType: cache.t3.micro
      NumCacheClusters: !If [UseRedisReplica, 2, 1]
      AutomaticFailoverEnabled: !If [UseRedisReplica, true, false]
      MultiAZEnabled: !If [UseRedisReplica, true, false]
      CacheSubnetGroupName: !Ref RedisSubnetGroup
      CacheParameterGroupName: !Ref RedisParams
      SecurityGroupIds:
        - Fn::ImportValue: !Sub 'streaming-${Env}-RedisSg'
      TransitEncryptionEnabled: true
      AtRestEncryptionEnabled: true
      AuthToken: !Sub '{{resolve:secretsmanager:${RedisSecret}:SecretString:token}}'
      Tags:
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}

  # ---------- DynamoDB ----------
  ChatTable:
    Type: AWS::DynamoDB::Table
    Properties:
      TableName: !Sub 'streaming-${Env}-chat'
      BillingMode: PAY_PER_REQUEST
      AttributeDefinitions:
        - {AttributeName: classId, AttributeType: S}
        - {AttributeName: ts, AttributeType: N}
      KeySchema:
        - {AttributeName: classId, KeyType: HASH}
        - {AttributeName: ts, KeyType: RANGE}
      PointInTimeRecoverySpecification: {PointInTimeRecoveryEnabled: true}
      SSESpecification: {SSEEnabled: true}
      Tags:
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}

Outputs:
  DbEndpoint: {Value: !GetAtt Db.Endpoint.Address, Export: {Name: !Sub 'streaming-${Env}-DbEndpoint'}}
  DbPort: {Value: !GetAtt Db.Endpoint.Port}
  DbName: {Value: !Ref DbName}
  DbSecretArn: {Value: !Ref DbSecret, Export: {Name: !Sub 'streaming-${Env}-DbSecretArn'}}
  RedisEndpoint: {Value: !GetAtt Redis.PrimaryEndPoint.Address, Export: {Name: !Sub 'streaming-${Env}-RedisEndpoint'}}
  RedisPort: {Value: !GetAtt Redis.PrimaryEndPoint.Port}
  RedisSecretArn: {Value: !Ref RedisSecret, Export: {Name: !Sub 'streaming-${Env}-RedisSecretArn'}}
  ChatTableName: {Value: !Ref ChatTable, Export: {Name: !Sub 'streaming-${Env}-ChatTable'}}
YAML_EOF
cat > "$WORK/03-platform.yaml" <<'YAML_EOF'
AWSTemplateFormatVersion: '2010-09-09'
Description: >
  Streaming Educativo - Stack 3/3 PLATAFORMA. Bucket de medios, repos ECR,
  cluster ECS Fargate, ALB (web, API, chat, HLS), NLB (RTMP 1935), logs,
  SNS de alertas y Cognito. Las tareas Fargate se agregan en la parte 2.

Parameters:
  Env:
    Type: String
    Default: dev
    AllowedValues: [dev, prod]
  AlertEmail:
    Type: String
    Default: ''
    Description: Correo para alarmas (opcional; hay que confirmar la suscripcion).

Conditions:
  HasEmail: !Not [!Equals [!Ref AlertEmail, '']]

Resources:
  # ---------- S3 de medios: hls/, recordings/, vod/ ----------
  MediaBucket:
    Type: AWS::S3::Bucket
    DeletionPolicy: Delete
    Properties:
      BucketName: !Sub 'streaming-${Env}-media-${AWS::AccountId}'
      VersioningConfiguration: {Status: Enabled}
      BucketEncryption:
        ServerSideEncryptionConfiguration:
          - ServerSideEncryptionByDefault: {SSEAlgorithm: AES256}
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true
      NotificationConfiguration:
        EventBridgeConfiguration: {EventBridgeEnabled: true}
      CorsConfiguration:
        CorsRules:
          - AllowedMethods: [GET, HEAD]
            AllowedOrigins: ['*']
            AllowedHeaders: ['*']
            MaxAge: 3000
      LifecycleConfiguration:
        Rules:
          - Id: hls-vivo-temporal
            Status: Enabled
            Prefix: hls/
            ExpirationInDays: 1
            NoncurrentVersionExpiration: {NoncurrentDays: 1}
          - Id: vod-a-glacier
            Status: Enabled
            Prefix: vod/
            Transitions: [{StorageClass: GLACIER, TransitionInDays: 90}]
          - Id: versiones-viejas
            Status: Enabled
            NoncurrentVersionExpiration: {NoncurrentDays: 30}
      Tags:
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}

  # ---------- ECR ----------
  RepoWeb:
    Type: AWS::ECR::Repository
    Properties: {RepositoryName: !Sub 'streaming-${Env}/web', EmptyOnDelete: true, ImageScanningConfiguration: {ScanOnPush: true}}
  RepoApi:
    Type: AWS::ECR::Repository
    Properties: {RepositoryName: !Sub 'streaming-${Env}/api', EmptyOnDelete: true, ImageScanningConfiguration: {ScanOnPush: true}}
  RepoChat:
    Type: AWS::ECR::Repository
    Properties: {RepositoryName: !Sub 'streaming-${Env}/chat', EmptyOnDelete: true, ImageScanningConfiguration: {ScanOnPush: true}}
  RepoIngest:
    Type: AWS::ECR::Repository
    Properties: {RepositoryName: !Sub 'streaming-${Env}/ingest', EmptyOnDelete: true, ImageScanningConfiguration: {ScanOnPush: true}}
  RepoSubs:
    Type: AWS::ECR::Repository
    Properties: {RepositoryName: !Sub 'streaming-${Env}/subtitles', EmptyOnDelete: true, ImageScanningConfiguration: {ScanOnPush: true}}

  # ---------- ECS ----------
  Cluster:
    Type: AWS::ECS::Cluster
    Properties:
      ClusterName: !Sub 'streaming-${Env}'
      CapacityProviders: [FARGATE]
      DefaultCapacityProviderStrategy: [{CapacityProvider: FARGATE, Weight: 1}]
      Tags:
        - {Key: Project, Value: streaming-educativo}
        - {Key: Env, Value: !Ref Env}

  LogsWeb:
    Type: AWS::Logs::LogGroup
    Properties: {LogGroupName: !Sub '/streaming/${Env}/web', RetentionInDays: 30}
  LogsApi:
    Type: AWS::Logs::LogGroup
    Properties: {LogGroupName: !Sub '/streaming/${Env}/api', RetentionInDays: 30}
  LogsChat:
    Type: AWS::Logs::LogGroup
    Properties: {LogGroupName: !Sub '/streaming/${Env}/chat', RetentionInDays: 30}
  LogsIngest:
    Type: AWS::Logs::LogGroup
    Properties: {LogGroupName: !Sub '/streaming/${Env}/ingest', RetentionInDays: 30}
  LogsSubs:
    Type: AWS::Logs::LogGroup
    Properties: {LogGroupName: !Sub '/streaming/${Env}/subtitles', RetentionInDays: 30}

  # ---------- ALB: web, /api, /socket.io, /hls ----------
  Alb:
    Type: AWS::ElasticLoadBalancingV2::LoadBalancer
    Properties:
      Name: !Sub 'streaming-${Env}-alb'
      Type: application
      Scheme: internet-facing
      Subnets:
        - Fn::ImportValue: !Sub 'streaming-${Env}-PublicSubnetA'
        - Fn::ImportValue: !Sub 'streaming-${Env}-PublicSubnetB'
      SecurityGroups:
        - Fn::ImportValue: !Sub 'streaming-${Env}-AlbSg'
      LoadBalancerAttributes:
        - {Key: idle_timeout.timeout_seconds, Value: '3600'}
  TgWeb:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub 'streaming-${Env}-web'
      VpcId: {'Fn::ImportValue': !Sub 'streaming-${Env}-VpcId'}
      Protocol: HTTP
      Port: 80
      TargetType: ip
      HealthCheckPath: /
      TargetGroupAttributes: [{Key: deregistration_delay.timeout_seconds, Value: '15'}]
  TgApi:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub 'streaming-${Env}-api'
      VpcId: {'Fn::ImportValue': !Sub 'streaming-${Env}-VpcId'}
      Protocol: HTTP
      Port: 3000
      TargetType: ip
      HealthCheckPath: /api/health
      TargetGroupAttributes: [{Key: deregistration_delay.timeout_seconds, Value: '15'}]
  TgChat:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub 'streaming-${Env}-chat'
      VpcId: {'Fn::ImportValue': !Sub 'streaming-${Env}-VpcId'}
      Protocol: HTTP
      Port: 3001
      TargetType: ip
      HealthCheckPath: /health
      TargetGroupAttributes:
        - {Key: stickiness.enabled, Value: 'true'}
        - {Key: stickiness.type, Value: lb_cookie}
        - {Key: deregistration_delay.timeout_seconds, Value: '30'}
  TgHls:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub 'streaming-${Env}-hls'
      VpcId: {'Fn::ImportValue': !Sub 'streaming-${Env}-VpcId'}
      Protocol: HTTP
      Port: 8080
      TargetType: ip
      HealthCheckPath: /health
      TargetGroupAttributes: [{Key: deregistration_delay.timeout_seconds, Value: '15'}]
  HttpListener:
    Type: AWS::ElasticLoadBalancingV2::Listener
    Properties:
      LoadBalancerArn: !Ref Alb
      Protocol: HTTP
      Port: 80
      DefaultActions:
        - Type: fixed-response
          FixedResponseConfig:
            StatusCode: '200'
            ContentType: text/plain
            MessageBody: 'Streaming Educativo - base desplegada. Faltan los servicios (parte 2).'
  RuleApi:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !Ref HttpListener
      Priority: 10
      Conditions: [{Field: path-pattern, Values: ['/api/*']}]
      Actions: [{Type: forward, TargetGroupArn: !Ref TgApi}]
  RuleChat:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !Ref HttpListener
      Priority: 20
      Conditions: [{Field: path-pattern, Values: ['/socket.io/*']}]
      Actions: [{Type: forward, TargetGroupArn: !Ref TgChat}]
  RuleHls:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !Ref HttpListener
      Priority: 30
      Conditions: [{Field: path-pattern, Values: ['/hls/*']}]
      Actions: [{Type: forward, TargetGroupArn: !Ref TgHls}]

  # ---------- NLB: RTMP 1935 ----------
  Nlb:
    Type: AWS::ElasticLoadBalancingV2::LoadBalancer
    Properties:
      Name: !Sub 'streaming-${Env}-nlb'
      Type: network
      Scheme: internet-facing
      Subnets:
        - Fn::ImportValue: !Sub 'streaming-${Env}-PublicSubnetA'
        - Fn::ImportValue: !Sub 'streaming-${Env}-PublicSubnetB'
  TgRtmp:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub 'streaming-${Env}-rtmp'
      VpcId: {'Fn::ImportValue': !Sub 'streaming-${Env}-VpcId'}
      Protocol: TCP
      Port: 1935
      TargetType: ip
      HealthCheckProtocol: TCP
      TargetGroupAttributes: [{Key: deregistration_delay.timeout_seconds, Value: '10'}]
  RtmpListener:
    Type: AWS::ElasticLoadBalancingV2::Listener
    Properties:
      LoadBalancerArn: !Ref Nlb
      Protocol: TCP
      Port: 1935
      DefaultActions: [{Type: forward, TargetGroupArn: !Ref TgRtmp}]

  # ---------- Alertas ----------
  AlertsTopic:
    Type: AWS::SNS::Topic
    Properties:
      TopicName: !Sub 'streaming-${Env}-alertas'
  AlertsEmail:
    Type: AWS::SNS::Subscription
    Condition: HasEmail
    Properties: {TopicArn: !Ref AlertsTopic, Protocol: email, Endpoint: !Ref AlertEmail}
  ClassTopic:
    Type: AWS::SNS::Topic
    Properties:
      TopicName: !Sub 'streaming-${Env}-avisos-clase'

  # ---------- Cognito ----------
  UserPool:
    Type: AWS::Cognito::UserPool
    Properties:
      UserPoolName: !Sub 'streaming-${Env}-users'
      UsernameAttributes: [email]
      AutoVerifiedAttributes: [email]
      Policies:
        PasswordPolicy: {MinimumLength: 8, RequireLowercase: true, RequireNumbers: true, RequireUppercase: false, RequireSymbols: false}
      AdminCreateUserConfig: {AllowAdminCreateUserOnly: false}
      Schema:
        - {Name: email, AttributeDataType: String, Required: true, Mutable: true}
        - {Name: name, AttributeDataType: String, Required: false, Mutable: true}
  WebClient:
    Type: AWS::Cognito::UserPoolClient
    Properties:
      UserPoolId: !Ref UserPool
      ClientName: web
      GenerateSecret: false
      ExplicitAuthFlows: [ALLOW_USER_SRP_AUTH, ALLOW_USER_PASSWORD_AUTH, ALLOW_REFRESH_TOKEN_AUTH]
      AccessTokenValidity: 60
      IdTokenValidity: 60
      RefreshTokenValidity: 30
      TokenValidityUnits: {AccessToken: minutes, IdToken: minutes, RefreshToken: days}
      PreventUserExistenceErrors: ENABLED
  GroupProfesores:
    Type: AWS::Cognito::UserPoolGroup
    Properties: {UserPoolId: !Ref UserPool, GroupName: profesores, Precedence: 1}
  GroupAlumnos:
    Type: AWS::Cognito::UserPoolGroup
    Properties: {UserPoolId: !Ref UserPool, GroupName: alumnos, Precedence: 10}

Outputs:
  AlbDns: {Value: !GetAtt Alb.DNSName, Export: {Name: !Sub 'streaming-${Env}-AlbDns'}}
  AlbUrl: {Value: !Sub 'http://${Alb.DNSName}'}
  HttpListenerArn: {Value: !Ref HttpListener, Export: {Name: !Sub 'streaming-${Env}-HttpListener'}}
  NlbDns: {Value: !GetAtt Nlb.DNSName, Export: {Name: !Sub 'streaming-${Env}-NlbDns'}}
  RtmpUrl: {Value: !Sub 'rtmp://${Nlb.DNSName}:1935/live'}
  TgWeb: {Value: !Ref TgWeb, Export: {Name: !Sub 'streaming-${Env}-TgWeb'}}
  TgApi: {Value: !Ref TgApi, Export: {Name: !Sub 'streaming-${Env}-TgApi'}}
  TgChat: {Value: !Ref TgChat, Export: {Name: !Sub 'streaming-${Env}-TgChat'}}
  TgHls: {Value: !Ref TgHls, Export: {Name: !Sub 'streaming-${Env}-TgHls'}}
  TgRtmp: {Value: !Ref TgRtmp, Export: {Name: !Sub 'streaming-${Env}-TgRtmp'}}
  ClusterName: {Value: !Ref Cluster, Export: {Name: !Sub 'streaming-${Env}-Cluster'}}
  MediaBucket: {Value: !Ref MediaBucket, Export: {Name: !Sub 'streaming-${Env}-MediaBucket'}}
  EcrWeb: {Value: !GetAtt RepoWeb.RepositoryUri}
  EcrApi: {Value: !GetAtt RepoApi.RepositoryUri}
  EcrChat: {Value: !GetAtt RepoChat.RepositoryUri}
  EcrIngest: {Value: !GetAtt RepoIngest.RepositoryUri}
  EcrSubtitles: {Value: !GetAtt RepoSubs.RepositoryUri}
  AlertsTopicArn: {Value: !Ref AlertsTopic, Export: {Name: !Sub 'streaming-${Env}-AlertsTopic'}}
  ClassTopicArn: {Value: !Ref ClassTopic, Export: {Name: !Sub 'streaming-${Env}-ClassTopic'}}
  UserPoolId: {Value: !Ref UserPool, Export: {Name: !Sub 'streaming-${Env}-UserPoolId'}}
  UserPoolClientId: {Value: !Ref WebClient, Export: {Name: !Sub 'streaming-${Env}-UserPoolClientId'}}
YAML_EOF

case "${1:-}" in
  deploy)  cmd_deploy ;;
  status)  cmd_status ;;
  pause)   cmd_pause ;;
  resume)  cmd_resume ;;
  smoke)   cmd_smoke ;;
  destroy) cmd_destroy ;;
  *) sed -n '2,22p' "$0"; exit 1 ;;
esac
