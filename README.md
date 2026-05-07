# EMR Serverless Spark + KMS 列级加密 Demo

对 S3 上 Parquet 文件中的 `SN_NO` 列做 **KMS 信封加密**，使用 EMR Serverless Spark Job 完成批量处理。

- **Region**：`cn-northwest-1`（宁夏）
- **AWS Profile**：`cn-nx`
- **Spark**：EMR Serverless `emr-7.1.0`（Spark 3.5.0）
- **加密**：AES-256-GCM + KMS CMK（信封加密）

---

## 架构

```
 ┌──────────────┐   ①GenerateDataKey   ┌─────────┐
 │ Spark Driver │ ───────────────────► │ AWS KMS │
 │              │ ◄─────────────────── │   CMK   │
 └──────┬───────┘  Plaintext + Cipher  └─────────┘
        │         (明文DK 广播到 Executor)
        ▼
 ┌──────────────────────────────────────┐
 │  Executors (Pandas UDF)              │
 │   SN_NO ─AES-GCM─► SN_NO_ENC + IV    │
 └──────┬───────────────────────────────┘
        ▼
 s3://bucket/output/
   UserID | ProductID | SN_NO_IV | SN_NO_ENC | ENCRYPTED_DK
```

**为什么用信封加密？**
- KMS 单次调用只能加解密 ≤4KB 明文，且 TPS 有限（默认 5500-10000/s）
- 每行一次 KMS 调用 = 费用和性能双重灾难
- 解决：每批生成 1 个数据密钥 (DK)，明文 DK 内存使用、密文 DK 随数据存储

---

## 目录结构

```
emr-serverless-kms-encrypt/
├── README.md                   ← 本文件
├── terraform/                  ← IaC：VPC / S3 / KMS / IAM / EMR Serverless
│   ├── main.tf
│   ├── variables.tf
│   ├── network.tf              ← VPC + 私有子网 + S3/KMS VPC Endpoint
│   ├── storage.tf              ← 数据桶 + 日志桶 + KMS CMK
│   ├── iam.tf                  ← Job 执行角色（S3 + KMS 最小权限）
│   ├── emr.tf                  ← EMR Serverless Application
│   └── outputs.tf
├── pyspark/
│   ├── encrypt_sn.py           ← 主加密脚本
│   └── decrypt_sn.py           ← 反向解密验证
├── data/
│   └── gen_sample.py           ← 本地生成 100 行样本 Parquet 并上传 S3
└── scripts/
    ├── build_venv.sh           ← Docker 打包 cryptography 等依赖 (amazonlinux:2023)
    └── submit_job.sh           ← 上传 + 提交 Job + 轮询状态
```

---

## 前置条件

- AWS CLI 配置好 `cn-nx` profile，目标账户已开通 EMR Serverless、KMS、S3
- 本机安装：`terraform >= 1.5`、`docker`（用于打 Linux venv）、`python3`（生成样本数据）
- Python 本地依赖：`pip install pandas pyarrow numpy boto3`

---

## 完整运行流程

### 1. 部署基础设施

```bash
cd terraform
terraform init
terraform apply    # 约 3-5 分钟，主要是 VPC Endpoint
cd ..
```

关键输出：
- `data_bucket` — 输入/输出/脚本都放这里
- `kms_key_arn` — 列加密使用的 CMK
- `emr_application_id` — EMR Serverless 应用 ID
- `job_execution_role` — Job 运行角色

### 2. 打包 PySpark 依赖（Docker）

```bash
./scripts/build_venv.sh
# 产出 ./pyspark_venv.tar.gz (~80MB)
```

> macOS 必须用 Docker 打包，否则 `cryptography` 的原生 `.so` 会是 Darwin 版本，在 EMR Linux Executor 加载失败。

### 3. 生成并上传样本数据

```bash
python data/gen_sample.py
# 生成 100 行：UserID | ProductID | SN_NO
# 上传到 s3://<bucket>/input/sample.parquet
```

### 4. 提交 Spark Job

```bash
./scripts/submit_job.sh
# 会自动：
#   1) 上传 encrypt_sn.py + pyspark_venv.tar.gz 到 s3://<bucket>/artifacts/
#   2) 启动 EMR Serverless Job
#   3) 每 15 秒轮询状态直到 SUCCESS/FAILED
```

冷启动大约 1-2 分钟（初始化 + venv 解压），之后加密 100 行 < 30 秒。

### 5. 验证结果

```bash
# 查看输出目录
aws s3 ls s3://$(terraform -chdir=terraform output -raw data_bucket)/output/ \
  --profile cn-nx --region cn-northwest-1

# 下载一个 Parquet 文件本地查看
aws s3 cp s3://<bucket>/output/part-00000-xxx.parquet ./out.parquet \
  --profile cn-nx --region cn-northwest-1
python -c "import pandas as pd; print(pd.read_parquet('out.parquet').head())"
```

预期：
```
   UserID  ProductID                        SN_NO_IV                                       SN_NO_ENC            ENCRYPTED_DK
0     103        270  wJq9a1k3xZ...  7k3A2p8s+VLz...                                 AQIDAHg...
1     435         89  mN4r7Hcq1P...  xP1d9T8wQrYm...                                 AQIDAHg...
```

### 6.（可选）解密验证闭环

```bash
# 修改 submit_job.sh 里的 entryPoint 和 arguments 指向 decrypt_sn.py，或手动提交：
aws emr-serverless start-job-run \
  --profile cn-nx --region cn-northwest-1 \
  --application-id $(terraform -chdir=terraform output -raw emr_application_id) \
  --execution-role-arn $(terraform -chdir=terraform output -raw job_execution_role) \
  --job-driver '{"sparkSubmit":{"entryPoint":"s3://<bucket>/artifacts/decrypt_sn.py", ...}}'
```

---

## 清理

```bash
# 先清空 S3 bucket 内对象
aws s3 rm s3://$(terraform -chdir=terraform output -raw data_bucket) --recursive --profile cn-nx
aws s3 rm s3://$(terraform -chdir=terraform output -raw logs_bucket) --recursive --profile cn-nx

cd terraform
terraform destroy
```

---

## 成本估算（cn-northwest-1, Demo 一次性运行）

| 资源 | 计费 | Demo 用量 | 小计 (≈ CNY) |
|---|---|---|---|
| EMR Serverless | vCPU-hour + memory-GB-hour | 预热 3 min + 运行 1 min ≈ 0.07 vCPU-h | < ¥1 |
| KMS GenerateDataKey | $0.03 / 万次 | 1 次 | 可忽略 |
| S3 存储 | $0.023/GB/月 | < 1 MB | 可忽略 |
| VPC Interface Endpoint (KMS) | $0.01/h | 保留期间 | ¥0.07/小时 |
| NAT Gateway | — | 未使用 | — |

**Demo 跑完记得 `terraform destroy`**，主要成本来自 VPC Interface Endpoint（持续计费）。

---

## 扩展方向（生产化）

- [ ] DK 策略从**批次级**改为**按用户/按天**，细化访问隔离
- [ ] 密文列加 Glue Catalog 表 + Lake Formation 行列级权限
- [ ] 加 External Function → Lambda → KMS，给下游 Athena/Snowflake SQL 直接调用
- [ ] CloudTrail 开启 KMS Data Events，审计每次 Decrypt
- [ ] 多 CMK 按租户分配，满足多租户数据隔离
- [ ] 把 `encrypt_sn.py` 做成参数化模板，支持任意列加密清单（通过 `--columns` 传入）

---

## 故障排查

| 现象 | 原因 | 解决 |
|---|---|---|
| `ImportError: cryptography` | venv 没打包或在 macOS 上打的 | 用 `./scripts/build_venv.sh` 在 Docker 里重打 |
| KMS `AccessDenied` | Job Role 缺少 KMS 权限 | 检查 `iam.tf` 里 `KmsEnvelopeEncryption` 语句 |
| `release_label` 不可用 | `emr-7.1.0` 在当前区未上线 | 改 `variables.tf` 回落到 `emr-6.15.0` |
| Job 一直 SCHEDULED | 初始容量冷启动或 VPC 子网路由问题 | 检查 `aws_vpc_endpoint.kms` 是否 Available |
| Parquet 写失败 | S3 bucket 加密设置冲突 | 确认 Job Role 有 `kms:GenerateDataKey`（桶 SSE-KMS 用） |
