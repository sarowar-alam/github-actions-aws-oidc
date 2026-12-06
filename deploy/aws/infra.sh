#!/usr/bin/env bash
# Creates or deletes the BMI tracker stack. Both actions are idempotent; resources are found by tags.
set -Eeuo pipefail

ACTION="${1:-}"
case "$ACTION" in create | delete) ;; *) echo "usage: $0 create|delete" >&2; exit 2 ;; esac

export AWS_DEFAULT_REGION="${AWS_REGION:-ap-south-1}"
export AWS_PAGER=""
REGION="$AWS_DEFAULT_REGION"

PROJECT="bmi-tracker"
MANAGED_BY="github-actions"
INSTANCE_TYPE="t3.small"
INSTANCE_PROFILE="batch15-SSM-role" # pre-existing, never created or deleted here
AMI_PARAM="/aws/service/canonical/ubuntu/server/24.04/stable/current/amd64/hvm/ebs-gp3/ami-id"
DB_PASSWORD_PARAM="/$PROJECT/db-password"

VPC_CIDR="10.20.0.0/16"
PUB1_CIDR="10.20.0.0/24"; AZ1="${REGION}a"
PUB2_CIDR="10.20.1.0/24"; AZ2="${REGION}b"
PRIV_CIDR="10.20.2.0/24"
FRONTEND_IP="10.20.2.10"
BACKEND_IP="10.20.2.11"
DB_IP="10.20.2.12"

REPO_URL="${REPO_URL:-https://github.com/sarowar-alam/github-actions-aws-oidc.git}"
GIT_SHA="${GITHUB_SHA:-$(git rev-parse HEAD)}"

OWN=("Name=tag:Project,Values=$PROJECT" "Name=tag:ManagedBy,Values=$MANAGED_BY")

log() { echo "[$(date -u +%H:%M:%S)] $*" >&2; }
trap 'log "ERROR: line $LINENO: $BASH_COMMAND"' ERR

none() { sed 's/^None$//'; }
quiet() { "$@" > /dev/null; }
try_text() { "$@" 2> /dev/null | none || true; }

tag_spec() { # <resource-type> <name> [Key=Value]
  local extra=""
  [[ -n "${3:-}" ]] && extra=",{Key=${3%%=*},Value=${3#*=}}"
  echo "ResourceType=$1,Tags=[{Key=Project,Value=$PROJECT},{Key=ManagedBy,Value=$MANAGED_BY},{Key=Name,Value=$PROJECT-$2}$extra]"
}

retry() { # <attempts> <sleep-seconds> <command...>
  local n=$1 s=$2 i out=""
  shift 2
  for ((i = 1; i <= n; i++)); do
    if out=$("$@" 2>&1); then return 0; fi
    log "  waiting ($i/$n): ${out##*$'\n'}"
    sleep "$s"
  done
  log "$out"
  return 1
}

# ---------------------------------------------------------------- lookups

find_vpc() { aws ec2 describe-vpcs --filters "${OWN[@]}" --query 'Vpcs[0].VpcId' --output text | none; }

find_alb() { try_text aws elbv2 describe-load-balancers --names "$PROJECT-alb" --query 'LoadBalancers[0].LoadBalancerArn' --output text; }

find_tg() { try_text aws elbv2 describe-target-groups --names "$PROJECT-tg" --query 'TargetGroups[0].TargetGroupArn' --output text; }

elb_owned() { # same-named ELB resources not created by this pipeline are left alone
  local v
  v=$(aws elbv2 describe-tags --resource-arns "$1" --query "TagDescriptions[0].Tags[?Key=='ManagedBy'].Value | [0]" --output text)
  [[ "$v" == "$MANAGED_BY" ]]
}

# ---------------------------------------------------------------- create helpers

ensure_vpc() {
  local id
  id=$(find_vpc)
  if [[ -z "$id" ]]; then
    log "creating VPC"
    id=$(aws ec2 create-vpc --cidr-block "$VPC_CIDR" --tag-specifications "$(tag_spec vpc vpc)" --query Vpc.VpcId --output text)
    aws ec2 wait vpc-available --vpc-ids "$id"
  fi
  quiet aws ec2 modify-vpc-attribute --vpc-id "$id" --enable-dns-support
  quiet aws ec2 modify-vpc-attribute --vpc-id "$id" --enable-dns-hostnames
  echo "$id"
}

ensure_subnet() { # <name> <cidr> <az>
  local id
  id=$(aws ec2 describe-subnets --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$PROJECT-$1" --query 'Subnets[0].SubnetId' --output text | none)
  if [[ -z "$id" ]]; then
    log "creating subnet $1"
    id=$(aws ec2 create-subnet --vpc-id "$VPC" --cidr-block "$2" --availability-zone "$3" --tag-specifications "$(tag_spec subnet "$1")" --query Subnet.SubnetId --output text)
  fi
  echo "$id"
}

ensure_igw() {
  local id attached
  id=$(aws ec2 describe-internet-gateways --filters "${OWN[@]}" --query 'InternetGateways[0].InternetGatewayId' --output text | none)
  if [[ -z "$id" ]]; then
    log "creating internet gateway"
    id=$(aws ec2 create-internet-gateway --tag-specifications "$(tag_spec internet-gateway igw)" --query InternetGateway.InternetGatewayId --output text)
  fi
  attached=$(aws ec2 describe-internet-gateways --internet-gateway-ids "$id" --query 'InternetGateways[0].Attachments[0].VpcId' --output text | none)
  if [[ -z "$attached" ]]; then
    quiet aws ec2 attach-internet-gateway --internet-gateway-id "$id" --vpc-id "$VPC"
  fi
  echo "$id"
}

ensure_eip() {
  local id
  id=$(aws ec2 describe-addresses --filters "${OWN[@]}" --query 'Addresses[0].AllocationId' --output text | none)
  if [[ -z "$id" ]]; then
    log "allocating Elastic IP for the NAT gateway"
    id=$(aws ec2 allocate-address --domain vpc --tag-specifications "$(tag_spec elastic-ip nat-eip)" --query AllocationId --output text)
  fi
  echo "$id"
}

ensure_nat() {
  local id
  id=$(aws ec2 describe-nat-gateways --filter "Name=vpc-id,Values=$VPC" "${OWN[@]}" "Name=state,Values=pending,available" --query 'NatGateways[0].NatGatewayId' --output text | none)
  if [[ -z "$id" ]]; then
    log "creating NAT gateway"
    id=$(aws ec2 create-nat-gateway --subnet-id "$PUB1" --allocation-id "$EIP" --tag-specifications "$(tag_spec natgateway nat)" --query NatGateway.NatGatewayId --output text)
  fi
  aws ec2 wait nat-gateway-available --nat-gateway-ids "$id"
  echo "$id"
}

ensure_rt() { # <name>
  local id
  id=$(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$VPC" "Name=tag:Name,Values=$PROJECT-$1" --query 'RouteTables[0].RouteTableId' --output text | none)
  if [[ -z "$id" ]]; then
    log "creating route table $1"
    id=$(aws ec2 create-route-table --vpc-id "$VPC" --tag-specifications "$(tag_spec route-table "$1")" --query RouteTable.RouteTableId --output text)
  fi
  echo "$id"
}

set_default_route() { # <route-table> <--gateway-id|--nat-gateway-id> <id>
  quiet aws ec2 create-route --route-table-id "$1" --destination-cidr-block 0.0.0.0/0 "$2" "$3" 2> /dev/null \
    || quiet aws ec2 replace-route --route-table-id "$1" --destination-cidr-block 0.0.0.0/0 "$2" "$3"
}

associate_rt() { # <route-table> <subnet>
  local assoc
  assoc=$(aws ec2 describe-route-tables --route-table-ids "$1" --query "RouteTables[0].Associations[?SubnetId=='$2'].RouteTableAssociationId | [0]" --output text | none)
  [[ -n "$assoc" ]] || quiet aws ec2 associate-route-table --route-table-id "$1" --subnet-id "$2"
}

ensure_sg() { # <name> <description>
  local id
  id=$(aws ec2 describe-security-groups --filters "Name=vpc-id,Values=$VPC" "Name=group-name,Values=$PROJECT-$1" --query 'SecurityGroups[0].GroupId' --output text | none)
  if [[ -z "$id" ]]; then
    log "creating security group $1"
    id=$(aws ec2 create-security-group --group-name "$PROJECT-$1" --description "$2" --vpc-id "$VPC" --tag-specifications "$(tag_spec security-group "$1")" --query GroupId --output text)
  fi
  echo "$id"
}

allow() { # authorize-security-group-ingress args; an existing rule is not an error
  local out
  if ! out=$(aws ec2 authorize-security-group-ingress "$@" 2>&1); then
    [[ "$out" == *InvalidPermission.Duplicate* ]] || { log "$out"; return 1; }
  fi
}

ensure_db_password() {
  if aws ssm get-parameter --name "$DB_PASSWORD_PARAM" > /dev/null 2>&1; then return 0; fi
  log "creating DB password parameter $DB_PASSWORD_PARAM"
  quiet aws ssm put-parameter --name "$DB_PASSWORD_PARAM" --type SecureString \
    --value "$(openssl rand -hex 24)" \
    --tags "Key=Project,Value=$PROJECT" "Key=ManagedBy,Value=$MANAGED_BY"
}

ensure_instance() { # <role> <private-ip>
  local role=$1 ip=$2 id
  id=$(aws ec2 describe-instances --filters "${OWN[@]}" "Name=vpc-id,Values=$VPC" "Name=tag:Role,Values=$role" \
    "Name=instance-state-name,Values=pending,running,stopping,stopped" \
    --query 'Reservations[].Instances[].InstanceId | [0]' --output text | none)
  if [[ -z "$id" ]]; then
    log "launching $role instance ($ip)"
    id=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$INSTANCE_TYPE" \
      --subnet-id "$PRIV" --private-ip-address "$ip" --security-group-ids "$EC2_SG" \
      --iam-instance-profile "Name=$INSTANCE_PROFILE" \
      --metadata-options HttpTokens=required,HttpEndpoint=enabled \
      --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=20,VolumeType=gp3,Encrypted=true,DeleteOnTermination=true}" \
      --tag-specifications "$(tag_spec instance "$role" "Role=$role")" "$(tag_spec volume "$role")" \
      --query 'Instances[0].InstanceId' --output text)
  else
    aws ec2 start-instances --instance-ids "$id" > /dev/null 2>&1 || true
  fi
  echo "$id"
}

ensure_tg() {
  local arn
  arn=$(find_tg)
  if [[ -z "$arn" ]]; then
    log "creating target group"
    arn=$(aws elbv2 create-target-group --name "$PROJECT-tg" --protocol HTTP --port 80 --vpc-id "$VPC" \
      --target-type instance --health-check-protocol HTTP --health-check-path / \
      --health-check-interval-seconds 15 --healthy-threshold-count 2 --unhealthy-threshold-count 3 \
      --tags "Key=Project,Value=$PROJECT" "Key=ManagedBy,Value=$MANAGED_BY" "Key=Name,Value=$PROJECT-tg" \
      --query 'TargetGroups[0].TargetGroupArn' --output text)
  elif ! elb_owned "$arn"; then
    log "target group $PROJECT-tg exists but was not created by this pipeline"
    return 1
  fi
  echo "$arn"
}

ensure_alb() {
  local arn
  arn=$(find_alb)
  if [[ -z "$arn" ]]; then
    log "creating application load balancer"
    arn=$(aws elbv2 create-load-balancer --name "$PROJECT-alb" --type application --scheme internet-facing \
      --subnets "$PUB1" "$PUB2" --security-groups "$ALB_SG" \
      --tags "Key=Project,Value=$PROJECT" "Key=ManagedBy,Value=$MANAGED_BY" "Key=Name,Value=$PROJECT-alb" \
      --query 'LoadBalancers[0].LoadBalancerArn' --output text)
  elif ! elb_owned "$arn"; then
    log "load balancer $PROJECT-alb exists but was not created by this pipeline"
    return 1
  fi
  aws elbv2 wait load-balancer-available --load-balancer-arns "$arn"
  quiet aws elbv2 modify-load-balancer-attributes --load-balancer-arn "$arn" \
    --attributes Key=routing.http.drop_invalid_header_fields.enabled,Value=true
  echo "$arn"
}

ensure_listener() {
  local l
  l=$(aws elbv2 describe-listeners --load-balancer-arn "$ALB_ARN" --query "Listeners[?Port==\`80\`].ListenerArn | [0]" --output text | none)
  if [[ -z "$l" ]]; then
    log "creating HTTP:80 listener"
    quiet aws elbv2 create-listener --load-balancer-arn "$ALB_ARN" --protocol HTTP --port 80 \
      --default-actions "Type=forward,TargetGroupArn=$TG_ARN"
  fi
}

# ---------------------------------------------------------------- deployment over SSM

wait_ssm_online() {
  local want=$# online i
  for ((i = 1; i <= 60; i++)); do
    online=$(aws ssm describe-instance-information \
      --filters "Key=InstanceIds,Values=$(IFS=,; echo "$*")" \
      --query "length(InstanceInformationList[?PingStatus=='Online'])" --output text)
    [[ "$online" == "$want" ]] && return 0
    log "  waiting for SSM agents ($online/$want online)"
    sleep 10
  done
  log "instances did not register with SSM in time"
  return 1
}

run_remote() { # <role> <instance-id>
  local role=$1 id=$2 script params cmd status i
  script=$(
    cat << EOF
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive AWS_REGION=$REGION PROJECT=$PROJECT VPC_CIDR=$VPC_CIDR DB_HOST=$DB_IP BACKEND_HOST=$BACKEND_IP ALB_DNS=$ALB_DNS
cloud-init status --wait > /dev/null 2>&1 || true
command -v git > /dev/null || { apt-get -o DPkg::Lock::Timeout=300 update -qq; apt-get -o DPkg::Lock::Timeout=300 install -y -qq git; }
rm -rf /opt/bmi-src
git clone --quiet $REPO_URL /opt/bmi-src
git -C /opt/bmi-src checkout --quiet $GIT_SHA
bash /opt/bmi-src/deploy/scripts/$role.sh
EOF
  )
  params=$(jq -n --arg c "echo $(printf '%s' "$script" | base64 -w0) | base64 -d | bash" '{commands: [$c], executionTimeout: ["1800"]}')
  log "deploying $role on $id"
  cmd=$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --comment "$PROJECT $role deploy" --parameters "$params" --query Command.CommandId --output text)
  for ((i = 1; i <= 200; i++)); do
    sleep 10
    status=$(aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" --query Status --output text 2> /dev/null || echo Pending)
    case "$status" in
      Success)
        log "$role deploy finished"
        return 0
        ;;
      Failed | Cancelled | TimedOut | Cancelling)
        log "$role deploy $status"
        aws ssm get-command-invocation --command-id "$cmd" --instance-id "$id" \
          --query '[StandardOutputContent, StandardErrorContent]' --output text >&2 || true
        return 1
        ;;
    esac
  done
  log "$role deploy did not finish in time"
  return 1
}

wait_target_healthy() {
  local i state
  for ((i = 1; i <= 40; i++)); do
    state=$(aws elbv2 describe-target-health --target-group-arn "$TG_ARN" --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text | none)
    log "  target health: ${state:-unknown}"
    [[ "$state" == "healthy" ]] && return 0
    sleep 15
  done
  return 1
}

smoke_test() {
  local i
  for ((i = 1; i <= 30; i++)); do
    if curl -fsS -m 10 -o /dev/null "http://$ALB_DNS/" && curl -fsS -m 10 -o /dev/null "http://$ALB_DNS/api/measurements"; then
      return 0
    fi
    sleep 10
  done
  return 1
}

# ---------------------------------------------------------------- actions

create() {
  [[ "$GIT_SHA" =~ ^[0-9a-f]{40}$ ]] || { log "GIT_SHA must be a full commit SHA"; return 1; }
  [[ "$REPO_URL" =~ ^https://github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+\.git$ ]] || { log "invalid REPO_URL"; return 1; }
  quiet aws iam get-instance-profile --instance-profile-name "$INSTANCE_PROFILE"

  VPC=$(ensure_vpc); log "VPC $VPC"
  PUB1=$(ensure_subnet public-1 "$PUB1_CIDR" "$AZ1")
  PUB2=$(ensure_subnet public-2 "$PUB2_CIDR" "$AZ2")
  PRIV=$(ensure_subnet private-1 "$PRIV_CIDR" "$AZ1")
  IGW=$(ensure_igw)
  EIP=$(ensure_eip)
  NAT=$(ensure_nat); log "NAT gateway $NAT"

  local pub_rt priv_rt
  pub_rt=$(ensure_rt public)
  set_default_route "$pub_rt" --gateway-id "$IGW"
  associate_rt "$pub_rt" "$PUB1"
  associate_rt "$pub_rt" "$PUB2"
  priv_rt=$(ensure_rt private)
  set_default_route "$priv_rt" --nat-gateway-id "$NAT"
  associate_rt "$priv_rt" "$PRIV"

  ALB_SG=$(ensure_sg alb "ALB: HTTP from the internet")
  EC2_SG=$(ensure_sg app "App tiers: intra-group traffic and HTTP from the ALB")
  allow --group-id "$ALB_SG" --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,IpRanges=[{CidrIp=0.0.0.0/0,Description=HTTP-from-internet}]"
  allow --group-id "$EC2_SG" --ip-permissions "IpProtocol=-1,UserIdGroupPairs=[{GroupId=$EC2_SG,Description=intra-group}]"
  allow --group-id "$EC2_SG" --ip-permissions "IpProtocol=tcp,FromPort=80,ToPort=80,UserIdGroupPairs=[{GroupId=$ALB_SG,Description=HTTP-from-ALB}]"

  ensure_db_password
  AMI=$(aws ssm get-parameter --name "$AMI_PARAM" --query Parameter.Value --output text)
  log "AMI $AMI"
  DB_ID=$(ensure_instance db "$DB_IP")
  BACKEND_ID=$(ensure_instance backend "$BACKEND_IP")
  FRONTEND_ID=$(ensure_instance frontend "$FRONTEND_IP")
  aws ec2 wait instance-running --instance-ids "$DB_ID" "$BACKEND_ID" "$FRONTEND_ID"

  TG_ARN=$(ensure_tg)
  quiet aws elbv2 register-targets --target-group-arn "$TG_ARN" --targets "Id=$FRONTEND_ID"
  ALB_ARN=$(ensure_alb)
  ensure_listener
  ALB_DNS=$(aws elbv2 describe-load-balancers --load-balancer-arns "$ALB_ARN" --query 'LoadBalancers[0].DNSName' --output text)

  wait_ssm_online "$DB_ID" "$BACKEND_ID" "$FRONTEND_ID"
  run_remote db "$DB_ID"
  run_remote backend "$BACKEND_ID"
  run_remote frontend "$FRONTEND_ID"

  wait_target_healthy || { log "target did not become healthy"; return 1; }
  smoke_test || { log "site did not answer through the ALB"; return 1; }

  log "READY: http://$ALB_DNS"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then echo "alb_url=http://$ALB_DNS" >> "$GITHUB_OUTPUT"; fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    {
      echo "### BMI tracker is up"
      echo "URL: http://$ALB_DNS"
      echo
      echo "| Tier | Instance | Private IP |"
      echo "|---|---|---|"
      echo "| frontend | $FRONTEND_ID | $FRONTEND_IP |"
      echo "| backend | $BACKEND_ID | $BACKEND_IP |"
      echo "| db | $DB_ID | $DB_IP |"
    } >> "$GITHUB_STEP_SUMMARY"
  fi
}

# ---------------------------------------------------------------- delete helpers

delete_elb() {
  local alb tg
  alb=$(find_alb)
  if [[ -n "$alb" ]]; then
    if elb_owned "$alb"; then
      log "deleting load balancer"
      quiet aws elbv2 delete-load-balancer --load-balancer-arn "$alb"
      aws elbv2 wait load-balancers-deleted --load-balancer-arns "$alb"
    else
      log "skipping $PROJECT-alb: not created by this pipeline"
    fi
  fi
  tg=$(find_tg)
  if [[ -n "$tg" ]]; then
    if elb_owned "$tg"; then
      log "deleting target group"
      retry 20 15 aws elbv2 delete-target-group --target-group-arn "$tg"
    else
      log "skipping $PROJECT-tg: not created by this pipeline"
    fi
  fi
}

delete_instances() {
  local ids
  ids=$(aws ec2 describe-instances --filters "${OWN[@]}" "Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down" \
    --query 'Reservations[].Instances[].InstanceId' --output text | none)
  if [[ -n "$ids" ]]; then
    log "terminating instances: $ids"
    # shellcheck disable=SC2086
    quiet aws ec2 terminate-instances --instance-ids $ids
    # shellcheck disable=SC2086
    aws ec2 wait instance-terminated --instance-ids $ids
  fi
}

delete_nat() {
  local ids i left
  ids=$(aws ec2 describe-nat-gateways --filter "${OWN[@]}" "Name=state,Values=pending,available" --query 'NatGateways[].NatGatewayId' --output text | none)
  for i in $ids; do
    log "deleting NAT gateway $i"
    quiet aws ec2 delete-nat-gateway --nat-gateway-id "$i"
  done
  for ((i = 1; i <= 60; i++)); do
    left=$(aws ec2 describe-nat-gateways --filter "${OWN[@]}" "Name=state,Values=pending,available,deleting" --query 'length(NatGateways)' --output text)
    [[ "$left" == "0" ]] && return 0
    log "  waiting for NAT gateway deletion"
    sleep 10
  done
  return 1
}

delete_eips() {
  local a
  for a in $(aws ec2 describe-addresses --filters "${OWN[@]}" --query 'Addresses[].AllocationId' --output text | none); do
    log "releasing Elastic IP $a"
    retry 12 10 aws ec2 release-address --allocation-id "$a"
  done
}

delete_route_tables() {
  local vpc=$1 rt assoc
  for rt in $(aws ec2 describe-route-tables --filters "Name=vpc-id,Values=$vpc" "${OWN[@]}" --query 'RouteTables[].RouteTableId' --output text | none); do
    for assoc in $(aws ec2 describe-route-tables --route-table-ids "$rt" --query 'RouteTables[0].Associations[?Main==`false`].RouteTableAssociationId' --output text | none); do
      quiet aws ec2 disassociate-route-table --association-id "$assoc"
    done
    log "deleting route table $rt"
    quiet aws ec2 delete-route-table --route-table-id "$rt"
  done
}

delete_security_groups() {
  local sgs sg rules
  sgs=$(aws ec2 describe-security-groups --filters "${OWN[@]}" --query 'SecurityGroups[].GroupId' --output text | none)
  for sg in $sgs; do # rules reference each other, so drop them before deleting
    rules=$(aws ec2 describe-security-groups --group-ids "$sg" --query 'SecurityGroups[0].IpPermissions' --output json)
    if [[ "$rules" != "[]" ]]; then
      quiet aws ec2 revoke-security-group-ingress --group-id "$sg" --ip-permissions "$rules"
    fi
  done
  for sg in $sgs; do
    log "deleting security group $sg"
    retry 40 15 aws ec2 delete-security-group --group-id "$sg" # ALB network interfaces release slowly
  done
}

delete_igw() {
  local i vpc
  for i in $(aws ec2 describe-internet-gateways --filters "${OWN[@]}" --query 'InternetGateways[].InternetGatewayId' --output text | none); do
    for vpc in $(aws ec2 describe-internet-gateways --internet-gateway-ids "$i" --query 'InternetGateways[0].Attachments[].VpcId' --output text | none); do
      retry 20 15 aws ec2 detach-internet-gateway --internet-gateway-id "$i" --vpc-id "$vpc"
    done
    log "deleting internet gateway $i"
    quiet aws ec2 delete-internet-gateway --internet-gateway-id "$i"
  done
}

delete_subnets() {
  local s
  for s in $(aws ec2 describe-subnets --filters "${OWN[@]}" --query 'Subnets[].SubnetId' --output text | none); do
    log "deleting subnet $s"
    retry 20 15 aws ec2 delete-subnet --subnet-id "$s"
  done
}

delete_volumes() {
  local v
  for v in $(aws ec2 describe-volumes --filters "${OWN[@]}" "Name=status,Values=available" --query 'Volumes[].VolumeId' --output text | none); do
    log "deleting leftover volume $v"
    quiet aws ec2 delete-volume --volume-id "$v"
  done
}

verify_clean() { # direct describe calls; the tagging API lags and still lists terminated resources
  local left=0 name n alb tg
  while IFS='|' read -r name n; do
    if [[ "$n" != "0" ]]; then
      log "LEFTOVER: $name x$n"
      left=1
    fi
  done < <(
    echo "instances|$(aws ec2 describe-instances --filters "${OWN[@]}" 'Name=instance-state-name,Values=pending,running,stopping,stopped,shutting-down' --query 'length(Reservations[].Instances[])' --output text)"
    echo "volumes|$(aws ec2 describe-volumes --filters "${OWN[@]}" --query 'length(Volumes)' --output text)"
    echo "nat gateways|$(aws ec2 describe-nat-gateways --filter "${OWN[@]}" 'Name=state,Values=pending,available,deleting' --query 'length(NatGateways)' --output text)"
    echo "elastic IPs|$(aws ec2 describe-addresses --filters "${OWN[@]}" --query 'length(Addresses)' --output text)"
    echo "security groups|$(aws ec2 describe-security-groups --filters "${OWN[@]}" --query 'length(SecurityGroups)' --output text)"
    echo "internet gateways|$(aws ec2 describe-internet-gateways --filters "${OWN[@]}" --query 'length(InternetGateways)' --output text)"
    echo "route tables|$(aws ec2 describe-route-tables --filters "${OWN[@]}" --query 'length(RouteTables)' --output text)"
    echo "subnets|$(aws ec2 describe-subnets --filters "${OWN[@]}" --query 'length(Subnets)' --output text)"
    echo "VPCs|$(aws ec2 describe-vpcs --filters "${OWN[@]}" --query 'length(Vpcs)' --output text)"
    echo "DB password parameter|$(aws ssm describe-parameters --parameter-filters "Key=Name,Values=$DB_PASSWORD_PARAM" --query 'length(Parameters)' --output text)"
  )
  alb=$(find_alb)
  if [[ -n "$alb" ]] && elb_owned "$alb"; then log "LEFTOVER: load balancer"; left=1; fi
  tg=$(find_tg)
  if [[ -n "$tg" ]] && elb_owned "$tg"; then log "LEFTOVER: target group"; left=1; fi
  return $left
}

delete_all() {
  local vpc
  vpc=$(find_vpc)
  delete_elb
  delete_instances
  delete_nat
  delete_eips
  delete_route_tables "${vpc:-none}"
  delete_security_groups
  delete_igw
  delete_subnets
  if [[ -n "$vpc" ]]; then
    log "deleting VPC $vpc"
    retry 20 15 aws ec2 delete-vpc --vpc-id "$vpc"
  fi
  delete_volumes
  aws ssm delete-parameter --name "$DB_PASSWORD_PARAM" > /dev/null 2>&1 || true

  verify_clean || { log "delete finished with leftovers, re-run delete"; return 1; }
  log "DELETED: nothing tagged $PROJECT remains"
}

case "$ACTION" in
  create) create ;;
  delete) delete_all ;;
esac
