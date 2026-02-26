# EC2 Nested OpenShift Virtualization — ナレッジベース

**最終更新**: 2026-02-24
**プロジェクト概要**: AWS EC2 上で Nested Virtualization を利用し、OpenShift Virtualization (KubeVirt) を安価に動作させるための自動化プロジェクト

---

## 目次

1. [プロジェクト概要と目的](#1-プロジェクト概要と目的)
2. [アーキテクチャ概要](#2-アーキテクチャ概要)
3. [IPI vs UPI の比較](#3-ipi-vs-upi-の比較)
4. [Nested Virtualization on AWS](#4-nested-virtualization-on-aws)
5. [デプロイメントパイプライン](#5-デプロイメントパイプライン)
6. [Spot Instance 戦略](#6-spot-instance-戦略)
7. [DNS アーキテクチャ](#7-dns-アーキテクチャ)
8. [NLB (Network Load Balancer) アーキテクチャ](#8-nlb-network-load-balancer-アーキテクチャ)
9. [Ignition 配布メカニズム](#9-ignition-配布メカニズム)
10. [ストレージアーキテクチャ](#10-ストレージアーキテクチャ)
11. [VM クローンベンチマーク](#11-vm-クローンベンチマーク)
12. [VM 内 I/O パフォーマンス](#12-vm-内-io-パフォーマンス)
13. [コスト分析と最適化](#13-コスト分析と最適化)
14. [クリーンアップと自動化](#14-クリーンアップと自動化)
15. [トラブルシューティング](#15-トラブルシューティング)
16. [設計上の注意点と教訓](#16-設計上の注意点と教訓)
17. [推奨構成と今後の改善案](#17-推奨構成と今後の改善案)

---

## 1. プロジェクト概要と目的

### 目的
- **低コスト**で OpenShift Virtualization (KubeVirt) の検証環境を構築
- AWS EC2 の **Nested Virtualization** 機能を利用してベアメタルインスタンスなしで KubeVirt を動作
- **完全自動化**された一括デプロイ＆クリーンアップスクリプト

### 対象ユースケース
- OpenShift Virtualization の評価・検証
- VM クローン性能のベンチマーク
- ストレージバックエンドの比較検証
- 短期検証クラスタ（数時間〜数日）

### サポートするトポロジー

| トポロジー | マスター数 | 説明 |
|---|---|---|
| **SNO** (Single Node OpenShift) | 1 | 検証向け。最小コスト |
| **Compact** (3-Node Cluster) | 3 | マスター=ワーカー。マルチノード機能の検証に |

---

## 2. アーキテクチャ概要

### SNO 構成

```
┌─────────────────────────────────────────────────────────────┐
│                        Route 53                             │
│  api.sno.example.com       → Ext NLB → Master               │
│  api-int.sno.example.com   → Int NLB → Bootstrap → Master   │
│  *.apps.sno.example.com    → Master Public IP                │
├─────────────────────────────────────────────────────────────┤
│                          VPC                                │
│  ┌───────────────────┐    ┌──────────────────────────┐      │
│  │   Bootstrap Node   │   │     Master (SNO) Node     │     │
│  │  m5.xlarge (OD)    │   │  m8i.2xlarge (Spot)       │     │
│  │  100GB gp3         │   │  120GB gp3                │     │
│  │  IOPS=6000         │   │  IOPS=6000→3000           │     │
│  │  MCS (22623)       │──→│  API (6443)               │     │
│  │  15-25min で削除    │   │  Nested Virt 有効         │     │
│  └───────────────────┘    │  + OSD EBS (Ceph 有効時)  │     │
│                            └──────────────────────────┘     │
│  ┌─────────────────────────────────────────┐                │
│  │  Ext NLB (internet-facing)              │                │
│  │    :6443 → api TG                       │                │
│  ├─────────────────────────────────────────┤                │
│  │  Int NLB (internal)                     │                │
│  │    :6443  → api TG                      │                │
│  │    :22623 → svc TG (MCS)                │                │
│  └─────────────────────────────────────────┘                │
│                                                             │
│  Optional:                                                  │
│  ┌─────────────┐  ┌─────────────────┐                       │
│  │  EFS (NFS)  │  │  Ceph OSD EBS   │                       │
│  │  Elastic    │  │  50GB gp3       │                       │
│  └─────────────┘  └─────────────────┘                       │
│                                                             │
│  Private Hosted Zone (sno.example.com)                       │
│  Tag: kubernetes.io/cluster/<infra-id>=owned                │
└─────────────────────────────────────────────────────────────┘
```

### Compact 構成の追加要素
- Master 3台は可能な限り異なる AZ に配置
- NLB に Ingress Target Group (80/443) を追加
- `*.apps` DNS は NLB ALIAS レコード（SNO は直接 A レコード）

---

## 3. IPI vs UPI の比較

本プロジェクトでは IPI と UPI の両方をサポートしている。用途に応じて選択可能。

| 項目 | IPI | UPI |
|---|---|---|
| インフラ構築 | 自動 (installer 管理) | 手動 (スクリプト制御) |
| Spot 利用 | 制約あり | 完全自由 (Multi-AZ retry) |
| Nested Virt | 後から有効化 (stop→modify→start) | 起動時に有効化 (`--cpu-options`) |
| AWS API 統合 | ✅ | ✅ (`platform: aws`) |
| EBS 動的 PV | ✅ | ✅ |
| リソース管理 | installer 管理 (metadata.json + タグで追跡可能) | 全リソース ID を `.upi-state.env` で管理 |
| Load Balancer | NLB 自動作成 | NLB をスクリプトで作成 |
| クリーンアップ | `openshift-install destroy cluster` | `99-cleanup.sh` |

### UPI の利点
1. **Nested Virt**: 起動時に `--cpu-options '{"NestedVirtualization":"enabled"}'` で有効化可能。Spot Instance でも利用可能
2. **Spot Instance**: Multi-AZ retry を自由に実装可能
3. **コスト制御**: IOPS のライブ変更、Bootstrap の即時削除など細かい最適化が可能
4. **リソース追跡**: 全 AWS リソース ID を `.upi-state.env` で追跡

### IPI の利点
1. **簡便性**: `openshift-install create cluster` のみでクラスタ構築
2. **運用性**: `openshift-install destroy cluster` で確実にクリーンアップ
3. **追加ストレージ**: ポストインストールで EFS / Rook-Ceph を構成可能

---

## 4. Nested Virtualization on AWS

### 基本情報
- AWS EC2 は **2026年2月16日** に仮想インスタンスでの Nested Virtualization サポートを開始（それ以前はベアメタルインスタンスのみ）
- **サポートインスタンス**: **C8i, M8i, R8i** の3ファミリーのみ（Intel Xeon 6 プロセッサ搭載）
- `m7i`, `m6i`, `c7i` 等の旧世代や AMD / Graviton (ARM) は**未対応**
- L1 ハイパーバイザーとして KVM と Hyper-V をサポート
- 全商用リージョンで利用可能、追加料金なし

### 有効化方法

#### 起動時 (UPI 方式 — 推奨)
```bash
aws ec2 run-instances \
  --cpu-options '{"NestedVirtualization":"enabled"}' \
  --instance-type m8i.2xlarge \
  ...
```

#### 起動後 (IPI 方式)
```bash
# 1. インスタンスの停止が必要
aws ec2 stop-instances --instance-ids $ID
aws ec2 wait instance-stopped --instance-ids $ID

# 2. CPU オプション変更
aws ec2 modify-instance-cpu-options \
  --instance-id $ID \
  --core-count 4 --threads-per-core 2 \
  --nested-virtualization enabled

# 3. 再起動
aws ec2 start-instances --instance-ids $ID
```

### 重要な注意点
- Spot Instance でも Nested Virtualization は有効化可能
- Spot Instance は `one-time` タイプのため `stop/start` 不可 → **IPI 方式 (後からの有効化) は Spot と非互換**
- AWS CLI バージョン: `--cpu-options NestedVirtualization` は比較的新しい機能。最新の AWS CLI が必要

---

## 5. デプロイメントパイプライン

### UPI スクリプト構成

```
upi/
├── config.sh                   # 設定変数（トポロジー, ストレージ, インスタンスタイプ）
├── 00-check-prerequisites.sh   # 環境チェック
├── 01-find-cheapest-spot.sh    # Spot 価格比較 + RHCOS AMI 検索
├── 02-create-infra.sh          # VPC, SG, IAM, S3, NLB, DNS, EFS
├── 03-launch-spot-instance.sh  # Bootstrap + Master 起動, NLB 登録, Ceph EBS
├── 04-wait-for-install.sh      # bootstrap-complete → DNS切替 → install-complete
├── 05-post-install-operators.sh# OCP Virt Operator + Storage + HyperConverged
├── 06-post-install-reduce-iops.sh # IOPS 削減 (コスト最適化)
├── 99-cleanup.sh               # 全 AWS リソース削除
├── run-all.sh                  # 全ステップ一括実行 (タイミング測定付き)
├── schedule-cleanup.sh         # EventBridge による自動クリーンアップ
├── tests/                      # テスト・ベンチマーク (オプション)
└── .upi-state.env              # (自動生成) リソース ID 保存
```

IPI も同様の構成で `ipi/` ディレクトリに格納。詳細は `ipi/README.md` を参照。

### 実測デプロイ時間 (SNO)

| ステップ | 所要時間 | 説明 |
|---|---|---|
| Step 1: Spot AZ 検索 | 0m 2s | Spot 価格比較 + RHCOS AMI |
| Step 2: インフラ構築 | 0m 52s | VPC, SG, IAM, S3, NLB, DNS |
| Step 3: インスタンス起動 | 2m 39s | Bootstrap + Master (Spot) |
| Step 4: OCP インストール | **30m 14s** | bootstrap-complete + install-complete |
| Step 5: Operator 設定 | 3m 5s | CNV Operator + Storage |
| Step 6: IOPS 削減 | 0m 13s | gp3 IOPS 6000→3000 |
| **合計** | **37m 5s** | |

> Step 4 (30m) がボトルネック。これは OpenShift インストーラー自体の所要時間で最適化困難。

### 状態管理 (`.upi-state.env`)

各スクリプトは `.upi-state.env` にリソース ID を追記する方式で状態を管理。

```bash
# 例
CHEAPEST_REGION=ap-northeast-1
CHEAPEST_AZ=ap-northeast-1d
INFRA_ID=sno-abc12
VPC_ID=vpc-xxx
SG_ID=sg-xxx
MASTER_INSTANCE_IDS=i-xxx
EXT_NLB_ARN=arn:aws:elasticloadbalancing:...
EFS_FS_ID=fs-xxx
CEPH_OSD_VOL_IDS=vol-xxx
```

---

## 6. Spot Instance 戦略

### Multi-AZ Retry メカニズム

Step 1 で全 AZ の Spot 価格を取得し、安い順にランク付け。Step 3 で以下のロジックで起動を試行:

```
1. 各マスターノードに対して:
   a. 未使用の AZ を価格順に試行 (compact 時は AZ 分散)
   b. 全 AZ 失敗 → 同 AZ でもリトライ
   c. 全リトライ失敗 → 全インスタンス終了して exit 1
```

### 知見

> **SNO と Spot は本質的に相性が悪い**

- SNO は単一ノード → Spot reclaim = 即クラスタ全停止
- OpenShift インストールには 30-60 分かかり、Spot の中断リスクに長時間さらされる
- `m8i` (新しいインスタンスファミリー) は特に容量が限られている
- Spot で ~68% 節約 ($0.17 vs $0.54/hr) だが、中断による再デプロイコストで帳消しになるリスク

### 推奨事項
1. **複数インスタンスタイプのフォールバック**: `m8i.2xlarge` → `m7i.2xlarge` → `m6i.2xlarge`
2. **リージョン選択**: 容量の多いリージョンを優先 (`ap-northeast-1` は比較的安定)
3. **On-Demand フォールバック**: Spot が全 AZ で失敗した場合
4. 検証が完了したら即 `99-cleanup.sh` を実行してコスト節約

---

## 7. DNS アーキテクチャ

### 必要な DNS ゾーン

| ゾーンタイプ | ドメイン | 用途 |
|---|---|---|
| **Public** | `example.com` | 外部からの API/Console アクセス |
| **Private** (自動作成) | `sno.example.com` | VPC 内部の API/Ingress 解決 |

### DNS レコード構成

| レコード | Public Zone | Private Zone |
|---|---|---|
| `api.<cluster>.<domain>` | ALIAS → Ext NLB | ALIAS → Int NLB |
| `api-int.<cluster>.<domain>` | — | ALIAS → Int NLB |
| `*.apps.<cluster>.<domain>` | A → Master IP (SNO) / ALIAS → Ext NLB (Compact) | A → Master Private IP (SNO) |

### Private Hosted Zone が必須な理由

OpenShift の Ingress Operator は `kubernetes.io/cluster/<infra-id>=owned` タグが付いた Private Hosted Zone を自動検出する。これがないと:
```
ingress: DNSReady=False (FailedZones: The record failed to provision
in some zones: [{ map[Name:sno-xxx-int kubernetes.io/cluster/sno-xxx:owned]}])
```

### 以前の api-int タイミング問題 (NLB 導入前)

NLB を使用しない初期実装では、`api-int` の DNS 切り替えタイミングが問題だった:
1. Master 起動直後 (0-2分): `api-int` → Bootstrap IP (MCS port 22623 から ignition 取得)
2. Ignition 取得後 (2分以降): `api-int` → Master IP (bootkube.sh が API port 6443 に到達)

**NLB を導入することでこの問題を根本解決**: Bootstrap と Master の両方を NLB Target Group に登録し、ヘルスチェックで自動的に切り替え。

---

## 8. NLB (Network Load Balancer) アーキテクチャ

### NLB 構成

| NLB | スキーム | ポート | Target Group | ヘルスチェック |
|---|---|---|---|---|
| **Ext NLB** | internet-facing | 6443 | api (ip-type) | HTTPS /readyz :6443 |
| **Int NLB** | internal | 6443 | api (ip-type) | HTTPS /readyz :6443 |
| | | 22623 | svc (ip-type) | HTTPS /healthz :22623 |
| **(Compact のみ)** | | 443 | ingress-https | TCP :443 |
| | | 80 | ingress-http | TCP :80 |

### Target 登録フロー
1. Bootstrap 起動 → **全 TG に Bootstrap IP 登録** (ExtAPI, IntAPI, IntSvc)
2. Master 起動 → **全 TG に Master IP 追加登録**
3. bootstrap-complete → **Bootstrap を全 TG から除去** → Bootstrap インスタンス終了

---

## 9. Ignition 配布メカニズム

### EC2 user-data の 16KB 制限

| Ignition ファイル | サイズ | 配布方法 |
|---|---|---|
| `bootstrap.ign` | ~320KB | S3 にアップロード → presigned URL → リダイレクト ignition |
| `master.ign` | ~1.7KB | EC2 user-data に直接指定 |

### Bootstrap Ignition のリダイレクト

```json
{
  "ignition": {
    "version": "3.1.0",
    "config": {
      "merge": [{
        "source": "https://s3.amazonaws.com/<bucket>/bootstrap.ign?X-Amz-..."
      }]
    }
  }
}
```

- Presigned URL の有効期限: **2 時間** (インストール完了には十分)
- `master.ign` は MCS (Machine Config Server, port 22623) へのリダイレクトのみ含む

### Ignition 生成コマンド

| コマンド | 用途 | 出力 |
|---|---|---|
| `create ignition-configs` | Bootstrap Node 方式 (UPI で使用) | `bootstrap.ign`, `master.ign`, `worker.ign` |

---

## 10. ストレージアーキテクチャ

### サポートするストレージバックエンド

環境変数でストレージを選択可能:

```bash
# EFS + Ceph、Ceph をデフォルトに
ENABLE_EFS=true ENABLE_CEPH=true DEFAULT_STORAGE=ceph ./run-all.sh
```

| バックエンド | StorageClass | VolumeMode | AccessMode | 特徴 |
|---|---|---|---|---|
| **EBS gp3** | `gp3-csi` | Block | RWO | デフォルト。EBS CSI Driver 自動構成 |
| **EFS** | `efs-sc` | Filesystem | RWX | NFS。低コスト。動的プロビジョニング対応 |
| **Rook-Ceph** | `rook-ceph-block` | Block | RWO/RWX | CSI COW Clone。高速クローン |
| **FSx OpenZFS** | (手動) | Filesystem | RWX | 高コスト。動的プロビジョニング不可 |

### EBS gp3 の最適化

#### cloneStrategy の設定

EBS CSI Driver のデフォルト cloneStrategy は `snapshot` だが、これは EBS Snapshot API を使用し**極めて遅い** (588s)。

```bash
# copy (host-assisted) に変更 → 6.1x 高速化
oc patch storageprofile gp3-csi --type merge \
  -p '{"spec":{"cloneStrategy":"copy"}}'
```

> `csi-clone` は EBS CSI Driver PR#2716 でマージ済みだが v1.55.0 時点で未リリース。

#### IOPS のライブ変更

gp3 ボリュームは**稼働中のまま IOPS/Throughput を変更可能**:
```bash
# インストール時: 6000 IOPS / 1000 MB/s (高速)
# インストール後: 3000 IOPS / 125 MB/s (コスト削減)
aws ec2 modify-volume --volume-id $VOL --iops 3000 --throughput 125
```

月額節約: ~$15/月 (IOPS 3000削減分) + ~$35/月 (throughput 875削減分)

### EFS の構成ポイント

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: efs-sc
provisioner: efs.csi.aws.com
parameters:
  provisioningMode: efs-ap
  fileSystemId: "fs-xxx"
  directoryPerms: "777"
  uid: "107"         # ← qemu ユーザー (必須)
  gid: "107"         # ← qemu グループ (必須)
  basePath: "/dynamic_provisioning"
mountOptions:
  - tls
  - iam
  - noresvport       # ← EFS では必須
  - rsize=1048576
  - wsize=1048576
```

**必須設定の理由**:
- `uid=107` / `gid=107`: KubeVirt の VM は qemu ユーザー (UID 107) でディスクにアクセス。設定なしでは `operation not permitted`
- `noresvport`: EFS は reserved port を要求しない。このオプションがないと接続失敗の可能性
- `throughput-mode: elastic`: バースト時の性能を確保

### Rook-Ceph の構成

```yaml
# CephCluster (SNO 用)
spec:
  mon:
    count: 1                    # SNO: 1, Compact: 3
    allowMultiplePerNode: true  # Compact + host networking 時は false 必須
  mgr:
    count: 1
  resources:
    osd:
      requests:
        cpu: "500m"
        memory: "4Gi"           # デフォルト 1Gi → 4Gi で Read +29%
      limits:
        memory: "4Gi"
  storage:
    config:
      osdsPerDevice: "1"
      tuneDeviceClass: "true"   # デバイスクラス自動検出 → BlueStore 最適化
    devices:
    - name: "nvme1n1"           # OSD 用 EBS Volume (/dev/xvdf → nvme1n1)
  # CephBlockPool: replicated.size=1 (SNO) or 3 (Compact)
```

**重要**: OSD 用 EBS は `/dev/xvdf` でアタッチするが、Nitro インスタンスでは `nvme1n1` として認識される。

### Rook-Ceph チューニング知見

| チューニング | 効果 (実測) | コスト | 判定 |
|---|---|---|---|
| OSD メモリ 4Gi + tuneDeviceClass | Seq Read +29%, Max Read IOPS +12% | $0 | ✅ 採用 |
| OSD IOPS 6000 (gp3) | **改善なし** (実測で確認) | +$15/月/node | ❌ 不要 |
| Host Networking | OpenShift SCC が拒否 | $0 | ⚠️ SCC 変更要 |
| WAL/DB 分離 (同 gp3) | +5-10% (理論値) | +$5/月/node | ❌ 不要 |

> **Ceph RBD の Random Write (166 IOPS) はこの構成での実質上限。** ボトルネックは gp3 IOPS ではなく Ceph の書き込みパス自体のオーバーヘッド (BlueStore journal → replication → commit)。VM ワークロードでは virtio Write-Back キャッシュにより、アプリレベルでは直接ボトルネックにならない。

### EFS vs FSx OpenZFS の構成差異

AWS のマネージド NFS サービスとして、EFS の他に FSx for OpenZFS も RWX 対応の候補となる。EFS は NFS v4.1 ベースで低コスト、FSx OpenZFS は ZFS ベースで高スループットが期待できるため、VM ストレージとしての適性を比較した。

| 設定項目 | EFS | FSx OpenZFS |
|---|---|---|
| `noresvport` | **必須** | **使用不可** (access denied) |
| `no_root_squash` | 不要 | **必須** (デフォルト off) |
| `uid/gid=107` | **必須** (qemu) | 不要 (no_root_squash) |
| SG ポート | TCP 2049 | TCP/UDP 111, 2049, 20001-20003 |
| CDI 動的プロビジョニング | ✅ (EFS CSI) | ❌ (NFS CSI mount 不可) |
| NFS バージョン | v4.1 (TLS) | v3 |
| CSI Driver | `efs.csi.aws.com` | `nfs.csi.k8s.io` (汎用) |

---

## 11. VM クローンベンチマーク

### テスト条件
- **テストイメージ**: Fedora Cloud (`quay.io/containerdisks/fedora:latest`)
- qcow2 形式、論理サイズ 5.7GB、実データ 719MB (sparse)
- クラスタ: SNO, m8i.2xlarge (Spot), ap-northeast-1d

### 結果サマリー

| # | Storage | Import | Clone | Boot | **Total** | vs Default |
|---|---|---|---|---|---|---|
| 1 | EBS gp3 (snapshot) | 74s | 588s | 6s | **594s** | baseline |
| 2 | EBS gp3 (copy) | 85s | 93s | 4s | **97s** | 6.1x ⬆ |
| 3 | EFS (Elastic) | 43s | 50s | 0s | **50s** | 11.9x ⬆ |
| 4 | FSx OpenZFS | 33s | ~18s* | — | **~51s** | 11.6x ⬆ |
| 5 | **Rook-Ceph (RBD)** | 32s | **6s** | 11s | **🏆 17s** | **34.9x ⬆** |

### 各ストレージの特性

- **EBS snapshot clone**: EBS Snapshot API を使用。API 側の処理時間が大きく 588s。CDI はスナップショット完了を待機
- **EBS copy (host-assisted)**: CDI がファイルコピーで実行。追加コスト $0 で 6 倍改善
- **EFS**: Filesystem モードのため CDI クローンが完了した時点で即座に起動可能 (Boot 0s)
- **Rook-Ceph**: CSI Clone (Copy-on-Write) — RBD のスナップショットを利用しデータコピー不要。**6 秒で完了**
- **FSx OpenZFS**: CDI 動的プロビジョニング不可のため raw cp で測定

### IOPS アップグレードの効果

| IOPS | Clone 時間 | 月額追加 | 改善率 |
|---|---|---|---|
| 3,000 (デフォルト) | 97s | $0 | baseline |
| 6,000 | 92s | +$36/月 | 5% |

> **結論**: IOPS 追加は費用対効果が低い。`cloneStrategy=copy` のみで十分。

---

## 12. VM 内 I/O パフォーマンス

### 測定方法
```bash
# Sequential Write (1MB × 256 = 256MB)
dd if=/dev/zero of=/var/tmp/bench.dat bs=1M count=256 oflag=direct conv=fsync

# 4K Random Write (4KB × 10000 = 40MB)
dd if=/dev/zero of=/var/tmp/bench4k.dat bs=4K count=10000 oflag=direct conv=fsync
```

### 結果

| テスト | EBS gp3 (Block) | Rook-Ceph (RBD) | EFS Elastic (NFS) |
|---|---|---|---|
| Sequential Write (1M) | **645 MB/s** | 181 MB/s | 57 MB/s |
| 4K Write | **4.2 MB/s** (~1,050 IOPS) | 1.2 MB/s (~300 IOPS) | 457 KB/s (~114 IOPS) |

### 分析
- **EBS 645 MB/s**: gp3 理論値 125 MB/s を超えるのは VM 内 Write-Back キャッシュ (virtio) の効果
- **Rook-Ceph**: EBS + Ceph レイヤーの二重化でオーバーヘッド。EBS の 28%
- **EFS**: NFS write + fsync のレイテンシがボトルネック
- **4K IOPS**: EBS (1050) > Ceph (300) > EFS (114)
- **Rook-Ceph は EFS の 3.2倍** の sequential write 性能。Block モードの利点

### fio ベンチマーク (Pod レベル, direct=1)

**環境**: Compact 3ノード (m8i.2xlarge), fio 3.6, PVC 10Gi (Filesystem mode)

| テスト | EBS gp3 | Ceph (tuned) | 比率 |
|---|---|---|---|
| Seq Write (1M) | **133 MB/s** | 89 MB/s | EBS 1.5× |
| Seq Read (1M) | 126 MB/s | **297 MB/s** | Ceph 2.4× |
| Rand Write (4K, depth=32) | **1,139 IOPS** | 170 IOPS | EBS 6.7× |
| Rand Read (4K, depth=32) | **1,827 IOPS** | 603 IOPS | EBS 3.0× |
| Max Write IOPS (4K, j=4, d=32) | **3,198** | 583 | EBS 5.5× |
| Max Read IOPS (4K, j=4, d=32) | **3,199** | 2,470 | EBS 1.3× |

> Ceph Seq Read が EBS を上回るのは BlueStore リードキャッシュの効果。詳細は `docs/storage-benchmark-results.md` Section 2.4-7 参照。

---

## 13. コスト分析と最適化

### 月額コスト比較

| コンポーネント | SNO コスト | 備考 |
|---|---|---|
| m8i.2xlarge (Spot) | ~$130/月 | $0.17/hr × 24h × 30d |
| m8i.2xlarge (On-Demand) | ~$392/月 | $0.544/hr × 24h × 30d |
| EBS gp3 120GB | $11.52/月 | $0.096/GB |
| EBS IOPS (3000 追加) | $15/月 | $0.005/IOPS/月 × 3000 |
| Route 53 (2 zones) | $1/月 | $0.50/zone |
| **NLB (2台)** | **~$32/月** | ~$16/NLB |
| EFS (使用量課金) | ~$2.40/月 | ~10GB × $0.24/GB |
| Ceph OSD (50GB gp3) | $4.80/月 | $0.096/GB |
| **FSx OpenZFS (64GB)** | **~$80/月** | 非推奨 |

### ストレージ込み総合コスト

| Storage | コスト/月 | 算出根拠 |
|---|---|---|
| **EBS gp3 のみ** | **$11.52** | 120GB × $0.096/GB |
| **EFS Elastic** | **~$2.40** | 使用量課金 |
| **Rook-Ceph** | **~$16.32** | root EBS $11.52 + OSD 50GB $4.80 |
| **FSx OpenZFS** | **~$80** | ストレージ $6.14 + throughput $73.73 |

### コスト最適化テクニック

1. **IOPS ライブ変更**: インストール時 6000→完了後 3000 に削減 (月~$15節約)
2. **Throughput ライブ変更**: 1000→125 MB/s (月~$35節約)
3. **Bootstrap の即時削除**: bootstrap-complete 後に即座に terminate (On-Demand ~$0.06)
4. **自動クリーンアップ**: EventBridge Scheduler で深夜に自動削除

### Block + RWX オプション (Live Migration 用)

| サービス | Block | RWX | 月額コスト |
|---|---|---|---|
| EBS gp3 | ✅ | ❌ RWO | $0.096/GB |
| EBS io2 Multi-Attach | ✅ | ⚠️ 同AZ | $0.125/GB + $0.065/IOPS |
| EFS | ❌ FS | ✅ | $0.24/GB |
| FSx ONTAP (iSCSI) | ✅ | ⚠️ | $80+/月 |
| **Rook-Ceph (OSS)** | ✅ | ✅ | **EBS コストのみ** |
| ODF (Red Hat) | ✅ | ✅ | EBS + ライセンス |

> **SNO では Block+RWX 不要** (Live Migration なし)。マルチノードでは Rook-Ceph が最安。

---

## 14. クリーンアップと自動化

### 手動クリーンアップ (`99-cleanup.sh`)

削除順序（依存関係を考慮）:
1. EC2 インスタンス (Bootstrap + Master)
2. Ceph OSD EBS ボリューム (インスタンス terminate 待ち後)
3. **Classic ELB** (OpenShift が作成した ELB。NLB とは別に存在する場合あり)
4. NLB Listeners → NLB 本体 → Target Groups
5. DNS レコード (Public Zone + Private Zone)
6. Private Hosted Zone
7. S3 バケット (bootstrap ignition + image-registry)
8. IAM ユーザー (OpenShift CCO 作成分) → IAM Role → Instance Profile
9. Security Group (ENI 解放待ち: 15s + リトライ)
10. Subnet (Multi-AZ 対応)
11. Route Table (association 解除 → 削除)
12. Internet Gateway (detach → 削除)
13. EFS (mount target 削除 → 30s 待ち → filesystem 削除)
14. VPC

> **注意**: OpenShift の Service (type=LoadBalancer) が Classic ELB を作成することがある。これが残存すると ENI が解放されず、IGW detach → VPC 削除がブロックされる。`aws elb describe-load-balancers --query 'LoadBalancerDescriptions[?VPCId==`<vpc-id>`]'` で確認。

### 自動クリーンアップ (`schedule-cleanup.sh`)

EventBridge Scheduler を使用して**コスト最大の EC2 と NLB** を自動削除:

```bash
# 今夜 0:00 に自動削除
./schedule-cleanup.sh

# 特定の時刻に設定 (JST)
./schedule-cleanup.sh 23:30

# キャンセル
./schedule-cleanup.sh --cancel
```

**仕組み**:
- EventBridge Scheduler で `at()` 式を使用
- `aws-sdk:ec2:terminateInstances` と `aws-sdk:elasticloadbalancingv2:deleteLoadBalancer` を直接呼び出し
- 実行後にスケジュール自体を自動削除 (`--action-after-completion DELETE`)
- 残りのリソース (VPC, SG 等) は `99-cleanup.sh` で手動削除 (無料なので急がない)

### IAM ユーザーのクリーンアップ

OpenShift の Cloud Credential Operator (CCO) がインストール中に `<infra-id>-*` パターンの IAM ユーザーを作成する。クリーンアップでは:
1. Access Keys 削除
2. Inline Policies 削除
3. Managed Policies detach
4. ユーザー本体削除

---

## 15. トラブルシューティング

### EBS Snapshot Clone が遅い (588s)
- **原因**: デフォルトの `cloneStrategy=snapshot` が EBS Snapshot API を使用
- **解決**: `cloneStrategy=copy` に変更 → 97s (6.1x 改善)

### EFS で VM が起動しない (`operation not permitted`)
- **原因**: StorageClass に `uid=107` / `gid=107` が未設定
- **解決**: qemu ユーザー用の uid/gid を StorageClass パラメータに追加

### FSx OpenZFS で `access denied by server`
- **原因**: `noresvport` マウントオプション。FSx は reserved port を要求
- **解決**: `noresvport` を削除

### FSx OpenZFS で CDI 動的プロビジョニング不可
- **原因**: NFS CSI driver の controller pod が `mount.nfs: Operation not permitted`
- **解決**: 静的 PV のみ使用可能。FSx は非推奨

### Ingress `DNSReady=False`
- **原因**: Private Hosted Zone が未作成、またはタグ不足
- **解決**: `kubernetes.io/cluster/<infra-id>=owned` タグ付きの Private Zone を作成

### Security Group 削除失敗
- **原因**: NLB/EC2 の ENI がまだ解放されていない
- **解決**: 15s 待機 + 3回リトライ (10s 間隔)

### Bootstrap-in-Place の `busy partitions` エラー
- **原因**: `install-to-disk` が起動ディスク (`/dev/nvme0n1`) に書き込もうとするが、そのディスクから boot しているため busy
- **解決**: Bootstrap Node 方式に移行

### EBS CSI Clone (`csi-clone`) が動作しない
- **原因**: EBS CSI Driver v1.55.0 時点で CSI Volume Clone 未サポート (PR#2716 マージ済み・未リリース)
- **解決**: `cloneStrategy=copy` を使用

### gp3 IOPS 変更の cooldown
- **原因**: EBS ボリュームは modify-volume 後に **6時間の cooldown** が必要
- **解決**: ベンチマーク時は cooldown を考慮してテスト順序を計画

### Rook-Ceph Host Networking が OpenShift で動作しない
- **原因**: OpenShift SCC (Security Context Constraint) が `hostNetwork` を拒否
- **解決**: `rook-ceph` SCC に `allowHostNetwork: true` を追加。セキュリティ影響を要検討
- **注意**: `allowMultiplePerNode: true` と `host networking` は併用不可（ポート競合）

### Classic ELB が VPC 削除をブロック
- **原因**: OpenShift Service が作成した Classic ELB が `99-cleanup.sh` で削除されず残存。ELB の ENI が IGW detach/VPC 削除をブロック
- **解決**: `aws elb describe-load-balancers` で VPC 内の Classic ELB を確認・削除してから VPC を削除

---

## 16. 設計上の注意点と教訓

### Nested Virtualization と Spot Instance
- IPI で Nested Virt を後から有効化する場合、インスタンスの stop/start が必要
- Spot Instance は `one-time` タイプのため stop/start 不可
- **教訓**: Spot + Nested Virt が必要な場合は UPI で起動時に有効化すべき。IPI では On-Demand のみ対応

### DNS 手動切り替えの問題
- Bootstrap → Master への api-int DNS を sleep 後に手動切り替える方式は不安定
- **教訓**: NLB を使用してヘルスチェックベースの自動切り替えが安全。本プロジェクトでは NLB を採用

### Bootstrap-in-Place の制限
- `openshift-install create single-node-ignition-config` で自己完結型 ignition を生成する方式
- `install-to-disk` が起動ディスクへの書き込み時に "busy partitions" エラーが発生
- **教訓**: RHCOS は起動中のディスクに対して自身をインストールできない。Bootstrap Node 方式を採用

### FSx for OpenZFS の制約
- 64 MB/s throughput の最小構成で ~$80/月と高コスト
- NFS CSI driver の controller pod が `mount.nfs: Operation not permitted` で CDI 動的プロビジョニング不可
- **教訓**: AWS マネージド NFS は Kubernetes CSI との互換性に注意。EFS を推奨

---

## 17. 推奨構成と今後の改善案

### ユースケース別推奨

| ユースケース | 推奨ストレージ | 理由 |
|---|---|---|
| **高速クローン + Block I/O** | **🏆 Rook-Ceph** | Clone 6s (CSI COW)、Block+RWX。追加コスト $4.80/月 |
| **SNO 検証環境 (簡素)** | EBS gp3 + copy | 追加コンポーネント不要、最高 I/O |
| **大量 VM プロビジョニング** | Rook-Ceph or EFS | Ceph: 17s total、EFS: 50s total |
| **本番ワークロード (高 IOPS)** | EBS gp3 + copy | I/O 性能最高、スナップショット対応 |
| **マルチノード + Live Migration** | Rook-Ceph on EBS | Block + RWX 対応、OSS |

### 総合スコア

| Storage | Clone 速度 | VM I/O | コスト | Block+RWX | **総合** |
|---|---|---|---|---|---|
| **Rook-Ceph** | ⭐⭐⭐ (6s) | ⭐⭐ (181 MB/s) | ⭐⭐ ($16.32) | ✅ | **🏆 最優秀** |
| EBS gp3 (copy) | ⭐ (97s) | ⭐⭐⭐ (645 MB/s) | ⭐⭐ ($11.52) | ❌ | I/O 重視向け |
| EFS | ⭐⭐ (50s) | ⭐ (57 MB/s) | ⭐⭐⭐ ($2.40) | ✅ | コスト重視向け |
| FSx OpenZFS | ⭐⭐ (51s) | — | ⭐ ($80) | ✅ | **非推奨** |

### 今後の改善案

1. **On-Demand をデフォルトに**: SNO では Spot のリスクが大きすぎる
2. **複数インスタンスタイプ対応**: `INSTANCE_TYPES="m8i.2xlarge,m7i.2xlarge,m6i.2xlarge"` でフォールバック
3. **インストール後に Spot 移行**: On-Demand でインストール → Spot に volume 移行 (要調査)
4. **Spot Interruption Handler**: Spot 中断通知を監視して事前にドレイン
5. **HyperConverged CR の作成順序**: ストレージバックエンド構成完了後に作成することで、boot source catalog が正しい StorageClass にインポートされることを保証（実装済み）
6. **NLB のコスト最適化**: SNO では NLB を使わず直接 A レコードに戻す選択肢（SG で十分な場合）
7. **Ceph OSD チューニング (実装済み)**: OSD メモリ 4Gi + tuneDeviceClass で Read 性能 +12-29% 改善 (コスト $0)
8. **Classic ELB のクリーンアップ**: `99-cleanup.sh` に OpenShift が作成した Classic ELB の削除を追加すべき

---

## 付録: クイックリファレンス

### デプロイ

```bash
cd upi

# SNO (デフォルト)
./run-all.sh

# SNO + EFS
ENABLE_EFS=true DEFAULT_STORAGE=efs ./run-all.sh

# SNO + Rook-Ceph
ENABLE_CEPH=true DEFAULT_STORAGE=ceph ./run-all.sh

# Compact 3-node
CLUSTER_TOPOLOGY=compact ./run-all.sh

# クリーンアップ
./99-cleanup.sh

# 自動クリーンアップ (今夜 0:00)
./schedule-cleanup.sh
```

### 主要環境変数

| 変数 | デフォルト | 説明 |
|---|---|---|
| `CLUSTER_TOPOLOGY` | `sno` | `sno` or `compact` |
| `INSTANCE_TYPE` | `m8i.2xlarge` | EC2 インスタンスタイプ |
| `BASE_DOMAIN` | `example.com` | Route 53 ベースドメイン |
| `ENABLE_EFS` | `false` | EFS を構成 |
| `ENABLE_CEPH` | `false` | Rook-Ceph を構成 |
| `CEPH_OSD_SIZE` | `200` | Ceph OSD ボリューム (GB)。トポロジー依存: SNO=250, Compact=100/node |
| `DEFAULT_STORAGE` | `ebs` | デフォルト StorageClass |

### OpenShift Virtualization の StorageProfile 最適化

```bash
# EBS: cloneStrategy を copy に変更 (必須)
oc patch storageprofile gp3-csi --type merge \
  -p '{"spec":{"cloneStrategy":"copy"}}'
```
