"""
EMR Serverless Spark Job: 对 S3 Parquet 中的 SN_NO 列做 KMS 信封加密

输入:  s3://<bucket>/input/   含 UserID, ProductID, SN_NO
输出:  s3://<bucket>/output/  含 UserID, ProductID, SN_NO_IV, SN_NO_ENC, ENCRYPTED_DK

信封加密流程:
  1) Driver 通过 KMS GenerateDataKey 生成一次 AES-256 数据密钥 (DK)
     - 得到 PlaintextKey（明文）+ CiphertextBlob（密文，由 CMK 保护）
  2) 用 broadcast 把 PlaintextKey 下发到所有 Executor（避免每行调用 KMS）
  3) Executor 用 Pandas UDF 批量加密 SN_NO 列（AES-GCM）
  4) 密文 DK 随行写入 ENCRYPTED_DK 列；解密时再调 KMS Decrypt 还原明文 DK
"""
import argparse
import base64
import os

import boto3
import pandas as pd
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from pyspark.sql import SparkSession
from pyspark.sql.functions import col, lit, pandas_udf
from pyspark.sql.types import StringType, StructField, StructType


def parse_args():
    p = argparse.ArgumentParser()
    p.add_argument("--input-path",  required=True, help="s3://bucket/input/")
    p.add_argument("--output-path", required=True, help="s3://bucket/output/")
    p.add_argument("--kms-key-arn", required=True, help="KMS CMK ARN")
    p.add_argument("--region",      default="cn-northwest-1")
    return p.parse_args()


def generate_data_key(kms_key_arn: str, region: str):
    """Driver 端生成数据密钥；仅调用一次 KMS"""
    kms = boto3.client("kms", region_name=region)
    resp = kms.generate_data_key(KeyId=kms_key_arn, KeySpec="AES_256")
    plaintext_key = resp["Plaintext"]
    encrypted_key_b64 = base64.b64encode(resp["CiphertextBlob"]).decode("utf-8")
    return plaintext_key, encrypted_key_b64


def main():
    args = parse_args()

    spark = (SparkSession.builder
             .appName("sn-no-column-encryption")
             .getOrCreate())
    spark.sparkContext.setLogLevel("WARN")

    # 1) 生成并广播数据密钥
    plaintext_dk, encrypted_dk_b64 = generate_data_key(args.kms_key_arn, args.region)
    bc_dk = spark.sparkContext.broadcast(plaintext_dk)
    print(f"[driver] Generated data key. encrypted_dk head: {encrypted_dk_b64[:40]}...")

    # 2) Pandas UDF：一次调用处理一个 pandas.Series，返回 (iv, ciphertext) 结构体
    iv_ct_schema = StructType([
        StructField("iv", StringType(), True),
        StructField("ct", StringType(), True),
    ])

    @pandas_udf(iv_ct_schema)
    def encrypt_iv_ct(s: pd.Series) -> pd.DataFrame:
        aesgcm = AESGCM(bc_dk.value)
        ivs, cts = [], []
        for v in s:
            if v is None or pd.isna(v):
                ivs.append(None)
                cts.append(None)
                continue
            iv = os.urandom(12)  # AES-GCM 标准 12 字节 nonce
            ct = aesgcm.encrypt(iv, str(v).encode("utf-8"), associated_data=None)
            ivs.append(base64.b64encode(iv).decode("utf-8"))
            cts.append(base64.b64encode(ct).decode("utf-8"))
        return pd.DataFrame({"iv": ivs, "ct": cts})

    # 3) 读取 Parquet → 加密 SN_NO → 落回 S3
    df = spark.read.parquet(args.input_path)
    print(f"[driver] Input schema: {df.schema.simpleString()}")
    print(f"[driver] Row count: {df.count()}")

    encrypted = (df
                 .withColumn("_enc", encrypt_iv_ct(col("SN_NO")))
                 .withColumn("SN_NO_IV",     col("_enc.iv"))
                 .withColumn("SN_NO_ENC",    col("_enc.ct"))
                 .withColumn("ENCRYPTED_DK", lit(encrypted_dk_b64))
                 .drop("_enc", "SN_NO"))

    (encrypted
        .write
        .mode("overwrite")
        .parquet(args.output_path))

    print(f"[driver] Encrypted output written to: {args.output_path}")
    encrypted.show(5, truncate=60)

    spark.stop()


if __name__ == "__main__":
    main()
