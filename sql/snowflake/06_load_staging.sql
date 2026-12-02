-- =============================================================================
-- 06_load_staging.sql : RAW -> STG with validation and derived columns
--                       (Deliverables 2 and 5)
-- -----------------------------------------------------------------------------
-- 1. Map the four source layouts onto one common shape (all text).
-- 2. Type it using the per-source date format from REF.SOURCE_FEED.
-- 3. Derive AGE, DAYS_SINCE_LAST_FLIGHT, STALE_MEMBER.
-- 4. Evaluate rules: blocking -> REJECT_REASONS, non-blocking -> DQ_WARNINGS.
-- 5. One multi-table INSERT routes each row to STG or REJECT in a single scan.
--
-- AS_OF_DATE: Age and staleness are relative to the run date. It is stored on
-- every row so a re-run on the same day is reproducible.
-- STALE_MEMBER rule: days since Last_Flight_Date > 90. A member who has never
-- flown is measured from Enrollment_Date instead, so a member who enrolled
-- yesterday is not "stale" just because they have no flight yet.
-- =============================================================================
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

SET AS_OF_DATE = CURRENT_DATE();

-- Demo = full refresh of staging. Production processes only new RAW rows via
-- streams (see 10_orchestration.sql) instead of truncating.
TRUNCATE TABLE STG.MEMBER_PROFILE_STG;
TRUNCATE TABLE STG.MEMBER_PROFILE_REJECT;

INSERT FIRST
    WHEN ARRAY_SIZE(REJECT_REASONS) = 0 THEN
        INTO STG.MEMBER_PROFILE_STG (
            MEMBER_KEY, SOURCE_SYSTEM, SOURCE_MEMBER_ID, MEMBER_NAME, ENROLLMENT_DATE,
            LAST_FLIGHT_DATE, TIER_CODE, AGENT_NAME, STATE, COUNTRY_RAW, COUNTRY_CODE,
            POST_CODE, DATE_OF_BIRTH, IS_ACTIVE, MEMBER_TYPE, AGE, DAYS_SINCE_LAST_FLIGHT,
            STALE_MEMBER, AS_OF_DATE, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
        VALUES (
            MEMBER_KEY, SOURCE_SYSTEM, SOURCE_MEMBER_ID, MEMBER_NAME, ENROLLMENT_DATE,
            LAST_FLIGHT_DATE, TIER_CODE, AGENT_NAME, STATE, COUNTRY_RAW, COUNTRY_CODE,
            POST_CODE, DATE_OF_BIRTH, IS_ACTIVE, MEMBER_TYPE, AGE, DAYS_SINCE_LAST_FLIGHT,
            STALE_MEMBER, AS_OF_DATE, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
    ELSE
        INTO STG.MEMBER_PROFILE_REJECT (
            SOURCE_SYSTEM, RAW_RECORD, REJECT_REASONS, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
        VALUES (
            SOURCE_SYSTEM, RAW_RECORD, REJECT_REASONS, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
SELECT *
FROM (
    WITH
    -- ---------------------------------------------------------------- 1. map
    global_split AS (
        -- "|D|Elena|223457|..." -> ['', 'D', 'Elena', '223457', ...]
        SELECT SPLIT(RAW_LINE, '|') AS P, RAW_LINE, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER
        FROM RAW.MEMBER_GLOBAL_RAW
        WHERE NOT STARTSWITH(RAW_LINE, '|H|')            -- header handled in 05/09
    ),
    unified AS (
        SELECT 'GLOBAL' AS SOURCE_SYSTEM,
               NULLIF(TRIM(P[3]::VARCHAR), '')  AS SOURCE_MEMBER_ID,
               NULLIF(TRIM(P[2]::VARCHAR), '')  AS MEMBER_NAME,
               NULLIF(TRIM(P[4]::VARCHAR), '')  AS ENROLL_TXT,
               NULLIF(TRIM(P[5]::VARCHAR), '')  AS FLIGHT_TXT,
               NULLIF(TRIM(P[6]::VARCHAR), '')  AS TIER_TXT,
               NULLIF(TRIM(P[7]::VARCHAR), '')  AS AGENT_NAME,
               NULLIF(TRIM(P[8]::VARCHAR), '')  AS STATE,
               NULLIF(TRIM(P[9]::VARCHAR), '')  AS COUNTRY_RAW,
               NULLIF(TRIM(P[10]::VARCHAR), '') AS DOB_TXT,
               NULLIF(TRIM(P[11]::VARCHAR), '') AS IS_ACTIVE,
               NULL::VARCHAR                    AS MEMBER_TYPE,
               (P[1]::VARCHAR = 'D' AND ARRAY_SIZE(P) = 12) AS LAYOUT_OK,  -- '' + D + 10 fields
               OBJECT_CONSTRUCT('raw_line', RAW_LINE)      AS RAW_RECORD,
               SOURCE_FILE_NAME, SOURCE_ROW_NUMBER
        FROM global_split
        UNION ALL
        SELECT 'USA', ID, NAME, ENROLLMENT_DATE, FLIGHT_DATE, TIER_CODE, NULL, NULL, NULL,
               NULL, NULL, NULL, TRUE,
               OBJECT_CONSTRUCT_KEEP_NULL('ID', ID, 'Name', NAME, 'TierCode', TIER_CODE,
                   'EnrollmentDate', ENROLLMENT_DATE, 'FlightDate', FLIGHT_DATE),
               SOURCE_FILE_NAME, SOURCE_ROW_NUMBER
        FROM RAW.MEMBER_USA_RAW
        UNION ALL
        SELECT 'IND', ID, NAME, ENROLLMENT_DATE, FLIGHT_DATE, TIER_CODE, NULL, NULL, NULL,
               DOB, NULL, MEMBER_TYPE, TRUE,
               OBJECT_CONSTRUCT_KEEP_NULL('ID', ID, 'Name', NAME, 'DOB', DOB, 'TierCode', TIER_CODE,
                   'EnrollmentDate', ENROLLMENT_DATE, 'Individual or Corporate', MEMBER_TYPE,
                   'Flight Date', FLIGHT_DATE),
               SOURCE_FILE_NAME, SOURCE_ROW_NUMBER
        FROM RAW.MEMBER_IND_RAW
        UNION ALL
        SELECT 'AUS', ID, NAME, ENROLLMENT_DATE, FLIGHT_DATE, TIER_CODE, NULL, NULL, NULL,
               DOB, NULL, NULL, TRUE,
               OBJECT_CONSTRUCT_KEEP_NULL('Unique ID', ID, 'Member Name', NAME, 'Tier Type', TIER_CODE,
                   'Date of Birth', DOB, 'Date of Enrollment', ENROLLMENT_DATE, 'Date of Flight', FLIGHT_DATE),
               SOURCE_FILE_NAME, SOURCE_ROW_NUMBER
        FROM RAW.MEMBER_AUS_RAW
    ),
    -- --------------------------------------------------------------- 2. type
    typed AS (
        SELECT u.*,
               UPPER(TRIM(u.MEMBER_NAME))                       AS MEMBER_KEY,
               UPPER(TRIM(u.TIER_TXT))                          AS TIER_CODE,
               REF.PARSE_DATE(u.ENROLL_TXT, f.DATE_FORMAT)      AS ENROLLMENT_DATE,
               REF.PARSE_DATE(u.FLIGHT_TXT, f.DATE_FORMAT)      AS LAST_FLIGHT_DATE,
               REF.PARSE_DATE(u.DOB_TXT,    f.DOB_FORMAT)       AS DATE_OF_BIRTH,
               COALESCE(f.COUNTRY_CODE, a.COUNTRY_CODE)         AS COUNTRY_CODE,
               f.DATE_FORMAT, f.DOB_FORMAT,
               t.TIER_CODE IS NOT NULL                          AS TIER_KNOWN,
               NULL::VARCHAR                                    AS POST_CODE,  -- in spec, absent from every feed
               $AS_OF_DATE::DATE                                AS AS_OF_DATE
        FROM unified u
        JOIN REF.SOURCE_FEED f        ON f.SOURCE_SYSTEM = u.SOURCE_SYSTEM
        LEFT JOIN REF.COUNTRY_ALIAS a ON a.ALIAS = UPPER(TRIM(u.COUNTRY_RAW))
        LEFT JOIN REF.TIER t          ON t.TIER_CODE = UPPER(TRIM(u.TIER_TXT))
    ),
    -- ------------------------------------------------------------- 3. derive
    derived AS (
        SELECT *,
               DATEDIFF('year', DATE_OF_BIRTH, AS_OF_DATE)
                 - IFF(DATEADD('year', DATEDIFF('year', DATE_OF_BIRTH, AS_OF_DATE), DATE_OF_BIRTH) > AS_OF_DATE, 1, 0)
                                                                   AS AGE,
               DATEDIFF('day', LAST_FLIGHT_DATE, AS_OF_DATE)       AS DAYS_SINCE_LAST_FLIGHT,
               DATEDIFF('day', COALESCE(LAST_FLIGHT_DATE, ENROLLMENT_DATE), AS_OF_DATE) > 90
                                                                   AS STALE_MEMBER
        FROM typed
    )
    -- ----------------------------------------------------------- 4. validate
    SELECT d.*,
        ARRAY_CONSTRUCT_COMPACT(                                     -- BLOCKING
            IFF(NOT LAYOUT_OK,                       'FIELD_COUNT_MISMATCH', NULL),
            IFF(MEMBER_NAME IS NULL,                 'MANDATORY_MISSING:MEMBER_NAME', NULL),
            IFF(SOURCE_MEMBER_ID IS NULL,            'MANDATORY_MISSING:MEMBER_ID', NULL),
            IFF(ENROLL_TXT IS NULL OR UPPER(ENROLL_TXT) = 'NULL',
                                                     'MANDATORY_MISSING:ENROLLMENT_DATE', NULL),
            IFF(ENROLL_TXT IS NOT NULL AND UPPER(ENROLL_TXT) <> 'NULL' AND ENROLLMENT_DATE IS NULL,
                                                     'INVALID_DATE:ENROLLMENT_DATE', NULL),
            IFF(ENROLLMENT_DATE > AS_OF_DATE,        'FUTURE_DATE:ENROLLMENT_DATE', NULL),
            IFF(LENGTH(MEMBER_NAME) > 255,           'LENGTH_EXCEEDED:MEMBER_NAME', NULL),
            IFF(LENGTH(SOURCE_MEMBER_ID) > 18,       'LENGTH_EXCEEDED:MEMBER_ID', NULL),
            IFF(COUNTRY_CODE IS NULL,                'UNKNOWN_COUNTRY:' || COALESCE(COUNTRY_RAW, '<null>'), NULL)
        ) AS REJECT_REASONS,
        ARRAY_CONSTRUCT_COMPACT(                                     -- NON-BLOCKING
            IFF(FLIGHT_TXT IS NOT NULL AND UPPER(FLIGHT_TXT) <> 'NULL' AND LAST_FLIGHT_DATE IS NULL,
                                                     'INVALID_DATE:LAST_FLIGHT_DATE', NULL),
            IFF(DOB_TXT IS NOT NULL AND UPPER(DOB_TXT) <> 'NULL' AND DATE_OF_BIRTH IS NULL,
                                                     'INVALID_DATE:DOB', NULL),
            IFF(UPPER(DOB_TXT) = 'NULL' OR UPPER(FLIGHT_TXT) = 'NULL',
                                                     'NULL_STRING_IN_SOURCE', NULL),
            IFF(DATE_FORMAT = 'MMDDYYYY' AND (LENGTH(ENROLL_TXT) = 7 OR LENGTH(FLIGHT_TXT) = 7),
                                                     'AMBIGUOUS_7_DIGIT_DATE', NULL),   -- 1052022: Jan-05 or Oct-5?
            IFF(DOB_FORMAT = 'MMDDYYYY' AND LENGTH(DOB_TXT) = 7,
                                                     'AMBIGUOUS_7_DIGIT_DATE:DOB', NULL),
            IFF(DOB_FORMAT IS NULL,                  'SOURCE_HAS_NO_DOB', NULL),
            IFF(LAST_FLIGHT_DATE < ENROLLMENT_DATE,  'FLIGHT_BEFORE_ENROLLMENT', NULL),
            IFF(LAST_FLIGHT_DATE > AS_OF_DATE,       'FUTURE_DATE:LAST_FLIGHT_DATE', NULL),
            IFF(DATE_OF_BIRTH >= ENROLLMENT_DATE,    'DOB_NOT_BEFORE_ENROLLMENT', NULL),
            IFF(AGE NOT BETWEEN 0 AND 120,           'AGE_OUT_OF_RANGE', NULL),
            IFF(TIER_CODE IS NOT NULL AND NOT TIER_KNOWN,
                                                     'UNKNOWN_TIER_CODE:' || TIER_CODE, NULL),
            IFF(IS_ACTIVE IS NOT NULL AND IS_ACTIVE NOT IN ('A', 'I'),
                                                     'INVALID_ACTIVE_FLAG', NULL),
            IFF(MEMBER_TYPE IS NOT NULL AND MEMBER_TYPE NOT IN ('I', 'C'),
                                                     'INVALID_MEMBER_TYPE', NULL),
            IFF(NOT RLIKE(SOURCE_MEMBER_ID, '^[0-9]+$'), 'MEMBER_ID_NOT_NUMERIC', NULL),
            IFF(COUNTRY_RAW IS NOT NULL AND UPPER(TRIM(COUNTRY_RAW)) <> COUNTRY_CODE,
                                                     'COUNTRY_ALIAS_MAPPED:' || COUNTRY_RAW || '->' || COUNTRY_CODE, NULL),
            IFF(COUNT(*) OVER (PARTITION BY SOURCE_SYSTEM, SOURCE_MEMBER_ID) > 1,
                                                     'DUPLICATE_ID_IN_SOURCE', NULL),
            IFF(COUNT(*) OVER (PARTITION BY MEMBER_KEY) > 1,
                                                     'MEMBER_IN_MULTIPLE_SOURCES', NULL)
        ) AS DQ_WARNINGS
    FROM derived d
);

-- Quick look ------------------------------------------------------------------
SELECT SOURCE_SYSTEM, MEMBER_NAME, COUNTRY_CODE, ENROLLMENT_DATE, LAST_FLIGHT_DATE,
       DATE_OF_BIRTH, AGE, DAYS_SINCE_LAST_FLIGHT, STALE_MEMBER, DQ_WARNINGS
FROM STG.MEMBER_PROFILE_STG
ORDER BY SOURCE_SYSTEM, SOURCE_ROW_NUMBER;

SELECT SOURCE_SYSTEM, RAW_RECORD, REJECT_REASONS FROM STG.MEMBER_PROFILE_REJECT;
