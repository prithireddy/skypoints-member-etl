-- =============================================================================
-- 05_load_raw.sql : land the uploaded files into RAW
-- -----------------------------------------------------------------------------
-- Prerequisite: the files from data/sample/ are uploaded to @RAW.LANDING
-- (Snowsight upload or PUT - see docs/STEP_BY_STEP.md, Step 5).
-- COPY keeps a 64-day load history per table, so re-running this script does
-- NOT load the same file twice (idempotent landing).
-- =============================================================================
USE DATABASE SKYPOINTS;
USE WAREHOUSE WH_SKYPOINTS;

-- 5.1 What is on the stage?
LIST @RAW.LANDING;

-- 5.2 Header contract check - every row must show HEADER_OK = TRUE before you
--     run the COPY statements. (A leading UTF-8 BOM and trailing CR are
--     stripped, as Excel adds them.)
SELECT METADATA$FILENAME                                        AS FILE_NAME,
       REGEXP_REPLACE(REGEXP_REPLACE($1, '^[^A-Za-z|]+', ''), '\\r$', '') AS HEADER_LINE,
       HEADER_LINE = CASE
           WHEN FILE_NAME ILIKE '%USA.csv%' THEN 'ID,Name,TierCode,EnrollmentDate,FlightDate'
           WHEN FILE_NAME ILIKE '%IND.csv%' THEN 'ID,Name,DOB,TierCode,EnrollmentDate,Individual or Corporate,Flight Date'
           WHEN FILE_NAME ILIKE '%AUS.csv%' THEN 'Unique ID,Member Name,Tier Type,Date of Birth,Date of Enrollment,Date of Flight'
           WHEN FILE_NAME ILIKE '%SKYPOINTS_MBR_%' THEN
                '|H|Member_Name|Member_Id|Enrollment_Date|Last_Flight_Date|Tier_Code|Agent_Name|State|Country|DOB|Is_Active'
       END                                                      AS HEADER_OK
FROM @RAW.LANDING (FILE_FORMAT => 'RAW.FF_PIPE_LINE')
WHERE METADATA$FILE_ROW_NUMBER = 1
  AND METADATA$FILENAME NOT ILIKE '%.json%';

-- 5.3 Global pipe file (whole line per row; H row included on purpose)
COPY INTO RAW.MEMBER_GLOBAL_RAW (RAW_LINE, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
FROM (SELECT $1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER FROM @RAW.LANDING)
PATTERN = '.*SKYPOINTS_MBR_.*'
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_PIPE_LINE')
ON_ERROR = 'ABORT_STATEMENT';

-- 5.4 USA.csv
COPY INTO RAW.MEMBER_USA_RAW
     (ID, NAME, TIER_CODE, ENROLLMENT_DATE, FLIGHT_DATE, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
FROM (SELECT $1, $2, $3, $4, $5, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER FROM @RAW.LANDING)
PATTERN = '.*USA[.]csv.*'
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_CSV_HEADER')
ON_ERROR = 'ABORT_STATEMENT';

-- 5.5 IND.csv
COPY INTO RAW.MEMBER_IND_RAW
     (ID, NAME, DOB, TIER_CODE, ENROLLMENT_DATE, MEMBER_TYPE, FLIGHT_DATE, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
FROM (SELECT $1, $2, $3, $4, $5, $6, $7, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER FROM @RAW.LANDING)
PATTERN = '.*IND[.]csv.*'
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_CSV_HEADER')
ON_ERROR = 'ABORT_STATEMENT';

-- 5.6 AUS.csv (AUS.xlsx saved as CSV - Snowflake cannot read .xlsx)
COPY INTO RAW.MEMBER_AUS_RAW
     (ID, NAME, TIER_CODE, DOB, ENROLLMENT_DATE, FLIGHT_DATE, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
FROM (SELECT $1, $2, $3, $4, $5, $6, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER FROM @RAW.LANDING)
PATTERN = '.*AUS[.]csv.*'
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_CSV_HEADER')
ON_ERROR = 'ABORT_STATEMENT';

-- 5.7 Redemption JSON feeds (newline-delimited, one member document per line)
COPY INTO RAW.REDEMPTION_FEED_RAW (PAYLOAD, SOURCE_FILE_NAME, SOURCE_ROW_NUMBER)
FROM (SELECT $1, METADATA$FILENAME, METADATA$FILE_ROW_NUMBER FROM @RAW.LANDING)
PATTERN = '.*SKYPOINTS_RDM_.*'
FILE_FORMAT = (FORMAT_NAME = 'RAW.FF_JSON')
ON_ERROR = 'ABORT_STATEMENT';

-- 5.8 Row counts. Expected: GLOBAL 6 (1 H + 5 D), USA 3, IND 3, AUS 3, REDEMPTION 6
SELECT 'GLOBAL' AS SRC, COUNT(*) AS ROWS_LANDED FROM RAW.MEMBER_GLOBAL_RAW
UNION ALL SELECT 'USA',        COUNT(*) FROM RAW.MEMBER_USA_RAW
UNION ALL SELECT 'IND',        COUNT(*) FROM RAW.MEMBER_IND_RAW
UNION ALL SELECT 'AUS',        COUNT(*) FROM RAW.MEMBER_AUS_RAW
UNION ALL SELECT 'REDEMPTION', COUNT(*) FROM RAW.REDEMPTION_FEED_RAW;
