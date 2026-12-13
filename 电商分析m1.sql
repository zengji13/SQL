 * 模块 1：数据入库、质量探查（Profiling）、清洗与星型数仓建模（ODS -> DWD）
 * 适用环境：MySQL 8.0+ / DBeaver
 * 数据源：
 *   - E:\zuopinji\data\user.csv   (98,673 行, GBK/GB18030 编码)
 *   - E:\zuopinji\data\order.csv  (382,287 行, UTF-8 with BOM 编码)
 * ============================================================================ */

-- ----------------------------------------------------------------------------
-- 第 1 步：创建作品集专用数据库
-- ----------------------------------------------------------------------------
CREATE DATABASE IF NOT EXISTS ecommerce_portfolio
    DEFAULT CHARACTER SET utf8mb4
    DEFAULT COLLATE utf8mb4_unicode_ci;

USE ecommerce_portfolio;
-- 第 2 步：构建 ODS（原始数据层）表结构

-- 设计技巧：ODS 层日期/时间先用 VARCHAR 接收，避免 DBeaver 导入 CSV 时因
-- '2024/11/23 4:03' 非标准格式或 BOM 头导致整批导入报错，在 DWD 层统一转 DATETIME。
-- ----------------------------------------------------------------------------
DROP TABLE IF EXISTS ods_user;
CREATE TABLE ods_user (
    user_id                  BIGINT       NOT NULL COMMENT '用户ID',
    user_name                VARCHAR(64)           COMMENT '用户名',
    gender                   VARCHAR(16)           COMMENT '性别(M/F/Unknown)',
    age                      INT                   COMMENT '年龄',
    register_time            VARCHAR(32)           COMMENT '注册时间(原始文本)',
    register_channel         VARCHAR(32)           COMMENT '注册渠道',
    user_region_id           INT                   COMMENT '用户所在省份ID',
    user_province_name       VARCHAR(32)           COMMENT '用户所在省份',
    user_region_level        VARCHAR(16)           COMMENT '城市线级',
    user_province_population INT                   COMMENT '省份人口(万)',
    user_province_gdp        INT                   COMMENT '省份GDP',
    total_purchase_times     INT                   COMMENT '原表自带累计购买次数',
    total_purchase_amount    DECIMAL(12,2)         COMMENT '原表自带累计购买金额',
    last_purchase_time       VARCHAR(32)           COMMENT '原表自带最近购买时间',
    click_count              INT                   COMMENT '点击次数',
    cart_count               INT                   COMMENT '加购次数',
    PRIMARY KEY (user_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ODS-用户原始表';
DROP TABLE IF EXISTS ods_order;

CREATE TABLE ods_order (
    order_id              BIGINT        NOT NULL COMMENT '订单ID',
    user_id               BIGINT        NOT NULL COMMENT '用户ID',
    product_id            BIGINT        NOT NULL COMMENT '商品ID',
    order_time            VARCHAR(32)            COMMENT '下单时间(原始文本)',
    quantity              INT                    COMMENT '购买数量',
    amount                DECIMAL(12,2)          COMMENT '实付金额',
    payment_method        VARCHAR(32)            COMMENT '支付方式',
    promotion_type        VARCHAR(32)            COMMENT '促销类型',
    order_status          VARCHAR(32)            COMMENT '订单状态',
    shipping_city         VARCHAR(32)            COMMENT '收货城市',
    fulfillment_time      INT                    COMMENT '履约耗时(小时)',
    gender                VARCHAR(16)            COMMENT '冗余-用户性别',
    age                   INT                    COMMENT '冗余-用户年龄',
    user_province_name    VARCHAR(32)            COMMENT '冗余-用户省份',
    product_name          VARCHAR(128)           COMMENT '冗余-商品名称',
    brand                 VARCHAR(64)            COMMENT '冗余-品牌',
    category              VARCHAR(64)            COMMENT '冗余-类目',
    price                 DECIMAL(12,2)          COMMENT '冗余-商品单价',
    is_hot                TINYINT                COMMENT '冗余-是否爆款(0/1)',
    launch_date           VARCHAR(32)            COMMENT '冗余-商品上架时间',
    product_region_id     INT                    COMMENT '冗余-商品产地ID',
    product_province_name VARCHAR(32)            COMMENT '冗余-商品产地省份',
    product_region_level  VARCHAR(16)            COMMENT '冗余-商品产地线级',
    description           TEXT                   COMMENT '冗余-商品描述',
    PRIMARY KEY (order_id)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='ODS-订单原始宽表';
-- 3.1 基础行数与主键唯一性检查

SELECT 'ods_user' AS tbl_name, COUNT(*) AS total_rows, COUNT(DISTINCT user_id) AS distinct_pk FROM ods_user
UNION ALL
SELECT 'ods_order' AS tbl_name, COUNT(*) AS total_rows, COUNT(DISTINCT order_id) AS distinct_pk FROM ods_order;
-- 3.2 用户表关键字段分布与异常值检查

SELECT
    COUNT(*) AS total_users,
    SUM(CASE WHEN gender = 'Unknown' THEN 1 ELSE 0 END) AS unknown_gender_cnt,
    MIN(age) AS min_age,
    MAX(age) AS max_age,
    SUM(CASE WHEN age < 10 OR age > 100 THEN 1 ELSE 0 END) AS abnormal_age_cnt
FROM ods_user;

SELECT register_channel, COUNT(*) AS user_cnt
FROM ods_user
GROUP BY register_channel
ORDER BY user_cnt DESC;
-- 3.3 订单表状态、促销、金额异常检查

SELECT order_status, COUNT(*) AS order_cnt,
       ROUND(COUNT(*) * 100.0 / SUM(COUNT(*)) OVER(), 2) AS pct
FROM ods_order
GROUP BY order_status
ORDER BY order_cnt DESC;

SELECT promotion_type,
       COUNT(*) AS order_cnt,
       SUM(CASE WHEN ABS(amount - quantity * price) > 0.05 THEN 1 ELSE 0 END) AS discounted_cnt,
       ROUND(AVG(1 - amount / NULLIF(quantity * price, 0)) * 100, 2) AS avg_discount_pct
FROM ods_order
GROUP BY promotion_type
ORDER BY order_cnt DESC;
-- 3.4 跨表一致性稽核（面试核心亮点）

-- (a) 孤儿订单检查：是否存在 user_id 不在 ods_user 中的订单
SELECT COUNT(*) AS orphan_order_cnt
FROM ods_order o
LEFT JOIN ods_user u ON o.user_id = u.user_id
WHERE u.user_id IS NULL;

-- (b) 冗余字段一致性检查：order 中的 gender/age/user_province_name 是否与 user 表一致
SELECT COUNT(*) AS attr_mismatch_cnt
FROM ods_order o
JOIN ods_user u ON o.user_id = u.user_id
WHERE o.gender <> u.gender
   OR o.age <> u.age
   OR o.user_province_name <> u.user_province_name;

-- (c) 商品维度唯一性检查：同一个 product_id 是否存在多个不同名称/类目
SELECT COUNT(*) AS conflict_product_cnt
FROM (
    SELECT product_id
    FROM ods_order
    GROUP BY product_id
    HAVING COUNT(DISTINCT product_name) > 1
        OR COUNT(DISTINCT category) > 1
        OR COUNT(DISTINCT price) > 1
) t;
-- (d) 指标口径稽核：ods_user 自带的累计次数/金额 vs ods_order 实际聚合

SELECT
    COUNT(*) AS total_users,
    SUM(CASE WHEN u.total_purchase_times <> COALESCE(o.actual_cnt, 0) THEN 1 ELSE 0 END) AS times_mismatch_users,
    SUM(CASE WHEN ABS(u.total_purchase_amount - COALESCE(o.actual_amt, 0)) > 0.1 THEN 1 ELSE 0 END) AS amt_mismatch_users
FROM ods_user u
LEFT JOIN (
    SELECT user_id, COUNT(*) AS actual_cnt, SUM(amount) AS actual_amt
    FROM ods_order
    GROUP BY user_id
) o ON u.user_id = o.user_id;
-- (e) 问题测试
SELECT
    u.user_id,
    u.total_purchase_times AS user_times,
    COALESCE(o.actual_cnt, 0) AS order_times,
    u.total_purchase_amount AS user_amt,
    COALESCE(o.actual_amt, 0) AS order_amt
FROM ods_user u
LEFT JOIN (
    SELECT user_id, COUNT(*) AS actual_cnt, SUM(amount) AS actual_amt
    FROM ods_order
    GROUP BY user_id
) o ON u.user_id = o.user_id
LIMIT 10;
-- ----------------------------------------------------------------------------

-- 第 4 步：DWD 清洗与星型模型建模（1 张事实表 + 2 张维度表）
-- 核心治理原则（Single Source of Truth）：
--   1. 当预聚合汇总字段与底层交易明细打架时，一律以交易明细表（ods_order）重新聚合为准；
--   2. 在 dim_user 中彻底弃用 ods_user 自带的 total_purchase_times /
--      total_purchase_amount / last_purchase_time 三个失真预聚合字段；
--   3. 明确交易口径：
--      - 全量下单口径：包含所有状态的订单（用于计算总下单量、取消率等）
--      - 有效成交口径（is_valid_order = 1）：仅包含 Paid / Shipped / Delivered，
--        剔除 Cancelled（已取消）和 Pending（待支付），用于计算真实 GMV、客单价、复购与 RFM。
-- ----------------------------------------------------------------------------

-- 4.1 构建商品维度表 dim_product（从 ods_order 38.2 万宽表中去重剥离 1,000 个独立商品）
DROP TABLE IF EXISTS dim_product;

CREATE TABLE dim_product (
    product_id            BIGINT        NOT NULL COMMENT '商品ID',
    product_name          VARCHAR(128)  NOT NULL COMMENT '商品名称',
    brand                 VARCHAR(64)   NOT NULL COMMENT '品牌',
    category              VARCHAR(64)   NOT NULL COMMENT '一级类目',
    price                 DECIMAL(12,2) NOT NULL COMMENT '商品标价',
    is_hot                TINYINT       NOT NULL COMMENT '是否爆款(0/1)',
    launch_date           DATETIME      NOT NULL COMMENT '上架时间(标准化)',
    product_region_id     INT                    COMMENT '产地省份ID',
    product_province_name VARCHAR(32)            COMMENT '产地省份',
    product_region_level  VARCHAR(16)            COMMENT '产地线级',
    description           TEXT                   COMMENT '商品描述',
    PRIMARY KEY (product_id),
    INDEX idx_category_brand (category, brand)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DWD-商品维度表';

INSERT INTO dim_product
SELECT
    product_id,
    MAX(product_name)                                  AS product_name,
    MAX(brand)                                         AS brand,
    MAX(category)                                      AS category,
    MAX(price)                                         AS price,
    MAX(is_hot)                                        AS is_hot,
    STR_TO_DATE(MAX(launch_date), '%Y-%m-%d %H:%i:%s') AS launch_date,
    MAX(product_region_id)                             AS product_region_id,
    MAX(product_province_name)                         AS product_province_name,
    MAX(product_region_level)                          AS product_region_level,
    MAX(description)                                   AS description
FROM ods_order
GROUP BY product_id;
-- 4.2 构建订单事实表 fact_orders（作为全库唯一交易真相来源，去除冗余文本与用户/商品属性）

DROP TABLE IF EXISTS fact_orders;
CREATE TABLE fact_orders (
    order_id          BIGINT        NOT NULL COMMENT '订单ID',
    user_id           BIGINT        NOT NULL COMMENT '用户ID',
    product_id        BIGINT        NOT NULL COMMENT '商品ID',
    order_time        DATETIME      NOT NULL COMMENT '下单时间(标准化)',
    quantity          INT           NOT NULL COMMENT '购买数量',
    unit_price        DECIMAL(12,2) NOT NULL COMMENT '商品原单价',
    gross_amount      DECIMAL(12,2) NOT NULL COMMENT '应付总额(quantity * unit_price)',
    amount            DECIMAL(12,2) NOT NULL COMMENT '实付金额',
    discount_amount   DECIMAL(12,2) NOT NULL COMMENT '优惠金额(应付-实付)',
    discount_rate     DECIMAL(5,4)  NOT NULL COMMENT '折扣率(优惠额/应付总额)',
    payment_method    VARCHAR(32)   NOT NULL COMMENT '支付方式',
    promotion_type    VARCHAR(32)   NOT NULL COMMENT '促销类型',
    order_status      VARCHAR(32)   NOT NULL COMMENT '订单状态',
    is_valid_order    TINYINT       NOT NULL COMMENT '是否有效成交单(1:Paid/Shipped/Delivered, 0:Pending/Cancelled)',
    shipping_city     VARCHAR(32)   NOT NULL COMMENT '收货城市',
    fulfillment_time  INT           NOT NULL COMMENT '履约耗时(小时)',
    PRIMARY KEY (order_id),
    INDEX idx_user_time (user_id, order_time),
    INDEX idx_product_id (product_id),
    INDEX idx_status_time (is_valid_order, order_time)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DWD-订单事实表(唯一交易真相源)';

INSERT INTO fact_orders
SELECT
    order_id,
    user_id,
    product_id,
    STR_TO_DATE(order_time, '%Y-%m-%d %H:%i:%s')                                       AS order_time,
    quantity,
    price                                                                              AS unit_price,
    ROUND(quantity * price, 2)                                                         AS gross_amount,
    amount,
    ROUND(quantity * price - amount, 2)                                                AS discount_amount,
    ROUND(COALESCE((quantity * price - amount) / NULLIF(quantity * price, 0), 0), 4)   AS discount_rate,
    payment_method,
    promotion_type,
    order_status,
    CASE WHEN order_status IN ('Delivered', 'Shipped', 'Paid') THEN 1 ELSE 0 END       AS is_valid_order,
    shipping_city,
    fulfillment_time
FROM ods_order;
-- 4.3 构建用户维度表 dim_user

-- 说明：仅保留 ods_user 的静态画像、地域与前端行为字段；
--       彻底废弃 ods_user 失真的 total_purchase_times / total_purchase_amount / last_purchase_time，
--       所有交易统计字段全部由 fact_orders（即底层 ods_order）重新聚合回填。
DROP TABLE IF EXISTS dim_user;
CREATE TABLE dim_user (
    user_id                  BIGINT        NOT NULL COMMENT '用户ID',
    user_name                VARCHAR(64)   NOT NULL COMMENT '用户名',
    gender                   VARCHAR(16)   NOT NULL COMMENT '性别(M/F/Unknown)',
    age                      INT           NOT NULL COMMENT '年龄',
    age_group                VARCHAR(16)   NOT NULL COMMENT '年龄分段',
    register_time            DATETIME      NOT NULL COMMENT '注册时间(标准化)',
    register_channel         VARCHAR(32)   NOT NULL COMMENT '注册渠道',
    user_region_id           INT           NOT NULL COMMENT '省份ID',
    user_province_name       VARCHAR(32)   NOT NULL COMMENT '所在省份',
    user_region_level        VARCHAR(16)   NOT NULL COMMENT '城市线级',
    user_province_population INT           NOT NULL COMMENT '省份人口(万)',
    user_province_gdp        INT           NOT NULL COMMENT '省份GDP',
    click_count              INT           NOT NULL COMMENT '点击次数(原表前端行为汇总,仅作宏观漏斗参考)',
    cart_count               INT           NOT NULL COMMENT '加购次数(原表前端行为汇总,仅作宏观漏斗参考)',
    -- 以下字段全部基于 fact_orders(ods_order) 重新聚合生成，取代原表失真预聚合字段
    total_order_cnt          INT           NOT NULL COMMENT '重构-全量下单次数(含取消与待付)',
    total_order_amount       DECIMAL(12,2) NOT NULL COMMENT '重构-全量下单总额(含取消与待付)',
    cancelled_order_cnt      INT           NOT NULL COMMENT '重构-已取消订单数',
    valid_order_cnt          INT           NOT NULL COMMENT '重构-有效成交订单数(Paid/Shipped/Delivered)',
    valid_gmv                DECIMAL(12,2) NOT NULL COMMENT '重构-有效成交总额GMV',
    avg_order_value          DECIMAL(12,2) NOT NULL COMMENT '重构-用户有效客单价(valid_gmv/valid_order_cnt)',
    first_valid_order_time   DATETIME               COMMENT '重构-首笔有效成交时间',
    last_valid_order_time    DATETIME               COMMENT '重构-末笔有效成交时间(替代失真的last_purchase_time)',
    is_buyer                 TINYINT       NOT NULL COMMENT '是否有效成交用户(valid_order_cnt>0 为1)',
    is_repurchase_user       TINYINT       NOT NULL COMMENT '是否复购用户(valid_order_cnt>=2 为1)',
    PRIMARY KEY (user_id),
    INDEX idx_channel_reg (register_channel, register_time),
    INDEX idx_region (user_region_level, user_province_name),
    INDEX idx_buyer_flag (is_buyer, is_repurchase_user)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COMMENT='DWD-用户维度表(交易指标已由明细层重构)';

INSERT INTO dim_user
SELECT
    u.user_id,
    u.user_name,
    u.gender,
    u.age,
    CASE
        WHEN u.age BETWEEN 18 AND 24 THEN '18-24岁'
        WHEN u.age BETWEEN 25 AND 34 THEN '25-34岁'
        WHEN u.age BETWEEN 35 AND 44 THEN '35-44岁'
        WHEN u.age BETWEEN 45 AND 54 THEN '45-54岁'
        ELSE '55岁以上'
    END                                                                                   AS age_group,
    STR_TO_DATE(u.register_time, '%Y/%c/%e %k:%i')                                        AS register_time,
    u.register_channel,
    u.user_region_id,
    u.user_province_name,
    u.user_region_level,
    u.user_province_population,
    u.user_province_gdp,
    u.click_count,
    u.cart_count,
    COALESCE(o.total_order_cnt, 0)                                                        AS total_order_cnt,
    COALESCE(o.total_order_amount, 0.00)                                                  AS total_order_amount,
    COALESCE(o.cancelled_order_cnt, 0)                                                    AS cancelled_order_cnt,
    COALESCE(o.valid_order_cnt, 0)                                                        AS valid_order_cnt,
    COALESCE(o.valid_gmv, 0.00)                                                           AS valid_gmv,
    CASE
        WHEN COALESCE(o.valid_order_cnt, 0) > 0
        THEN ROUND(o.valid_gmv / o.valid_order_cnt, 2)
        ELSE 0.00
    END                                                                                   AS avg_order_value,
    o.first_valid_order_time,
    o.last_valid_order_time,
        CASE WHEN COALESCE(o.valid_order_cnt, 0) > 0 THEN 1 ELSE 0 END                        AS is_buyer,
    CASE WHEN COALESCE(o.valid_order_cnt, 0) >= 2 THEN 1 ELSE 0 END                       AS is_repurchase_user
FROM ods_user u
LEFT JOIN (
    SELECT
        user_id,
        COUNT(*)                                                                          AS total_order_cnt,
        SUM(amount)                                                                       AS total_order_amount,
        SUM(CASE WHEN order_status = 'Cancelled' THEN 1 ELSE 0 END)                       AS cancelled_order_cnt,
        SUM(is_valid_order)                                                               AS valid_order_cnt,
        SUM(CASE WHEN is_valid_order = 1 THEN amount ELSE 0 END)                          AS valid_gmv,
        MIN(CASE WHEN is_valid_order = 1 THEN order_time END)                             AS first_valid_order_time,
        MAX(CASE WHEN is_valid_order = 1 THEN order_time END)                             AS last_valid_order_time
    FROM fact_orders
    GROUP BY user_id
) o ON u.user_id = o.user_id;
-- ----------------------------------------------------------------------------

-- 第 5 步：更新表统计信息 & 建模后 100% 闭环对账验收（Reconciliation）
-- ----------------------------------------------------------------------------
ANALYZE TABLE dim_user, dim_product, fact_orders;


-- 5.1 三张 DWD 表行数验收（预期：dim_user=98673, dim_product=1000, fact_orders=382287）
SELECT 'dim_user'    AS table_name, COUNT(*) AS row_cnt FROM dim_user
UNION ALL
SELECT 'dim_product' AS table_name, COUNT(*) AS row_cnt FROM dim_product
UNION ALL
SELECT 'fact_orders' AS table_name, COUNT(*) AS row_cnt FROM fact_orders;

-- 5.2 口径一致性闭环对账：验证 dim_user 汇总值与 fact_orders 明细聚合差额必须严格为 0
SELECT
    u.user_sum_all_cnt    AS dim_user_total_orders,
    f.fact_all_cnt        AS fact_orders_total_orders,
    u.user_sum_all_cnt - f.fact_all_cnt         AS diff_all_orders,
    u.user_sum_valid_cnt  AS dim_user_valid_orders,
    f.fact_valid_cnt      AS fact_orders_valid_orders,
    u.user_sum_valid_cnt - f.fact_valid_cnt     AS diff_valid_orders,
    u.user_sum_valid_gmv  AS dim_user_valid_gmv,
    f.fact_valid_gmv      AS fact_orders_valid_gmv,
    u.user_sum_valid_gmv - f.fact_valid_gmv     AS diff_valid_gmv
FROM (
    SELECT
        SUM(total_order_cnt) AS user_sum_all_cnt,
        SUM(valid_order_cnt) AS user_sum_valid_cnt,
        SUM(valid_gmv)       AS user_sum_valid_gmv
    FROM dim_user
) u
CROSS JOIN (
    SELECT
        COUNT(*)                                                 AS fact_all_cnt,
        SUM(is_valid_order)                                      AS fact_valid_cnt,
        SUM(CASE WHEN is_valid_order = 1 THEN amount ELSE 0 END) AS fact_valid_gmv
    FROM fact_orders
) f;
--列调整
WITH base AS (
    SELECT
        u.user_sum_all_cnt,
        f.fact_all_cnt,
        u.user_sum_valid_cnt,
        f.fact_valid_cnt,
        u.user_sum_valid_gmv,
        f.fact_valid_gmv
    FROM (
        SELECT
            SUM(total_order_cnt) AS user_sum_all_cnt,
            SUM(valid_order_cnt) AS user_sum_valid_cnt,
            SUM(valid_gmv)       AS user_sum_valid_gmv
        FROM dim_user
    ) u
    CROSS JOIN (
        SELECT
            COUNT(*)                                                 AS fact_all_cnt,
            SUM(is_valid_order)                                      AS fact_valid_cnt,
            SUM(CASE WHEN is_valid_order = 1 THEN amount ELSE 0 END) AS fact_valid_gmv
        FROM fact_orders
    ) f
)
SELECT
    '总订单数 (all_orders)'         AS check_item,
    user_sum_all_cnt                AS dim_user_val,
    fact_all_cnt                    AS fact_orders_val,
    user_sum_all_cnt - fact_all_cnt AS diff_val
FROM base
UNION ALL
SELECT
    '有效订单数 (valid_orders)',
    user_sum_valid_cnt,
    fact_valid_cnt,
    user_sum_valid_cnt - fact_valid_cnt
FROM base
UNION ALL
SELECT
    '有效GMV (valid_gmv)',
    user_sum_valid_gmv,
    fact_valid_gmv,
    user_sum_valid_gmv - fact_valid_gmv
FROM base;