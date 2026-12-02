Member Name is the business key (spec). IDs repeat across country extracts. In production, a global member ID would be requested from the source.
"Latest record" means the most recent Last Flight Date, then Enrollment Date, then load order.
Stale = more than 90 days since Last Flight Date. If there's no flight yet, it's measured from Enrollment Date.
Age is in full years as of the run date.
DOB in the pipe file is MMDDYYYY. In USA.csv, 7-digit dates are left-padded.
The redemption feed's member_id is the global SkyPoints ID (the 2234xx IDs in the pipe file).