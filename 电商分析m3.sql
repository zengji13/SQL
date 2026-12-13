-- ============================================================================

-- 第一部分：RFM 用户价值模型（基于 fact_orders 有效成交明细）
-- 设计亮点：
--   1. 动态计算基准日 ref_date = MAX(DATE(order_time)) + 1 天（实测 2025-01-03），杜绝硬编码；
--   2. 1~4 分量化打分优先使用 PERCENT_RANK()（解决 F 离散频次大量并列时 NTILE(4) 随意劈桶问题），
--      同时附带 NTILE(4) 的金额四分位列展示窗口函数能力；
--   3. 经典 8 类客户分群采用“与大盘均值对比（高/低）”，忠实反映高额消费的二八长尾效应；
--   4. 将结果物化沉淀为 DWS 层用户宽表 dws_m3_user_rfm，便于后续关联与 BI 看板秒级查询。
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1.1 构建并写入 DWS 层用户 RFM 价值分层明细表（91,015 名有效成交用户）
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS dws_m3_user_rfm;
CREATE TABLE dws_m3_user_rfm (
    user_id            BIGINT        NOT NULL COMMENT '用户ID',
    last_order_date    DATE          NOT NULL COMMENT '最近一次有效成交日期(来自fact_orders)',
    ref_date           DATE          NOT NULL COMMENT 'RFM统计基准日(最大成交日+1天)',
    recency_days       INT           NOT NULL COMMENT 'R: 最近一次有效购买距基准日天数(越小越好)',
    frequency          INT           NOT NULL COMMENT 'F: 有效成交订单频次(越大越好)',
    monetary           DECIMAL(12,2) NOT NULL COMMENT 'M: 有效成交总额GMV(越大越好)',
    r_score            TINYINT       NOT NULL COMMENT 'R得分(1~4分,基于PERCENT_RANK,4为最近)',
    f_score            TINYINT       NOT NULL COMMENT 'F得分(1~4分,基于PERCENT_RANK,同频次同分)',
    m_score            TINYINT       NOT NULL COMMENT 'M得分(1~4分,基于PERCENT_RANK,4为最高)',
    m_ntile_quartile   TINYINT       NOT NULL COMMENT 'M金额四分位桶(NTILE(4),1低~4高)',
    rfm_total_score    TINYINT       NOT NULL COMMENT 'RFM综合得分(3~12分)',
    r_level            CHAR(1)       NOT NULL COMMENT 'R高低标记(H:<=均值, L:>均值)',
    f_level            CHAR(1)       NOT NULL COMMENT 'F高低标记(H:>=均值, L:<均值)',
    m_level            CHAR(1)       NOT NULL COMMENT 'M高低标记(H:>=均值, L:<均值)',
    rfm_segment        VARCHAR(32)   NOT NULL COMMENT 'RFM 8类客户价值分群',
    PRIMARY KEY (user_id),
    INDEX idx_rfm_segment (rfm_segment),
    INDEX idx_rfm_score (rfm_total_score)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DWS-用户RFM价值分层表(唯一真相源:fact_orders有效单)';

INSERT INTO dws_m3_user_rfm (
    user_id, last_order_date, ref_date, recency_days, frequency, monetary,
    r_score, f_score, m_score, m_ntile_quartile, rfm_total_score,
    r_level, f_level, m_level, rfm_segment
)
SELECT
    user_id, last_order_date, ref_date, recency_days, frequency, monetary,
    r_score, f_score, m_score, m_ntile_quartile, rfm_total_score,
    r_level, f_level, m_level, rfm_segment
FROM (
    WITH ref_day AS (
        -- 动态基准日：以全表最大有效成交日期 + 1 天作为评估日（保证最小 R >= 1 天）
        SELECT DATE_ADD(MAX(DATE(order_time)), INTERVAL 1 DAY) AS ref_date
        FROM fact_orders
        WHERE is_valid_order = 1
    ),
    user_rfm_raw AS (
        -- 直接从底层有效交易明细聚合 R / F / M，绝不碰 ods_user 脏汇总字段
        SELECT
            f.user_id,
            MAX(DATE(f.order_time))                            AS last_order_date,
            r.ref_date,
            DATEDIFF(r.ref_date, MAX(DATE(f.order_time)))      AS recency_days,
            COUNT(f.order_id)                                  AS frequency,
            ROUND(SUM(f.amount), 2)                            AS monetary
        FROM fact_orders f
        CROSS JOIN ref_day r
        WHERE f.is_valid_order = 1
        GROUP BY f.user_id, r.ref_date
    ),
    user_rfm_ranked AS (
       -- R / F / M 的 PERCENT_RANK 各只计算一次，避免在 CASE WHEN 中重复求值
        SELECT
            user_id,
            last_order_date,
            ref_date,
            recency_days,
            frequency,
            monetary,
            PERCENT_RANK() OVER (ORDER BY recency_days DESC)   AS r_pr,
            PERCENT_RANK() OVER (ORDER BY frequency ASC)       AS f_pr,
            PERCENT_RANK() OVER (ORDER BY monetary ASC)        AS m_pr,
            -- 附带 NTILE(4) 对 M 金额做等人数四分位（加 user_id 保证排序确定性）
            NTILE(4) OVER (ORDER BY monetary ASC, user_id ASC) AS m_ntile_quartile,
            -- 窗口函数动态计算大盘 R / F / M 均值，作为 8 类分群的高低阈值
            AVG(recency_days) OVER ()                          AS avg_r,
            AVG(frequency)    OVER ()                          AS avg_f,
            AVG(monetary)     OVER ()                          AS avg_m
        FROM user_rfm_raw
    ),
    user_rfm_scored AS (
        SELECT
            user_id,
            last_order_date,
            ref_date,
            recency_days,
            frequency,
            monetary,
            CASE WHEN r_pr >= 0.75 THEN 4 WHEN r_pr >= 0.50 THEN 3 WHEN r_pr >= 0.25 THEN 2 ELSE 1 END AS r_score,
            CASE WHEN f_pr >= 0.75 THEN 4 WHEN f_pr >= 0.50 THEN 3 WHEN f_pr >= 0.25 THEN 2 ELSE 1 END AS f_score,
            CASE WHEN m_pr >= 0.75 THEN 4 WHEN m_pr >= 0.50 THEN 3 WHEN m_pr >= 0.25 THEN 2 ELSE 1 END AS m_score,
            m_ntile_quartile,
            avg_r,
            avg_f,
            avg_m
        FROM user_rfm_ranked
    )
    SELECT
        user_id,
        last_order_date,
        ref_date,
        recency_days,
        frequency,
        monetary,
        r_score,
        f_score,
        m_score,
        m_ntile_quartile,
        (r_score + f_score + m_score)                          AS rfm_total_score,
        CASE WHEN recency_days <= avg_r THEN 'H' ELSE 'L' END  AS r_level,
        CASE WHEN frequency    >= avg_f THEN 'H' ELSE 'L' END  AS f_level,
        CASE WHEN monetary     >= avg_m THEN 'H' ELSE 'L' END  AS m_level,
        CASE
            WHEN recency_days <= avg_r AND frequency >= avg_f AND monetary >= avg_m THEN '重要价值客户'
            WHEN recency_days >  avg_r AND frequency >= avg_f AND monetary >= avg_m THEN '重要保持客户'
            WHEN recency_days <= avg_r AND frequency <  avg_f AND monetary >= avg_m THEN '重要发展客户'
            WHEN recency_days >  avg_r AND frequency <  avg_f AND monetary >= avg_m THEN '重要挽留客户'
            WHEN recency_days <= avg_r AND frequency >= avg_f AND monetary <  avg_m THEN '一般价值客户'
            WHEN recency_days >  avg_r AND frequency >= avg_f AND monetary <  avg_m THEN '一般保持客户'
            WHEN recency_days <= avg_r AND frequency <  avg_f AND monetary <  avg_m THEN '一般发展客户'
            ELSE '一般挽留客户'
        END                                                    AS rfm_segment
    FROM user_rfm_scored
) AS final_rfm;

ANALYZE TABLE dws_m3_user_rfm;
-- ----------------------------------------------------------------------------
-- 1.2 RFM 8 类客户价值汇总 + 差异化精细运营策略表（作品集核心呈现表）
-- ----------------------------------------------------------------------------
SELECT
    rfm_segment                                                                   AS 客户分层,
    MAX(CONCAT(r_level, '-', f_level, '-', m_level))                              AS RFM特征码,
    COUNT(*)                                                                      AS 用户数,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 2)                            AS 用户占比_pct,
    ROUND(SUM(monetary), 2)                                                       AS 贡献有效GMV,
    ROUND(SUM(monetary) * 100.0 / SUM(SUM(monetary)) OVER (), 2)                  AS GMV占比_pct,
    ROUND(AVG(recency_days), 1)                                                   AS 平均R_天,
    ROUND(AVG(frequency), 2)                                                      AS 平均F_单,
    ROUND(AVG(monetary), 2)                                                       AS 平均M_元,
    ROUND(AVG(rfm_total_score), 2)                                                AS 平均RFM得分,
    CASE rfm_segment
        WHEN '重要价值客户' THEN 'VIP尊享权益/专属客服/新品优先购，防竞品挖角并推高阶会员'
        WHEN '重要保持客户' THEN '高客单高频但近期失联，优先触发一对一召回+大额无门槛专享券'
        WHEN '重要发展客户' THEN '高客单低频新贵，通过关联品类推荐与满减阶梯券提升购买频次'
        WHEN '重要挽留客户' THEN '曾大额消费但濒临流失，调研流失原因并定向发送限时回流大礼包'
        WHEN '一般价值客户' THEN '近期高频但客单偏低，用组合套装/满额包邮策略拉升客单价(AOV)'
        WHEN '一般保持客户' THEN '历史高频低客单沉睡客，通过大促节点短信/站内信低成本唤醒'
        WHEN '一般发展客户' THEN '近期新购低频低客单，加强首单后15~30天黄金期复购引导'
        ELSE                     '低价值长尾沉默客，减少高成本补贴，仅做自动化低成本触达'
    END                                                                           AS 建议运营策略
FROM dws_m3_user_rfm
GROUP BY rfm_segment
ORDER BY 贡献有效GMV DESC;
-- ----------------------------------------------------------------------------
-- 1.3 全量注册用户口径闭环（含 7,658 名 0 有效成交潜在客）
-- ----------------------------------------------------------------------------
SELECT
    COALESCE(r.rfm_segment, '未有效成交潜在客(0有效单)')                          AS 全量用户分层,
    COUNT(*)                                                                      AS 用户数,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 2)                            AS 全量占比_pct,
    ROUND(COALESCE(SUM(r.monetary), 0), 2)                                        AS 贡献GMV
FROM dim_user u
LEFT JOIN dws_m3_user_rfm r ON u.user_id = r.user_id
GROUP BY COALESCE(r.rfm_segment, '未有效成交潜在客(0有效单)')
ORDER BY 贡献GMV DESC, 用户数 DESC;
-- 1.4 联动模块 2：各注册渠道的“高价值客户（重要价值+四大重要客）”占比透视
-- ----------------------------------------------------------------------------
SELECT
    u.register_channel                                                            AS 注册渠道,
    COUNT(r.user_id)                                                              AS 有效成交用户数,
    SUM(CASE WHEN r.rfm_segment = '重要价值客户' THEN 1 ELSE 0 END)               AS 重要价值客户数,
    ROUND(
        SUM(CASE WHEN r.rfm_segment = '重要价值客户' THEN 1 ELSE 0 END) * 100.0
        / NULLIF(COUNT(r.user_id), 0), 2
    )                                                                             AS 重要价值占比_pct,
    ROUND(
        SUM(CASE WHEN r.m_level = 'H' THEN 1 ELSE 0 END) * 100.0
        / NULLIF(COUNT(r.user_id), 0), 2
    )                                                                             AS 四大重要客合计占比_pct,
    ROUND(AVG(r.rfm_total_score), 2)                                              AS 渠道平均RFM分
FROM dws_m3_user_rfm r
JOIN dim_user u ON r.user_id = u.user_id
GROUP BY u.register_channel
ORDER BY 重要价值占比_pct DESC;
-- ============================================================================
-- 第二部分：复购周期分析（窗口函数 LAG + 纯 SQL 分位数 + 召回窗口定位）
-- 亮点 SQL：
--   - LAG(order_time) OVER (PARTITION BY user_id ORDER BY order_time, order_id)
--   - 利用 PERCENT_RANK() 在 MySQL 8.0 中纯 SQL 精确求解 P25 / P50(中位数) / P75 / P90
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 2.1 整体复购率 + 首单→二单 & 全相邻订单复购间隔核心统计（均值 vs 分位数）
-- ----------------------------------------------------------------------------
WITH ordered_valid AS (
    SELECT
        user_id,
        order_id,
        order_time,
        ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY order_time, order_id)    AS order_seq,
        LAG(order_time) OVER (PARTITION BY user_id ORDER BY order_time, order_id) AS prev_order_time
    FROM fact_orders
    WHERE is_valid_order = 1
),
gaps AS (
    SELECT
        user_id,
        order_seq,
        TIMESTAMPDIFF(SECOND, prev_order_time, order_time) / 86400.0              AS gap_days
    FROM ordered_valid
    WHERE prev_order_time IS NOT NULL
),
first_to_second_ranked AS (
    SELECT
        gap_days,
        PERCENT_RANK() OVER (ORDER BY gap_days)                                   AS pr
    FROM gaps
    WHERE order_seq = 2
),
all_gaps_ranked AS (
    SELECT
        gap_days,
        PERCENT_RANK() OVER (ORDER BY gap_days)                                   AS pr
    FROM gaps
),
buyer_summary AS (
    SELECT
        COUNT(DISTINCT user_id)                                                   AS total_buyers,
        COUNT(DISTINCT CASE WHEN order_seq >= 2 THEN user_id END)                 AS repurchase_buyers
    FROM ordered_valid
)
SELECT
    '首单至二单间隔(1st->2nd)'                                                    AS 统计口径,
    b.total_buyers                                                                AS 有效成交总人数,
    b.repurchase_buyers                                                           AS 复购总人数,
    ROUND(b.repurchase_buyers * 100.0 / NULLIF(b.total_buyers, 0), 2)             AS 整体复购率_pct,
    COUNT(*)                                                                      AS 样本间隔数,
    ROUND(AVG(r.gap_days), 2)                                                     AS 平均间隔天数,
    ROUND(MIN(CASE WHEN r.pr >= 0.25 THEN r.gap_days END), 2)                     AS P25分位天数,
    ROUND(MIN(CASE WHEN r.pr >= 0.50 THEN r.gap_days END), 2)                     AS P50中位数天数,
    ROUND(MIN(CASE WHEN r.pr >= 0.75 THEN r.gap_days END), 2)                     AS P75分位天数,
    ROUND(MIN(CASE WHEN r.pr >= 0.90 THEN r.gap_days END), 2)                     AS P90分位天数
FROM first_to_second_ranked r
CROSS JOIN buyer_summary b
GROUP BY b.total_buyers, b.repurchase_buyers
UNION ALL
SELECT
    '全部相邻复购间隔(N-1->N)',
    b.total_buyers,
    b.repurchase_buyers,
    ROUND(b.repurchase_buyers * 100.0 / NULLIF(b.total_buyers, 0), 2),
    COUNT(*),
    ROUND(AVG(r.gap_days), 2),
    ROUND(MIN(CASE WHEN r.pr >= 0.25 THEN r.gap_days END), 2),
    ROUND(MIN(CASE WHEN r.pr >= 0.50 THEN r.gap_days END), 2),
    ROUND(MIN(CASE WHEN r.pr >= 0.75 THEN r.gap_days END), 2),
    ROUND(MIN(CASE WHEN r.pr >= 0.90 THEN r.gap_days END), 2)
FROM all_gaps_ranked r
CROSS JOIN buyer_summary b
GROUP BY b.total_buyers, b.repurchase_buyers;
-- ----------------------------------------------------------------------------
-- 2.2 首单→二单复购间隔分布桶 + 累计复购占比（用于确定最佳运营触达与流失预警节点）
-- ----------------------------------------------------------------------------
WITH ordered_valid AS (
    SELECT
        user_id,
        order_time,
        ROW_NUMBER() OVER (PARTITION BY user_id ORDER BY order_time, order_id)    AS order_seq,
        LAG(order_time) OVER (PARTITION BY user_id ORDER BY order_time, order_id) AS prev_order_time
    FROM fact_orders
    WHERE is_valid_order = 1
),
first_second_buckets AS (
    SELECT
        CASE
            WHEN gap_days <= 7  THEN 1
            WHEN gap_days <= 15 THEN 2
            WHEN gap_days <= 30 THEN 3
            WHEN gap_days <= 45 THEN 4
            WHEN gap_days <= 60 THEN 5
            WHEN gap_days <= 90 THEN 6
            ELSE 7
        END AS bucket_id,
        CASE
            WHEN gap_days <= 7  THEN '0-7天'
            WHEN gap_days <= 15 THEN '8-15天'
            WHEN gap_days <= 30 THEN '16-30天'
            WHEN gap_days <= 45 THEN '31-45天'
            WHEN gap_days <= 60 THEN '46-60天'
            WHEN gap_days <= 90 THEN '61-90天'
            ELSE '90天以上'
        END AS gap_bucket
            FROM (
        SELECT TIMESTAMPDIFF(SECOND, prev_order_time, order_time) / 86400.0 AS gap_days
        FROM ordered_valid
        WHERE order_seq = 2
    ) t
),
bucket_agg AS (
    SELECT bucket_id, gap_bucket, COUNT(*) AS user_cnt
    FROM first_second_buckets
    GROUP BY bucket_id, gap_bucket
)

-- ----------------------------------------------------------------------------
-- 2.3 进阶联表：按“首单购买类目”拆解复购率与首单→二单间隔（发现高粘性拉新品类）
-- ----------------------------------------------------------------------
WITH user_order_seq AS (
    SELECT
        f.user_id,
        f.order_time,
        p.category,
        ROW_NUMBER() OVER (PARTITION BY f.user_id ORDER BY f.order_time, f.order_id)    AS order_seq,
        LAG(f.order_time) OVER (PARTITION BY f.user_id ORDER BY f.order_time, f.order_id) AS prev_order_time
    FROM fact_orders f
    JOIN dim_product p ON f.product_id = p.product_id
    WHERE f.is_valid_order = 1
),
user_first_and_second AS (
    SELECT
        user_id,
        MAX(CASE WHEN order_seq = 1 THEN category END)                            AS first_category,
        MAX(CASE WHEN order_seq = 2 THEN 1 ELSE 0 END)                            AS is_repurchase,
        MAX(CASE
            WHEN order_seq = 2
            THEN TIMESTAMPDIFF(SECOND, prev_order_time, order_time) / 86400.0
        END)                                                                      AS first_to_second_days
    FROM user_order_seq
    WHERE order_seq <= 2
    GROUP BY user_id
)
SELECT
    first_category                                                                AS 首单商品类目,
    COUNT(*)                                                                      AS 首单用户数,
    SUM(is_repurchase)                                                            AS 复购用户数,
    ROUND(SUM(is_repurchase) * 100.0 / NULLIF(COUNT(*), 0), 2)                    AS 复购率_pct,
    ROUND(AVG(first_to_second_days), 2)                                           AS 首单至二单平均天数
FROM user_first_and_second
GROUP BY first_category
ORDER BY 复购率_pct DESC;
-- ============================================================================

-- 第三部分：Cohort 同期群月度消费留存分析（按注册月分组 × 后续消费月偏移）
-- 专业处理细节：
--   1. 严格基于有效订单（is_valid_order = 1）；
--   2. 显式剔除 2025-01（仅有 1 月 1~2 日两天截断数据），锁定 2024-01 ~ 2024-12 完整 12 个自然月；
--   3. 使用 PERIOD_DIFF(order_ym, reg_ym) 计算自然月偏移，杜绝 TIMESTAMPDIFF(MONTH) 月末边界偏差；
--   4. 对未到达观测窗口的未来月份返回 NULL 而非 0.00%，便于直接制作标准同期群三角热力图。
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 3.1 同期群消费留存长表（Long Format，适合 BI 工具直接绘制多月留存曲线/热力图）
-- ----------------------------------------------------------------------------
WITH cohort_base AS (
    SELECT
        DATE_FORMAT(register_time, '%Y-%m')                                       AS cohort_month,
        COUNT(*)                                                                  AS cohort_users
    FROM dim_user
    GROUP BY DATE_FORMAT(register_time, '%Y-%m')
),
cohort_activity AS (
    SELECT
        DATE_FORMAT(u.register_time, '%Y-%m')                                     AS cohort_month,
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )                                                                         AS month_offset,
        COUNT(DISTINCT f.user_id)                                                 AS active_buyers,
        ROUND(SUM(f.amount), 2)                                                   AS cohort_month_gmv
    FROM dim_user u
    JOIN fact_orders f ON u.user_id = f.user_id
    WHERE f.is_valid_order = 1
      AND f.order_time < '2025-01-01'   -- 剔除 2025-01 仅 2 天的右截断不完整月
    GROUP BY
        DATE_FORMAT(u.register_time, '%Y-%m'),
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )
)
SELECT
    b.cohort_month                                                                AS 注册月份,
    b.cohort_users                                                                AS 注册人数,
    a.month_offset                                                                AS 月偏移_M,
    a.active_buyers                                                               AS 当月有效消费人数,
    ROUND(a.active_buyers * 100.0 / NULLIF(b.cohort_users, 0), 2)                 AS 月消费留存率_pct,
    a.cohort_month_gmv                                                            AS 当月贡献GMV,
    ROUND(a.cohort_month_gmv / NULLIF(b.cohort_users, 0), 2)                      AS 当月人均价值贡献
FROM cohort_base b
JOIN cohort_activity a ON b.cohort_month = a.cohort_month
ORDER BY b.cohort_month, a.month_offset;
-- ----------------------------------------------------------------------------

-- 3.2 同期群消费留存宽表三角矩阵（M0 ~ M11，可直接导出到 Excel 做条件格式热力图）
-- ----------------------------------------------------------------------------
WITH cohort_base AS (
    SELECT
        DATE_FORMAT(register_time, '%Y-%m')                                            AS cohort_month,
        COUNT(*)                                                                       AS cohort_users,
        MAX(PERIOD_DIFF(202412, CAST(DATE_FORMAT(register_time, '%Y%m') AS UNSIGNED))) AS max_obs_offset
    FROM dim_user
    GROUP BY DATE_FORMAT(register_time, '%Y-%m')
),
cohort_activity AS (
    SELECT
        DATE_FORMAT(u.register_time, '%Y-%m')                                     AS cohort_month,
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )                                                                         AS month_offset,
        COUNT(DISTINCT f.user_id)                                                 AS active_buyers
    FROM dim_user u
    JOIN fact_orders f ON u.user_id = f.user_id
    WHERE f.is_valid_order = 1
      AND f.order_time < '2025-01-01'
    GROUP BY
        DATE_FORMAT(u.register_time, '%Y-%m'),
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )
)
SELECT
    b.cohort_month AS 注册月份,
    b.cohort_users AS 注册人数,
    CASE WHEN b.max_obs_offset >= 0  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 0  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M0_pct,
    CASE WHEN b.max_obs_offset >= 1  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 1  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M1_pct,
    CASE WHEN b.max_obs_offset >= 2  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 2  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M2_pct,
    CASE WHEN b.max_obs_offset >= 3  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 3  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M3_pct,
    CASE WHEN b.max_obs_offset >= 4  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 4  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M4_pct,
    CASE WHEN b.max_obs_offset >= 5  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 5  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M5_pct,
    CASE WHEN b.max_obs_offset >= 6  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 6  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M6_pct,
    CASE WHEN b.max_obs_offset >= 7  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 7  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M7_pct,
    CASE WHEN b.max_obs_offset >= 8  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 8  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M8_pct,
    CASE WHEN b.max_obs_offset >= 9  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 9  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M9_pct,
    CASE WHEN b.max_obs_offset >= 10 THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 10 THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M10_pct,
    CASE WHEN b.max_obs_offset >= 11 THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 11 THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS M11_pct
FROM cohort_base b
LEFT JOIN cohort_activity a ON b.cohort_month = a.cohort_month
GROUP BY b.cohort_month, b.cohort_users, b.max_obs_offset
ORDER BY b.cohort_month;
-- ============================================================================
-- 第四部分：沉淀 ADS 分析视图 & 模块 3 口径闭环对账验收
-- ============================================================================

-- 4.1 视图：RFM 8 类人群价值汇总（供 BI 看板直连）
CREATE OR REPLACE VIEW ads_m3_rfm_segment_summary AS
SELECT
    rfm_segment,
    MAX(CONCAT(r_level, '-', f_level, '-', m_level))             AS rfm_code,
    COUNT(*)                                                     AS user_cnt,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 2)           AS user_share_pct,
    ROUND(SUM(monetary), 2)                                      AS total_gmv,
    ROUND(SUM(monetary) * 100.0 / SUM(SUM(monetary)) OVER (), 2) AS gmv_share_pct,
    ROUND(AVG(recency_days), 1)                                  AS avg_r_days,
    ROUND(AVG(frequency), 2)                                     AS avg_f_orders,
    ROUND(AVG(monetary), 2)                                      AS avg_m_gmv,
    ROUND(AVG(rfm_total_score), 2)                               AS avg_rfm_score
FROM dws_m3_user_rfm
GROUP BY rfm_segment;
-- 4.2 视图：同期群月度留存宽表矩阵（M0 ~ M11）
CREATE OR REPLACE VIEW ads_m3_cohort_retention_matrix AS
WITH cohort_base AS (
    SELECT
        DATE_FORMAT(register_time, '%Y-%m')                                            AS cohort_month,
        COUNT(*)                                                                       AS cohort_users,
        MAX(PERIOD_DIFF(202412, CAST(DATE_FORMAT(register_time, '%Y%m') AS UNSIGNED))) AS max_obs_offset
    FROM dim_user
    GROUP BY DATE_FORMAT(register_time, '%Y-%m')
),
cohort_activity AS (
    SELECT
        DATE_FORMAT(u.register_time, '%Y-%m')                                     AS cohort_month,
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )                                                                         AS month_offset,
        COUNT(DISTINCT f.user_id)                                                 AS active_buyers
    FROM dim_user u
    JOIN fact_orders f ON u.user_id = f.user_id
    WHERE f.is_valid_order = 1
      AND f.order_time < '2025-01-01'
    GROUP BY
        DATE_FORMAT(u.register_time, '%Y-%m'),
        PERIOD_DIFF(
            CAST(DATE_FORMAT(f.order_time, '%Y%m') AS UNSIGNED),
            CAST(DATE_FORMAT(u.register_time, '%Y%m') AS UNSIGNED)
        )
)
SELECT
    b.cohort_month,
    b.cohort_users,
    CASE WHEN b.max_obs_offset >= 0  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 0  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m0_pct,
    CASE WHEN b.max_obs_offset >= 1  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 1  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m1_pct,
    CASE WHEN b.max_obs_offset >= 2  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 2  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m2_pct,
    CASE WHEN b.max_obs_offset >= 3  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 3  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m3_pct,
    CASE WHEN b.max_obs_offset >= 4  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 4  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m4_pct,
    CASE WHEN b.max_obs_offset >= 5  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 5  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m5_pct,
    CASE WHEN b.max_obs_offset >= 6  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 6  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m6_pct,
    CASE WHEN b.max_obs_offset >= 7  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 7  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m7_pct,
    CASE WHEN b.max_obs_offset >= 8  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 8  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m8_pct,
    CASE WHEN b.max_obs_offset >= 9  THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 9  THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m9_pct,
    CASE WHEN b.max_obs_offset >= 10 THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 10 THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m10_pct,
    CASE WHEN b.max_obs_offset >= 11 THEN ROUND(COALESCE(MAX(CASE WHEN a.month_offset = 11 THEN a.active_buyers END), 0) * 100.0 / b.cohort_users, 2) END AS m11_pct
FROM cohort_base b
LEFT JOIN cohort_activity a ON b.cohort_month = a.cohort_month
GROUP BY b.cohort_month, b.cohort_users, b.max_obs_offset;
-- 4.3 闭环对账验收：确认 dws_m3_user_rfm 汇总 GMV / 单量与 fact_orders 有效单差额严格为 0
SELECT
    r.rfm_users,
    r.rfm_orders,
    f.fact_valid_orders,
    r.rfm_orders - f.fact_valid_orders AS diff_orders,
    r.rfm_gmv,
    f.fact_valid_gmv,
    r.rfm_gmv - f.fact_valid_gmv       AS diff_gmv
FROM (
    SELECT COUNT(*) AS rfm_users, SUM(frequency) AS rfm_orders, SUM(monetary) AS rfm_gmv
    FROM dws_m3_user_rfm
) r
CROSS JOIN (
    SELECT COUNT(*) AS fact_valid_orders, SUM(amount) AS fact_valid_gmv
    FROM fact_orders
    WHERE is_valid_order = 1
) f;