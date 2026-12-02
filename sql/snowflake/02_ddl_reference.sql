-- =============================================================================
-- 02_ddl_reference.sql : reference data that drives routing and validation
-- -----------------------------------------------------------------------------
-- Country values arrive in mixed styles: USA / IND / CAN (ISO-3), AU (ISO-2),
-- PHIL (neither), and the CSV extracts carry no country at all (the country is
-- implied by which file it is). Everything is normalised to ISO-3166 alpha-3
-- through REF.COUNTRY_ALIAS, and the target table name comes from REF.COUNTRY,
-- so onboarding a new country is an INSERT, not a code change.
-- =============================================================================
USE DATABASE SKYPOINTS;

CREATE OR REPLACE TABLE REF.COUNTRY (
    COUNTRY_CODE   VARCHAR(3)   NOT NULL PRIMARY KEY,   -- ISO-3166 alpha-3
    COUNTRY_NAME   VARCHAR(100) NOT NULL,
    TARGET_TABLE   VARCHAR(255) NOT NULL                -- e.g. TABLE_INDIA
);
INSERT INTO REF.COUNTRY VALUES
    ('USA', 'United States', 'TABLE_USA'),
    ('IND', 'India',         'TABLE_INDIA'),
    ('PHL', 'Philippines',   'TABLE_PHILIPPINES'),
    ('CAN', 'Canada',        'TABLE_CANADA'),
    ('AUS', 'Australia',     'TABLE_AUSTRALIA');

CREATE OR REPLACE TABLE REF.COUNTRY_ALIAS (
    ALIAS          VARCHAR(10)  NOT NULL PRIMARY KEY,   -- upper-cased source value
    COUNTRY_CODE   VARCHAR(3)   NOT NULL
);
INSERT INTO REF.COUNTRY_ALIAS VALUES
    ('USA','USA'), ('US','USA'),
    ('IND','IND'), ('IN','IND'),
    ('PHL','PHL'), ('PH','PHL'), ('PHIL','PHL'),
    ('CAN','CAN'),
    ('AUS','AUS'), ('AU','AUS');
-- 'CA' deliberately NOT mapped: this feed also uses CA as a US *state* code
-- (Elena), so a country value of CA is ambiguous. Unmapped values are rejected
-- for review instead of being guessed.

CREATE OR REPLACE TABLE REF.TIER (
    TIER_CODE      VARCHAR(5)   NOT NULL PRIMARY KEY,
    TIER_NAME      VARCHAR(50)  NOT NULL
);
INSERT INTO REF.TIER VALUES ('SLV','Silver'), ('GLD','Gold'), ('PLT','Platinum');

-- One row per inbound member feed: which country a file implies and which
-- date format each source uses. Parsing rules live in data, not in code.
CREATE OR REPLACE TABLE REF.SOURCE_FEED (
    SOURCE_SYSTEM  VARCHAR(20)  NOT NULL PRIMARY KEY,
    FILE_PATTERN   VARCHAR(100) NOT NULL,
    COUNTRY_CODE   VARCHAR(3),              -- NULL = country comes from the record
    DATE_FORMAT    VARCHAR(20)  NOT NULL,   -- enrollment / flight dates
    DOB_FORMAT     VARCHAR(20)              -- NULL = source has no DOB
);
INSERT INTO REF.SOURCE_FEED VALUES
    ('GLOBAL', '.*SKYPOINTS_MBR_.*',  NULL,  'YYYYMMDD',   'MMDDYYYY'),
    ('USA',    '.*USA[.]csv.*',       'USA', 'MMDDYYYY',   NULL),
    ('IND',    '.*IND[.]csv.*',       'IND', 'M/D/YYYY',   'M/D/YYYY'),
    ('AUS',    '.*AUS[.]csv.*',       'AUS', 'YYYY-MM-DD', 'YYYY-MM-DD');

-- -----------------------------------------------------------------------------
-- Date parser shared by every source. Returns NULL (never fails) for blanks,
-- the literal 'NULL', and impossible dates such as 2021-13-13.
--   MMDDYYYY : left-pads to 8 so 1052022 -> 01052022 (leading zero lost upstream)
--   M/D/YYYY : pads each part so 1/1/2022 parses as 01/01/2022
-- -----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION REF.PARSE_DATE(V VARCHAR, FMT VARCHAR)
RETURNS DATE
AS
$$
    CASE
        WHEN V IS NULL OR UPPER(TRIM(V)) IN ('', 'NULL', 'NA', 'N/A') THEN NULL
        WHEN FMT = 'YYYYMMDD'   THEN TRY_TO_DATE(TRIM(V), 'YYYYMMDD')
        WHEN FMT = 'YYYY-MM-DD' THEN TRY_TO_DATE(TRIM(V), 'YYYY-MM-DD')
        WHEN FMT = 'MMDDYYYY'   THEN IFF(LENGTH(TRIM(V)) IN (7, 8),
                                         TRY_TO_DATE(LPAD(TRIM(V), 8, '0'), 'MMDDYYYY'), NULL)
        WHEN FMT = 'M/D/YYYY'   THEN TRY_TO_DATE(
                                         LPAD(SPLIT_PART(TRIM(V), '/', 1), 2, '0') || '/' ||
                                         LPAD(SPLIT_PART(TRIM(V), '/', 2), 2, '0') || '/' ||
                                         SPLIT_PART(TRIM(V), '/', 3), 'MM/DD/YYYY')
    END
$$;
