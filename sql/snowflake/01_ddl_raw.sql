-- =============================================================================
-- 01_ddl_raw.sql : RAW / landing tables  (Deliverable 1 - part 1)
-- -----------------------------------------------------------------------------
-- Principles
--   * Schema-on-read: every source field is VARCHAR, so one malformed value
--     (e.g. AUS enrollment date "2021-13-13") can never fail the load.
--   * One raw table per source layout. The four member sources all have
--     different columns, date formats and keys, so they are mapped to one
--     common shape in STG, not here.
--   * Full lineage on every row: file name, row number, load time.
-- =============================================================================
USE DATABASE SKYPOINTS;

-- Global loyalty extract (pipe file from the brief)
CREATE TABLE IF NOT EXISTS RAW.MEMBER_GLOBAL_RAW (
    RAW_LINE            VARCHAR       NOT NULL,
    SOURCE_FILE_NAME    VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER   NUMBER        NOT NULL,
    LOAD_TS             TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
) COMMENT = 'Global member pipe file, one line per row (H + D records)';

-- USA.csv : ID,Name,TierCode,EnrollmentDate,FlightDate   (no DOB, no country)
CREATE TABLE IF NOT EXISTS RAW.MEMBER_USA_RAW (
    ID                  VARCHAR,
    NAME                VARCHAR,
    TIER_CODE           VARCHAR,
    ENROLLMENT_DATE     VARCHAR,      -- MMDDYYYY with leading zero lost: 1052022
    FLIGHT_DATE         VARCHAR,
    SOURCE_FILE_NAME    VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER   NUMBER        NOT NULL,
    LOAD_TS             TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- IND.csv : ID,Name,DOB,TierCode,EnrollmentDate,Individual or Corporate,Flight Date
CREATE TABLE IF NOT EXISTS RAW.MEMBER_IND_RAW (
    ID                  VARCHAR,
    NAME                VARCHAR,
    DOB                 VARCHAR,      -- M/D/YYYY
    TIER_CODE           VARCHAR,
    ENROLLMENT_DATE     VARCHAR,
    MEMBER_TYPE         VARCHAR,      -- I = Individual, C = Corporate
    FLIGHT_DATE         VARCHAR,
    SOURCE_FILE_NAME    VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER   NUMBER        NOT NULL,
    LOAD_TS             TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- AUS.xlsx (saved as CSV) : Unique ID,Member Name,Tier Type,Date of Birth,
--                           Date of Enrollment,Date of Flight
CREATE TABLE IF NOT EXISTS RAW.MEMBER_AUS_RAW (
    ID                  VARCHAR,
    NAME                VARCHAR,
    TIER_CODE           VARCHAR,
    DOB                 VARCHAR,      -- YYYY-MM-DD, literal 'NULL' seen
    ENROLLMENT_DATE     VARCHAR,
    FLIGHT_DATE         VARCHAR,
    SOURCE_FILE_NAME    VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER   NUMBER        NOT NULL,
    LOAD_TS             TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Partner-airline redemption feed, one member JSON document per row
CREATE TABLE IF NOT EXISTS RAW.REDEMPTION_FEED_RAW (
    PAYLOAD             VARIANT       NOT NULL,
    SOURCE_FILE_NAME    VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER   NUMBER        NOT NULL,
    LOAD_TS             TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

-- Production notes (billions of rows/day):
--   * add FILE_BUSINESS_DATE and CLUSTER BY (FILE_BUSINESS_DATE) so daily
--     batches prune; set DATA_RETENTION_TIME_IN_DAYS low on RAW.
--   * RAW is append-only; STREAMs on these tables feed STG incrementally (10).
