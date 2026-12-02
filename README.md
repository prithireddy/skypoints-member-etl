SkyPoints Member ETL 
Daily ingestion of SkyPoints member data from four sources (global pipe file, USA.csv, IND.csv, AUS.xlsx) plus the partner-airline redemption JSON feed, built on Snowflake: RAW -> STG (typed, validated, Age / Stale_Member) -> CORE (latest record wins) -> one table per country.

Deliverable	Script
1. DDL raw / staging / country tables	sql/snowflake/00–04
2. Staging load with Age + Stale_Member	sql/snowflake/06_load_staging.sql
3. Country split, latest record wins	sql/snowflake/07_country_split.sql
4. JSON flatten + join to members	sql/snowflake/08_redemptions.sql
5. Data validations	06 (row rules), 09_validations.sql (set checks)
6. Live demo	docs/STEP_BY_STEP.md Step 11
Scale design	sql/snowflake/10_orchestration_production.sql

Assumptions
Member Name is the business key (spec marks it as the key column; the country extracts reuse IDs 1,2,3). A global member ID should be requested.
"Latest record" = most recent Last Flight Date, then Enrollment Date, then load order.
Stale = more than 90 days since Last Flight Date (Enrollment Date if never flown).
Age = full years at run date. Pipe-file DOB is MMDDYYYY.
Redemption member_id is the global SkyPoints ID used in the pipe file.
data/sample/SKYPOINTS_RDM_*.json extends the brief's sample with synthetic bad records to exercise the checks. AUS.csv is AUS.xlsx saved as CSV.