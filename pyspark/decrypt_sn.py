"""
EMR Serverless Spark Job: 反向解密验证
从加密后的 Parquet 还原 SN_NO（仅用于验证加密/解密闭环）

假设同一批数据用同一个 DK（ENCRYPTED_DK 列所有行相同）。
生产环境若每行独立 DK，按 DK 分组批量解密以降低 KMS 调用次数。
"""
import argparse
import base64

import boto3
import pandas as pd
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from pyspark.sql import SparkSession
from pyspark.sql.functions import col, pandas_udf
from pyspark.sql.types import StringType


def parse_args():
    p = argparse.ArgumentParser()
    p.add_argument("--input-path",  required=True)
    p.add_argument("--output-path", required=True)
    p.add_argument("--region",      default="cn-northwest-1")
    return p.parse_args()


def main():
    args = parse_args()
    spark = SparkSession.builder.appName("sn-no-decrypt").getOrCreate()
    spark.sparkContext.setLogLevel("WARN")

    df = spark.read.parquet(args.input_path)

    # 取任意一行的 ENCRYPTED_DK（批次级 DK 场景下全表相同）
    enc_dk_b64 = df.select("ENCRYPTED_DK").first()[0]
    kms = boto3.client("kms", region_name=args.region)
    plaintext_dk = kms.decrypt(
        CiphertextBlob=base64.b64decode(enc_dk_b64)
    )["Plaintext"]
    bc_dk = spark.sparkContext.broadcast(plaintext_dk)
    print(f"[driver] Decrypted data key via KMS")

    @pandas_udf(StringType())
    def decrypt_value(iv_s: pd.Series, ct_s: pd.Series) -> pd.Series:
        aesgcm = AESGCM(bc_dk.value)
        out = []
        for iv_b64, ct_b64 in zip(iv_s, ct_s):
            if iv_b64 is None or ct_b64 is None:
                out.append(None)
                continue
            iv = base64.b64decode(iv_b64)
            ct = base64.b64decode(ct_b64)
            out.append(aesgcm.decrypt(iv, ct, associated_data=None).decode("utf-8"))
        return pd.Series(out)

    decrypted = (df
                 .withColumn("SN_NO", decrypt_value(col("SN_NO_IV"), col("SN_NO_ENC")))
                 .drop("SN_NO_IV", "SN_NO_ENC", "ENCRYPTED_DK"))

    decrypted.write.mode("overwrite").parquet(args.output_path)
    decrypted.show(5, truncate=False)
    spark.stop()


if __name__ == "__main__":
    main()
