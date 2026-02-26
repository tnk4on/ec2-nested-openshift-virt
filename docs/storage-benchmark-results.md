# OpenShift Virtualization ストレージベンチマーク結果

**測定日**: 2026-02-23
**クラスタ**: SNO (Single Node OpenShift) 4.21.1 on AWS
**インスタンス**: m8i.2xlarge (Spot), ap-northeast-1d
**テストイメージ**: Fedora Cloud (quay.io/containerdisks/fedora:latest)
  - qcow2 形式、論理サイズ 5.7GB、実データ 719MB (sparse)

---

## 1. VM クローンパフォーマンス

OpenShift Virtualization (KubeVirt) の DataVolume クローン性能を比較。
ゴールデンイメージをインポートし、そこからクローン → VM 起動までの時間を測定。

### 1.1 EBS gp3 ベンチマーク

| 項目 | 値 |
|---|---|
| StorageClass | `gp3-csi` (ebs.csi.aws.com) |
| VolumeMode | Block |
| AccessMode | ReadWriteOnce |
| IOPS | 3000 (デフォルト) |
| スループット | 125 MB/s (デフォルト) |

#### クローン戦略別結果

| # | cloneStrategy | Import | Clone | Boot | **Total** | 備考 |
|---|---|---|---|---|---|---|
| 1 | `snapshot` (デフォルト) | 74s | 588s | 6s | **594s** | EBS スナップショット API 使用。極めて遅い |
| 2 | `csi-clone` | — | — | — | **❌ 未対応** | EBS CSI driver PR#2716 マージ済・未リリース (v1.55.0 時点) |
| 3 | `copy` (host-assisted) | 85s | 93s | 4s | **97s** | CDI がファイルコピーで実行。**6.1x 改善** |
| 4 | `copy` + 6000 IOPS | 74s | 88s | 4s | **92s** | IOPS 倍増で ~5% 改善、コスト +$36/月 |

**結論**: `cloneStrategy=copy` が最適。追加コスト $0 で 6倍高速化。

```bash
# 適用方法
oc patch storageprofile gp3-csi --type merge \
  -p '{"spec":{"cloneStrategy":"copy"}}'
```

### 1.2 EFS ベンチマーク

| 項目 | 値 |
|---|---|
| StorageClass | `efs-sc` (efs.csi.aws.com) |
| VolumeMode | Filesystem |
| AccessMode | ReadWriteMany |
| スループットモード | Elastic |
| パフォーマンスモード | General Purpose |

#### StorageClass 設定

```yaml
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: efs-sc
provisioner: efs.csi.aws.com
parameters:
  provisioningMode: efs-ap
  fileSystemId: fs-xxxxxxxxxxxxxxxxx
  directoryPerms: "777"
  uid: "107"        # qemu ユーザー ← 必須
  gid: "107"        # qemu グループ ← 必須
  basePath: "/dynamic_provisioning"
mountOptions:
  - tls
  - iam
  - noresvport      # EFS では必須
  - rsize=1048576
  - wsize=1048576
```

#### 結果

| Import | Clone | Boot | **Total** |
|---|---|---|---|
| 43s | 50s | 0s | **50s** |

- Boot 0s: Filesystem モードのため CDI クローンが完了した時点で即座に起動可能
- EBS (copy) 比 **1.9x 高速**

**重要な設定ポイント**:
- `uid=107` / `gid=107`: qemu ユーザーが NFS ボリュームにアクセスするために必須。
  設定しない場合 `operation not permitted` で VM 起動不可。
- `noresvport`: EFS は reserved port を要求しないため、このオプションが必要。

### 1.3 FSx for OpenZFS ベンチマーク

| 項目 | 値 |
|---|---|
| ファイルシステム | fs-xxxxxxxxxxxxxxxxx |
| デプロイメントタイプ | SINGLE_AZ_1 |
| ストレージ容量 | 64 GB SSD |
| スループット | 64 MB/s |
| プロトコル | NFSv3 |

#### NFS マウント構成

```yaml
# PV 定義（静的プロビジョニング）
spec:
  mountOptions:
    - nfsvers=3
    - rsize=1048576
    - wsize=1048576
    - hard
    # noresvport は使用不可（FSx は reserved port を要求）
  nfs:
    server: fs-xxxxxxxxxxxxxxxxx.fsx.ap-northeast-1.amazonaws.com
    path: /fsx/golden
```

#### FSx NFS エクスポート設定

```json
{
  "Clients": "*",
  "Options": ["rw", "crossmnt", "no_root_squash"]
}
```

`no_root_squash` はデフォルトで無効。有効にしないと NFS マウント時に `access denied` エラー。

#### 結果

| Import | Raw File Copy | Boot | 備考 |
|---|---|---|---|
| 33s | 18s | — | CDI 動的プロビジョニング不可のため raw cp で測定 |

- ファイルコピー速度: 719MB / 18s ≈ **40 MB/s**
- CDI ホストアシストコピーの場合はオーバーヘッド加算で 40-60s と推定

**制約事項**:
- NFS CSI driver の controller pod が `mount.nfs: Operation not permitted` で動的プロビジョニング不可
  → 静的 PV のみ利用可能
- `noresvport` を指定すると `access denied by server` で即座に失敗
- Security Group に TCP/UDP 111, 2049, 20001-20003 が必要（EFS は 2049 のみ）

### 1.4 Rook-Ceph (RBD) ベンチマーク

| 項目 | 値 |
|---|---|
| Rook バージョン | v1.16.5 |
| Ceph バージョン | v19.2.2 |
| StorageClass | `rook-ceph-block` (rook-ceph.rbd.csi.ceph.com) |
| VolumeMode | Block |
| AccessMode | ReadWriteOnce (RWX も可能) |
| OSD | 50GB gp3 EBS (`nvme1n1`) |
| レプリカ数 | 1 (SNO 構成) |

#### CephCluster 構成

```yaml
spec:
  mon:
    count: 1
    allowMultiplePerNode: true
  mgr:
    count: 1
  storage:
    devices:
    - name: "nvme1n1"
  # CephBlockPool: replicated.size=1
```

#### 結果

| Import | Clone | Boot | **Total** |
|---|---|---|---|
| 32s | **6s** | 11s | **17s** |

- Clone 6s: **CSI Clone (COW)** — RBD の Copy-on-Write スナップショットを利用し、データコピー不要で瞬時にクローン作成
- EBS (copy) 比 **5.7x 高速**、EFS 比 **2.9x 高速**
- Block モードのため `cloneStrategy=csi-clone` が自動選択

### 1.5 クローン性能まとめ

| # | Storage | Import | Clone | Boot | **Total** | vs Default |
|---|---|---|---|---|---|---|
| 1 | EBS gp3 (snapshot) | 74s | 588s | 6s | **594s** | baseline |
| 2 | EBS gp3 (copy) | 85s | 93s | 4s | **97s** | 6.1x ⬆ |
| 3 | EFS (Elastic) | 43s | 50s | 0s | **50s** | 11.9x ⬆ |
| 4 | FSx OpenZFS | 33s | ~18s* | — | **~51s** | 11.6x ⬆ |
| 5 | **Rook-Ceph (RBD)** | 32s | **6s** | 11s | **🏆 17s** | **34.9x ⬆** |

---

## 2. VM 内 I/O パフォーマンス

起動した VM 内部から `dd` (oflag=direct) でディスク I/O を測定。
VM のルートディスクが各ストレージバックエンドに配置された状態での実際のワークロード性能。

### 2.1 測定方法

```bash
# Sequential Write (1MB ブロック × 256 = 256MB)
dd if=/dev/zero of=/var/tmp/bench.dat bs=1M count=256 oflag=direct conv=fsync

# 4K Random Write (4KB ブロック × 10000 = 40MB)
dd if=/dev/zero of=/var/tmp/bench4k.dat bs=4K count=10000 oflag=direct conv=fsync
```

- `oflag=direct`: カーネルバッファキャッシュをバイパス
- `conv=fsync`: 書き込み完了を保証
- 測定は `virsh qemu-agent-command` 経由で VM 内部から実行

### 2.2 結果

| テスト | EBS gp3 (Block) | Rook-Ceph (RBD) | EFS Elastic (NFS) |
|---|---|---|---|
| Sequential Write (1M) | **645 MB/s** | 181 MB/s | 57 MB/s |
| 4K Write | **4.2 MB/s** (~1,050 IOPS) | 1.2 MB/s (~300 IOPS) | 457 KB/s (~114 IOPS) |

### 2.3 分析

- **EBS (Block)**: virtio-blk でブロックデバイスとして直接アタッチ → 低レイテンシ
- **Rook-Ceph (RBD)**: Ceph RBD → virtio-blk。EBS の 28% の seq 速度だが、
  EBS の上にさらに Ceph レイヤーが載るため追加オーバーヘッドあり
- **EFS (NFS)**: NFS → qcow2 ファイル I/O → virtio 変換 → I/O 完了の多段オーバーヘッド
- EBS の 645 MB/s は gp3 の理論スループット 125 MB/s を大幅に超えているが、
  これは VM 内の Write-Back キャッシュ (virtio) が効いているため
- **Rook-Ceph は EFS の 3.2 倍の seq write 性能**。Block モードの利点
- EFS の 57 MB/s は NFS write + fsync のレイテンシがボトルネック
- **4K IOPS**: EBS (1050) > Ceph (300) > EFS (114)

### 2.4 fio ベンチマーク (Pod レベル, direct=1)

**測定日**: 2026-02-24
**クラスタ**: Compact 3ノード (m8i.2xlarge), ap-northeast-1
**ツール**: fio 3.6, `direct=1`, 各テスト15秒
**PVC**: 10Gi (Filesystem mode), gp3-csi / rook-ceph-block

#### Sequential I/O (bs=1M, iodepth=1, numjobs=1)

| テスト | EBS gp3 | Rook-Ceph (RBD) | 比率 |
|---|---|---|---|
| Seq Write | **133 MB/s** (133 IOPS) | 90 MB/s (89 IOPS) | EBS 1.5× |
| Seq Read | 126 MB/s (126 IOPS) | **230 MB/s** (230 IOPS) | Ceph 1.8× |

#### Random I/O (bs=4K, iodepth=32, numjobs=1)

| テスト | EBS gp3 | Rook-Ceph (RBD) | 比率 |
|---|---|---|---|
| Rand Write | **1,139 IOPS** (4.6 MB/s) | 166 IOPS (0.7 MB/s) | EBS 6.9× |
| Rand Read | **1,827 IOPS** (7.3 MB/s) | 616 IOPS (2.5 MB/s) | EBS 3.0× |

#### Max IOPS (bs=4K, iodepth=32, numjobs=4)

| テスト | EBS gp3 | Rook-Ceph (RBD) | 比率 |
|---|---|---|---|
| Max Write IOPS | **3,198** (12.5 MB/s) | 592 (2.4 MB/s) | EBS 5.4× |
| Max Read IOPS | **3,199** (12.5 MB/s) | 2,215 (8.9 MB/s) | EBS 1.4× |

#### 2.5 fio 分析

- **EBS gp3**: gp3 のスペック通り (3000 IOPS, 125 MB/s) を Pod レベルから確認
- **Ceph Seq Read が EBS を上回る** (230 vs 126 MB/s): BlueStore のリードキャッシュ効果
- **Ceph Rand Write が最弱** (166 IOPS): EBS → Ceph OSD → BlueStore journal の多段書き込み
- **Ceph Max Read IOPS** (2,215) は EBS の 69%: OSD が同じ gp3 だが Ceph レイヤのオーバーヘッド
- VM 内テスト (Section 2.2) と Pod テストの差異は virtio の Write-Back キャッシュによる

---

## 3. コスト比較

| Storage | 月額コスト | 算出根拠 |
|---|---|---|
| **EBS gp3** | **$11.52** | 120GB × $0.096/GB |
| **EFS Elastic** | **~$2.40** | 使用量課金 (~10GB × $0.24/GB) |
| **Rook-Ceph** | **~$16.32** | root EBS 120GB ($11.52) + OSD用 50GB gp3 ($4.80) |
| **FSx OpenZFS** | **~$80** | 64GB SSD $6.14 + 64 MB/s throughput $73.73 |

> **注意**: Rook-Ceph は EBS の上に構築されるため、ノードの root EBS コストに加えて OSD 用 EBS が必要。
> また Ceph デーモン (mon, mgr, osd, CSI) の CPU/RAM オーバーヘッドも発生する。

### EBS IOPS アップグレードのコスト効果

| IOPS | Clone 時間 | 月額追加 | 改善率 |
|---|---|---|---|
| 3,000 (デフォルト) | 97s | $0 | baseline |
| 6,000 | 92s | +$36/月 | 5% |
| 16,000 | ~85s (推定) | +$130/月 | 12% |

**結論**: IOPS 追加は費用対効果が低い。`cloneStrategy=copy` のみで十分。

---

## 4. AWS Block + RWX オプション

OpenShift Virtualization の Live Migration には Block + RWX が必要。
AWS ネイティブでは安価な選択肢がない。

| サービス | Block | RWX | 月額コスト |
|---|---|---|---|
| EBS gp3 | ✅ | ❌ RWO | $0.096/GB |
| EBS io2 Multi-Attach | ✅ | ⚠️ 同AZ | $0.125/GB + $0.065/IOPS |
| EFS | ❌ FS | ✅ | $0.24/GB |
| FSx ONTAP (iSCSI) | ✅ | ⚠️ | $80+/月 |
| **Rook-Ceph (OSS)** | ✅ | ✅ | **EBS コストのみ** |
| ODF (Red Hat) | ✅ | ✅ | EBS + ライセンス |

**SNO では Block+RWX 不要** (Live Migration なし)。マルチノードでは Rook-Ceph が最安。

---

## 5. EFS vs FSx OpenZFS 構成差異

| 設定項目 | EFS | FSx OpenZFS |
|---|---|---|
| `noresvport` | **必須** | **使用不可** (access denied) |
| `no_root_squash` | 不要 | **必須** (デフォルト off) |
| uid/gid=107 | **必須** (qemu) | 不要 (no_root_squash) |
| SG ports | TCP 2049 | TCP/UDP 111, 2049, 20001-20003 |
| CDI 動的プロビジョニング | ✅ (EFS CSI) | ❌ (NFS CSI mount 不可) |
| NFS バージョン | v4.1 (TLS) | v3 |
| CSI Driver | efs.csi.aws.com | nfs.csi.k8s.io (汎用) |

---

## 6. 推奨構成

| ユースケース | 推奨ストレージ | 理由 |
|---|---|---|
| **高速クローン + Block I/O** | **🏆 Rook-Ceph** | Clone 6s (CSI COW)、Block+RWX。追加コスト $4.80/月 |
| **SNO 検証環境 (簡素)** | EBS gp3 + copy | 追加コンポーネント不要、最高 I/O |
| **大量 VM プロビジョニング** | Rook-Ceph or EFS | Ceph: 17s total、EFS: 50s total |
| **本番ワークロード (高 IOPS)** | EBS gp3 + copy | I/O 性能最高、スナップショット対応 |
| **マルチノード + Live Migration** | Rook-Ceph on EBS | Block + RWX 対応、OSS |

### 適用手順

```bash
# EBS: cloneStrategy を copy に変更
oc patch storageprofile gp3-csi --type merge \
  -p '{"spec":{"cloneStrategy":"copy"}}'

# Rook-Ceph: インストール手順
# 1. OSD 用 EBS ボリュームをアタッチ
# 2. Rook operator: kubectl apply -f crds.yaml common.yaml operator-openshift.yaml
# 3. CephCluster: mon=1, mgr=1, OSD=nvme1n1, replica=1
# 4. StorageClass: rook-ceph-block (rbd.csi.ceph.com)
```

### 総合スコア

| Storage | Clone 速度 | VM I/O | コスト | Block+RWX | **総合** |
|---|---|---|---|---|---|
| **Rook-Ceph** | ⭐⭐⭐ (6s) | ⭐⭐ (181 MB/s) | ⭐⭐ ($16.32) | ✅ | **🏆 最優秀** |
| EBS gp3 (copy) | ⭐ (97s) | ⭐⭐⭐ (645 MB/s) | ⭐⭐ ($11.52) | ❌ | I/O 重視向け |
| EFS | ⭐⭐ (50s) | ⭐ (57 MB/s) | ⭐⭐⭐ ($2.40) | ✅ | コスト重視向け |
| FSx OpenZFS | ⭐⭐ (51s) | — | ⭐ ($80) | ✅ | 非推奨 |

---

## 7. Rook-Ceph チューニング分析

fio ベンチマーク (Section 2.4) で Ceph の Random Write が EBS の 14% (166 vs 1,139 IOPS) と低い。
以下のチューニングにより改善可能。

### 7.1 チューニングポイント

| # | チューニング | 期待効果 | コスト | 難易度 |
|---|---|---|---|---|
| 1 | **OSD メモリ増 + キャッシュ自動調整** | Rand Write 2-3× ⬆ | $0 | 低 |
| 2 | **OSD 用 EBS の IOPS 増** | 全体 1.5-2× ⬆ | +$15-30/月/node | 低 |
| 3 | **Host Networking** | レイテンシ 10-20% ⬇ | $0 | 中 |
| 4 | **tuneDeviceClass=true** | 自動最適化 | $0 | 低 |
| 5 | **WAL/DB 分離** | Rand Write 2-4× ⬆ | +$5/月/node | 高 |

### 7.2 各チューニング詳細

#### ① OSD メモリ増 + BlueStore キャッシュ自動調整

現在の OSD はデフォルトのメモリ要求 (1Gi)。`osd_memory_target` を増やすと BlueStore が自動的にキャッシュを拡大し、特にメタデータ操作と Random Write が改善する。

```yaml
# CephCluster CR に追加
spec:
  resources:
    osd:
      requests:
        cpu: "500m"
        memory: "4Gi"    # 1Gi → 4Gi
      limits:
        memory: "4Gi"
  storage:
    config:
      osdsPerDevice: "1"
      osd_memory_target: "3221225472"  # 3GB (requests - 1GB margin)
```

#### ② OSD 用 EBS の IOPS を増加

OSD 用 gp3 (現在 3000 IOPS) を 6000+ IOPS にすることで、Ceph の書き込みパスが高速化される。

```bash
# 稼働中の OSD EBS ボリュームの IOPS を変更
aws ec2 modify-volume --volume-id $CEPH_OSD_VOL_ID \
  --iops 6000 --throughput 500
```

コスト: +$15/月/OSD (3000 IOPS 追加 × $0.005)

#### ③ Host Networking

Rook の Pod ネットワーク (overlay) を経由するとレイテンシが増加する。Host Networking に切り替えると 10-20% 改善。

```yaml
# CephCluster CR に追加
spec:
  network:
    provider: host
```

> ⚠️ Ceph Pod (OSD/MON/MGR) の rolling restart が発生する。OpenShift 側の再構築は不要。
> replica=3 ならデータロスなし。VM に一時的な I/O 遅延の可能性あり。

#### ④ tuneDeviceClass

Rook が EBS/NVMe のデバイスクラスを検出し、BlueStore の最適なパラメータを自動設定する。

```yaml
# CephCluster CR に追加
spec:
  storage:
    config:
      tuneDeviceClass: "true"
```

#### ⑤ WAL/DB を高速 EBS に分離

Random Write のボトルネックは BlueStore の WAL (Write-Ahead Log) 書き込み。WAL/DB を別の高 IOPS EBS に分離すると劇的に改善する。

```yaml
# 専用 WAL/DB ボリューム (5GB, io2 1000 IOPS)
spec:
  storage:
    devices:
    - name: "nvme1n1"    # データ用 OSD
      config:
        walDevicePath: "/dev/nvme2n1"    # WAL 専用
        dbDevicePath: "/dev/nvme2n1"     # DB 共有
```

コスト: +$5/月/node (5GB io2 + 1000 IOPS)。ただしデバイスアタッチの追加実装が必要。

### 7.3 チューニング結果 (2026-02-24 実測)

適用: ① OSD メモリ 4Gi + ④ tuneDeviceClass

> [!WARNING]
> ③ Host Networking は OpenShift の SCC (Security Context Constraint) が `hostNetwork` を拒否するため適用不可。
> `rook-ceph` SCC に `allowHostNetwork: true` を追加すれば可能だが、セキュリティ影響要検討。

#### Before / After 比較

| テスト | Before | After (①④) | 変化 |
|---|---|---|---|
| Seq Write (1M) | 90 MB/s | 89 MB/s | → 同等 |
| **Seq Read (1M)** | 230 MB/s | **297 MB/s** | **+29% ⬆** |
| Rand Write (4K) | 166 IOPS | 170 IOPS | → 同等 |
| Rand Read (4K) | 616 IOPS | 603 IOPS | → 同等 |
| Max Write IOPS | 592 | 583 | → 同等 |
| **Max Read IOPS** | 2,215 | **2,470** | **+12% ⬆** |

**分析**: Read 系は BlueStore キャッシュ拡大により改善。Write 系は OSD gp3 の物理 IOPS がボトルネックのため変化なし。

### 7.4 WAL/DB 分離の効果見込み

WAL (Write-Ahead Log) と DB (RocksDB) を OSD データデバイスと分離すると、メタデータ書き込みが高速化される。

#### 業界ベンチマーク

| ケース | Rand Write 改善 | 出典 |
|---|---|---|
| HDD OSD + NVMe WAL/DB | **+55%** | Intel/Ceph Blueprint |
| SSD OSD + NVMe WAL/DB (Optane) | **+10-15%** IOPS, **-14%** tail latency | Ceph.io |
| SSD OSD + SSD WAL/DB (同速度) | **+5-10%** | 一般的な報告 |
| BlueStore キャッシュ 8GB | **+15%** rand write, **-50%** tail lat | Ceph.io |

#### 我々のケースでの見込み

現環境: OSD = gp3 SSD (3000 IOPS)

| WAL/DB デバイス | 期待効果 | コスト/月/node | 費用対効果 |
|---|---|---|---|
| **同 gp3 (別 EBS)** | +5-10% (166→175-185 IOPS) | +$5 | ❌ 低い |
| **io2 (3000 IOPS)** | +10-20% (166→185-200 IOPS) | +$20 | ❌ 低い |
| **io2 Block Express (10000 IOPS)** | +30-50% (166→215-250 IOPS) | +$55 | ⚠️ 微妙 |

> [!IMPORTANT]
> **WAL/DB 分離は OSD が HDD の場合に最も効果的**（+55%）。
> 我々のケースは OSD 自体が SSD (gp3) のため、WAL/DB を分離しても書き込みパスの高速化は限定的。

### 7.5 OSD IOPS 6000 テスト結果 (2026-02-24 実測)

OSD EBS を 3000→6000 IOPS / 125→500 MB/s に変更してテスト。

#### 3段階比較

| テスト | Baseline (3000 IOPS) | +OSD 4Gi (3000) | **+6000 IOPS** | 改善 |
|---|---|---|---|---|
| Seq Write | 90 MB/s | 89 MB/s | 89 MB/s | → 同等 |
| Seq Read | 230 MB/s | 297 MB/s | **326 MB/s** | +42% |
| Rand Write (4K) | 166 IOPS | 170 IOPS | **161 IOPS** | → 同等 |
| Rand Read (4K) | 616 IOPS | 603 IOPS | **612 IOPS** | → 同等 |

> [!CAUTION]
> **IOPS を倍増しても Random Write は改善しない。**
> ボトルネックは gp3 の IOPS ではなく、Ceph の書き込みパス自体のオーバーヘッド
> （BlueStore journal → replication → commit）。
> 追加コスト +$15/月/node に対して改善効果がないため、IOPS 増は **不要**。

### 7.6 推奨アクション (全テスト結果に基づく最終版)

| 優先度 | アクション | 効果 (実測) | コスト |
|---|---|---|---|
| ✅ 適用済み | ① OSD 4Gi + ④ tuneDeviceClass | Seq Read +29%, Max Read IOPS +12% | $0 |
| ❌ 効果なし | ② OSD IOPS 6000 | 改善なし (実測で確認) | +$15/月/node |
| ❌ 効果なし | ⑤ WAL/DB 分離 (同 gp3) | +5-10% (理論値) | +$5/月/node |
| ⚠️ 要 SCC 変更 | ③ Host Networking | Latency -10-20% (未テスト) | $0 |

> [!NOTE]
> **Ceph RBD の Random Write (166 IOPS) はこの構成での実質上限。**
> 劇的な改善には io2 Block Express (sub-ms latency) の OSD、
> または NVMe インスタンスストア直接使用が必要だが、コストと複雑さが大幅に増す。
> **VM ワークロードでは virtio Write-Back キャッシュ**により、アプリケーションレベルでは
> この raw 性能が直接ボトルネックになることは少ない。

