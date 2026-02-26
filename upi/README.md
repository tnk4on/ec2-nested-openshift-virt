# UPI SNO on AWS with Spot Instances

AWS UPI (User-Provisioned Infrastructure) を使用して、Spot インスタンス上に
Single Node OpenShift (SNO) をデプロイするスクリプト群です。

## IPI との違い

| 観点            | IPI (従来)           | UPI (このフォルダ)        |
|-----------------|---------------------|--------------------------|
| インフラ構築     | 自動 (installer任せ) | 手動 (スクリプトで制御)    |
| Spot利用        | 制約あり             | 完全自由                  |
| AWS API統合     | ✅ 自動              | ✅ `platform: aws` 指定   |
| EBS動的PV       | ✅                   | ✅                        |
| リソース管理     | installer 管理       | 全リソースID把握           |
| クリーンアップ   | `destroy cluster`    | 手動 (99-cleanup.sh)      |

## 前提条件

- AWS CLI がインストール・認証済み
- Route 53 に `BASE_DOMAIN` のHosted Zoneが存在
- `../pull-secret.txt` にRed Hat Pull Secretが配置済み
- `openshift-install` と `oc` が PATH 上にあること

> ※ `./00-check-prerequisites.sh` で全前提条件を自動確認できます。

## 実行手順

```bash
# 0. 環境チェック (初回推奨)
./00-check-prerequisites.sh

# 1. 最安Spot価格のリージョン・AZを検索 & RHCOS AMI取得
./01-find-cheapest-spot.sh

# 2. AWS インフラ構築 (VPC, Subnet, SG, IAM, Route53, NLB, S3)
#    + Ignition ファイル生成
./02-create-infra.sh

# 3. Bootstrap + Master Spot インスタンス起動 (Nested Virt有効)
#    + NLBターゲット登録 + DNS登録
./03-launch-spot-instance.sh

# 4. OpenShift インストール完了を待機 (DNS事前検証付き)
./04-wait-for-install.sh

# 5. OpenShift Virtualization Operator をインストール
./05-post-install-operators.sh

# 6. EBS IOPS を削減してコスト節約
./06-post-install-reduce-iops.sh

# 全ステップ一括実行
./run-all.sh
```

## ストレージオプション

`config.sh` の環境変数で追加ストレージを選択可能。

| 変数 | デフォルト | 説明 |
|---|---|---|
| `ENABLE_EFS` | `false` | AWS EFS (NFS, RWX) を構成 |
| `ENABLE_CEPH` | `false` | Rook-Ceph (RBD, Block+RWX) を構成 |
| `CEPH_OSD_SIZE` | `50` | Ceph OSD 用 EBS ボリュームサイズ (GB) |
| `DEFAULT_STORAGE` | `ebs` | デフォルト StorageClass (`ebs`/`efs`/`ceph`) |

```bash
# EFS のみ有効化、デフォルトに設定
ENABLE_EFS=true DEFAULT_STORAGE=efs ./run-all.sh

# Rook-Ceph を有効化、デフォルトに設定 (OSD 100GB)
ENABLE_CEPH=true CEPH_OSD_SIZE=100 DEFAULT_STORAGE=ceph ./run-all.sh

# 両方有効化、Ceph をデフォルトに
ENABLE_EFS=true ENABLE_CEPH=true DEFAULT_STORAGE=ceph ./run-all.sh
```

## クリーンアップ

```bash
# 全AWSリソースを削除
./99-cleanup.sh
```

## ファイル構成

```
upi/
├── config.sh               # 共通設定
├── 00-check-prerequisites.sh # 環境チェック
├── 01-find-cheapest-spot.sh # Spotの最安AZ検索
├── 02-create-infra.sh       # AWSインフラ構築 + Ignition生成
├── 03-launch-spot-instance.sh # Bootstrap + Spot起動 + NLB + NestedVirt
├── 04-wait-for-install.sh   # DNS検証 + インストール待機
├── 05-post-install-operators.sh # OpenShift Virt Operator
├── 06-post-install-reduce-iops.sh # IOPS削減(コスト最適化)
├── 99-cleanup.sh            # リソース全削除
├── run-all.sh               # 全ステップ一括実行
├── schedule-cleanup.sh      # 自動クリーンアップ
├── .upi-state.env           # (自動生成) リソースID保存
├── install-dir/             # (自動生成) Ignitionファイル等
└── tests/                   # テスト・ベンチマーク (オプション)
    ├── test-vm-clone.sh
    ├── test-live-migration.sh
    └── 3way-benchmark.sh
```

