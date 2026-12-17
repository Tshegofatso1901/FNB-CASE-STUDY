CREATE SCHEMA IF NOT EXISTS sales_case_study.retail;

-- CLEAN TABLE

CREATE OR REPLACE TABLE sales_case_study.retail.sales_clean AS
WITH base AS (
    SELECT
        CAST(Date AS DATE)          AS sale_date,
        CAST(Sales AS DOUBLE)       AS sales,
        CAST(Cost_Of_Sales AS DOUBLE) AS cost_of_sales,
        CAST(Quantity_Sold AS INT)  AS quantity_sold
    FROM sales_case_study.retail.sales_master
),
metrics AS (
    SELECT
        sale_date, sales, cost_of_sales, quantity_sold,

        -- daily sales price per unit
        sales / NULLIF(quantity_sold, 0) AS unit_price,
        cost_of_sales / NULLIF(quantity_sold, 0) AS unit_cost,
        sales - cost_of_sales AS gross_profit,

        -- daily % gross profit
        (sales - cost_of_sales) / NULLIF(sales, 0) AS gp_pct,

        -- daily gross profit per unit (Rand) and as a % of the unit price
        (sales - cost_of_sales) / NULLIF(quantity_sold, 0) AS gp_per_unit,
        ((sales - cost_of_sales) / NULLIF(quantity_sold, 0))
            / NULLIF(sales / NULLIF(quantity_sold, 0), 0) AS gp_pct_per_unit,
        YEAR(sale_date) AS sale_year,
        MONTH(sale_date) AS sale_month,
        DATE_FORMAT(sale_date, 'EEEE') AS day_name,
        DAYOFWEEK(sale_date) AS day_num
    FROM base
),
ref AS (
    -- reference (normal) price = highest daily price within +/- 30 days
    SELECT *,
        MAX(unit_price) OVER (ORDER BY sale_date ROWS BETWEEN 30 PRECEDING AND 30 FOLLOWING) AS ref_price
    FROM metrics
)
SELECT *,
    -- a day is a promotion day when the price is at least 7% below the reference price
    CASE WHEN unit_price < 0.93 * ref_price THEN 1 ELSE 0 END AS is_promo,
    1 - unit_price / ref_price AS discount_pct
FROM ref;

-- DATA QUALITY CHECK

SELECT
    COUNT(*) AS days_loaded,
    MIN(sale_date) AS first_day,
    MAX(sale_date) AS last_day,
    COUNT_IF(sales IS NULL OR cost_of_sales IS NULL OR quantity_sold IS NULL) AS null_rows,
    COUNT_IF(quantity_sold <= 0 OR sales <= 0) AS zero_or_negative_rows,
    DATEDIFF(MAX(sale_date), MIN(sale_date)) + 1 - COUNT(*) AS missing_days
FROM sales_case_study.retail.sales_clean;

SELECT
    sale_date, sales, cost_of_sales, quantity_sold,
    ROUND(unit_price, 2)       AS daily_unit_price,
    ROUND(gp_pct, 4)           AS daily_gp_pct,
    ROUND(gp_per_unit, 2)      AS daily_gp_per_unit,
    ROUND(gp_pct_per_unit, 4)  AS daily_gp_pct_per_unit
FROM sales_case_study.retail.sales_clean
ORDER BY sale_date;

-- AVERAGE UNIT SALES PRICE

SELECT
    ROUND(SUM(sales) / SUM(quantity_sold), 2) AS avg_unit_price_weighted, -- total sales / total units (preferred)
    ROUND(AVG(unit_price), 2)                 AS avg_unit_price_simple    -- plain average of the daily prices
FROM sales_case_study.retail.sales_clean;

-- Average unit price by year

SELECT
    sale_year,
    ROUND(SUM(sales) / SUM(quantity_sold), 2)         AS avg_unit_price,
    ROUND(SUM(cost_of_sales) / SUM(quantity_sold), 2) AS avg_unit_cost
FROM sales_case_study.retail.sales_clean
GROUP BY sale_year
ORDER BY sale_year;

-- PROMOTION PERIODS AND PRICE ELASTICITY OF DEMAND
-- PED = % change in quantity / % change in price
-- Promo = average daily quantity and weighted price during the promotion
-- Base  = the same figures for the 14 full-price days straight after it ends

-- Detect every promotion period (5 or more days in a row on promotion)

CREATE OR REPLACE TABLE sales_case_study.retail.promo_periods AS
WITH flagged AS (
    SELECT
        sale_date, is_promo,
        LAG(is_promo, 1, 0) OVER (ORDER BY sale_date) AS prev_flag
    FROM sales_case_study.retail.sales_clean
),
islands AS (
    SELECT
        sale_date, is_promo,
        SUM(CASE WHEN is_promo <> prev_flag THEN 1 ELSE 0 END) OVER (ORDER BY sale_date) AS grp
    FROM flagged
)
SELECT
    ROW_NUMBER() OVER (ORDER BY MIN(sale_date)) AS promo_id,
    MIN(sale_date) AS promo_start,
    MAX(sale_date) AS promo_end,
    COUNT(*)       AS promo_days
FROM islands
WHERE is_promo = 1
GROUP BY grp
HAVING COUNT(*) >= 5;

-- Elasticity for every detected promotion

CREATE OR REPLACE TABLE sales_case_study.retail.promo_elasticity AS
WITH promo AS (
    SELECT
        p.promo_id, p.promo_start, p.promo_end, p.promo_days,
        SUM(s.sales) / SUM(s.quantity_sold)  AS promo_price,
        AVG(s.quantity_sold)                 AS promo_avg_qty,
        SUM(s.gross_profit) / SUM(s.sales)   AS promo_gp_pct,
        SUM(s.sales) / COUNT(*)              AS promo_sales_per_day,
        SUM(s.gross_profit) / COUNT(*)       AS promo_gp_per_day
    FROM sales_case_study.retail.promo_periods p
    JOIN sales_case_study.retail.sales_clean s
        ON s.sale_date BETWEEN p.promo_start AND p.promo_end
    GROUP BY p.promo_id, p.promo_start, p.promo_end, p.promo_days
),
base AS (
    SELECT
        p.promo_id,
        COUNT(*)                             AS base_days,
        SUM(s.sales) / SUM(s.quantity_sold)  AS base_price,
        AVG(s.quantity_sold)                 AS base_avg_qty,
        SUM(s.gross_profit) / SUM(s.sales)   AS base_gp_pct,
        SUM(s.sales) / COUNT(*)              AS base_sales_per_day,
        SUM(s.gross_profit) / COUNT(*)       AS base_gp_per_day
    FROM sales_case_study.retail.promo_periods p
    JOIN sales_case_study.retail.sales_clean s
        ON s.sale_date BETWEEN DATE_ADD(p.promo_end, 1) AND DATE_ADD(p.promo_end, 14)
       AND s.is_promo = 0
    GROUP BY p.promo_id
)
SELECT
    pr.promo_id, pr.promo_start, pr.promo_end, pr.promo_days, b.base_days,
    ROUND(b.base_price, 2) AS base_price,
    ROUND(pr.promo_price, 2) AS promo_price,
    ROUND((pr.promo_price - b.base_price) / b.base_price, 4) AS pct_change_price,
    ROUND(b.base_avg_qty) AS base_avg_qty,
    ROUND(pr.promo_avg_qty) AS promo_avg_qty,
    ROUND((pr.promo_avg_qty - b.base_avg_qty) / b.base_avg_qty, 4) AS pct_change_qty,
    ROUND(((pr.promo_avg_qty - b.base_avg_qty) / b.base_avg_qty)
          / ((pr.promo_price - b.base_price) / b.base_price), 2) AS price_elasticity,
    ROUND(b.base_gp_pct, 4) AS base_gp_pct,
    ROUND(pr.promo_gp_pct, 4) AS promo_gp_pct,
    ROUND(b.base_sales_per_day) AS base_sales_per_day,
    ROUND(pr.promo_sales_per_day) AS promo_sales_per_day,
    ROUND(b.base_gp_per_day) AS base_gp_per_day,
    ROUND(pr.promo_gp_per_day) AS promo_gp_per_day
FROM promo pr
JOIN base b ON b.promo_id = pr.promo_id
WHERE b.base_days >= 5
ORDER BY pr.promo_start;

SELECT * FROM sales_case_study.retail.promo_elasticity;

-- The three promotions chosen for the answer (long, clear price drops from 2015 and 2016)

SELECT *
FROM sales_case_study.retail.promo_elasticity
WHERE promo_start IN (DATE '2015-09-23', DATE '2016-04-07', DATE '2016-06-23')
ORDER BY promo_start;

-- Average elasticity across all detected promotions

SELECT
    COUNT(*) AS promotions,
    ROUND(AVG(price_elasticity), 2) AS avg_elasticity,
    ROUND(PERCENTILE_CONT(0.5) WITHIN GROUP (ORDER BY price_elasticity), 2) AS median_elasticity
FROM sales_case_study.retail.promo_elasticity;

-- DOES THE PRODUCT PERFORM BETTER OR WORSE ON PROMOTION?

SELECT
    CASE WHEN is_promo = 1 THEN 'Promotion' ELSE 'Normal price' END AS price_type,
    COUNT(*) AS days,
    ROUND(AVG(unit_price), 2) AS avg_unit_price,
    ROUND(AVG(quantity_sold)) AS avg_units_per_day,
    ROUND(AVG(sales)) AS avg_sales_per_day,
    ROUND(AVG(gross_profit)) AS avg_gross_profit_per_day,
    ROUND(SUM(gross_profit) / SUM(sales), 4) AS gp_pct,
    ROUND(AVG(gp_per_unit), 2) AS avg_gp_per_unit
FROM sales_case_study.retail.sales_clean
GROUP BY is_promo
ORDER BY is_promo;

-- Days on promotion that still made a gross profit

SELECT
    COUNT_IF(is_promo = 1) AS promo_days,
    COUNT_IF(is_promo = 1 AND gross_profit > 0) AS promo_days_with_profit,
    COUNT_IF(is_promo = 0) AS normal_days,
    COUNT_IF(is_promo = 0 AND gross_profit > 0) AS normal_days_with_profit
FROM sales_case_study.retail.sales_clean;

-- OTHER INSIGHTS, KPIs AND REPORTS

-- KPI summary

SELECT
    SUM(sales) AS total_sales,
    SUM(cost_of_sales) AS total_cost,
    SUM(gross_profit) AS total_gross_profit,
    ROUND(SUM(gross_profit) / SUM(sales), 4) AS overall_gp_pct,
    SUM(quantity_sold) AS total_units,
    ROUND(AVG(quantity_sold)) AS avg_units_per_day,
    ROUND(SUM(sales) / COUNT(*)) AS avg_sales_per_day,
    COUNT_IF(gross_profit < 0) AS loss_making_days,
    ROUND(COUNT_IF(gross_profit < 0) / COUNT(*), 3) AS pct_days_loss_making
FROM sales_case_study.retail.sales_clean;

-- Yearly performance

SELECT
    sale_year,
    COUNT(*) AS days,
    ROUND(SUM(sales)) AS sales,
    ROUND(SUM(gross_profit)) AS gross_profit,
    ROUND(SUM(gross_profit) / SUM(sales), 4) AS gp_pct,
    SUM(quantity_sold) AS units,
    ROUND(SUM(sales) / SUM(quantity_sold), 2) AS avg_price,
    ROUND(SUM(cost_of_sales) / SUM(quantity_sold), 2) AS avg_unit_cost,
    SUM(is_promo) AS promo_days
FROM sales_case_study.retail.sales_clean
GROUP BY sale_year
ORDER BY sale_year;

-- Monthly trend with month-on-month change

WITH m AS (
    SELECT
        sale_year, sale_month,
        SUM(sales) AS sales,
        SUM(gross_profit) AS gross_profit,
        SUM(quantity_sold) AS units
    FROM sales_case_study.retail.sales_clean
    GROUP BY sale_year, sale_month
)
SELECT
    sale_year, sale_month,
    ROUND(sales) AS sales,
    ROUND(gross_profit) AS gross_profit,
    units,
    ROUND(100.0 * (sales - LAG(sales) OVER (ORDER BY sale_year, sale_month))
          / LAG(sales) OVER (ORDER BY sale_year, sale_month), 1) AS sales_mom_pct
FROM m
ORDER BY sale_year, sale_month;

-- Day of the week

SELECT
    day_name, day_num,
    ROUND(AVG(quantity_sold)) AS avg_units,
    ROUND(AVG(sales)) AS avg_sales,
    ROUND(SUM(gross_profit) / SUM(sales), 4) AS gp_pct
FROM sales_case_study.retail.sales_clean
GROUP BY day_name, day_num
ORDER BY day_num;

-- Unit cost is almost constant, so the price decides the margin

SELECT
    sale_year,
    ROUND(MIN(unit_cost), 2) AS min_unit_cost,
    ROUND(AVG(unit_cost), 2) AS avg_unit_cost,
    ROUND(MAX(unit_cost), 2) AS max_unit_cost
FROM sales_case_study.retail.sales_clean
GROUP BY sale_year
ORDER BY sale_year;

-- Price bands: how volume and margin change with the price

SELECT
    CASE WHEN unit_price < 34 THEN '1. Under R34'
         WHEN unit_price < 37 THEN '2. R34 to R37'
         WHEN unit_price < 40 THEN '3. R37 to R40'
         ELSE '4. R40 and above' END AS price_band,
    COUNT(*) AS days,
    ROUND(AVG(quantity_sold)) AS avg_units_per_day,
    ROUND(AVG(sales)) AS avg_sales_per_day,
    ROUND(AVG(gross_profit)) AS avg_gross_profit_per_day,
    ROUND(SUM(gross_profit) / SUM(sales), 4) AS gp_pct
FROM sales_case_study.retail.sales_clean
GROUP BY 1
ORDER BY 1;

-- Correlation between price and units sold (negative = lower price sells more)

SELECT ROUND(CORR(unit_price, quantity_sold), 3) AS corr_price_units
FROM sales_case_study.retail.sales_clean;

-- Best and worst days by gross profit

(SELECT 'Best 5' AS grp, sale_date, ROUND(unit_price, 2) AS unit_price, quantity_sold, ROUND(gross_profit) AS gross_profit
 FROM sales_case_study.retail.sales_clean
 ORDER BY gross_profit DESC
 LIMIT 5)
UNION ALL
(SELECT 'Worst 5', sale_date, ROUND(unit_price, 2), quantity_sold, ROUND(gross_profit)
 FROM sales_case_study.retail.sales_clean
 ORDER BY gross_profit ASC
 LIMIT 5);

-- Trend: 7-day moving average of units and price (for a line chart)

SELECT
    sale_date,
    quantity_sold,
    ROUND(AVG(quantity_sold) OVER (ORDER BY sale_date ROWS BETWEEN 6 PRECEDING AND CURRENT ROW)) AS units_7d_avg,
    ROUND(unit_price, 2) AS unit_price,
    ROUND(AVG(unit_price) OVER (ORDER BY sale_date ROWS BETWEEN 6 PRECEDING AND CURRENT ROW), 2) AS price_7d_avg
FROM sales_case_study.retail.sales_clean
ORDER BY sale_date;
