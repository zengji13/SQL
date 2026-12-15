[README.md](https://github.com/user-attachments/files/36384196/README.md)
# 电商全链路用户增长、价值分层与留存复购分析（MySQL 8.4 实跑版）

<p align="center">
  <img src="https://img.shields.io/badge/MySQL-8.4.11%20Strict%20Mode-0F2544?style=flat-square&logo=mysql&logoColor=white" alt="MySQL 8.4" />
  <img src="https://img.shields.io/badge/Data%20Scale-98,673%20Users%20%C3%97%20382,287%20Orders-1D5B9E?style=flat-square" alt="Data Scale" />
  <img src="https://img.shields.io/badge/Valid%20GMV-%C2%A55.90%E4%BA%BF-0E9AA7?style=flat-square" alt="Valid GMV" />
  <img src="https://img.shields.io/badge/SQL%20Audit-60%20Statements%20%7C%200%20Errors-15803D?style=flat-square" alt="SQL Audit" />
  <img src="https://img.shields.io/badge/Reconciliation-diff%20%3D%200.00-E05A47?style=flat-square" alt="Reconciliation" />
</p>

> 基于 **98,673 名注册用户 × 382,287 笔交易明细** 的端到端数据分析与数仓工程作品集。  
> 完整打通 **「数据质量稽核 → `ODS → DWD → DWS → ADS` 星型建模 → 获客渠道与双轨漏斗 → RFM 分层、复购分位数与 Cohort 留存 → 商业增收落地」** 全链路闭环。  
> 全流程 **60 条 SQL** 均在 `MySQL 8.4.11`（严格开启 `ONLY_FULL_GROUP_BY` 与 `STRICT_TRANS_TABLES`）下 **0 报错实跑通过**，并同步预存 **38 张结果集 CSV**、**12 张 2× Retina 高清分析图表** 与 **14 页可编辑作品集 PPT**。

---

## 一、核心大盘与关键发现速览

所有分析指标严格遵循**单一事实来源（Single Source of Truth, SSOT）**原则，统一基于底层交易事实表 `fact_orders`（`is_valid_order = 1` 有效成交口径）实时聚合，跨层平账误差严格为 **`0.00`**。

| 业务维度 | 核心指标 | MySQL 8.4 实跑真值 | 核心业务结论 |
| :--- | :--- | :--- | :--- |
| **大盘规模** | 有效成交单数 / 有效 GMV | `343,800` 笔（有效率 `89.93%`）/ **¥5.896 亿** | 剔除 `10.07%` 取消/待付无效单；平均客单价 ¥1,715，注册 LTV ¥5,976 |
| **数据治理** | 跨表预聚合金额口径冲突 | **99.996%**（`98,669 / 98,673` 人不一致） | 原用户表仅 4 人金额与订单明细一致；重构消费指标后实现 `diff = 0.00` 闭环平账 |
| **品类双轮** | 3C 电子 GMV 占比 vs 食品生鲜订单 | 3C 占 **87.09% GMV** / 生鲜订单第 1（`22.2%`） | 平台呈「高频食品生鲜引流（复购最快 31.8 天）+ 高客单 3C 扛营收」格局 |
| **渠道质量** | WeChat LTV & VIP / Referral 复购 | WeChat LTV **¥6,047** / Referral 复购 **84.57%** | WeChat 折扣率偏低（`4.26%`）却孵化出最高 VIP 浓度（`20.84%`）；全渠道补贴 ROI `22.4×` |
| **转化瓶颈** | 纠偏行为漏斗（剔除 3,303 倒挂样本） | 点击→加购 `36.22%` / **加购→成交 `15.67%`** | 渠道/年龄/城市三维下钻偏差均在 `±0.13pp` 内，锁定全站系统性结算流失瓶颈 |
| **RFM 分层** | 强二八格局 & 高客单沉睡唤醒池 | `20.44%` 重要价值客贡献 **49.16% GMV** | `10,652` 名重要保持/挽留沉睡客曾贡献 **¥1.40 亿**（`23.73%` GMV），属 P0 召回池 |
| **复购与留存** | 首单→二单复购周期 / Cohort 拐点 | 中位数 **18.74 天**（均值 `32.50` 天）/ **M8 衰减** | 30 天累计复购 `63.28%`、45 天 `74.91%`；完整观测群体 M1~M7 稳居 ~30%，M8 起断崖下滑 |

---

## 二、数仓分层架构（`ODS → DWD → DWS → ADS`）

```mermaid
flowchart LR
    subgraph ODS["ODS 原始落地层（缓冲入库）"]
        A1["ods_user<br/>98,673 行 · 16 列<br/>GBK 转 UTF-8 · VARCHAR 缓冲"]
        A2["ods_order<br/>382,287 行 · 24 列<br/>UTF-8 BOM 反范式宽表"]
    end

    subgraph DWD["DWD 清洗明细层（星型模型）"]
        B1["fact_orders（事实表 · 唯一真相源）<br/>382,287 行 · 16 列 | PK: order_id<br/>含 is_valid_order / discount_rate + 复合索引"]
        B2["dim_user（用户维表 · 指标重构）<br/>98,673 行 · 24 列 | PK: user_id<br/>废弃原表 3 个失真列，回填真实双口径指标"]
        B3["dim_product（商品维表 · 1:1 去重）<br/>1,000 行 · 11 列 | PK: product_id<br/>剥离冗余长文本，INDEX(category, brand)"]
    end

    subgraph DWS["DWS 主题汇总层（物化宽表）"]
        C1["dws_m3_user_rfm<br/>91,015 行 · 15 列 | PK: user_id<br/>动态基准日 + PERCENT_RANK 防劈桶 + 8 类分群"]
    end

    subgraph ADS["ADS 应用视图层（BI 直连 / 预存）"]
        D1["ads_m2_monthly_growth<br/>月度获客、环比与 LTV"]
        D2["ads_m2_channel_quality<br/>五大渠道四象限质量矩阵"]
        D3["ads_m3_rfm_segment_summary<br/>RFM 8 类人群画像与运营策略"]
        D4["ads_m3_cohort_retention_matrix<br/>12×12 右删失同期群留存热力表"]
    end

    A1 --> B2
    A2 --> B1
    A2 --> B3
    B1 --> B2
    B1 --> C1
    B2 --> D1
    B2 --> D2
    B1 --> D2
    C1 --> D3
    B1 --> D4
    B2 --> D4
```

---

## 三、核心模块洞察与可视化展示

### 模块一：全量数据质量稽核与单一事实来源（SSOT）闭环平账
> 对应脚本：[`sql/01_module1_ods_dwd_modeling.sql`](sql/01_module1_ods_dwd_modeling.sql)

- **6 大维度排雷**：完整排查编码异构（GBK vs UTF-8 BOM）、日期斜杠格式、主键唯一性（0 重复/0 孤儿单）、SKU 属性冲突（1,000 SKU 0 冲突）、促销折扣精确性（None 0% / Coupon 10% / FullDiscount 15% / FlashSale 20% 100% 吻合）及前端埋点逻辑倒挂（3,303 例）。
- **核心稽核发现**：原用户表自带累计次数不一致率达 **83.4%**（`82,270` 人），累计金额不一致率高达 **99.996%**（`98,669` 人，全表仅 4 人一致）。果断弃用失真预聚合列，基于 `fact_orders` 重新聚合回填 `dim_user`，最终验收实现 `diff_total_orders = 0`、`diff_valid_orders = 0`、`diff_valid_gmv = 0.00`。

<p align="center">
  <img src="results/charts/chart01_order_status.png" width="43.3%" alt="全量订单状态分布" />
  <img src="results/charts/chart02_sample5_mismatch.png" width="54.7%" alt="前5用户预聚合金额失真实证" />
</p>

---

### 模块二：获客趋势、渠道四象限评估与双轨转化漏斗
> 对应脚本：[`sql/02_module2_growth_channel_funnel.sql`](sql/02_module2_growth_channel_funnel.sql)

- **增长节奏与渠道质量**：全年拉新 `98,673` 人（月均 `8,223` 人），通过 4 周滚动移动平均窗口函数 `AVG() OVER(ROWS BETWEEN 3 PRECEDING AND CURRENT ROW)` 消除首尾残周噪声；渠道四象限识别 **WeChat** 为高客单（¥1,734）、高 LTV（¥6,047）且低补贴依赖（折扣 `4.26%`）的黑马渠道，**Referral** 复购最高（`84.57%`）且退单率最低（`4.74%`）。
- **双轨漏斗排障**：拆分为「真实交易闭环漏斗」与「纠偏行为漏斗（剔除 3,303 例加购>点击或成交>加购异常样本）」，经渠道 × 年龄段 × 城市线级三维下钻，所有细分群体加购→有效成交率均落在 `15.5%~15.8%`，证实结账体验为全站系统性瓶颈。

<p align="center">
  <img src="results/charts/chart04_channel_quadrant.png" width="44.8%" alt="五大渠道四象限诊断" />
  <img src="results/charts/chart05b_behavior_funnel.png" width="53.2%" alt="纠偏行为转化漏斗" />
</p>

---

### 模块三：RFM 价值分层、复购周期分位数与 Cohort 同期群留存
> 对应脚本：[`sql/03_module3_rfm_repurchase_cohort.sql`](sql/03_module3_rfm_repurchase_cohort.sql)

- **RFM 防劈桶建模**：动态锚定基准日 `MAX(成交日) + 1天 = 2025-01-03`；用 `PERCENT_RANK()` 替代无序 `NTILE(4)` 避免同频次离散劈桶，揭示 `20.44%` 重要价值客户贡献 `49.16%` GMV，四大高 M 客群（`38.15%`）贡献 `83.70%` GMV，且跨模块印证 **WeChat** 渠道 VIP 孵化浓度同样居首（`20.84%` / `38.60%`）。
- **复购分位数 & 右删失 Cohort**：纯 SQL `PERCENT_RANK()` 精准求得首单→二单复购间隔 P25=`6.07` 天、**P50=`18.74` 天**、P75=`45.10` 天、P90=`83.53` 天，锚定「30 天黄金催购窗 + 45 天预警线」；采用 `PERIOD_DIFF()` 严格对齐自然月并剔除 2025-01 仅 2 天右截断脏数据，定位完整周期老客在 **M8~M10** 出现明显衰减拐点。

<p align="center">
  <img src="results/charts/chart06_rfm_pareto.png" width="49%" alt="RFM 8类客户人数与GMV占比对比" />
  <img src="results/charts/chart08a_repurchase_cdf.png" width="49%" alt="首单至二单复购间隔与累计占比" />
</p>
<p align="center">
  <img src="results/charts/chart09_cohort_heatmap.png" width="84%" alt="2024同期群12x12月度消费留存热力矩阵" />
</p>

---

## 四、可落地商业增长建议（按预估 ROI 优先级排序）

| 优先级 | 战略方向 | 核心目标人群 / 瓶颈点 | 落地执行动作与预期收益 |
| :---: | :--- | :--- | :--- |
| **P0** | **高客单沉睡客定向唤醒** | `10,652` 名重要保持 + 重要挽留客（曾贡献 ¥1.40 亿，已失联 110~139 天） | 一对一专属客服回访 + 3C 满减无门槛专享券，仅唤醒 `15%` 即可撬动超 **¥2,000 万**增量 GMV |
| **P1** | **攻克全站结算流失瓶颈** | 加购 → 有效成交仅 `15.67%` & 未付/取消流失 `10.07%` | 上线购物车 24h 降价/库存提醒、一键合并满减与极速支付链路，压缩结账摩擦 |
| **P2** | **生命周期自动化触达引擎** | P50（18.7天）/ P75（45.1天）复购节点 & Cohort M8 老客拐点 | 生鲜/美妆首单用户 15 天推送 3C 跨品类满减券；超 45 天未购自动触发挽留券；满 8 个月推送老客关怀礼 |
| **P3** | **渠道预算结构调优** | WeChat 高 LTV 低补贴 + Referral 高复购低退单 | 优先扩容 WeChat 私域/小程序投放，上线 Referral 老带新阶梯裂变奖励 |

---

## 五、MySQL 8.4 工程实战技能复盘

- **全量脚本严格过检**：`60` 条 SQL 语句在 `ONLY_FULL_GROUP_BY` + `STRICT_TRANS_TABLES` 下 **0 报错**执行完成。
- **高频高阶语法沉淀**：累计实战 `50` 次窗口函数 `OVER()`、`79` 次防除零占比公式 `* 100.0 / NULLIF(..., 0)`、`99` 次 `CASE WHEN` 条件分群与透视转列、`135` 次聚合汇总 `SUM()`。
- **数据工程防坑清单**：GBK/UTF-8 编码无损转换、ODS 文本缓冲防日期报错、`DECIMAL(12,2)` 精确金额、DBeaver 空行断句规避、大表复合索引与 `ANALYZE TABLE`、全流程 `Reconciliation` 平账验收。

---

## 六、仓库目录结构与本地复现指南

```text
├── README.md                                  # 项目总览与可视化成果展示
├── sql/                                       # 核心 MySQL 8.4 全链路脚本（按顺序一键执行）
│   ├── 01_module1_ods_dwd_modeling.sql        # 模块1：建库、6维质量稽核、星型数仓建模与平账验收
│   ├── 02_module2_growth_channel_funnel.sql   # 模块2：月/周增长趋势、渠道四象限/ROI、双轨漏斗与ADS视图
│   └── 03_module3_rfm_repurchase_cohort.sql   # 模块3：DWS RFM物化表、复购分位数、12×12右删失Cohort与对账
├── results/                                   # MySQL 8.4.11 严格模式全量实跑预存成果
│   ├── execution_summary.md                   # 60 条 SQL 实跑状态与 38 张结果集耗时清单
│   ├── all_mysql_results.json                 # 38 张查询结果全量结构化 JSON 缓存
│   ├── csv/                                   # 38 张 UTF-8 BOM CSV 结果表（Excel/BI 可直接打开）
│   └── charts/                                # 12 张 2× Retina 高清分析图表 PNG
├── show/                                      # 可直接汇报的商业分析作品集交付件
│   └── 电商全链路数据分析作品集_MySQL实跑版.pptx   # 14 页 16:9 高清可编辑作品集 PPT
└── data/                                      # 数据说明与轻量抽样（全量原始 CSV 托管于 Releases）
    └── sample/
        ├── user_sample_200.csv                # 用户表 200 行字段结构预览样本（22 KB）
        └── order_sample_200.csv               # 订单表 200 行字段结构预览样本（94 KB）
```

### 如何获取全量原始数据并一键复现？

由于全量原始订单明细 `order.csv`（180 MB）超过 GitHub 单文件 100 MB 限制，遵循数仓工程最佳实践，原始大文件不直接存入 Git 版本历史：

1. **快速预览数据结构与全部实跑结果**：无需下载大文件，直接查看本仓库的 [`data/sample/`](data/sample/)（前 200 行样本）、[`results/csv/`](results/csv/)（38 张完整查询结果）及 [`show/电商全链路数据分析作品集_MySQL实跑版.pptx`](show/电商全链路数据分析作品集_MySQL实跑版.pptx)。
2. **本地完整复现全量 SQL**：
   - 前往本仓库右侧 **[Releases (v1.0)](https://github.com/zengji13/SQL/releases)** 下载全量数据包 `ecommerce_raw_data.zip`（压缩后仅 31.2 MB），解压至本地 `data/` 目录；
   - 使用 **MySQL 8.0+ / DBeaver** 依次执行 `sql/01_module1_ods_dwd_modeling.sql` → `02_module2_growth_channel_funnel.sql` → `03_module3_rfm_repurchase_cohort.sql` 即可 100% 复现全部表、视图与统计指标。

---

*Author: 曾庆杰（西南大学研究生） | Email: `zengji733@163.com`*
