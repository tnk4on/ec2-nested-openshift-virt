# EC2 Nested OpenShift Virtualization

AWS EC2 上で Nested Virtualization を有効化し、OpenShift Virtualization を構成するスクリプト群。

Spot Instance を活用してコストを最小化しながら、SNO (Single Node OpenShift) または Compact (3-Node) クラスタを自動デプロイする。

## 特徴

- **Nested Virtualization**: `m8i.2xlarge` (Intel) で KVM を有効化し、OpenShift Virtualization (KubeVirt) を動作
- **Spot Instance**: 最安 AZ の自動検索 + Multi-AZ リトライで Spot 容量不足に対応
- **追加ストレージ**: EBS gp3 (デフォルト) に加え、AWS EFS や Rook-Ceph をオプションで構成可能
- **自動デプロイ**: `run-all.sh` で全ステップを一括実行
- **コスト最適化**: インストール後の IOPS 自動削減、EventBridge による自動クリーンアップ

## インストール方式

| 方式 | ディレクトリ | 説明 |
|------|------------|------|
| **IPI** | [`ipi/`](ipi/) | Installer-Provisioned Infrastructure。`openshift-install` がインフラを自動構築 |
| **UPI** | [`upi/`](upi/) | User-Provisioned Infrastructure。AWS リソースを自分で構築し、完全な制御を実現 |

### IPI vs UPI

| 観点 | IPI | UPI |
|------|-----|-----|
| インフラ構築 | 自動 (installer 管理) | スクリプトで制御 |
| Spot 利用 | 制約あり | 完全自由 (Multi-AZ retry) |
| リソース管理 | installer が管理 (metadata.json + タグで追跡可能) | 全リソース ID を `.upi-state.env` で管理 |
| Load Balancer | NLB 自動作成 (api/api-int) | NLB をスクリプトで作成 (api/api-int) |
| クリーンアップ | `openshift-install destroy cluster` | `99-cleanup.sh` |
| Nested Virt | 後から有効化 (stop/start 必要) | 起動時に有効化 |

## 前提条件

### 対応 OS

- **macOS** (動作確認済み)
- **Linux** (RHEL, Fedora, Ubuntu 等)

> スクリプトは `#!/usr/bin/env bash` で記述し、OS 依存のコマンド (`sed -i`, `readlink` 等) を避けているため、macOS / Linux の両方で動作する。

### 必要なツール

- AWS CLI v2 がインストール・認証済み
- Route 53 に `BASE_DOMAIN` の Hosted Zone が存在
- Red Hat Pull Secret を `pull-secret.txt` として配置
- `openshift-install`, `oc`, `kubectl` が `PATH` 上にあること

> `./00-check-prerequisites.sh` で全前提条件を自動確認できる。

## クイックスタート

```bash
git clone https://github.com/tnk4on/ec2-nested-openshift-virt.git
cd ec2-nested-openshift-virt
```

### UPI (推奨)

```bash
cd upi

# 環境チェック
./00-check-prerequisites.sh

# デフォルト (SNO, EBS のみ)
./run-all.sh

# Compact (3-node) + Rook-Ceph
CLUSTER_TOPOLOGY=compact ENABLE_CEPH=true DEFAULT_STORAGE=ceph ./run-all.sh

# クリーンアップ
./99-cleanup.sh
```

### IPI

```bash
cd ipi

# 環境チェック
./00-check-prerequisites.sh

# デフォルト (SNO)
./run-all.sh

# クリーンアップ
./99-cleanup.sh
```

## 追加ストレージオプション

デフォルトの EBS gp3 に加え、`config.sh` の環境変数で追加ストレージを構成可能:

| 変数 | デフォルト | 説明 |
|------|-----------|------|
| `ENABLE_EFS` | `false` | AWS EFS (NFS, RWX) を構成 |
| `ENABLE_CEPH` | `false` | Rook-Ceph (RBD, Block+RWX) を構成 |
| `CEPH_OSD_SIZE` | SNO: `250` / Compact: `100` | Ceph OSD 用 EBS サイズ (GB) |
| `DEFAULT_STORAGE` | `ebs` | デフォルト StorageClass (`ebs`/`efs`/`ceph`) |

## テストスクリプト (オプション)

`ipi/tests/` および `upi/tests/` にテスト・ベンチマーク用スクリプトを配置。
クラスタデプロイ後にオプションで実行できる。詳細は各ドキュメントを参照。

| スクリプト | 説明 |
|-----------|------|
| `tests/test-vm-clone.sh` | VM クローン性能テスト |
| `tests/test-live-migration.sh` | ライブマイグレーションテスト |
| `tests/3way-benchmark.sh` | EBS / EFS / Ceph 3方式ベンチマーク |

## ドキュメント

- [`docs/knowledge-base.md`](docs/knowledge-base.md) — プロジェクト全体のナレッジベース
- [`docs/storage-benchmark-results.md`](docs/storage-benchmark-results.md) — ストレージベンチマーク詳細結果

## ディレクトリ構成

```
ec2-nested-openshift-virt/
├── ipi/                    IPI インストールスクリプト
│   └── tests/              テスト・ベンチマーク (オプション)
├── upi/                    UPI インストールスクリプト
│   └── tests/              テスト・ベンチマーク (オプション)
├── docs/                   ナレッジベース・ベンチマーク結果
├── pull-secret.txt         Red Hat Pull Secret (要配置)
├── LICENSE                 Apache License 2.0
└── README.md               このファイル
```

## License

Apache License 2.0 — 詳細は [LICENSE](LICENSE) を参照。
