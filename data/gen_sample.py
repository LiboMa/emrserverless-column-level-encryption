"""
本地生成 100 行 Demo Parquet 数据并上传到 S3 的 input/ 前缀
依赖: pip install pandas pyarrow boto3
用法: python data/gen_sample.py  (从项目根目录运行)
"""
import subprocess
import sys

import numpy as np
import pandas as pd

NUM_ROWS = 100
LOCAL_FILE = "sample.parquet"
PROFILE = "cn-nx"


def terraform_output(key: str) -> str:
    return subprocess.check_output(
        ["terraform", "-chdir=terraform", "output", "-raw", key]
    ).decode().strip()


def main():
    np.random.seed(42)
    df = pd.DataFrame({
        "UserID":    np.random.randint(1, 1000, NUM_ROWS).astype("int64"),
        "ProductID": np.random.randint(1, 500, NUM_ROWS).astype("int64"),
        "SN_NO":     [f"SN-{i:010d}" for i in range(NUM_ROWS)],
    })
    df.to_parquet(LOCAL_FILE, index=False)
    print(f"[local] Generated {NUM_ROWS} rows -> {LOCAL_FILE}")
    print(df.head(3))

    bucket = terraform_output("data_bucket")
    region = terraform_output("region")
    s3_uri = f"s3://{bucket}/input/{LOCAL_FILE}"
    subprocess.run(
        ["aws", "s3", "cp", LOCAL_FILE, s3_uri,
         "--profile", PROFILE, "--region", region],
        check=True,
    )
    print(f"[s3] Uploaded -> {s3_uri}")


if __name__ == "__main__":
    sys.exit(main())
