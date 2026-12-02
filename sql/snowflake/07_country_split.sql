-- =============================================================================
-- 07_country_split.sql : latest-record-wins master + per-country tables
--                        (Deliverable 3)
-- -----------------------------------------------------------------------------
-- "Latest record" ordering (most recent first):
--   1. LAST_FLIGHT_DATE   - most recent member activity
--   2. ENROLLMENT_DATE    - most recent (re-)enrolment
--   3. LOAD_TS, file, row - deterministic tie-break
-- Example in the data: Mike is in USA.csv (flight 2021-12-30) and AUS.xlsx
-- (flight 2022-08-01) -> the AUS record wins, Mike lands only in
-- TABLE_AUSTRALIA with PREVIOUS_COUNTRY_CODE = 'USA'.
--
-- Step A  STG -> CORE.MEMBER_CURRENT  (MERGE, one row per MEMBER_KEY)
-- Step B  STG -> CORE.MEMBER_ID_XREF  (every source id -> member)
-- Step C  CORE -> TGT.TABLE_<country> (procedure: delete movers, upsert residents)
-- =============================================================================
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

-- Every run gets an id; rows changed by this run are tagged with it and the
-- country refresh picks up exactly those rows (exact string match - no
-- timestamp precision / time-zone surprises).
-- (SET only accepts constant-style expressions, so not UUID_STRING();
--  CURRENT_TIMESTAMP is fixed for the statement and gives a readable id.)
SET RUN_ID = 'RUN_' || TO_VARCHAR(CURRENT_TIMESTAMP(), 'YYYYMMDD_HH24MISSFF6');

-- ----------------------------------------------------------------- Step A
MERGE INTO CORE.MEMBER_CURRENT t
USING (
    SELECT s.*,
           -- country of the next-most-recent record for the same member (in-batch move)
           LEAD(COUNTRY_CODE) OVER (PARTITION BY MEMBER_KEY ORDER BY
                LAST_FLIGHT_DATE DESC NULLS LAST, ENROLLMENT_DATE DESC,
                LOAD_TS DESC, SOURCE_FILE_NAME DESC, SOURCE_ROW_NUMBER DESC) AS PRIOR_COUNTRY_IN_BATCH
    FROM STG.MEMBER_PROFILE_STG s
    QUALIFY ROW_NUMBER() OVER (PARTITION BY MEMBER_KEY ORDER BY
                LAST_FLIGHT_DATE DESC NULLS LAST, ENROLLMENT_DATE DESC,
                LOAD_TS DESC, SOURCE_FILE_NAME DESC, SOURCE_ROW_NUMBER DESC) = 1
) s
ON t.MEMBER_KEY = s.MEMBER_KEY
-- only overwrite when the incoming record is at least as recent (protects
-- against a late-arriving OLD file overwriting newer data)
WHEN MATCHED AND (
        COALESCE(s.LAST_FLIGHT_DATE, '1900-01-01'::DATE) >  COALESCE(t.LAST_FLIGHT_DATE, '1900-01-01'::DATE)
     OR (COALESCE(s.LAST_FLIGHT_DATE, '1900-01-01'::DATE) = COALESCE(t.LAST_FLIGHT_DATE, '1900-01-01'::DATE)
         AND s.ENROLLMENT_DATE >= t.ENROLLMENT_DATE))
THEN UPDATE SET
    MEMBER_NAME            = s.MEMBER_NAME,
    SOURCE_SYSTEM          = s.SOURCE_SYSTEM,
    SOURCE_MEMBER_ID       = s.SOURCE_MEMBER_ID,
    ENROLLMENT_DATE        = s.ENROLLMENT_DATE,
    LAST_FLIGHT_DATE       = s.LAST_FLIGHT_DATE,
    TIER_CODE              = s.TIER_CODE,
    AGENT_NAME             = s.AGENT_NAME,
    STATE                  = s.STATE,
    PREVIOUS_COUNTRY_CODE  = IFF(t.COUNTRY_CODE <> s.COUNTRY_CODE, t.COUNTRY_CODE, t.PREVIOUS_COUNTRY_CODE),
    COUNTRY_CODE           = s.COUNTRY_CODE,
    POST_CODE              = s.POST_CODE,
    DATE_OF_BIRTH          = s.DATE_OF_BIRTH,
    IS_ACTIVE              = s.IS_ACTIVE,
    MEMBER_TYPE            = s.MEMBER_TYPE,
    AGE                    = s.AGE,
    DAYS_SINCE_LAST_FLIGHT = s.DAYS_SINCE_LAST_FLIGHT,
    STALE_MEMBER           = s.STALE_MEMBER,
    AS_OF_DATE             = s.AS_OF_DATE,
    DQ_WARNINGS            = s.DQ_WARNINGS,
    SOURCE_FILE_NAME       = s.SOURCE_FILE_NAME,
    LAST_RUN_ID            = $RUN_ID,
    UPDATED_TS             = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT (
    MEMBER_KEY, MEMBER_NAME, SOURCE_SYSTEM, SOURCE_MEMBER_ID, ENROLLMENT_DATE, LAST_FLIGHT_DATE,
    TIER_CODE, AGENT_NAME, STATE, COUNTRY_CODE, PREVIOUS_COUNTRY_CODE, POST_CODE, DATE_OF_BIRTH,
    IS_ACTIVE, MEMBER_TYPE, AGE, DAYS_SINCE_LAST_FLIGHT, STALE_MEMBER, AS_OF_DATE, DQ_WARNINGS,
    SOURCE_FILE_NAME, LAST_RUN_ID, UPDATED_TS)
VALUES (
    s.MEMBER_KEY, s.MEMBER_NAME, s.SOURCE_SYSTEM, s.SOURCE_MEMBER_ID, s.ENROLLMENT_DATE, s.LAST_FLIGHT_DATE,
    s.TIER_CODE, s.AGENT_NAME, s.STATE, s.COUNTRY_CODE,
    IFF(s.PRIOR_COUNTRY_IN_BATCH <> s.COUNTRY_CODE, s.PRIOR_COUNTRY_IN_BATCH, NULL),
    s.POST_CODE, s.DATE_OF_BIRTH, s.IS_ACTIVE, s.MEMBER_TYPE, s.AGE, s.DAYS_SINCE_LAST_FLIGHT,
    s.STALE_MEMBER, s.AS_OF_DATE, s.DQ_WARNINGS, s.SOURCE_FILE_NAME, $RUN_ID, CURRENT_TIMESTAMP());

-- ----------------------------------------------------------------- Step B
MERGE INTO CORE.MEMBER_ID_XREF t
USING (SELECT DISTINCT SOURCE_SYSTEM, SOURCE_MEMBER_ID, MEMBER_KEY FROM STG.MEMBER_PROFILE_STG) s
ON  t.SOURCE_SYSTEM = s.SOURCE_SYSTEM AND t.SOURCE_MEMBER_ID = s.SOURCE_MEMBER_ID
WHEN MATCHED AND t.MEMBER_KEY <> s.MEMBER_KEY THEN UPDATE SET MEMBER_KEY = s.MEMBER_KEY
WHEN NOT MATCHED THEN INSERT (SOURCE_SYSTEM, SOURCE_MEMBER_ID, MEMBER_KEY)
                      VALUES (s.SOURCE_SYSTEM, s.SOURCE_MEMBER_ID, s.MEMBER_KEY);

-- ----------------------------------------------------------------- Step C
-- Loops over REF.COUNTRY, so a new country needs no code change. Only members
-- changed by this run (LAST_RUN_ID) are processed: at billions of rows we never
-- rescan the whole master. All country tables change in ONE transaction, so a
-- reader never sees a mover in two tables (or in none).
-- Static SQL with IDENTIFIER(:table) and :variables (no string-built SQL).
CREATE OR REPLACE PROCEDURE TGT.SP_REFRESH_COUNTRY_TABLES(P_RUN_ID VARCHAR)
RETURNS VARCHAR
LANGUAGE SQL
EXECUTE AS CALLER
AS
$$
DECLARE
    c_create CURSOR FOR SELECT COUNTRY_CODE, TARGET_TABLE FROM REF.COUNTRY ORDER BY COUNTRY_CODE;
    c_load   CURSOR FOR SELECT COUNTRY_CODE, TARGET_TABLE FROM REF.COUNTRY ORDER BY COUNTRY_CODE;
    v_run_id  VARCHAR;
    v_code    VARCHAR;
    v_table   VARCHAR;
    v_deleted INTEGER DEFAULT 0;
    v_merged  INTEGER DEFAULT 0;
    v_tables  INTEGER DEFAULT 0;
BEGIN
    v_run_id := P_RUN_ID;

    -- Pass 1 (outside the transaction, because DDL auto-commits in Snowflake):
    -- validate names and create any missing country table.
    FOR r IN c_create DO
        v_table := r.TARGET_TABLE;
        IF (NOT REGEXP_LIKE(v_table, '^TABLE_[A-Z_]+$')) THEN
            RETURN 'ABORTED: invalid target table name ' || v_table;
        END IF;
        v_table := 'TGT.' || v_table;
        CREATE TABLE IF NOT EXISTS IDENTIFIER(:v_table) LIKE TGT.MEMBER_COUNTRY_TEMPLATE;
    END FOR;

    -- Pass 2: all DML in one transaction.
    BEGIN TRANSACTION;
    FOR r IN c_load DO
        v_code  := r.COUNTRY_CODE;
        v_table := 'TGT.' || r.TARGET_TABLE;

        -- 1) members of this run who now live elsewhere leave this table
        DELETE FROM IDENTIFIER(:v_table)
        WHERE MEMBER_KEY IN (SELECT MEMBER_KEY FROM CORE.MEMBER_CURRENT
                             WHERE LAST_RUN_ID = :v_run_id AND COUNTRY_CODE <> :v_code);
        v_deleted := v_deleted + SQLROWCOUNT;

        -- 2) members of this run who live here are inserted / updated
        MERGE INTO IDENTIFIER(:v_table) t
        USING (SELECT * FROM CORE.MEMBER_CURRENT
               WHERE LAST_RUN_ID = :v_run_id AND COUNTRY_CODE = :v_code) s
        ON t.MEMBER_KEY = s.MEMBER_KEY
        WHEN MATCHED THEN UPDATE SET
            MEMBER_NAME = s.MEMBER_NAME, SOURCE_MEMBER_ID = s.SOURCE_MEMBER_ID,
            ENROLLMENT_DATE = s.ENROLLMENT_DATE, LAST_FLIGHT_DATE = s.LAST_FLIGHT_DATE,
            TIER_CODE = s.TIER_CODE, AGENT_NAME = s.AGENT_NAME, STATE = s.STATE,
            COUNTRY_CODE = s.COUNTRY_CODE, POST_CODE = s.POST_CODE,
            DATE_OF_BIRTH = s.DATE_OF_BIRTH, IS_ACTIVE = s.IS_ACTIVE,
            MEMBER_TYPE = s.MEMBER_TYPE, AGE = s.AGE, STALE_MEMBER = s.STALE_MEMBER,
            UPDATED_TS = CURRENT_TIMESTAMP()
        WHEN NOT MATCHED THEN INSERT (MEMBER_KEY, MEMBER_NAME, SOURCE_MEMBER_ID,
            ENROLLMENT_DATE, LAST_FLIGHT_DATE, TIER_CODE, AGENT_NAME, STATE, COUNTRY_CODE,
            POST_CODE, DATE_OF_BIRTH, IS_ACTIVE, MEMBER_TYPE, AGE, STALE_MEMBER)
        VALUES (s.MEMBER_KEY, s.MEMBER_NAME, s.SOURCE_MEMBER_ID, s.ENROLLMENT_DATE,
            s.LAST_FLIGHT_DATE, s.TIER_CODE, s.AGENT_NAME, s.STATE, s.COUNTRY_CODE,
            s.POST_CODE, s.DATE_OF_BIRTH, s.IS_ACTIVE, s.MEMBER_TYPE, s.AGE, s.STALE_MEMBER);
        v_merged := v_merged + SQLROWCOUNT;
        v_tables := v_tables + 1;
    END FOR;
    COMMIT;
    RETURN 'Refreshed ' || v_tables || ' country tables: ' || v_merged
           || ' rows upserted, ' || v_deleted || ' movers removed';
EXCEPTION
    WHEN OTHER THEN
        ROLLBACK;
        RAISE;
END;
$$;

-- Expect: 'Refreshed 5 country tables: 12 rows upserted, 0 movers removed'
-- (the first run has no movers to remove: Mike's move happened inside the batch)
CALL TGT.SP_REFRESH_COUNTRY_TABLES($RUN_ID);

-- Result ----------------------------------------------------------------------
-- Expected: USA 3, INDIA 4, PHILIPPINES 1, CANADA 1, AUSTRALIA 3 (12 members)
SELECT 'TABLE_USA' AS TBL, COUNT(*) AS MEMBERS FROM TGT.TABLE_USA
UNION ALL SELECT 'TABLE_INDIA',       COUNT(*) FROM TGT.TABLE_INDIA
UNION ALL SELECT 'TABLE_PHILIPPINES', COUNT(*) FROM TGT.TABLE_PHILIPPINES
UNION ALL SELECT 'TABLE_CANADA',      COUNT(*) FROM TGT.TABLE_CANADA
UNION ALL SELECT 'TABLE_AUSTRALIA',   COUNT(*) FROM TGT.TABLE_AUSTRALIA;

SELECT MEMBER_NAME, SOURCE_SYSTEM, COUNTRY_CODE, PREVIOUS_COUNTRY_CODE, LAST_FLIGHT_DATE
FROM CORE.MEMBER_CURRENT WHERE MEMBER_KEY = 'MIKE';

