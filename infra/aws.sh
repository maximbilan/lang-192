#!/usr/bin/env bash
# AWS plumbing for the experiment (us-east-1).
#   infra/aws.sh init                 key pair, security group, S3 bucket, instance role
#   infra/aws.sh launch NAME TYPE [spot] [HOURS]   start an Ubuntu 24.04 arm64 box
#   infra/aws.sh ip NAME              public IP of a running box
#   infra/aws.sh ssh NAME [cmd...]    ssh into it
#   infra/aws.sh terminate NAME
#   infra/aws.sh status               running boxes
# Every box gets a safety timer: it powers off (and terminates) after HOURS (default 8).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
STATE="$HERE/state.env"
KEY="$HOME/.ssh/lang192.pem"
a() { env -u AWS_ACCESS_KEY_ID -u AWS_SECRET_ACCESS_KEY -u AWS_SESSION_TOKEN \
      AWS_PROFILE=${AWS_PROFILE:-default} AWS_REGION=us-east-1 aws "$@"; }
[ -f "$STATE" ] && source "$STATE"
save() { echo "$1=$2" >> "$STATE"; export "$1=$2"; }

init() {
  if [ ! -f "$KEY" ]; then
    a ec2 create-key-pair --key-name lang192 --key-type ed25519 --query KeyMaterial --output text > "$KEY"
    chmod 600 "$KEY"
  fi
  if [ -z "${SG:-}" ]; then
    vpc=$(a ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
    save SG "$(a ec2 create-security-group --group-name lang192 --description "lang-192 experiment" --vpc-id "$vpc" --query GroupId --output text)"
    a ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port 22 --cidr "$(curl -s https://checkip.amazonaws.com)/32" >/dev/null
    a ec2 authorize-security-group-ingress --group-id "$SG" --protocol -1 --source-group "$SG" >/dev/null
  fi
  if [ -z "${BUCKET:-}" ]; then
    save BUCKET "lang192-$(openssl rand -hex 4)"
    a s3api create-bucket --bucket "$BUCKET" >/dev/null
  fi
  if ! a iam get-instance-profile --instance-profile-name lang192 >/dev/null 2>&1; then
    a iam create-role --role-name lang192-ec2 --assume-role-policy-document \
      '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"ec2.amazonaws.com"},"Action":"sts:AssumeRole"}]}' >/dev/null
    a iam put-role-policy --role-name lang192-ec2 --policy-name bucket --policy-document \
      "{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Action\":[\"s3:GetObject\",\"s3:PutObject\",\"s3:ListBucket\"],\"Resource\":[\"arn:aws:s3:::$BUCKET\",\"arn:aws:s3:::$BUCKET/*\"]}]}"
    a iam create-instance-profile --instance-profile-name lang192 >/dev/null
    a iam add-role-to-instance-profile --instance-profile-name lang192 --role-name lang192-ec2
    sleep 10   # IAM propagation
  fi
  echo "key $KEY, sg $SG, bucket $BUCKET, instance profile lang192"
}

launch() {
  name=$1 type=$2 market=${3:-ondemand} hours=${4:-8}
  ami=$(a ssm get-parameter --name /aws/service/canonical/ubuntu/server/24.04/stable/current/arm64/hvm/ebs-gp3/ami-id --query Parameter.Value --output text)
  userdata=$(printf '#!/bin/sh\nshutdown -h +%d "lang192 safety timer"\n' $((hours * 60)) | base64)
  spot=()
  [ "$market" = spot ] && spot=(--instance-market-options 'MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}')
  id=$(a ec2 run-instances --image-id "$ami" --instance-type "$type" --key-name lang192 \
    --security-group-ids "$SG" --iam-instance-profile Name=lang192 \
    --block-device-mappings 'DeviceName=/dev/sda1,Ebs={VolumeSize=200,VolumeType=gp3,Throughput=500,Iops=6000,DeleteOnTermination=true}' \
    --instance-initiated-shutdown-behavior terminate --user-data "$userdata" ${spot[@]+"${spot[@]}"} \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=lang192-$name},{Key=project,Value=lang192}]" \
    --query 'Instances[0].InstanceId' --output text)
  echo "$name: $id ($type, $market, safety timer ${hours}h)"
  a ec2 wait instance-running --instance-ids "$id"
  ip "$name"
}

id_of() { a ec2 describe-instances --filters "Name=tag:Name,Values=lang192-$1" Name=instance-state-name,Values=pending,running \
          --query 'Reservations[0].Instances[0].InstanceId' --output text; }
ip() { a ec2 describe-instances --instance-ids "$(id_of "$1")" --query 'Reservations[0].Instances[0].PublicIpAddress' --output text; }
ssh_() { n=$1; shift; ssh -i "$KEY" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$HOME/.ssh/lang192_known_hosts -o ServerAliveInterval=30 ubuntu@"$(ip "$n")" "$@"; }
terminate() { a ec2 terminate-instances --instance-ids "$(id_of "$1")" --query 'TerminatingInstances[0].CurrentState.Name' --output text; }
status() { a ec2 describe-instances --filters Name=tag:project,Values=lang192 Name=instance-state-name,Values=pending,running \
           --query 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceType,InstanceLifecycle,PublicIpAddress,LaunchTime]' --output text; }

cmd=${1:?command}; shift
case $cmd in
  init) init ;; launch) launch "$@" ;; ip) ip "$@" ;; ssh) ssh_ "$@" ;;
  terminate) terminate "$@" ;; status) status ;;
  *) echo "unknown command $cmd"; exit 1 ;;
esac
