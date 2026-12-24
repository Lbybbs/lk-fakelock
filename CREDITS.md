# 出处与致谢

作者：**Lbybbs（酷安 @Awa昴）**
仓库：https://github.com/Lbybbs/lk-fakelock

## 思路参考

- [lk-universal-patch](https://github.com/wangyishanjiadao/lk-universal-patch)
  —— MTK LK 的 AArch64 语义定位思路（「绿厂系修补 / 通用修补工具」）。
  **注意：该仓库未声明许可证（默认保留所有权利），本项目的 Python / sh 实现为独立编写，
  未复制其源码或注释，仅参考了公开的思路与补丁语义。**
- [R0rt1z2/lkpatcher](https://github.com/R0rt1z2/lkpatcher)
  —— MTK LK 容器解析与 cert2 处理相关资料。
- [Lbybbs/oplus-mtk-ufs-write-protect](https://github.com/Lbybbs/oplus-mtk-ufs-write-protect)
  —— 写保护（UFS Boot LU WP）的成因分析与闸门定位。
- 酷安 / 社区里关于欧加系天玑伪回锁的公开讨论帖。

## 关于补丁产出的验证

本项目的补丁点通过以下方式确认，未使用或分发任何第三方闭源工具：

1. 对同一机型「原厂 → 伪回锁」两份镜像做逐字节差异分析，反推补丁语义；
2. 参考上述开源实现的定位规则，用 Python / sh 独立重写；
3. 与实机可用的镜像做逐字节比对，确认产出完全一致（见 README 验证表）。

## 许可

- 脚本：MIT（见 LICENSE）
- 文档：CC BY-NC-SA 4.0

转载、二改请保留作者署名与仓库地址。
