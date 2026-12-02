-- =============================================================================
-- 08_redemptions.sql : flatten the JSON redemption feed and join to members
--                      (Deliverable 4)
-- -----------------------------------------------------------------------------
-- Shape in:  one document per member  { member_id, feed_date, redemptions:[..] }
-- Shape out: one row per transaction  (TXN_ID is the key)
--
-- LATERAL FLATTEN explodes the redemptions array. Members with an empty array
-- produce no rows (nothing to report), which is intended.
-- The same TXN_ID can arrive again in a later feed with a new status
-- (RX10092: PENDING on 15-Jan, COMPLETED on 16-Jan) -> the latest feed wins.
-- =============================================================================
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

TRUNCATE TABLE STG.REDEMPTION_STG;
TRUNCATE TABLE STG.REDEMPTION_REJECT;

-- 8.1 Flatten + validate -------------------------------------------------------
INSERT FIRST
    WHEN ARRAY_SIZE(REJECT_REASONS) = 0 THEN
        INTO STG.REDEMPTION_STG (TXN_ID, MEMBER_ID, FEED_DATE, TXN_DATE, PARTNER, MILES_REDEEMED,
                                 STATUS, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
        VALUES (TXN_ID, MEMBER_ID, FEED_DATE, TXN_DATE, PARTNER, MILES_REDEEMED,
                STATUS, DQ_WARNINGS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
    ELSE
        INTO STG.REDEMPTION_REJECT (RAW_TXN, MEMBER_ID, FEED_DATE, REJECT_REASONS,
                                    SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
        VALUES (RAW_TXN, MEMBER_ID, FEED_DATE_TXT, REJECT_REASONS, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
SELECT *
FROM (
    WITH flat AS (
        SELECT NULLIF(TRIM(r.PAYLOAD:member_id::VARCHAR), '')              AS MEMBER_ID,
               r.PAYLOAD:feed_date::VARCHAR                               AS FEED_DATE_TXT,
               TRY_TO_DATE(r.PAYLOAD:feed_date::VARCHAR, 'YYYYMMDD')      AS FEED_DATE,
               f.VALUE                                                    AS RAW_TXN,
               NULLIF(TRIM(f.VALUE:txn_id::VARCHAR), '')                  AS TXN_ID,
               TRY_TO_DATE(f.VALUE:txn_date::VARCHAR, 'YYYYMMDD')         AS TXN_DATE,
               f.VALUE:partner::VARCHAR                                   AS PARTNER,
               TRY_TO_NUMBER(f.VALUE:miles_redeemed::VARCHAR)             AS MILES_REDEEMED,
               UPPER(f.VALUE:status::VARCHAR)                             AS STATUS,
               r.SOURCE_FILE_NAME, r.SOURCE_ROW_NUMBER
        FROM RAW.REDEMPTION_FEED_RAW r,
             LATERAL FLATTEN(INPUT => r.PAYLOAD:redemptions) f
    )
    SELECT fl.*,
        ARRAY_CONSTRUCT_COMPACT(                                         -- BLOCKING
            IFF(TXN_ID IS NULL,                       'MANDATORY_MISSING:TXN_ID', NULL),
            IFF(MEMBER_ID IS NULL,                    'MANDATORY_MISSING:MEMBER_ID', NULL),
            IFF(FEED_DATE IS NULL,                    'INVALID_DATE:FEED_DATE', NULL),
            IFF(TXN_DATE IS NULL,                     'INVALID_DATE:TXN_DATE', NULL),
            IFF(TXN_DATE > FEED_DATE,                 'TXN_DATE_AFTER_FEED_DATE', NULL),
            IFF(MILES_REDEEMED IS NULL OR MILES_REDEEMED <= 0,
                                                      'INVALID_MILES', NULL),
            IFF(STATUS IS NULL OR STATUS NOT IN ('PENDING', 'COMPLETED', 'CANCELLED'),
                                                      'INVALID_STATUS:' || COALESCE(STATUS, '<null>'), NULL)
        ) AS REJECT_REASONS,
        ARRAY_CONSTRUCT_COMPACT(                                         -- NON-BLOCKING
            IFF(UPPER(PARTNER) = 'SKYPOINTS',         'PARTNER_IS_OWN_PROGRAM', NULL),
            IFF(x.MEMBER_KEY IS NULL,                 'ORPHAN_MEMBER_ID', NULL),
            IFF(COUNT(*) OVER (PARTITION BY TXN_ID, FEED_DATE) > 1,
                                                      'DUPLICATE_TXN_IN_FEED', NULL)
        ) AS DQ_WARNINGS
    FROM flat fl
    LEFT JOIN CORE.MEMBER_ID_XREF x
           ON x.SOURCE_SYSTEM = 'GLOBAL' AND x.SOURCE_MEMBER_ID = fl.MEMBER_ID
);

-- 8.2 Upsert into CORE (latest feed per TXN_ID wins) ---------------------------
MERGE INTO CORE.MEMBER_REDEMPTION t
USING (
    SELECT * FROM STG.REDEMPTION_STG
    QUALIFY ROW_NUMBER() OVER (PARTITION BY TXN_ID
                               ORDER BY FEED_DATE DESC, SOURCE_FILE_NAME DESC, SOURCE_ROW_NUMBER DESC) = 1
) s
ON t.TXN_ID = s.TXN_ID
WHEN MATCHED AND s.FEED_DATE >= t.FEED_DATE THEN UPDATE SET
    MEMBER_ID = s.MEMBER_ID, TXN_DATE = s.TXN_DATE, FEED_DATE = s.FEED_DATE, PARTNER = s.PARTNER,
    MILES_REDEEMED = s.MILES_REDEEMED, STATUS = s.STATUS, DQ_WARNINGS = s.DQ_WARNINGS,
    SOURCE_FILE_NAME = s.SOURCE_FILE_NAME, UPDATED_TS = CURRENT_TIMESTAMP()
WHEN NOT MATCHED THEN INSERT (TXN_ID, MEMBER_ID, TXN_DATE, FEED_DATE, PARTNER, MILES_REDEEMED,
                              STATUS, DQ_WARNINGS, SOURCE_FILE_NAME)
VALUES (s.TXN_ID, s.MEMBER_ID, s.TXN_DATE, s.FEED_DATE, s.PARTNER, s.MILES_REDEEMED,
        s.STATUS, s.DQ_WARNINGS, s.SOURCE_FILE_NAME);

-- 8.3 Join back to the member profile -----------------------------------------
-- The feed's member_id is the GLOBAL SkyPoints id (223457...). It is resolved
-- through CORE.MEMBER_ID_XREF to MEMBER_KEY, then to MEMBER_CURRENT, so the
-- redemption follows the member even after they move country. LEFT JOIN keeps
-- orphan transactions (member not loaded yet / bad id) visible, flagged.
CREATE OR REPLACE VIEW CORE.V_MEMBER_REDEMPTIONS AS
SELECT r.TXN_ID, r.TXN_DATE, r.FEED_DATE, r.PARTNER, r.MILES_REDEEMED, r.STATUS,
       r.MEMBER_ID                 AS FEED_MEMBER_ID,
       m.MEMBER_KEY, m.MEMBER_NAME, m.COUNTRY_CODE, m.TIER_CODE, m.STALE_MEMBER,
       m.MEMBER_KEY IS NULL        AS IS_ORPHAN
FROM CORE.MEMBER_REDEMPTION r
LEFT JOIN CORE.MEMBER_ID_XREF x
       ON x.SOURCE_SYSTEM = 'GLOBAL' AND x.SOURCE_MEMBER_ID = r.MEMBER_ID
LEFT JOIN CORE.MEMBER_CURRENT m
       ON m.MEMBER_KEY = x.MEMBER_KEY;

-- Per-member mileage summary (what the business usually asks for)
CREATE OR REPLACE VIEW CORE.V_MEMBER_MILES_SUMMARY AS
SELECT MEMBER_KEY, MEMBER_NAME, COUNTRY_CODE,
       COUNT(*)                                                   AS TXN_COUNT,
       SUM(IFF(STATUS = 'COMPLETED', MILES_REDEEMED, 0))          AS MILES_REDEEMED_COMPLETED,
       SUM(IFF(STATUS = 'PENDING',   MILES_REDEEMED, 0))          AS MILES_PENDING,
       MAX(TXN_DATE)                                              AS LAST_REDEMPTION_DATE
FROM CORE.V_MEMBER_REDEMPTIONS
WHERE NOT IS_ORPHAN
GROUP BY MEMBER_KEY, MEMBER_NAME, COUNTRY_CODE;

-- Results ---------------------------------------------------------------------
SELECT * FROM CORE.V_MEMBER_REDEMPTIONS ORDER BY TXN_ID;     -- expect 4 rows, RX10094 orphan
SELECT * FROM STG.REDEMPTION_REJECT;                          -- expect 2 rows
SELECT * FROM CORE.V_MEMBER_MILES_SUMMARY;
