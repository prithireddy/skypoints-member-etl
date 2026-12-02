-- =============================================================================
-- 09_validations.sql : data-quality checks after every run  (Deliverable 5)
-- -----------------------------------------------------------------------------
-- Row-level rules already ran in 06/08 (REJECT_REASONS / DQ_WARNINGS). These
-- are set-level checks: reconciliation, key uniqueness, routing correctness and
-- profiling for the issues visible in the sample data. Every run writes its
-- results to AUDIT.DQ_RESULTS, so quality can be trended over time.
--   FAIL  -> pipeline must stop / be investigated (ERROR severity)
--   WARN  -> data loaded but needs a data-steward look
--   PASS
-- =============================================================================
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

CREATE TABLE IF NOT EXISTS AUDIT.DQ_RESULTS (
    RUN_TS        TIMESTAMP_NTZ NOT NULL,
    CHECK_NAME    VARCHAR       NOT NULL,
    SEVERITY      VARCHAR       NOT NULL,   -- ERROR | WARN
    FAILED_COUNT  NUMBER        NOT NULL,
    STATUS        VARCHAR       NOT NULL,   -- PASS | FAIL | WARN
    DETAILS       VARCHAR
);

SET DQ_RUN_TS = CURRENT_TIMESTAMP()::TIMESTAMP_NTZ;

INSERT INTO AUDIT.DQ_RESULTS (RUN_TS, CHECK_NAME, SEVERITY, FAILED_COUNT, STATUS, DETAILS)
WITH checks AS (

    -- 1. Reconciliation: every landed detail row is either staged or rejected
    SELECT 'RECONCILE_RAW_EQ_STG_PLUS_REJECT' AS CHECK_NAME, 'ERROR' AS SEVERITY,
           ABS( (SELECT COUNT(*) FROM RAW.MEMBER_GLOBAL_RAW WHERE NOT STARTSWITH(RAW_LINE, '|H|'))
              + (SELECT COUNT(*) FROM RAW.MEMBER_USA_RAW)
              + (SELECT COUNT(*) FROM RAW.MEMBER_IND_RAW)
              + (SELECT COUNT(*) FROM RAW.MEMBER_AUS_RAW)
              - (SELECT COUNT(*) FROM STG.MEMBER_PROFILE_STG)
              - (SELECT COUNT(*) FROM STG.MEMBER_PROFILE_REJECT) ) AS FAILED_COUNT,
           'raw detail rows minus (staged + rejected)' AS DETAILS

    -- 2. Header contract of the global pipe file
    UNION ALL
    SELECT 'GLOBAL_HEADER_LAYOUT', 'ERROR',
           COUNT_IF(REGEXP_REPLACE(RAW_LINE, '\\r$', '') <>
               '|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Agent_Name|State|Country|DOB|Is_Active'),
           'H record differs from the agreed layout'
    FROM RAW.MEMBER_GLOBAL_RAW WHERE STARTSWITH(RAW_LINE, '|H|')

    -- 3. Mandatory fields present in staging (should be guaranteed by 06)
    UNION ALL
    SELECT 'MANDATORY_FIELDS_NOT_NULL', 'ERROR',
           COUNT_IF(MEMBER_NAME IS NULL OR SOURCE_MEMBER_ID IS NULL OR ENROLLMENT_DATE IS NULL),
           'Member Name, Member ID, Enrollment Date'
    FROM STG.MEMBER_PROFILE_STG

    -- 4. Key column uniqueness in the master
    UNION ALL
    SELECT 'MEMBER_KEY_UNIQUE_IN_MASTER', 'ERROR', COUNT(*), 'duplicate MEMBER_KEY in CORE.MEMBER_CURRENT'
    FROM (SELECT MEMBER_KEY FROM CORE.MEMBER_CURRENT GROUP BY 1 HAVING COUNT(*) > 1)

    -- 5. A member sits in exactly one country table
    UNION ALL
    SELECT 'MEMBER_IN_ONE_COUNTRY_TABLE', 'ERROR', COUNT(*), 'members found in more than one TABLE_<country>'
    FROM (SELECT MEMBER_KEY FROM (
              SELECT MEMBER_KEY FROM TGT.TABLE_USA         UNION ALL
              SELECT MEMBER_KEY FROM TGT.TABLE_INDIA       UNION ALL
              SELECT MEMBER_KEY FROM TGT.TABLE_PHILIPPINES UNION ALL
              SELECT MEMBER_KEY FROM TGT.TABLE_CANADA      UNION ALL
              SELECT MEMBER_KEY FROM TGT.TABLE_AUSTRALIA)
          GROUP BY 1 HAVING COUNT(*) > 1)

    -- 6. Country tables add up to the master
    UNION ALL
    SELECT 'COUNTRY_TABLES_RECONCILE_TO_MASTER', 'ERROR',
           ABS((SELECT COUNT(*) FROM CORE.MEMBER_CURRENT) - COUNT(*)),
           'master rows minus sum of country tables'
    FROM (SELECT MEMBER_KEY FROM TGT.TABLE_USA         UNION ALL
          SELECT MEMBER_KEY FROM TGT.TABLE_INDIA       UNION ALL
          SELECT MEMBER_KEY FROM TGT.TABLE_PHILIPPINES UNION ALL
          SELECT MEMBER_KEY FROM TGT.TABLE_CANADA      UNION ALL
          SELECT MEMBER_KEY FROM TGT.TABLE_AUSTRALIA)

    -- 7. Every row is in the right country table
    UNION ALL
    SELECT 'ROUTED_TO_CORRECT_COUNTRY', 'ERROR', COUNT_IF(COUNTRY_CODE <> EXPECTED_CODE),
           'rows whose COUNTRY_CODE does not match their table'
    FROM (SELECT COUNTRY_CODE, 'USA' AS EXPECTED_CODE FROM TGT.TABLE_USA         UNION ALL
          SELECT COUNTRY_CODE, 'IND' FROM TGT.TABLE_INDIA                       UNION ALL
          SELECT COUNTRY_CODE, 'PHL' FROM TGT.TABLE_PHILIPPINES                 UNION ALL
          SELECT COUNTRY_CODE, 'CAN' FROM TGT.TABLE_CANADA                      UNION ALL
          SELECT COUNTRY_CODE, 'AUS' FROM TGT.TABLE_AUSTRALIA)

    -- 8. Rejected member rows (e.g. AUS Jonnathan, enrollment 2021-13-13)
    UNION ALL
    SELECT 'MEMBER_ROWS_REJECTED', 'WARN', COUNT(*),
           LISTAGG(SOURCE_SYSTEM || ':' || ARRAY_TO_STRING(REJECT_REASONS, '|'), '; ')
    FROM STG.MEMBER_PROFILE_REJECT

    -- 9. Member-ID length outliers per source (Nora 22345, Jacob 2256 vs 6-digit ids)
    UNION ALL
    SELECT 'MEMBER_ID_LENGTH_OUTLIERS', 'WARN', COUNT(*),
           LISTAGG(SOURCE_SYSTEM || ':' || MEMBER_NAME || '=' || SOURCE_MEMBER_ID, '; ')
    FROM (
        SELECT SOURCE_SYSTEM, MEMBER_NAME, SOURCE_MEMBER_ID,
               LENGTH(SOURCE_MEMBER_ID) AS LEN,
               MODE(LENGTH(SOURCE_MEMBER_ID)) OVER (PARTITION BY SOURCE_SYSTEM) AS USUAL_LEN
        FROM STG.MEMBER_PROFILE_STG)
    WHERE LEN <> USUAL_LEN

    -- 10. Ids reused across sources -> ID alone is not a global key
    UNION ALL
    SELECT 'SOURCE_IDS_COLLIDE_ACROSS_SOURCES', 'WARN', COUNT(*),
           'same ID used by different members in different sources'
    FROM (SELECT SOURCE_MEMBER_ID FROM STG.MEMBER_PROFILE_STG
          GROUP BY 1 HAVING COUNT(DISTINCT MEMBER_KEY) > 1)

    -- 11. Members that moved country (latest-record-wins applied)
    UNION ALL
    SELECT 'MEMBERS_MOVED_COUNTRY', 'WARN', COUNT(*),
           LISTAGG(MEMBER_NAME || ':' || PREVIOUS_COUNTRY_CODE || '->' || COUNTRY_CODE, '; ')
    FROM CORE.MEMBER_CURRENT WHERE PREVIOUS_COUNTRY_CODE IS NOT NULL

    -- 12. Rows loaded with warnings (alias mapping, ambiguous dates, NULL strings ...)
    UNION ALL
    SELECT 'MEMBER_ROWS_WITH_WARNINGS', 'WARN', COUNT_IF(ARRAY_SIZE(DQ_WARNINGS) > 0),
           'see STG.MEMBER_PROFILE_STG.DQ_WARNINGS'
    FROM STG.MEMBER_PROFILE_STG

    -- 13. Spec column never supplied
    UNION ALL
    SELECT 'SPEC_COLUMN_POST_CODE_MISSING', 'WARN', IFF(COUNT(POST_CODE) = 0, 1, 0),
           'Post Code is in the spec (position 9) but no feed sends it'
    FROM STG.MEMBER_PROFILE_STG

    -- 14. Redemption key uniqueness
    UNION ALL
    SELECT 'TXN_ID_UNIQUE', 'ERROR', COUNT(*), 'duplicate TXN_ID in CORE.MEMBER_REDEMPTION'
    FROM (SELECT TXN_ID FROM CORE.MEMBER_REDEMPTION GROUP BY 1 HAVING COUNT(*) > 1)

    -- 15. Orphan redemptions (member id not known)
    UNION ALL
    SELECT 'ORPHAN_REDEMPTIONS', 'WARN', COUNT_IF(IS_ORPHAN),
           LISTAGG(IFF(IS_ORPHAN, TXN_ID || ':' || FEED_MEMBER_ID, NULL), '; ')
    FROM CORE.V_MEMBER_REDEMPTIONS

    -- 16. Rejected redemption rows
    UNION ALL
    SELECT 'REDEMPTION_ROWS_REJECTED', 'WARN', COUNT(*),
           LISTAGG(ARRAY_TO_STRING(REJECT_REASONS, '|'), '; ')
    FROM STG.REDEMPTION_REJECT
)
-- A check that cannot be evaluated (NULL count) is reported as -1 / FAIL
-- instead of breaking the whole insert, so the other checks still record.
SELECT COALESCE($DQ_RUN_TS::TIMESTAMP_NTZ, CURRENT_TIMESTAMP()::TIMESTAMP_NTZ),
       CHECK_NAME,
       SEVERITY,
       COALESCE(FAILED_COUNT, -1),
       CASE WHEN FAILED_COUNT IS NULL THEN 'FAIL'
            WHEN FAILED_COUNT = 0     THEN 'PASS'
            WHEN SEVERITY = 'ERROR'   THEN 'FAIL'
            ELSE 'WARN' END,
       IFF(FAILED_COUNT IS NULL, 'CHECK COULD NOT BE EVALUATED (NULL). ', '') || COALESCE(DETAILS, '')
FROM checks;

-- Report for this run: expect every ERROR check = PASS
SELECT CHECK_NAME, SEVERITY, STATUS, FAILED_COUNT, DETAILS
FROM AUDIT.DQ_RESULTS
WHERE RUN_TS = $DQ_RUN_TS
ORDER BY CASE STATUS WHEN 'FAIL' THEN 0 WHEN 'WARN' THEN 1 ELSE 2 END, CHECK_NAME;
