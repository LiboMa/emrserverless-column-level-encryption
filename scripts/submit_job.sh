#!/usr/bin/env bash
#
# 提交 EMR Serverless Job，支持两种模式：
#   encrypt  —— 对 s3://<bucket>/input/ 的 SN_NO 列做 KMS 信封加密 → output/
#   decrypt  —— 对 s3://<bucket>/output/ 的密文列反向解密 → decrypted/
#
# 用法：
#   ./scripts/submit_job.sh              # 默认 encrypt
#   ./scripts/submit_job.sh encrypt
#   ./scripts/submit_job.sh decrypt
#
set -euo pipefail

MODE="${1:-encrypt}"
if [[ "${MODE}" != "encrypt" && "${MODE}" != "decrypt" ]]; then
  echo "用法: $0 [encrypt|decrypt]" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
cd "${PROJECT_ROOT}"

PROFILE="cn-nx"
REGION="$(terraform -chdir=terraform output -raw region)"
BUCKET="$(terraform -chdir=terraform output -raw data_bucket)"
LOGS="$(terraform -chdir=terraform output -raw logs_bucket)"
KMS_ARN="$(terraform -chdir=terraform output -raw kms_key_arn)"
APP_ID="$(terraform -chdir=terraform output -raw emr_application_id)"
ROLE_ARN="$(terraform -chdir=terraform output -raw job_execution_role)"

# -------- 上传脚本 & venv --------
echo "[submit] Mode: ${MODE}"
echo "[submit] Uploading artifacts to s3://${BUCKET}/artifacts/ ..."

if [[ "${MODE}" == "encrypt" ]]; then
  ENTRY_FILE="pyspark/encrypt_sn.py"
else
  ENTRY_FILE="pyspark/decrypt_sn.py"
fi

aws s3 cp "${ENTRY_FILE}" "s3://${BUCKET}/artifacts/$(basename "${ENTRY_FILE}")" \
  --profile "${PROFILE}" --region "${REGION}"

# venv 只上传一次即可；若云端已存在可跳过，但 Demo 场景每次覆盖也 OK
if [[ -f "pyspark_venv.tar.gz" ]]; then
  aws s3 cp pyspark_venv.tar.gz "s3://${BUCKET}/artifacts/pyspark_venv.tar.gz" \
    --profile "${PROFILE}" --region "${REGION}"
else
  echo "[submit] ERROR: pyspark_venv.tar.gz not found. Run ./scripts/build_venv.sh first." >&2
  exit 1
fi

# -------- Spark Submit 参数 --------
SPARK_SUBMIT_PARAMS=$(cat <<EOF
--conf spark.archives=s3://${BUCKET}/artifacts/pyspark_venv.tar.gz#environment
--conf spark.emr-serverless.driverEnv.PYSPARK_DRIVER_PYTHON=./environment/bin/python
--conf spark.emr-serverless.driverEnv.PYSPARK_PYTHON=./environment/bin/python
--conf spark.executorEnv.PYSPARK_PYTHON=./environment/bin/python
--conf spark.executor.cores=2
--conf spark.executor.memory=4g
--conf spark.driver.cores=2
--conf spark.driver.memory=4g
--conf spark.executor.instances=2
EOF
)
SPARK_SUBMIT_PARAMS=$(echo "${SPARK_SUBMIT_PARAMS}" | tr '\n' ' ')

# -------- Job Driver（按 mode 组装参数）--------
if [[ "${MODE}" == "encrypt" ]]; then
  ENTRY_POINT="s3://${BUCKET}/artifacts/encrypt_sn.py"
  ENTRY_ARGS="[\"--input-path\",\"s3://${BUCKET}/input/\",\"--output-path\",\"s3://${BUCKET}/output/\",\"--kms-key-arn\",\"${KMS_ARN}\",\"--region\",\"${REGION}\"]"
  JOB_NAME="sn-no-encrypt-$(date +%s)"
else
  ENTRY_POINT="s3://${BUCKET}/artifacts/decrypt_sn.py"
  ENTRY_ARGS="[\"--input-path\",\"s3://${BUCKET}/output/\",\"--output-path\",\"s3://${BUCKET}/decrypted/\",\"--region\",\"${REGION}\"]"
  JOB_NAME="sn-no-decrypt-$(date +%s)"
fi

JOB_DRIVER=$(cat <<EOF
{
  "sparkSubmit": {
    "entryPoint": "${ENTRY_POINT}",
    "entryPointArguments": ${ENTRY_ARGS},
    "sparkSubmitParameters": "${SPARK_SUBMIT_PARAMS}"
  }
}
EOF
)

CONFIG_OVERRIDES=$(cat <<EOF
{
  "monitoringConfiguration": {
    "s3MonitoringConfiguration": {
      "logUri": "s3://${LOGS}/emr-logs/"
    }
  }
}
EOF
)

echo "[submit] Starting EMR Serverless job: ${JOB_NAME}"
JOB_RUN_ID=$(aws emr-serverless start-job-run \
  --profile "${PROFILE}" --region "${REGION}" \
  --application-id "${APP_ID}" \
  --execution-role-arn "${ROLE_ARN}" \
  --name "${JOB_NAME}" \
  --job-driver "${JOB_DRIVER}" \
  --configuration-overrides "${CONFIG_OVERRIDES}" \
  --query 'jobRunId' --output text)

echo "[submit] Job submitted. jobRunId=${JOB_RUN_ID}"
echo "[submit] Polling state (Ctrl+C to detach)..."

while true; do
  STATE=$(aws emr-serverless get-job-run \
    --profile "${PROFILE}" --region "${REGION}" \
    --application-id "${APP_ID}" \
    --job-run-id "${JOB_RUN_ID}" \
    --query 'jobRun.state' --output text)
  echo "  $(date +%H:%M:%S) state=${STATE}"
  case "${STATE}" in
    SUCCESS) echo "[submit] ✅ Job succeeded."; break ;;
    FAILED|CANCELLED) echo "[submit] ❌ Job ${STATE}."; exit 1 ;;
  esac
  sleep 15
done

# -------- 输出位置 --------
if [[ "${MODE}" == "encrypt" ]]; then
  OUT_PREFIX="output/"
else
  OUT_PREFIX="decrypted/"
fi
echo "[submit] Output: s3://${BUCKET}/${OUT_PREFIX}"
aws s3 ls "s3://${BUCKET}/${OUT_PREFIX}" --profile "${PROFILE}" --region "${REGION}"
