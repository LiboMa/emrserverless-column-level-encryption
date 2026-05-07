# Quick Start — EMR Serverless 列级 KMS 加密 Demo

5 分钟跑通：Spark Job 对 S3 Parquet 里的 `SN_NO` 列做 KMS 信封加密。

- **Region**: `cn-northwest-1`（宁夏）
- **Profile**: `cn-nx`
- **架构**: EMR Serverless 走公网访问 KMS/S3，无 VPC，Keep it simple

---

## 前置

```bash
# 本机必须有
aws --version            # AWS CLI，且已配 cn-nx profile
terraform -version       # >= 1.5
docker --version         # 用来打 Linux 版 venv
python3 --version        # 本地生成样本数据
```

---

## 主流程

### 1. 部署基础设施

```bash
cd terraform
terraform init
terraform apply -auto-approve
cd ..
```

会创建：S3 数据桶 + 日志桶 + KMS CMK + IAM Role + EMR Serverless Application。
耗时 ~1 分钟。

### 2. 打包 PySpark 依赖

```bash
./scripts/build_venv.sh
# 产出 pyspark_venv.tar.gz (~110MB)
```

首次运行会拉 amazonlinux:2023 镜像，约 2-5 分钟。之后跑只要 ~30 秒。

> ⚠️ 只能用 Docker 打包（amd64 + Linux），否则 `cryptography` 的原生库在 EMR Executor 加载会失败。

### 3. 生成并上传样本数据（首次运行）

```bash
python3 data/gen_sample.py
# 生成 100 行 UserID/ProductID/SN_NO，上传到 s3://<bucket>/input/sample.parquet
```

如果已经上传过，跳过这步。

### 4. 提交加密 Job

```bash
./scripts/submit_job.sh              # 默认 encrypt 模式
# 等同于
./scripts/submit_job.sh encrypt
```

脚本会自动：
1. 上传 `encrypt_sn.py` 和 `pyspark_venv.tar.gz` 到 S3
2. 启动 EMR Serverless Job（`input/` → 加密 → `output/`）
3. 每 15 秒轮询状态

**预期耗时**：
- PENDING/SCHEDULED ~3-4 分钟（冷启动 + venv 解压）
- RUNNING ~1 分钟
- 总计 ~5 分钟

成功时输出：
```
[submit] ✅ Job succeeded.
[submit] Output: s3://emr-sn-encrypt-data-<account>/output/
2026-xx-xx       0 _SUCCESS
2026-xx-xx   10326 part-00000-xxx.snappy.parquet
```

### 5. 反向解密验证（可选，闭环测试）

```bash
./scripts/submit_job.sh decrypt
```

读 `output/` 的密文列 → KMS Decrypt 解出数据密钥 → AES-GCM 解密 → 写回 `decrypted/`。
App 已热，一般 1-2 分钟跑完。

成功时 `s3://<bucket>/decrypted/` 下会出现还原的 Parquet，Schema 回到 `UserID | ProductID | SN_NO`（明文）。

---

## 验证结果

### 加密输出

```bash
BUCKET=$(terraform -chdir=terraform output -raw data_bucket)

# 下一个 encrypted 输出文件
aws s3 cp "s3://${BUCKET}/output/" /tmp/enc/ --recursive --exclude "*" --include "part-*" \
  --profile cn-nx --region cn-northwest-1

# 本地查看
python3 -c "
import pandas as pd, glob
df = pd.read_parquet(glob.glob('/tmp/enc/part-*.parquet')[0])
print(df.dtypes); print(df.head())
"
```

预期 Schema（原 `SN_NO` 明文列消失，出现 3 列加密产物）：

| 列 | 含义 |
|---|---|
| `UserID`, `ProductID` | 原样保留 |
| `SN_NO_IV` | 每行独立的 AES-GCM IV (12 bytes, base64) |
| `SN_NO_ENC` | 加密后的密文 (base64)，同明文每次不同 |
| `ENCRYPTED_DK` | 被 KMS CMK 加密的数据密钥，**整批共用一个**（信封加密核心） |

### 解密输出（闭环）

```bash
# 下 decrypted 文件
aws s3 cp "s3://${BUCKET}/decrypted/" /tmp/dec/ --recursive --exclude "*" --include "part-*" \
  --profile cn-nx --region cn-northwest-1

# 对比原始 sample
python3 -c "
import pandas as pd, glob
dec = pd.read_parquet(glob.glob('/tmp/dec/part-*.parquet')[0]).sort_values(['UserID','ProductID']).reset_index(drop=True)
orig = pd.read_parquet('sample.parquet').sort_values(['UserID','ProductID']).reset_index(drop=True)
merged = dec.merge(orig, on=['UserID','ProductID'], suffixes=('_dec','_orig'))
print(f'match: {(merged.SN_NO_dec == merged.SN_NO_orig).sum()} / {len(merged)}')
"
# 输出 match: 100 / 100  → 加解密闭环成立
```

---

## 常用查询

```bash
# Application ID
terraform -chdir=terraform output -raw emr_application_id

# 最近一次 Job 状态
APP=$(terraform -chdir=terraform output -raw emr_application_id)
aws emr-serverless list-job-runs --application-id $APP --max-results 5 \
  --profile cn-nx --region cn-northwest-1 \
  --query 'jobRuns[].{id:id,state:state,createdAt:createdAt}' --output table

# 查某个 Job 日志（失败排查用）
JOB=<jobRunId>
LOGS=$(terraform -chdir=terraform output -raw logs_bucket)
aws s3 ls s3://$LOGS/emr-logs/applications/$APP/jobs/$JOB/ --recursive \
  --profile cn-nx --region cn-northwest-1
# 下载 Driver stderr
aws s3 cp s3://$LOGS/emr-logs/applications/$APP/jobs/$JOB/SPARK_DRIVER/stderr.gz /tmp/ \
  --profile cn-nx --region cn-northwest-1
gunzip -c /tmp/stderr.gz | tail -80
```

---

## 清理（避免持续计费）

```bash
BUCKET=$(terraform -chdir=terraform output -raw data_bucket)
LOGS=$(terraform -chdir=terraform output -raw logs_bucket)

aws s3 rm s3://$BUCKET --recursive --profile cn-nx --region cn-northwest-1
aws s3 rm s3://$LOGS --recursive --profile cn-nx --region cn-northwest-1

cd terraform && terraform destroy -auto-approve
```

EMR Serverless Application 在 `auto_stop` 15 分钟闲置后不计费，但 KMS CMK 有 7 天删除窗口仍会小额计费。彻底清理必须 `destroy`。

---

## 常见问题

| 现象 | 排查 |
|---|---|
| Job 一直 PENDING 超 10 分钟 | EMR 容量冷启动慢，看 `aws emr-serverless get-job-run` 里 `stateDetails` |
| `ImportError: cryptography` | venv 没用 Docker 打，或 `pyspark_venv.tar.gz` 过期，重跑 `build_venv.sh` |
| KMS `AccessDenied` | `iam.tf` 里 `KmsEnvelopeEncryption` 语句的 `Resource` 没对上 CMK ARN |
| `ConnectTimeoutError: kms.cn-northwest-1.amazonaws.com.cn` | Application 配了 VPC 但子网没 NAT / 没 KMS Endpoint。本 Demo 已去掉 VPC 不会有此问题 |
| Job FAILED 但日志空 | 看 `s3://<logs>/emr-logs/applications/<app>/jobs/<job>/SPARK_DRIVER/stderr.gz` |

---

## 改出你自己的版本

- 换加密列：改 `pyspark/encrypt_sn.py` 里的 `TARGET_COLUMN`
- 换 CMK：`terraform/storage.tf` 的 `aws_kms_key.data`
- 换 EMR 版本：`terraform/variables.tf` 的 `emr_release_label`
- 反向解密验证：参考 `pyspark/decrypt_sn.py`，把 `submit_job.sh` 里 `entryPoint` 改指向它即可
