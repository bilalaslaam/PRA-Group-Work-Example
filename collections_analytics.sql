/* ============================================================
   Collections Analytics Work Sample (Synthetic / Anonymized)
   Dialect: PostgreSQL 13+ (will translate easily to Snowflake/Redshift)

   What this demonstrates:
   - Practical collections data model (accounts, placements, payments, contacts)
   - Advanced SQL: CTEs, window functions, rollups, cohorting, segmentation
   - Compliance-aware analytics (time-of-day contact windows, dispute flags)
   - KPI views useful for operational + portfolio performance reporting

   NOTE: No proprietary PRA logic/data. This is a synthetic example.
   ============================================================ */

-- =========================
-- 1) CORE TABLES (DDL)
-- =========================

CREATE TABLE IF NOT EXISTS dim_portfolio (
  portfolio_id       BIGSERIAL PRIMARY KEY,
  portfolio_name     TEXT NOT NULL,
  seller_name        TEXT NOT NULL,
  acquisition_date   DATE NOT NULL,
  face_value_usd     NUMERIC(18,2) NOT NULL,
  purchase_price_usd NUMERIC(18,2) NOT NULL,
  asset_type         TEXT NOT NULL CHECK (asset_type IN ('CC','AUTO','PERSONAL_LOAN','UTILITIES','MEDICAL','OTHER'))
);

CREATE TABLE IF NOT EXISTS dim_consumer (
  consumer_id   BIGSERIAL PRIMARY KEY,
  dob           DATE,
  state         CHAR(2),
  zipcode       TEXT,
  is_deceased   BOOLEAN DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS fact_account (
  account_id        BIGSERIAL PRIMARY KEY,
  portfolio_id      BIGINT NOT NULL REFERENCES dim_portfolio(portfolio_id),
  consumer_id       BIGINT NOT NULL REFERENCES dim_consumer(consumer_id),
  original_balance  NUMERIC(18,2) NOT NULL,
  current_balance   NUMERIC(18,2) NOT NULL,
  charged_off_date  DATE,
  placement_date    DATE NOT NULL,
  status            TEXT NOT NULL CHECK (status IN ('OPEN','PAID','SETTLED','BANKRUPT','DISPUTED','CEASE','DECEASED','CLOSED')),
  apr               NUMERIC(7,4),
  last_status_date  DATE NOT NULL DEFAULT CURRENT_DATE,
  last_payment_date DATE
);

CREATE TABLE IF NOT EXISTS fact_payment (
  payment_id    BIGSERIAL PRIMARY KEY,
  account_id    BIGINT NOT NULL REFERENCES fact_account(account_id),
  payment_ts    TIMESTAMP NOT NULL,
  amount_usd    NUMERIC(18,2) NOT NULL CHECK (amount_usd >= 0),
  channel       TEXT NOT NULL CHECK (channel IN ('ACH','CARD','CHECK','MONEY_ORDER','ONLINE','IVR','AGENT')),
  is_reversal   BOOLEAN NOT NULL DEFAULT FALSE
);

CREATE TABLE IF NOT EXISTS fact_contact_attempt (
  contact_id       BIGSERIAL PRIMARY KEY,
  account_id       BIGINT NOT NULL REFERENCES fact_account(account_id),
  attempt_ts       TIMESTAMP NOT NULL,
  contact_type     TEXT NOT NULL CHECK (contact_type IN ('CALL','SMS','EMAIL','LETTER')),
  outcome          TEXT NOT NULL CHECK (outcome IN ('NO_ANSWER','LEFT_VM','RPC','WPC','BAD_NUMBER','DO_NOT_CALL','RETURN_MAIL','DELIVERED','OPENED')),
  agent_id         TEXT,
  dialer_campaign  TEXT,
  duration_seconds INT DEFAULT 0
);

CREATE TABLE IF NOT EXISTS fact_dispute (
  dispute_id     BIGSERIAL PRIMARY KEY,
  account_id     BIGINT NOT NULL REFERENCES fact_account(account_id),
  dispute_ts     TIMESTAMP NOT NULL,
  reason_code    TEXT NOT NULL,
  resolved_ts    TIMESTAMP,
  resolution     TEXT CHECK (resolution IN ('VALID','INVALID','PARTIAL','PENDING')),
  is_active      BOOLEAN NOT NULL DEFAULT TRUE
);

-- Helpful indexes for analytics workloads
CREATE INDEX IF NOT EXISTS ix_account_portfolio ON fact_account(portfolio_id);
CREATE INDEX IF NOT EXISTS ix_payment_account_ts ON fact_payment(account_id, payment_ts);
CREATE INDEX IF NOT EXISTS ix_contact_account_ts ON fact_contact_attempt(account_id, attempt_ts);
CREATE INDEX IF NOT EXISTS ix_dispute_account_active ON fact_dispute(account_id, is_active);

-- =========================
-- 2) NORMALIZED “HELPER” VIEWS
-- =========================

/* 2.1 Net payments view (exclude reversals; compute daily net)
   Useful for cash reporting & liquidation curves */
CREATE OR REPLACE VIEW vw_net_payments AS
SELECT
  p.account_id,
  (p.payment_ts::date) AS pay_date,
  SUM(CASE WHEN p.is_reversal THEN -p.amount_usd ELSE p.amount_usd END) AS net_amount_usd
FROM fact_payment p
GROUP BY 1,2;

/* 2.2 Active dispute flag view (compliance + operational routing) */
CREATE OR REPLACE VIEW vw_active_dispute AS
SELECT
  d.account_id,
  MAX(d.dispute_ts) AS last_dispute_ts,
  BOOL_OR(d.is_active) AS has_active_dispute
FROM fact_dispute d
GROUP BY 1;

-- =========================
-- 3) IMPRESSIVE ANALYTICS QUERIES
-- =========================

/* ------------------------------------------------------------
   3.1 Portfolio-level KPI Dashboard (monthly)
   - liquidation rate, cash, RPC rate, avg attempts per account
   - dispute rate, cease/deceased filters
   ------------------------------------------------------------ */
WITH account_base AS (
  SELECT
    a.account_id,
    a.portfolio_id,
    a.placement_date,
    a.original_balance,
    a.status,
    COALESCE(ad.has_active_dispute, FALSE) AS has_active_dispute
  FROM fact_account a
  LEFT JOIN vw_active_dispute ad
    ON ad.account_id = a.account_id
  WHERE a.status NOT IN ('DECEASED')  -- usually excluded from standard ops KPIs
),
month_grid AS (
  SELECT
    portfolio_id,
    date_trunc('month', placement_date)::date AS cohort_month
  FROM account_base
  GROUP BY 1,2
),
cash_by_month AS (
  SELECT
    a.portfolio_id,
    date_trunc('month', np.pay_date)::date AS kpi_month,
    SUM(np.net_amount_usd) AS cash_collected_usd
  FROM vw_net_payments np
  JOIN account_base a ON a.account_id = np.account_id
  GROUP BY 1,2
),
rpc_by_month AS (
  SELECT
    a.portfolio_id,
    date_trunc('month', c.attempt_ts)::date AS kpi_month,
    COUNT(*) FILTER (WHERE c.contact_type='CALL') AS call_attempts,
    COUNT(*) FILTER (WHERE c.outcome='RPC') AS rpc_count
  FROM fact_contact_attempt c
  JOIN account_base a ON a.account_id = c.account_id
  GROUP BY 1,2
),
attempts_per_account AS (
  SELECT
    a.portfolio_id,
    date_trunc('month', c.attempt_ts)::date AS kpi_month,
    COUNT(*)::numeric / NULLIF(COUNT(DISTINCT a.account_id),0) AS attempts_per_account
  FROM fact_contact_attempt c
  JOIN account_base a ON a.account_id = c.account_id
  GROUP BY 1,2
),
dispute_rate AS (
  SELECT
    portfolio_id,
    date_trunc('month', placement_date)::date AS cohort_month,
    AVG(CASE WHEN has_active_dispute THEN 1.0 ELSE 0.0 END) AS active_dispute_rate
  FROM account_base
  GROUP BY 1,2
)
SELECT
  p.portfolio_name,
  p.seller_name,
  k.kpi_month,
  COALESCE(cb.cash_collected_usd, 0) AS cash_collected_usd,
  (COALESCE(cb.cash_collected_usd, 0) / NULLIF(p.purchase_price_usd, 0)) AS roi_multiple_on_cost,
  COALESCE(r.call_attempts, 0) AS call_attempts,
  COALESCE(r.rpc_count, 0) AS rpc_count,
  (COALESCE(r.rpc_count,0)::numeric / NULLIF(COALESCE(r.call_attempts,0),0)) AS rpc_rate,
  COALESCE(ap.attempts_per_account, 0) AS attempts_per_account,
  COALESCE(dr.active_dispute_rate, 0) AS active_dispute_rate
FROM dim_portfolio p
JOIN (
  -- months with any activity (either cash or contacts)
  SELECT kpi_month, portfolio_id FROM cash_by_month
  UNION
  SELECT kpi_month, portfolio_id FROM rpc_by_month
) k ON k.portfolio_id = p.portfolio_id
LEFT JOIN cash_by_month cb ON cb.portfolio_id = k.portfolio_id AND cb.kpi_month = k.kpi_month
LEFT JOIN rpc_by_month r ON r.portfolio_id = k.portfolio_id AND r.kpi_month = k.kpi_month
LEFT JOIN attempts_per_account ap ON ap.portfolio_id = k.portfolio_id AND ap.kpi_month = k.kpi_month
LEFT JOIN dispute_rate dr ON dr.portfolio_id = k.portfolio_id
ORDER BY k.kpi_month DESC, p.portfolio_name;


/* ------------------------------------------------------------
   3.2 “Cure” / Reactivation Analysis:
   Identify accounts that were delinquent/no-pay for 90+ days,
   then started paying again. Useful for campaign targeting.
   ------------------------------------------------------------ */
WITH pay_events AS (
  SELECT
    account_id,
    payment_ts::date AS pay_date,
    SUM(CASE WHEN is_reversal THEN -amount_usd ELSE amount_usd END) AS net_amt
  FROM fact_payment
  GROUP BY 1,2
  HAVING SUM(CASE WHEN is_reversal THEN -amount_usd ELSE amount_usd END) > 0
),
gaps AS (
  SELECT
    account_id,
    pay_date,
    LAG(pay_date) OVER (PARTITION BY account_id ORDER BY pay_date) AS prev_pay_date
  FROM pay_events
),
cures AS (
  SELECT
    g.account_id,
    g.pay_date AS cure_date,
    g.prev_pay_date,
    (g.pay_date - g.prev_pay_date) AS gap_days
  FROM gaps g
  WHERE g.prev_pay_date IS NOT NULL
    AND (g.pay_date - g.prev_pay_date) >= 90
),
ranked_cures AS (
  SELECT
    c.*,
    ROW_NUMBER() OVER (PARTITION BY c.account_id ORDER BY c.cure_date) AS cure_num
  FROM cures c
)
SELECT
  a.portfolio_id,
  p.portfolio_name,
  a.account_id,
  a.current_balance,
  rc.cure_date,
  rc.gap_days,
  rc.cure_num
FROM ranked_cures rc
JOIN fact_account a ON a.account_id = rc.account_id
JOIN dim_portfolio p ON p.portfolio_id = a.portfolio_id
WHERE rc.cure_num = 1
ORDER BY rc.cure_date DESC;


/* ------------------------------------------------------------
   3.3 Best-Time-to-Call (Compliance-aware)
   Find hours with highest RPC rate by state, excluding accounts
   with active disputes/cease status.
   ------------------------------------------------------------ */
WITH eligible_accounts AS (
  SELECT
    a.account_id,
    c.state
  FROM fact_account a
  JOIN dim_consumer c ON c.consumer_id = a.consumer_id
  LEFT JOIN vw_active_dispute ad ON ad.account_id = a.account_id
  WHERE a.status NOT IN ('CEASE','DECEASED','BANKRUPT','DISPUTED')
    AND COALESCE(ad.has_active_dispute, FALSE) = FALSE
),
calls AS (
  SELECT
    ea.state,
    EXTRACT(HOUR FROM ca.attempt_ts) AS call_hour,
    COUNT(*) AS call_attempts,
    COUNT(*) FILTER (WHERE ca.outcome = 'RPC') AS rpc_count
  FROM fact_contact_attempt ca
  JOIN eligible_accounts ea ON ea.account_id = ca.account_id
  WHERE ca.contact_type = 'CALL'
  GROUP BY 1,2
),
ranked AS (
  SELECT
    *,
    (rpc_count::numeric / NULLIF(call_attempts,0)) AS rpc_rate,
    DENSE_RANK() OVER (PARTITION BY state ORDER BY (rpc_count::numeric / NULLIF(call_attempts,0)) DESC) AS rnk
  FROM calls
  WHERE call_attempts >= 50  -- avoid tiny-sample noise
)
SELECT
  state,
  call_hour,
  call_attempts,
  rpc_count,
  rpc_rate
FROM ranked
WHERE rnk <= 3
ORDER BY state, rpc_rate DESC;


/* ------------------------------------------------------------
   3.4 Liquidation Curve by Placement Cohort (Month-on-Book)
   Classic portfolio analytics: cumulative cash / face value.
   ------------------------------------------------------------ */
WITH placements AS (
  SELECT
    a.account_id,
    a.portfolio_id,
    date_trunc('month', a.placement_date)::date AS cohort_month,
    a.original_balance
  FROM fact_account a
),
cash AS (
  SELECT
    p.account_id,
    np.pay_date,
    np.net_amount_usd
  FROM placements p
  JOIN vw_net_payments np ON np.account_id = p.account_id
),
mob AS (
  SELECT
    pl.portfolio_id,
    pl.cohort_month,
    ((date_trunc('month', c.pay_date)::date - pl.cohort_month) / 30)::int AS month_on_book,
    SUM(c.net_amount_usd) AS cash_usd,
    SUM(pl.original_balance) AS cohort_face_value_usd
  FROM placements pl
  JOIN cash c ON c.account_id = pl.account_id
  GROUP BY 1,2,3
),
curve AS (
  SELECT
    portfolio_id,
    cohort_month,
    month_on_book,
    SUM(cash_usd) OVER (PARTITION BY portfolio_id, cohort_month ORDER BY month_on_book) AS cum_cash_usd,
    MAX(cohort_face_value_usd) OVER (PARTITION BY portfolio_id, cohort_month) AS cohort_face_value_usd
  FROM mob
)
SELECT
  p.portfolio_name,
  c.cohort_month,
  c.month_on_book,
  c.cum_cash_usd,
  (c.cum_cash_usd / NULLIF(c.cohort_face_value_usd,0)) AS cum_liquidation_pct
FROM curve c
JOIN dim_portfolio p ON p.portfolio_id = c.portfolio_id
WHERE c.month_on_book BETWEEN 0 AND 24
ORDER BY c.cohort_month, c.month_on_book;


/* ------------------------------------------------------------
   3.5 Account Segmentation for Strategy (“Next Best Action”)
   Output a prioritized worklist:
   - High balance + recent RPC + no payment in 30 days => agent follow-up
   - No RPC + multiple attempts => consider letter/skip strategy
   - Recent payer => gentle touch / self-serve channels
   ------------------------------------------------------------ */
WITH last_payment AS (
  SELECT
    account_id,
    MAX(payment_ts)::date AS last_pay_date,
    SUM(CASE WHEN is_reversal THEN -amount_usd ELSE amount_usd END)
      FILTER (WHERE payment_ts::date >= CURRENT_DATE - 30) AS net_30d
  FROM fact_payment
  GROUP BY 1
),
last_rpc AS (
  SELECT
    account_id,
    MAX(attempt_ts)::date FILTER (WHERE outcome='RPC') AS last_rpc_date
  FROM fact_contact_attempt
  WHERE contact_type='CALL'
  GROUP BY 1
),
attempts_30d AS (
  SELECT
    account_id,
    COUNT(*) FILTER (WHERE contact_type='CALL') AS calls_30d
  FROM fact_contact_attempt
  WHERE attempt_ts::date >= CURRENT_DATE - 30
  GROUP BY 1
),
eligible AS (
  SELECT
    a.account_id,
    a.portfolio_id,
    a.current_balance,
    a.status,
    COALESCE(lp.last_pay_date, DATE '1900-01-01') AS last_pay_date,
    COALESCE(lp.net_30d, 0) AS net_30d,
    COALESCE(lr.last_rpc_date, DATE '1900-01-01') AS last_rpc_date,
    COALESCE(at.calls_30d, 0) AS calls_30d,
    COALESCE(ad.has_active_dispute, FALSE) AS has_active_dispute
  FROM fact_account a
  LEFT JOIN last_payment lp ON lp.account_id = a.account_id
  LEFT JOIN last_rpc lr ON lr.account_id = a.account_id
  LEFT JOIN attempts_30d at ON at.account_id = a.account_id
  LEFT JOIN vw_active_dispute ad ON ad.account_id = a.account_id
  WHERE a.status IN ('OPEN','SETTLED') -- still collectible
    AND COALESCE(ad.has_active_dispute, FALSE) = FALSE
),
scored AS (
  SELECT
    e.*,
    CASE
      WHEN e.current_balance >= 2000
        AND e.last_rpc_date >= CURRENT_DATE - 14
        AND e.last_pay_date < CURRENT_DATE - 30
        THEN 'P1_AGENT_FOLLOWUP'
      WHEN e.calls_30d >= 10
        AND e.last_rpc_date < CURRENT_DATE - 60
        THEN 'P2_NONVOICE_STRATEGY'
      WHEN e.net_30d > 0
        THEN 'P3_SELF_SERVE_NUDGE'
      ELSE 'P4_STANDARD_WORK'
    END AS next_best_action,
    -- a simple prioritization score
    (
      (LEAST(e.current_balance, 5000) / 5000.0) * 60
      + (CASE WHEN e.last_rpc_date >= CURRENT_DATE - 14 THEN 25 ELSE 0 END)
      + (CASE WHEN e.last_pay_date >= CURRENT_DATE - 30 THEN -15 ELSE 0 END)
      + (CASE WHEN e.calls_30d >= 10 THEN 10 ELSE 0 END)
    ) AS priority_score
  FROM eligible e
)
SELECT
  p.portfolio_name,
  s.account_id,
  s.current_balance,
  s.last_pay_date,
  s.last_rpc_date,
  s.calls_30d,
  s.next_best_action,
  s.priority_score
FROM scored s
JOIN dim_portfolio p ON p.portfolio_id = s.portfolio_id
ORDER BY
  CASE s.next_best_action
    WHEN 'P1_AGENT_FOLLOWUP' THEN 1
    WHEN 'P2_NONVOICE_STRATEGY' THEN 2
    WHEN 'P3_SELF_SERVE_NUDGE' THEN 3
    ELSE 4
  END,
  s.priority_score DESC
LIMIT 250;


-- =========================
-- 4) OPTIONAL: CREATE A KPI VIEW FOR BI TOOLS
-- =========================

/* A single view BI tools can consume for month-end reporting */
CREATE OR REPLACE VIEW vw_monthly_portfolio_kpis AS
WITH m AS (
  SELECT
    p.portfolio_id,
    date_trunc('month', d)::date AS kpi_month
  FROM dim_portfolio p
  CROSS JOIN generate_series(
    (SELECT MIN(acquisition_date) FROM dim_portfolio),
    CURRENT_DATE,
    interval '1 month'
  ) d
),
cash AS (
  SELECT
    a.portfolio_id,
    date_trunc('month', np.pay_date)::date AS kpi_month,
    SUM(np.net_amount_usd) AS cash_usd
  FROM vw_net_payments np
  JOIN fact_account a ON a.account_id = np.account_id
  GROUP BY 1,2
),
open_balance AS (
  SELECT
    portfolio_id,
    date_trunc('month', last_status_date)::date AS kpi_month,
    SUM(current_balance) FILTER (WHERE status IN ('OPEN','SETTLED')) AS open_balance_usd
  FROM fact_account
  GROUP BY 1,2
)
SELECT
  p.portfolio_name,
  p.seller_name,
  m.kpi_month,
  COALESCE(c.cash_usd,0) AS cash_usd,
  COALESCE(ob.open_balance_usd,0) AS open_balance_usd,
  (COALESCE(c.cash_usd,0) / NULLIF(p.purchase_price_usd,0)) AS roi_multiple_on_cost
FROM m
JOIN dim_portfolio p ON p.portfolio_id = m.portfolio_id
LEFT JOIN cash c ON c.portfolio_id = m.portfolio_id AND c.kpi_month = m.kpi_month
LEFT JOIN open_balance ob ON ob.portfolio_id = m.portfolio_id AND ob.kpi_month = m.kpi_month;
