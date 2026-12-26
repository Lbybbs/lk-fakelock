# MTK LK 伪回锁修补（绿厂系）

> **本项目完全免费公开，禁止倒卖；如果你为它付过钱，说明你被骗了，请退款并举报。**
> 作者：**Lbybbs（酷安 @Awa昴）** ｜ 仓库：https://github.com/Lbybbs/lk-fakelock
> 许可：脚本 MIT / 文档 CC BY-NC-SA 4.0 ｜ 转载二改请保留署名与仓库地址。

把 OPPO / OnePlus / Realme（天玑平台）的原厂 `lk.img` 改成「伪回锁」镜像：
让系统认为设备已回锁（`verifiedbootstate` 绿色），同时顺手去掉橙字警告、UFS 写保护（效果待真机确认）和深刷授权检查。

思路参考开源实现 [`lk-universal-patch`](https://github.com/wangyishanjiadao/lk-universal-patch)
的「绿厂系修补 / 通用修补工具.cpp」：**不写死偏移，按 AArch64 指令语义定位**，同一份脚本适配多套构建。

## 用法

```sh
python3 patch_fakelock.py lk.img                   # 输出 lk_fakelock.img
python3 patch_fakelock.py lk.img --check           # 只体检，不写文件
python3 patch_fakelock.py lk.img --only lock,wp    # 只做部分类别
python3 patch_fakelock.py lk.img --only lock,orange,wp,deep   # 连 deep 一起（不推荐）
python3 patch_fakelock.py lk.img --verify ref.img  # 与参照镜像逐字节比对
```

只依赖 Python 3.6+，不需要 capstone。

## 补丁点

| # | 类别 | 识别特征 | 改法 |
|---|---|---|---|
| 1 | lock | `adrp; ldr wN,[xN,#imm]; cmp wN,#3; b.hi` | `ldr` → `mov wN,#0` |
| 2 | lock | 函数头 8 条内 `bl; cmp w0,#3; b.hi` | `bl` → `mov w0,#0` |
| 3 | lock | 同一全局变量的 `paciasp; adrp; ldr w0; ret` getter | → `mov w0,#0; ret` |
| 4 | lock | `mov w1,#1; add x0,sp,#X; str; bl; …; cset w0` | 打桩 `bl` 目标返回 0 |
| 5 | lock | `cmp wN,#0; csel wD,wA,wB,eq; mov x0,xR; bl` | `csel` → `mov wD,wA` |
| 6 | lock | `cmp wN,#3; cset wM; str wM,[xK]` | 函数头 → `mov w8,#1; str w8,[x0]; mov w0,#0; ret` |
| 7 | orange | `cmp wN,#2; b.cond`（状态来自全局变量、前面有 `cmp #1`） | `b.cond` → 同目标 `b` |
| 9 | wp | ioctl 函数内 `ldr wN,[sp,#X]; cbz wN` | `ldr` → `mov wN,#1` |
| 10 | wp | `mov w0,#0x120 … movk #0xc200` 之间的 `ldr w2` | → `mov w2,#0` |
| 11 | deep | `bti c; mov w3,w0; cmp w0,#2; b.lo` | `b.lo` → 同目标 `b` |
| 12 | deep | `bl2_ext` 内 `stp; mov x29,sp; bl; bl; and w0,w0,#1` | 打桩第 2 个 `bl` 目标返回 0（**规则最虚，默认不做**） |

每个补丁点都同时识别「待补」和「已补」两种形态：**已经打过补丁的镜像会全部报「已存在」、改写 0 字节**，
重复运行安全，不会因为补丁点消失而跑去找别的函数乱打。

## 语料验证（2026-12-26，29 张欧加系 lk）

把 29 张原厂 lk（Find X5 Pro ~ X10、Pad 2~6、Reno 13~17、K15、Ace 系列、真我 Neo7 / GT7 等）
全部跑了一遍结构扫描，结论：

| 检查项 | 结果 |
|---|---|
| 带 `Bypass Write Protect` 字符串 | 29/29 |
| 「闸门」形状命中 | 24/29 |
| 命中函数**真的**引用该字符串 | **0/24** |
| 命中处实际日志串 | `_i2c_bus_id`、`support_chg_time_r`、`battery-lowvol-thr`、`disp_drv`、`CCCI` … |

所以那条规则在 v1.3.0 被删除了。脚本现在宁可少一项，也不打无关函数。

## 严格性（v1.2.0 起）

宁可少打，也不乱打：

- **删掉了「写保护闸门」这条规则（v1.3.0）**：拿 29 张欧加系原厂 lk 验证，
  这条 `and #0xff; cmp #4; b.eq; cmp #1; b.ne; adrp` 的形状在 24 张里都命中，
  **没有一张**命中的函数真的引用了 `Bypass Write Protect`——打的全是 i2c / 充电 / 显示 / CCCI 之类无关函数。
  结论：这条规则是纯误伤，已删除；「恢复写入」现在只保留 UFS `0xC2000120` ioctl 那两条。
  这两条在 29 张语料里都稳定命中同一个 UFS 查询函数，但**它是不是真正的写保护开关，还没实机确认**
  （见下面「效果待验证」）。
- **命中多处就中止**：同一个补丁点如果出现不止一个可信候选，脚本直接报错退出，不替你选。
- **deep 默认不做**：bl2 打桩完全靠指令形状，最容易误伤；`--only` 不写就不执行。
- **安卓端更保守**：菜单 `5` 现在等价 `1+2`（伪装回锁 + 去黄字）；`3`（恢复写入）/`4`（深刷）
  需要单独输入，且会提示建议用 PC 端 Python 版（有严格校验）。

## 验证

拿「已知可用工具」的产出做逐字节比对（该工具在本机 Android 17 上跑不起来，用的是此前实机产出的镜像）：

| 输入镜像 | 补丁点 | 与参照比对 |
|---|---|---|
| `oneplus ACE6Ultra 原厂.img`（buildA） | 12 处 / 67 字节 | 与旧参照差 4 字节：参照里含已删除的「闸门」误打，现在不跟 |
| `一加_Ace_6_至尊版_17.0.2.300_lk.img` | 11 处 / 63 字节 | 与旧参照差 4 字节（同上，闸门那处不再打） |
| `OPPO_Find_X9_Pro_17.0.2.301_lk.img` | 12 处 / 67 字节 | 与旧参照差 4 字节（旧参照含已删除的闸门误打） |
| `一加_Ace_5_至尊版_17.0.1.200_lk.img` | 9 处 / 55 字节 | 无参照；该构建无 csel 与槽位表结构，自动降级 |
| 已打补丁的镜像 | 0 处 | ✅ 12 项全部识别为「已存在」 |

Ace 5 至尊版缺的两项不是 bug：开源实现里也写了「部分构建无参数槽 → 如实降级」。

## 效果待验证

「恢复写入」现在只改 UFS `0xC2000120` ioctl 那两处，反汇编看是 UFS 查询路径，
**不一定是写保护开关**。想确认的话，拿一台能开机的机器（目前只有 Ace6 至尊验证过）：

1. 只打 `--only wp`，刷入；
2. 开机后 `su`，试着往当前槽的 `boot` 写一个字节：
   `dd if=/dev/zero of=/dev/block/by-name/boot_a bs=1 count=1 conv=notrunc`
3. 报 `Read-only file system` / `EPERM` → 这两条没解除写保护；
   能写进去（记得提前备份） → 说明有效。

结果可以开 issue 告诉作者，我们再决定这条规则留还是换。

## 注意

- **没有重签 cert2**：补丁只改载荷字节，不改 MTK 容器的证书区（与参照产出行为一致）。若某机型 preloader 严格校验，
  需要另做 cert2 免重签。
- LK 是高危分区：改动前完整备份 `lk_a` / `lk_b`，备好 BROM/EDL 救砖手段。
- 系统升级可能覆盖 LK，升级后需要重新打补丁。

## 安卓端脚本

`patch_fakelock_android.sh` 是同一套语义定位的纯 sh 版本，在手机上直接跑，默认用户有 `su`：

```sh
sh patch_fakelock_android.sh
# 请输入 LK 镜像的完整路径（例如 /sdcard/lk_b.img）: /sdcard/lk_b.img
# 请选择要修补的类别 → 1 伪装回锁 / 2 去黄字 / 3 恢复写入 / 4 免授权深刷 / 5 全部
sh patch_fakelock_android.sh /sdcard/lk_b.img --check
sh patch_fakelock_android.sh /sdcard/lk_b.img --only lock,wp   # 跳过菜单
```

- 开头会打印「**纯免费公开脚本，禁止倒卖**」的横幅；跑完打印安全警示与免责声明。
- 交互菜单 1~5 选择类别，支持多选（如 `1,3`），回车 = 5（全部）。

- **不依赖 Python / capstone**：用 `od -A n -t u4` 把载荷读成 32 位小端字，awk 里全部用除法/取模做位判断
  （不依赖 gawk 的位函数）。
- **镜像地址由用户提供**：可交互输入，也可以直接给 `/dev/block/by-name/lk_b` 这类设备节点
  （shell 读不了会自动借 `su` 读一份临时副本）。
- **输出默认到脚本所在目录**的 `lk_fakelock.img`；写不进去（比如目标在 `/sdcard`）会自动走 su 拷贝。
- 自动遍历 MTK 容器链找出 `lk` 和 `bl2_ext`，不是简单取"下一段"。
- `--check` / `--only` / `-o` 都有；结尾打印安全警示与免责声明。
- 每个补丁点写入后都会读回校验，全过才报成功。

### 真机验证

在 **OP6547L1 / OPD2513（Android 17 / KernelSU）** 上实测：

| 输入 | 结果 |
|---|---|
| Ace6 17.0.2.300（buildB） | 12 处 / sha256 `6f2fc034…`，与本机 Python 版**完全一致** |
| Ace6 原厂（buildA） | 12 处 / sha256 `9ef9bfc8…`，与 Python 版**完全一致** |
| 已打过补丁的镜像 | 0 处待补，12 项全部识别为「已存在」 |
| `/dev/block/by-name/abl_a`（ELF，非 LK） | 自动借 su 读出 1MB 后正确拒绝（magic 不是 MTK） |

## 署名与防倒卖

脚本里做了四层，按有效程度排：

1. **许可**：`LICENSE`（脚本 MIT）+ `CREDITS.md`（出处致谢）。署名权不可剥夺；
   MIT 要求保留版权声明，抹掉即违约（但 MIT 允许商用，「禁止倒卖」是请求不是条款）。
2. **公开记录**：仓库提交历史 + `SHA256SUMS` 清单 + 发布页哈希，谁先写的查得到。
3. **声明自校验**：`NOTICE` 文本的 8 位哈希写死在脚本里，启动时比对；
   被改动过就打印「免费声明被改动过，这可能不是官方版本」+ 官方地址（不阻塞使用）。
4. **在线清单校验**：启动时用 `curl` 拉 `SHA256SUMS`（5 秒超时），比对本文件哈希；
   对不上就提醒并给出仓库地址；离线或取不到清单则静默跳过。`--no-net` 可禁用。

另外每次生成镜像都会在旁边写 `xxx.img.txt`，记录作者/版本/补丁点数/输入输出哈希，
让出处跟着产物走。

### 分发版（混淆构建）

仓库里放**源码**；对外分发的是构建产物：

```sh
python3 build_dist.py            # -> dist/patch_fakelock_android.dist.sh
```

它把 awk 核心用 gzip + base64 打包，运行时解到临时目录再跑（toybox 的 `base64`/`gzip` 就够）。
外壳的横幅、免费声明、版本号、在线校验保持明文——**声明要看得见，核心不给抄**。

坦白：混淆只挡手滑删改和顺手抄，挡不住真想逆的人；真要较真，删掉声明的人一定会顺手删掉比对。
所以真正管用的是第 1、2 层 —— 许可和公开记录。

### 发布流程

1. 改完源码，`python3 build_dist.py` 生成分发版，把它打印的 sha256 追加进 `SHA256SUMS`；
2. 提交源码 + `SHA256SUMS`（分发版文件可以只放发布页，仓库不发行）；
3. 发布页只挂 `dist/` 产物和它的哈希；
4. 别人改了脚本 → 哈希不在清单里 → 运行时会提示「不是官方版本」。
