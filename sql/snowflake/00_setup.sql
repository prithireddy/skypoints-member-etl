-- =============================================================================
-- 00_setup.sql : database, schemas, warehouse, file formats, stage
-- -----------------------------------------------------------------------------
-- Layering (medallion style):
--   RAW   : files landed as-is, every column VARCHAR / VARIANT. Never rejects.
--   STG   : typed, validated, enriched (Age, Stale_Member). Bad rows -> *_REJECT.
--   CORE  : conformed "latest record wins" member master + redemptions.
--   TGT   : one member table per country (TABLE_INDIA, TABLE_USA, ...).
--   REF   : reference data (countries, aliases, tiers, source feeds).
--   AUDIT : data-quality results.
-- Run as a role that can create databases (ACCOUNTADMIN / SYSADMIN on a trial).
-- =============================================================================
USE ROLE SYSADMIN;

CREATE WAREHOUSE IF NOT EXISTS WH_SKYPOINTS
  WAREHOUSE_SIZE = 'XSMALL' AUTO_SUSPEND = 60 AUTO_RESUME = TRUE
  INITIALLY_SUSPENDED = TRUE;
-- Production: separate WH_INGEST (small, many files) and WH_TRANSFORM
-- (large, multi-cluster) so ingestion never queues behind MERGEs.

CREATE DATABASE IF NOT EXISTS SKYPOINTS;
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

CREATE SCHEMA IF NOT EXISTS RAW;
CREATE SCHEMA IF NOT EXISTS STG;
CREATE SCHEMA IF NOT EXISTS CORE;
CREATE SCHEMA IF NOT EXISTS TGT;
CREATE SCHEMA IF NOT EXISTS REF;
CREATE SCHEMA IF NOT EXISTS AUDIT;

-- -----------------------------------------------------------------------------
-- File formats
-- -----------------------------------------------------------------------------
-- Country CSV extracts (USA.csv, IND.csv, AUS.csv). Layout drift (a column
-- added/dropped) must stop the load rather than shift DOB into the Tier
-- column, so 05 checks each file's header line BEFORE the COPY.
CREATE OR REPLACE FILE FORMAT RAW.FF_CSV_HEADER
  TYPE = CSV
  FIELD_DELIMITER = ','
  SKIP_HEADER = 1
  FIELD_OPTIONALLY_ENCLOSED_BY = '"'
  TRIM_SPACE = TRUE
  EMPTY_FIELD_AS_NULL = TRUE
  ERROR_ON_COLUMN_COUNT_MISMATCH = TRUE
  ENCODING = 'UTF8'
  COMPRESSION = AUTO;

-- Global pipe file "|H|..." / "|D|...". Landed one whole LINE per row and split
-- in SQL, so the H record can be checked and a bad line is kept verbatim.
-- Everything stays text: the brief's own staging table shows DOB 03051985
-- become 3051985 because it was typed as a number.
CREATE OR REPLACE FILE FORMAT RAW.FF_PIPE_LINE
  TYPE = CSV
  FIELD_DELIMITER = NONE
  SKIP_HEADER = 0
  SKIP_BLANK_LINES = TRUE
  ENCODING = 'UTF8'
  COMPRESSION = AUTO;

-- Redemption feed: newline-delimited JSON (one member document per line).
-- STRIP_OUTER_ARRAY also accepts a file that is a single JSON array.
CREATE OR REPLACE FILE FORMAT RAW.FF_JSON
  TYPE = JSON
  STRIP_OUTER_ARRAY = TRUE
  COMPRESSION = AUTO;

-- -----------------------------------------------------------------------------
-- Stage. Internal stage so the demo needs no cloud bucket. In production this
-- is an EXTERNAL stage (S3/ADLS/GCS) with Snowpipe AUTO_INGEST - see 10.
-- -----------------------------------------------------------------------------
CREATE STAGE IF NOT EXISTS RAW.LANDING
  DIRECTORY = (ENABLE = TRUE)
  COMMENT = 'Drop zone for member files and redemption feeds';
