#!/usr/bin/env bash
# Borra todo lo que creó probe-learner-lab.sh (prefijo probe-) en us-east-1/us-west-2.
export AWS_DEFAULT_REGION=us-east-1 AWS_PAGER=""
q(){ "$@" 2>/dev/null; }
echo "== RDS =="
for db in $(q aws rds describe-db-instances --query 'DBInstances[?starts_with(DBInstanceIdentifier,`probe-`)].DBInstanceIdentifier' --output text); do
  echo "  $db"; q aws rds delete-db-instance --db-instance-identifier "$db" --skip-final-snapshot --delete-automated-backups >/dev/null; done
echo "== ElastiCache =="
for rg in $(q aws elasticache describe-replication-groups --query 'ReplicationGroups[?starts_with(ReplicationGroupId,`probe-`)].ReplicationGroupId' --output text); do
  echo "  $rg"; q aws elasticache delete-replication-group --replication-group-id "$rg" >/dev/null; done
for c in $(q aws elasticache describe-cache-clusters --query 'CacheClusters[?starts_with(CacheClusterId,`probe-`) && ReplicationGroupId==null].CacheClusterId' --output text); do
  echo "  $c"; q aws elasticache delete-cache-cluster --cache-cluster-id "$c" >/dev/null; done
echo "== Load balancers y target groups =="
for lb in $(q aws elbv2 describe-load-balancers --query 'LoadBalancers[?starts_with(LoadBalancerName,`probe-`)].LoadBalancerArn' --output text); do
  echo "  $lb"; q aws elbv2 delete-load-balancer --load-balancer-arn "$lb"; done
sleep 20
for tg in $(q aws elbv2 describe-target-groups --query 'TargetGroups[?starts_with(TargetGroupName,`probe-`)].TargetGroupArn' --output text); do
  q aws elbv2 delete-target-group --target-group-arn "$tg"; done
echo "== NAT y Elastic IPs sin asociar =="
for n in $(q aws ec2 describe-nat-gateways --filter Name=state,Values=available,pending --query 'NatGateways[].NatGatewayId' --output text); do
  echo "  NAT $n"; q aws ec2 delete-nat-gateway --nat-gateway-id "$n" >/dev/null; done
for e in $(q aws ec2 describe-addresses --query 'Addresses[?AssociationId==null].AllocationId' --output text); do
  echo "  EIP $e"; q aws ec2 release-address --allocation-id "$e"; done
echo "== ECS =="
for td in $(q aws ecs list-task-definitions --status ACTIVE --query 'taskDefinitionArns' --output text | tr '\t' '\n' | grep ':task-definition/probe-'); do
  q aws ecs deregister-task-definition --task-definition "$td" >/dev/null; done
for c in $(q aws ecs list-clusters --query 'clusterArns' --output text | tr '\t' '\n' | grep '/probe-'); do
  echo "  $c"; q aws ecs delete-cluster --cluster "$c" >/dev/null; done
echo "== VPC de prueba 10.99.0.0/16 =="
for v in $(q aws ec2 describe-vpcs --filters Name=cidr,Values=10.99.0.0/16 --query 'Vpcs[].VpcId' --output text); do
  for ep in $(q aws ec2 describe-vpc-endpoints --filters Name=vpc-id,Values="$v" --query 'VpcEndpoints[].VpcEndpointId' --output text); do
    q aws ec2 delete-vpc-endpoints --vpc-endpoint-ids "$ep" >/dev/null; done
  sleep 15; echo "  $v"; q aws ec2 delete-vpc --vpc-id "$v"; done
echo "== S3 =="
for b in $(q aws s3api list-buckets --query 'Buckets[?starts_with(Name,`probe-`)].Name' --output text); do
  echo "  $b"; r=us-east-1; [[ "$b" == *-w2 ]] && r=us-west-2
  q aws s3api delete-objects --bucket "$b" --region $r --delete "$(aws s3api list-object-versions --bucket "$b" --region $r --query '{Objects: Versions[].{Key:Key,VersionId:VersionId}}' --output json 2>/dev/null)" >/dev/null
  q aws s3 rb "s3://$b" --force --region $r >/dev/null; done
echo "== Resto =="
for t in $(q aws dynamodb list-tables --query 'TableNames[?starts_with(@,`probe-`)]' --output text); do q aws dynamodb delete-table --table-name "$t" >/dev/null; echo "  dynamo $t"; done
for t in $(q aws sns list-topics --query 'Topics[].TopicArn' --output text | tr '\t' '\n' | grep ':probe-'); do q aws sns delete-topic --topic-arn "$t"; echo "  sns $t"; done
for s in $(q aws secretsmanager list-secrets --query 'SecretList[?starts_with(Name,`probe-`)].Name' --output text); do q aws secretsmanager delete-secret --secret-id "$s" --force-delete-without-recovery >/dev/null; echo "  secret $s"; done
for r in $(q aws ecr describe-repositories --query 'repositories[?starts_with(repositoryName,`probe-`)].repositoryName' --output text); do q aws ecr delete-repository --repository-name "$r" --force >/dev/null; echo "  ecr $r"; done
for g in $(q aws logs describe-log-groups --log-group-name-prefix /probe/ --query 'logGroups[].logGroupName' --output text); do q aws logs delete-log-group --log-group-name "$g"; echo "  logs $g"; done
for g in $(q aws logs describe-log-groups --log-group-name-prefix /aws/lambda/probe- --query 'logGroups[].logGroupName' --output text); do q aws logs delete-log-group --log-group-name "$g"; done
for d in $(q aws cloudwatch list-dashboards --dashboard-name-prefix probe- --query 'DashboardEntries[].DashboardName' --output text); do q aws cloudwatch delete-dashboards --dashboard-names "$d"; echo "  dashboard $d"; done
for r in $(q aws events list-rules --name-prefix probe- --query 'Rules[].Name' --output text); do q aws events delete-rule --name "$r"; echo "  rule $r"; done
for f in $(q aws lambda list-functions --query 'Functions[?starts_with(FunctionName,`probe-`)].FunctionName' --output text); do q aws lambda delete-function --function-name "$f"; echo "  lambda $f"; done
for p in $(q aws cognito-idp list-user-pools --max-results 60 --query 'UserPools[?starts_with(Name,`probe-`)].Id' --output text); do
  d=$(q aws cognito-idp describe-user-pool --user-pool-id "$p" --query UserPool.Domain --output text)
  [[ -n "$d" && "$d" != None ]] && q aws cognito-idp delete-user-pool-domain --user-pool-id "$p" --domain "$d"
  q aws cognito-idp delete-user-pool --user-pool-id "$p"; echo "  cognito $p"; done
echo "== Listo. RDS y ElastiCache tardan ~10 min en desaparecer (ya no cobran tiempo de cómputo después de borrarse). =="
