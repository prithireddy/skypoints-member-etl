-- =============================================================================
-- 03_ddl_staging.sql : typed + validated + enriched staging  (Deliverable 1)
-- -----------------------------------------------------------------------------
-- One common shape for all four member sources. Fixes vs. the "intermediate
-- table" in the brief:
--   * COUNTRY_CODE, not "County"; normalised ISO-3 (PHIL -> PHL, AU -> AUS).
--   * DATE_OF_BIRTH is a DATE, never a number -> no lost leading zero.
--   * MEMBER_ID stays VARCHAR(18) as per spec.
--   * MEMBER_KEY = UPPER(TRIM(Member_Name)): the spec marks Member Name as the
--     key column, and the country extracts reuse IDs 1,2,3 so ID cannot match
--     a member across countries (Mike is ID 1 in AUS and ID 3 in USA).
--   * Derived: AGE, DAYS_SINCE_LAST_FLIGHT, STALE_MEMBER (Deliverable 2).
--   * Rows failing a blocking rule go to MEMBER_PROFILE_REJECT with reasons;
--     non-blocking issues travel with the row in DQ_WARNINGS.
-- =============================================================================
USE DATABASE SKYPOINTS;

CREATE OR REPLACE TABLE STG.MEMBER_PROFILE_STG (
    MEMBER_KEY              VARCHAR(255)  NOT NULL,   -- business key (spec: Member Name)
    SOURCE_SYSTEM           VARCHAR(20)   NOT NULL,   -- GLOBAL | USA | IND | AUS
    SOURCE_MEMBER_ID        VARCHAR(18)   NOT NULL,   -- id as sent by that source
    MEMBER_NAME             VARCHAR(255)  NOT NULL,
    ENROLLMENT_DATE         DATE          NOT NULL,
    LAST_FLIGHT_DATE        DATE,
    TIER_CODE               VARCHAR(5),
    AGENT_NAME              VARCHAR(255),
    STATE                   VARCHAR(5),
    COUNTRY_RAW             VARCHAR(5),
    COUNTRY_CODE            VARCHAR(3)    NOT NULL,
    POST_CODE               VARCHAR(10),              -- spec says INT; kept text (leading zeros)
    DATE_OF_BIRTH           DATE,
    IS_ACTIVE               VARCHAR(1),
    MEMBER_TYPE             VARCHAR(1),               -- I / C (IND feed only)
    -- Deliverable 2: derived columns
    AGE                     NUMBER(3),
    DAYS_SINCE_LAST_FLIGHT  NUMBER(6),
    STALE_MEMBER            BOOLEAN,
    AS_OF_DATE              DATE          NOT NULL,
    -- data quality + lineage
    DQ_WARNINGS             ARRAY,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER       NUMBER        NOT NULL,
    LOAD_TS                 TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG.MEMBER_PROFILE_REJECT (
    SOURCE_SYSTEM           VARCHAR(20)   NOT NULL,
    RAW_RECORD              OBJECT,                   -- the original values, untouched
    REJECT_REASONS          ARRAY         NOT NULL,
    DQ_WARNINGS             ARRAY,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER       NUMBER        NOT NULL,
    LOAD_TS                 TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG.REDEMPTION_STG (
    TXN_ID                  VARCHAR(50)   NOT NULL,
    MEMBER_ID               VARCHAR(18)   NOT NULL,
    FEED_DATE               DATE          NOT NULL,
    TXN_DATE                DATE          NOT NULL,
    PARTNER                 VARCHAR(100),
    MILES_REDEEMED          NUMBER(12,0)  NOT NULL,
    STATUS                  VARCHAR(20)   NOT NULL,
    DQ_WARNINGS             ARRAY,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER       NUMBER        NOT NULL,
    LOAD_TS                 TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE STG.REDEMPTION_REJECT (
    RAW_TXN                 VARIANT,
    MEMBER_ID               VARCHAR,
    FEED_DATE               VARCHAR,
    REJECT_REASONS          ARRAY         NOT NULL,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    SOURCE_ROW_NUMBER       NUMBER        NOT NULL,
    LOAD_TS                 TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);
