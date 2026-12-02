-- =============================================================================
-- 10_orchestration_production.sql : how this runs at billions of rows / day
-- -----------------------------------------------------------------------------
-- NOT needed for the demo (steps 05-09 are run by hand). This is the
-- production wiring, shown for the design discussion:
--
--   S3 drop  --Snowpipe(auto-ingest)-->  RAW.*  --STREAM-->  TASK DAG
--     T1 load staging  ->  T2 master + xref  ->  T3 country tables
--                       ->  T4 redemptions    ->  T5 DQ checks (+ alert on FAIL)
--
-- Why it scales:
--   * Snowpipe loads files as they land, in parallel, serverless - no
--     daily bulk window. Source should split files into ~100-250 MB
--     compressed chunks for maximum COPY parallelism.
--   * STREAMs give each step only the rows that are new since the last
--     run (change data capture), so cost grows with the daily delta, not
--     with the size of history.
--   * MERGEs touch only changed members (UPDATED_TS >= run start), and
--     CORE.MEMBER_CURRENT is clustered by COUNTRY_CODE so per-country
--     MERGEs prune micro-partitions.
--   * Separate warehouses for ingest vs transform; multi-cluster transform
--     warehouse absorbs peaks.
--   * Alternative worth discussing: one TGT.MEMBER table clustered by
--     COUNTRY_CODE + secure views per country (VIEW_INDIA ...). Same query
--     speed thanks to pruning, no data duplication, and a "move" becomes a
--     single UPDATE. Physical tables are kept here because the brief asks
--     for them (e.g. per-country access control / data residency).
-- =============================================================================
USE DATABASE SKYPOINTS;

-- Snowpipe on an EXTERNAL stage (needs a storage integration + bucket events)
-- CREATE PIPE RAW.PIPE_MEMBER_USA AUTO_INGEST = TRUE AS
--   COPY INTO RAW.MEMBER_USA_RAW (ID, NAME, TIER_CODE, ENROLLMENT_DATE, FLIGHT_DATE,
--                                 SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
--   FROM (SELECT $1,$2,$3,$4,$5, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER
--         FROM @RAW.EXT_LANDING/usa/)
--   FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_CSV_HEADER');
-- (one pipe per source feed)

-- Change capture on the landing tables
CREATE STREAM IF NOT EXISTS RAW.STRM_MEMBER_GLOBAL ON TABLE RAW.MEMBER_GLOBAL_RAW APPEND_ONLY = TRUE;
CREATE STREAM IF NOT EXISTS RAW.STRM_MEMBER_USA    ON TABLE RAW.MEMBER_USA_RAW    APPEND_ONLY = TRUE;
CREATE STREAM IF NOT EXISTS RAW.STRM_MEMBER_IND    ON TABLE RAW.MEMBER_IND_RAW    APPEND_ONLY = TRUE;
CREATE STREAM IF NOT EXISTS RAW.STRM_MEMBER_AUS    ON TABLE RAW.MEMBER_AUS_RAW    APPEND_ONLY = TRUE;
CREATE STREAM IF NOT EXISTS RAW.STRM_REDEMPTION    ON TABLE RAW.REDEMPTION_FEED_RAW APPEND_ONLY = TRUE;

-- Task DAG. In production 06/07/08/09 are wrapped as stored procedures that
-- read from the streams above instead of the full RAW tables and do not
-- TRUNCATE staging. The root task only fires when new data has arrived.
CREATE OR REPLACE TASK RAW.T1_LOAD_STAGING
  WAREHOUSE = WH_SKYPOINTS
  SCHEDULE  = 'USING CRON 0 */1 * * * UTC'
  WHEN SYSTEM$STREAM_HAS_DATA('RAW.STRM_MEMBER_GLOBAL')
    OR SYSTEM$STREAM_HAS_DATA('RAW.STRM_MEMBER_USA')
    OR SYSTEM$STREAM_HAS_DATA('RAW.STRM_MEMBER_IND')
    OR SYSTEM$STREAM_HAS_DATA('RAW.STRM_MEMBER_AUS')
AS
  SELECT 'call STG.SP_LOAD_MEMBER_STAGING()';      -- placeholder for the 06 logic

CREATE OR REPLACE TASK RAW.T2_MASTER_AND_COUNTRY
  WAREHOUSE = WH_SKYPOINTS
  AFTER RAW.T1_LOAD_STAGING
AS
  SELECT 'call CORE.SP_MERGE_MEMBER_CURRENT(); call TGT.SP_REFRESH_COUNTRY_TABLES(...)';

CREATE OR REPLACE TASK RAW.T3_REDEMPTIONS
  WAREHOUSE = WH_SKYPOINTS
  AFTER RAW.T2_MASTER_AND_COUNTRY
AS
  SELECT 'call CORE.SP_LOAD_REDEMPTIONS()';

CREATE OR REPLACE TASK RAW.T4_DQ_CHECKS
  WAREHOUSE = WH_SKYPOINTS
  AFTER RAW.T3_REDEMPTIONS
AS
  SELECT 'call AUDIT.SP_RUN_DQ_CHECKS()  -- raise + email alert if any ERROR check FAILs';

-- Tasks are created SUSPENDED. To enable (children first, root last):
-- ALTER TASK RAW.T4_DQ_CHECKS RESUME; ... ALTER TASK RAW.T1_LOAD_STAGING RESUME;
