-- =============================================================================
-- 04_ddl_core_and_targets.sql : member master, id cross-reference, redemptions,
--                               per-country target tables   (Deliverable 1)
-- -----------------------------------------------------------------------------
-- CORE.MEMBER_CURRENT holds exactly one row per MEMBER_KEY: the latest record.
-- Country tables are derived from it, so a member can only ever sit in one
-- country table - that is what makes "latest record wins" safe.
-- =============================================================================
USE DATABASE SKYPOINTS;

CREATE OR REPLACE TABLE CORE.MEMBER_CURRENT (
    MEMBER_KEY              VARCHAR(255)  NOT NULL PRIMARY KEY,
    MEMBER_NAME             VARCHAR(255)  NOT NULL,
    SOURCE_SYSTEM           VARCHAR(20)   NOT NULL,   -- source of the winning record
    SOURCE_MEMBER_ID        VARCHAR(18)   NOT NULL,
    ENROLLMENT_DATE         DATE          NOT NULL,
    LAST_FLIGHT_DATE        DATE,
    TIER_CODE               VARCHAR(5),
    AGENT_NAME              VARCHAR(255),
    STATE                   VARCHAR(5),
    COUNTRY_CODE            VARCHAR(3)    NOT NULL,
    PREVIOUS_COUNTRY_CODE   VARCHAR(3),               -- set when the member moved
    POST_CODE               VARCHAR(10),
    DATE_OF_BIRTH           DATE,
    IS_ACTIVE               VARCHAR(1),
    MEMBER_TYPE             VARCHAR(1),
    AGE                     NUMBER(3),
    DAYS_SINCE_LAST_FLIGHT  NUMBER(6),
    STALE_MEMBER            BOOLEAN,
    AS_OF_DATE              DATE,
    DQ_WARNINGS             ARRAY,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    LAST_RUN_ID             VARCHAR,                  -- run that last changed this row
    UPDATED_TS              TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (COUNTRY_CODE)
COMMENT = 'One row per member, latest record wins. Source for all country tables.';

-- Every (source, id) ever seen for a member, including records that lost the
-- "latest wins" race. Lets the redemption feed (which carries a source member
-- id, not a name) find the member wherever they live now.
CREATE OR REPLACE TABLE CORE.MEMBER_ID_XREF (
    SOURCE_SYSTEM           VARCHAR(20)   NOT NULL,
    SOURCE_MEMBER_ID        VARCHAR(18)   NOT NULL,
    MEMBER_KEY              VARCHAR(255)  NOT NULL,
    PRIMARY KEY (SOURCE_SYSTEM, SOURCE_MEMBER_ID)
);

CREATE OR REPLACE TABLE CORE.MEMBER_REDEMPTION (
    TXN_ID                  VARCHAR(50)   NOT NULL PRIMARY KEY,
    MEMBER_ID               VARCHAR(18)   NOT NULL,
    TXN_DATE                DATE          NOT NULL,
    FEED_DATE               DATE          NOT NULL,   -- latest feed that reported it
    PARTNER                 VARCHAR(100),
    MILES_REDEEMED          NUMBER(12,0)  NOT NULL,
    STATUS                  VARCHAR(20)   NOT NULL,   -- PENDING -> COMPLETED updates in place
    DQ_WARNINGS             ARRAY,
    SOURCE_FILE_NAME        VARCHAR       NOT NULL,
    UPDATED_TS              TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
)
CLUSTER BY (TXN_DATE);

-- -----------------------------------------------------------------------------
-- Country tables: one template, cloned per country => identical schemas.
-- -----------------------------------------------------------------------------
CREATE OR REPLACE TABLE TGT.MEMBER_COUNTRY_TEMPLATE (
    MEMBER_KEY              VARCHAR(255)  NOT NULL PRIMARY KEY,
    MEMBER_NAME             VARCHAR(255)  NOT NULL,
    SOURCE_MEMBER_ID        VARCHAR(18)   NOT NULL,
    ENROLLMENT_DATE         DATE          NOT NULL,
    LAST_FLIGHT_DATE        DATE,
    TIER_CODE               VARCHAR(5),
    AGENT_NAME              VARCHAR(255),
    STATE                   VARCHAR(5),
    COUNTRY_CODE            VARCHAR(3)    NOT NULL,
    POST_CODE               VARCHAR(10),
    DATE_OF_BIRTH           DATE,
    IS_ACTIVE               VARCHAR(1),
    MEMBER_TYPE             VARCHAR(1),
    AGE                     NUMBER(3),
    STALE_MEMBER            BOOLEAN,
    UPDATED_TS              TIMESTAMP_NTZ DEFAULT CURRENT_TIMESTAMP()
);

CREATE OR REPLACE TABLE TGT.TABLE_USA         LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
CREATE OR REPLACE TABLE TGT.TABLE_INDIA       LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
CREATE OR REPLACE TABLE TGT.TABLE_PHILIPPINES LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
CREATE OR REPLACE TABLE TGT.TABLE_CANADA      LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
CREATE OR REPLACE TABLE TGT.TABLE_AUSTRALIA   LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
