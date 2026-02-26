# IPI: Installer-Provisioned Infrastructure

`openshift-install` を使用して OpenShift クラスタを自動デプロイする方式。
インフラ構築は installer に任せつつ、Nested Virtualization の有効化やストレージ構成をポストインストールで実施する。

## 実行手順

```bash
# 0. 環境チェック (初回推奨)
./00-check-prerequisites.sh

# 1. 最安 Spot 価格のリージョン・AZ を検索
./01-find-cheapest-spot.sh

# 2. OpenShift IPI インストール
./02-install-openshift.sh

# 3. Nested Virtualization を有効化 (stop/start)
./03-post-install-nested-virt.sh

# 4. OpenShift Virtualization Operator + ストレージ構成
./04-post-install-operators.sh

# 5. EBS IOPS を削減してコスト節約
./05-post-install-reduce-iops.sh

# 全ステップ一括実行
./run-all.sh
```

## ストレージオプション

```bash
# EFS + Ceph を有効化、Ceph をデフォルトに
ENABLE_EFS=true ENABLE_CEPH=true DEFAULT_STORAGE=ceph ./run-all.sh

# Compact (3-node) クラスタ
CLUSTER_TOPOLOGY=compact ./run-all.sh
```

## クリーンアップ

```bash
# 全リソースを削除 (EFS, Ceph, EventBridge, IAM 含む)
./99-cleanup.sh

# EventBridge で自動クリーンアップをスケジュール
./schedule-cleanup.sh           # 今夜 0:00 JST
./schedule-cleanup.sh 23:30     # 今日 23:30 JST
./schedule-cleanup.sh --cancel  # キャンセル
```

## SSH アクセス

IPI では Security Group に SSH (port 22) が自動追加されない。
ノードに SSH 接続するには以下を実行:

```bash
./enable-ssh.sh
```

## ファイル構成

```
ipi/
├── config.sh                   共通設定
├── 00-check-prerequisites.sh   環境チェック
├── 01-find-cheapest-spot.sh    Spot 最安 AZ 検索
├── 02-install-openshift.sh     IPI インストール
├── 03-post-install-nested-virt.sh  Nested Virt 有効化
├── 04-post-install-operators.sh    Operator + ストレージ構成
├── 05-post-install-reduce-iops.sh  IOPS 削減
├── 99-cleanup.sh               全リソース削除
├── run-all.sh                  全ステップ一括実行
├── schedule-cleanup.sh         自動クリーンアップ
├── enable-ssh.sh               SSH アクセス設定
├── install-dir/                (自動生成)
└── tests/                      テスト・ベンチマーク (オプション)
    ├── test-vm-clone.sh
    ├── test-live-migration.sh
    └── 3way-benchmark.sh
```

## IPI の注意点

- **Nested Virtualization**: IPI では後から有効化するため、インスタンスの stop/start が必要。Spot Instance は stop 不可のため、On-Demand のみ対応
- **リソース管理**: `openshift-install` が作成したリソースはブラックボックス。追加リソース (EFS, Ceph) は `99-cleanup.sh` で個別に削除
