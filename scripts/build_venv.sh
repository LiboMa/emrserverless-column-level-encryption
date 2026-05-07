#!/usr/bin/env bash
#
# 用 Docker 在 Amazon Linux 2023 中打包 PySpark venv
# 为什么: macOS 打的 venv 在 EMR 执行器（Linux）会找不到原生库 (cryptography 等)
#
# 输出: pyspark_venv.tar.gz  —— 上传到 S3 供 spark.archives 使用
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(dirname "${SCRIPT_DIR}")"
OUTPUT="${PROJECT_ROOT}/pyspark_venv.tar.gz"

echo "[build] Packaging PySpark venv via Docker (amazonlinux:2023)..."

docker run --rm --platform=linux/amd64 \
  -v "${PROJECT_ROOT}":/work \
  -w /work \
  public.ecr.aws/amazonlinux/amazonlinux:2023 \
  bash -c '
    set -euo pipefail
    dnf install -y python3.9 python3.9-pip gcc tar gzip >/dev/null
    python3.9 -m venv /tmp/pyspark_venv
    source /tmp/pyspark_venv/bin/activate
    pip install --upgrade pip wheel >/dev/null
    pip install \
      venv-pack==0.2.0 \
      boto3 \
      cryptography==41.0.7 \
      pandas \
      pyarrow
    venv-pack -f -o /work/pyspark_venv.tar.gz
  '

echo "[build] Done: ${OUTPUT}"
ls -lh "${OUTPUT}"
