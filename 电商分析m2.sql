/* ============================================================================

 * 模块 2：用户增长、渠道质量与转化漏斗分析（展示流量与运营思维）
 * 适用环境：MySQL 8.0+ / DBeaver
 * 依赖基础：模块 1 已完成的 DWD 层星型模型（dim_user、fact_orders、dim_product）
 *
 * 【承接模块 1 的核心口径治理原则】
 *   1. 严格以底层交易明细表（ods_order -> fact_orders）重新聚合的指标为准，
 *      全程禁用 ods_user 中失真的 total_purchase_times / total_purchase_amount / last_purchase_time；
 *   2. 所有成交类指标（转化率、复购率、AOV、LTV）统一采用“有效成交口径”
 *      （is_valid_order = 1，即 Paid / Shipped / Delivered，剔除 Cancelled 与 Pending）；
 *   3. 行为漏斗（点击 -> 加购 -> 购买）中的“购买”环节强制替换为重构后的 valid_order_cnt，
 *      并主动排查与剔除原表前端行为计数逻辑倒挂样本（cart_count > click_count 或 valid_order_cnt > cart_count），
 *      同时补充“100% 基于交易明细的真实闭环漏斗”做交叉印证。
 * ============================================================================ */
-- ============================================================================

-- 第一部分：获客趋势分析（按月 / 按周统计新增用户、累计用户与首单质量）
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1.1 月度获客趋势 + 环比增速(MoM) + 累计用户 + 各月拉新质量追踪
-- 亮点 SQL：CTE + 窗口函数 LAG() 算环比 + SUM() OVER() 算累计用户
-- ----------------------------------------------------------------------------
-- ----------------------------------------------------------------------------

WITH monthly_base AS (
    SELECT
        DATE_FORMAT(register_time, '%Y-%m')                                       AS reg_month,
        COUNT(*)                                                                  AS new_users,
        SUM(is_buyer)                                                             AS converted_buyers,
        SUM(is_repurchase_user)                                                   AS repurchase_buyers,
        SUM(valid_order_cnt)                                                      AS total_valid_orders,
        SUM(valid_gmv)                                                            AS total_valid_gmv,
        -- 注册到首笔有效成交的平均天数（仅统计已成交用户）
        ROUND(AVG(CASE
            WHEN is_buyer = 1
            THEN TIMESTAMPDIFF(HOUR, register_time, first_valid_order_time) / 24.0
        END), 1)                                                                  AS avg_days_to_first_order
    FROM dim_user
    GROUP BY DATE_FORMAT(register_time, '%Y-%m')
)
SELECT
    reg_month                                                                     AS 注册月份,
    new_users                                                                     AS 新增注册用户数,
    SUM(new_users) OVER (ORDER BY reg_month)                                      AS 累计注册用户数,
    ROUND(
        (new_users - LAG(new_users) OVER (ORDER BY reg_month)) * 100.0
        / NULLIF(LAG(new_users) OVER (ORDER BY reg_month), 0), 2
    )                                                                             AS 新增环比_pct,
    converted_buyers                                                              AS 有效成交用户数,
    ROUND(converted_buyers * 100.0 / NULLIF(new_users, 0), 2)                     AS 有效下单转化率_pct,
    ROUND(repurchase_buyers * 100.0 / NULLIF(converted_buyers, 0), 2)             AS 成交用户复购率_pct,
    ROUND(total_valid_gmv / NULLIF(new_users, 0), 2)                              AS 人均LTV_全周期,
    avg_days_to_first_order                                                       AS 注册至首单平均天数
FROM monthly_base
-- ----------------------------------------------------------------------------

-- 1.2 周度获客趋势 + 4周滚动移动平均（消除单周波动，便于画折线图）
-- 说明：使用周一为一周起始（mode = 1），并展示每周的起始日期便于 BI 横轴展示
-- ----------------------------------------------------------------------------
WITH weekly_base AS (
    SELECT
        YEARWEEK(register_time, 1)                                                AS reg_yearweek,
        MIN(DATE(register_time))                                                  AS week_start_date,
        MAX(DATE(register_time))                                                  AS week_end_date,
        COUNT(*)                                                                  AS new_users,
        SUM(is_buyer)                                                             AS converted_buyers,
        SUM(valid_gmv)                                                            AS total_valid_gmv
    FROM dim_user
    GROUP BY YEARWEEK(register_time, 1)
)
SELECT
    reg_yearweek                                                                  AS 注册自然周,
    week_start_date                                                               AS 周起始日,
    week_end_date                                                                 AS 周结束日,
    new_users                                                                     AS 周新增用户数,
    ROUND(
        AVG(new_users) OVER (ORDER BY reg_yearweek ROWS BETWEEN 3 PRECEDING AND CURRENT ROW),
        1
    )                                                                             AS 近4周移动平均新增,
    ROUND(converted_buyers * 100.0 / NULLIF(new_users, 0), 2)                     AS 周拉新转化率_pct,
    ROUND(total_valid_gmv / NULLIF(new_users, 0), 2)                              AS 周拉新人均LTV
FROM weekly_base
ORDER BY reg_yearweek;
-- ----------------------------------------------------------------------------

-- 1.3 分渠道月度获客结构（用于绘制堆叠面积图 / 渠道流量趋势）
-- ----------------------------------------------------------------------------
SELECT
    DATE_FORMAT(register_time, '%Y-%m')                                           AS reg_month,
    register_channel                                                              AS 渠道,
    COUNT(*)                                                                      AS 新增用户数,
    ROUND(
        COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (PARTITION BY DATE_FORMAT(register_time, '%Y-%m')),
        2
    )                                                                             AS 当月渠道占比_pct
FROM dim_user
GROUP BY DATE_FORMAT(register_time, '%Y-%m'), register_channel
ORDER BY reg_month, 新增用户数 DESC;
-- ============================================================================

-- 第二部分：渠道质量评估（四象限矩阵：流量规模 vs 商业价值）
-- 指标口径说明（全部基于 fact_orders 重构的 dim_user）：
--   - 有效下单转化率 = 有效成交用户数 / 注册用户数
--   - 复购率         = 有效订单数>=2的用户数 / 有效成交用户数
--   - 客单价 (AOV)   = 有效成交总额 / 有效成交订单数
--   - 付费ARPU       = 有效成交总额 / 有效成交用户数
--   - 渠道LTV        = 有效成交总额 / 渠道全部注册用户数（综合衡量转化+客单+复购）
--   - 订单取消率     = 已取消订单数 / 全量提交订单数（衡量渠道流量质量与退单风险）
-- ============================================================================

 ----------------------------------------------------------------------------
-- 2.1 渠道综合质量评估表 + 四象限自动分层
-- ----------------------------------------------------------------------------
WITH channel_metrics AS (
    SELECT
        register_channel,
        COUNT(*)                                                                  AS new_users,
        SUM(CASE WHEN total_order_cnt > 0 THEN 1 ELSE 0 END)                      AS ordered_users,
        SUM(is_buyer)                                                             AS valid_buyers,
        SUM(is_repurchase_user)                                                   AS repurchase_buyers,
        SUM(total_order_cnt)                                                      AS all_orders,
        SUM(cancelled_order_cnt)                                                  AS cancelled_orders,
        SUM(valid_order_cnt)                                                      AS valid_orders,
        SUM(valid_gmv)                                                            AS valid_gmv,
        ROUND(SUM(is_buyer) * 100.0 / NULLIF(COUNT(*), 0), 2)                     AS conv_rate_pct,
        ROUND(SUM(is_repurchase_user) * 100.0 / NULLIF(SUM(is_buyer), 0), 2)      AS repurchase_rate_pct,
        ROUND(SUM(valid_gmv) / NULLIF(SUM(valid_order_cnt), 0), 2)                AS aov,
        ROUND(SUM(valid_gmv) / NULLIF(SUM(is_buyer), 0), 2)                       AS arpu_buyer,
        ROUND(SUM(valid_gmv) / NULLIF(COUNT(*), 0), 2)                            AS ltv_per_reg_user,
        ROUND(SUM(cancelled_order_cnt) * 100.0 / NULLIF(SUM(total_order_cnt), 0), 2) AS cancel_rate_pct
    FROM dim_user
    GROUP BY register_channel
    -- ----------------------------------------------------------------------------

-- 2.2 进阶分析：各渠道“促销依赖度”与折扣深度校验（关联 fact_orders 明细）
-- 业务价值：判断高 LTV 渠道是靠自然高价购买，还是靠重度发券/秒杀堆出来的
-- ----------------------------------------------------------------------------
SELECT
    u.register_channel                                                            AS 注册渠道,
    COUNT(f.order_id)                                                             AS 有效订单数,
    ROUND(
        SUM(CASE WHEN f.promotion_type <> 'None' THEN 1 ELSE 0 END) * 100.0
        / NULLIF(COUNT(f.order_id), 0), 2
    )                                                                             AS 促销订单占比_pct,
    ROUND(AVG(f.discount_rate) * 100, 2)                                          AS 平均折扣力度_pct,
    ROUND(SUM(f.discount_amount), 2)                                              AS 累计补贴金额,
    ROUND(SUM(f.amount) / NULLIF(SUM(f.discount_amount), 0), 2)                   AS 补贴撬动ROI倍数
FROM fact_orders f
JOIN dim_user u ON f.user_id = u.user_id
WHERE f.is_valid_order = 1
GROUP BY u.register_channel
ORDER BY 补贴撬动ROI倍数 DESC;
-- ============================================================================

-- 第三部分：双轨转化漏斗分析（真实交易闭环漏斗 + 纠偏后的前端行为漏斗）
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 3.1 漏斗 A（用户级真实交易闭环漏斗）：100% 基于 fact_orders 明细，零脏数据
-- 路径：全部注册用户 -> 产生下单行为用户 -> 有效成交用户 -> 复购用户
-- ----------------------------------------------------------------------------
WITH user_funnel AS (
    SELECT
        COUNT(*)                                           AS step1_registered,
        SUM(CASE WHEN total_order_cnt > 0 THEN 1 ELSE 0 END) AS step2_ordered,
        SUM(is_buyer)                                      AS step3_valid_buyer,
        SUM(is_repurchase_user)                            AS step4_repurchase
    FROM dim_user
)
SELECT '1_注册用户'     AS 漏斗环节, step1_registered  AS 用户数,
       100.00 AS 相对首步转化率_pct, 100.00 AS 相对上步转化率_pct FROM user_funnel
UNION ALL
SELECT '2_提交订单用户', step2_ordered,
       ROUND(step2_ordered * 100.0 / NULLIF(step1_registered, 0), 2),
       ROUND(step2_ordered * 100.0 / NULLIF(step1_registered, 0), 2) FROM user_funnel
UNION ALL
SELECT '3_有效成交用户', step3_valid_buyer,
       ROUND(step3_valid_buyer * 100.0 / NULLIF(step1_registered, 0), 2),
       ROUND(step3_valid_buyer * 100.0 / NULLIF(step2_ordered, 0), 2) FROM user_funnel
UNION ALL
SELECT '4_复购用户(>=2单)', step4_repurchase,
       ROUND(step4_repurchase * 100.0 / NULLIF(step1_registered, 0), 2),
       ROUND(step4_repurchase * 100.0 / NULLIF(step3_valid_buyer, 0), 2) FROM user_funnel;
-- ----------------------------------------------------------------------------

-- 3.2 漏斗 A 补充（订单级履约漏斗）：直接从 fact_orders 看支付与履约流失
-- 路径：全量提交订单 -> 有效支付订单(非Pending/Cancelled) -> 已发货/签收 -> 已签收完成
-- ----------------------------------------------------------------------------
WITH order_funnel AS (
    SELECT
        COUNT(*)                                                                  AS step1_all_orders,
        SUM(is_valid_order)                                                       AS step2_valid_paid,
        SUM(CASE WHEN order_status IN ('Shipped', 'Delivered') THEN 1 ELSE 0 END) AS step3_shipped_or_done,
        SUM(CASE WHEN order_status = 'Delivered' THEN 1 ELSE 0 END)               AS step4_delivered
    FROM fact_orders
)
SELECT '1_提交订单总数'     AS 订单环节, step1_all_orders      AS 订单数,
       100.00 AS 相对首步转化率_pct, 100.00 AS 相对上步转化率_pct FROM order_funnel
UNION ALL
SELECT '2_有效支付订单',     step2_valid_paid,
       ROUND(step2_valid_paid * 100.0 / NULLIF(step1_all_orders, 0), 2),
       ROUND(step2_valid_paid * 100.0 / NULLIF(step1_all_orders, 0), 2) FROM order_funnel
UNION ALL
SELECT '3_已发货及签收订单', step3_shipped_or_done,
       ROUND(step3_shipped_or_done * 100.0 / NULLIF(step1_all_orders, 0), 2),
       ROUND(step3_shipped_or_done * 100.0 / NULLIF(step2_valid_paid, 0), 2) FROM order_funnel
UNION ALL
SELECT '4_最终签收完成订单', step4_delivered,
       ROUND(step4_delivered * 100.0 / NULLIF(step1_all_orders, 0), 2),
       ROUND(step4_delivered * 100.0 / NULLIF(step3_shipped_or_done, 0), 2) FROM order_funnel;
-- ----------------------------------------------------------------------------

-- 3.3 漏斗 B（行为转化漏斗）前置质检：全量样本 vs 剔除前端埋点逻辑倒挂的洁净样本
-- 治理要点：
--   - 购买环节强制使用 valid_order_cnt（来自 fact_orders），严禁使用原表 total_purchase_times；
--   - 检查 click_count < cart_count 或 cart_count < valid_order_cnt 的逻辑倒挂样本占比。
-- ----------------------------------------------------------------------------
SELECT
    CASE
        WHEN click_count >= cart_count AND cart_count >= valid_order_cnt THEN '洁净样本(逻辑自洽)'
        ELSE '异常样本(加购>点击 或 成交>加购)'
    END                                                                           AS 样本分类,
    COUNT(*)                                                                      AS 用户数,
    ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER (), 2)                            AS 用户占比_pct,
    SUM(click_count)                                                              AS 总点击次数,
    SUM(cart_count)                                                               AS 总加购次数,
    SUM(valid_order_cnt)                                                          AS 总有效成交单数,
    ROUND(SUM(cart_count) * 100.0 / NULLIF(SUM(click_count), 0), 2)               AS 点击转加购率_pct,
    ROUND(SUM(valid_order_cnt) * 100.0 / NULLIF(SUM(cart_count), 0), 2)           AS 加购转成交率_pct,
    ROUND(SUM(valid_order_cnt) * 100.0 / NULLIF(SUM(click_count), 0), 2)          AS 点击转成交率_pct
FROM dim_user
GROUP BY
    CASE
        WHEN click_count >= cart_count AND cart_count >= valid_order_cnt THEN '洁净样本(逻辑自洽)'
        ELSE '异常样本(加购>点击 或 成交>加购)'
    END;
-- ----------------------------------------------------------------------------
-- 3.4 漏斗 B 多维下钻分析（基于洁净样本：按 渠道 / 年龄段 / 城市线级 下钻定位流失）
-- 技巧：利用 UNION ALL 输出统一宽表结构，并附带“较本维度大盘均值的百分点偏差(pp)”
-- ----------------------------------------------------------------------------
WITH clean_users AS (
    SELECT *
    FROM dim_user
    WHERE click_count >= cart_count
      AND cart_count >= valid_order_cnt
),
drill_base AS (
    -- 维度 1：按注册渠道下钻
    SELECT
        '1_注册渠道'            AS drill_dim,
        register_channel        AS dim_value,
        COUNT(*)                AS users_cnt,
        SUM(click_count)        AS clicks,
        SUM(cart_count)         AS carts,
        SUM(valid_order_cnt)    AS valid_orders,
        SUM(is_buyer)           AS valid_buyers,
        SUM(valid_gmv)          AS valid_gmv
    FROM clean_users
    GROUP BY register_channel

    UNION all

    -- 维度 2：按年龄段下钻
    SELECT
        '2_年龄段'              AS drill_dim,
        age_group               AS dim_value,
        COUNT(*)                AS users_cnt,
        SUM(click_count)        AS clicks,
        SUM(cart_count)         AS carts,
        SUM(valid_order_cnt)    AS valid_orders,
        SUM(is_buyer)           AS valid_buyers,
        SUM(valid_gmv)          AS valid_gmv
    FROM clean_users
    GROUP BY age_group

    UNION ALL

    -- 维度 3：按城市线级下钻
    SELECT

        '3_城市线级'            AS drill_dim,
        user_region_level       AS dim_value,
        COUNT(*)                AS users_cnt,
        SUM(click_count)        AS clicks,
        SUM(cart_count)         AS carts,
        SUM(valid_order_cnt)    AS valid_orders,
        SUM(is_buyer)           AS valid_buyers,
        SUM(valid_gmv)          AS valid_gmv
    FROM clean_users
    GROUP BY user_region_level
),
drill_rates AS (
    SELECT
        *,
        ROUND(carts * 100.0 / NULLIF(clicks, 0), 2)                               AS click_to_cart_pct,
        ROUND(valid_orders * 100.0 / NULLIF(carts, 0), 2)                         AS cart_to_order_pct,
        ROUND(valid_orders * 100.0 / NULLIF(clicks, 0), 2)                        AS click_to_order_pct,
        ROUND(valid_buyers * 100.0 / NULLIF(users_cnt, 0), 2)                     AS user_buyer_rate_pct,
        -- 计算大盘整体基准转化率（按各维度内汇总值加权计算，三维度基准完全一致）
        ROUND(SUM(carts) OVER (PARTITION BY drill_dim) * 100.0
              / NULLIF(SUM(clicks) OVER (PARTITION BY drill_dim), 0), 2)          AS bench_click_to_cart,
        ROUND(SUM(valid_orders) OVER (PARTITION BY drill_dim) * 100.0
              / NULLIF(SUM(carts) OVER (PARTITION BY drill_dim), 0), 2)           AS bench_cart_to_order
    FROM drill_base
)
SELECT
    drill_dim                                                                     AS 下钻维度,
    dim_value                                                                     AS 维度取值,
    users_cnt                                                                     AS 洁净用户数,
    clicks                                                                        AS 总点击量,
    carts                                                                         AS 总加购量,
    valid_orders                                                                  AS 有效成交单数,
    click_to_cart_pct                                                             AS 点击转加购率_pct,
    ROUND(click_to_cart_pct - bench_click_to_cart, 2)                             AS 点击转加购偏差_pp,
    cart_to_order_pct                                                             AS 加购转成交率_pct,
    ROUND(cart_to_order_pct - bench_cart_to_order, 2)                             AS 加购转成交偏差_pp,
    click_to_order_pct                                                            AS 点击转成交总率_pct,
    user_buyer_rate_pct                                                           AS 用户有效成交率_pct
FROM drill_rates
ORDER BY drill_dim, cart_to_order_pct DESC;
-- ============================================================================

-- 第四部分：沉淀 ADS 分析视图（方便 DBeaver 一键导出 CSV 或直连 Power BI / Tableau）
-- ============================================================================
-- 4.1 视图：月度获客与拉新质量
CREATE OR REPLACE VIEW ads_m2_monthly_growth AS
WITH monthly_base AS (
    SELECT
        DATE_FORMAT(register_time, '%Y-%m') AS reg_month,
        COUNT(*)                            AS new_users,
        SUM(is_buyer)                       AS converted_buyers,
        SUM(is_repurchase_user)             AS repurchase_buyers,
        SUM(valid_order_cnt)                AS total_valid_orders,
        SUM(valid_gmv)                      AS total_valid_gmv,
        ROUND(AVG(CASE
            WHEN is_buyer = 1
            THEN TIMESTAMPDIFF(HOUR, register_time, first_valid_order_time) / 24.0
        END), 1)                            AS avg_days_to_first_order
    FROM dim_user
    GROUP BY DATE_FORMAT(register_time, '%Y-%m')
)
SELECT
    reg_month,
    new_users,
    SUM(new_users) OVER (ORDER BY reg_month) AS cum_users,
    ROUND((new_users - LAG(new_users) OVER (ORDER BY reg_month)) * 100.0
          / NULLIF(LAG(new_users) OVER (ORDER BY reg_month), 0), 2) AS mom_growth_pct,
    converted_buyers,
    ROUND(converted_buyers * 100.0 / NULLIF(new_users, 0), 2) AS buyer_conv_rate_pct,
    ROUND(repurchase_buyers * 100.0 / NULLIF(converted_buyers, 0), 2) AS repurchase_rate_pct,
    total_valid_gmv,
    ROUND(total_valid_gmv / NULLIF(new_users, 0), 2) AS ltv_per_reg_user,
    avg_days_to_first_order
FROM monthly_base;
-- 4.2 视图：渠道质量四象限评估
CREATE OR REPLACE VIEW ads_m2_channel_quality AS
WITH channel_metrics AS (
    SELECT
        register_channel,
        COUNT(*)                                                                     AS new_users,
        SUM(is_buyer)                                                                AS valid_buyers,
        SUM(is_repurchase_user)                                                      AS repurchase_buyers,
        SUM(total_order_cnt)                                                         AS all_orders,
        SUM(cancelled_order_cnt)                                                     AS cancelled_orders,
        SUM(valid_order_cnt)                                                         AS valid_orders,
        SUM(valid_gmv)                                                               AS valid_gmv,
        ROUND(SUM(is_buyer) * 100.0 / NULLIF(COUNT(*), 0), 2)                        AS conv_rate_pct,
        ROUND(SUM(is_repurchase_user) * 100.0 / NULLIF(SUM(is_buyer), 0), 2)         AS repurchase_rate_pct,
        ROUND(SUM(valid_gmv) / NULLIF(SUM(valid_order_cnt), 0), 2)                   AS aov,
        ROUND(SUM(valid_gmv) / NULLIF(COUNT(*), 0), 2)                               AS ltv_per_reg_user,
        ROUND(SUM(cancelled_order_cnt) * 100.0 / NULLIF(SUM(total_order_cnt), 0), 2) AS cancel_rate_pct
    FROM dim_user
    GROUP BY register_channel
)
SELECT
    register_channel,
    new_users,
    ROUND(new_users * 100.0 / SUM(new_users) OVER (), 2) AS traffic_share_pct,
    valid_gmv,
    ROUND(valid_gmv * 100.0 / SUM(valid_gmv) OVER (), 2) AS gmv_share_pct,
    conv_rate_pct,
    repurchase_rate_pct,
    aov,
    ltv_per_reg_user,
    cancel_rate_pct,
    CASE
        WHEN new_users >= AVG(new_users) OVER ()
         AND ltv_per_reg_user >= SUM(valid_gmv) OVER () / NULLIF(SUM(new_users) OVER (), 0)
            THEN '核心支柱(高流量-高价值)'
        WHEN new_users >= AVG(new_users) OVER ()
            THEN '流量主力-待提效(高流量-偏低价值)'
        WHEN ltv_per_reg_user >= SUM(valid_gmv) OVER () / NULLIF(SUM(new_users) OVER (), 0)
            THEN '高潜黑马(低流量-高价值)'
        ELSE '长尾渠道-待优化(低流量-偏低价值)'
    END AS channel_quadrant
FROM channel_metrics;
-- 4.3 验证视图查询（可直接用于 DBeaver 结果导出）
SELECT * FROM ads_m2_monthly_growth ORDER BY reg_month;
SELECT * FROM ads_m2_channel_quality ORDER BY ltv_per_reg_user DESC;